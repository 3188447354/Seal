import Foundation
import UIKit
import ZIPFoundation

struct IPAParserService: Sendable {
    let limits: ArchiveLimits
    private let pathEncoding: IPAArchivePathEncoding

    init(limits: ArchiveLimits = ArchiveLimits(), pathEncoding: IPAArchivePathEncoding = .utf8) {
        self.limits = limits
        self.pathEncoding = pathEncoding
    }

    func parse(url: URL) throws -> ParsedIPA {
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw failure(
                title: "无法打开 IPA",
                reason: "文件 \(url.lastPathComponent) 无法作为 IPA（ZIP）打开。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-106"
            )
        }

        do {
            let selectedEncoding = IPAArchivePathPolicy.selectEncoding(
                utf8Archive: archive,
                defaultArchive: archive,
                maximumMetadataSize: limits.maximumMetadataSize
            )
            return try IPAParserService(limits: limits, pathEncoding: selectedEncoding)
                .parse(archive: archive, sourceURL: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ImportFailure {
            throw failure
        } catch {
            throw failure(
                title: "无法读取 IPA",
                reason: "应用信息解析失败。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-102"
            )
        }
    }

    /// Recover an icon from a previously imported IPA without parsing its signing
    /// metadata, extensions, or encrypted-binary warnings again.
    func extractAppIcon(url: URL) throws -> Data? {
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            return nil
        }

        let selectedEncoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive,
            defaultArchive: archive,
            maximumMetadataSize: limits.maximumMetadataSize
        )
        let iconParser = IPAParserService(limits: limits, pathEncoding: selectedEncoding)
        guard let appInfoEntry = archive.first(where: { entry in
            let components = iconParser.archivePath(for: entry).split(separator: "/")
            return entry.type == .file
                && components.count == 3
                && components[0] == "Payload"
                && components[1].hasSuffix(".app")
                && components[2] == "Info.plist"
        }) else {
            return nil
        }

        let appRoot = iconParser.archivePath(for: appInfoEntry)
            .split(separator: "/")
            .dropLast()
            .joined(separator: "/")
        let info = try iconParser.propertyList(
            from: appInfoEntry,
            in: archive,
            maximumSize: limits.maximumMetadataSize
        )
        return iconParser.appIcon(info: info, appRoot: appRoot, archive: archive)
    }

    private func parse(archive: Archive, sourceURL: URL) throws -> ParsedIPA {
        var expandedSize: UInt64 = 0
        var hasPayload = false
        var hasNestedIPA = false
        var appInfoEntry: Entry?
        var appInfoCount = 0
        for (index, entry) in archive.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let path = archivePath(for: entry)
            // "" is a root dot entry (`.` / `./`): harmless, names no file.
            guard path.isEmpty || ArchivePathValidator.isSafe(path) else {
                throw failure(
                    title: "IPA 不安全",
                    reason: "压缩包包含非法路径：\(path)。",
                    recovery: "选择其他 IPA",
                    code: "SEAL-IPA-104"
                )
            }
            let (sum, overflow) = expandedSize.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow else { throw sizeFailure(detail: "IPA 解压后总大小无法安全计算。") }
            expandedSize = sum

            if !hasPayload, entry.type == .file, path.lowercased().hasSuffix(".ipa") {
                hasNestedIPA = true
            }
            if path == "Payload" || path.hasPrefix("Payload/") { hasPayload = true }
            guard entry.type == .file, IPAArchivePathPolicy.isMainInfoPlist(path) else { continue }
            appInfoCount += 1
            if appInfoCount == 1 { appInfoEntry = entry }
        }

        if !hasPayload, hasNestedIPA {
            throw failure(
                title: "请导入压缩包内的 IPA",
                reason: "此文件是包含 IPA 的外层压缩包，不能直接用于签名。",
                recovery: "先在文件 App 中解压，再选择内部真正的 IPA 文件",
                code: "SEAL-IPA-101b"
            )
        }

        guard appInfoCount > 0 else {
            throw failure(
                title: "无法读取 IPA",
                reason: "未找到应用信息（Payload 目录缺少 .app 的 Info.plist）。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-101"
            )
        }
        guard appInfoCount == 1, let appInfoEntry else {
            throw failure(
                title: "无法读取 IPA",
                reason: "包含多个主应用（找到 \(appInfoCount) 个 .app/Info.plist）。",
                recovery: "选择标准 IPA",
                code: "SEAL-IPA-103"
            )
        }

        var info = try propertyList(
            from: appInfoEntry,
            in: archive,
            maximumSize: limits.maximumMetadataSize
        )
        let missingVersion = IPAVersionMetadata.text(info["CFBundleShortVersionString"]) == nil
        let missingBuild = IPAVersionMetadata.text(info["CFBundleVersion"]) == nil
        IPAVersionMetadata.normalize(&info)
        let bundleIdentifier = info["CFBundleIdentifier"] as? String
        let version = info["CFBundleShortVersionString"] as? String
        let buildNumber = info["CFBundleVersion"] as? String
        let name = displayName(from: info)
        let missingFields = [
            (bundleIdentifier?.isEmpty == false) ? nil : "Bundle ID",
            (version?.isEmpty == false) ? nil : "版本号",
            (buildNumber?.isEmpty == false) ? nil : "构建号",
            (name?.isEmpty == false) ? nil : "应用名"
        ].compactMap { $0 }
        guard missingFields.isEmpty,
              let bundleIdentifier,
              let version,
              let buildNumber,
              let name,
              name.isEmpty == false else {
            throw failure(
                title: "无法读取 IPA",
                reason: "应用信息不完整，缺少：\(missingFields.joined(separator: "、"))。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-102a"
            )
        }

        let appRoot = archivePath(for: appInfoEntry)
            .split(separator: "/")
            .dropLast()
            .joined(separator: "/")
        // 图标只用于列表展示；单个图标异常时继续导入 IPA，不让可选素材阻断主流程。
        let iconData = appIcon(info: info, appRoot: appRoot, archive: archive)
        let executable = info["CFBundleExecutable"] as? String
        let entries = try scanMetadata(appRoot: appRoot, executable: executable, archive: archive)
        let appExtensions = try readExtensions(entries: entries.extensions, archive: archive)
        let entitlementKeys = try readEntitlementKeys(entries: entries.entitlements, archive: archive)
        var importWarnings = try detectImportWarnings(executable: executable, entries: entries, archive: archive)
        if missingVersion || missingBuild {
            importWarnings.append("缺少的版本信息将在签名时补齐：版本号 \(version)，构建号 \(buildNumber)。")
        }
        let fileSize = try sourceFileSize(at: sourceURL)

        return ParsedIPA(
            name: name,
            bundleIdentifier: bundleIdentifier,
            version: version,
            buildNumber: buildNumber,
            fileSize: fileSize,
            iconData: iconData,
            extensions: appExtensions,
            entitlementKeys: entitlementKeys,
            importWarnings: importWarnings
        )
    }

    private func propertyList(
        from entry: Entry,
        in archive: Archive,
        maximumSize: UInt64
    ) throws -> [String: Any] {
        let data = try data(from: entry, in: archive, maximumSize: maximumSize)
        let value = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        )
        guard let dictionary = value as? [String: Any] else {
            throw failure(
                title: "无法读取 IPA",
                reason: "无法读取 \(archivePath(for: entry)) 里的应用信息。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-102b"
            )
        }
        return dictionary
    }

    private func data(
        from entry: Entry,
        in archive: Archive,
        maximumSize: UInt64
    ) throws -> Data {
        guard entry.uncompressedSize <= maximumSize else {
            throw sizeFailure(
                detail: "文件 \(archivePath(for: entry)) 的大小 \(entry.uncompressedSize) 字节超过单文件读取上限 \(maximumSize) 字节。"
            )
        }

        var result = Data()
        result.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry) { chunk in
            result.append(chunk)
        }
        return result
    }

    private func displayName(from info: [String: Any]) -> String? {
        (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
    }

    private func appIcon(info: [String: Any], appRoot: String, archive: Archive) -> Data? {
        let declaredNames = Self.iconFileNames(from: info)
        let names = Set(declaredNames.map(Self.normalizedIconName))
        var icons: [(entry: Entry, priority: Int)] = []
        var artwork: [Entry] = []
        let prefix = "\(appRoot)/"
        for entry in archive where entry.type == .file && entry.uncompressedSize <= limits.maximumIconSize {
            let path = archivePath(for: entry)
            let lowerPath = path.lowercased()
            if ["itunesartwork", "itunesartwork@2x", "itunesartwork@3x", "itunesartwork.png"].contains(lowerPath) {
                artwork.append(entry)
                continue
            }
            guard path.hasPrefix(prefix), !path.dropFirst(prefix.count).contains("/") else { continue }
            let name = Self.normalizedIconName(path)
            let ext = URL(filePath: path).pathExtension.lowercased()
            guard ["png", "jpg", "jpeg", "heic"].contains(ext) || (ext.isEmpty && names.contains(name)) else { continue }
            if names.contains(name) {
                icons.append((entry, 0))
            } else if Self.isConventionalIconName(name) {
                icons.append((entry, 1))
            }
        }
        icons.sort {
            $0.priority == $1.priority
                ? $0.entry.uncompressedSize > $1.entry.uncompressedSize
                : $0.priority < $1.priority
        }
        for candidate in icons where candidate.priority == 0 {
            if let icon = decodedIcon(candidate.entry, in: archive) { return icon }
        }
        if let icon = try? extractIconFromAssetCatalog(
            appRoot: appRoot, archive: archive, names: declaredNames
        ) { return icon }
        for candidate in icons where candidate.priority == 1 {
            if let icon = decodedIcon(candidate.entry, in: archive) { return icon }
        }
        for candidate in artwork.sorted(by: { $0.uncompressedSize > $1.uncompressedSize }) {
            if let icon = decodedIcon(candidate, in: archive) { return icon }
        }
        return nil
    }

    private func decodedIcon(_ entry: Entry, in archive: Archive) -> Data? {
        guard let bytes = try? data(from: entry, in: archive, maximumSize: limits.maximumIconSize),
              let image = UIImage(data: bytes), let cgImage = image.cgImage,
              cgImage.width == cgImage.height, (16...2048).contains(cgImage.width) else { return nil }
        return image.pngData()
    }

    private static func normalizedIconName(_ value: String) -> String {
        let url = URL(filePath: value)
        let ext = url.pathExtension.lowercased()
        let name = ["png", "jpg", "jpeg", "heic"].contains(ext)
            ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        return name.lowercased().replacingOccurrences(
            of: "(?:@[123]x|~(?:iphone|ipad))+$", with: "", options: .regularExpression
        )
    }

    private static func isConventionalIconName(_ name: String) -> Bool {
        name.range(of: "^(?:appicon|icon)(?:[-_]?[0-9]+(?:x[0-9]+)?|[-_]?small)?$", options: .regularExpression) != nil
    }

    private func extractIconFromAssetCatalog(
        appRoot: String, archive: Archive, names: [String]
    ) throws -> Data? {
        guard let carEntry = archive.first(where: {
            $0.type == .file && archivePath(for: $0) == "\(appRoot)/Assets.car"
        }), carEntry.uncompressedSize <= limits.maximumIconSize * 10 else { return nil }

        let directory = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).bundle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let carURL = directory.appending(path: "Assets.car")
        _ = try archive.extract(carEntry, to: carURL)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.mjorb.seal.icon.\(UUID())", "CFBundlePackageType": "BNDL"],
            format: .binary, options: 0
        )
        try info.write(to: directory.appending(path: "Info.plist"))
        let assetNames = names.isEmpty ? ["AppIcon"] : names
        if let bundle = Bundle(url: directory) {
            for name in assetNames {
                if let image = UIImage(named: name, in: bundle, compatibleWith: nil),
                   let cgImage = image.cgImage, cgImage.width == cgImage.height,
                   (16...2048).contains(cgImage.width), let icon = image.pngData() {
                    return icon
                }
            }
        }
        guard carEntry.uncompressedSize <= limits.maximumIconSize * 2 else { return nil }
        return AssetCatalogParser.extractAppIcon(
            from: try Data(contentsOf: carURL, options: .mappedIfSafe), names: assetNames
        )
    }

    static func iconFileNames(from info: [String: Any]) -> [String] {
        var names: [String] = []
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = info[key] as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] else { continue }
            names.append(contentsOf: primary["CFBundleIconFiles"] as? [String] ?? [])
            if let name = primary["CFBundleIconName"] as? String { names.append(name) }
        }
        names.append(contentsOf: info["CFBundleIconFiles"] as? [String] ?? [])
        if let name = info["CFBundleIconFile"] as? String { names.append(name) }
        if let name = info["CFBundleIconName"] as? String { names.append(name) }
        var seen = Set<String>()
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func readExtensions(entries: [Entry], archive: Archive) throws -> [AppExtensionRecord] {
        var extensions: [AppExtensionRecord] = []
        for entry in entries {
            try Task.checkCancellation()
            let info = try propertyList(
                from: entry,
                in: archive,
                maximumSize: limits.maximumMetadataSize
            )
            guard let bundleIdentifier = info["CFBundleIdentifier"] as? String,
                  bundleIdentifier.isEmpty == false else {
                throw failure(
                    title: "无法读取 IPA",
                    reason: "扩展 \(archivePath(for: entry)) 的 Info.plist 缺少有效的 Bundle ID。",
                    recovery: "选择其他 IPA",
                    code: "SEAL-IPA-102c"
                )
            }
            let name = displayName(from: info)
                ?? URL(filePath: archivePath(for: entry)).deletingLastPathComponent().lastPathComponent
            let extensionInfo = info["NSExtension"] as? [String: Any]
            let pointIdentifier = extensionInfo?["NSExtensionPointIdentifier"] as? String

            extensions.append(
                AppExtensionRecord(
                    name: name,
                    originalBundleIdentifier: bundleIdentifier,
                    kind: extensionKind(for: pointIdentifier)
                )
            )
        }
        return extensions
    }

    private func isDirectExtensionInfo(_ path: String, appRoot: String) -> Bool {
        for directory in ["PlugIns", "Extensions"] {
            let prefix = "\(appRoot)/\(directory)/"
            guard path.hasPrefix(prefix) else { continue }
            let components = path.dropFirst(prefix.count).split(separator: "/")
            return components.count == 2 && components[0].hasSuffix(".appex") && components[1] == "Info.plist"
        }
        return false
    }

    private func extensionKind(for pointIdentifier: String?) -> AppExtensionKind {
        switch pointIdentifier {
        case "com.apple.share-services":
            return .share
        case "com.apple.usernotifications.service":
            return .notificationService
        case "com.apple.widgetkit-extension", "com.apple.widget-extension":
            return .widget
        default:
            return .unknown
        }
    }

    private struct ImportMetadataEntries {
        var extensions: [Entry] = []
        var entitlements: [Entry] = []
        var executable: Entry?
        var hasUnsupportedPlatformTarget = false
        var hasEmbeddedCertificate = false
        var hasJailbreakRuntime = false
    }

    /// ZIP entries are lazy; each traversal rereads the central directory. Keep one
    /// pass for feature detection and retain only entries that actually need extraction.
    private func scanMetadata(appRoot: String, executable: String?, archive: Archive) throws -> ImportMetadataEntries {
        let prefix = "\(appRoot)/"
        let executablePath = executable.map { prefix + $0 }
        let platformPrefixes = [prefix + "Watch/", prefix + "AppClips/"]
        var result = ImportMetadataEntries()
        for (index, entry) in archive.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let path = archivePath(for: entry)
            if result.executable == nil, entry.type == .file, path == executablePath {
                result.executable = entry
            }
            if path.hasPrefix(prefix) {
                if isDirectExtensionInfo(path, appRoot: appRoot) {
                    result.extensions.append(entry)
                }
                if path.hasSuffix(".xcent"), entry.uncompressedSize <= limits.maximumMetadataSize {
                    result.entitlements.append(entry)
                }
                if !result.hasUnsupportedPlatformTarget {
                    result.hasUnsupportedPlatformTarget = platformPrefixes.contains { path.hasPrefix($0) && path.count > $0.count }
                }
            }
            if !result.hasEmbeddedCertificate || !result.hasJailbreakRuntime {
                let lower = path.lowercased()
                if !result.hasEmbeddedCertificate {
                    result.hasEmbeddedCertificate = lower.hasSuffix(".p12") || lower.hasSuffix(".cer")
                        || lower.hasSuffix(".cert") || lower.hasSuffix(".mobileprovision")
                }
                if !result.hasJailbreakRuntime {
                    result.hasJailbreakRuntime = lower.contains("substrate") || lower.contains("cycript")
                        || lower.contains("rocketbootstrap") || lower.contains("liberty")
                }
            }
        }
        return result
    }

    private func readEntitlementKeys(entries: [Entry], archive: Archive) throws -> Set<String> {
        var keys = Set<String>()
        for entry in entries {
            try Task.checkCancellation()
            if let info = try? propertyList(from: entry, in: archive, maximumSize: limits.maximumMetadataSize) {
                keys.formUnion(info.keys)
            }
        }
        return keys
    }

    private func detectImportWarnings(
        executable: String?, entries: ImportMetadataEntries, archive: Archive
    ) throws -> [String] {
        var warnings: [String] = []
        if try isEncryptedBinary(binaryName: executable, binaryEntry: entries.executable, archive: archive) {
            warnings.append("主二进制已加密（App Store 版本），需要砸壳后才能签名")
        }
        if entries.hasUnsupportedPlatformTarget {
            warnings.append("签名时会从副本移除 Watch 和 App Clip 组件。")
        }
        if entries.hasEmbeddedCertificate {
            warnings.append("包内包含证书或描述文件，签名时会被移除")
        }
        if entries.hasJailbreakRuntime {
            warnings.append("包含越狱运行时或插件，可能影响签名稳定性")
        }
        if entries.extensions.count > 3 {
            warnings.append("包含 \(entries.extensions.count) 个应用扩展，部分扩展可能无法签名")
        }
        return warnings
    }

    /// 检测主二进制是否加密（App Store 下载的 IPA 是加密的，无法签名）
    /// 解析 Mach-O 格式，检查 LC_ENCRYPTION_INFO_64 的 cryptid
    private func isEncryptedBinary(
        binaryName: String?,
        binaryEntry: Entry?,
        archive: Archive
    ) throws -> Bool {
        guard let binaryName,
              binaryName.isEmpty == false,
              binaryName.contains("/") == false,
              binaryName != ".",
              binaryName != ".." else {
            throw failure(
                title: "无法读取 IPA 主程序",
                reason: "主应用 Info.plist 缺少有效的 CFBundleExecutable，无法检查二进制是否加密。",
                recovery: "选择其他 IPA",
                code: "SEAL-IPA-102b"
            )
        }
        guard let binaryEntry else {
            throw failure(
                title: "无法读取 IPA 主程序",
                reason: "Info.plist 指定的主程序 \(binaryName) 不存在于应用包中，无法检查签名状态。",
                recovery: "选择完整且未损坏的 IPA",
                code: "SEAL-IPA-102b"
            )
        }

        // 读取二进制前 4KB（足够解析 Mach-O 头部和加载命令）
        // 2026-10-04: 提前退出。ZIPFoundation 的 consumer 版 extract 会解压全部 chunk，
        // 闭包里只存前 4KB 但 CPU 照付。用 throw 中断，避免大包主二进制完整解压。
        var binaryData = Data()
        binaryData.reserveCapacity(min(Int(binaryEntry.uncompressedSize), 4096))
        do {
            _ = try archive.extract(binaryEntry) { chunk in
                if binaryData.count < 4096 {
                    binaryData.append(chunk)
                }
                if binaryData.count >= 4096 {
                    throw EarlyExit.done
                }
            }
        } catch EarlyExit.done {
            // 已拿到足够数据，继续判定
        } catch {
            throw failure(
                title: "无法读取 IPA 主程序",
                reason: "无法读取主程序 \(binaryName) 的 Mach-O 头，不能确认它是否加密。",
                recovery: "重新获取 IPA 后重试",
                code: "SEAL-IPA-102b"
            )
        }

        guard binaryData.count >= 32 else {
            throw failure(
                title: "IPA 主程序无效",
                reason: "主程序 \(binaryName) 太短，无法读取有效的 Mach-O 头。",
                recovery: "选择完整且未损坏的 IPA",
                code: "SEAL-IPA-102b"
            )
        }
        return Self.isEncryptedMachOHeader(binaryData)
    }

    /// 提前退出 extract 的哨兵错误（非真实失败）
    private enum EarlyExit: Error {
        case done
    }

    /// 从 Mach-O 头部前缀（≤4KB）判定是否带 FairPlay 加密段。
    ///
    /// 刻意做成纯函数：`cmdsize` 防呆与 `loadUnaligned` 这两条判据只有在能直接喂字节
    /// 的前提下才可测 —— 走 `Archive` 就得先造一个能触发空转的恶意包。
    static func isEncryptedMachOHeader(_ binaryData: Data) -> Bool {
        guard binaryData.count >= 32 else { return false }

        // 读取魔数（小端序）。一律用 `loadUnaligned`：这些读法的偏移量由包内
        // `cmdsize` 累加而来，而 `cmdsize` 是**攻击者可控**的字段；`load(as:)` 要求
        // 指针对齐，非对齐时是直接崩溃（同仓 `SigningWorkspace` 早已改用 loadUnaligned）。
        let magic = binaryData.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
        }

        // fat binary (0xCAFEBABE)：包含多架构，假设未加密（通常是砸壳后的）
        if magic == 0xCAFEBABE || magic.bigEndian == 0xCAFEBABE {
            return false
        }

        // 64位 Mach-O: 0xFEEDFACF (小端) 或 0xCFFAEDFE (大端读取)
        let is64Bit = magic == 0xFEEDFACF || magic == 0x0100000C
        guard is64Bit else {
            // 32位 Mach-O 已很少见，跳过检测
            return false
        }

        // 解析 64位 Mach-O 头部
        // struct mach_header_64 { magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved }
        let ncmds = binaryData.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        }
        let sizeofcmds = binaryData.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        }

        var offset = 32  // mach_header_64 大小
        let endOffset = min(32 + Int(sizeofcmds), binaryData.count)

        // 遍历加载命令，找 LC_ENCRYPTION_INFO_64 (0x2C)
        for _ in 0..<ncmds {
            guard offset + 8 <= endOffset else { break }
            let cmd = binaryData.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            }
            let cmdsize = binaryData.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
            }
            // `cmdsize` 最小是 8（cmd + cmdsize 本身）。为 0 或小于 8 时 `offset` 不会前进，
            // 而 `ncmds` 同样是包内自填值（可达 42 亿）⇒ 恶意/损坏包会把这里变成
            // 长时间空转，表现为"导入卡死 + 耗光电量"。宁可判不出加密，也不能空转。
            guard cmdsize >= 8 else { break }

            // LC_ENCRYPTION_INFO_64 = 0x2C
            if cmd == 0x2C || cmd.bigEndian == 0x2C {
                guard offset + 20 <= binaryData.count else { break }
                let cryptid = binaryData.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset + 16, as: UInt32.self)
                }
                return cryptid != 0
            }

            offset += Int(cmdsize)
        }

        return false
    }

    /// 主程序存在性决定 ZIP 路径编码：兼容 UTF-8 标志缺失的中文包，也兼容按 ZIP 默认编码写入的旧包。
    private func archivePath(for entry: Entry) -> String {
        let raw = pathEncoding.path(for: entry)
        return ArchivePathValidator.normalizedArchivePath(raw) ?? raw
    }

    private func sourceFileSize(at url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }

    private func sizeFailure(detail: String) -> ImportFailure {
        failure(
            title: "IPA 内容超出处理范围",
            reason: detail,
            recovery: "检查 IPA 文件是否完整，再选择有效的 IPA 重试。",
            code: "SEAL-IPA-105"
        )
    }

    private func failure(
        title: String,
        reason: String,
        recovery: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(
            title: title,
            reason: reason,
            recovery: recovery,
            code: code
        )
    }
}
