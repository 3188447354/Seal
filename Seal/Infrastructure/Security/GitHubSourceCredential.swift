import Foundation
import Security

enum GitHubSourceCredential {
    private static var query: [String: Any] {
        SealKeychainAccessGroup.scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mjorb.seal.github-source",
            kSecAttrAccount as String: "personal-access-token"
        ])
    }

    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw Failure.keychain }
        return token
    }

    static func save(_ value: String) throws {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.format }
        let attributes = [kSecValueData as String: Data(token.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure.keychain }
        var insert = query
        insert[kSecValueData as String] = Data(token.utf8)
        insert[kSecAttrAccessible as String] = SealKeychainAccessibility.value
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw Failure.keychain }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
    }

    private enum Failure: LocalizedError {
        case format, keychain

        var errorDescription: String? {
            switch self {
            case .format: "请输入有效的 GitHub 访问令牌。"
            case .keychain: "暂时无法访问本机钥匙串，请解锁设备后重试。"
            }
        }
    }
}
