import Foundation
import Security

public protocol OfficialSourceOrderStoring: Sendable {
    func load() async throws -> [OfficialSourceOrder]
    func save(_ orders: [OfficialSourceOrder]) async throws
}
/// Actor confines keychain I/O. No account or pairing credentials are accessed.
public actor OfficialSourceOrderStore: OfficialSourceOrderStoring {
    private let account: String
    private let service = "com.mjorb.seal.official-source.orders"
    public init(origin: URL) { account = origin.absoluteString }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    public func load() throws -> [OfficialSourceOrder] {
        var q = query; q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw OfficialSourceError("无法读取本机订单，请解锁设备后重试。")
        }
        return try JSONDecoder().decode([OfficialSourceOrder].self, from: data)
    }
    public func save(_ orders: [OfficialSourceOrder]) throws {
        let data = try JSONEncoder().encode(orders)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var q = query; q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw OfficialSourceError("订单未能保存到本机，请勿重复下单，解锁设备后重试。") }
    }
}
