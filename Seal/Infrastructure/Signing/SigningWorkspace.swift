import Foundation
import UIKit
import os
import SideSign
import CodeSignKit
import ZIPFoundation
import MachO

/// Check the volume that hosts this operation. Unreadable capacity is never a pass.
enum SealStorageBudget {
    static let reserve: UInt64 = 2 * 1024 * 1024 * 1024

    static func adding(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let sum = a.addingReportingOverflow(b)
        return sum.overflow ? .max : sum.partialValue
    }

    static func required(expanded: UInt64, package: UInt64) -> UInt64 {
        adding(reserve, adding(expanded, package))
    }

    static func available(at url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let bytes = (attrs[.systemFreeSize] as? NSNumber)?.int64Value, bytes >= 0 else { return nil }
        return UInt64(bytes)
    }

    static func permits(available: UInt64?, required: UInt64) -> Bool {
        guard let available, required != .max else { return false }
        return available >= required
    }

    static func snapshot(available: UInt64?, required: UInt64) -> String {
        let free = available.map { "\($0 / 1_048_576) MiB" } ?? "读取失败"
        return "可用储存空间 \(free)，含系统预留需 \(required / 1_048_576) MiB"
    }

    static func check(available: UInt64?, required: UInt64, code: String) throws {
        guard !permits(available: available, required: required) else { return }
        let install = code.hasPrefix("SEAL-INSTALL")
        let unknown = available == nil
        throw ImportFailure(
            title: unknown ? "请检查储存空间" : "储存空间不足",
            reason: unknown ? "请在设置中确认剩余储存空间后重试。" : "请留出至少 \((required - 1) / 1_073_741_824 + 1) GB 可用空间后重试。",
            recovery: "设置 → 通用 → iPhone 储存空间",
            code: code,
            condition: unknown ? .unexpected : .deviceStorageFull,
            action: .freeDeviceStorage,
            retryDisposition: .manual,
            operation: install ? .install : .sign,
            origin: .fileStore
        )
    }
}

struct SigningWorkspace: Sendable {

    /// `prepare` 的**用途** —— 决定要不要做那些「只为让产物能装能跑」的重活（2026-09-26）。
    ///
    /// 背景：`prepareProfileOnlyRenewal`（profile-only 续签）也要解包一份 IPA，
    /// 但它要的只有**两样东西** —— bundle 映射、各目标的 entitlements
    ///（`ApplePortalSigningService.provisioningProfiles` 拿它们去申请描述文件）。
    /// 它**根本不产出新 IPA**，所以「瘦身 arm64e」「ESign 布局归一化」这两步
    /// 对它**毫无意义** ✗ —— 而它们正是 `prepare` 里最贵的两步：
    /// 归一化要**遍历全树**（抖音全树 1.46 GB ⇒ 实测 30–35 秒），瘦身 2–5 秒 ✓。
    /// ⇒ 加这个开关，profile-only 路径跳过它们（实测省 **约 30–35 秒**）。
    enum PreparePurpose: Sendable, Equatable {
        /// 完整签名：产物要装到设备上 ⇒ 该做的一步都不能少。
        case signing
        /// 只推导「bundle 映射 + 各目标 entitlements」：跳过瘦身与归一化。
        ///
        /// ⚠️ 为什么这样是安全的（改之前必须重新确认这三条）：
        ///  ① `provisioningProfiles` 只看 `Info.plist`（bundle ID）与
        ///     Mach-O 里的 entitlements —— 瘦身与归一化**都不碰**这两样 ✓；
        ///  ② 扩展集合取自 `ALTApplication.loadExtensions()`，它只枚举
        ///     `PlugIns/` 下的 `.appex`（上游 `ALTApplication.swift`）——
        ///     归一化把根目录的 `.framework` / `.dylib` 挪进 `Frameworks/`，
        ///     **不在** `.appex` 的枚举面里 ⇒ 跳不跳它，扩展集合都一样 ✓；
        ///  ③ 剩下的步骤（`rejectUnsupportedBundles` /
        ///     残留清理 / 空目录清理）**两种用途都要做** —— 它们会改变扩展集合，
        ///     跳过就会让「申请到的描述文件」与「记录里的目标集合」对不上 ✗。
        case layoutOnly
    }

    let limits: ArchiveLimits
    let bundleIDMapper: BundleIDMapper

    init(
        limits: ArchiveLimits = ArchiveLimits(),
        bundleIDMapper: BundleIDMapper = BundleIDMapper()
    ) {
        self.limits = limits
        self.bundleIDMapper = bundleIDMapper
    }

    /// 分享只应用用户编辑，不走签名准备（不追加 Team ID、不删除 Watch/Clip 或插件）。
    /// 原包始终只读；使用与签名相同的路径校验和流式 ZIP 实现。
    func exportEditedIPA(
        ipaURL: URL,
        workspaceRoot: URL,
        outputURL: URL,
        displayName: String?,
        bundleIdentifier: String?,
        iconData: Data?,
        pluginEdit: IPAPluginEdit? = nil,
        extractionProgress: Progress? = nil,
        savedPluginPlan: IPAPluginPlan? = nil
    ) throws {
        let fm = FileManager.default
        try Task.checkCancellation()
        try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workspaceRoot) }
        do {
            let identifier = normalizedDisplayName(bundleIdentifier)
            let name = normalizedDisplayName(displayName)
            let pluginPlan = try savedPluginPlan ?? IPAPluginPlan.read(for: ipaURL)
            guard name != nil || identifier != nil || iconData != nil || pluginEdit != nil || !pluginPlan.isEmpty else {
                try fm.copyItem(at: ipaURL, to: outputURL)
                return
            }
            let archive = try Archive(url: ipaURL, accessMode: .read)
            let encoding = IPAArchivePathPolicy.selectEncoding(
                utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: limits.maximumMetadataSize
            )
            let expanded = try validate(archive, pathEncoding: encoding)
            let bytes = (try fm.attributesOfItem(atPath: ipaURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
            try validateFreeSpace(expandedBytes: expanded, ipaBytes: bytes, at: workspaceRoot)
            let cacheFingerprint = SigningWorkspaceCache.sourceFingerprint(of: ipaURL)
            let restored = cacheFingerprint.map {
                SigningWorkspaceCache.restore(fingerprint: $0, into: workspaceRoot)
            } ?? false
            if !restored {
                _ = try extractSigningArchive(at: ipaURL, to: workspaceRoot, pathEncoding: encoding,
                                              onProgress: nil, extractionProgress: extractionProgress)
            }
            try Task.checkCancellation()
            let payload = workspaceRoot.appendingPathComponent("Payload", isDirectory: true)
            let apps = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
                .filter {
                    $0.pathExtension.lowercased() == "app"
                        && !IPAArchivePathPolicy.isPackagingMetadata($0.lastPathComponent)
                }
            guard apps.count == 1, let app = apps.first else {
                throw Self.signingFailure(reason: "IPA 中未找到唯一的主应用。", code: "SEAL-SIGN-401")
            }
            if !restored, let cacheFingerprint {
                SigningWorkspaceCache.store(treeAt: workspaceRoot, fingerprint: cacheFingerprint)
            }
            let pluginInventory: IPAPluginArtifactInventory?
            if !pluginPlan.isEmpty {
                try pluginPlan.apply(to: app, ipa: ipaURL, targetBundleIdentifier: identifier)
                pluginInventory = try IPAPluginEdit.artifactInventory(
                    at: app, removedPaths: pluginPlan.removals, expectedAdditions: pluginPlan.additions.map(\.name)
                )
            } else {
                pluginInventory = nil
            }
            if let identifier {
                try rewriteBundleReferences(in: app, original: self.bundleIdentifier(at: app),
                                            identifier: identifier, includesIdentifiers: true)
            }
            if let pluginEdit { try pluginEdit.apply(to: app) }
            if let name { try updateDisplayName(at: app, to: name) }
            if let iconData { try replacePrimaryAppIcon(at: app, imageData: iconData) }
            try Task.checkCancellation()
            // 分享归档保留 Payload 和同级资源，并沿用签名的单遍写入策略。
            let entries = try fm.subpathsOfDirectory(atPath: workspaceRoot.path)
            if Self.canUseStreamingWriter(payloadRoot: workspaceRoot, subPaths: entries, prefix: "") {
                try Self.writeIPAUsingStreamingWriter(
                    payloadRoot: workspaceRoot, subPaths: entries, to: outputURL, prefix: ""
                )
            } else {
                try Self.writeIPAUsingZIPFoundation(
                    payloadRoot: workspaceRoot, subPaths: entries, to: outputURL,
                    onProgress: nil, includesRoot: false
                )
            }
            try Task.checkCancellation()
            if let pluginInventory {
                try IPAPluginEdit.validateEditedArchive(expected: pluginInventory, at: outputURL)
            }
        } catch {
            try? fm.removeItem(at: outputURL)
            throw error
        }
    }

    private func rewriteBundleReferences(
        in appURL: URL, original: String, identifier: String, includesIdentifiers: Bool
    ) throws {
        guard identifier != original else { return }
        // 关联的扩展、Watch 与 Clip 同步父标识，其他字符串（例如 URL scheme）保持原样。
        var keys: Set<String> = [
            "WKCompanionAppBundleIdentifier", "WKAppBundleIdentifier", "NSAppClipParentApplicationIdentifiers"
        ]
        if includesIdentifiers { keys.insert("CFBundleIdentifier") }
        func rewrite(_ value: Any, identifierValue: Bool = false) -> Any {
            if let text = value as? String, identifierValue {
                if text == original { return identifier }
                if identifier.hasPrefix(original + "."),
                   text == identifier || text.hasPrefix(identifier + ".") { return text }
                if text.hasPrefix(original + ".") { return identifier + text.dropFirst(original.count) }
            }
            if let dictionary = value as? [String: Any] {
                return dictionary.reduce(into: [String: Any]()) { result, pair in
                    result[pair.key] = rewrite(pair.value, identifierValue: keys.contains(pair.key))
                }
            }
            if let array = value as? [Any] { return array.map { rewrite($0, identifierValue: identifierValue) } }
            return value
        }
        guard let enumerator = FileManager.default.enumerator(at: appURL, includingPropertiesForKeys: nil) else {
            throw CocoaError(.fileReadUnknown)
        }
        for case let url as URL in enumerator where url.lastPathComponent == "Info.plist" {
            try Task.checkCancellation()
            let bundle = url.deletingLastPathComponent()
            let bundleExtension = bundle.pathExtension.lowercased()
            guard bundleExtension == "app" || bundleExtension == "appex"
                    || bundle.lastPathComponent == "com.apple.WatchPlaceholder" else { continue }
            let data = try Data(contentsOf: url)
            var format = PropertyListSerialization.PropertyListFormat.binary
            guard let info = try PropertyListSerialization.propertyList(from: data, format: &format) as? [String: Any],
                  var updated = rewrite(info) as? [String: Any],
                  !NSDictionary(dictionary: info).isEqual(to: updated) else { continue }
            if includesIdentifiers, let prior = info["CFBundleIdentifier"] as? String,
               prior != updated["CFBundleIdentifier"] as? String {
                updated["ALTBundleID"] = IPAPluginEdit.savedIdentifier(info) ?? prior
            }
            try PropertyListSerialization.data(fromPropertyList: updated, format: format, options: 0)
                .write(to: url, options: .atomic)
        }
    }

    /// Extract an unmodified Guest into a caller-owned, empty staging directory.
    /// Unlike signing or plugin editing, this never uses the shared workspace cache.
    func unpackGuestWorkspace(from ipa: URL, to directory: URL) throws {
        let fm = FileManager.default
        let properties = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard properties.isDirectory == true, properties.isSymbolicLink == false,
              try fm.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw CocoaError(.fileWriteFileExists)
        }
        let archive = try Archive(url: ipa, accessMode: .read)
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: limits.maximumMetadataSize
        )
        // Guest bundles commonly carry in-bundle symlinks (framework
        // Versions/Current etc.); the signing pipeline rejects them
        // because it repackages, but a guest is loaded in place, so
        // safe relative symlinks resolving inside the workspace are
        // recreated verbatim. Rejecting them made every such guest
        // fail preparation within a second (SEAL-SIGN-403).
        let expanded = try validate(archive, pathEncoding: encoding, allowSafeSymlinks: true)
        let bytes = (try fm.attributesOfItem(atPath: ipa.path)[.size] as? NSNumber)?.uint64Value ?? 0
        // Guest peak is the expanded tree only: no output IPA is
        // produced, so the signing formula (expanded + ipa + 300MB)
        // over-rejects on nearly-full devices.
        try validateFreeSpace(
            expandedBytes: expanded, ipaBytes: bytes, at: directory, guestWorkspace: true)
        _ = try extractSigningArchive(at: ipa, to: directory, pathEncoding: encoding,
                                      onProgress: nil, allowSafeSymlinks: true)
    }

    func unpackPluginWorkspace(from ipa: URL, to directory: URL) throws {
        let fm = FileManager.default
        let archive = try Archive(url: ipa, accessMode: .read)
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: limits.maximumMetadataSize
        )
        let expanded = try validate(archive, pathEncoding: encoding)
        let bytes = (try fm.attributesOfItem(atPath: ipa.path)[.size] as? NSNumber)?.uint64Value ?? 0
        try validateFreeSpace(expandedBytes: expanded, ipaBytes: bytes, at: directory.deletingLastPathComponent())
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let fingerprint = SigningWorkspaceCache.sourceFingerprint(of: ipa)
        if let fingerprint, SigningWorkspaceCache.restore(fingerprint: fingerprint, into: directory) { return }
        _ = try extractSigningArchive(at: ipa, to: directory, pathEncoding: encoding, onProgress: nil)
        _ = try IPAPluginEdit.workspaceApp(in: directory)
        if let fingerprint { SigningWorkspaceCache.store(treeAt: directory, fingerprint: fingerprint) }
    }

    func prepare(
        ipaURL: URL,
        workspaceRoot: URL,
        originalBundleID: String,
        teamID: String,
        targetMainBundleID: String? = nil,
        preferredDisplayName: String? = nil,
        preferredIconData: Data? = nil,
        purpose: PreparePurpose = .signing,
        signingSource: SealInstalledAppMarker.SigningSource = .appleID,
        signingCertificateSerial: String? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> PreparedSigningWorkspace {
        // 使用 ZIPFoundation 按条目流式解压，保留重复路径的安全归一处理；先校验归档元数据，
        // 并在写入前检查可用空间、路径越界与符号链接。
        let archive = try Archive(url: ipaURL, accessMode: .read)
        let pathEncoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive,
            defaultArchive: archive,
            maximumMetadataSize: limits.maximumMetadataSize
        )
        let expandedBytes = try validate(archive, pathEncoding: pathEncoding)

        let fileManager = FileManager.default
        try? fileManager.removeItem(at: workspaceRoot)
        try fileManager.createDirectory(
            at: workspaceRoot,
            withIntermediateDirectories: true
        )
        // ⚠️ **在真正解压之前**按解压后体积判一次空间（2026-09-18，见 helper 的注释）。
        // 放在 `createDirectory` 之后是因为要拿 workspaceRoot 所在卷的可用空间。
        // 压缩体积取**文件系统里的 IPA 大小**（而不是 `Entry.compressedSize` ——
        // 那个字段在本仓从未被使用过，无法确认这个 ZIPFoundation 版本有没有它）。
        let ipaBytes = ((try? fileManager.attributesOfItem(atPath: ipaURL.path))?[.size] as? NSNumber)
            .map { UInt64(max(0, $0.int64Value)) } ?? 0
        let required = Self.requiredTemporarySpace(expandedBytes: expandedBytes, ipaBytes: ipaBytes)
        let free = SealStorageBudget.available(at: workspaceRoot)
        onProgress?("解压前：" + SealStorageBudget.snapshot(available: free, required: required))
        try SealStorageBudget.check(available: free, required: required, code: "SEAL-SIGN-406")
        // ⚠️ **解压单独计时**（2026-09-18 真机，构建 133）：抖音的 `prepare` 整体 **118 秒**，
        // 而它内部有**四次全树遍历**（解压 / 结构改写 / 瘦身 arm64e / 归一化）
        // ⇒ 不拆开就不知道 118 秒花在哪一段，「优化大包签名」只能靠猜。
        //
        // 只测**解压**这一段（调用方拿总耗时减一下就是「其余」）：
        // 两个数就足以定方向 —— 解压 ≈118 秒 ⇒ 瓶颈在解压；解压只有十几秒 ⇒ 瓶颈在遍历。
        // 刻意**不**在 `prepare` 里插五个计时点：本机无编译器，改动面越小越安全。
        let unzipStartedAt = Date()
        do {
            // 解压结果缓存（2026-11-24，用户需求「准备应用根治」）：完整重签同一源 IPA
            // 时跳过全量解压（真机：RDR 2.88 GB 解压 67 秒）。只服务 `.signing`
            //（`layoutOnly` 本来就免重活）；缓存的是**未做任何签名改写**的原始树，
            // 签名相关改写永远在本次工作区现做 ⇒ 判据与直解完全一致。
            // 指纹不一致 / 空间不足 / 任何失败都静默回落全量解压（见缓存类型注释）。
            let cacheFingerprint = purpose == .signing
                ? SigningWorkspaceCache.sourceFingerprint(of: ipaURL)
                : nil
            let restoredFromCache = cacheFingerprint.map {
                SigningWorkspaceCache.restore(fingerprint: $0, into: workspaceRoot)
            } ?? false
            if restoredFromCache {
                onProgress?("源包内容指纹一致，复用上次的解压结果")
            }
            let archiveNormalizationNotes: [String] = restoredFromCache
                ? []
                : try extractSigningArchive(
                    at: ipaURL,
                    to: workspaceRoot,
                    pathEncoding: pathEncoding,
                    onProgress: onProgress
                )
            try Task.checkCancellation()
            let outputBudget = SealStorageBudget.required(expanded: 0, package: purpose == .signing ? ipaBytes : 0)
            let remaining = SealStorageBudget.available(at: workspaceRoot)
            onProgress?("解压后：" + SealStorageBudget.snapshot(available: remaining, required: outputBudget))
            try SealStorageBudget.check(available: remaining, required: outputBudget, code: "SEAL-SIGN-406")
            let unzipSeconds = Date().timeIntervalSince(unzipStartedAt)

            let payloadURL = workspaceRoot.appending(
                path: "Payload",
                directoryHint: .isDirectory
            )
            let appURLs = try fileManager.contentsOfDirectory(
                at: payloadURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension.lowercased() == "app" }
            guard appURLs.count == 1, let appURL = appURLs.first else {
                throw Self.signingFailure(
                    reason: "未在 \(payloadURL.path) 下找到唯一的主应用（.app）。",
                    code: "SEAL-SIGN-401"
                )
            }
            // 主应用结构校验通过后才入槽（坏包不入缓存）；APFS 同卷克隆，秒级、CoW 隔离，
            // 后续对本工作区的签名改写不会污染缓存原件。
            if !restoredFromCache, let cacheFingerprint {
                SigningWorkspaceCache.store(treeAt: workspaceRoot, fingerprint: cacheFingerprint)
            }

            let pluginPlan = purpose == .signing ? try IPAPluginPlan.read(for: ipaURL) : IPAPluginPlan()
            if !pluginPlan.removals.isEmpty {
                onProgress?("正在应用插件改动")
                try IPAPluginEdit.removeLibraries(pluginPlan.removals, from: appURL)
            }

            let mappedMain = bundleIDMapper.mainBundleID(
                original: originalBundleID,
                teamID: teamID,
                requested: targetMainBundleID
            )
            var mappings = [originalBundleID: mappedMain]
            let rewriteStartedAt = Date()
            try updateBundleIdentifier(at: appURL, to: mappedMain)
            if purpose == .signing {
                try removeDeviceThinningWhitelist(at: appURL)
                try mutateInfoPlist(at: appURL.appending(path: "Info.plist")) { info in
                    // Both signing modes use this workspace. Expose only this app's Documents.
                    IPAVersionMetadata.normalize(&info)
                    info["UIFileSharingEnabled"] = true
                    info["LSSupportsOpeningDocumentsInPlace"] = true
                }
            }
            // 对齐 SideStore 官方：添加新 Bundle ID 对应的 URL Scheme（保留原始 scheme 不变）
            try updateURLSchemes(in: appURL, originalBundleID: originalBundleID, newBundleID: mappedMain)
            // 对齐 SideStore：添加已安装应用 UTI
            if purpose == .signing {
                try setInstalledAppMarker(
                    in: appURL, bundleID: mappedMain, source: signingSource,
                    certificateSerial: signingCertificateSerial
                )
            }
            if let preferredDisplayName = normalizedDisplayName(preferredDisplayName) {
                try updateDisplayName(at: appURL, to: preferredDisplayName)
            }
            if let preferredIconData {
                try replacePrimaryAppIcon(at: appURL, imageData: preferredIconData)
            }

            var removedAppClip = false
            if purpose == .signing {
                removedAppClip = try removePhoneOnlyComponents(in: appURL)
            } else {
                try rejectUnsupportedBundles(in: appURL)
            }
            try rewriteWatchPlaceholderIdentifiers(in: appURL, originalMain: originalBundleID, mappedMain: mappedMain)
            try rewriteBundleReferences(in: appURL, original: originalBundleID, identifier: mappedMain,
                                        includesIdentifiers: false)

            // 清理 ESign 等其它签名工具留下的注入脚本/标记残留（容错，不阻断签名）。
            removeThirdPartyInjectionArtifacts(in: appURL)

            // 移除空的 Frameworks/PlugIns 目录。
            // installd 的 bundle discovery 会按主二进制声明的 LC_RPATH 扫描这些目录；
            // 源包（ESign 类工具）常保留"空 Frameworks/"目录条目（framework 散落在
            // .app 根、经 @executable_path 加载），iOS 18 installd 枚举空目录时抛
            // APIInternalError("Failed to discover bundles in directory .../Frameworks")。
            // 两个目录均为可选目录：不存在时 installd 直接跳过（与标准 Xcode 产物一致），
            // 有真实内容的目录原样保留。
            try removeEmptyOptionalDirectories(in: appURL)
            let rewriteSeconds = Date().timeIntervalSince(rewriteStartedAt)

            // 大 IPA 优化：剥离 arm64e 架构，只保留 arm64（iOS 设备均为 arm64）。
            // 按 offset/size 字节级切出 arm64 slice，副本内部签名偏移依然有效，
            // 后续统一由上游签名器（`SideSign` → `CodeSignKit`）重签。
            //
            // ⚠️ **`layoutOnly` 跳过**（2026-09-26）：这一步只为「产物能装能跑」服务，
            // 而 profile-only 续签不产出新 IPA ⇒ 纯浪费（2–5 秒）。
            // 它**不碰** `Info.plist` 与 entitlements ⇒ 跳过后
            // `provisioningProfiles` 看到的东西一模一样 ✓（见 `PreparePurpose` 的三条推导）。
            let stripStartedAt = Date()
            if purpose == .signing {
                try stripArm64eArchitecture(in: appURL)
            }
            let stripSeconds = Date().timeIntervalSince(stripStartedAt)

            // ESign 布局归一化：把散落在 .app 根的 .framework/.dylib 移入 Frameworks/，
            // 并将 Mach-O 中对应的 @executable_path/<name> 引用就地改写为 @rpath/<name>。
            // 真机日志闭环：这种非标准布局在 iOS 18 installd 的 bundle discovery
            // （MIBundle bundlesInParentBundle:subDirectory:"Frameworks"）上必败：
            // APIInternalError("Failed to discover bundles in directory .../Frameworks")。
            // 归一化后与标准 Xcode/LiveContainer 布局完全一致。
            //
            // ⚠️ **`layoutOnly` 跳过**（2026-09-26）—— 这是 `prepare` 里**最贵的一步**：
            // 根目录存在 `.framework` / `.dylib` 时它会**遍历全树**并逐文件做字节级预扫描
            //（抖音全树 1.46 GB ⇒ 实测 **30–35 秒**），而它同样只为「产物能装能跑」服务 ✓。
            // 跳过后 `provisioningProfiles` 看到的东西不变：扩展集合取自 `PlugIns/*.appex`
            //（上游 `ALTApplication.loadExtensions()`），与根目录的 `.framework` / `.dylib`
            // 无关 ⇒ 集合一致 ✓（见 `PreparePurpose` 的三条推导）。
            let normalizeStartedAt = Date()
            if purpose == .signing {
                try normalizeRootFrameworksIntoFrameworksDirectory(in: appURL)
            }

            if !pluginPlan.additions.isEmpty {
                onProgress?("正在应用插件改动")
                try pluginPlan.applyAdditions(to: appURL, ipa: ipaURL, targetBundleIdentifier: mappedMain,
                                              originalBundleIdentifier: originalBundleID)
            }

            let extensionURLs = try appExtensionURLs(in: appURL)
            for extensionURL in extensionURLs {
                try Task.checkCancellation()
                let original = try bundleIdentifier(at: extensionURL)
                let mapped = bundleIDMapper.extensionBundleID(
                    original: original,
                    originalMainBundleID: originalBundleID,
                    mappedMainBundleID: mappedMain
                )
                try updateBundleIdentifier(at: extensionURL, to: mapped)
                if purpose == .signing {
                    try removeDeviceThinningWhitelist(at: extensionURL)
                    let mainData = try Data(contentsOf: appURL.appending(path: "Info.plist"))
                    let mainInfo = try PropertyListSerialization.propertyList(from: mainData, format: nil) as? [String: Any] ?? [:]
                    try mutateInfoPlist(at: extensionURL.appending(path: "Info.plist")) { info in
                        info["CFBundleShortVersionString"] = IPAVersionMetadata.text(info["CFBundleShortVersionString"])
                            ?? IPAVersionMetadata.text(mainInfo["CFBundleShortVersionString"]) ?? "1.0"
                        info["CFBundleVersion"] = IPAVersionMetadata.text(info["CFBundleVersion"])
                            ?? IPAVersionMetadata.text(mainInfo["CFBundleVersion"]) ?? "1"
                    }
                }
                mappings[original] = mapped
            }
            // 移除旧的 _CodeSignature 目录（不修改 Mach-O 里的 LC_CODE_SIGNATURE）。
            // Mach-O 的旧签名/未签名状态统一交给上游签名器（`SideSign` → `CodeSignKit`）处理：有 LC_CODE_SIGNATURE
            // 时按旧 dataoff 干净截断重签，无签名时用 load-command 空闲区插入新签名。
            // 对齐官方 SideStore/zsign：这里不做任何 ad-hoc 预处理——预处理反而会残留旧
            // 签名 blob、抹掉原始 entitlements、漏平移 chained-fixups 数据偏移，导致闪退。
            try removeOldSignatures(in: appURL)
            let normalizeSeconds = Date().timeIntervalSince(normalizeStartedAt)

            let inventory = if pluginPlan.isEmpty {
                nil as IPAPluginArtifactInventory?
            } else {
                try IPAPluginEdit.artifactInventory(
                    at: appURL, removedPaths: pluginPlan.removals,
                    expectedAdditions: pluginPlan.additions.map(\.name)
                )
            }
            return PreparedSigningWorkspace(
                rootURL: workspaceRoot,
                payloadURL: payloadURL,
                appURL: appURL,
                mappedMainBundleID: mappedMain,
                bundleIDMappings: mappings,
                removedAppClip: removedAppClip,
                archiveNormalizationNotes: archiveNormalizationNotes,
                unzipSeconds: unzipSeconds,
                rewriteSeconds: rewriteSeconds,
                stripSeconds: stripSeconds,
                normalizeSeconds: normalizeSeconds,
                pluginInventory: inventory
            )
        } catch {
            try? fileManager.removeItem(at: workspaceRoot)
            throw error
        }
    }

    /// ZIPFoundation 的 `unzipItem` 遇到重复文件路径会直接抛 Cocoa 516，导致一些
    /// 第三方重打包的 IPA（例如 ZIP 中重复写入 GTA5.app 路径）在签名前就失败。
    /// 这里仍逐条流式解压并逐项校验 CRC；重复普通文件按 ZIP 顺序保留最后一项，
    /// 作为目录祖先的路径始终保留为目录，防止归档里的同名文件覆盖应用包目录。
    private func extractSigningArchive(
        at archiveURL: URL,
        to destinationURL: URL,
        pathEncoding: IPAArchivePathEncoding,
        onProgress: (@Sendable (String) -> Void)?,
        extractionProgress: Progress? = nil,
        allowSafeSymlinks: Bool = false
    ) throws -> [String] {
        let archive = try Archive(
            url: archiveURL,
            accessMode: .read,
            pathEncoding: pathEncoding.foundationEncoding
        )
        let fileManager = FileManager.default
        var requiredDirectoryPaths = Set<String>()
        for entry in archive {
            let path = normalizedArchiveEntryPath(pathEncoding.path(for: entry))
            let components = path.split(separator: "/")
            guard components.count > 1 else { continue }
            for count in 1..<components.count {
                requiredDirectoryPaths.insert(components.prefix(count).joined(separator: "/"))
            }
        }

        let rootPath = destinationURL.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var notes = [String]()
        var notedPaths = Set<String>()

        for entry in archive {
            try Task.checkCancellation()
            if extractionProgress?.isCancelled == true { throw CancellationError() }
            let rawPath = pathEncoding.path(for: entry)
            guard let path = ArchivePathValidator.normalizedArchivePath(rawPath),
                  entry.type != .symlink || allowSafeSymlinks else {
                throw Self.signingFailure(
                    reason: "IPA 包含不安全路径：\(rawPath)。",
                    code: "SEAL-SIGN-403"
                )
            }
            // A root dot entry (`.` / `./`) names the destination
            // directory itself; consume it for CRC and skip writing.
            if path.isEmpty {
                do {
                    let checksum = try archive.extract(entry, consumer: { _ in })
                    guard checksum == entry.checksum else {
                        throw ZIPFoundation.Archive.ArchiveError.invalidCRC32
                    }
                } catch let archiveError as ZIPFoundation.Archive.ArchiveError {
                    if case .invalidCRC32 = archiveError {
                        throw ImportFailure(
                            title: "IPA 校验失败",
                            reason: "IPA 内部数据校验未通过，文件可能不完整或已损坏。Seal 尚未生成签名包。",
                            recovery: "从原来源重新完整获取 IPA 后再导入；签名前确保剩余空间满足提示。",
                            code: "SEAL-SIGN-407"
                        )
                    }
                    throw archiveError
                }
                continue
            }
            // Finder 的资源分叉和目录缓存不属于应用内容，签名前即可丢弃。
            guard !IPAArchivePathPolicy.isPackagingMetadata(path) else { continue }
            // Derive the target lexically from the standardized root.
            // standardizedFileURL resolves symlinks (e.g. /private/var
            // vs /var in the App Group container) for the existing root
            // but not for a not-yet-created child, so standardizing the
            // child separately made the prefix check reject the very
            // first entry (Payload/. on device) in both 1.1.16/1.1.17.
            // `path` is already normalized (no dot/dotdot/absolute), so
            // lexical derivation cannot escape the root.
            let targetURL = URL(fileURLWithPath: rootPath, isDirectory: true)
                .appendingPathComponent(path)
            guard targetURL.path.hasPrefix(rootPrefix) else {
                throw Self.signingFailure(
                    reason: "IPA 路径超出解压目录：\(rawPath)（规范化：\(path)）。",
                    code: "SEAL-SIGN-403"
                )
            }

            // 若 ZIP 把实际目录（如 Payload/GTA5.app）误标成普通文件，且包内还有
            // 该路径的子项，则跳过这条冲突记录，后续子项会安全创建目录结构。
            if entry.type == .file, requiredDirectoryPaths.contains(path) {
                if notedPaths.insert(path).inserted {
                    notes.append("保留目录 \(path)，跳过同路径文件项")
                }
                do {
                    // 即使该冲突项不会写入文件系统，也要完整消费数据并验证 CRC，
                    // 避免损坏的 ZIP 条目因被跳过而绕过完整性检查。
                    let checksum = try archive.extract(entry, consumer: { _ in })
                    guard checksum == entry.checksum else {
                        throw ZIPFoundation.Archive.ArchiveError.invalidCRC32
                    }
                } catch let archiveError as ZIPFoundation.Archive.ArchiveError {
                    if case .invalidCRC32 = archiveError {
                        throw ImportFailure(
                            title: "IPA 校验失败",
                            reason: "IPA 内部数据校验未通过，文件可能不完整或已损坏。Seal 尚未生成签名包。",
                            recovery: "从原来源重新完整获取 IPA 后再导入；签名前确保剩余空间满足提示。",
                            code: "SEAL-SIGN-407"
                        )
                    }
                    throw archiveError
                }
                continue
            }

            if entry.type == .symlink {
                // Only reachable when allowSafeSymlinks (guest unpack).
                // Target must be relative, bounded, and resolve inside
                // the workspace; anything else stays rejected.
                var targetData = Data()
                _ = try archive.extract(entry, consumer: { chunk in
                    if targetData.count <= 4096 { targetData.append(chunk) }
                })
                guard targetData.count <= 4096,
                      let linkTarget = String(data: targetData, encoding: .utf8),
                      !linkTarget.isEmpty, !linkTarget.hasPrefix("/") else {
                    throw Self.signingFailure(
                        reason: "IPA 包含不安全的符号链接：\(path)。",
                        code: "SEAL-SIGN-403"
                    )
                }
                // Lexical resolution, same asymmetry as above: walk
                // components from the link's parent inside the root.
                var resolvedComponents = Array(path.split(separator: "/").dropLast())
                var escapes = false
                for component in linkTarget.split(separator: "/", omittingEmptySubsequences: true) {
                    if component == "." { continue }
                    if component == ".." {
                        if resolvedComponents.isEmpty { escapes = true; break }
                        resolvedComponents.removeLast()
                    } else {
                        resolvedComponents.append(component)
                    }
                }
                guard escapes == false else {
                    throw Self.signingFailure(
                        reason: "IPA 符号链接指向解压目录之外：\(path)。",
                        code: "SEAL-SIGN-403"
                    )
                }
                try fileManager.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                if (try? fileManager.destinationOfSymbolicLink(atPath: targetURL.path)) != nil
                    || fileManager.fileExists(atPath: targetURL.path) {
                    try fileManager.removeItem(at: targetURL)
                }
                try fileManager.createSymbolicLink(
                    atPath: targetURL.path, withDestinationPath: linkTarget)
                continue
            }

            if fileManager.fileExists(atPath: targetURL.path) {
                var isDirectory = ObjCBool(false)
                guard fileManager.fileExists(atPath: targetURL.path, isDirectory: &isDirectory) else {
                    continue
                }
                switch entry.type {
                case .directory:
                    if !isDirectory.boolValue {
                        try fileManager.removeItem(at: targetURL)
                        if notedPaths.insert(path).inserted {
                            notes.append("路径 \(path) 已按目录项处理")
                        }
                    }
                case .file:
                    if isDirectory.boolValue {
                        let children = (try? fileManager.contentsOfDirectory(atPath: targetURL.path)) ?? []
                        guard children.isEmpty else {
                            throw Self.signingFailure(
                                reason: "IPA 路径同时包含非空目录和同名文件：\(path)。",
                                code: "SEAL-SIGN-408"
                            )
                        }
                        try fileManager.removeItem(at: targetURL)
                    } else {
                        try fileManager.removeItem(at: targetURL)
                        if notedPaths.insert(path).inserted {
                            notes.append("重复文件 \(path) 已按 ZIP 后项处理")
                        }
                    }
                case .symlink:
                    throw Self.signingFailure(
                        reason: "IPA 包含不支持的符号链接：\(path)。",
                        code: "SEAL-SIGN-403"
                    )
                }
            }

            let shouldReportProgress = entry.uncompressedSize >= 128 * 1_024 * 1_024
            let extractionStartedAt = Date()
            if shouldReportProgress {
                onProgress?("解压大文件开始：\(path)，\(entry.uncompressedSize / 1_048_576) MB")
            }
            do {
                if extractionProgress?.isCancelled == true { throw CancellationError() }
                let checksum = try archive.extract(entry, to: targetURL, progress: extractionProgress)
                guard checksum == entry.checksum else {
                    throw ZIPFoundation.Archive.ArchiveError.invalidCRC32
                }
                if shouldReportProgress {
                    let availableMB = Int(os_proc_available_memory()) / 1_048_576
                    onProgress?(
                        "解压大文件完成：\(path)，耗时 \(Int(Date().timeIntervalSince(extractionStartedAt))) 秒，"
                            + "可用内存约 \(availableMB) MB"
                    )
                }
            } catch let archiveError as ZIPFoundation.Archive.ArchiveError {
                if case .invalidCRC32 = archiveError {
                    throw ImportFailure(
                        title: "IPA 校验失败",
                        reason: "IPA 内部数据校验未通过，文件可能不完整或已损坏。Seal 尚未生成签名包。",
                        recovery: "从原来源重新完整获取 IPA 后再导入；签名前确保剩余空间满足提示。",
                        code: "SEAL-SIGN-407"
                    )
                }
                throw archiveError
            }
        }
        return notes
    }

    private func normalizedArchiveEntryPath(_ path: String) -> String {
        ArchivePathValidator.normalizedArchivePath(path)
            ?? path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    /// 打包：逐条目选择压缩方法，并用单遍归档写入（2026-10-26）。
    ///
    /// 🔴 为什么不再直接用 `FileManager.zipItem(compressionMethod:)`：
    /// ZIPFoundation 0.9.20 把**同一个** `compressionMethod` 透传给循环里的每个条目
    ///（`FileManager+ZIP.swift` 的 `zipItem` 是常量参数），
    /// 而逐个 `Archive.addEntry` 会在每次追加时复制并重写不断增长的中央目录，
    /// 5000 多个文件会造成二次增长的目录写入量 ✗
    /// ⇒ 对**已经压过**的载荷（png / jpg / mp4 / `Assets.car` / 各种归档）再 deflate 一遍
    /// 是纯浪费 CPU（几乎压不动体积，却要付一整遍压缩的时间）✗。
    ///
    /// ⇒ 默认使用 SideSign 单遍写入器：逐个流式写文件，最后只写一次中央目录。
    /// 超过经典 ZIP 容量限制时回退到 ZIPFoundation 的 ZIP64 兼容路径。
    ///
    /// ⚠️ 仍然坚持「未压缩类型必须显式 deflate」这条既有结论：`zipItem` 的**默认**是
    /// `.none`（store 不压缩），而 iOS installd / CoreDevice 对 store-mode ZIP 兼容性差，
    /// 大文件/非标准结构 IPA 会在定位/解压阶段失败并误报 `MissingPackagePath`。
    /// 真机可用的 jas 与爱思/AltStore/SideStore 标准 IPA 也都以 deflate 为主。
    /// ⇒ 已压缩类型继续 store，其余继续 deflate；单遍写入不会改变这条兼容策略 ✓。
    func package(
        _ workspace: PreparedSigningWorkspace,
        outputURL: URL,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws {
        try Self.writeIPA(from: workspace.payloadURL, to: outputURL, onProgress: onProgress)
    }

    /// 把一个「IPA 根目录」（内含 `Payload/`）打成 IPA —— **打包逻辑的唯一实现** ✓。
    ///
    /// ⚠️ 必须是 `static` + `internal`：`SelfAppRegistrar`（自替换路径）也要打同样的包，
    /// 若它自己再抄一份 `zipItem` 调用，就会出现「两条打包链路、压缩策略不一致」✗ ——
    /// 这正是本项要修的病根（一条改了、另一条没改）。
    static func writeIPA(
        from payloadURL: URL,
        to outputURL: URL,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: outputURL)
        var subPaths = try fileManager.subpathsOfDirectory(atPath: payloadURL.path).filter { path in
            // 兼容旧解压缓存，并保留签名后主应用目录内的原始字节。
            guard let root = path.split(separator: "/").first else { return true }
            return !IPAArchivePathPolicy.isPackagingMetadata(String(root))
        }
        // 与 `zipItem` 一致：为根目录本身补一条条目（保留它的文件属性）✓
        subPaths.append("")

        if canUseStreamingWriter(payloadRoot: payloadURL, subPaths: subPaths) {
            do {
                try writeIPAUsingStreamingWriter(
                    payloadRoot: payloadURL,
                    subPaths: subPaths,
                    to: outputURL
                )
                return
            } catch {
                try? fileManager.removeItem(at: outputURL)
                throw error
            }
        }

        // SideSign's single-pass writer currently uses classic ZIP fields. Keep ZIPFoundation
        // as the compatibility path for archives that need ZIP64; normal iOS app bundles stay
        // on the streaming path above.
        onProgress?("归档路线：ZIP64 兼容路径，条目 \(subPaths.count)，统一文件缓存已针对大文件关闭")
        try writeIPAUsingZIPFoundation(
            payloadRoot: payloadURL,
            subPaths: subPaths,
            to: outputURL,
            onProgress: onProgress
        )
    }

    private static func writeIPAUsingStreamingWriter(
        payloadRoot: URL,
        subPaths: [String],
        to outputURL: URL,
        prefix: String = "Payload/"
    ) throws {
        let fileManager = FileManager.default
        let writer = try SideSign.Archive.Writer.create(at: outputURL)
        if !prefix.isEmpty {
            let rootAttributes = try fileManager.attributesOfItem(atPath: payloadRoot.path)
            let rootPermissions = (rootAttributes[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o755
            let rootModificationDate = (rootAttributes[.modificationDate] as? Date) ?? Date()
            try writer.writeFile(
                path: prefix,
                data: nil,
                permissions: rootPermissions,
                modificationDate: rootModificationDate
            )
        }

        for entryPath in subPaths where !entryPath.isEmpty {
            try Task.checkCancellation()
            let fileURL = payloadRoot.appendingPathComponent(entryPath)
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            let itemType = attributes[.type] as? FileAttributeType
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.uint32Value
                ?? (itemType == .typeDirectory ? 0o755 : 0o644)
            let modificationDate = (attributes[.modificationDate] as? Date) ?? Date()
            var archivePath = prefix + entryPath

            if itemType == .typeSymbolicLink {
                try writer.addSymbolicLink(at: fileURL, pathInZip: archivePath)
            } else if itemType == .typeDirectory {
                if !archivePath.hasSuffix("/") { archivePath += "/" }
                try writer.writeFile(
                    path: archivePath,
                    data: nil,
                    permissions: permissions,
                    modificationDate: modificationDate
                )
            } else {
                writer.setCompressLevel(
                    compressionMethod(forRelativePath: entryPath) == .deflate ? 1 : 0
                )
                try writer.addFile(at: fileURL, pathInZip: archivePath)
            }
        }

        try writer.close()
    }

    private static func canUseStreamingWriter(payloadRoot: URL, subPaths: [String], prefix: String = "Payload/") -> Bool {
        // The writer uses classic ZIP's 16/32-bit directory fields. Reserve margin for DEFLATE
        // expansion and ZIP headers so an archive that needs ZIP64 follows the old compatible path.
        guard subPaths.count < Int(UInt16.max) - 1 else { return false }
        let fileManager = FileManager.default
        var estimatedArchiveSize: UInt64 = 16 * 1_024 * 1_024

        for entryPath in subPaths {
            let archivePath = prefix + entryPath
            guard archivePath.utf8.count <= Int(UInt16.max) else { return false }
            if entryPath.isEmpty { continue }

            let fileURL = payloadRoot.appendingPathComponent(entryPath)
            guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path) else {
                return false
            }
            let itemType = attributes[.type] as? FileAttributeType
            let fileSize = itemType == .typeDirectory
                ? 0
                : max(0, (attributes[.size] as? NSNumber)?.int64Value ?? 0)
            let pathBytes = UInt64(archivePath.utf8.count + (itemType == .typeDirectory ? 1 : 0))
            let (entrySize, entryOverflow) = UInt64(fileSize)
                .addingReportingOverflow(pathBytes * 2 + 76)
            let (updatedSize, totalOverflow) = estimatedArchiveSize.addingReportingOverflow(entrySize)
            guard !entryOverflow, !totalOverflow, updatedSize < UInt64(UInt32.max) else {
                return false
            }
            estimatedArchiveSize = updatedSize
        }

        return true
    }

    private static func writeIPAUsingZIPFoundation(
        payloadRoot: URL,
        subPaths: [String],
        to outputURL: URL,
        onProgress: (@Sendable (String) -> Void)?,
        includesRoot: Bool = true
    ) throws {
        let archive = try Archive(url: outputURL, accessMode: .create)

        let directoryPrefix = includesRoot ? payloadRoot.lastPathComponent + "/" : ""
        let finalBaseURL = includesRoot ? payloadRoot.deletingLastPathComponent() : payloadRoot
        let largeEntryThreshold: Int64 = 128 * 1_024 * 1_024
        for entryPath in subPaths {
            try Task.checkCancellation()
            // ZIPFoundation appends the current central directory for every entry. Drain
            // Foundation autoreleases per entry so a large ZIP64 package does not retain the
            // repeated directory buffers until the whole archive has been written.
            try autoreleasepool {
                let sourceURL = payloadRoot.appendingPathComponent(entryPath)
                let sourceSize = ((try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                let shouldReportProgress = sourceSize >= largeEntryThreshold
                let startedAt = Date()
                if shouldReportProgress {
                    onProgress?("ZIP64 大文件开始：\(entryPath)，\(sourceSize / 1_048_576) MB")
                }
                try archive.addEntry(
                    with: directoryPrefix + entryPath,
                    relativeTo: finalBaseURL,
                    compressionMethod: compressionMethod(forRelativePath: entryPath),
                    bufferSize: 256 * 1_024
                )
                if shouldReportProgress {
                    let outputSize = ((try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                    let availableMB = Int(os_proc_available_memory()) / 1_048_576
                    onProgress?(
                        "ZIP64 大文件完成：\(entryPath)，归档 \(outputSize / 1_048_576) MB，耗时 \(Int(Date().timeIntervalSince(startedAt))) 秒，可用内存约 \(availableMB) MB"
                    )
                }
            }
        }
    }

    /// 该条目该用哪种压缩方法：**载荷本身已经是压缩格式 ⇒ store**，其余一律 deflate ✓。
    ///
    /// ⚠️ 名单只放**确定已压缩**的容器/编码 —— 宁可多压（浪费一点时间），
    /// 也不能漏压（漏压会把体积放大，而 IPA 体积直接决定上传与安装耗时）。
    /// ⚠️ 判据只用**扩展名**（不看内容）：目录条目在 `addEntry` 里本来就是空载荷，
    /// 走哪一支都一样 ✓。
    static func compressionMethod(forRelativePath path: String) -> CompressionMethod {
        let ext = (path as NSString).pathExtension.lowercased()
        return alreadyCompressedExtensions.contains(ext) ? .none : .deflate
    }

    /// 已经是压缩格式的文件类型。
    ///
    /// - 图像：PNG 的 IDAT / JPEG 的 DCT / HEIC / WebP / JPEG 2000 都是熵编码后的数据；
    /// - 音视频：AAC / MP3 / H.264·HEVC 帧同理；
    /// - `car`：`Assets.car` 是 Apple 的编译产物，内部已压过（**这是本项收益的大头**）；
    /// - `pak`：Unreal PAK 容器按块存储，可自行压缩/加密；整包再次 deflate 成本很高；
    /// - 字体容器：`woff` / `woff2` 自带压缩（`ttf` / `otf` **不在**名单里 —— 它们不压缩）；
    /// - 归档：zip / gzip / xz 等容器。
    static let alreadyCompressedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "jp2", "avif",
        "mp3", "m4a", "aac", "mp4", "m4v", "mov",
        "car", "pak",
        "woff", "woff2",
        "zip", "gz", "bz2", "xz", "7z", "rar", "tgz", "ipa", "jar", "dmg", "epub", "zst", "lz4", "br",
        "pdf"
    ]

    func clean(_ workspace: PreparedSigningWorkspace) {
        try? FileManager.default.removeItem(at: workspace.rootURL)
    }


    func signedBundleTargets(in workspace: PreparedSigningWorkspace) throws -> [SignedBundleTarget] {
        var targets = [
            SignedBundleTarget(
                bundleURL: workspace.appURL,
                bundleIdentifier: try bundleIdentifier(at: workspace.appURL),
                isMainApplication: true
            )
        ]
        for extensionURL in try appExtensionURLs(in: workspace.appURL) {
            targets.append(
                SignedBundleTarget(
                    bundleURL: extensionURL,
                    bundleIdentifier: try bundleIdentifier(at: extensionURL),
                    isMainApplication: false
                )
            )
        }
        return targets
    }

    /// 逐项校验路径安全，**并把解压后总量返回出去**。
    ///
    /// ⚠️ 返回值的用途是**判磁盘空间**（见 `validateFreeSpace`）——
    /// 不对 IPA 解压总量设 Seal 自定义上限。
    @discardableResult
    private func validate(
        _ archive: ZIPFoundation.Archive,
        pathEncoding: IPAArchivePathEncoding,
        allowSafeSymlinks: Bool = false
    ) throws -> UInt64 {
        var expandedSize: UInt64 = 0
        for entry in archive {
            let path = pathEncoding.path(for: entry)
            guard ArchivePathValidator.normalizedArchivePath(path) != nil,
                  entry.type != .symlink || allowSafeSymlinks else {
                throw Self.signingFailure(
                    reason: "IPA 包含不安全路径：\(path)。",
                    code: "SEAL-SIGN-403"
                )
            }
            let (sum, overflow) = expandedSize.addingReportingOverflow(entry.uncompressedSize)
            guard overflow == false else {
                throw Self.signingFailure(
                    reason: "IPA 解压后总大小无法安全计算。",
                    code: "SEAL-SIGN-402a"
                )
            }
            expandedSize = sum
        }
        return expandedSize
    }

    // Source IPA is already on disk. Budget extraction, output, and system headroom.
    static func requiredTemporarySpace(expandedBytes: UInt64, ipaBytes: UInt64) -> UInt64 {
        SealStorageBudget.required(expanded: expandedBytes, package: ipaBytes)
    }

    /// 按**解压后**体积估算签名这个 IPA 需要的临时空间（2026-09-18）。
    ///
    /// 供签名服务在**真正开始 `prepare` 之前**做前置判断 —— 用准确值，而不是
    /// 「压缩体积 × N」那种**两头都会错**的启发式：
    /// - 抖音（压缩比 ≈1.9×）：780MB × 4 = 3.32GB，而实际峰值 ≈3.0GB ⇒ **假警报**（挡住能签的机器）
    /// - 高压缩比的包：100MB × 4 = 600MB，而实际峰值 ≈1.7GB ⇒ **低估**（可能中途写满磁盘）
    ///
    /// 顺带跑一遍 `validate`（路径安全）⇒ 这些检查也提前到 `prepare`
    /// 之前暴露。代价只是多开一次 zip 读中央目录（毫秒级，不解压）。
    func requiredTemporarySpace(forIPAAt ipaURL: URL) throws -> UInt64 {
        let archive = try Archive(url: ipaURL, accessMode: .read)
        let pathEncoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive,
            defaultArchive: archive,
            maximumMetadataSize: limits.maximumMetadataSize
        )
        let expandedBytes = try validate(archive, pathEncoding: pathEncoding)
        let ipaBytes = ((try? FileManager.default.attributesOfItem(atPath: ipaURL.path))?[.size]
            as? NSNumber).map { UInt64(max(0, $0.int64Value)) } ?? 0
        return Self.requiredTemporarySpace(expandedBytes: expandedBytes, ipaBytes: ipaBytes)
    }

    private func validateFreeSpace(
        expandedBytes: UInt64,
        ipaBytes: UInt64,
        at workspaceRoot: URL,
        guestWorkspace: Bool = false
    ) throws {
        if guestWorkspace {
            // Guest peak is the expanded tree only (no output IPA);
            // the signing budget's system reserve would over-reject
            // on nearly-full devices. Unreadable free space passes:
            // the write itself will fail clearly if truly full.
            guard expandedBytes > 0,
                  let free = SealStorageBudget.available(at: workspaceRoot) else { return }
            try SealStorageBudget.check(
                available: free,
                required: SealStorageBudget.adding(expandedBytes, 100 * 1024 * 1024),
                code: "SEAL-SIGN-406")
            return
        }
        let total = Self.requiredTemporarySpace(expandedBytes: expandedBytes, ipaBytes: ipaBytes)
        try SealStorageBudget.check(available: SealStorageBudget.available(at: workspaceRoot),
                                    required: total, code: "SEAL-SIGN-406")
    }

    private func appExtensionURLs(in appURL: URL) throws -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var values: [URL] = []
        for case let url as URL in enumerator {
            if url.standardizedFileURL == appURL.appendingPathComponent("com.apple.WatchPlaceholder").standardizedFileURL,
               CodeSigner.isMetadataOnlyWatchPlaceholder(at: url) {
                enumerator.skipDescendants()
                continue
            }
            let resourceValues = try url.resourceValues(forKeys: Set(keys))
            if resourceValues.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard resourceValues.isDirectory == true else { continue }
            if url.pathExtension.lowercased() == "appex" {
                values.append(url)
                enumerator.skipDescendants()
            }
        }
        return values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func bundleIdentifier(at bundleURL: URL) throws -> String {
        let infoURL = bundleURL.appending(path: "Info.plist")
        let data = try Data(contentsOf: infoURL)
        let value = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        guard let info = value as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String,
              identifier.isEmpty == false else {
            throw Self.signingFailure(
                reason: "应用 Info.plist 中缺少有效的 CFBundleIdentifier（Bundle ID）。",
                code: "SEAL-SIGN-404b"
            )
        }
        return identifier
    }

    private func updateBundleIdentifier(
        at bundleURL: URL,
        to identifier: String
    ) throws {
        let infoURL = bundleURL.appending(path: "Info.plist")
        let data = try Data(contentsOf: infoURL)
        var format = PropertyListSerialization.PropertyListFormat.binary
        let value = try PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainersAndLeaves],
            format: &format
        )
        guard var info = value as? [String: Any] else {
            throw Self.signingFailure(
                reason: "应用 Info.plist 结构无效，无法修改 Bundle ID。",
                code: "SEAL-SIGN-404c"
            )
        }
        let originalIdentifier = info["CFBundleIdentifier"] as? String
        info["CFBundleIdentifier"] = identifier
        // 对齐 SideStore/AltStore：保留原始 Bundle ID 供运行时识别
        if let originalIdentifier, originalIdentifier.isEmpty == false {
            info["ALTBundleID"] = IPAPluginEdit.savedIdentifier(info) ?? originalIdentifier
        }
        // 对齐 AltStore：占位符，实际配对字符串由运行时注入
        info["ALTDevicePairingString"] = "<insert pairing file here>"
        info.removeValue(forKey: "DTXcode")
        info.removeValue(forKey: "DTXcodeBuild")
        let updated = try PropertyListSerialization.data(
            fromPropertyList: info,
            format: format,
            options: 0
        )
        try updated.write(to: infoURL, options: .atomic)
    }

    private func normalizedDisplayName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func updateDisplayName(at appURL: URL, to displayName: String) throws {
        try mutateInfoPlist(at: appURL.appending(path: "Info.plist")) { info in
            info["CFBundleDisplayName"] = displayName
            info["CFBundleName"] = displayName
        }

        let localizationURLs = (try? FileManager.default.contentsOfDirectory(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for localizationURL in localizationURLs where localizationURL.pathExtension == "lproj" {
            let stringsURL = localizationURL.appending(path: "InfoPlist.strings")
            guard FileManager.default.fileExists(atPath: stringsURL.path) else { continue }
            do {
                let data = try Data(contentsOf: stringsURL)
                var format = PropertyListSerialization.PropertyListFormat.openStep
                let value = try PropertyListSerialization.propertyList(
                    from: data,
                    options: [.mutableContainersAndLeaves],
                    format: &format
                )
                guard var strings = value as? [String: Any] else { continue }
                strings["CFBundleDisplayName"] = displayName
                strings["CFBundleName"] = displayName
                let updated = try PropertyListSerialization.data(
                    fromPropertyList: strings,
                    format: format == .openStep ? .xml : format,
                    options: 0
                )
                try updated.write(to: stringsURL, options: .atomic)
            } catch {
                // A malformed optional localization must not corrupt the IPA.
                continue
            }
        }
    }

    private func replacePrimaryAppIcon(at appURL: URL, imageData: Data) throws {
        guard let image = UIImage(data: imageData), image.size.width > 0, image.size.height > 0 else {
            throw Self.signingFailure(reason: "自定义 App 图标无法读取", code: "SEAL-CUSTOM-004")
        }

        let variants: [(name: String, pixels: CGFloat)] = [
            ("SealCustomIcon60@2x.png", 120),
            ("SealCustomIcon60@3x.png", 180),
            ("SealCustomIcon76@2x.png", 152),
            ("SealCustomIcon83.5@2x.png", 167)
        ]
        for variant in variants {
            let rendered = try renderedSquareIcon(image, pixels: variant.pixels)
            try rendered.write(to: appURL.appending(path: variant.name), options: .atomic)
        }

        try mutateInfoPlist(at: appURL.appending(path: "Info.plist")) { info in
            var phoneIcons = (info["CFBundleIcons"] as? [String: Any]) ?? [:]
            var phonePrimary = (phoneIcons["CFBundlePrimaryIcon"] as? [String: Any]) ?? [:]
            phonePrimary["CFBundleIconFiles"] = ["SealCustomIcon60"]
            phonePrimary.removeValue(forKey: "CFBundleIconName")
            phoneIcons["CFBundlePrimaryIcon"] = phonePrimary
            info["CFBundleIcons"] = phoneIcons

            var padIcons = (info["CFBundleIcons~ipad"] as? [String: Any]) ?? [:]
            var padPrimary = (padIcons["CFBundlePrimaryIcon"] as? [String: Any]) ?? [:]
            padPrimary["CFBundleIconFiles"] = ["SealCustomIcon76", "SealCustomIcon83.5"]
            padPrimary.removeValue(forKey: "CFBundleIconName")
            padIcons["CFBundlePrimaryIcon"] = padPrimary
            info["CFBundleIcons~ipad"] = padIcons
            info["CFBundleIconFiles"] = ["SealCustomIcon60", "SealCustomIcon76"]
            info["CFBundleIconFile"] = "SealCustomIcon60"
            info.removeValue(forKey: "CFBundleIconName")
        }
    }

    private func renderedSquareIcon(_ image: UIImage, pixels: CGFloat) throws -> Data {
        guard let source = image.cgImage else {
            throw Self.signingFailure(reason: "自定义 App 图标无法处理：无法读取图标位图数据。", code: "SEAL-CUSTOM-004a")
        }
        let side = min(source.width, source.height)
        let sourceRect = CGRect(
            x: (source.width - side) / 2,
            y: (source.height - side) / 2,
            width: side,
            height: side
        )
        guard let cgImage = source.cropping(to: sourceRect) else {
            throw Self.signingFailure(reason: "自定义 App 图标无法处理：裁剪图标时失败。", code: "SEAL-CUSTOM-004b")
        }
        let cropped = UIImage(cgImage: cgImage, scale: 1, orientation: image.imageOrientation)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels), format: format)
        let output = renderer.image { _ in
            cropped.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
        guard let png = output.pngData() else {
            throw Self.signingFailure(reason: "自定义 App 图标无法编码", code: "SEAL-CUSTOM-004c")
        }
        return png
    }

    func applyAppGroup(_ choice: String, to target: SignedBundleTarget, plan: CertificateAppGroups) throws {
        try mutateInfoPlist(at: target.bundleURL.appending(path: "Info.plist")) {
            plan.updateMetadata(&$0, selected: choice)
        }
    }

    private func mutateInfoPlist(
        at infoURL: URL,
        mutation: (inout [String: Any]) -> Void
    ) throws {
        let data = try Data(contentsOf: infoURL)
        var format = PropertyListSerialization.PropertyListFormat.binary
        let value = try PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainersAndLeaves],
            format: &format
        )
        guard var info = value as? [String: Any] else {
            throw Self.signingFailure(reason: "应用 Info.plist 结构无效，无法写入签名信息。", code: "SEAL-SIGN-404d")
        }
        mutation(&info)
        let updated = try PropertyListSerialization.data(
            fromPropertyList: info,
            format: format,
            options: 0
        )
        try updated.write(to: infoURL, options: .atomic)
    }

    /// 移除 App Store 瘦身产物限定的设备白名单，让签名包可在声明的设备系列上安装。
    /// UIDeviceFamily、MinimumOSVersion、架构和签名权限保持原样，最终安装兼容性仍由 iOS 判定。
    private func removeDeviceThinningWhitelist(at bundleURL: URL) throws {
        try mutateInfoPlist(at: bundleURL.appending(path: "Info.plist")) { info in
            info.removeValue(forKey: "UISupportedDevices")
        }
    }

    // MARK: - Exported UTIs (对齐 SideStore)

    /// 给重签后的 App 添加自定义 UTI，用于 Seal 检测已安装应用。
    func addOTAArtifactMarker(in appURL: URL) throws {
        try mutateInfoPlist(at: appURL.appending(path: "Info.plist")) { info in
            var declarations = info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
            declarations.removeAll {
                guard let identifier = $0["UTTypeIdentifier"] as? String else { return false }
                return SealInstalledAppMarker.isArtifactIdentifier(identifier)
            }
            declarations.append([
                "UTTypeIdentifier": SealInstalledAppMarker.artifactPrefix + UUID().uuidString.lowercased(),
                "UTTypeDescription": "Seal Signed App",
                "UTTypeConformsTo": ["public.data"]
            ])
            info["UTExportedTypeDeclarations"] = declarations
        }
    }

    func setInstalledAppMarker(
        in appURL: URL, bundleID: String, source: SealInstalledAppMarker.SigningSource,
        certificateSerial: String?,
        team: String? = nil,
        signedAt: Date? = nil,
        installedProfile: ProvisioningProfileBinding? = nil
    ) throws {
        try mutateInfoPlist(at: appURL.appending(path: "Info.plist")) { info in
            var exportedUTIs = info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
            let legacyIdentifier = SealInstalledAppMarker.legacyTypeIdentifier
            if exportedUTIs.contains(where: { ($0["UTTypeIdentifier"] as? String) == legacyIdentifier }) == false {
                exportedUTIs.append([
                    "UTTypeIdentifier": legacyIdentifier,
                    "UTTypeDescription": "Seal Installed App",
                    "UTTypeConformsTo": ["public.data"],
                    "UTTypeTagSpecification": [
                        "com.mjorb.seal.bundle-id": [bundleID]
                    ]
                ])
            }

            let markerIdentifier = SealInstalledAppMarker.typeIdentifier(for: bundleID)
            if exportedUTIs.contains(where: { ($0["UTTypeIdentifier"] as? String) == markerIdentifier }) == false {
                exportedUTIs.append([
                    "UTTypeIdentifier": markerIdentifier,
                    "UTTypeDescription": "Seal Managed App",
                    "UTTypeConformsTo": ["public.data"]
                ])
            }
            let sourceIdentifiers = SealInstalledAppMarker.SigningSource.allCases.map {
                SealInstalledAppMarker.signingSourceIdentifier($0, bundleIdentifier: bundleID)
            }
            exportedUTIs.removeAll { declaration in
                guard let identifier = declaration["UTTypeIdentifier"] as? String else { return false }
                return sourceIdentifiers.contains(identifier)
            }
            var sourceDeclaration: [String: Any] = [
                "UTTypeIdentifier": SealInstalledAppMarker.signingSourceIdentifier(source, bundleIdentifier: bundleID),
                "UTTypeDescription": "Seal Signing Source",
                "UTTypeConformsTo": ["public.data"]
            ]
            var tags: [String: [String]] = [:]
            if let certificateSerial, !certificateSerial.isEmpty {
                tags[SealInstalledAppMarker.certificateSerialTag] = [certificateSerial]
            }
            if let team, !team.isEmpty { tags[SealInstalledAppMarker.signingTeamTag] = [team] }
            if let signedAt { tags[SealInstalledAppMarker.signingTimeTag] = [String(signedAt.timeIntervalSince1970)] }
            if source == .importedCertificate, let installedProfile, let uuid = installedProfile.profileUUID {
                tags[SealInstalledAppMarker.profileUUIDTag] = [uuid]
                tags[SealInstalledAppMarker.profileExpirationTag] = [String(installedProfile.expirationDate.timeIntervalSince1970)]
            }
            if !tags.isEmpty { sourceDeclaration["UTTypeTagSpecification"] = tags }
            exportedUTIs.append(sourceDeclaration)
            info["UTExportedTypeDeclarations"] = exportedUTIs
        }
    }

    /// 替换 URL Schemes，避免同 Bundle ID 不同后缀的 App 冲突
    /// 参照 SideStore 官方逻辑
    private func updateURLSchemes(in appURL: URL, originalBundleID: String, newBundleID: String) throws {
        let infoURL = appURL.appendingPathComponent("Info.plist")
        try mutateInfoPlist(at: infoURL) { info in
            // 原始没有 CFBundleURLTypes 或格式不符时，不修改，保留原始状态
            guard var urlTypes = info["CFBundleURLTypes"] as? [[String: Any]], !urlTypes.isEmpty else {
                return
            }
            if info["SealOriginalBundleIdentifier"] as? String == BundleIDPolicy.canonicalSealBundleIdentifier() {
                SealShortcutCallback.rewrite(&urlTypes, for: newBundleID)
                info["CFBundleURLTypes"] = urlTypes
            }
            let newScheme = newBundleID.replacingOccurrences(of: ".", with: "-")
            // 已有相同 scheme 则不重复添加
            let alreadyExists = urlTypes.contains { urlType in
                (urlType["CFBundleURLSchemes"] as? [String])?.contains(newScheme) ?? false
            }
            guard !alreadyExists else { return }
            // 新 scheme 追加到末尾，确保原始第一个 scheme（如 livecontainer）保持在第一位
            urlTypes.append([
                "CFBundleTypeRole": "Editor",
                "CFBundleURLName": newBundleID,
                "CFBundleURLSchemes": [newScheme]
            ])
            info["CFBundleURLTypes"] = urlTypes
        }
    }

    /// Metadata-only Watch placeholders are retained as resources, but installd still
    /// validates their companion and nested bundle identifiers against the new parent.
    private func rewriteWatchPlaceholderIdentifiers(in appURL: URL, originalMain: String, mappedMain: String) throws {
        let root = appURL.appendingPathComponent("com.apple.WatchPlaceholder", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path), CodeSigner.isMetadataOnlyWatchPlaceholder(at: root) else { return }
        func mapped(_ value: String) -> String {
            if value == originalMain { return mappedMain }
            guard value.hasPrefix(originalMain + ".") else { return value }
            return mappedMain + value.dropFirst(originalMain.count)
        }
        func rewrite(_ object: Any) -> Any {
            if let dictionary = object as? [String: Any] {
                var result: [String: Any] = [:]
                for (key, value) in dictionary {
                    if ["CFBundleIdentifier", "WKCompanionAppBundleIdentifier", "WKAppBundleIdentifier"].contains(key), let text = value as? String {
                        result[key] = mapped(text)
                    } else { result[key] = rewrite(value) }
                }
                return result
            }
            if let values = object as? [Any] { return values.map(rewrite) }
            return object
        }
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in failed = true; return false }) else {
            throw Self.signingFailure(reason: "无法读取手表占位资料。", code: "SEAL-SIGN-401")
        }
        for case let url as URL in enumerator where url.lastPathComponent == "Info.plist" {
            let data = try Data(contentsOf: url)
            var format = PropertyListSerialization.PropertyListFormat.binary
            let value = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
            let output = try PropertyListSerialization.data(fromPropertyList: rewrite(value), format: format, options: 0)
            try output.write(to: url, options: .atomic)
        }
        if failed { throw Self.signingFailure(reason: "无法完整读取手表占位资料。", code: "SEAL-SIGN-401") }
    }

    /// Work on the extracted copy and preserve ordinary iOS extensions.
    private func removePhoneOnlyComponents(in appURL: URL) throws -> Bool {
        let components = try unsupportedCompanionComponents(in: appURL)
        try IPAPluginEdit.validateComponentRemoval(components.map(\.url), from: appURL)
        for component in components {
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: component.url)
        }
        return components.contains { $0.isAppClip }
    }

    private func unsupportedCompanionComponents(in appURL: URL) throws -> [(url: URL, isAppClip: Bool)] {
        let fileManager = FileManager.default
        var targets: [(url: URL, isAppClip: Bool)] = []

        for directory in ["Watch", "AppClips"] {
            let targetURL = appURL.appendingPathComponent(directory)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: targetURL.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue, try fileManager.contentsOfDirectory(atPath: targetURL.path).isEmpty {
                continue
            }
            targets.append((targetURL, directory == "AppClips"))
        }

        let watchPlaceholder = appURL.appendingPathComponent("com.apple.WatchPlaceholder")
        if fileManager.fileExists(atPath: watchPlaceholder.path),
           !CodeSigner.isMetadataOnlyWatchPlaceholder(at: watchPlaceholder) || targets.contains(where: { $0.url.lastPathComponent == "Watch" }) {
            targets.append((watchPlaceholder, false))
        }

        let plugInsURL = appURL.appendingPathComponent("PlugIns")
        if fileManager.fileExists(atPath: plugInsURL.path) {
            let appexContents = try fileManager.contentsOfDirectory(
                at: plugInsURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for appexURL in appexContents where appexURL.pathExtension == "appex" {
                let infoURL = appexURL.appendingPathComponent("Info.plist")
                if let infoData = try? Data(contentsOf: infoURL),
                   let info = try? PropertyListSerialization.propertyList(
                       from: infoData,
                       options: [],
                       format: nil
                   ) as? [String: Any],
                   let extensionPoint = (info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
                       ?? info["NSExtensionPointIdentifier"] as? String,
                   ["com.apple.app-clip", "com.apple.watchkit", "com.apple.watchkit2-extension"].contains(extensionPoint) {
                    targets.append((appexURL, extensionPoint == "com.apple.app-clip"))
                }
            }
        }

        return targets
    }

    /// Profile-only renewal must keep the installed app's target set.
    private func rejectUnsupportedBundles(in appURL: URL) throws {
        let targets = try unsupportedCompanionComponents(in: appURL)
        guard targets.isEmpty else {
            throw Self.signingFailure(
                reason: "IPA 包含当前无法签署的配套组件：\(targets.map { $0.url.lastPathComponent }.sorted().joined(separator: "、"))。",
                code: "SEAL-SIGN-401"
            )
        }
    }

    private func removeOldSignatures(in appURL: URL) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return }
        var signatureDirectories: [URL] = []
        for case let url as URL in enumerator
        where url.lastPathComponent == "_CodeSignature" {
            signatureDirectories.append(url)
            enumerator.skipDescendants()
        }
        for directory in signatureDirectories {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// 清理其它签名/注入工具留下的残留（prepare 阶段、重签之前）。
    ///
    /// 部分 IPA 曾被 ESign 等工具签过，会在 .app 内留下注入脚本与工具标记（实测样本：
    /// `lzlukvca_inject.js`、`SignedByEsign`）。它们不被主二进制 LC_LOAD_DYLIB 引用，
    /// 但会夹带旧工具的运行时注入逻辑、干扰重签一致性，重签前移除。
    ///
    /// 安全边界：只删除白名单中、且不是可执行/库/bundle 的条目；.dylib/.framework/
    /// .appex/.bundle 等即使同名也绝不删——它们可能被 LC_LOAD_DYLIB 引用，盲删会让
    /// dyld 启动即闪退（去注入 dylib 必须同步移除 load command，属 Mach-O 改写，不在此）。
    private func removeThirdPartyInjectionArtifacts(in appURL: URL) {
        let residueNames: Set<String> = [
            "lzlukvca_inject.js", // ESign 注入脚本
            "signedbyesign"       // ESign 签名标记（文件或目录，大小写不敏感匹配）
        ]
        let protectedExtensions: Set<String> = [
            "dylib", "framework", "appex", "bundle", "app", "so", "a"
        ]
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return }

        var matches: [URL] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent.lowercased()
            guard residueNames.contains(name) else { continue }
            guard protectedExtensions.contains(url.pathExtension.lowercased()) == false else { continue }
            matches.append(url)
        }
        // 先收集再删除，避免边遍历边改目录导致枚举失效；残留清理失败不阻断签名主流程。
        for url in matches {
            try? fileManager.removeItem(at: url)
        }
    }

    /// 移除 .app 下空的 Frameworks/PlugIns 目录（真机日志：iOS 18 installd 对空
    /// Frameworks 的 bundle discovery 抛 APIInternalError，参见 prepare 内注释）。
    /// 只删"存在且为目录且无任何条目"的；非空目录与不存在的情况一律不动。
    private func removeEmptyOptionalDirectories(in appURL: URL) {
        let fileManager = FileManager.default
        for name in ["Frameworks", "PlugIns"] {
            let dirURL = appURL.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: dirURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let contents = (try? fileManager.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: []
            )) ?? []
            if contents.isEmpty {
                try? fileManager.removeItem(at: dirURL)
            }
        }
        // ESign 假文件形态的 PlugIns 同样清理（Frameworks 在归一化中单独处理）
        let pluginsURL = appURL.appendingPathComponent("PlugIns")
        var pluginsIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: pluginsURL.path, isDirectory: &pluginsIsDirectory),
           pluginsIsDirectory.boolValue == false {
            let size = ((try? fileManager.attributesOfItem(atPath: pluginsURL.path))?[.size] as? Int) ?? Int.max
            if size == 0 {
                try? fileManager.removeItem(at: pluginsURL)
            }
        }
    }

    /// ESign 布局归一化：.app 根目录的 .framework/.dylib → Frameworks/，
    /// 全树 Mach-O 中 `@executable_path/<name>` 引用 → `@rpath/<name>`。
    ///
    /// 安全性：`@rpath/`（7 字节）恒短于 `@executable_path/`（17 字节），
    /// 改写为就地覆写 + null 填充——不移动任何字节，不触发 chained-fixups/
    /// 符号表偏移类问题（与 ad-hoc 预处理时代的事故根本不同）。
    /// 前置条件：stripArm64eArchitecture 已执行（全树 thin arm64）。
    private func normalizeRootFrameworksIntoFrameworksDirectory(in appURL: URL) throws {
        let fileManager = FileManager.default
        let rootEntries = try fileManager.contentsOfDirectory(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )
        let movedNames: Set<String> = Set(rootEntries.compactMap { url -> String? in
            let name = url.lastPathComponent
            guard name.hasSuffix(".framework") || name.hasSuffix(".dylib") else { return nil }
            return name
        })
        guard movedNames.isEmpty == false else { return }

        let frameworksURL = appURL.appendingPathComponent("Frameworks", isDirectory: true)

        // ESign 打包器把 "Frameworks/"、"PlugIns/" 等目录条目写成普通文件位
        // （S_IFREG，zipinfo 显示 -rwxr-xr-x 而非 drwxr-xr-x）。ZIPFoundation 按
        // 模式位判型，工作区会解出 0 字节【文件】。该假文件两宗罪：
        // ① 签名 IPA 带同名文件 → installd discovery 枚举 ENOTDIR → 安装必败；
        // ② 建目录时撞名 → NSCocoaErrorDomain 516。
        // 真实子内容不可能存在于 0 字节条目中，直接删除。
        var artifactIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: frameworksURL.path, isDirectory: &artifactIsDirectory),
           artifactIsDirectory.boolValue == false {
            try fileManager.removeItem(at: frameworksURL)
        }
        try fileManager.createDirectory(at: frameworksURL, withIntermediateDirectories: true)
        for name in movedNames {
            let source = appURL.appendingPathComponent(name)
            let destination = frameworksURL.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            if fileManager.fileExists(atPath: destination.path) {
                // Frameworks/ 内已有同名条目（防御性，正常不会发生）：保留既有条目，删除根副本
                try? fileManager.removeItem(at: source)
                continue
            }
            try fileManager.moveItem(at: source, to: destination)
            try IPAPluginEdit.rebaseManagedLoads(in: appURL, movedItem: name)
        }

        // 全树改写（主二进制 + 移入的 framework 二进制 + 其他 dylib 内部引用，
        // 含 load command 与 __cstring 中的 dlopen 运行时字面量）
        guard let enumerator = fileManager.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return }
        for case let url as URL in enumerator {
            guard url.isFileURL else { continue }
            // 路径修正失败时不能继续签一个加载路径已经失效的包。
            try rewriteExecutablePathReferences(
                machOURL: url,
                movedNames: movedNames,
                loaderStartsAtAppRoot: url.deletingLastPathComponent().standardizedFileURL.path
                    == appURL.standardizedFileURL.path
            )
        }
    }

    /// 把 Mach-O 内所有 `@executable_path/<movedName>` 字节序列就地改写为
    /// `@rpath/<movedName>`（null 填充）。
    ///
    /// 全二进制字节级替换而非逐 load command 解析：ESign 注入器还可能在
    /// __cstring 里保留 `dlopen("@executable_path/...")` 形式的运行时字面量，
    /// 只改 load command 会漏。改写前提：二进制内存在指向 Frameworks 的
    /// RPATH 声明（LC_RPATH 或字面量），否则 @rpath 无解析路径，保持原样。
    /// 安全性：`@rpath/` 恒短于 `@executable_path/`，覆写 + null 填充零字节平移；
    /// 仅当匹配串后紧跟 0x00（完整 C 字符串）时替换，不破坏更长的相邻串。
    /// 分块扫描文件里有没有 `needle` —— **不把整个文件读进内存** ✓。
    ///
    /// ⚠️ 为什么不用 `.mappedIfSafe`：调用方命中后会**整块读入并原地改写** ✗，
    /// 而 mmap 出来的 `Data` 被原地改写会 **SIGBUS** ✗（2026-09-19 真机崩溃 ✓）。
    /// ⚠️ 为什么不能整块读：抖音全树 1.46 GB ⇒ 内存峰值会让 iOS **jetsam** 批量杀后台 ✗
    ///（用户实测：网易云 + LocalDevVPN 一起被杀 ✓）。
    /// ⇒ **两个都不能选** ⇒ 只能分块 ✓。
    ///
    /// **语义与 `Data.range(of:)` 完全一致** ✓ ——
    /// 相邻块之间保留 `needle.count - 1` 字节的**重叠**，
    /// 避免跨块边界的匹配被漏掉 ✓（漏掉会导致该改写的没改 ⇒ 装完闪退 ✗✗）。
    // ⚠️ **不能是 `private`** ✗ —— `@testable` 也看不到 `private` 成员，
    // 而这段「跨块边界」逻辑**必须**有单测（2026-09-19 构建 163 的越界写就是它 ✗）。
    func containsBytes(_ needle: Data, in url: URL, chunkSize: Int = 256 * 1024) -> Bool {
        let needleBytes = [UInt8](needle)
        guard needleBytes.isEmpty == false else { return false }
        let overlap = needleBytes.count - 1

        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }

        var buffer = [UInt8](repeating: 0, count: chunkSize + overlap)
        var carried = 0
        while true {
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: carried), chunkSize)
            }
            guard readCount > 0 else { return false }

            let total = carried + readCount
            // 🔴 **零拷贝搜索**（2026-09-26）：原写法是
            // `Data(buffer[0..<total]).range(of: needle)` —— 它**每轮都新建一份 `Data`**
            //（= 一次 malloc + memcpy，最大 `chunkSize + overlap` ≈ 256 KB）✗。
            // 而本函数被 `rewriteExecutablePathReferences` 对**全树每个 Mach-O** 调用
            //（抖音全树 1.46 GB）⇒ 白搬约 1.4 GB ✗。
            // ⇒ 直接在缓冲区上扫（`bufferContains`），**零拷贝** ✓，语义逐字节等价。
            let found = buffer.withUnsafeBufferPointer { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return Self.bufferContains(base, count: total, needle: needleBytes)
            }
            if found { return true }

            // 尾部 overlap 字节留到下一块，避免漏掉跨块边界的匹配 ✓
            //
            // ⚠️ **必须用 `memmove` 就地搬，不能 `replaceSubrange` 缩短数组** ✗✗
            //（2026-09-19 构建 163 真机崩溃 ✓）：
            // `replaceSubrange(0..<k, with: [])` 会把 `buffer` **变短** ✗，
            // 而下一轮的 `base.advanced(by: carried)` + `read(chunkSize)` 是按
            // **原始长度**算的 ⇒ **越界写堆** ⇒ 直接崩 ✗。
            // ⇒ 保持 `buffer` 长度不变，只把尾部 `overlap` 字节搬到开头 ✓。
            if total > overlap {
                buffer.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    memmove(base, base.advanced(by: total - overlap), overlap)
                }
                carried = overlap
            } else {
                carried = total
            }
        }
    }

    /// 在裸缓冲区里做**字节级**子串搜索 —— 语义与 `Data.range(of:)` 的默认行为
    ///（`options: []`，逐字节字面匹配）**完全一致** ✓。
    ///
    /// 🔴 为什么单独开一个（2026-09-26）：`containsBytes` 原来每轮都
    /// `Data(buffer[0..<total]).range(of: needle)` —— 那是一次 **malloc + memcpy**
    ///（最大 256 KB + overlap），而它被全树每个 Mach-O 调用一遍
    ///（抖音全树 1.46 GB）⇒ 白搬约 1.4 GB ✗。改成直接扫缓冲区后**零拷贝** ✓。
    ///
    /// 算法：首字节预筛（`needle` 恒以 `@` 开头，Mach-O 里罕见）＋ 命中后才逐字节比对。
    /// ⚠️ **不是** `memcmp` 式的最优实现，但 `needle` 只有 27 字节、首字节筛选性很强，
    /// 实测开销远低于被省掉的那次复制 ✓。
    ///
    /// ⚠️ 必须是 `internal`（不能 `private`）—— `@testable` 看不到 `private`，
    /// 而这条搜索的**边界语义**（空 needle / needle 比缓冲区长 / needle 恰好等于整块）
    /// 正是 2026-09-19 那次越界写堆的同类风险面，必须有单测 ✓。
    static func bufferContains(_ base: UnsafePointer<UInt8>, count: Int, needle: [UInt8]) -> Bool {
        let needleCount = needle.count
        guard needleCount > 0, count >= needleCount else { return false }

        let first = needle[0]
        let lastStart = count - needleCount
        var i = 0
        while i <= lastStart {
            if base[i] == first {
                var j = 1
                while j < needleCount, base[i + j] == needle[j] {
                    j += 1
                }
                if j == needleCount { return true }
            }
            i += 1
        }
        return false
    }

    private func rewriteExecutablePathReferences(
        machOURL: URL,
        movedNames: Set<String>,
        loaderStartsAtAppRoot: Bool
    ) throws {
        let fileManager = FileManager.default
        // ⚠️ **先只读前 4 字节判 magic，再决定要不要整体读入**（2026-09-18）。
        //
        // 原实现第一件事是 `Data(contentsOf:)` —— **整个文件读进内存之后**才判 magic。
        // 而本函数被 `normalizeRootFrameworksIntoFrameworksDirectory` 对**全树每个文件**调用
        // （app 根目录存在 `.framework` / `.dylib` 时才会走进去；**抖音正好满足** ——
        // 它有 3 个注入的 tweak dylib 放在 app 根）⇒ 5053 个文件、合计 **1.46 GB** 的无谓
        // 磁盘读 + 同等量级的内存分配，其中非 Mach-O 的那绝大部分（图片 / 视频 / 字体 /
        // `Assets.car`）**纯属浪费**。
        //
        // 更麻烦的是**内存峰值**：单个几百 MB 的资源文件会把峰值显著抬高，
        // 在 iOS 上有被 jetsam 杀掉的余地 —— 那会表现为「签名中途莫名失败」。
        //
        // 改法**行为完全不变**：只把「读整个文件」推迟到 magic 命中之后。
        // （`u32` 那个小工具函数只剩这一处用途，随之下移成内联读取。）
        // ⚠️ **`.mappedIfSafe`（内存映射）而不是整块读入**（2026-09-19 真机，构建 151）。
        //
        // 本函数对**全树每个 Mach-O** 调用一次，而下一步的 `firstRange` 判定
        // 在**绝大多数二进制上都会失败**（只有引用了根目录 framework 的那几个才命中 ✓）
        // ⇒ 原样整体读入等于把几百 MB 白搬进内存 ✗：
        // 「归一化」段实测 **45 秒** ✗，且崩溃日志里 `Footprint: +956.91 MB` ✗。
        //
        // `.mappedIfSafe` 让 `Data` 走 mmap：**不复制、不占常驻内存** ✓，
        // 扫描时按页调入 ✓；系统不支持映射时它会自动退化成普通读取 ✓
        // ⇒ **语义与原来完全一致** ✓（同样的字节、同样的 `firstRange`、同样的 `write`）。
        //
        // ⚠️ 这**不是**流式处理（`AGENTS.md` 的「500MB+ 只流式」仍然适用于别处 ✗）——
        // 它只解决了「白读」与「内存峰值」，真正省掉那 45 秒要靠**分块预扫描**
        //（见 `docs/qa/2026-09-19-signing-root-cause-and-crash.md` 第六节）。
        // ⚠️ **这里必须是普通读取，不能用 `.mappedIfSafe`**（2026-09-19 真机崩溃 ✗）。
        //
        // 崩溃栈：`_platform_memmove` ← `Data._Representation.replaceSubrange` ←
        //         `SigningWorkspace.rewriteExecutablePathReferences`，
        // 异常：`EXC_BAD_ACCESS (SIGBUS)` / `KERN_PROTECTION_FAILURE`，
        // 地址落在 **mapped file** 区域（`vmRegionInfo`）✓。
        //
        // 原因：下面会对 `data` 做 `replaceSubrange` 原地改写（第 ~905 行）再 `write` 回盘 ✓。
        // Swift 的 COW 判定「这份 Data 唯一引用」⇒ **直接在映射页上写** ✗ ⇒ 写只读页 ⇒ SIGBUS ✗✗。
        // ⇒ **凡是要改写的 Data，一律不能用 mmap** ✓（只读的检查可以用 ✓）。
        // ⚠️ **先分块预扫描；只有真的命中才整块读入**（2026-09-19 第二次真机迭代 ✓）。
        //
        // 这段的演进过程（两次都踩了坑，所以写清楚 ✓）：
        //   ① 最初：先 `Data(contentsOf:)` 整块读，再 `firstRange` 判断 ✗
        //      ⇒ 抖音全树 1.46 GB 白读 ⇒ **45 秒 + 内存峰值** ✗
        //   ② 改成 `.mappedIfSafe`（mmap）✗
        //      ⇒ 下面要 `replaceSubrange` 原地改写 ⇒ **写映射页 ⇒ SIGBUS 崩溃** ✗✗
        //      （真机 `.ips`：`EXC_BAD_ACCESS` / `KERN_PROTECTION_FAILURE` in `mapped file` ✓）
        //   ③ **现在：256KB 分块扫描** ✓
        //      ⇒ 既不吃内存 ✓ 也不 SIGBUS ✓；只有**命中**时才整块读 ✓
        //      （命中是少数：只有引用了根目录 framework 的那几个二进制 ✓）
        //
        // ⚠️ 用户实测的内存证据（2026-09-19 构建 161）：整块读的峰值会让 iOS **jetsam**
        // 批量杀后台 —— **网易云 + LocalDevVPN 一起被杀** ✗（VPN 一死，签名必然失败 ✗）。
        guard let handle = try? FileHandle(forReadingFrom: machOURL) else { return }
        defer { try? handle.close() }
        guard let magicData = try? handle.read(upToCount: 4),
              magicData.count == 4 else {
            return
        }
        // MH_MAGIC_64 = 0xfeedfacf（strip arm64e 后全树 thin arm64）
        let magic = magicData.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
        }
        guard magic == 0xfeedfacf else { return }

        let executablePathNeedle = Data("@executable_path/".utf8)
        let rpathNeedle = Data("@rpath/".utf8)
        let loaderPathNeedle = Data("@loader_path/".utf8)
        guard containsBytes(executablePathNeedle, in: machOURL)
                || (loaderStartsAtAppRoot && containsBytes(loaderPathNeedle, in: machOURL))
                || containsBytes(rpathNeedle, in: machOURL) else { return }

        let originalSlices = try IPAPluginMachO.read(machOURL)
        var data = try Data(contentsOf: machOURL)
        guard data.count >= 32 else {
            throw IPAPluginEdit.failure("Mach-O 文件过短，无法修正动态库加载路径。")
        }

        var didRewrite = false
        var needsFrameworksRunpath = false
        for name in movedNames {
            var references = [("@executable_path/\(name)", true), ("@rpath/\(name)", false)]
            // @loader_path is relative to the binary that uses it. A library
            // already inside Frameworks can still load its sibling unchanged.
            if loaderStartsAtAppRoot { references.append(("@loader_path/\(name)", true)) }
            for (prefix, shouldRewrite) in references {
                let needle = Data(prefix.utf8)
                var searchStart = 0
                while searchStart < data.count,
                      let match = data.range(of: needle, options: [], in: searchStart..<data.count) {
                    // A moved bundle/library name must end at a path-component boundary.
                    let boundary = match.upperBound
                    let hasComponentBoundary = boundary == data.count
                        || data[boundary] == 0
                        || data[boundary] == UInt8(ascii: "/")
                    guard hasComponentBoundary,
                          let terminator = data[match.lowerBound...].firstIndex(of: 0) else {
                        searchStart = match.upperBound
                        continue
                    }

                    needsFrameworksRunpath = true
                    if shouldRewrite {
                        let oldString = data[match.lowerBound..<terminator]
                        let suffixStart = match.upperBound
                        guard suffixStart <= terminator else {
                            searchStart = terminator + 1
                            continue
                        }
                        let suffix = Data(data[suffixStart..<terminator])
                        let replacement = Data("@rpath/\(name)".utf8) + suffix
                        // This rewrite shortens the string in place. Keep file offsets stable;
                        // bytes after the new NUL are unreferenced tail bytes in the old string.
                        guard replacement.count < oldString.count else {
                            throw IPAPluginEdit.failure("无法安全改写 \(name) 的加载路径。")
                        }
                        data.withUnsafeMutableBytes { raw in
                            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for (offset, byte) in replacement.enumerated() {
                                base[match.lowerBound + offset] = byte
                            }
                            base[match.lowerBound + replacement.count] = 0
                        }
                        didRewrite = true
                    }
                    searchStart = terminator + 1
                }
            }
        }
        if didRewrite {
            try data.write(to: machOURL)
        }

        guard needsFrameworksRunpath else { return }
        let runpath = "@executable_path/Frameworks"
        // Re-read after the byte-level path rewrite. Reusing the original slices here would
        // rebuild load commands from stale strings and silently undo the path fix.
        let slices = didRewrite ? try IPAPluginMachO.read(machOURL) : originalSlices
        if !slices.allSatisfy({ slice in
            slice.commands.contains { IPAPluginMachO.rpathPath($0) == runpath }
        }) {
            try IPAPluginMachO.rewrite(machOURL, slices: slices) { slice in
                var commands = slice.commands
                if !commands.contains(where: { IPAPluginMachO.rpathPath($0) == runpath }) {
                    commands.append(IPAPluginMachO.rpathCommand(runpath))
                }
                return commands
            }
        }
    }

    /// `stripArm64eArchitecture` 第一遍的分类结果。
    private enum Arm64eStripScan {
        /// 不是 Mach-O，或与 arm64 / arm64e 无关（例如只有 x86_64）：不参与瘦身，也不阻断。
        case irrelevant
        /// 已经是 thin 普通 arm64：无需处理。
        case alreadyPlainArm64
        /// fat 且含普通 arm64 slice：可瘦成 thin arm64。
        case fatThinnable(offset: UInt64, size: UInt64)
        /// thin arm64e，或 fat 里只有 arm64e：瘦了就与 arm64e 主二进制架构混装 ⇒ 整棵不动。
        case blocksStripping
    }

    /// 这份文件能不能被瘦成 thin 普通 arm64 —— **只读文件头，不改文件**。
    /// 与第二遍的切法共用同一份 cputype / cpusubtype 判据，避免「判定」与「执行」两套规则漂移。
    private func machOStripScan(of url: URL) -> Arm64eStripScan {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .irrelevant }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count >= 8 else { return .irrelevant }
        let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }

        // thin Mach-O 64（小端 0xFEEDFACF）：cputype 在偏移 4、cpusubtype 在偏移 8。
        if magic == 0xFEEDFACF {
            try? handle.seek(toOffset: 4)
            guard let arch = try? handle.read(upToCount: 8), arch.count >= 8 else { return .irrelevant }
            let cputype = arch.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
            let cpusubtype = arch.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
            guard cputype == 0x0100000C else { return .irrelevant }
            // cpusubtype 低24位是 subtype(0=ALL,1=V8,2=arm64e)，高8位是 capability bits
            return (cpusubtype & 0x00FFFFFF) == 2 ? .blocksStripping : .alreadyPlainArm64
        }

        // 本地小端读取：大端 fat32(CA FE BA BE)->0xBEBAFECA, 大端 fat64(CA FE BA BF)->0xBFBAFECA
        let isFat64 = (magic == 0xBFBAFECA)
        guard magic == 0xBEBAFECA || isFat64 else { return .irrelevant }

        // FAT 头全是大端，nfatArch 在偏移4
        let nfatArch = head.withUnsafeBytes {
            $0.load(fromByteOffset: 4, as: UInt32.self)
        }.bigEndian
        guard nfatArch >= 1 else { return .irrelevant }

        // fat32 arch record=20字节, fat64=32字节
        let archRecordSize = isFat64 ? 32 : 20
        let archTableSize = Int(nfatArch) * archRecordSize
        try? handle.seek(toOffset: 8)
        guard let archData = try? handle.read(upToCount: archTableSize),
              archData.count >= archTableSize else { return .irrelevant }

        // 遍历架构列表，找普通 arm64（排除 arm64e）
        var sawArm64e = false
        for i in 0..<Int(nfatArch) {
            let base = i * archRecordSize
            let cputype = archData.withUnsafeBytes {
                $0.load(fromByteOffset: base, as: UInt32.self)
            }.bigEndian
            let cpusubtype = archData.withUnsafeBytes {
                $0.load(fromByteOffset: base + 4, as: UInt32.self)
            }.bigEndian
            guard cputype == 0x0100000C else { continue }
            if (cpusubtype & 0x00FFFFFF) == 2 {
                sawArm64e = true
                continue
            }

            let offset: UInt64
            let size: UInt64
            if isFat64 {
                // fat64: offset 在 base+8 (8字节), size 在 base+16 (8字节)
                offset = archData.withUnsafeBytes {
                    $0.load(fromByteOffset: base + 8, as: UInt64.self)
                }.bigEndian
                size = archData.withUnsafeBytes {
                    $0.load(fromByteOffset: base + 16, as: UInt64.self)
                }.bigEndian
            } else {
                // fat32: offset 在 base+8 (4字节), size 在 base+12 (4字节)
                offset = UInt64(archData.withUnsafeBytes {
                    $0.load(fromByteOffset: base + 8, as: UInt32.self)
                }.bigEndian)
                size = UInt64(archData.withUnsafeBytes {
                    $0.load(fromByteOffset: base + 12, as: UInt32.self)
                }.bigEndian)
            }
            guard size > 0 else { return .blocksStripping }
            return .fatThinnable(offset: offset, size: size)
        }
        // fat 里只有 arm64e、没有普通 arm64：瘦不了 ⇒ 瘦别的文件就会造出架构混装。
        return sawArm64e ? .blocksStripping : .irrelevant
    }

    /// 大 IPA 优化：剥离 FAT 二进制里的 arm64e 等多余 slice，只保留 arm64 以瘦身。
    /// 仅处理 fat32/fat64（magic 0xBEBAFECA/0xBFBAFECA）；thin 二进制（含 thin arm64e）
    /// 无多余 slice 可剥离，原样保留交由上游签名器重签——这是预期行为，不要按
    /// 「剥离 thin arm64e」去改（thin arm64e 没有普通 arm64 slice，剥了就没有可运行代码）。
    ///
    /// 🔴 **必须「全树都能瘦」才瘦**（2026-09-27 真机：`Lara` / `Eagle` 签名安装后一打开就闪退）。
    /// 瘦身是**逐文件**做的，但 dyld 要求**同一 bundle 内主二进制与它加载的每个 dylib 架构一致**：
    /// `Eagle.app/Eagle` 是 **thin arm64e**（越狱工具，没有普通 arm64 slice）⇒ 按上面那条规则
    /// 原样保留 arm64e，而 `Eagle.app/Frameworks/libgrabkernel2.dylib` 是 **fat(arm64 + arm64e)**
    /// ⇒ 被瘦成 arm64 ⇒ dyld 启动时直接 halt：
    /// `Library not loaded: @rpath/libgrabkernel2.dylib` +
    /// `incompatible architecture (have 'arm64', need 'arm64e')` ⇒ SIGABRT，连 `main` 都进不去。
    /// ⇒ 判据：树里只要有**任何一个** Mach-O 瘦不到普通 arm64（thin arm64e，或 fat 里只有 arm64e
    /// 没有普通 arm64），就**整棵一个字节都不动** —— 「全 arm64e 一致」比「瘦一半」安全 ✓。
    /// ⇒ 所以第一遍只分类、第二遍才改文件（半途改到一半才发现不能瘦，就已经把架构搞混装了）。
    private func stripArm64eArchitecture(in appURL: URL) throws {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        // 第一遍：只分类，一个字节都不改。
        var thinnable: [(url: URL, offset: UInt64, size: UInt64)] = []
        for case let url as URL in enumerator {
            switch machOStripScan(of: url) {
            case .irrelevant, .alreadyPlainArm64:
                continue
            case .fatThinnable(let offset, let size):
                thinnable.append((url, offset, size))
            case .blocksStripping:
                return
            }
        }

        // 第二遍：确认全树都能瘦，才逐个替换成 thin arm64。
        for item in thinnable {
            let url = item.url
            let handle = try? FileHandle(forReadingFrom: url)
            defer { try? handle?.close() }
            let arm64Offset = item.offset
            let arm64Size = item.size

            // 分块流式写入 arm64 slice
            let tempURL = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).arm64tmp")
            try? fileManager.removeItem(at: tempURL)
            guard fileManager.createFile(atPath: tempURL.path, contents: nil) else { continue }

            let writeHandle = try? FileHandle(forWritingTo: tempURL)
            defer { try? writeHandle?.close() }

            try? handle?.seek(toOffset: arm64Offset)
            var remaining = Int(arm64Size)
            let chunkSize = 10 * 1024 * 1024
            var success = true

            while remaining > 0 {
                let readSize = min(chunkSize, remaining)
                guard let chunk = try? handle?.read(upToCount: readSize),
                      chunk.count > 0 else {
                    success = false
                    break
                }
                try? writeHandle?.write(contentsOf: chunk)
                remaining -= chunk.count
            }

            guard success, remaining == 0 else {
                try? fileManager.removeItem(at: tempURL)
                continue
            }

            try? writeHandle?.close()
            do {
                try fileManager.removeItem(at: url)
                try fileManager.moveItem(at: tempURL, to: url)
            } catch {
                try? fileManager.removeItem(at: tempURL)
            }
        }
    }


    private static func signingFailure(
        reason: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(
            title: "无法签名",
            reason: reason,
            recovery: "检查 IPA",
            code: code
        )
    }
}

struct IPAPluginPlan: Codable, Equatable, Sendable {
    struct Addition: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let name: String
    }

    var removals: Set<String> = []
    var additions: [Addition] = []

    var isEmpty: Bool { removals.isEmpty && additions.isEmpty }

    static func directory(for ipa: URL) throws -> URL {
        let attributes = try FileManager.default.attributesOfItem(atPath: ipa.path)
        guard let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else {
            throw IPAPluginEdit.failure("无法确认待安装包身份。")
        }
        return ipa.deletingLastPathComponent().appendingPathComponent(
            ".plugin-draft-\(inode.uint64Value)-\(size.uint64Value)-\(modified.timeIntervalSince1970.bitPattern).changes",
            isDirectory: true
        )
    }

    static func read(for ipa: URL) throws -> Self {
        let url = try directory(for: ipa).appendingPathComponent("plan.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func apply(to app: URL, ipa: URL, targetBundleIdentifier: String? = nil) throws {
        if !removals.isEmpty { try IPAPluginEdit.removeLibraries(removals, from: app) }
        try applyAdditions(to: app, ipa: ipa, targetBundleIdentifier: targetBundleIdentifier)
    }

    func applyAdditions(
        to app: URL, ipa: URL, targetBundleIdentifier: String?, originalBundleIdentifier: String? = nil
    ) throws {
        guard !additions.isEmpty else { return }
        let staged = try Self.directory(for: ipa)
        let edits = try additions.map { item in
            try Task.checkCancellation()
            guard ArchivePathValidator.isSafe(item.name), !item.name.contains("/") else {
                throw IPAPluginEdit.failure("插件文件名无效。")
            }
            let source = staged.appendingPathComponent(item.id.uuidString, isDirectory: true).appendingPathComponent(item.name)
            return try IPAPluginEdit.importing(source)
        }
        try IPAPluginEdit.applyAdditions(edits, to: app, targetBundleIdentifier: targetBundleIdentifier,
                                        originalBundleIdentifier: originalBundleIdentifier)
    }
}

struct IPAPluginArtifactInventory: Sendable {
    let plugins: [String]
    let swiftRuntimes: [String]
    let managedComponents: Set<String>
    let managedLoads: Set<IPAPluginLoad>
    let removedPaths: Set<String>
}

struct IPAPluginLoad: Hashable, Sendable {
    let host: String
    let library: String
}

struct IPAPluginLibrary: Identifiable, Sendable {
    let path: String
    let components: [String]

    var id: String { path }
    var name: String { IPAPluginEdit.displayName(path) }
}

enum IPAPluginEdit: Sendable {
    static func isDynamicLibrary(at url: URL) -> Bool {
        guard let slices = try? IPAPluginMachO.read(url, fileType: 6, ignoringLegacyArchitectures: true) else { return false }
        return slices.contains(where: IPAPluginMachO.isDeviceIOS)
    }

    case add(URL)
    case addDeb(DebPluginPackage)
    case remove(String)
    indirect case replace(String, with: IPAPluginEdit)

    private static let managedDirectory = "Frameworks/SealPlugins"
    private static let groupSuffix = ".sealplugin"
    private static let runtimeDirectory = "Frameworks/SealPluginRuntime"
    private static let runtimeLibrary = runtimeDirectory + "/libellekit.dylib"
    private static let runtimeLicense = runtimeDirectory + "/ElleKit-LICENSE.txt"

    static func list(in ipa: URL) throws -> [String] {
        try list(in: ZIPFoundation.Archive(url: ipa, accessMode: .read))
    }

    static func importing(_ url: URL) throws -> Self {
        switch url.pathExtension.lowercased() {
        case "dylib":
            guard isDynamicLibrary(at: url) else { throw failure("「\(url.lastPathComponent)」没有可用的 iOS 动态库。") }
            return .add(url)
        case "deb", "zip":
            return .addDeb(try DebPluginPackage(source: url))
        default:
            throw failure("请选择 .dylib、.deb 或 .zip 文件。")
        }
    }

    static func preparePickerImports(
        _ urls: [URL], appIPA: URL? = nil, targetBundleIdentifier: String? = nil
    ) throws -> [URL] {
        let fm = FileManager.default
        var prepared: [URL] = []
        do {
            for url in urls {
                try Task.checkCancellation()
                guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    prepared.append(url)
                    continue
                }
                let kind = url.pathExtension.lowercased()
                guard ["framework", "bundle"].contains(kind),
                      let entries = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else {
                    throw failure("请选择动态 Framework 或资源 Bundle。")
                }
                if kind == "framework" {
                    let executable = try frameworkExecutable(at: url.appendingPathComponent("Info.plist"))
                    guard isDynamicLibrary(at: url.appendingPathComponent(executable)) else {
                        throw failure("「\(url.lastPathComponent)」没有可用的 iOS 动态库。")
                    }
                }
                var remaining = 128 * 1024 * 1024
                for case let entry as URL in entries {
                    try Task.checkCancellation()
                    let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isSymbolicLink != true else { throw failure("插件目录包含符号链接。") }
                    if values.isRegularFile == true {
                        guard let size = values.fileSize, size >= 0, size <= remaining else {
                            throw failure("插件目录体积超出限制。")
                        }
                        remaining -= size
                    }
                }
                let output = url.appendingPathExtension("zip")
                try fm.zipItem(at: url, to: output, shouldKeepParent: true, compressionMethod: .deflate)
                prepared.append(output)
            }
            try preflightImports(prepared, appIPA: appIPA, targetBundleIdentifier: targetBundleIdentifier)
            for (original, output) in zip(urls, prepared) where original != output {
                try fm.removeItem(at: original)
            }
            return prepared
        } catch {
            for url in urls { SealPickedFileCopy.discard(at: url) }
            throw error
        }
    }

    /// Compare the full ID first, then allow the Team suffix added by Apple ID signing.
    private static func pluginTargetMatches(_ target: String, candidate: String) -> Bool {
        if candidate.caseInsensitiveCompare(target) == .orderedSame { return true }
        guard let dot = candidate.lastIndex(of: ".") else { return false }
        let suffix = candidate[candidate.index(after: dot)...]
        guard suffix.utf8.count == 10, suffix.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
        }) else { return false }
        let base = String(candidate[..<dot])
        if base.caseInsensitiveCompare(target) == .orderedSame { return true }
        // Older Seal builds used <bundle>.seal.<team> instead of <bundle>.<team>.
        return base.caseInsensitiveCompare(target + ".seal") == .orderedSame
    }

    static func preflightImports(_ urls: [URL], appIPA: URL? = nil, targetBundleIdentifier: String? = nil) throws {
        let source = try appIPA.map { try ZIPFoundation.Archive(url: $0, accessMode: .read) }
        let entries: [String: ZIPFoundation.Entry] = source.map { archive in
            let encoding = IPAArchivePathPolicy.selectEncoding(
                utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
            )
            return archiveBundleEntries(archive, encoding: encoding)
        } ?? [:]
        let hosts = source.map { archivedHosts(in: $0, entries: entries) } ?? []
        let main = hosts.first { !$0.executable.contains("/") }
        var hostSlices: [String: [IPAPluginMachO.Slice]] = [:]

        func validate(_ library: URL, filters: [DebPluginPackage.Filter]) throws {
            let deviceLibraries = try IPAPluginMachO.read(library, fileType: 6, ignoringLegacyArchitectures: true)
                .filter(IPAPluginMachO.isDeviceIOS)
            guard !deviceLibraries.isEmpty else { throw failure("「\(library.lastPathComponent)」没有 iOS 真机架构。") }
            guard let source else { return }
            guard let main else { throw failure("无法找到主程序，请检查应用安装包。") }
            let selected = try matchingHosts(for: library.lastPathComponent, filters: filters, hosts: hosts, main: main,
                                             targetBundleIdentifier: targetBundleIdentifier)
            for host in selected {
                try Task.checkCancellation()
                if hostSlices[host.executable] == nil, let entry = entries[host.executable] {
                    let prefix = try archivePrefix(entry, in: source, limit: 512 * 1024)
                    if let slices = IPAPluginMachO.deviceSlices(in: prefix, fileSize: entry.uncompressedSize) {
                        hostSlices[host.executable] = slices
                    } else if IPAPluginMachO.isMachOHeader(prefix) {
                        let file = FileManager.default.temporaryDirectory.appendingPathComponent("SealPluginHost-\(UUID())")
                        defer { try? FileManager.default.removeItem(at: file) }
                        guard try source.extract(entry, to: file) == entry.checksum else {
                            throw failure("「\((host.executable as NSString).lastPathComponent)」的完整性校验失败。")
                        }
                        hostSlices[host.executable] = try IPAPluginMachO.read(file, ignoringLegacyArchitectures: true)
                            .filter(IPAPluginMachO.isDeviceIOS)
                    }
                }
                guard let slices = hostSlices[host.executable], !slices.isEmpty else {
                    throw failure("「\((host.executable as NSString).lastPathComponent)」没有可核验的 iOS 真机架构。")
                }
                // The signing workspace may thin a universal host. Reject early only when
                // the original host doesn't have any compatible device slice at all.
                guard slices.contains(where: { target in deviceLibraries.contains {
                    IPAPluginMachO.matchesArchitecture($0, executable: target)
                } }) else {
                    throw architectureMismatch(library, hosts: [host], required: slices, supplied: deviceLibraries)
                }
            }
        }

        for url in urls {
            try Task.checkCancellation()
            let edit = try importing(url)
            switch edit {
            case .add(let library):
                try validate(library, filters: [])
            case .addDeb(let package):
                let selected = try components(of: package, hosts: hosts, target: targetBundleIdentifier)
                for path in try pluginCodePaths(in: selected.files) {
                    try validate(pluginBinary(for: path, in: selected.files), filters: selected.filters)
                }
            default:
                break
            }
        }
    }

    static func injectedInventory(ipa: URL) throws -> [IPAPluginLibrary] {
        let archive = try ZIPFoundation.Archive(url: ipa, accessMode: .read)
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let files = archive.compactMap { entry -> (String, ZIPFoundation.Entry)? in
            guard entry.type == .file else { return nil }
            let path = encoding.path(for: entry)
            guard ArchivePathValidator.isSafe(path) else { return nil }
            return (path, entry)
        }
        guard let plist = files.first(where: { IPAArchivePathPolicy.isMainInfoPlist($0.0) }) else {
            throw failure("找不到待安装包的主应用。")
        }
        let prefix = (plist.0 as NSString).deletingLastPathComponent + "/"
        let entriesByPath = Dictionary(files.map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
        var frameworkExecutables = Set<String>()
        for (path, entry) in files where path.hasPrefix(prefix) && path.lowercased().hasSuffix(".framework/info.plist")
            && entry.uncompressedSize <= 1024 * 1024 {
            if let executable = frameworkExecutable(in: try archivePrefix(entry, in: archive, limit: Int(entry.uncompressedSize) + 1)) {
                frameworkExecutables.insert((path as NSString).deletingLastPathComponent + "/" + executable)
            }
        }
        let addedLoads = try injectedLoadTargets(in: archive, files: entriesByPath, appPrefix: prefix)
        var libraries: [(path: String, injected: Bool)] = []
        for (path, entry) in files where path.hasPrefix(prefix) && entry.uncompressedSize >= 28 {
            try Task.checkCancellation()
            let relative = String(path.dropFirst(prefix.count))
            guard relative != runtimeLibrary else { continue }
            let parts = relative.split(separator: "/")
            let hasTweakLocation = parts.contains("DynamicLibraries") || parts.contains("TweakInject")
            if !addedLoads.contains(path), !relative.hasPrefix(managedDirectory + "/"), !hasTweakLocation,
               !isLibraryName((path as NSString).lastPathComponent), !frameworkExecutables.contains(path) {
                continue
            }
            let header = try archivePrefix(entry, in: archive, limit: 32 * 1024)
            guard IPAPluginMachO.isMachOHeader(header) else { continue }
            var inspection = IPAPluginMachO.libraryInspection(in: header, fileSize: entry.uncompressedSize)
            if inspection == nil && IPAPluginMachO.needsFullLibraryInspection(header) {
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("SealDylibHeader-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard try archive.extract(entry, to: temporary) == entry.checksum else {
                    throw failure("动态库校验失败：\((path as NSString).lastPathComponent)。")
                }
                inspection = IPAPluginMachO.libraryInspection(at: temporary)
                if inspection == nil, !IPAPluginMachO.isFatHeader(header) {
                    throw failure("无法读取动态库：\((path as NSString).lastPathComponent)。")
                }
            }
            if let inspection {
                let filterPath = ((path as NSString).deletingPathExtension as NSString).appendingPathExtension("plist")
                let hasFilter: Bool
                if isLibraryName((path as NSString).lastPathComponent), let filterPath,
                   let filter = entriesByPath[filterPath], filter.uncompressedSize <= 1024 * 1024 {
                    hasFilter = isTweakFilter(try archivePrefix(filter, in: archive, limit: Int(filter.uncompressedSize) + 1))
                } else {
                    hasFilter = false
                }
                let addedLoad = addedLoads.contains(path) && !isBundledSwiftRuntime(relative)
                libraries.append((relative, inspection || hasTweakLocation || hasFilter || addedLoad))
            }
        }
        var grouped = Dictionary(grouping: libraries) { item -> String in
            let parts = item.path.split(separator: "/")
            if parts.count >= 4, parts[0] == "Frameworks", parts[1] == "SealPlugins",
               parts[2].hasSuffix(groupSuffix) {
                return parts.prefix(3).joined(separator: "/")
            }
            return item.path
        }
        let resources = managedResourceFiles(Set(files.filter { $0.0.hasPrefix(prefix) }.map { String($0.0.dropFirst(prefix.count)) }
            .filter { $0.hasPrefix(managedDirectory + "/") }))
        for (group, paths) in resources {
            grouped[group, default: []].append(contentsOf: paths.map { ($0, true) })
        }
        return grouped.compactMap { path, items -> IPAPluginLibrary? in
            let isGroup = path.hasSuffix(groupSuffix)
            guard isGroup || items.contains(where: \.injected) else { return nil }
            return IPAPluginLibrary(path: path, components: isGroup ? Set(items.map(\.path)).sorted() : [])
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private static func injectedLoadTargets(
        in archive: ZIPFoundation.Archive, files: [String: ZIPFoundation.Entry], appPrefix: String
    ) throws -> Set<String> {
        let entries = Dictionary(uniqueKeysWithValues: files.compactMap { path, entry in
            path.hasPrefix(appPrefix) ? (String(path.dropFirst(appPrefix.count)), entry) : nil
        })
        let available = Set(entries.keys)
        let scans = archivedHostLoads(in: archive, entries: entries, appendedOnly: true)
        try Task.checkCancellation()
        return Set(scans.flatMap { host, slices in
            slices.flatMap { resolvedLoads($0, host: host, files: available).map { appPrefix + $0.library } }
        })
    }

    private static func archivePrefix(_ entry: ZIPFoundation.Entry, in archive: ZIPFoundation.Archive, limit: Int) throws -> Data {
        var data = Data()
        do {
            _ = try archive.extract(entry) { chunk in
                data.append(chunk.prefix(limit - data.count))
                if data.count == limit { throw PrefixRead.complete }
            }
        } catch PrefixRead.complete {}
        return data
    }

    /// An iPhone-only copy can omit companion bundles, but cannot lose a required library or a retained file link.
    static func validateComponentRemoval(_ components: [URL], from app: URL) throws {
        guard !components.isEmpty else { return }
        let fm = FileManager.default
        let root = app.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.path + "/"
        let removed = components.map { root.appendingPathComponent(relativePath(of: $0, in: app)).standardizedFileURL.path }
        func isRemoved(_ path: String) -> Bool {
            removed.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        func removalFailure(consumer: URL, dependency: String) -> ImportFailure {
            ImportFailure(
                title: "配套组件无法移除",
                reason: "\(consumer.lastPathComponent) 仍依赖 \(dependency)。请使用开发者提供的独立 iPhone 版 IPA。",
                recovery: "关联组件需要与应用一起保留。",
                code: "SEAL-SIGN-401d"
            )
        }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        var traversalError: Error?
        guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, error in
            traversalError = error
            return false
        }) else { throw failure("无法读取应用的配套组件依赖。") }
        var executables: [URL: URL] = [:]
        for case let url as URL in entries {
            try Task.checkCancellation()
            let path = url.standardizedFileURL.path
            if isRemoved(path) {
                entries.skipDescendants()
                continue
            }
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                let destination = try fm.destinationOfSymbolicLink(atPath: path)
                let target = destination.hasPrefix("/") ? URL(fileURLWithPath: destination)
                    : url.deletingLastPathComponent().appendingPathComponent(destination)
                if isRemoved(target.standardizedFileURL.path) || isRemoved(target.resolvingSymlinksInPath().path) {
                    throw removalFailure(consumer: url, dependency: target.lastPathComponent)
                }
                continue
            }
            guard values.isRegularFile == true, MachOParser.isMachOBinary(at: url) else { continue }
            var host = url.deletingLastPathComponent()
            while host.path.hasPrefix(rootPath), !["app", "appex"].contains(host.pathExtension.lowercased()) {
                host.deleteLastPathComponent()
            }
            let executable: URL
            if let known = executables[host] {
                executable = known
            } else if let data = try? Data(contentsOf: host.appendingPathComponent("Info.plist")),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let name = info["CFBundleExecutable"] as? String, isFileName(name) {
                executable = host.appendingPathComponent(name)
                executables[host] = executable
            } else {
                executable = url
            }
            for reference in try IPAPluginMachO.requiredLibraryReferences(at: url).sorted() {
                let candidates = resolveDependency(reference, consumer: url, executable: executable, app: root)
                if candidates.contains(where: { candidate in
                    fm.fileExists(atPath: candidate) && (isRemoved(candidate)
                        || isRemoved(URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path))
                }) {
                    throw removalFailure(consumer: url, dependency: (reference as NSString).lastPathComponent)
                }
            }
        }
        if let traversalError { throw traversalError }
    }

    private static func relativePath(of component: URL, in app: URL) -> String {
        String(component.standardizedFileURL.path.dropFirst(app.standardizedFileURL.path.count + 1))
    }

    static func removeLibraries(_ paths: Set<String>, from app: URL, retaining: Set<String> = []) throws {
        let fm = FileManager.default
        let rootPath = app.resolvingSymlinksInPath().standardizedFileURL.path
        var targets: [URL] = []
        var managed = Set<String>()
        var codeNames = Set<String>()
        for path in paths.sorted() {
            try Task.checkCancellation()
            guard ArchivePathValidator.isSafe(path), !path.isEmpty else { throw failure("无法识别此库的位置。") }
            let target = app.appendingPathComponent(path).resolvingSymlinksInPath()
            guard target.path.hasPrefix(rootPath + "/"), fm.fileExists(atPath: target.path) else {
                throw failure("包内找不到「\(displayName(path))」。")
            }
            let parent = target.deletingLastPathComponent()
            if (path as NSString).deletingLastPathComponent == managedDirectory, path.hasSuffix(groupSuffix) {
                let entries = try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
                codeNames.formUnion(try pluginCodePaths(in: entries).map { ($0 as NSString).lastPathComponent })
                managed.insert(target.path)
                targets.append(target)
            } else {
                guard path != runtimeLibrary, !isBundledSwiftRuntime(path) else {
                    throw failure("运行库会随所需插件处理。")
                }
                guard IPAPluginMachO.libraryInspection(at: target) != nil else { throw failure("「\(displayName(path))」不是可移除的动态库。") }
                codeNames.insert(target.lastPathComponent)
                if parent.pathExtension.lowercased() == "framework",
                   (try? frameworkExecutable(at: parent.appendingPathComponent("Info.plist"))) == target.lastPathComponent {
                    targets.append(parent)
                } else {
                    targets.append(target)
                    let filter = target.deletingPathExtension().appendingPathExtension("plist")
                    if let size = try? filter.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                       size <= 1024 * 1024, let data = try? Data(contentsOf: filter), isTweakFilter(data) {
                        targets.append(filter)
                    }
                }
            }
        }
        let targetPaths = Set(targets.map(\.path))
        if codeNames.isEmpty {
            for target in targetPaths.sorted() { try fm.removeItem(atPath: target) }
            return
        }
        func isRemoved(_ path: String) -> Bool {
            targetPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        let info = try Data(contentsOf: app.appendingPathComponent("Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard let name = plist?["CFBundleExecutable"] as? String, isFileName(name),
              let entries = fm.enumerator(at: app, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw failure("无法检查应用的动态库依赖。")
        }
        let main = app.appendingPathComponent(name).resolvingSymlinksInPath()
        let available = try bundleFiles(in: app)
        let hosts = Dictionary(diskHosts(in: app, files: available).map { ($0.executable, $0.kind) },
                               uniquingKeysWith: { first, _ in first })
        let hasBundledRuntime = available.contains(runtimeLibrary) && available.contains(runtimeLicense)
        var removedWeakExports: Set<Data>?
        func weakExportsBeingRemoved() throws -> Set<Data> {
            if let removedWeakExports { return removedWeakExports }
            var exports = Set<Data>()
            for path in available where isRemoved(rootPath + "/" + path) {
                try Task.checkCancellation()
                let file = app.appendingPathComponent(path)
                if MachOParser.isMachOBinary(at: file) {
                    exports.formUnion(try IPAPluginMachO.weakLookupExports(at: file))
                }
            }
            removedWeakExports = exports
            return exports
        }
        var retainedRuntimeReference = false
        for case let url as URL in entries {
            try Task.checkCancellation()
            let consumer = url.resolvingSymlinksInPath()
            guard consumer.path.hasPrefix(rootPath + "/"), !isRemoved(consumer.path),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  MachOParser.isMachOBinary(at: consumer) else { continue }
            let relative = String(consumer.path.dropFirst(rootPath.count + 1))
            let scans: [IPAPluginMachO.InjectedLoads]
            do {
                scans = try IPAPluginMachO.hostLoads(at: consumer)
            } catch is CancellationError {
                throw CancellationError()
            } catch let problem as ImportFailure {
                throw failure("无法读取「\(relative)」的动态库依赖。\(problem.reason)")
            }
            var resolved = Set<String>()
            var managedReferences = Set<String>()
            for scan in scans {
                if hasBundledRuntime, !retainedRuntimeReference {
                    retainedRuntimeReference = resolvedLoads(scan, host: relative, files: available)
                        .contains { $0.library == runtimeLibrary }
                }
                for reference in scan.references where codeNames.contains((reference as NSString).lastPathComponent) {
                    let query = IPAPluginMachO.InjectedLoads(references: [reference], runpaths: scan.runpaths)
                    let hits = resolvedLoads(query, host: relative, files: available)
                    let candidates = hits.isEmpty
                        ? resolveDependency(reference, consumer: consumer, executable: main, app: app)
                        : Set(hits.map { rootPath + "/" + $0.library })
                    let removed = candidates.filter {
                        isRemoved($0) && (hosts[relative] != nil || !retaining.contains($0))
                    }
                    guard !removed.isEmpty else { continue }
                    resolved.insert(reference)
                    if hosts[relative] != nil, !hits.isEmpty,
                       removed.allSatisfy({ path in managed.contains { path.hasPrefix($0 + "/") } }) {
                        managedReferences.insert(reference)
                    }
                }
            }
            guard !resolved.isEmpty else { continue }
            let externalReferences = resolved.subtracting(managedReferences)
            let slices: [IPAPluginMachO.Slice]
            do {
                let kind = hosts[relative] ?? (IPAPluginMachO.libraryInspection(at: consumer) == nil ? 2 : 6)
                slices = try IPAPluginMachO.read(consumer, fileType: kind, ignoringLegacyArchitectures: true)
                guard !slices.isEmpty else { throw failure("没有可编辑的架构。") }
                try IPAPluginMachO.validateLibraryRemoval(
                    allReferences: resolved, externalReferences: externalReferences, slices: slices, at: consumer,
                    removedWeakExports: weakExportsBeingRemoved
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let problem as ImportFailure {
                let names = resolved.sorted().map { ($0 as NSString).lastPathComponent }.joined(separator: "、")
                throw failure("无法从「\(consumer.lastPathComponent)」移除「\(names)」。\(problem.reason)")
            }
            try IPAPluginMachO.rewrite(consumer, slices: slices) { slice in
                if externalReferences.isEmpty, let first = slice.commands.firstIndex(where: {
                    IPAPluginMachO.libraryPath($0).map(resolved.contains) == true
                }) {
                    guard slice.commands[first...].compactMap(IPAPluginMachO.libraryPath)
                        .allSatisfy({ reference in
                            let query = IPAPluginMachO.InjectedLoads(references: [reference], runpaths: [])
                            return resolvedLoads(query, host: relative, files: available)
                                .contains { $0.library.hasPrefix(managedDirectory + "/") }
                        }) else {
                        throw failure("「\(consumer.lastPathComponent)」的动态库顺序无法安全修改。")
                    }
                }
                return slice.commands.filter { IPAPluginMachO.libraryPath($0).map(resolved.contains) != true }
            }
        }
        for target in targetPaths.sorted(by: { $0.count < $1.count }) where fm.fileExists(atPath: target) {
            try fm.removeItem(atPath: target)
        }
        if hasBundledRuntime, !retainedRuntimeReference {
            try fm.removeItem(at: app.appendingPathComponent(runtimeLibrary))
            let license = app.appendingPathComponent(runtimeLicense)
            try fm.removeItem(at: license)
            let directory = license.deletingLastPathComponent()
            if try fm.contentsOfDirectory(atPath: directory.path).isEmpty { try fm.removeItem(at: directory) }
        }
    }

    /// A plugin is part of the signed app only when its library file and the main
    /// executable's load command are both present in the same archive.
    static func validateSignedArtifact(sourceIPA: URL, signedIPA: URL) throws -> [String] {
        let source = try ZIPFoundation.Archive(url: sourceIPA, accessMode: .read)
        let signed = try ZIPFoundation.Archive(url: signedIPA, accessMode: .read)
        return try validateSignedArtifact(source: source, signed: signed)
    }

    static func validateSignedArtifact(
        sourceIPA: URL,
        signedArchive: ZIPFoundation.Archive
    ) throws -> [String] {
        let source = try ZIPFoundation.Archive(url: sourceIPA, accessMode: .read)
        return try validateSignedArtifact(source: source, signed: signedArchive)
    }

    /// Validate only facts that can be proven from the final signed archive:
    /// the dylib exists, the app executable references it, and its code signature is valid.
    static func validateSignedArtifact(signedArchive: ZIPFoundation.Archive) throws -> [String] {
        let actual = libraryInventory(in: signedArchive)
        try verifyPluginCodeSignatures(actual.plugins + actual.swiftRuntimes + actual.pluginRuntimes, in: signedArchive)
        return actual.plugins
    }

    static func validateSignedArtifact(
        expectedPluginPaths: [String],
        signedArchive: ZIPFoundation.Archive
    ) throws -> [String] {
        let actual = try validateSignedArtifact(signedArchive: signedArchive)
        // Pending snapshots from older builds may have mislabeled a Swift runtime as a plugin.
        try compareInventories(
            expected: expectedPluginPaths.filter { !isBundledSwiftRuntime($0) },
            actual: actual
        )
        return actual
    }

    static func validateSignedArtifact(
        expected: IPAPluginArtifactInventory, signedIPA: URL
    ) throws -> [String] {
        let signed = try ZIPFoundation.Archive(url: signedIPA, accessMode: .read)
        let actual = libraryInventory(in: signed)
        try validateEditedArchive(expected: expected, archive: signed, actual: actual)
        try verifyPluginCodeSignatures(actual.plugins + actual.swiftRuntimes + actual.pluginRuntimes, in: signed)
        return actual.plugins
    }

    static func validateEditedArchive(expected: IPAPluginArtifactInventory, at url: URL) throws {
        let archive = try ZIPFoundation.Archive(url: url, accessMode: .read)
        try validateEditedArchive(expected: expected, archive: archive, actual: libraryInventory(in: archive))
    }

    private static func validateEditedArchive(
        expected: IPAPluginArtifactInventory, archive: ZIPFoundation.Archive, actual: PluginInventory
    ) throws {
        try compareInventories(expected: expected.plugins, actual: actual.plugins)
        try compareManagedComponents(expected: expected.managedComponents, actual: actual.managedComponents)
        guard expected.managedLoads == actual.managedLoads else {
            throw artifactFailure("签名产物的插件加载目标与工作区不一致。")
        }
        guard Set(expected.swiftRuntimes.map(inventoryIdentity)).isSubset(of: actual.swiftRuntimes.map(inventoryIdentity)) else {
            throw artifactFailure("签名产物缺少工作区中的 Swift 运行库或加载引用。")
        }
        guard !expected.removedPaths.isEmpty else { return }
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let entries = archiveBundleEntries(archive, encoding: encoding)
        let files = Set(entries.keys)
        for removed in expected.removedPaths {
            if let path = files.first(where: { $0 == removed || $0.hasPrefix(removed + "/") }) {
                throw artifactFailure("导出的 IPA 仍含已移除的组件：\(path)。")
            }
        }
        let removedNames = Set(expected.removedPaths.map { ($0 as NSString).lastPathComponent })
        let removedGroups = Set(removedNames.filter { $0.hasSuffix(groupSuffix) })
        let resolutionFiles = files.union(expected.removedPaths)
        for target in archivedHosts(in: archive, entries: entries) {
            try Task.checkCancellation()
            let host = target.executable
            guard let entry = entries[host], let scans = archivedLoads(for: entry, in: archive) else {
                throw artifactFailure("无法核对「\(host)」是否还引用已移除的插件。")
            }
            for scan in scans {
                if let reference = scan.references.first(where: { reference in
                    reference.contains("/SealPlugins/")
                        && reference.split(separator: "/").contains(where: { removedGroups.contains(String($0)) })
                }) {
                    throw artifactFailure("「\(host)」仍引用已移除的插件：\(reference)。")
                }
                let candidates = scan.references.filter { reference in
                    removedNames.contains((reference as NSString).lastPathComponent)
                }
                guard !candidates.isEmpty else { continue }
                let query = IPAPluginMachO.InjectedLoads(references: candidates, runpaths: scan.runpaths)
                if let staleLoad = resolvedLoads(query, host: host, files: resolutionFiles)
                    .first(where: { expected.removedPaths.contains($0.library) }) {
                    throw artifactFailure("「\(host)」仍引用已移除的组件「\(staleLoad.library)」。")
                }
            }
        }
    }

    private static func validateSignedArtifact(
        source: ZIPFoundation.Archive,
        signed: ZIPFoundation.Archive
    ) throws -> [String] {
        let expected = libraryInventory(in: source)
        let actual = libraryInventory(in: signed)
        let missingRuntimes = Set(expected.swiftRuntimes.map(inventoryIdentity))
            .subtracting(actual.swiftRuntimes.map(inventoryIdentity))
        guard missingRuntimes.isEmpty else {
            let names = missingRuntimes.sorted().map { ($0 as NSString).lastPathComponent }
            throw artifactFailure("签名产物缺少原包引用的 Swift 运行库或其加载引用：\(names.joined(separator: "、"))。")
        }
        try compareInventories(expected: expected.plugins, actual: actual.plugins)
        try compareManagedComponents(expected: expected.managedComponents, actual: actual.managedComponents)
        guard Set(expected.managedLoads.map(normalizedPluginLoad)) == Set(actual.managedLoads.map(normalizedPluginLoad)) else {
            throw artifactFailure("签名产物的插件加载目标与原包不一致。")
        }
        try verifyPluginCodeSignatures(actual.plugins + actual.swiftRuntimes + actual.pluginRuntimes, in: signed)
        return actual.plugins
    }

    private static func normalizedPluginLoad(_ load: IPAPluginLoad) -> IPAPluginLoad {
        let parts = load.host.split(separator: "/")
        guard parts.first == "Frameworks",
              (parts.count == 3 && parts[1].lowercased().hasSuffix(".framework"))
                || (parts.count == 2 && isLibraryName(String(parts[1]))) else { return load }
        return IPAPluginLoad(host: parts.dropFirst().joined(separator: "/"), library: load.library)
    }

    private static func compareManagedComponents(expected: Set<String>, actual: Set<String>) throws {
        let missing = expected.subtracting(actual).sorted().joined(separator: "、")
        let unexpected = actual.subtracting(expected).sorted().joined(separator: "、")
        guard missing.isEmpty, unexpected.isEmpty else {
            let details = [
                missing.isEmpty ? nil : "缺少组件：\(missing)",
                unexpected.isEmpty ? nil : "多出组件：\(unexpected)"
            ].compactMap { $0 }
            throw artifactFailure("签名产物的插件组件不一致。\(details.joined(separator: "；"))。")
        }
    }

    private static func compareInventories(expected: [String], actual: [String]) throws {
        let expectedIdentities = Set(expected.map(inventoryIdentity))
        let actualIdentities = Set(actual.map(inventoryIdentity))
        guard expectedIdentities == actualIdentities else {
            let missing = expectedIdentities.subtracting(actualIdentities).sorted()
            let unexpected = actualIdentities.subtracting(expectedIdentities).sorted()
            var details: [String] = []
            if !missing.isEmpty { details.append("签名后缺少：" + missing.joined(separator: "、")) }
            if !unexpected.isEmpty { details.append("签名后多出：" + unexpected.joined(separator: "、")) }
            throw ImportFailure(
                title: "插件未能随应用完成签名",
                reason: "待签名包识别到 \(expectedIdentities.count) 个可加载插件，签名产物识别到 \(actualIdentities.count) 个。\(details.joined(separator: "；"))已停止安装。",
                recovery: "检查插件文件和依赖后重新签名。",
                code: "SEAL-PLUGIN-003",
                condition: .signedArtifactInvalid,
                action: .retry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .signing
            )
        }
    }

    private static func verifyPluginCodeSignatures(
        _ inventory: [String],
        in archive: ZIPFoundation.Archive
    ) throws {
        guard inventory.isEmpty == false else { return }
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let entries = archive.compactMap { entry -> (String, ZIPFoundation.Entry)? in
            guard entry.type == .file else { return nil }
            return (encoding.path(for: entry), entry)
        }
        guard let appRoot = entries.compactMap({ entry -> String? in
            let path = entry.0
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count == 3, parts[0] == "Payload", parts[1].hasSuffix(".app"), parts[2] == "Info.plist" else {
                return nil
            }
            return "Payload/\(parts[1])"
        }).first else {
            throw artifactFailure("签名产物中找不到主应用目录，无法核验插件签名。")
        }

        let frameworkExecutables = archivedFrameworkExecutables(in: archive, encoding: encoding)
        let libraryPaths = Set(inventory.flatMap { path -> [String] in
            let parts = path.split(separator: "/").map(String.init)
            if parts.count >= 3, parts[0] == "Frameworks", parts[1] == "SealPlugins",
               parts[2].hasSuffix(groupSuffix) {
                let group = path.hasSuffix("/") ? path : path + "/"
                return entries.compactMap { archivePath, _ in
                    guard archivePath.hasPrefix(appRoot + "/" + group) else { return nil }
                    let relative = String(archivePath.dropFirst((appRoot + "/").count))
                    return (isLibraryName(String(relative.dropFirst(group.count)))
                            || frameworkExecutables.contains(relative)) ? relative : nil
                }
            }
            return isLibraryName((path as NSString).lastPathComponent) ? [path] : []
        }).sorted()
        guard !libraryPaths.isEmpty else { return } // Resource-only groups are validated as files.

        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SealPluginSignatureCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        for (index, libraryPath) in libraryPaths.enumerated() {
            let archivePath = appRoot + "/" + libraryPath
            guard let entry = entries.first(where: { $0.0 == archivePath })?.1 else {
                throw artifactFailure("签名产物缺少插件库：\(libraryPath)")
            }
            guard entry.uncompressedSize <= 128 * 1024 * 1024 else {
                throw artifactFailure("插件库 \((libraryPath as NSString).lastPathComponent) 超过安全核验大小，已停止安装。")
            }
            let temporaryLibrary = temporaryDirectory.appendingPathComponent("\(index)-\((libraryPath as NSString).lastPathComponent)")
            _ = try archive.extract(entry, to: temporaryLibrary)
            let verification = SignatureVerifier.verify(url: temporaryLibrary, deep: false, strict: false)
            guard verification.isValid else {
                let detail = verification.errors.prefix(3).joined(separator: "；")
                throw artifactFailure(
                    "插件库 \((libraryPath as NSString).lastPathComponent) 的代码签名无效。\(detail.isEmpty ? "" : "\(detail)。")"
                )
            }
        }
    }

    private static func inventoryIdentity(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 3, parts[0] == "Frameworks", parts[1] == "SealPlugins",
           parts[2].hasSuffix(groupSuffix) {
            return "managed/" + displayName(parts[2]).lowercased()
        }
        // Signing normalization moves root-level dylibs into Frameworks/. Compare them by
        // library filename so the physical layout change does not look like plugin loss.
        let parent = parts.dropLast()
        let scope = parent.last == "Frameworks" ? parent.dropLast() : parent[...]
        return "library/" + (scope + parts.suffix(1)).joined(separator: "/").lowercased()
    }

    private static func artifactFailure(_ reason: String) -> ImportFailure {
        ImportFailure(
            title: "插件未能随应用完成签名",
            reason: reason,
            recovery: "检查插件文件和依赖后重新签名。",
            code: "SEAL-PLUGIN-003",
            condition: .signedArtifactInvalid,
            action: .retry,
            retryDisposition: .manual,
            operation: .sign,
            origin: .signing
        )
    }

    static func list(in archive: ZIPFoundation.Archive) -> [String] {
        libraryInventory(in: archive).plugins
    }

    private static func archivedFrameworkExecutables(
        in archive: ZIPFoundation.Archive, encoding: IPAArchivePathEncoding
    ) -> Set<String> {
        Set(archive.compactMap { entry in
            let parts = encoding.path(for: entry).split(separator: "/")
            guard entry.type == .file, entry.uncompressedSize <= 1024 * 1024,
                  parts.count == 7, parts[0] == "Payload", parts[1].hasSuffix(".app"),
                  parts[2] == "Frameworks", parts[3] == "SealPlugins", parts[4].hasSuffix(groupSuffix),
                  parts[5].lowercased().hasSuffix(".framework"), parts[6] == "Info.plist" else { return nil }
            var data = Data()
            guard (try? archive.extract(entry, consumer: { data.append($0) })) == entry.checksum,
                  let executable = frameworkExecutable(in: data) else { return nil }
            return parts[2...5].joined(separator: "/") + "/" + executable
        })
    }

    private typealias PluginInventory = (
        plugins: [String], swiftRuntimes: [String], pluginRuntimes: [String],
        managedComponents: Set<String>, managedLoads: Set<IPAPluginLoad>
    )

    private static func archiveBundleEntries(
        _ archive: ZIPFoundation.Archive, encoding: IPAArchivePathEncoding
    ) -> [String: ZIPFoundation.Entry] {
        var entries: [String: ZIPFoundation.Entry] = [:]
        let mainInfo = archive.first { entry in
            let parts = encoding.path(for: entry).split(separator: "/")
            return entry.type == .file && parts.count == 3 && parts[0] == "Payload"
                && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }
        guard let mainInfo else { return [:] }
        let prefix = (encoding.path(for: mainInfo) as NSString).deletingLastPathComponent + "/"
        for entry in archive where entry.type == .file {
            let path = encoding.path(for: entry)
            if path.hasPrefix(prefix), ArchivePathValidator.isSafe(path) {
                entries[String(path.dropFirst(prefix.count))] = entry
            }
        }
        return entries
    }

    private static func archivedHosts(
        in archive: ZIPFoundation.Archive, entries: [String: ZIPFoundation.Entry]
    ) -> [PluginHost] {
        let files = Set(entries.keys)
        return files.filter(isHostInfo).sorted().compactMap { path in
            guard let info = entries[path], info.uncompressedSize <= 1024 * 1024,
                  let contents = try? archivePrefix(info, in: archive, limit: Int(info.uncompressedSize) + 1) else {
                return nil
            }
            return host(at: path, contents: contents, files: files)
        }
    }

    private static func libraryInventory(in archive: ZIPFoundation.Archive) -> PluginInventory {
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let entries = archiveBundleEntries(archive, encoding: encoding)
        let files = Set(entries.keys)
        var loads = Set(archivedHostLoads(in: archive, entries: entries).flatMap { path, scans in
            scans.flatMap { resolvedLoads($0, host: path, files: files) }
        })
        let frameworks = archivedFrameworkExecutables(in: archive, encoding: encoding)
        if files.contains(runtimeLibrary) {
            for path in pluginRuntimeConsumers(loads, frameworkExecutables: frameworks) {
                guard let entry = entries[path], let scans = archivedLoads(for: entry, in: archive) else { continue }
                loads.formUnion(scans.flatMap {
                    resolvedLoads($0, host: path, files: files).filter { $0.library == runtimeLibrary }
                })
            }
        }
        return libraryInventory(files: files, loads: loads, frameworkExecutables: frameworks)
    }

    private static func pluginRuntimeConsumers(
        _ loads: Set<IPAPluginLoad>, frameworkExecutables: Set<String>
    ) -> Set<String> {
        Set(loads.map(\.library).filter {
            $0.hasPrefix(managedDirectory + "/")
                && (isLibraryName(($0 as NSString).lastPathComponent) || frameworkExecutables.contains($0))
        })
    }

    private static func managedResourceFiles(_ files: Set<String>) -> [String: Set<String>] {
        var groups: [String: Set<String>] = [:]
        for path in files where path.hasPrefix(managedDirectory + "/") {
            let parts = path.split(separator: "/")
            guard parts.count >= 5, parts[2].hasSuffix(groupSuffix),
                  parts[3].lowercased().hasSuffix(".bundle"), !parts.contains("_CodeSignature") else { continue }
            groups[parts.prefix(3).joined(separator: "/"), default: []].insert(path)
        }
        return groups
    }

    private static func libraryInventory(
        files: Set<String>, loads: Set<IPAPluginLoad>, frameworkExecutables: Set<String>
    ) -> PluginInventory {
        var managedLibraries: [String: Set<String>] = [:]
        for path in files {
            let parts = path.split(separator: "/")
            guard parts.count >= 4, parts[0] == "Frameworks", parts[1] == "SealPlugins",
                  parts[2].hasSuffix(groupSuffix),
                  isLibraryName(parts.dropFirst(3).joined(separator: "/")) || frameworkExecutables.contains(path) else { continue }
            managedLibraries[parts.prefix(3).joined(separator: "/"), default: []].insert(path)
        }
        let referenced = Set(loads.map(\.library))
        let liveGroups = managedLibraries.filter { $0.value.isSubset(of: referenced) }
        let resourceGroups = managedResourceFiles(files)
        let groups = Set(liveGroups.keys).union(resourceGroups.keys.filter { managedLibraries[$0] == nil })
        let runtimeFiles = files.intersection([runtimeLibrary, runtimeLicense])
        let managedComponents = Set(liveGroups.values.flatMap { $0 })
            .union(groups.flatMap { resourceGroups[$0] ?? [] })
            .union(runtimeFiles)
        // Preserve the existing inventory contract for original libraries in the
        // app and extensions. Managed Frameworks are verified through their groups.
        let libraries = referenced.filter { isLibraryName(($0 as NSString).lastPathComponent)
            && !$0.hasPrefix(managedDirectory + "/") && $0 != runtimeLibrary }
        return (
            plugins: libraries.filter { !isBundledSwiftRuntime($0) }.union(groups).sorted(),
            swiftRuntimes: libraries.filter(isBundledSwiftRuntime).sorted(),
            pluginRuntimes: runtimeFiles.contains(runtimeLibrary) ? [runtimeLibrary] : [],
            managedComponents: managedComponents,
            managedLoads: Set(loads.filter { managedComponents.contains($0.library) })
        )
    }

    private static func archivedHostLoads(
        in archive: ZIPFoundation.Archive, entries: [String: ZIPFoundation.Entry], appendedOnly: Bool = false
    ) -> [String: [IPAPluginMachO.InjectedLoads]] {
        var result: [String: [IPAPluginMachO.InjectedLoads]] = [:]
        for host in archivedHosts(in: archive, entries: entries) {
            guard let entry = entries[host.executable] else { continue }
            result[host.executable] = archivedLoads(for: entry, in: archive, appendedOnly: appendedOnly)
        }
        return result
    }

    private static func archivedLoads(
        for entry: ZIPFoundation.Entry, in archive: ZIPFoundation.Archive, appendedOnly: Bool = false
    ) -> [IPAPluginMachO.InjectedLoads]? {
        guard !Task.isCancelled, let header = try? archivePrefix(entry, in: archive, limit: 512 * 1024),
              IPAPluginMachO.isMachOHeader(header) else { return nil }
        if let scans = IPAPluginMachO.hostLoads(in: header, fileSize: entry.uncompressedSize, appendedOnly: appendedOnly) {
            return scans
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("SealPluginExecutable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (try? archive.extract(entry, to: temporary)) == entry.checksum else { return nil }
        return try? IPAPluginMachO.hostLoads(at: temporary, appendedOnly: appendedOnly)
    }

    private static func resolvedLoads(
        _ scan: IPAPluginMachO.InjectedLoads, host: String, files: Set<String>
    ) -> Set<IPAPluginLoad> {
        let bundleRoot = "/SealPluginRoot/"
        let loader = (host as NSString).deletingLastPathComponent
        let pieces = host.split(separator: "/")
        let executableRoot = pieces.lastIndex(where: { $0.hasSuffix(".appex") })
            .map { pieces.prefix($0 + 1).joined(separator: "/") } ?? ""
        func path(_ root: String, _ suffix: String) -> String? {
            let full = (bundleRoot + root + "/" + suffix as NSString).standardizingPath
            guard full.hasPrefix(bundleRoot) else { return nil }
            return String(full.dropFirst(bundleRoot.count))
        }
        func expand(_ reference: String) -> String? {
            if reference.hasPrefix("@loader_path/") {
                return path(loader, String(reference.dropFirst("@loader_path/".count)))
            }
            if reference.hasPrefix("@executable_path/") {
                return path(executableRoot, String(reference.dropFirst("@executable_path/".count)))
            }
            guard !reference.hasPrefix("@"), !reference.hasPrefix("/") else { return nil }
            return path("", reference)
        }
        return Set(scan.references.compactMap { reference in
            if let library = expand(reference), files.contains(library) {
                return IPAPluginLoad(host: host, library: library)
            }
            guard reference.hasPrefix("@rpath/") else { return nil }
            let suffix = String(reference.dropFirst("@rpath/".count))
            let resolved = scan.runpaths.compactMap(expand).compactMap { path($0, suffix) }
            if let library = resolved.first(where: files.contains) {
                return IPAPluginLoad(host: host, library: library)
            }
            if let legacy = [executableRoot + "/Frameworks", "Frameworks", executableRoot]
                .compactMap({ path($0, suffix) }).first(where: files.contains) {
                return IPAPluginLoad(host: host, library: legacy)
            }
            return nil
        })
    }

    private static func isBundledSwiftRuntime(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let name = parts.last, name.hasPrefix("libswift"), isLibraryName(String(name)) else { return false }
        return parts.count == 1 || parts.dropLast().last == "Frameworks" || parts.dropLast().last?.hasSuffix(".appex") == true
    }

    private enum PrefixRead: Error { case complete }

    static func workspaceApp(in directory: URL) throws -> URL {
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let apps = try FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "app" && !IPAArchivePathPolicy.isPackagingMetadata($0.lastPathComponent) }
        guard apps.count == 1, let app = apps.first else { throw failure("插件工作区缺少唯一的主应用。") }
        return app
    }

    static func workspacePlugins(in directory: URL) throws -> [String] {
        try artifactInventory(at: workspaceApp(in: directory), removedPaths: []).plugins
    }

    static func artifactInventory(
        at app: URL, removedPaths: Set<String>, expectedAdditions: [String] = []
    ) throws -> IPAPluginArtifactInventory {
        let files = try bundleFiles(in: app)
        let hosts = diskHosts(in: app, files: files)
        guard hosts.contains(where: { !$0.executable.contains("/") }) else {
            throw failure("无法读取插件工作区的主程序。")
        }
        var loads = Set(try hosts.flatMap { host in
            try Task.checkCancellation()
            let scans = try IPAPluginMachO.hostLoads(at: app.appendingPathComponent(host.executable))
            return scans.flatMap { resolvedLoads($0, host: host.executable, files: files) }
        })
        let frameworkExecutables = Set(files.compactMap { path -> String? in
            let parts = path.split(separator: "/")
            guard parts.count == 5, parts[0] == "Frameworks", parts[1] == "SealPlugins",
                  parts[2].hasSuffix(groupSuffix), parts[3].lowercased().hasSuffix(".framework"),
                  parts[4] == "Info.plist",
                  let executable = try? frameworkExecutable(at: app.appendingPathComponent(path)) else { return nil }
            return parts.dropLast().joined(separator: "/") + "/" + executable
        })
        if files.contains(runtimeLibrary) {
            for path in pluginRuntimeConsumers(loads, frameworkExecutables: frameworkExecutables) {
                let scans = try IPAPluginMachO.hostLoads(at: app.appendingPathComponent(path))
                loads.formUnion(scans.flatMap {
                    resolvedLoads($0, host: path, files: files).filter { $0.library == runtimeLibrary }
                })
            }
        }
        let inventory = libraryInventory(files: files, loads: loads, frameworkExecutables: frameworkExecutables)
        let loaded = Set(inventory.plugins)
        let additions = Set(expectedAdditions.map { managedDirectory + "/" + $0 + groupSuffix })
        if let missing = additions.subtracting(loaded).sorted().first {
            throw failure("无法确认「\(displayName(missing))」的动态库及加载引用。")
        }
        return IPAPluginArtifactInventory(
            plugins: inventory.plugins, swiftRuntimes: inventory.swiftRuntimes,
            managedComponents: inventory.managedComponents, managedLoads: inventory.managedLoads, removedPaths: removedPaths.subtracting(additions)
        )
    }

    static func workspacePlugin(at path: String, in directory: URL) throws -> URL {
        guard ArchivePathValidator.isSafe(path), try workspacePlugins(in: directory).contains(path) else {
            throw failure("插件工作区中的文件已变化。")
        }
        return try workspaceApp(in: directory).appendingPathComponent(path)
    }

    static func exportWorkspacePlugin(_ path: String, from directory: URL) throws -> Export {
        let plugin = try workspacePlugin(at: path, in: directory)
        let fm = FileManager.default
        let grouped = path.hasSuffix(groupSuffix)
        var remaining = 128 * 1024 * 1024
        func checkFile(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard values.isSymbolicLink != true else { throw failure("插件包包含符号链接。") }
            if values.isRegularFile == true {
                guard let size = values.fileSize, size >= 0, size <= remaining else {
                    throw failure("插件包体积过大。")
                }
                remaining -= size
            } else if !grouped {
                throw failure("插件文件不可读取。")
            }
        }
        try checkFile(plugin)
        if grouped {
            guard let entries = fm.enumerator(at: plugin, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]) else {
                throw failure("无法读取插件目录。")
            }
            for case let file as URL in entries {
                try Task.checkCancellation()
                try checkFile(file)
            }
        }
        let temporary = fm.temporaryDirectory.appendingPathComponent("SealPluginExport-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        do {
            let name = displayName(path)
            let output: URL
            if grouped {
                output = temporary.appendingPathComponent((name as NSString).deletingPathExtension + ".zip")
                try fm.zipItem(at: plugin, to: output, shouldKeepParent: false, compressionMethod: .deflate)
            } else {
                output = temporary.appendingPathComponent(name)
                try fm.copyItem(at: plugin, to: output)
            }
            return Export(url: output, directory: temporary)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    final class Export: Identifiable, Sendable {
        let id = UUID()
        let url: URL
        private let directory: URL

        init(url: URL, directory: URL) {
            self.url = url
            self.directory = directory
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    static func exportSelection(paths: [String], files: [URL], from ipa: URL) throws -> Export {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("SealPluginSelection-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let exports: [Export]
            if paths.isEmpty {
                exports = []
            } else {
                let archive = try ZIPFoundation.Archive(url: ipa, accessMode: .read)
                let inventory = try injectedInventory(ipa: ipa)
                let requested = try pluginExportClosure(paths, inventory: inventory, archive: archive)
                exports = try requested.map { path in
                    try Task.checkCancellation()
                    return try export(path, from: archive)
                }
            }
            // Export owns its temporary directory. Keep it alive through the final copy.
            defer { withExtendedLifetime(exports) {} }
            let selected = exports.map(\.url) + files
            guard !selected.isEmpty else { throw failure("请先选择要提取的插件。") }
            if selected.count == 1, let file = selected.first {
                let output = directory.appendingPathComponent(file.lastPathComponent)
                try fm.copyItem(at: file, to: output)
                return Export(url: output, directory: directory)
            }
            let content = directory.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: content, withIntermediateDirectories: false)
            var usedNames = Set<String>()
            for file in selected {
                try Task.checkCancellation()
                let filename = file.lastPathComponent
                let stem = file.deletingPathExtension().lastPathComponent
                let suffix = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
                var name = filename
                var number = 2
                while !usedNames.insert(name.lowercased()).inserted {
                    name = "\(stem)-\(number)\(suffix)"
                    number += 1
                }
                try fm.copyItem(at: file, to: content.appendingPathComponent(name))
            }
            let output = directory.appendingPathComponent("插件.zip")
            try fm.zipItem(at: content, to: output, shouldKeepParent: false, compressionMethod: .deflate)
            return Export(url: output, directory: directory)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func pluginExportClosure(
        _ paths: [String], inventory: [IPAPluginLibrary], archive: ZIPFoundation.Archive
    ) throws -> [String] {
        let libraries = Dictionary(uniqueKeysWithValues: inventory.map { ($0.path, $0) })
        guard paths.allSatisfy({ libraries[$0] != nil }) else {
            throw failure("待安装包中的插件已变化，请重新打开插件管理。")
        }
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let entries = archiveBundleEntries(archive, encoding: encoding)
        let available = Set(entries.keys)
        let owners = Dictionary(inventory.flatMap { library in
            let components = library.components.isEmpty ? [library.path] : library.components
            return components.map { ($0, library.path) }
        }, uniquingKeysWith: { first, _ in first })
        var selected = Set<String>()
        var pending = Array(paths.reversed())
        var output: [String] = []
        while let path = pending.popLast() {
            try Task.checkCancellation()
            guard selected.insert(path).inserted, let library = libraries[path] else { continue }
            output.append(path)
            for component in (library.components.isEmpty ? [path] : library.components) where
                isLibraryName((component as NSString).lastPathComponent)
                    || (component as NSString).deletingLastPathComponent.lowercased().hasSuffix(".framework") {
                guard let entry = entries[component], let scans = archivedLoads(for: entry, in: archive) else { continue }
                let dependencies = Set(scans.flatMap { resolvedLoads($0, host: component, files: available) }
                    .compactMap { owners[$0.library] })
                pending.append(contentsOf: dependencies.subtracting(selected).sorted(by: >))
            }
        }
        return output
    }

    private static func export(_ path: String, from archive: ZIPFoundation.Archive) throws -> Export {
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let parts = path.split(separator: "/")
        let framework = parts.lastIndex(where: { $0.lowercased().hasSuffix(".framework") })
            .map { parts[...$0].joined(separator: "/") }
        let grouped = path.hasSuffix(groupSuffix)
        let stem = (path as NSString).deletingPathExtension
        let filterPath = stem + ".plist"
        let resourcePaths = [stem + ".bundle/", stem + ".resources.bundle/"]
        var includedSidecars = false
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("SealPluginExport-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let payload = directory.appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            var paths = Set<String>()
            var bundleRoot: String?
            var remaining: UInt64 = 128 * 1024 * 1024
            for entry in archive {
                try Task.checkCancellation()
                let source = encoding.path(for: entry)
                let parts = source.split(separator: "/")
                guard parts.count >= 3, parts[0] == "Payload", parts[1].hasSuffix(".app") else { continue }
                let relative = parts.dropFirst(2).joined(separator: "/")
                let destination: String
                if let framework {
                    guard relative.hasPrefix(framework + "/") else { continue }
                    let parent = (framework as NSString).deletingLastPathComponent
                    destination = parent.isEmpty ? relative : String(relative.dropFirst(parent.count + 1))
                } else if grouped {
                    guard relative.hasPrefix(path + "/") else { continue }
                    destination = String(relative.dropFirst(path.count + 1))
                } else if relative == path {
                    destination = displayName(path)
                } else if relative == filterPath, entry.type == .file, entry.uncompressedSize <= 1024 * 1024,
                          isTweakFilter(try archivePrefix(entry, in: archive, limit: Int(entry.uncompressedSize) + 1)) {
                    destination = "DynamicLibraries/" + (filterPath as NSString).lastPathComponent
                    includedSidecars = true
                } else if let resource = resourcePaths.first(where: { relative.hasPrefix($0) }) {
                    let parent = (String(resource.dropLast()) as NSString).deletingLastPathComponent
                    destination = parent.isEmpty ? relative : String(relative.dropFirst(parent.count + 1))
                    includedSidecars = true
                } else {
                    continue
                }
                if entry.type == .directory { continue }
                guard entry.type == .file, ArchivePathValidator.isSafe(source),
                      ArchivePathValidator.isSafe(destination),
                      bundleRoot == nil || bundleRoot == String(parts[1]),
                      paths.insert(destination.lowercased()).inserted,
                      UInt64(entry.uncompressedSize) <= remaining else {
                    throw failure("插件包条目冲突、路径不安全或体积过大。")
                }
                bundleRoot = String(parts[1])
                remaining -= UInt64(entry.uncompressedSize)
                let output = payload.appendingPathComponent(destination)
                try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                let checksum = try archive.extract(entry, to: output)
                guard checksum == entry.checksum else { throw failure("插件文件校验失败。") }
            }
            guard !paths.isEmpty else { throw failure("找不到可提取的插件文件。") }
            let name = displayName(path)
            if !grouped, framework == nil, !includedSidecars {
                return Export(url: payload.appendingPathComponent(name), directory: directory)
            }
            let outputName = framework.map { ($0 as NSString).lastPathComponent }
                ?? (name as NSString).deletingPathExtension
            let output = directory.appendingPathComponent(outputName + ".zip")
            try fm.zipItem(at: payload, to: output, shouldKeepParent: false, compressionMethod: .deflate)
            return Export(url: output, directory: directory)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    static func components(of path: String, in ipa: URL) throws -> [String] {
        let archive = try ZIPFoundation.Archive(url: ipa, accessMode: .read)
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let prefix = path.split(separator: "/").count
        return Set(archive.compactMap { entry -> String? in
            guard entry.type == .file else { return nil }
            let parts = encoding.path(for: entry).split(separator: "/")
            guard parts.count > prefix + 2, parts[0] == "Payload", parts[1].hasSuffix(".app"),
                  parts.dropFirst(2).prefix(prefix).joined(separator: "/") == path else { return nil }
            return String(parts[prefix + 2])
        }).sorted()
    }

    static func displayName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.hasSuffix(groupSuffix) ? String(name.dropLast(groupSuffix.count)) : name
    }

    var proposedName: String? {
        switch self {
        case .add(let url): url.lastPathComponent
        case .addDeb(let package): package.filename
        case .remove, .replace: nil
        }
    }

    private static func isFileName(_ name: String) -> Bool {
        ArchivePathValidator.isSafe(name) && !name.contains("/")
    }

    private static func isLibraryName(_ name: String) -> Bool {
        isFileName(name) && name.lowercased().hasSuffix(".dylib")
    }

    private static func frameworkExecutable(in info: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
              let executable = plist["CFBundleExecutable"] as? String, isFileName(executable) else { return nil }
        return executable
    }

    static func frameworkExecutable(at info: URL) throws -> String {
        guard let size = try info.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024,
              let executable = frameworkExecutable(in: try Data(contentsOf: info)) else {
            throw failure("Framework 的 Info.plist 缺少有效的 CFBundleExecutable。")
        }
        return executable
    }

    private static func pluginCodePaths(in files: [URL]) throws -> [String] {
        try files.compactMap { file in
            let name = file.lastPathComponent
            if isLibraryName(name) { return name }
            guard file.pathExtension.lowercased() == "framework" else { return nil }
            let executable = try frameworkExecutable(at: file.appendingPathComponent("Info.plist"))
            guard FileManager.default.fileExists(atPath: file.appendingPathComponent(executable).path) else {
                throw failure("Framework「\(name)」缺少标准 iOS 可执行文件或 Info.plist。")
            }
            return name + "/" + executable
        }
    }

    private struct DependencyProvider {
        let relativePath: String
        let binary: URL
    }

    private static func pluginBinary(for path: String, in files: [URL]) throws -> URL {
        guard let top = path.split(separator: "/").first,
              let file = files.first(where: { $0.lastPathComponent == top }) else {
            throw failure("找不到插件组件「\(path)」。")
        }
        return path.contains("/") ? file.appendingPathComponent((path as NSString).lastPathComponent) : file
    }

    static func applyAdditions(
        _ edits: [Self], to app: URL, targetBundleIdentifier: String? = nil, originalBundleIdentifier: String? = nil
    ) throws {
        guard !edits.isEmpty else { return }
        let hosts = diskHosts(in: app, files: try bundleFiles(in: app))
        var providers: [String: DependencyProvider] = [:]
        var pending: [(Self, PluginComponents?)] = []
        for edit in edits {
            try Task.checkCancellation()
            let files: [URL]
            switch edit {
            case .add(let url):
                pending.append((edit, nil))
                files = [url]
            case .addDeb(let package):
                let selected = try components(of: package, hosts: hosts, target: targetBundleIdentifier,
                                              original: originalBundleIdentifier)
                pending.append((edit, selected))
                files = selected.files
            default: throw failure("批量添加只能包含插件文件。")
            }
            guard let name = edit.proposedName else { throw failure("插件文件名无效。") }
            for codePath in try pluginCodePaths(in: files) {
                let binaryName = (codePath as NSString).lastPathComponent
                let path = managedDirectory + "/" + name + groupSuffix + "/" + codePath
                let provider = DependencyProvider(relativePath: path, binary: try pluginBinary(for: codePath, in: files))
                guard providers.updateValue(provider, forKey: binaryName) == nil else {
                    throw failure("本次选择的插件包含同名库「\(binaryName)」，请保留同一依赖的一个版本。")
                }
            }
        }
        for (edit, selected) in pending {
            try Task.checkCancellation()
            try edit.apply(to: app, batchProviders: providers, targetBundleIdentifier: targetBundleIdentifier,
                           originalBundleIdentifier: originalBundleIdentifier, hosts: hosts, selected: selected)
        }
    }

    func apply(to app: URL) throws {
        try apply(to: app, batchProviders: [:])
    }

    private func apply(
        to app: URL, batchProviders: [String: DependencyProvider], targetBundleIdentifier: String? = nil,
        originalBundleIdentifier: String? = nil, hosts: [PluginHost]? = nil, selected: PluginComponents? = nil
    ) throws {
        switch self {
        case .remove(let path):
            try Self.removeLibraries([path], from: app)
        case .replace(let path, let edit):
            // Preserve the legacy replacement contract: referenced files can be replaced
            // in place only when the incoming component supports the same architectures.
            let group = app.appendingPathComponent(path)
            let files: [URL]
            var replacement: PluginComponents?
            switch edit {
            case .add(let url): files = [url]
            case .addDeb(let package):
                let available = try hosts ?? Self.diskHosts(in: app, files: Self.bundleFiles(in: app))
                let choice = try Self.components(of: package, hosts: available, target: targetBundleIdentifier,
                                                 original: originalBundleIdentifier)
                replacement = choice
                files = choice.files
            default: throw Self.failure("请选择替换插件。")
            }
            var retained = Set<String>()
            if (path as NSString).deletingLastPathComponent == Self.managedDirectory,
               edit.proposedName == Self.displayName(path) {
                for relative in try Self.pluginCodePaths(in: files) {
                    let old = group.appendingPathComponent(relative)
                    guard FileManager.default.fileExists(atPath: old.path),
                          let top = relative.split(separator: "/").first,
                          let source = files.first(where: { $0.lastPathComponent == top }) else { continue }
                    let fresh = relative.contains("/") ? source.appendingPathComponent((relative as NSString).lastPathComponent) : source
                    let previous = try IPAPluginMachO.read(old, fileType: 6, ignoringLegacyArchitectures: true)
                    let next = try IPAPluginMachO.read(fresh, fileType: 6, ignoringLegacyArchitectures: true)
                    // Compare stored library slices independently of the current device's loader policy.
                    if previous.allSatisfy({ prior in
                        next.contains { IPAPluginMachO.matchesArchitecture($0, executable: prior, supportsPointerAuthentication: false) }
                    }) {
                        retained.insert(old.resolvingSymlinksInPath().path)
                    }
                }
            }
            try Self.removeLibraries([path], from: app, retaining: retained)
            try edit.apply(to: app, batchProviders: batchProviders, targetBundleIdentifier: targetBundleIdentifier,
                           originalBundleIdentifier: originalBundleIdentifier, hosts: hosts, selected: replacement)
        case .add(let source):
            let accessing = source.startAccessingSecurityScopedResource()
            defer { if accessing { source.stopAccessingSecurityScopedResource() } }
            guard Self.isLibraryName(source.lastPathComponent) else { throw Self.failure("请选择 .dylib 文件。") }
            try Self.inject([source], named: source.lastPathComponent, into: app, filters: [],
                            targetBundleIdentifier: targetBundleIdentifier, originalBundleIdentifier: originalBundleIdentifier,
                            hosts: hosts, batchProviders: batchProviders)
        case .addDeb(let package):
            let available = try hosts ?? Self.diskHosts(in: app, files: Self.bundleFiles(in: app))
            let choice = try selected ?? Self.components(of: package, hosts: available, target: targetBundleIdentifier,
                                                        original: originalBundleIdentifier)
            try Self.inject(choice.files, named: package.filename, into: app, filters: choice.filters,
                            targetBundleIdentifier: targetBundleIdentifier, originalBundleIdentifier: originalBundleIdentifier,
                            hosts: available, batchProviders: batchProviders)
        }
    }

    private static func resolveDependency(
        _ reference: String, consumer: URL, executable: URL, app: URL, consumerRunpaths: Set<String> = []
    ) -> Set<String> {
        func candidate(_ base: URL, _ suffix: String) -> String {
            base.appendingPathComponent(suffix).standardizedFileURL.path
        }
        if reference.hasPrefix("@loader_path/") {
            return [candidate(consumer.deletingLastPathComponent(), String(reference.dropFirst("@loader_path/".count)))]
        }
        if reference.hasPrefix("@executable_path/") {
            let components = executable.pathComponents
            let root = components.lastIndex(where: { $0.hasSuffix(".appex") || $0.hasSuffix(".app") })
                .map { NSString.path(withComponents: Array(components.prefix($0 + 1))) } ?? app.path
            return [candidate(URL(fileURLWithPath: root), String(reference.dropFirst("@executable_path/".count)))]
        }
        if reference.hasPrefix("@rpath/") {
            let suffix = String(reference.dropFirst("@rpath/".count))
            var paths: Set<String> = [candidate(app.appendingPathComponent("Frameworks"), suffix)]
            for binary in Set([consumer, executable]) {
                let runpaths = binary == consumer && !consumerRunpaths.isEmpty
                    ? consumerRunpaths : ((try? IPAPluginMachO.runpaths(at: binary)) ?? [])
                for runpath in runpaths {
                    guard !runpath.hasPrefix("@rpath/") else { continue }
                    let resolved = resolveDependency(runpath, consumer: binary, executable: executable, app: app)
                    paths.formUnion(resolved.map { candidate(URL(fileURLWithPath: $0), suffix) })
                }
            }
            return paths
        }
        if reference.hasPrefix("/") { return [URL(fileURLWithPath: reference).standardizedFileURL.path] }
        return [candidate(app, reference), candidate(consumer.deletingLastPathComponent(), reference)]
    }

    private static func isTweakFilter(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return false
        }
        return plist["Filter"] is [String: Any]
    }

    private struct PluginHost {
        let executable: String
        let kind: UInt64
        let identifier: String?
        let savedIdentifier: String?
    }

    /// Metadata for matching a package's declared targets only, never a signing identity.
    fileprivate static func savedIdentifier(_ info: [String: Any]) -> String? {
        for key in ["ALTBundleIdentifier", "ALTBundleID"] {
            guard let raw = info[key] as? String, raw.utf8.count <= 255 else { continue }
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard id.contains("."), !id.contains(".."), !id.hasPrefix("."), !id.hasSuffix("."),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 46 }) else { continue }
            return id
        }
        return nil
    }

    private static func host(
        at infoPath: String, contents: Data, files: Set<String>
    ) -> PluginHost? {
        let folder = (infoPath as NSString).deletingLastPathComponent
        guard let plist = try? PropertyListSerialization.propertyList(from: contents, format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String, isFileName(name) else { return nil }
        let executable = folder.isEmpty ? name : folder + "/" + name
        guard files.contains(executable) else { return nil }
        return PluginHost(executable: executable, kind: folder.hasSuffix(".framework") ? 6 : 2,
                          identifier: plist["CFBundleIdentifier"] as? String,
                          savedIdentifier: savedIdentifier(plist))
    }

    private static func isHostInfo(_ path: String) -> Bool {
        if path == "Info.plist" { return true }
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts.last == "Info.plist", !path.hasPrefix(managedDirectory + "/"),
              !parts.contains(where: { $0.hasSuffix(".app") }) else { return false }
        let folder = parts[parts.count - 2]
        return folder.hasSuffix(".appex") || folder.hasSuffix(".framework")
    }

    private static func bundleFiles(in app: URL) throws -> Set<String> {
        let root = app.resolvingSymlinksInPath().standardizedFileURL.path
        guard let entries = FileManager.default.enumerator(at: app, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw failure("无法读取插件工作区。")
        }
        var files = Set<String>()
        for case let url as URL in entries {
            try Task.checkCancellation()
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            if path.hasPrefix(root + "/") { files.insert(String(path.dropFirst(root.count + 1))) }
        }
        return files
    }

    private static func diskHosts(in app: URL, files: Set<String>) -> [PluginHost] {
        files.filter(isHostInfo).sorted().compactMap { path in
            let url = app.appendingPathComponent(path)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024,
                  let data = try? Data(contentsOf: url) else { return nil }
            return host(at: path, contents: data, files: files)
        }
    }

    private static func loaderReference(from executable: String, to library: String) -> String {
        let source = executable.split(separator: "/").dropLast()
        let destination = library.split(separator: "/")
        let shared = zip(source, destination).prefix { $0 == $1 }.count
        return "@loader_path/" + String(repeating: "../", count: source.count - shared)
            + destination.dropFirst(shared).joined(separator: "/")
    }

    static func rebaseManagedLoads(in app: URL, movedItem: String) throws {
        let directory = app.appendingPathComponent(managedDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let destination = "Frameworks/" + movedItem
        var suffix = ""
        if movedItem.hasSuffix(".framework") {
            let info = app.appendingPathComponent(destination + "/Info.plist")
            guard let executable = try? frameworkExecutable(at: info) else { return }
            suffix = "/" + executable
        }
        let path = destination + suffix
        let url = app.appendingPathComponent(path)
        let references = (try? IPAPluginMachO.hostLoads(at: url).flatMap(\.references)) ?? []
        let previous = "@loader_path/" + (suffix.isEmpty ? "" : "../") + managedDirectory + "/"
        guard references.contains(where: { $0.hasPrefix(previous) }) else { return }
        let slices = try IPAPluginMachO.read(url, fileType: 6, ignoringLegacyArchitectures: true)
        try IPAPluginMachO.rewrite(url, slices: slices) { slice in
            slice.commands.map { command in
                guard let reference = IPAPluginMachO.libraryPath(command), reference.hasPrefix(previous) else {
                    return command
                }
                let library = managedDirectory + "/" + reference.dropFirst(previous.count)
                guard ArchivePathValidator.isSafe(library) else { return command }
                return IPAPluginMachO.retarget(command, to: loaderReference(from: path, to: library))
            }
        }
    }

    private typealias PluginComponents = (files: [URL], filters: [DebPluginPackage.Filter])

    // Only omit a component explicitly targeting another app when a sibling explicitly
    // matches. An unfiltered helper or a resource cannot make a wrong package eligible.
    private static func components(
        of package: DebPluginPackage, hosts: [PluginHost], target: String?, original: String? = nil
    ) throws -> PluginComponents {
        let all = (package.files, package.filters)
        guard package.filters.contains(where: \.hasTargets),
              let main = hosts.first(where: { !$0.executable.contains("/") }) else { return all }
        var matched = false
        var excluded = Set<String>()
        var excludedFilters = Set<URL>()
        var firstMismatch: ImportFailure?
        for path in try pluginCodePaths(in: package.files) {
            try Task.checkCancellation()
            let rules = filters(for: path, in: package.filters)
            guard rules.contains(where: \.hasTargets) else { continue }
            do {
                _ = try matchingHosts(for: path, filters: rules, hosts: hosts, main: main,
                                     targetBundleIdentifier: target, originalBundleIdentifier: original)
                matched = true
            } catch let error as ImportFailure where error.code == "SEAL-PLUGIN-004" {
                firstMismatch = firstMismatch ?? error
                excluded.insert(String(path.prefix { $0 != "/" }))
                excludedFilters.formUnion(rules.map(\.source))
            }
        }
        guard let firstMismatch else { return all }
        guard matched else { throw firstMismatch }
        return (package.files.filter { !excluded.contains($0.lastPathComponent) },
                package.filters.filter { !excludedFilters.contains($0.source) })
    }

    private static func filters(for library: String, in filters: [DebPluginPackage.Filter]) -> [DebPluginPackage.Filter] {
        let file = (library as NSString).lastPathComponent
        let name = (file as NSString).deletingPathExtension
        return filters.filter {
            $0.basename.caseInsensitiveCompare(name) == .orderedSame ||
                $0.basename.caseInsensitiveCompare(file) == .orderedSame
        }
    }

    private static func matchingHosts(
        for library: String, filters: [DebPluginPackage.Filter], hosts: [PluginHost],
        main: PluginHost, targetBundleIdentifier: String?, originalBundleIdentifier: String? = nil
    ) throws -> [PluginHost] {
        let name = (((library as NSString).lastPathComponent) as NSString).deletingPathExtension
        let applicable = Self.filters(for: library, in: filters)
        guard applicable.contains(where: \.hasTargets) else { return [main] }
        let matched = hosts.filter { host in
            let executable = (host.executable as NSString).lastPathComponent
            var identifiers = [host.identifier, host.savedIdentifier].compactMap { $0 }
            let original = originalBundleIdentifier ?? main.identifier
            if host.executable == main.executable {
                if let original { identifiers.append(original) }
                if let targetBundleIdentifier { identifiers.append(targetBundleIdentifier) }
            } else if let original, let identifier = host.identifier,
                      identifier.lowercased().hasPrefix(original.lowercased() + ".") {
                let suffix = identifier.dropFirst(original.count)
                if let targetBundleIdentifier { identifiers.append(targetBundleIdentifier + suffix) }
                if host.kind == 2, let saved = main.savedIdentifier {
                    identifiers.append(saved + suffix)
                }
            }
            return applicable.contains { rule in
                rule.executables.contains { $0.caseInsensitiveCompare(executable) == .orderedSame }
                    || rule.bundles.contains { target in identifiers.contains { pluginTargetMatches(target, candidate: $0) } }
            }
        }
        guard !matched.isEmpty else {
            func summary(_ values: [String]) -> String {
                var seen = Set<String>()
                let unique = values.filter { seen.insert($0).inserted }
                let labels = unique.prefix(3).map { value in
                    String(value.prefix(96)).components(separatedBy: .controlCharacters).joined()
                }
                return labels.joined(separator: "、") + (unique.count > 3 ? " 等" : "")
            }
            var lines = ["「\(summary([name]))」未找到适用的应用组件。"]
            let executables = applicable.flatMap(\.executables)
            let bundles = applicable.flatMap(\.bundles)
            if !executables.isEmpty {
                lines.append("要求的程序名：\(summary(executables))")
                lines.append("当前主程序：\(summary([main.executable]))")
            }
            if !bundles.isEmpty {
                lines.append("要求的 Bundle ID：\(summary(bundles))")
                let ids = [main.savedIdentifier, originalBundleIdentifier, main.identifier, targetBundleIdentifier].compactMap { $0 }
                lines.append("本应用：\(ids.isEmpty ? "未读取到标识" : summary(ids))")
            }
            throw ImportFailure(title: "插件与应用不匹配", reason: lines.joined(separator: "\n"),
                                recovery: "请选择适用于此应用版本的插件。", code: "SEAL-PLUGIN-004")
        }
        return matched
    }

    private static func architectureMismatch(
        _ library: URL, hosts: [PluginHost], required: [IPAPluginMachO.Slice], supplied: [IPAPluginMachO.Slice]
    ) -> ImportFailure {
        let hostNames = hosts.map { ($0.executable as NSString).lastPathComponent }.joined(separator: "、")
        let needed = Set(required.map(IPAPluginMachO.architectureName)).sorted().joined(separator: "、")
        let provided = Set(supplied.map(IPAPluginMachO.architectureName)).sorted().joined(separator: "、")
        return failure("「\(library.lastPathComponent)」提供 \(provided)，「\(hostNames)」需要 \(needed)。请选择适用于此应用的插件版本。")
    }

    private static func isSystemLibraryAvailable(_ path: String) -> Bool {
        let roots = ["/usr/lib/", "/System/Library/Frameworks/", "/System/Library/PrivateFrameworks/"]
        guard roots.contains(where: { path.hasPrefix($0) }),
              URL(fileURLWithPath: path).standardizedFileURL.path == path else { return false }
        return _dyld_shared_cache_contains_path(path) || FileManager.default.fileExists(atPath: path)
    }

    /// ElleKit upstream exports the ElleKit, Substrate and libhooker interfaces from one library.
    private static func installBundledRuntime(in app: URL, supports: (URL) -> Bool) throws -> Bool {
        let fm = FileManager.default
        let destination = app.appendingPathComponent(runtimeDirectory, isDirectory: true)
        let frameworks = destination.deletingLastPathComponent()
        guard frameworks.resolvingSymlinksInPath().path == frameworks.path else { return false }
        let library = app.appendingPathComponent(runtimeLibrary)
        let license = app.appendingPathComponent(runtimeLicense)
        if fm.fileExists(atPath: destination.path) {
            guard destination.resolvingSymlinksInPath().path == destination.path,
                  library.resolvingSymlinksInPath().path == library.path,
                  fm.fileExists(atPath: license.path) else { return false }
            return supports(library)
        }
        guard let resource = Bundle.main.url(forResource: "SealElleKit", withExtension: "sealruntime") else {
            throw failure("当前 Seal 安装包缺少内置插件运行库。")
        }
        let archive = try ZIPFoundation.Archive(url: resource, accessMode: .read)
        let staging = frameworks.appendingPathComponent(".runtime-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for (name, limit) in [(library.lastPathComponent, 4 * 1024 * 1024), (license.lastPathComponent, 16 * 1024)] {
            guard let entry = archive[name], entry.type == .file, entry.uncompressedSize <= UInt64(limit),
                  try archive.extract(entry, to: staging.appendingPathComponent(name)) == entry.checksum else {
                throw failure("内置插件运行库文件不完整。")
            }
        }
        guard supports(staging.appendingPathComponent(library.lastPathComponent)) else { return false }
        try fm.moveItem(at: staging, to: destination)
        return true
    }

    private static func inject(
        _ files: [URL], named name: String, into app: URL, filters: [DebPluginPackage.Filter],
        targetBundleIdentifier: String?, originalBundleIdentifier: String?, hosts: [PluginHost]?,
        batchProviders: [String: DependencyProvider]
    ) throws {
        guard isFileName(name), name.utf8.count <= 160 else { throw failure("插件文件名无效或过长。") }
        let fm = FileManager.default
        let path = managedDirectory + "/" + name + groupSuffix
        let directory = app.appendingPathComponent(path)
        guard !fm.fileExists(atPath: directory.path) else { throw failure("包内已有同名插件。") }
        let codePaths = try pluginCodePaths(in: files)
        let names = Set(codePaths.map { ($0 as NSString).lastPathComponent })
        guard names.count == codePaths.count else { throw failure("插件包内有同名可执行文件。") }
        let libraries = try codePaths.map { try pluginBinary(for: $0, in: files) }
        var incomingProviders = batchProviders
        for (codePath, url) in zip(codePaths, libraries) {
            incomingProviders[url.lastPathComponent] = DependencyProvider(relativePath: path + "/" + codePath, binary: url)
        }
        let availableHosts = try hosts ?? diskHosts(in: app, files: bundleFiles(in: app))
        guard let main = availableHosts.first(where: { !$0.executable.contains("/") }) else {
            throw failure("无法找到主程序。")
        }
        var hostSlices: [String: [IPAPluginMachO.Slice]] = [:]
        var hostCommands: [String: [Data]] = [:]
        var dependencyRewrites: [URL: [String: String]] = [:]
        var embeddedPathsByName: [String: [String]]?
        var providerArchitectures: [URL: [IPAPluginMachO.Slice]] = [:]
        let canonicalApp = app.resolvingSymlinksInPath()
        let bundlePrefix = canonicalApp.path + "/"
        func supports(_ url: URL, slices: [IPAPluginMachO.Slice], installName: String? = nil) -> Bool {
            if providerArchitectures[url] == nil {
                providerArchitectures[url] = (try? IPAPluginMachO.read(url, fileType: 6, ignoringLegacyArchitectures: true))?
                    .filter(IPAPluginMachO.isDeviceIOS) ?? []
            }
            let candidates = providerArchitectures[url] ?? []
            return slices.allSatisfy { required in
                candidates.contains { candidate in
                    guard IPAPluginMachO.matchesArchitecture(candidate, executable: required) else { return false }
                    guard let installName else { return true }
                    return candidate.commands.compactMap(IPAPluginMachO.libraryInstallName)
                        .contains { ($0 as NSString).lastPathComponent == installName }
                }
            }
        }
        for (codePath, library) in zip(codePaths, libraries) {
            let selected = try matchingHosts(for: codePath, filters: filters, hosts: availableHosts, main: main,
                                             targetBundleIdentifier: targetBundleIdentifier,
                                             originalBundleIdentifier: originalBundleIdentifier)
            var slices: [IPAPluginMachO.Slice] = []
            for host in selected {
                if hostSlices[host.executable] == nil {
                    do {
                        let available = try IPAPluginMachO.read(app.appendingPathComponent(host.executable), fileType: host.kind,
                                                                ignoringLegacyArchitectures: true).filter(IPAPluginMachO.isDeviceIOS)
                        guard !available.isEmpty else { throw failure("没有可编辑的 iOS 架构。") }
                        hostSlices[host.executable] = available
                    } catch let problem as ImportFailure {
                        throw failure("「\((host.executable as NSString).lastPathComponent)」：\(problem.reason)")
                    }
                }
                guard let available = hostSlices[host.executable] else { continue }
                guard !available.contains(where: { slice in
                    slice.commands.contains { IPAPluginMachO.libraryName($0) == library.lastPathComponent }
                }) else { throw failure("「\((host.executable as NSString).lastPathComponent)」已有同名库的加载引用。") }
                slices.append(contentsOf: available)
                let link = loaderReference(from: host.executable, to: path + "/" + codePath)
                hostCommands[host.executable, default: []].append(IPAPluginMachO.loadCommand(link))
            }
            let binaries = try IPAPluginMachO.read(library, fileType: 6, ignoringLegacyArchitectures: true)
            let deviceLibraries = binaries.filter(IPAPluginMachO.isDeviceIOS)
            guard !deviceLibraries.isEmpty else {
                throw failure("插件 \(library.lastPathComponent) 没有 iOS 真机版本。")
            }
            let compatible = deviceLibraries.filter { candidate in
                slices.contains { IPAPluginMachO.matchesArchitecture(candidate, executable: $0) }
            }
            guard slices.allSatisfy({ executableSlice in
                compatible.contains { IPAPluginMachO.matchesArchitecture($0, executable: executableSlice) }
            }) else {
                throw architectureMismatch(library, hosts: selected, required: slices, supplied: deviceLibraries)
            }
            let installed = canonicalApp.appendingPathComponent(path + "/" + codePath)
            var slicesByDependency: [String: [IPAPluginMachO.Slice]] = [:]
            for binary in compatible {
                for reference in Set(binary.commands.compactMap(IPAPluginMachO.libraryPath)) {
                    slicesByDependency[reference, default: []].append(binary)
                }
            }
            for reference in slicesByDependency.keys.sorted() {
                guard let consumers = slicesByDependency[reference] else { continue }
                let commands = consumers.flatMap(\.commands)
                let isRequired = commands.contains { IPAPluginMachO.requiredLibraryPath($0) == reference }
                let runpaths = Set(commands.compactMap(IPAPluginMachO.rpathPath))
                let matchingHosts = selected.filter { host in
                    (hostSlices[host.executable] ?? []).contains { target in
                        consumers.contains { IPAPluginMachO.matchesArchitecture($0, executable: target) }
                    }
                }
                let dependencyTargets = slices.filter { target in
                    consumers.contains { IPAPluginMachO.matchesArchitecture($0, executable: target) }
                }
                let dependency = (reference as NSString).lastPathComponent
                if isSystemLibraryAvailable(reference) { continue }
                let locations = matchingHosts.map { host in
                    resolveDependency(reference, consumer: installed,
                                      executable: canonicalApp.appendingPathComponent(host.executable),
                                      app: canonicalApp, consumerRunpaths: runpaths)
                }
                let appCandidates = locations.map { paths in
                    paths
                        .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
                        .filter { $0.path.hasPrefix(bundlePrefix) && supports($0, slices: dependencyTargets) }
                }
                let providers = Set(appCandidates.flatMap { $0 })
                if appCandidates.allSatisfy({ !$0.isEmpty }), providers.count == 1, let provider = providers.first {
                    let relative = String(provider.path.dropFirst(bundlePrefix.count))
                    dependencyRewrites[library, default: [:]][reference] = loaderReference(from: path + "/" + codePath, to: relative)
                    continue
                }
                if locations.allSatisfy({ $0.contains(where: isSystemLibraryAvailable) }) { continue }
                if reference == "@rpath/" + dependency, dependency.hasPrefix("libswift"), isLibraryName(dependency) {
                    let swiftRuntime = "/usr/lib/swift/" + dependency
                    if isSystemLibraryAvailable(swiftRuntime) {
                        dependencyRewrites[library, default: [:]][reference] = swiftRuntime
                        continue
                    }
                }
                let substrate = reference.hasSuffix("/CydiaSubstrate.framework/CydiaSubstrate")
                let isPluginPath = substrate || ["@rpath/", "@loader_path/", "@executable_path/", "/var/jb/",
                                                 "/Library/MobileSubstrate/", "/usr/lib/"].contains {
                    reference.hasPrefix($0)
                }
                if isPluginPath {
                    let candidateNames = substrate ? [dependency, "libsubstrate.dylib"] : [dependency]
                    if let provider = candidateNames.compactMap({ incomingProviders[$0] }).first(where: {
                        $0.binary != library && supports($0.binary, slices: dependencyTargets)
                    }) {
                        dependencyRewrites[library, default: [:]][reference] = loaderReference(
                            from: path + "/" + codePath, to: provider.relativePath
                        )
                        continue
                    }
                    if embeddedPathsByName == nil {
                        embeddedPathsByName = Dictionary(grouping: try bundleFiles(in: canonicalApp)) {
                            ($0 as NSString).lastPathComponent
                        }
                    }
                    let embedded = candidateNames.flatMap { embeddedPathsByName?[$0] ?? [] }.filter {
                        supports(canonicalApp.appendingPathComponent($0), slices: dependencyTargets)
                    }
                    if embedded.count == 1, let provider = embedded.first {
                        dependencyRewrites[library, default: [:]][reference] = loaderReference(from: path + "/" + codePath, to: provider)
                        continue
                    }
                    if embedded.isEmpty {
                        // A packaged runtime may be renamed while retaining its real Mach-O install name.
                        let incomingByIdentity = incomingProviders.values.filter {
                            $0.binary != library && supports($0.binary, slices: dependencyTargets, installName: dependency)
                        }.map(\.relativePath)
                        let embeddedByIdentity = (embeddedPathsByName ?? [:]).values.joined().filter { item in
                            let components = item.split(separator: "/")
                            guard isLibraryName(String(components.last ?? "")) || components.dropLast().last?.hasSuffix(".framework") == true else {
                                return false
                            }
                            return supports(canonicalApp.appendingPathComponent(item), slices: dependencyTargets, installName: dependency)
                        }
                        let byIdentity = Set(incomingByIdentity).union(embeddedByIdentity)
                        if byIdentity.count == 1, let provider = byIdentity.first {
                            dependencyRewrites[library, default: [:]][reference] = loaderReference(
                                from: path + "/" + codePath, to: provider
                            )
                            continue
                        }
                    }
                }
                guard isRequired else { continue }
                if isPluginPath, substrate || ["libellekit.dylib", "libsubstrate.dylib", "libhooker.dylib"].contains(dependency),
                   try installBundledRuntime(in: canonicalApp, supports: { supports($0, slices: dependencyTargets) }) {
                    dependencyRewrites[library, default: [:]][reference] = loaderReference(
                        from: path + "/" + codePath, to: runtimeLibrary
                    )
                    continue
                }
                let dependencyName = substrate ? "CydiaSubstrate（或该插件配套的 libsubstrate.dylib）" : dependency
                throw failure("「\(library.lastPathComponent)」需要「\(dependencyName)」。请选择插件附带的兼容依赖一起添加。")
            }
        }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for source in files {
            let destination = directory.appendingPathComponent(source.lastPathComponent)
            try fm.copyItem(at: source, to: destination)
        }
        for (source, replacements) in dependencyRewrites {
            let relative = source.deletingLastPathComponent().pathExtension.lowercased() == "framework"
                ? source.deletingLastPathComponent().lastPathComponent + "/" + source.lastPathComponent
                : source.lastPathComponent
            let destination = directory.appendingPathComponent(relative)
            let binaries = try IPAPluginMachO.read(destination, fileType: 6, ignoringLegacyArchitectures: true)
            try IPAPluginMachO.rewrite(destination, slices: binaries.filter(IPAPluginMachO.isDeviceIOS)) { slice in
                slice.commands.map { command in
                    guard let reference = IPAPluginMachO.libraryPath(command),
                          let updated = replacements[reference] else { return command }
                    return IPAPluginMachO.retarget(command, to: updated)
                }
            }
        }
        if !filters.isEmpty {
            let output = directory.appendingPathComponent("DynamicLibraries", isDirectory: true)
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            for (index, filter) in filters.enumerated() {
                let folder = output.appendingPathComponent(String(index), isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                try fm.copyItem(at: filter.source, to: folder.appendingPathComponent(filter.basename + ".plist"))
            }
        }
        for path in hostCommands.keys.sorted() {
            guard let slices = hostSlices[path], let commands = hostCommands[path] else { continue }
            try IPAPluginMachO.rewrite(app.appendingPathComponent(path), slices: slices) { $0.commands + commands }
        }
    }

    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "无法编辑插件", reason: reason, recovery: "知道了", code: "SEAL-PLUGIN-001")
    }
}

/// Reads only Mach-O headers and load commands. Slice and section offsets stay fixed.
enum IPAPluginMachO {
    struct Slice {
        let offset: UInt64
        let size: UInt64
        let cpu: UInt32
        let subtype: UInt32
        let commands: [Data]
        let commandBytes: Int
        let firstSection: UInt64
    }

    private static let arm64: UInt32 = 0x0100_000c
    private static let arm64eUserABI: UInt32 = 0x8000_0002

    private static let deviceSupportsPointerAuthentication: Bool = {
        #if os(iOS) && !targetEnvironment(simulator)
        var capability: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm.FEAT_PAuth", &capability, &size, nil, 0) == 0 && capability == 1
        #else
        return false
        #endif
    }()

    static func matchesArchitecture(
        _ library: Slice, executable: Slice, supportsPointerAuthentication: Bool = deviceSupportsPointerAuthentication
    ) -> Bool {
        guard library.cpu == executable.cpu else { return false }
        if library.subtype == 0 || library.subtype == executable.subtype { return true }
        guard executable.cpu == arm64, executable.subtype <= 1 else { return false }
        if library.subtype == 1 { return true }
        // On arm64e hardware dyld uses its keys-off table for standard arm64 processes.
        // Match the userland ABI explicitly so legacy and kernel-only slices stay distinct.
        return supportsPointerAuthentication && library.subtype == arm64eUserABI
    }

    static func architectureName(_ slice: Slice) -> String {
        guard slice.cpu == arm64 else { return "CPU \(slice.cpu)" }
        switch slice.subtype {
        case 0, 1: return "arm64"
        case arm64eUserABI: return "arm64e"
        case 2: return "arm64e（旧版 ABI）"
        default:
            let name = slice.subtype & 0x00ff_ffff == 2 ? "arm64e" : "arm64"
            return "\(name)（ABI 0x\(String(slice.subtype, radix: 16))）"
        }
    }

    static func isDeviceIOS(_ slice: Slice) -> Bool {
        guard slice.cpu == arm64 else { return false }
        for command in slice.commands where command.count >= 8 {
            switch number(command, 0) {
            case 0x32: // LC_BUILD_VERSION
                guard command.count >= 24, number(command, 8) == 2 else { return false }
            case 0x24, 0x2f, 0x30: // Legacy macOS, tvOS and watchOS minimum versions.
                return false
            default:
                continue
            }
        }
        // Old devices' binaries may only carry LC_VERSION_MIN_IPHONEOS.
        return true
    }

    private static func invalid() -> ImportFailure {
        IPAPluginEdit.failure("可执行文件的格式不支持编辑，或文件已损坏。")
    }

    private static func number(_ data: Data, _ offset: Int, _ width: Int = 4, big: Bool = false) -> UInt64 {
        (0..<width).reduce(0) { result, index in
            result | (UInt64(data[data.startIndex + offset + index]) << ((big ? width - 1 - index : index) * 8))
        }
    }

    private static func bytes(_ value: Int) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    static func read(
        _ url: URL, fileType: UInt64? = nil, dependencyScan: Bool = false, ignoringLegacyArchitectures: Bool = false
    ) throws -> [Slice] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        func readAt(_ offset: UInt64, _ count: Int) throws -> Data {
            guard offset <= size, UInt64(count) <= size - offset else { throw invalid() }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw invalid() }
            return data
        }

        return try read(size: size, fileType: fileType, dependencyScan: dependencyScan,
                        ignoringLegacyArchitectures: ignoringLegacyArchitectures, readAt: readAt)
    }

    static func isFatHeader(_ data: Data) -> Bool {
        data.count >= 4 && [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(number(data, 0, big: true))
    }

    static func needsFullLibraryInspection(_ data: Data) -> Bool {
        if isFatHeader(data) { return true }
        guard data.count >= 16 else { return false }
        let format = number(data, 0)
        return [0xfeedfacf, 0xcffaedfe, 0xfeedface, 0xcefaedfe].contains(format)
            && number(data, 12, big: format == 0xcffaedfe || format == 0xcefaedfe) == 6
    }

    static func isMachOHeader(_ data: Data) -> Bool {
        data.count >= 4 && ([0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe].contains(number(data, 0)) || isFatHeader(data))
    }

    static func libraryInspection(in prefix: Data, fileSize: UInt64) -> Bool? {
        let slices = try? read(size: fileSize, fileType: 6, prefixSize: UInt64(prefix.count), dependencyScan: true) { offset, count in
            guard offset <= UInt64(prefix.count), UInt64(count) <= UInt64(prefix.count) - offset else { throw invalid() }
            let start = Int(offset)
            return prefix.subdata(in: start..<(start + count))
        }
        return injectedLibrary(slices)
    }

    static func libraryInspection(at url: URL) -> Bool? {
        injectedLibrary(try? read(url, fileType: 6, dependencyScan: true))
    }

    private static func injectedLibrary(_ slices: [Slice]?) -> Bool? {
        guard let slices, !slices.isEmpty else { return nil }
        return slices.flatMap(\.commands).contains { command in
            guard command.count >= 24, number(command, 0) == 0xd else { return false }
            let start = Int(number(command, 8))
            guard (24..<command.count).contains(start),
                  let end = command[start...].firstIndex(of: 0),
                  let path = String(data: command[start..<end], encoding: .utf8) else { return false }
            return path.contains("/MobileSubstrate/DynamicLibraries/") || path.contains("/TweakInject/")
        }
    }

    struct InjectedLoads {
        let references: [String]
        let runpaths: [String]
    }

    static func hostLoads(in prefix: Data, fileSize: UInt64, appendedOnly: Bool) -> [InjectedLoads]? {
        let slices = read(prefix: prefix, fileSize: fileSize, dependencyScan: true)
        return slices.map { hostLoads($0, appendedOnly: appendedOnly) }
    }

    static func deviceSlices(in prefix: Data, fileSize: UInt64) -> [Slice]? {
        read(prefix: prefix, fileSize: fileSize, dependencyScan: false)?.filter(isDeviceIOS)
    }

    private static func read(prefix: Data, fileSize: UInt64, dependencyScan: Bool) -> [Slice]? {
        try? read(size: fileSize, fileType: nil, prefixSize: UInt64(prefix.count),
                  dependencyScan: dependencyScan, ignoringLegacyArchitectures: true) { offset, count in
            guard offset <= UInt64(prefix.count), UInt64(count) <= UInt64(prefix.count) - offset else { throw invalid() }
            let start = Int(offset)
            return prefix.subdata(in: start..<(start + count))
        }
    }

    static func hostLoads(at url: URL, appendedOnly: Bool = false) throws -> [InjectedLoads] {
        hostLoads(try read(url, dependencyScan: true, ignoringLegacyArchitectures: true), appendedOnly: appendedOnly)
    }

    private static func hostLoads(_ slices: [Slice], appendedOnly: Bool) -> [InjectedLoads] {
        slices.compactMap { slice in
            let commands: ArraySlice<Data>
            if appendedOnly {
                guard let signature = slice.commands.lastIndex(where: { number($0, 0) == 0x1d }) else { return nil }
                commands = slice.commands.dropFirst(signature + 1)
            } else {
                commands = slice.commands[...]
            }
            let references = commands.compactMap(libraryPath)
            guard !references.isEmpty else { return nil }
            return InjectedLoads(references: references, runpaths: slice.commands.compactMap(rpathPath))
        }
    }

    static func validateLibraryRemoval(
        allReferences: Set<String>, externalReferences: Set<String>, slices: [Slice], at url: URL,
        removedWeakExports: () throws -> Set<Data>
    ) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var verified = Set<String>()
        for slice in slices {
            let loads = slice.commands.compactMap { command in
                libraryPath(command).map { (path: $0, kind: number(command, 0)) }
            }
            let external = loads.filter { externalReferences.contains($0.path) }
            let selected = loads.filter { allReferences.contains($0.path) }
            guard let first = loads.firstIndex(where: { allReferences.contains($0.path) }) else { continue }
            guard selected.allSatisfy({ $0.kind == 0xc || $0.kind == 0x80000018 }),
                  !loads.contains(where: { $0.kind == 0x8000001f }) else {
                throw IPAPluginEdit.failure("此程序使用重导出或特殊的动态库加载方式。")
            }
            // Deleting a load renumbers later loads. Even an unrelated later bound ordinal would break.
            // A previous signer can place LC_CODE_SIGNATURE on either side of an injected load.
            // Verify bindings directly instead of using its position as proof.
            let ordinals = try boundLibraryOrdinals(
                in: slice, file: file, requireMetadata: !external.isEmpty, removedWeakExports: removedWeakExports
            )
            guard !ordinals.contains(where: { $0 >= first + 1 }) else {
                throw IPAPluginEdit.failure("此程序仍有符号绑定依赖该加载顺序。请保留插件，或使用未注入的应用包。")
            }
            verified.formUnion(external.map(\.path))
        }
        guard verified == externalReferences else { throw invalid() }
    }

    private static func boundLibraryOrdinals(
        in slice: Slice, file: FileHandle, requireMetadata: Bool, removedWeakExports: () throws -> Set<Data>
    ) throws -> Set<Int> {
        func read(_ offset: UInt64, _ length: UInt64) throws -> Data {
            guard offset <= slice.size, length <= slice.size - offset, length <= 32 * 1024 * 1024 else {
                throw invalid()
            }
            if length == 0 { return Data() }
            try file.seek(toOffset: slice.offset + offset)
            guard let data = try file.read(upToCount: Int(length)), data.count == Int(length) else { throw invalid() }
            return data
        }
        var ordinals = Set<Int>()
        var foundBindings = false
        for command in slice.commands {
            try Task.checkCancellation()
            switch number(command, 0) {
            case 0xb: // The obsolete external-relocation format is not handled.
                guard command.count >= 80, number(command, 68) == 0 else { throw invalid() }
            case 0x80000034: // LC_DYLD_CHAINED_FIXUPS
                guard command.count >= 16 else { throw invalid() }
                let data = try read(number(command, 8), number(command, 12))
                guard data.count >= 28, number(data, 0) == 0 else { throw invalid() }
                let offset = Int(number(data, 8))
                let count = Int(number(data, 16))
                let format = number(data, 20)
                let stride: Int
                switch format {
                case 1: stride = 4
                case 2: stride = 8
                case 3: stride = 16
                default: throw invalid()
                }
                guard offset >= 28, offset <= data.count, count <= (data.count - offset) / stride else { throw invalid() }
                let width = format == 3 ? 2 : 1
                let maxOrdinal = format == 3 ? 0xfff0 : 0xf0
                for index in 0..<count {
                    let entry = offset + index * stride
                    let ordinal = Int(number(data, entry, width))
                    if ordinal == maxOrdinal + 14 { throw invalid() } // Flat lookup may resolve to any image.
                    if ordinal == maxOrdinal + 13 { // Weak lookup coalesces definitions by name.
                        let symbols = Int(number(data, 12))
                        let name = format == 3 ? number(data, entry + 4) : number(data, entry) >> 9
                        guard number(data, 24) == 0, symbols <= data.count,
                              name < UInt64(data.count - symbols) else { throw invalid() }
                        let start = symbols + Int(name)
                        guard let end = data[start...].firstIndex(of: 0), end > start else { throw invalid() }
                        if try removedWeakExports().contains(data.subdata(in: start..<end)) {
                            throw IPAPluginEdit.failure("应用的弱符号仍可能由待移除的库提供。")
                        }
                    }
                    if ordinal <= maxOrdinal { ordinals.insert(ordinal) }
                }
                foundBindings = true
            case 0x22, 0x80000022: // LC_DYLD_INFO / LC_DYLD_INFO_ONLY
                guard command.count >= 48 else { throw invalid() }
                for slot in [16, 24, 32] {
                    let data = try read(number(command, slot), number(command, slot + 4))
                    ordinals.formUnion(try legacyBindingOrdinals(data))
                }
                ordinals.formUnion(try reexportedLibraryOrdinals(read(number(command, 40), number(command, 44))))
                foundBindings = true
            case 0x80000033: // LC_DYLD_EXPORTS_TRIE
                guard command.count >= 16 else { throw invalid() }
                ordinals.formUnion(try reexportedLibraryOrdinals(read(number(command, 8), number(command, 12))))
            default:
                continue
            }
        }
        guard foundBindings || !requireMetadata else { throw invalid() }
        return ordinals
    }

    private static func reexportedLibraryOrdinals(_ data: Data) throws -> Set<Int> {
        var ordinals = Set<Int>()
        try visitExports(data, includeNames: false) { _, ordinal in
            if let ordinal { ordinals.insert(ordinal) }
        }
        return ordinals
    }

    static func weakLookupExports(at url: URL) throws -> Set<Data> {
        let slices = try read(url, ignoringLegacyArchitectures: true)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var exports = Set<Data>()
        for slice in slices {
            try file.seek(toOffset: slice.offset + 24)
            guard let flags = try file.read(upToCount: 4), flags.count == 4 else { throw invalid() }
            // dyld only searches images that declare MH_WEAK_DEFINES for weak lookup.
            guard number(flags, 0) & 0x8000 != 0 else { continue }
            guard !slice.commands.contains(where: { number($0, 0) == 0x8000001f }) else { throw invalid() }
            let command = slice.commands.first { number($0, 0) == 0x80000033 }
                ?? slice.commands.first { [0x22, 0x80000022].contains(number($0, 0)) }
            guard let command else { throw invalid() }
            let field = number(command, 0) == 0x80000033 ? 8 : 40
            guard command.count >= field + 8 else { throw invalid() }
            let offset = number(command, field)
            let length = number(command, field + 4)
            guard offset <= slice.size, length <= slice.size - offset, length <= 32 * 1024 * 1024 else { throw invalid() }
            if length == 0 { continue }
            try file.seek(toOffset: slice.offset + offset)
            guard let data = try file.read(upToCount: Int(length)), data.count == Int(length) else { throw invalid() }
            try visitExports(data, includeNames: true) { symbol, _ in exports.insert(symbol) }
        }
        return exports
    }

    private static func visitExports(
        _ data: Data, includeNames: Bool, visit: (Data, Int?) -> Void
    ) throws {
        guard !data.isEmpty else { return }
        var nodes: [(offset: Int, prefix: Data)] = [(0, Data())]
        var visited = Set<Int>()
        while let (offset, prefix) = nodes.popLast() {
            try Task.checkCancellation()
            guard offset < data.count else { throw invalid() }
            guard visited.insert(offset).inserted else {
                if includeNames { throw invalid() }
                continue
            }
            var index = offset
            let terminalSize = try readLEB(data, index: &index, limit: data.count)
            guard terminalSize < UInt64(data.count - index) else { throw invalid() }
            let childCountOffset = index + Int(terminalSize)
            if terminalSize > 0 {
                let flags = try readLEB(data, index: &index, limit: childCountOffset)
                if flags & 0x08 != 0 { // EXPORT_SYMBOL_FLAGS_REEXPORT
                    let ordinal = try readLEB(data, index: &index, limit: childCountOffset)
                    guard let ordinal = Int(exactly: ordinal) else { throw invalid() }
                    visit(prefix, ordinal)
                } else { visit(prefix, nil) }
            }
            index = childCountOffset + 1
            for _ in 0..<Int(data[childCountOffset]) {
                guard index < data.count, let end = data[index...].firstIndex(of: 0) else { throw invalid() }
                var childPrefix = prefix
                if includeNames {
                    guard end > index, end - index <= 65_536 - prefix.count else { throw invalid() }
                    childPrefix.append(contentsOf: data[index..<end])
                }
                index = end + 1
                let child = try readLEB(data, index: &index, limit: data.count)
                guard child < UInt64(data.count) else { throw invalid() }
                nodes.append((Int(child), childPrefix))
            }
        }
    }

    private static func readLEB(_ data: Data, index: inout Int, limit: Int, signed: Bool = false) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard index < limit else { throw invalid() }
            let byte = data[index]
            index += 1
            if shift == 63, signed ? (byte != 0 && byte != 0x7f) : byte > 1 { throw invalid() }
            value |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
        }
        throw invalid()
    }

    private static func legacyBindingOrdinals(_ data: Data) throws -> Set<Int> {
        var index = 0
        var ordinals = Set<Int>()
        func leb128(signed: Bool = false) throws -> UInt64 {
            try readLEB(data, index: &index, limit: data.count, signed: signed)
        }
        while index < data.count {
            let opcode = data[index]
            index += 1
            switch opcode & 0xf0 {
            case 0x10: ordinals.insert(Int(opcode & 0xf))
            case 0x20:
                let ordinal = try leb128()
                guard let ordinal = Int(exactly: ordinal) else { throw invalid() }
                ordinals.insert(ordinal)
            case 0x30:
                // A flat or weak lookup cannot be attributed to a single provider.
                guard opcode & 0xf != 0xe, opcode & 0xf != 0xd else { throw invalid() }
            case 0x40:
                guard let end = data[index...].firstIndex(of: 0) else { throw invalid() }
                index = end + 1
            case 0x60: _ = try leb128(signed: true)
            case 0x70, 0x80, 0xa0: _ = try leb128()
            case 0xc0: _ = try leb128(); _ = try leb128()
            case 0x00, 0x50, 0x90, 0xb0: break
            default: throw invalid()
            }
        }
        return ordinals
    }

    static func requiredLibraryReferences(at url: URL) throws -> Set<String> {
        let slices = try read(url, dependencyScan: true, ignoringLegacyArchitectures: true)
        return Set(slices.flatMap { $0.commands.compactMap(requiredLibraryPath) })
    }

    static func dependencies(at url: URL) throws -> Set<String> {
        let slices = try read(url, dependencyScan: true)
        return Set(slices.flatMap { $0.commands.compactMap(libraryPath) })
    }

    static func runpaths(at url: URL) throws -> Set<String> {
        let slices = try read(url, dependencyScan: true)
        return Set(slices.flatMap { $0.commands.compactMap(rpathPath) })
    }

    private static func read(
        size: UInt64, fileType: UInt64?, prefixSize: UInt64? = nil, dependencyScan: Bool = false,
        ignoringLegacyArchitectures: Bool = false, readAt: (UInt64, Int) throws -> Data
    ) throws -> [Slice] {
        let prefix = try readAt(0, 8)
        let magic = number(prefix, 0, big: true)
        var ranges = [(offset: UInt64(0), size: size)]
        if [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(magic) {
            let big = magic == 0xcafebabe || magic == 0xcafebabf
            let wide = magic == 0xcafebabf || magic == 0xbfbafeca
            let stride = wide ? 32 : 20
            let count = Int(number(prefix, 4, big: big))
            guard (1...64).contains(count) else { throw invalid() }
            let table = try readAt(8, count * stride)
            ranges = (0..<count).map {
                let base = $0 * stride
                return (number(table, base + 8, wide ? 8 : 4, big: big),
                        number(table, base + (wide ? 16 : 12), wide ? 8 : 4, big: big))
            }
            var end = UInt64(8 + count * stride)
            for range in ranges.sorted(by: { $0.offset < $1.offset }) {
                guard range.offset >= end, range.offset <= size, range.size <= size - range.offset else { throw invalid() }
                end = range.offset + range.size
            }
        }
        return try ranges.compactMap { range in
            if let prefixSize, range.offset + 28 > prefixSize { throw invalid() }
            guard range.size >= 28 else { throw invalid() }
            let header = try readAt(range.offset, 28)
            let format = number(header, 0)
            // Editing still requires its requested architectures; read-only checks can
            // opt out of legacy slices when only modern iOS devices are relevant.
            if ignoringLegacyArchitectures && (format == 0xfeedface || format == 0xcefaedfe) { return nil }
            let wide = format == 0xfeedfacf || format == 0xcffaedfe
            let big = format == 0xcffaedfe || format == 0xcefaedfe
            guard format == 0xfeedfacf
                || (dependencyScan && [0xfeedface, 0xcefaedfe, 0xcffaedfe].contains(format)) else { throw invalid() }
            let headerSize = UInt64(wide ? 32 : 28)
            guard range.size >= headerSize,
                  fileType == nil || number(header, 12, big: big) == fileType else { throw invalid() }
            let count = Int(number(header, 16, big: big))
            let length = Int(number(header, 20, big: big))
            guard UInt64(length) <= range.size - headerSize, length <= 8 * 1024 * 1024, count <= length / 8 else { throw invalid() }
            if let prefixSize, range.offset + headerSize + UInt64(length) > prefixSize { throw invalid() }
            let data = length == 0 ? Data() : try readAt(range.offset + headerSize, length)
            var cursor = 0
            var firstSection = range.size
            var commands: [Data] = []
            for _ in 0..<count {
                guard cursor <= length - 8 else { throw invalid() }
                let kind = number(data, cursor, big: big)
                let commandSize = Int(number(data, cursor + 4, big: big))
                // dyld accepts 4-byte-aligned commands. Newly written commands remain 8-byte aligned.
                guard commandSize >= 8, commandSize % 4 == 0,
                      commandSize <= length - cursor else { throw invalid() }
                if dependencyScan {
                    if kind == 0x1d { commands.append(bytes(Int(kind))) }
                    let isLibrary = libraryCommands.contains(kind)
                    let isLibraryID = kind == 0xd && fileType == 6
                    if isLibrary || isLibraryID || kind == 0x1c || kind == 0x8000001c {
                        let minimum = isLibrary || isLibraryID ? 24 : 12
                        guard commandSize >= minimum else { throw invalid() }
                        let start = Int(number(data, cursor + 8, big: big))
                        guard (minimum..<commandSize).contains(start),
                              let end = data[(cursor + start)..<(cursor + commandSize)].firstIndex(of: 0),
                              let path = String(data: data[(cursor + start)..<end], encoding: .utf8) else { throw invalid() }
                        if isLibrary || isLibraryID {
                            var normalized = loadCommand(path)
                            normalized.replaceSubrange(0..<4, with: bytes(Int(kind)))
                            commands.append(normalized)
                        } else {
                            commands.append(rpathCommand(path))
                        }
                    }
                    cursor += commandSize
                    continue
                }
                if kind == 0x19 {
                    guard commandSize >= 72 else { throw invalid() }
                    let sections = Int(number(data, cursor + 64))
                    guard sections <= (commandSize - 72) / 80 else { throw invalid() }
                    let segmentOffset = number(data, cursor + 40, 8)
                    if segmentOffset > 0 { firstSection = min(firstSection, segmentOffset) }
                    for index in 0..<sections {
                        let offset = number(data, cursor + 72 + index * 80 + 48)
                        if offset > 0 { firstSection = min(firstSection, offset) }
                    }
                }
                if kind == 0x32, commandSize < 24 {
                    throw invalid()
                }
                if kind == 0x21 || kind == 0x2c {
                    guard commandSize >= 20 else { throw invalid() }
                    if fileType != nil, number(data, cursor + 16) != 0 {
                        throw IPAPluginEdit.failure("可执行文件仍处于加密状态，无法编辑插件。")
                    }
                }
                commands.append(data.subdata(in: cursor..<(cursor + commandSize)))
                cursor += commandSize
            }
            guard cursor == length else { throw invalid() }
            return Slice(offset: range.offset, size: range.size, cpu: UInt32(number(header, 4, big: big)),
                         subtype: UInt32(number(header, 8, big: big)),
                         commands: commands, commandBytes: length, firstSection: firstSection)
        }
    }

    private static let libraryCommands: Set<UInt64> = [0xc, 0x80000018, 0x8000001f, 0x20, 0x80000023]

    static func libraryPath(_ command: Data) -> String? {
        guard command.count >= 24, libraryCommands.contains(number(command, 0)) else { return nil }
        return dylibCommandName(command)
    }

    static func libraryInstallName(_ command: Data) -> String? {
        guard command.count >= 24, number(command, 0) == 0xd else { return nil } // LC_ID_DYLIB
        return dylibCommandName(command)
    }

    private static func dylibCommandName(_ command: Data) -> String? {
        let start = Int(number(command, 8))
        guard (24..<command.count).contains(start), let end = command[start...].firstIndex(of: 0) else { return nil }
        return String(data: command[start..<end], encoding: .utf8)
    }

    static func libraryName(_ command: Data) -> String? {
        libraryPath(command).map { ($0 as NSString).lastPathComponent }
    }

    static func requiredLibraryPath(_ command: Data) -> String? {
        number(command, 0) == 0x80000018 ? nil : libraryPath(command)
    }

    static func rpathPath(_ command: Data) -> String? {
        guard command.count >= 12,
              [0x1c, 0x8000001c].contains(number(command, 0)) else { return nil }
        let start = Int(number(command, 8))
        guard (12..<command.count).contains(start),
              let end = command[start...].firstIndex(of: 0) else { return nil }
        return String(data: command[start..<end], encoding: .utf8)
    }

    static func rpathCommand(_ path: String) -> Data {
        let payload = Data(path.utf8) + Data([0])
        let size = (12 + payload.count + 7) & ~7
        return bytes(0x8000001c) + bytes(size) + bytes(12)
            + payload + Data(count: size - 12 - payload.count)
    }

    static func loadCommand(_ path: String) -> Data {
        let payload = Data(path.utf8) + Data([0])
        let size = (24 + payload.count + 7) & ~7
        return bytes(0xc) + bytes(size) + bytes(24) + Data(count: 12)
            + payload + Data(count: size - 24 - payload.count)
    }

    static func retarget(_ command: Data, to path: String) -> Data {
        let payload = Data(path.utf8) + Data([0])
        let size = (24 + payload.count + 7) & ~7
        return command.prefix(4) + bytes(size) + bytes(24) + command[12..<24]
            + payload + Data(count: size - 24 - payload.count)
    }

    static func rewrite(_ url: URL, slices: [Slice], edit: (Slice) throws -> [Data]) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        for slice in slices {
            let updated = try edit(slice)
            var body = Data()
            for command in updated { body.append(command) }
            if body.count > slice.commandBytes {
                let end = 32 + body.count
                guard UInt64(end) <= slice.firstSection else {
                    throw IPAPluginEdit.failure("「\(url.lastPathComponent)」没有足够空间添加插件引用。")
                }
                try file.seek(toOffset: slice.offset + UInt64(32 + slice.commandBytes))
                let needed = body.count - slice.commandBytes
                guard let padding = try file.read(upToCount: needed),
                      padding.count == needed, padding.allSatisfy({ $0 == 0 }) else {
                    throw IPAPluginEdit.failure("「\(url.lastPathComponent)」没有足够空间添加插件引用。")
                }
            }
            let length = body.count
            if length < slice.commandBytes { body.append(Data(count: slice.commandBytes - length)) }
            try file.seek(toOffset: slice.offset + 16)
            try file.write(contentsOf: bytes(updated.count) + bytes(length))
            try file.seek(toOffset: slice.offset + 32)
            try file.write(contentsOf: body)
        }
        try file.synchronize()
    }
}
