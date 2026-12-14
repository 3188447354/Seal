import Foundation

/// A prepared, unmodified app. This descriptor is not a signature or permission to execute.
struct BoxPreparedGuest: Sendable {
    let bundleURL: URL
    let executableURL: URL
    let bundleIdentifier: String
    let architectures: [String]
}

enum BoxGuestPrepareError: LocalizedError {
    case missingApp, invalidMetadata, identityMismatch, unsupportedExecutable

    var code: String {
        switch self {
        case .unsupportedExecutable: "SEAL-BOX-502"
        case .missingApp, .invalidMetadata, .identityMismatch: "SEAL-BOX-510"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .missingApp: message = "IPA 中未找到唯一的主应用。请确认 IPA 完整，必要时重新导入。"
        case .invalidMetadata: message = "应用信息或主程序路径无效。请确认 IPA 完整，必要时重新导入。"
        case .identityMismatch: message = "应用的 Bundle ID 与导入记录不一致。请删除后重新导入该应用。"
        case .unsupportedExecutable: message = "主程序不是受支持的未加密 iOS 真机可执行文件，或二进制已损坏，无法在 Box 中启动。"
        }
        return message + "（" + code + "）"
    }
}

struct BoxGuestPrepare: Sendable {
    /// Caller owns the fresh workspace and must discard it on error or when done.
    func prepare(ipa: URL, workspace: URL, expectedBundleID: String) throws -> BoxPreparedGuest {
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
        return names.sorted()
    }
}
