import Foundation
import Security

protocol AnisetteProvisioningStore: Sendable {
    func loadIdentifier() async throws -> String?
    func saveIdentifier(_ identifier: String) async throws
    func removeIdentifier() async throws
    func load() async throws -> AnisetteProvisioningState?
    func save(_ state: AnisetteProvisioningState) async throws
    func remove() async throws
}

actor KeychainAnisetteProvisioningStore: AnisetteProvisioningStore {
    private let service: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(service: String = SealKeychainServices.anisetteProvisioning) {
        self.service = service
    }

    func loadIdentifier() async throws -> String? {
        guard let data = try await loadData(account: "identifier") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveIdentifier(_ identifier: String) async throws {
        let data = Data(identifier.utf8)
        let query = SealKeychainAccessGroup.scoped(query(account: "identifier"))
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // 必须是「首次解锁后可读」：锁屏下后台续签每次 Apple 请求都要读 anisette，
            // 用 `WhenUnlocked` 会直接失败（见 `SealKeychainAccessibility`）。
            kSecAttrAccessible as String: SealKeychainAccessibility.value
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            attributes.forEach { insert[$0.key] = $0.value }
            let insertStatus = SecItemAdd(insert as CFDictionary, nil)
            guard insertStatus == errSecSuccess else {
                throw KeychainError(status: insertStatus)
            }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    func removeIdentifier() async throws {
        let status = SecItemDelete(query(account: "identifier") as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    func load() async throws -> AnisetteProvisioningState? {
        guard let data = try await loadData(account: "provisioning") else { return nil }
        return try decoder.decode(AnisetteProvisioningState.self, from: data)
    }

    func save(_ state: AnisetteProvisioningState) async throws {
        let data = try encoder.encode(state)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // 同 `saveIdentifier`：锁屏下要能读到，否则后台续签的 Apple 请求全部失败。
            kSecAttrAccessible as String: SealKeychainAccessibility.value
        ]
        let query = SealKeychainAccessGroup.scoped(query(account: "provisioning"))
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            attributes.forEach { insert[$0.key] = $0.value }
            let insertStatus = SecItemAdd(insert as CFDictionary, nil)
            guard insertStatus == errSecSuccess else {
                throw KeychainError(status: insertStatus)
            }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    func remove() async throws {
        let status = SecItemDelete(query(account: "provisioning") as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }

    private func loadData(account: String) async throws -> Data? {
        if SealKeychainAccessGroup.accessGroup != nil {
            do {
                if let data = try copyData(query: SealKeychainAccessGroup.scoped(query(account: account))) {
                    return data
                }
            } catch let error as KeychainError where error.status == errSecMissingEntitlement {
                // 继续查找当前 App 其余已授权组，避免一个失配组让旧身份不可读。
            }
        }
        // 兼容旧版本和其他签名工具写入的条目。读到后尝试复制到当前默认组；
        // 迁移失败不影响旧条目继续使用，也不清除旧数据。
        guard let legacy = try copyData(query: query(account: account)) else { return nil }
        if SealKeychainAccessGroup.accessGroup != nil {
            if account == "identifier", let value = String(data: legacy, encoding: .utf8) {
                try? await saveIdentifier(value)
            } else if account == "provisioning",
                      let value = try? decoder.decode(AnisetteProvisioningState.self, from: legacy) {
                try? await save(value)
            }
        }
        return legacy
    }

    private func copyData(query: [String: Any]) throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status)
        }
        return data
    }
}
