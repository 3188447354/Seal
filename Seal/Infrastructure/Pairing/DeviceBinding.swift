import Foundation
import Security

/// Only for device display and Seal services. Never used to open an installation channel.
enum SealDeviceIdentity {
    static func udid(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.range(of: #"\A(?:[0-9a-fA-F]{8}-?[0-9a-fA-F]{16}|[0-9a-fA-F]{40})\z"#,
                          options: .regularExpression) != nil,
              value.contains(where: { $0 != "0" && $0 != "-" }) else { return nil }
        return value.count == 24 ? String(value.prefix(8)) + "-" + value.dropFirst(8) : value
    }

    static func resolve(pairing: PairingRecord?, bound: String?) -> String? {
        let paired = pairing?.isPaired == true ? pairing?.effectiveDeviceIdentifier : nil
        return udid(paired) ?? udid(bound)
    }

    static func current(channel: (any InstallChannel)?) async -> String? {
        if let verified = udid(await channel?.verifiedDeviceIdentifier()) { return verified }
        return await DeviceBindingStore.shared.identifier()
    }
}

/// A pending request and a verified result are mutually exclusive. Keep both in a
/// device-only keychain item, scoped to this Seal copy. A URL can only wake the app.
actor DeviceBindingStore {
    static let shared = DeviceBindingStore()
    private struct Record: Codable {
        var udid: String?
        var ticket: String?
        var expires: Date?
    }
    private struct Reply: Decodable {
        var id: String?
        var ticket: String?
        var status: String?
        var udid: String?
    }
    enum Failure: Error { case expired, storage, service }
    private static let endpoint = URL(string: "https://zs.mjorb.eu.cc/seal-device.php")!
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private var query: [String: Any] {
        SealKeychainAccessGroup.scoped([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mjorb.seal.device-binding.v1",
            kSecAttrAccount as String: Bundle.main.bundleIdentifier ?? "Seal"
        ])
    }

    private func read() throws -> Record {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return Record() }
        guard status == errSecSuccess, let data = result as? Data,
              let record = try? JSONDecoder().decode(Record.self, from: data) else { throw Failure.storage }
        return record
    }

    private func save(_ record: Record) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(record),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let key = query
        var status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.storage }
    }

    func identifier() -> String? { SealDeviceIdentity.udid(try? read().udid) }
    func hasPending() -> Bool { (try? read().ticket) != nil }

    private func post(_ action: String, _ body: [String: String]) async throws -> Reply {
        let url = Self.endpoint.appending(queryItems: [.init(name: "action", value: action)])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.service }
        if http.statusCode == 410 { throw Failure.expired }
        guard http.statusCode == 200, data.count < 1024,
              let result = try? JSONDecoder().decode(Reply.self, from: data) else { throw Failure.service }
        return result
    }

    func begin(scheme: String) async throws -> URL {
        let current = try read()
        guard current.udid == nil, current.ticket == nil else { throw Failure.service }
        let app = scheme.range(of: #"\Aseal-renew-[a-f0-9]{32}\z"#, options: .regularExpression) == nil ? "seal" : scheme
        let reply = try await post("start", ["app": app])
        guard let nonce = reply.id, let ticket = reply.ticket, nonce != ticket,
              [nonce, ticket].allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { throw Failure.service }
        try save(Record(ticket: ticket, expires: Date().addingTimeInterval(600)))
        return Self.endpoint.appending(queryItems: [.init(name: "action", value: "profile"), .init(name: "id", value: nonce)])
    }

    func cancel() async throws {
        guard let ticket = try read().ticket else { return }
        try save(Record())
        _ = try? await post("cancel", ["ticket": ticket])
    }

    func check() async throws -> String? {
        let record = try read()
        guard let ticket = record.ticket else { return SealDeviceIdentity.udid(record.udid) }
        do {
            guard let expiry = record.expires, expiry > Date() else { throw Failure.expired }
            let reply = try await post("result", ["ticket": ticket])
            guard try read().ticket == ticket else { return identifier() }
            if reply.status == "waiting" { return nil }
            guard reply.status == "bound", let udid = SealDeviceIdentity.udid(reply.udid) else { throw Failure.service }
            try save(Record(udid: udid))
            // A lost result response or a failed keychain write can be retried until expiry.
            // Confirmation is best-effort after the identity is durable on this device.
            Task { _ = try? await self.post("ack", ["ticket": ticket]) }
            return udid
        } catch Failure.expired {
            if try read().ticket == ticket { try save(Record()) }
            throw Failure.expired
        }
    }
}
