@preconcurrency import AltSign
import CodeSignKit
import Foundation
import Security

/// The password is only used during import. The decoded key and profiles stay in the Keychain.
struct ImportedSigningCertificate: Codable, Sendable, Identifiable {
    let certificate: Data
    let privateKey: Data
    private(set) var profiles: [Data]
    var name: String
    let serial: String
    let team: String
    let expires: Date

    var id: String { team + ":" + SigningCertificateSelectionPolicy.normalizedSerialNumber(serial) }

    enum RevocationStatus: Sendable {
        case verified, revoked, unknown

        static func evaluate(certificateDER: Data) async -> Self {
            let queue = DispatchQueue.global(qos: .utility)
            return await withCheckedContinuation { continuation in
                queue.async {
                    guard let leaf = SecCertificateCreateWithData(nil, certificateDER as CFData),
                          let revocation = SecPolicyCreateRevocation(
                              kSecRevocationOCSPMethod | kSecRevocationRequirePositiveResponse
                          ) else {
                        continuation.resume(returning: .unknown)
                        return
                    }
                    var chain = [leaf]
                    if let issuerDER = ImportedSigningCertificate.certificateDER(Data(CMSSigner.AppleWWDRCertPEM.utf8)),
                       let issuer = SecCertificateCreateWithData(nil, issuerDER as CFData) {
                        chain.append(issuer)
                    }
                    var trust: SecTrust?
                    let policies = [SecPolicyCreateBasicX509(), revocation]
                    guard SecTrustCreateWithCertificates(chain as CFArray, policies as CFArray, &trust) == errSecSuccess,
                          let trust,
                          SecTrustSetNetworkFetchAllowed(trust, true) == errSecSuccess else {
                        continuation.resume(returning: .unknown)
                        return
                    }
                    let status = SecTrustEvaluateAsyncWithError(trust, queue) { evaluatedTrust, trusted, error in
                        if let error, CFErrorGetDomain(error) as String == NSOSStatusErrorDomain,
                           CFErrorGetCode(error) == Int(errSecCertificateRevoked) {
                            continuation.resume(returning: .revoked)
                            return
                        }
                        let result = SecTrustCopyResult(evaluatedTrust) as? [String: Any]
                        let checked = result?[kSecTrustRevocationChecked as String] as? Bool == true
                        continuation.resume(returning: trusted && checked ? .verified : .unknown)
                    }
                    // Security calls the completion only if it accepted the evaluation.
                    if status != errSecSuccess { continuation.resume(returning: .unknown) }
                }
            }
        }
    }

    private static func keychainQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.mjorb.seal.imported-signing",
         kSecAttrAccount as String: account]
    }

    private static func data(account: String) throws -> Data? {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw failure("无法读取钥匙串中的证书。")
        }
        return data
    }

    static func loadAll() throws -> [Self] {
        if let data = try data(account: "certificates") {
            return try JSONDecoder().decode([Self].self, from: data)
        }
        if let legacy = try data(account: "active") {
            return [try JSONDecoder().decode(Self.self, from: legacy)]
        }
        return []
    }

    static func matching(_ app: AppRecord, in certificates: [Self]) -> Self? {
        matching(team: app.effectiveSigningTeamID, serial: app.certificateSerialNumber, in: certificates)
    }

    static func matching(team: String?, serial: String?, in certificates: [Self]) -> Self? {
        let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial ?? "")
        guard let team, !team.isEmpty, !serial.isEmpty else { return nil }
        return certificates.first {
            $0.team.caseInsensitiveCompare(team) == .orderedSame
                && SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serial) == serial
        }
    }

    func save() throws {
        try Self.saveAll([self])
    }

    /// Validate the full import before calling this method; persist the merged batch
    /// with one Keychain write so an invalid later file cannot leave a partial import.
    static func saveAll(_ incoming: [Self]) throws {
        guard !incoming.isEmpty else { return }
        var certificates = try loadAll()
        for certificate in incoming {
            if let index = certificates.firstIndex(where: { $0.id == certificate.id }) {
                var updated = certificate
                updated.name = certificates[index].name
                updated.profiles = mergedProfiles(certificates[index].profiles, with: certificate.profiles)
                certificates[index] = updated
            } else {
                certificates.append(certificate)
            }
        }
        try store(certificates)
    }

    private static func mergedProfiles(_ existing: [Data], with incoming: [Data]) -> [Data] {
        let reader = ProvisioningProfileReader()
        var byUUID: [String: Data] = [:]
        var withoutUUID = Set<Data>()
        for data in existing + incoming {
            guard let profile = try? reader.details(from: data) else { continue }
            if let uuid = profile.uuid, !uuid.isEmpty {
                byUUID[uuid] = data
            } else {
                withoutUUID.insert(data)
            }
        }
        return byUUID.keys.sorted().compactMap { byUUID[$0] } + withoutUUID.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private static func certificateDER(_ data: Data) -> Data? {
        if data.first == 0x30 { return data }
        return String(data: data, encoding: .utf8).flatMap { text in
            Data(base64Encoded: text.split(whereSeparator: \.isNewline)
                .filter { !$0.hasPrefix("-----") }.joined(), options: .ignoreUnknownCharacters)
        }
    }

    static func rename(id: String, name: String) throws {
        var certificates = try loadAll()
        guard let index = certificates.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw failure("请输入证书名称。") }
        certificates[index].name = trimmed
        try store(certificates)
    }

    static func remove(id: String) throws {
        try store(loadAll().filter { $0.id != id })
    }

    func encryptedBackupP12(password: String) throws -> Data {
        guard !password.isEmpty, !password.utf8.contains(0) else {
            throw Self.failure("请输入备份密码。")
        }
        return try CertificatesManager.createPKCS12(
            cert: certificate, key: privateKey, password: password, legacyCompatible: true
        )
    }

    private static func store(_ certificates: [Self]) throws {
        let data = try JSONEncoder().encode(certificates)
        var query = keychainQuery(account: "certificates")
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw failure("无法写入本机钥匙串（系统错误 \(status)）。")
        }
        SecItemDelete(keychainQuery(account: "active") as CFDictionary)
    }

    static func allows(_ pattern: String, bundleID: String) -> Bool {
        profileMatchSpecificity(pattern, bundleID: bundleID) != nil
    }

    static func profileMatchSpecificity(_ pattern: String, bundleID: String) -> Int? {
        if pattern == bundleID { return Int.max }
        if pattern == "*" { return 0 }
        guard pattern.hasSuffix(".*"), bundleID.hasPrefix(pattern.dropLast()) else { return nil }
        return pattern.count - 1
    }

    static func signedApplicationIdentifier(
        profileAppID: String, profileBundleID: String, targetBundleID: String
    ) -> String {
        guard profileBundleID.hasSuffix("*"),
              allows(profileBundleID, bundleID: targetBundleID),
              profileAppID.hasSuffix(profileBundleID) else { return profileAppID }
        return String(profileAppID.dropLast(profileBundleID.count)) + targetBundleID
    }

    func targetBundleID(for app: AppRecord, requested: String? = nil) throws -> String {
        if app.isSeal || app.replacesInstalledAppID != nil || app.belongsInInstalledList {
            return try BundleIDPolicy.targetBundleIdentifier(for: app, allowsEmoji: true)
        }
        return requested ?? app.preferredBundleIdentifier ?? app.originalBundleIdentifier
    }

    static func importing(
        p12: Data, password: String, profiles: [Data]
    ) throws -> (certificate: Self, skippedProfiles: Int) {
        let now = Date()
        let material = try extractIdentity(p12: p12, password: password)
        guard let validity = X509CertificateValidityReader.validity(from: material.der) else {
            throw failure("已打开 P12，但无法读取签名证书的有效期。")
        }
        guard validity.notBefore <= now, validity.notAfter > now else {
            throw failure("已打开 P12，但签名证书尚未生效或已经到期。")
        }
        guard let certificate = SecCertificateCreateWithData(nil, material.der as CFData),
              let serialData = SecCertificateCopySerialNumberData(certificate, nil) else {
            throw failure("已打开 P12，但无法读取签名证书的序列号。")
        }
        let serial = (serialData as Data).map { String(format: "%02X", $0) }.joined()
        let validated = try usableProfiles(profiles, der: material.der, serial: serial)
        let imported = Self(certificate: material.der, privateKey: material.key, profiles: validated.profiles,
                            name: SecCertificateCopySubjectSummary(certificate) as String? ?? "导入的证书",
                            serial: serial, team: validated.team, expires: validity.notAfter)
        return (imported, profiles.count - validated.profiles.count)
    }

    private static func usableProfiles(
        _ profiles: [Data], der: Data, serial: String
    ) throws -> (team: String, profiles: [Data]) {
        let fingerprint = ProvisioningProfileReader.developerCertificateIdentity(
            der: der, serialNumber: serial
        ).sha256Fingerprint
        let reader = ProvisioningProfileReader()
        var team: String?
        var accepted: [Data] = []
        var firstFailure: String?

        for (index, data) in profiles.enumerated() {
            let label = "第 \(index + 1) 份描述文件"
            guard let profile = try? reader.details(from: data),
                  let profileTeam = profile.teamIdentifier, !profileTeam.isEmpty,
                  profile.bundleIdentifier?.isEmpty == false,
                  (try? reader.binding(from: data)) != nil else {
                firstFailure = firstFailure ?? "\(label)无法解析或缺少应用标识。"
                continue
            }
            guard profile.developerCertificates.contains(where: { $0.sha256Fingerprint == fingerprint }) else {
                firstFailure = firstFailure ?? "\(label)未包含这张签名证书。"
                continue
            }
            guard team == nil || team == profileTeam else {
                firstFailure = firstFailure ?? "\(label)与签名证书的团队不一致。"
                continue
            }
            team = profileTeam
            accepted.append(data)
        }
        guard let team else {
            throw failure(firstFailure ?? "请添加与 P12 配套的描述文件。")
        }
        return (team, accepted)
    }

    private static func extractIdentity(p12: Data, password: String) throws -> (der: Data, key: Data) {
        // Keep AltSign as the primary decoder, including its support for passwordless OpenSSL P12s.
        if let identity = try? ALTCertificate(p12Data: p12, password: password.isEmpty ? nil : password),
           let data = identity.data, !identity.privateKey.isEmpty {
            let der = certificateDER(data)
            if let der, SecCertificateCreateWithData(nil, der as CFData) != nil {
                return (der, identity.privateKey)
            }
        }

        // Apple-exported and older P12s may use algorithms handled by Security but not by AltSign.
        let options = [kSecImportExportPassphrase as String: password]
        var items: CFArray?
        let status = SecPKCS12Import(p12 as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw failure("无法解开 P12。请核对密码与文件是否配套，也可能是该文件的加密格式不受支持（系统错误 \(status)）。")
        }
        guard let entries = items as? [[String: Any]], entries.count == 1,
              let value = entries[0][kSecImportItemIdentity as String] else {
            throw failure("P12 必须包含一张签名证书及其私钥。")
        }
        let identity = value as! SecIdentity
        var certificate: SecCertificate?
        var key: SecKey?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
              SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess,
              let certificate, let key,
              let keyData = SecKeyCopyExternalRepresentation(key, nil) else {
            throw failure("已打开 P12，但无法提取可用于签名的私钥。")
        }
        let attributes = SecKeyCopyAttributes(key) as? [String: Any]
        guard attributes?[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeRSA as String else {
            throw failure("此 P12 的私钥类型不受当前签名引擎支持。")
        }
        return (SecCertificateCopyData(certificate) as Data, keyData as Data)
    }

    static func profileAuthorizationFailure(_ reason: String, code: String = "SEAL-CERT-502p") -> ImportFailure {
        ImportFailure(title: "描述文件未授权", reason: reason,
                      recovery: "添加与证书配套且授权目标的描述文件",
                      code: code, route: .certificates, origin: .provisioning)
    }

    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "付费证书签名", reason: reason, recovery: "知道了", code: "SEAL-CERT-502")
    }
}
