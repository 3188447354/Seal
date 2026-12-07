import CryptoKit
import Foundation

struct BoxPreparedIPA: Sendable {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    let root: URL
    let bundle: BoxArchiveInspection.PreparedBundle
    let launch: BoxLaunchDescriptor

    static func prepare(_ source: URL, launch: BoxLaunchDescriptor, preparedMain: Bool = false) throws -> Self {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let root = URL.cachesDirectory.appendingPathComponent("BoxRun-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? fm.removeItem(at: root) } }
        let input = root.appendingPathComponent("Guest.ipa")
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let limit = 512 * 1024 * 1024
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size > 0, size <= limit,
              fm.createFile(atPath: input.path, contents: nil) else {
            throw BoxPreparedIPA.Failure("需要不超过 512 MB 的普通 IPA 文件。")
        }
        var digest = SHA256()
        var total = 0
        do {
            let reader = try FileHandle(forReadingFrom: source)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: input)
            defer { try? writer.close() }
            while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                total += data.count
                guard total <= limit else { throw BoxPreparedIPA.Failure("文件超出大小限制。") }
                digest.update(data: data)
                try writer.write(contentsOf: data)
            }
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == size, actual == launch.sha256 else { throw BoxPreparedIPA.Failure("IPA 哈希不匹配。") }
        let bundle = try BoxArchiveInspection.materialize(input, in: root,
            supportedOS: ProcessInfo.processInfo.operatingSystemVersion, preparedMain: preparedMain)
        let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: bundle.appURL.appendingPathComponent("Info.plist")),
            format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == launch.bundleIdentifier else {
            throw BoxPreparedIPA.Failure("IPA Bundle ID 与运行配置不匹配。")
        }
        try fm.removeItem(at: input)
        keep = true
        return Self(root: root, bundle: bundle, launch: launch)
    }
}

