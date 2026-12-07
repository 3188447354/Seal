import Foundation

/// Explicit, versioned launch selection. No absolute paths, account data,
/// signing identity, or entitlement is transferred to the runtime process.
/// This is a user-confirmed request, not a cryptographic authorization token.
struct BoxLaunchDescriptor: Codable, Sendable {
    let version: Int
    let guestID: UUID
    let containerID: UUID
    let bundleIdentifier: String
    let sha256: String

    init(guestID: UUID, containerID: UUID, bundleIdentifier: String, sha256: String) {
        version = 1
        self.guestID = guestID
        self.containerID = containerID
        self.bundleIdentifier = bundleIdentifier
        self.sha256 = sha256
    }

    static func decode(_ text: String) throws -> Self {
        let data = Data(text.utf8)
        guard !data.isEmpty, data.count <= 4096,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 1,
              !value.bundleIdentifier.isEmpty, value.bundleIdentifier.utf8.count <= 255,
              value.sha256.utf8.count == 64,
              value.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ImportFailure(title: "运行配置无效", reason: "请选择 Box 中的应用及数据容器，重新复制运行配置。",
                                recovery: "知道了", code: "SEAL-BOX-020")
        }
        return value
    }

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try encoder.encode(self), as: UTF8.self)
        _ = try Self.decode(text)
        return text
    }
}
