import Foundation

/// Bundle identifiers become a path component (Guest/<bundleID>.app), so
/// they are validated as path-safe reverse-DNS labels before any use:
/// ASCII letters/digits/hyphens in dot-separated labels, no empty label,
/// no leading/trailing hyphen or dot, bounded length. Anything else
/// (``../../x``, slashes, spaces, unicode) is rejected outright.
enum BoxBundleIdentifier {
    static func isValid(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255 else { return false }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, labels.count <= 16 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63
                && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0)
                        || (97...122).contains($0) || $0 == 45
                }
        }
    }
}

/// A prepared, unmodified app. This descriptor is not a signature or permission to execute.
struct BoxPreparedGuest: Sendable {
    let bundleURL: URL
    let executableURL: URL
    let bundleIdentifier: String
    let architectures: [String]
}

enum BoxGuestPrepareError: LocalizedError {
    case missingApp, invalidMetadata, identityMismatch, unsupportedExecutable
    case minimumOSTooHigh(String)

    var code: String {
        switch self {
        case .unsupportedExecutable: "SEAL-BOX-502"
        case .missingApp: "SEAL-BOX-510"
        case .invalidMetadata: "SEAL-BOX-523"
        case .identityMismatch: "SEAL-BOX-524"
        case .minimumOSTooHigh: "SEAL-BOX-525"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .missingApp: message = "IPA 中未找到唯一的主应用。请确认 IPA 完整，必要时重新导入。"
        case .invalidMetadata: message = "应用信息、Bundle ID 或主程序路径无效。请确认 IPA 完整，必要时重新导入。"
        case .identityMismatch: message = "应用的 Bundle ID 与导入记录不一致。请删除后重新导入该应用。"
        case .unsupportedExecutable: message = "主程序不是受支持的未加密 iOS 真机可执行文件（加密包、32 位、模拟器包或缺少入口点），或二进制已损坏，无法在 Box 中启动。"
        case .minimumOSTooHigh(let required):
            message = "该应用需要 iOS \(required) 或更高版本，当前系统版本不足，无法在 Box 中启动。"
        }
        return message + "（" + code + "）"
    }
}

struct BoxGuestPrepare: Sendable {
    /// Caller owns the fresh workspace and must discard it on error or when done.
    func prepare(ipa: URL, workspace: URL, expectedBundleID: String) throws -> BoxPreparedGuest {
        guard BoxBundleIdentifier.isValid(expectedBundleID) else {
            throw BoxGuestPrepareError.invalidMetadata
        }
        try Task.checkCancellation()
        try SigningWorkspace().unpackGuestWorkspace(from: ipa, to: workspace)
        let fm = FileManager.default
        let payload = workspace.appendingPathComponent("Payload", isDirectory: true)
        let apps = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .filter { $0.pathExtension.lowercased() == "app" && !IPAArchivePathPolicy.isPackagingMetadata($0.lastPathComponent) }
        guard apps.count == 1, let app = apps.first else { throw BoxGuestPrepareError.missingApp }
        let appValues = try app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard appValues.isDirectory == true, appValues.isSymbolicLink == false else {
            throw BoxGuestPrepareError.invalidMetadata
        }
        let infoURL = app.appendingPathComponent("Info.plist")
        let infoValues = try infoURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard infoValues.isRegularFile == true, infoValues.isSymbolicLink == false,
              let infoSize = infoValues.fileSize, infoSize > 0,
              UInt64(infoSize) <= ArchiveLimits().maximumMetadataSize,
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), options: [], format: nil) as? [String: Any],
              let metadata = try? BoxLCAppMetadata.read(info) else {
            throw BoxGuestPrepareError.invalidMetadata
        }
        guard BoxBundleIdentifier.isValid(metadata.bundleIdentifier) else {
            throw BoxGuestPrepareError.invalidMetadata
        }
        guard metadata.bundleIdentifier == expectedBundleID else { throw BoxGuestPrepareError.identityMismatch }
        let executable = app.appendingPathComponent(metadata.executableName)
        let values = try executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              (values.fileSize ?? 0) > 0 else { throw BoxGuestPrepareError.invalidMetadata }
        let architectures = try Self.inspectExecutable(at: executable)
        try Task.checkCancellation()
        return BoxPreparedGuest(bundleURL: app, executableURL: executable, bundleIdentifier: metadata.bundleIdentifier, architectures: architectures)
    }

    static func inspectExecutable(at url: URL) throws -> [String] {
        let slices: [IPAPluginMachO.Slice]
        do {
            // Reuse bounded, read-only parsing, including fat Mach-O ranges.
            // The parser rejects encrypted executable slices; no binary changes.
            slices = try IPAPluginMachO.read(url, fileType: 2, ignoringLegacyArchitectures: true)
        } catch is CancellationError { throw CancellationError() }
        catch { throw BoxGuestPrepareError.unsupportedExecutable }
        let names = Set(slices.filter(IPAPluginMachO.isDeviceIOS).map(IPAPluginMachO.architectureName))
        guard !names.isEmpty else { throw BoxGuestPrepareError.unsupportedExecutable }
        // Full structural check of every arm64 slice dyld could pick, not
        // just filetype: encryption cryptid, LC_MAIN inside an executable
        // segment, iOS platform build version, signature range. A fat
        // binary whose second slice is encrypted or entry-less is
        // rejected here instead of failing opaquely at dlopen time.
        let images: [BoxGuestImageInfo]
        do {
            images = try BoxGuestImageInspector.inspect(url)
        } catch is CancellationError { throw CancellationError() }
        catch { throw BoxGuestPrepareError.unsupportedExecutable }
        guard Set(images.map(\.architecture)) == names else {
            throw BoxGuestPrepareError.unsupportedExecutable
        }
        let current = ProcessInfo.processInfo.operatingSystemVersion
        let currentPacked = UInt32(current.majorVersion) << 16
            | UInt32(current.minorVersion) << 8 | UInt32(current.patchVersion)
        if let required = images.map(\.minimumOS).max(), required > currentPacked {
            let text = "\(required >> 16).\((required >> 8) & 0xff).\(required & 0xff)"
            throw BoxGuestPrepareError.minimumOSTooHigh(text)
        }
        return names.sorted()
    }
}
