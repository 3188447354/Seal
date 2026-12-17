@preconcurrency import AltSign
import CodeSignKit
import CryptoKit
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

    // The signer is not a package. Distributors often use one certificate for
    // multiple devices. Keep every distinct set of authorizations isolated.
    private var signerID: String {
        team.uppercased() + ":" + SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
    }

    var id: String {
        var digest = SHA256()
        digest.update(data: certificate)
        let unique = Set(profiles).sorted { $0.lexicographicallyPrecedes($1) }
        for profile in unique { digest.update(data: Data(SHA256.hash(data: profile))) }
        let fingerprint = Data(digest.finalize()).base64EncodedString()
        return signerID + ":" + fingerprint
    }

    private var profileUUIDs: Set<String> {
        let reader = ProvisioningProfileReader()
        return Set(profiles.compactMap { (try? reader.details(from: $0))?.uuid?.lowercased() })
    }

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

    static let keychainService = "com.mjorb.seal.imported-signing"

    private static func keychainQuery(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: account]
    }

    private static func data(account: String, scoped: Bool) throws -> Data? {
        var query = keychainQuery(account: account)
        if scoped { query = SealKeychainAccessGroup.scoped(query) }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound || (scoped && status == errSecMissingEntitlement) { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw failure("请解锁设备，重新打开签名证书。（系统错误 \(status)）")
        }
        return data
    }

    private static let inventoryMarker = "Seal.ImportedCertificates.hasInventory.v1"

    static var previouslyHadCertificates: Bool { UserDefaults.standard.bool(forKey: inventoryMarker) }

    static func loadAll() throws -> [Self] {
        // 当前组写入过的空数组也代表明确的删除操作，不能从旧组复活已删除的证书。
        let hasGroup = SealKeychainAccessGroup.accessGroup != nil
        for scoped in hasGroup ? [true, false] : [false] {
            let records: [Self]
            if let data = try data(account: "certificates", scoped: scoped) {
                records = try JSONDecoder().decode([Self].self, from: data)
            } else if let legacy = try data(account: "active", scoped: scoped) {
                records = [try JSONDecoder().decode(Self.self, from: legacy)]
            } else { continue }
            if UserDefaults.standard.bool(forKey: inventoryMarker) != !records.isEmpty {
                UserDefaults.standard.set(!records.isEmpty, forKey: inventoryMarker)
            }
            return records
        }
        return []
    }

    static func matching(_ app: AppRecord, in certificates: [Self]) -> Self? {
        guard let team = app.effectiveSigningTeamID, let serial = app.certificateSerialNumber,
              !serial.isEmpty else { return nil }
        let key = team.uppercased() + ":" + SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
        let candidates = certificates.filter { $0.signerID == key }
        guard !candidates.isEmpty else { return nil }
        let uuids = Set(([app.provisioningProfileUUID] + app.signingTargets.map(\.profileUUID))
            .compactMap { $0?.lowercased() }.filter { !$0.isEmpty })
        var saved: String?
        if let hash = app.signedIPASHA256, !hash.isEmpty,
           let reference = UserDefaults.standard.dictionary(forKey: artifactKey(app.id)),
           reference["sha256"] as? String == hash {
            saved = reference["package"] as? String
        }
        return matchingPackage(in: candidates, profileUUIDs: uuids, savedID: saved)
    }

    // A signed IPA may use only a subset of its package's profiles. A choice
    // made for another artifact (or the latest import) must not override it.
    private static func artifactKey(_ appID: UUID) -> String {
        "Seal.ImportedCertificates.artifact." + appID.uuidString
    }

    func rememberPackage(for appID: UUID, sha256: String, bundleID: String,
                         appGroupChoices: CertificateAppGroups.Choices) {
        let reference: [String: Any] = ["sha256": sha256, "package": id, "bundleID": bundleID,
                                        "selectedGroups": appGroupChoices]
        UserDefaults.standard.set(reference, forKey: Self.artifactKey(appID))
    }

    static func savedAppGroups(for app: AppRecord, package: String, bundleID: String) -> CertificateAppGroups.Choices {
        guard let hash = app.signedIPASHA256, !hash.isEmpty,
              let reference = UserDefaults.standard.dictionary(forKey: artifactKey(app.id)),
              reference["sha256"] as? String == hash, reference["package"] as? String == package,
              reference["bundleID"] as? String == bundleID,
              let choices = reference["selectedGroups"] as? CertificateAppGroups.Choices else { return [:] }
        let targets = app.pendingSignedSnapshot?.signingTargets ?? app.signingTargets
        return choices.filter { id, group in
            targets.contains { $0.bundleIdentifier == id &&
                CertificateAppGroups.firstGroup(in: $0.signedPermissions ?? [:]) == group }
        }
    }

    static func matchingPackage(in candidates: [Self], profileUUIDs: Set<String>, savedID: String?) -> Self? {
        if let savedID {
            guard let saved = candidates.first(where: { $0.id == savedID }) else { return nil }
            if profileUUIDs.isEmpty || profileUUIDs.isSubset(of: saved.profileUUIDs) { return saved }
        }
        let matching = candidates.filter { profileUUIDs.isEmpty || profileUUIDs.isSubset(of: $0.profileUUIDs) }
        if matching.count == 1 { return matching.first }
        guard !profileUUIDs.isEmpty else { return nil }
        let exact = matching.filter { $0.profileUUIDs == profileUUIDs }
        return exact.count == 1 ? exact.first : nil
    }

    /// Used by self-registration to inspect only signer type and expiration.
    static func matching(team: String?, serial: String?, in certificates: [Self]) -> Self? {
        guard let team, !team.isEmpty, let serial, !serial.isEmpty else { return nil }
        let key = team.uppercased() + ":" + SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
        return certificates.first { $0.signerID == key }
    }

    // Only the selection is a preference. Key material stays in the scoped Keychain.
    private static let selectionKey = "Seal.ImportedCertificates.selectedID.v1"
    static let didImport = Notification.Name("Seal.ImportedCertificates.didImport")

    static var selectedID: String? {
        get { UserDefaults.standard.string(forKey: selectionKey) }
        set { UserDefaults.standard.set(newValue, forKey: selectionKey) }
    }

    /// For browsing and first-time signing only. Existing installations use matching(_:in:).
    static func preferred(in inventory: [Self], selectedID: String?) -> Self? {
        if let selectedID {
            if let exact = inventory.first(where: { $0.id == selectedID }) { return exact }
            // v1 saved only Team + serial. Its original record remains first in the inventory.
            if let legacy = inventory.first(where: { $0.signerID == selectedID.uppercased() }) { return legacy }
        }
        return inventory.first
    }

    func displayName(in inventory: [Self]) -> String {
        guard inventory.count > 1 else { return name }
        let packageID = id
        let others = inventory.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame && $0.id != packageID }
        guard !others.isEmpty else { return name }
        if others.contains(where: { $0.signerID == signerID }) {
            let profile = profiles.first.flatMap { try? ProvisioningProfileReader().details(from: $0) }
            let label = profile?.name.flatMap { $0.isEmpty ? nil : $0 } ?? name
            let code = SHA256.hash(data: Data(packageID.utf8)).prefix(4).map { String(format: "%02X", $0) }.joined()
            return "\(code) · \(label)"
        }
        // Show the distinguishing part first so narrow menus cannot truncate it.
        let normalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
        for width in stride(from: 6, to: normalized.count + 6, by: 6) {
            let suffix = normalized.suffix(width)
            if !others.contains(where: { SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serial).suffix(width) == suffix }) {
                return "\(suffix) · \(name)"
            }
        }
        return "\(team) · \(normalized) · \(name)"
    }

    enum ImportChange: String {
        case inserted = "已导入新证书"
        case unchanged = "证书包已存在"
    }

    func merging(into inventory: inout [Self]) throws -> ImportChange {
        let existing = inventory.filter { $0.signerID == signerID }
        guard existing.allSatisfy({ $0.certificate == certificate }) else {
            throw Self.failure("证书标识重复，请核对 P12 后重新导入。")
        }
        let incoming = Set(profiles)
        if existing.contains(where: { Set($0.profiles) == incoming }) {
            // Keep the saved alias, private key and profile order unchanged.
            return .unchanged
        }
        inventory.append(self)
        return .inserted
    }

    @MainActor
    func save() throws -> ImportChange {
        var inventory = try Self.loadAll()
        let change = try merging(into: &inventory)
        // store verifies the entire encoded inventory by reading it back before returning.
        try Self.store(inventory)
        Self.selectedID = id
        NotificationCenter.default.post(name: Self.didImport, object: id)
        return change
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
        guard let index = certificates.firstIndex(where: { $0.id == id }) else {
            throw failure("请重新选择要重命名的证书。")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw failure("请输入证书名称。") }
        certificates[index].name = trimmed
        try store(certificates)
    }

    static func remove(id: String) throws {
        let remaining = try loadAll().filter { $0.id != id }
        try store(remaining)
        if selectedID == id { selectedID = remaining.first?.id }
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
        guard SealKeychainAccessGroup.accessGroup != nil else {
            throw failure("请检查 Seal 的签名身份后再保存证书。")
        }
        var query = SealKeychainAccessGroup.scoped(keychainQuery(account: "certificates"))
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
        guard try Self.data(account: "certificates", scoped: true) == data else {
            throw failure("请解锁设备后重试保存证书。")
        }
        UserDefaults.standard.set(!certificates.isEmpty, forKey: inventoryMarker)
        SecItemDelete(SealKeychainAccessGroup.scoped(keychainQuery(account: "active")) as CFDictionary)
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

    /// Single-profile OTA keeps the original ID for iOS to verify.
    /// Candidate selection never grants additional entitlements.
    static func profileCandidates<T>(
        _ profiles: [T], bundleID: String?, pattern: (T) -> String
    ) -> [T] {
        guard let bundleID, profiles.count > 1 else { return profiles }
        return profiles.filter { allows(pattern($0), bundleID: bundleID) }
    }

    struct ProfileCandidate: Sendable {
        let data: Data
        let binding: ProvisioningProfileBinding
        let distribution: ProvisioningProfileReader.DistributionKind?
    }

    func profileCandidatesForSigning() -> [ProfileCandidate] {
        let reader = ProvisioningProfileReader()
        return profiles.compactMap { data in
            guard let binding = try? reader.binding(from: data),
                  binding.teamIdentifier.caseInsensitiveCompare(team) == .orderedSame else { return nil }
            return ProfileCandidate(data: data, binding: binding, distribution: try? reader.distributionKind(from: data))
        }
    }

    // Compare the actual signed identifier, never a profile wildcard, serial number or an inferred team prefix.
    struct InstalledTarget: Equatable, Sendable {
        let bundleID: String
        let team: String
        let appID: String

        init?(bundleID: String, team: String, appID: String?) {
            guard !bundleID.isEmpty, !team.isEmpty, let appID, !appID.isEmpty, !appID.contains("*") else { return nil }
            self.bundleID = bundleID
            self.team = team
            self.appID = appID
        }

        init?(_ record: SigningTargetRecord) {
            let actual: String?
            if case .string(let value) = record.signedPermissions?["application-identifier"] {
                actual = value
            } else {
                actual = record.applicationIdentifier
            }
            self.init(bundleID: record.bundleIdentifier, team: record.teamIdentifier, appID: actual)
        }

        func matches(_ profile: ProvisioningProfileBinding) -> Bool {
            guard profile.teamIdentifier == team,
                  case .string(let value) = profile.entitlements["application-identifier"] else { return false }
            return ImportedSigningCertificate.signedApplicationIdentifier(
                profileAppID: value, profileBundleID: profile.bundleIdentifier, targetBundleID: bundleID
            ) == appID
        }
    }

    // An alternative can supply a selected group only if it keeps the chosen
    // signing identity, device eligibility and existing permissions intact.
    struct GroupProfiles {
        let plan: CertificateAppGroups
        private let profiles: [ProfileCandidate]

        init(bundleID: String, requested: SigningCompatibility.Snapshot, ranked: [ProfileCandidate],
             device: String?, now: Date) {
            let original = CertificateAppGroups.identifiers(requested)
            let first = ranked.first
            var eligible: [ProfileCandidate] = []
            if let first, first.binding.expirationDate > now {
                eligible.append(first)
                let base = first.binding
                let groups = SigningCompatibility.approvedGroups(original, profile: base.entitlements)
                let permissions = requested.filter { key, value in
                    key != SigningCompatibility.groups && value != .bool(false) && value != .array([])
                        && base.entitlements[key]?.permits(value) == true
                }
                for item in ranked.dropFirst() {
                    let other = item.binding
                    guard other.expirationDate > now,
                          other.teamIdentifier == base.teamIdentifier,
                          other.bundleIdentifier == base.bundleIdentifier,
                          item.distribution == first.distribution,
                          other.entitlements["application-identifier"] == base.entitlements["application-identifier"],
                          other.entitlements[SigningCompatibility.keychain] == base.entitlements[SigningCompatibility.keychain],
                          SigningCompatibility.approvedGroups(groups, profile: other.entitlements) == groups,
                          permissions.allSatisfy({ other.entitlements[$0.key]?.permits($0.value) == true }) else { continue }
                    if item.distribution != .enterprise {
                        if let device, !device.isEmpty {
                            guard other.deviceIdentifiers.contains(where: { PairingDeviceIdentity.matches($0, device) })
                                || (other.deviceIdentifiers.isEmpty && base.deviceIdentifiers.isEmpty) else { continue }
                        } else {
                            let devices = Set(other.deviceIdentifiers.map(PairingDeviceIdentity.canonical))
                            guard !devices.isEmpty || base.deviceIdentifiers.isEmpty,
                                  base.deviceIdentifiers.map(PairingDeviceIdentity.canonical).allSatisfy(devices.contains) else { continue }
                        }
                    }
                    eligible.append(item)
                }
            }
            profiles = eligible
            plan = CertificateAppGroups(bundleID: bundleID, original: original,
                                        profile: first?.binding.entitlements ?? [:], allowsSelection: !eligible.isEmpty,
                                        alternativeProfiles: eligible.dropFirst().map { $0.binding.entitlements })
        }

        func profile(for group: String, now: Date) -> ProfileCandidate? {
            guard plan.options.contains(group) else { return nil }
            return profiles.first {
                $0.binding.expirationDate > now && CertificateAppGroups.identifiers($0.binding.entitlements).contains(group)
            }
        }
    }

    // The group editor and actual signing use exactly the same per-target profile ranking.
    static func rankedProfiles(_ available: [ProfileCandidate], bundleID: String,
                               requested: SigningCompatibility.Snapshot, device: String?, now: Date,
                               installed: InstalledTarget? = nil) -> [ProfileCandidate] {
        let candidates = profileCandidates(available, bundleID: bundleID) { $0.binding.bundleIdentifier }
        let current = candidates.filter { $0.binding.expirationDate > now }
        func localOTAPriority(
            _ distribution: ProvisioningProfileReader.DistributionKind?,
            _ binding: ProvisioningProfileBinding
        ) -> Int {
            if distribution == .enterprise { return 2 }
            guard distribution == .registeredDevices else { return 0 }
            guard let device, !device.isEmpty else { return 1 }
            return binding.deviceIdentifiers.contains { PairingDeviceIdentity.matches($0, device) } ? 2 : 0
        }

        let requestedGroups = CertificateAppGroups.identifiers(requested)
        return (current.isEmpty ? candidates : current).sorted { a, b in
            let aStoreDistribution = a.distribution == .distribution
            let bStoreDistribution = b.distribution == .distribution
            if aStoreDistribution != bStoreDistribution { return !aStoreDistribution }
            if let device, !device.isEmpty {
                let aExcludesDevice = a.distribution != .enterprise && !a.binding.deviceIdentifiers.isEmpty
                    && !a.binding.deviceIdentifiers.contains { PairingDeviceIdentity.matches($0, device) }
                let bExcludesDevice = b.distribution != .enterprise && !b.binding.deviceIdentifiers.isEmpty
                    && !b.binding.deviceIdentifiers.contains { PairingDeviceIdentity.matches($0, device) }
                if aExcludesDevice != bExcludesDevice { return !aExcludesDevice }
            }
            if let installed, installed.bundleID == bundleID {
                let keepsA = installed.matches(a.binding)
                let keepsB = installed.matches(b.binding)
                if keepsA != keepsB { return keepsA }
            }
            let aMatch = ImportedSigningCertificate.profileMatchSpecificity(
                a.binding.bundleIdentifier, bundleID: bundleID
            )
            let bMatch = ImportedSigningCertificate.profileMatchSpecificity(
                b.binding.bundleIdentifier, bundleID: bundleID
            )
            if aMatch != bMatch { return (aMatch ?? -1) > (bMatch ?? -1) }
            let aOTA = localOTAPriority(a.distribution, a.binding)
            let bOTA = localOTAPriority(b.distribution, b.binding)
            if aOTA != bOTA { return aOTA > bOTA }
            let aGroupCoverage = SigningCompatibility.approvedGroups(requestedGroups, profile: a.binding.entitlements).count
            let bGroupCoverage = SigningCompatibility.approvedGroups(requestedGroups, profile: b.binding.entitlements).count
            if aGroupCoverage != bGroupCoverage { return aGroupCoverage > bGroupCoverage }
            let aCoverage = SigningCompatibility.coverage(requested, profile: a.binding.entitlements)
            let bCoverage = SigningCompatibility.coverage(requested, profile: b.binding.entitlements)
            if aCoverage != bCoverage { return aCoverage > bCoverage }
            if !requestedGroups.isEmpty && aGroupCoverage == 0 {
                let availableA = CertificateAppGroups.hasSelectableGroup(a.binding.entitlements)
                let availableB = CertificateAppGroups.hasSelectableGroup(b.binding.entitlements)
                if availableA != availableB { return availableA }
            }
            return a.binding.expirationDate > b.binding.expirationDate
        }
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
        // A new certificate signature must never inherit an Apple ID draft.
        if BundleIDPolicy.isEditable(app) {
            if let draft = requested ?? app.certificateBundleIDDraft { return draft }
            if app.belongsInSignedList, app.signedArtifactUsesImportedCertificate,
               let signed = app.signedArtifactBundleIdentifier { return signed }
            return app.originalBundleIdentifier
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
        var seen = Set<Data>()
        let uniqueProfiles = validated.profiles.filter { seen.insert($0).inserted }
        let imported = Self(certificate: material.der, privateKey: material.key, profiles: uniqueProfiles,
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

/// A drawer snapshot contains only public validity information, never key material.
struct PaidCertificateCheck: Sendable {
    enum Status: Sendable {
        case valid, systemVerification, checking, revoked, expired, future, mismatch, unknown

        var permitsSigning: Bool { self == .valid || self == .systemVerification }

        var label: String {
            switch self {
            case .valid: "有效"
            case .systemVerification: "由 iOS 核验"
            case .checking: "检测中"
            case .revoked: "已撤销"
            case .expired: "已过期"
            case .future: "未生效"
            case .mismatch: "不匹配"
            case .unknown: "状态未知"
            }
        }

        var action: String? {
            switch self {
            case .valid, .systemVerification: nil
            case .checking: "正在检测证书…"
            case .revoked: "证书已撤销，请更换证书"
            case .expired: "证书已过期，请更换证书"
            case .future: "证书尚未生效"
            case .mismatch: "请更换匹配的证书"
            case .unknown: "重新检测证书"
            }
        }
    }

    struct Profile: Sendable {
        let pattern: String
        let expires: Date
    }

    let starts: Date
    let expires: Date
    let profiles: [Profile]
    let revocation: ImportedSigningCertificate.RevocationStatus

    // Suggestions belong to this exact package of profiles, not the signer or team.
    // Don't filter by the current draft: a mismatch is precisely when a user needs them.
    func fixedBundleIDs(now: Date = Date()) -> [String] {
        guard starts <= now, expires > now, revocation != .revoked else { return [] }
        var ids = Set<String>()
        for profile in profiles where profile.expires > now {
            let id = profile.pattern
            guard !id.contains("*"), id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.hasPrefix("."), !id.hasSuffix("."), !id.contains(".."),
                  BundleIDPolicy.validationError(for: id) == nil else { continue }
            ids.insert(id)
        }
        return ids.sorted()
    }

    func status(bundleID: String? = nil, now: Date = Date()) -> Status {
        if revocation == .revoked { return .revoked }
        if expires <= now { return .expired }
        if starts > now { return .future }
        let matching = ImportedSigningCertificate.profileCandidates(profiles, bundleID: bundleID) { $0.pattern }
        guard !matching.isEmpty else { return .mismatch }
        guard matching.contains(where: { $0.expires > now }) else { return .expired }
        guard revocation == .verified else { return .unknown }
        if let bundleID, profiles.count == 1,
           !ImportedSigningCertificate.allows(profiles[0].pattern, bundleID: bundleID) {
            return .systemVerification
        }
        return .valid
    }

    static func evaluate(
        _ items: [ImportedSigningCertificate],
        onBatch: (@MainActor @Sendable ([String: Self]) -> Void)? = nil
    ) async -> [String: Self] {
        await withTaskGroup(of: [String: Self].self) { group in
            for (der, packages) in Dictionary(grouping: items, by: \.certificate) {
                group.addTask {
                    guard let validity = X509CertificateValidityReader.validity(from: der) else { return [:] }
                    let result: ImportedSigningCertificate.RevocationStatus
                    if validity.notBefore <= Date(), validity.notAfter > Date() {
                        result = await ImportedSigningCertificate.RevocationStatus.evaluate(certificateDER: der)
                    } else {
                        result = .unknown
                    }
                    var checks = [String: Self]()
                    for item in packages {
                        let profiles = item.profiles.compactMap { data -> Profile? in
                            guard let binding = try? ProvisioningProfileReader().binding(from: data),
                                  binding.teamIdentifier.caseInsensitiveCompare(item.team) == .orderedSame else { return nil }
                            return Profile(pattern: binding.bundleIdentifier, expires: binding.expirationDate)
                        }
                        checks[item.id] = Self(starts: validity.notBefore, expires: validity.notAfter,
                                               profiles: profiles, revocation: result)
                    }
                    return checks
                }
            }
            var results = [String: Self]()
            for await batch in group {
                guard !Task.isCancelled else { break }
                results.merge(batch) { _, new in new }
                await onBatch?(batch)
            }
            return results
        }
    }
}

enum ImportedIPACredentialChoice: Equatable {
    case addAccount, singleAccount, singleCertificate, chooseAccounts, chooseCertificates, chooseEither

    init(accounts: Int, certificates: Int) {
        switch (accounts, certificates) {
        case (0, 0): self = .addAccount
        case (1, 0): self = .singleAccount
        case (0, 1): self = .singleCertificate
        case (_, 0): self = .chooseAccounts
        case (0, _): self = .chooseCertificates
        default: self = .chooseEither
        }
    }

    var prompt: String? {
        switch self {
        case .chooseAccounts, .singleAccount: "请选择签名账号"
        case .chooseCertificates, .singleCertificate: "请选择签名证书"
        case .chooseEither: "请选择签名账号或证书"
        case .addAccount: nil
        }
    }
}
