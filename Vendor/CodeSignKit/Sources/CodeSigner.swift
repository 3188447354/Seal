//
//  CodeSigner.swift
//  CodeSignKit
//
//  Created by Magesh K on 28/08/26.
//  Copyright © 2026 CodeSignKit. All rights reserved.
//


import Foundation

public final class CodeSigner {

    /// 达到这个大小的可执行文件走「就地签名」路径（不整块读入）。
    ///
    /// 512 MB：小文件继续走原路径（输出字节完全不变，风险最低），
    /// 只有真正会触发 iOS 内存杀进程的大二进制才切换。
    static let inPlaceSigningThresholdBytes = 512 * 1024 * 1024

    public static func sign(
        appPath: String,
        keyData: Data,
        password: String = "",
        teamID: String? = nil,
        options: CodeSigningOptions = [],
        // Box 客签名（LiveContainer 模型）：整包每个 Mach-O 的 identifier 都用
        // 宿主 bundle ID，覆盖各自 Info.plist 的 CFBundleIdentifier 与文件名。
        // 默认 nil 时行为与原签名链完全一致。
        identifierOverride: String? = nil,
        entitlementProvider: @escaping (String) -> String,
        onDiagnostic: @Sendable (String) -> Void = { _ in },
        progress: @escaping () -> Void
    ) throws {
        let appURL = URL(fileURLWithPath: appPath).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw CodeSignerError.invalidPath("App path does not exist: \(appPath)")
        }

        let cmsSigner = CMSSigner(p12Data: keyData, password: password)

        // 1. Collect all embedded frameworks, dylibs, and app extensions
        let embeddedItems = collectEmbeddedItems(in: appURL)

        // 2. Sign embedded frameworks and dylibs first
        for itemURL in embeddedItems.frameworksAndDylibs {
            try signItem(
                at: itemURL,
                relativeTo: appURL,
                customTeamID: teamID,
                cmsSigner: cmsSigner,
                options: options,
                identifierOverride: identifierOverride,
                entitlementProvider: entitlementProvider, onDiagnostic: onDiagnostic
            )
            progress()
        }

        // 3. Sign app extensions (PlugIns)
        for appexURL in embeddedItems.appExtensions {
            try signItem(
                at: appexURL,
                relativeTo: appURL,
                customTeamID: teamID,
                cmsSigner: cmsSigner,
                options: options,
                identifierOverride: identifierOverride,
                entitlementProvider: entitlementProvider, onDiagnostic: onDiagnostic
            )
            progress()
        }

        // 4. Sign main application bundle
        try signItem(
            at: appURL,
            relativeTo: appURL,
            customTeamID: teamID,
            cmsSigner: cmsSigner,
            options: options,
            identifierOverride: identifierOverride,
            entitlementProvider: entitlementProvider, onDiagnostic: onDiagnostic
        )
        progress()
    }

    public static func signAdHoc(
        appPath: String,
        options: CodeSigningOptions = .adHoc,
        entitlementProvider: @escaping (String) -> String = { _ in "" },
        progress: @escaping () -> Void = {}
    ) throws {
        let appURL = URL(fileURLWithPath: appPath).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw CodeSignerError.invalidPath("App path does not exist: \(appPath)")
        }

        let embeddedItems = collectEmbeddedItems(in: appURL)

        for itemURL in embeddedItems.frameworksAndDylibs {
            try signItem(
                at: itemURL,
                relativeTo: appURL,
                customTeamID: nil,
                cmsSigner: nil,
                options: options.union(.adHoc),
                entitlementProvider: entitlementProvider
            )
            progress()
        }

        for appexURL in embeddedItems.appExtensions {
            try signItem(
                at: appexURL,
                relativeTo: appURL,
                customTeamID: nil,
                cmsSigner: nil,
                options: options.union(.adHoc),
                entitlementProvider: entitlementProvider
            )
            progress()
        }

        try signItem(
            at: appURL,
            relativeTo: appURL,
            customTeamID: nil,
            cmsSigner: nil,
            options: options.union(.adHoc),
            entitlementProvider: entitlementProvider
        )
        progress()
    }

    public static func removeSignature(at url: URL, deep: Bool = true) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw CodeSignerError.invalidPath("Path does not exist: \(url.path)")
        }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true

        if isDir {
            // 1. Remove _CodeSignature directory from bundle
            let codeSigDir = url.appendingPathComponent("_CodeSignature")
            if fileManager.fileExists(atPath: codeSigDir.path) {
                try? fileManager.removeItem(at: codeSigDir)
            }
        }

        // 2. Strip signature from executable binary if present
        if let target = resolveTarget(at: url) {
            let execData = try Data(contentsOf: target.executableURL)
            let unsignedData = try MachOSigner.removeSignature(binaryData: execData)
            try unsignedData.write(to: target.executableURL, options: .atomic)
        }

        // 3. Deep remove from embedded items if requested
        if deep && isDir {
            let embedded = collectEmbeddedItems(in: url)
            for fwURL in embedded.frameworksAndDylibs {
                try removeSignature(at: fwURL, deep: true)
            }
            for appexURL in embedded.appExtensions {
                try removeSignature(at: appexURL, deep: true)
            }
        }
    }

    private static func resolveTarget(at url: URL) -> (bundleURL: URL?, executableURL: URL)? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true

        if isDir {
            guard let exec = MachOParser.findExecutable(at: url), MachOParser.isMachOBinary(at: exec) else {
                return nil
            }
            return (bundleURL: url, executableURL: exec)
        } else {
            guard MachOParser.isMachOBinary(at: url) else { return nil }
            return (bundleURL: nil, executableURL: url)
        }
    }

    private static func signItem(
        at url: URL,
        relativeTo rootURL: URL,
        customTeamID: String? = nil,
        cmsSigner: CMSSigner?,
        options: CodeSigningOptions = [],
        identifierOverride: String? = nil,
        entitlementProvider: (String) -> String,
        onDiagnostic: @Sendable (String) -> Void = { _ in }
    ) throws {
        guard let target = resolveTarget(at: url) else {
            // Pure resource bundle or non-binary file; contents are sealed into CodeResources
            return
        }

        let fileManager = FileManager.default
        let bundleURL = target.bundleURL?.resolvingSymlinksInPath()
        let executableURL = target.executableURL.resolvingSymlinksInPath()

        // Compute relative path from root
        let rootURLResolved = rootURL.resolvingSymlinksInPath()
        let urlResolved = url.resolvingSymlinksInPath()
        let rootPath = rootURLResolved.path.hasSuffix("/") ? rootURLResolved.path : rootURLResolved.path + "/"
        let relPath: String
        if urlResolved.path == rootURLResolved.path {
            relPath = ""
        } else if urlResolved.path.hasPrefix(rootPath) {
            relPath = String(urlResolved.path.dropFirst(rootPath.count))
        } else {
            relPath = urlResolved.lastPathComponent
        }

        // Read or build bundle resources
        var infoPlistData: Data? = nil
        var codeResourcesData: Data? = nil
        var bundleID = executableURL.lastPathComponent
        var teamID: String? = (customTeamID?.isEmpty == false) ? customTeamID : cmsSigner?.leafCertificate?.organizationalUnit

        if let bundleURL = bundleURL {
            let infoPlistURL = bundleURL.appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: infoPlistURL) {
                infoPlistData = data
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: any Sendable] {
                    if let id = plist["CFBundleIdentifier"] as? String {
                        bundleID = id
                    }
                }
            }

            // Generate _CodeSignature/CodeResources
            let resourcesBuilder = CodeResourcesBuilder(
                bundleURL: bundleURL,
                executableName: executableURL.lastPathComponent
            )
            if relPath.isEmpty { onDiagnostic("主应用资源校验文件：开始生成") }
            let resData = try resourcesBuilder.build()
            if relPath.isEmpty { onDiagnostic("主应用资源校验文件：生成完成") }
            codeResourcesData = resData

            // Write _CodeSignature/CodeResources to disk
            let codeSigDir = bundleURL.appendingPathComponent("_CodeSignature")
            try? fileManager.createDirectory(at: codeSigDir, withIntermediateDirectories: true)
            let codeResURL = codeSigDir.appendingPathComponent("CodeResources")
            try resData.write(to: codeResURL, options: .atomic)
        }

        // Box 客签名：identifierOverride 非空时覆盖 Info.plist 的
        // CFBundleIdentifier 与文件名，整包统一为宿主 bundle ID。
        if let override = identifierOverride, !override.isEmpty {
            bundleID = override
        }

        // Query entitlements from provider
        let rawEntitlements = entitlementProvider(relPath)
        let entitlementsXML: String? = rawEntitlements.isEmpty ? nil : rawEntitlements

        // Extract Team ID from existing binary if still nil
        if (teamID == nil || teamID?.isEmpty == true), let parser = try? MachOParser(url: executableURL) {
            teamID = parser.teamID()
        }

        // 大文件走**就地签名**：不把整个二进制读进来，直接改文件再追加签名。
        //
        // 旧路径对每个 Mach-O 都是「mmap → subdata 复制整份 → 拼签名再复制 → 整份写回」，
        // 1 GB 以上的游戏框架会同时驻留 2–3 份，被 iOS jetsam 杀掉。
        // 大文件使用分块签名，通用二进制逐架构处理。
        let binaryAttributes = try? fileManager.attributesOfItem(atPath: executableURL.path)
        let binaryFileSize = (binaryAttributes?[.size] as? NSNumber)?.intValue ?? 0
        if binaryFileSize >= Self.inPlaceSigningThresholdBytes {
            let inPlaceSigner = MachOSigner(
                binaryData: Data(),
                bundleIdentifier: bundleID,
                teamIdentifier: teamID,
                entitlementsXML: entitlementsXML,
                infoPlistData: infoPlistData,
                codeResourcesData: codeResourcesData,
                cmsSigner: cmsSigner,
                options: options
            )
            let path = relPath.isEmpty ? executableURL.lastPathComponent : relPath
            let message = "分块重签：\(path)，\(binaryFileSize / (1024 * 1024)) MB"
            NSLog("[Seal Signer] %@", message)
            onDiagnostic(message)
            do {
                if try inPlaceSigner.signInPlace(at: executableURL) || inPlaceSigner.signFatFile(at: executableURL) {
                    try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
                    onDiagnostic("分块重签完成：\(path)")
                    return
                }
                throw CodeSignerError.invalidMachO(inPlaceSigner.inPlaceRejectionReason ?? "未知布局")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                onDiagnostic("分块重签失败：\(path)，\(error.localizedDescription)")
                throw CodeSignerError.invalidMachO("\(path)：\(error.localizedDescription)")
            }
        }


        // Read executable data
        //
        // 🔴 **mmap 而不是整块读**（2026-09-26）：签名输入只需要**读**，
        // 而这一步对每个 Mach-O 都跑一次（抖音全树几十个二进制、主二进制上百 MB）
        // ⇒ 整块读等于把每一份都白搬进内存 ✗（内存峰值会被 iOS jetsam 盯上）。
        //
        // ⚠️ **安全性前提（必须同时成立，改 `MachOSigner` 时不许破坏）**：
        // `MachOSigner` 对传入的 `binaryData` **全程只读** ——
        //  · `signThinBinary` 里 `let workingData = sliceData`（不复制）只被读取；
        //  · 所有原地改写都落在 `var finalBinary` 上，而它是
        //    `workingData.subdata(in: 0..<min(codeLimit, workingData.count))`
        //    —— **一份独立复制** ✓；
        //  · FAT 分支同理（`rawSlice` 是 `subdata` 复制）。
        // ⇒ **没有任何一次写入落在映射页上** ✓
        //（反面教材：`SigningWorkspace.rewriteExecutablePathReferences` 会**原地改写**读进来的
        //  `Data`，那里用 mmap 就是真机 SIGBUS ✗ —— 两者判据不同，别互相套用）。
        // 守卫 **R91④** 钉住这条不变量。
        //
        // ⚠️ 写回用的是 `.atomic`（写临时文件 + rename），映射到的旧 inode 在 `binaryData`
        //    释放前一直有效 ⇒ 不存在「写完再读映射」的窗口 ✓。
        let binaryData = try Data(contentsOf: executableURL, options: .mappedIfSafe)

        // Sign Mach-O binary
        let machOSigner = MachOSigner(
            binaryData: binaryData,
            bundleIdentifier: bundleID,
            teamIdentifier: teamID,
            entitlementsXML: entitlementsXML,
            infoPlistData: infoPlistData,
            codeResourcesData: codeResourcesData,
            cmsSigner: cmsSigner,
            options: options
        )


        let signedBinary = try machOSigner.sign()

        // Write signed binary back to disk
        try signedBinary.write(to: executableURL, options: .atomic)

        // Ensure executable permissions (0755)
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    private struct EmbeddedItems {
        var frameworksAndDylibs: [URL] = []
        var appExtensions: [URL] = []
    }

    /// A system Watch placeholder is metadata, not a signable app bundle. Never classify a
    /// placeholder with executable content, symlinks, or unreadable contents as metadata-only.
    public static func isMetadataOnlyWatchPlaceholder(at url: URL) -> Bool {
        guard url.lastPathComponent == "com.apple.WatchPlaceholder",
              let root = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              root.isDirectory == true, root.isSymbolicLink != true else { return false }
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [],
            errorHandler: { _, _ in failed = true; return false }
        ) else { return false }
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true else { return false }
            if values.isRegularFile == true {
                let ext = child.pathExtension.lowercased()
                if ext == "dylib" || ext == "so" || MachOParser.isMachOBinary(at: child) { return false }
            }
        }
        return !failed
    }

    private static func collectEmbeddedItems(in appURL: URL) -> EmbeddedItems {
        var items = EmbeddedItems()
        let fileManager = FileManager.default
        var seenPaths = Set<String>()

        let canonicalAppURL = appURL.resolvingSymlinksInPath()
        var bundleExecutablePaths = Set<String>()
        if let mainExecutable = resolveTarget(at: canonicalAppURL)?.executableURL {
            bundleExecutablePaths.insert(mainExecutable.resolvingSymlinksInPath().path)
        }
        var looseBinaries: [URL] = []

        if let enumerator = fileManager.enumerator(
            at: canonicalAppURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent.hasPrefix(".") {
                    continue
                }

                let canonicalURL = fileURL.resolvingSymlinksInPath()
                if canonicalURL == canonicalAppURL.appendingPathComponent("com.apple.WatchPlaceholder"),
                   isMetadataOnlyWatchPlaceholder(at: fileURL) {
                    enumerator.skipDescendants()
                    continue
                }
                let path = canonicalURL.path
                if path == canonicalAppURL.path {
                    continue
                }

                let ext = fileURL.pathExtension.lowercased()
                let isDir = (try? canonicalURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true

                if isDir {
                    if Constants.bundleExtensions.contains(ext), seenPaths.insert(path).inserted {
                        if let executable = resolveTarget(at: canonicalURL)?.executableURL {
                            bundleExecutablePaths.insert(executable.resolvingSymlinksInPath().path)
                        }
                        if Constants.frameworkBundleExtensions.contains(ext) {
                            items.frameworksAndDylibs.append(canonicalURL)
                        } else {
                            items.appExtensions.append(canonicalURL)
                        }
                    }
                } else if Constants.dynamicLibraryExtensions.contains(ext) || MachOParser.isMachOBinary(at: canonicalURL) {
                    if seenPaths.insert(path).inserted { looseBinaries.append(canonicalURL) }
                }
            }
        }

        // A bundle signs its executable with its own Info.plist and resource seal. Exclude
        // that same file from the loose pass while still signing other binaries inside it.
        items.frameworksAndDylibs.append(contentsOf: looseBinaries.filter {
            !bundleExecutablePaths.contains($0.path)
        })

        // Sort items bottom-up so that nested children are signed before their parent bundles
        items.frameworksAndDylibs.sort {
            $0.pathComponents.count > $1.pathComponents.count
        }
        items.appExtensions.sort {
            $0.pathComponents.count > $1.pathComponents.count
        }

        return items
    }
}
