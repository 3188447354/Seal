import Foundation
import CodeSignKit
import SealLCMetadata
import CryptoKit
@preconcurrency import AltSign

/// Public signing metadata only. Never contains a certificate private key,
/// account token, or an entitlement grant to a Guest.
struct BoxHostSigningIdentity: Equatable, Sendable {
    let teamIdentifier: String
    let certificateSHA256: String
    let expiresAt: Date
    let usesDistributionCertificate: Bool
    var certificateSerialNumber: String? = nil
    var matchingLocalCertificate: Bool? = nil
    var protectedKeychainGroups: Set<String> = []
}

enum BoxSigningError: LocalizedError, Equatable {
    case hostIdentityUnavailable, hostSignatureInvalid, hostProfileMismatch
    case hostProfileExpired, hostCertificateExpired
    case localMaterialUnavailable, guestProfileUnavailable, unsupportedNestedTargets, guestSignatureInvalid, guestConversionUnsupported

    var errorDescription: String? {
        switch self {
        case .hostIdentityUnavailable: "无法确认当前 Seal 的签名身份。请检查 Seal 的安装签名。"
        case .hostSignatureInvalid: "Seal 主程序的签名完整性检查未通过。"
        case .hostProfileMismatch: "Seal 的已签名应用标识与描述文件授权不一致。"
        case .hostProfileExpired: "Seal 的描述文件已过期。"
        case .hostCertificateExpired: "Seal 的签名证书已过期。"
        case .localMaterialUnavailable: "本机没有与 Seal 签名证书一致的私钥。"
        case .guestProfileUnavailable: "没有授权此应用 Bundle ID 和当前设备的有效描述文件。"
        case .unsupportedNestedTargets: "当前 Box 签名链暂不支持带独立扩展或子应用的 IPA。"
        case .guestConversionUnsupported: "当前 Guest 的 Mach-O 布局不支持原生转换。"
        case .guestSignatureInvalid: "Guest 重签后的签名或身份验证失败。"
        }
    }
}

/// Determines the installed host's actual signing identity. This is not an
/// execution grant or a Guest signer; the OS must still authorize any executable.
struct BoxSigning: Sendable {
    func inspectInstalledHost(bundleURL: URL, executableURL: URL, now: Date = Date()) throws -> BoxHostSigningIdentity {
        try Task.checkCancellation()
        let identity = try AppBundleSigningIdentityReader().read(bundleURL: bundleURL)
        guard let target = identity.mainTarget else { throw BoxSigningError.hostIdentityUnavailable }
        guard SignatureVerifier.verify(url: executableURL, deep: false).isValid else {
            throw BoxSigningError.hostSignatureInvalid
        }
        try Task.checkCancellation()
        return try Self.validate(target, now: now)
    }

    /// The certificate and key remain in the signing host. The caller only
    /// publishes the resulting signed archive, never this material.
    private struct Material: Sendable {
        let certificate: Data
        let privateKey: Data
        let profiles: [Data]
    }

    private func localMaterial(_ host: BoxHostSigningIdentity, vault: KeychainVault,
                               now: Date) async throws -> Material? {
        guard let serial = host.certificateSerialNumber, !serial.isEmpty, host.expiresAt > now else { return nil }
        for material in try ImportedSigningCertificate.loadAll() {
            try Task.checkCancellation()
            guard !material.privateKey.isEmpty, material.expires > now,
                  material.team == host.teamIdentifier,
                  SigningCertificateSelectionPolicy.normalizedSerialNumber(material.serial)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(serial) else { continue }
            if Self.matchesCertificate(material.certificate, host: host, now: now) {
                return Material(certificate: material.certificate, privateKey: material.privateKey, profiles: material.profiles)
            }
        }
        for secret in try await vault.loadAllSecretsIncludingVault() {
            try Task.checkCancellation()
            guard let certificate = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: serial),
                  let data = certificate.data else { continue }
            if Self.matchesCertificate(data, host: host, now: now) {
                return Material(certificate: data, privateKey: certificate.privateKey, profiles: [])
            }
        }
        return nil
    }

    func checkLocalMaterial(_ host: BoxHostSigningIdentity, vault: KeychainVault,
                            now: Date = Date()) async throws -> Bool {
        try await localMaterial(host, vault: vault, now: now) != nil
    }

    /// Transform a private, provisioned Guest copy using the upstream Mach-O
    /// conversion and then sign it. No host entitlements are copied to the Guest.
    func signAuthorizedGuest(_ guest: BoxPreparedGuest, host: BoxHostSigningIdentity,
                             hostProfileData: Data, vault: KeychainVault,
                             now: Date = Date()) async throws {
        guard let material = try await localMaterial(host, vault: vault, now: now) else {
            throw BoxSigningError.localMaterialUnavailable
        }
        try Self.validateGuestTree(guest.bundleURL)

        let reader = ProvisioningProfileReader()
        let installedProfile = try reader.details(from: hostProfileData)
        let selected = ([hostProfileData] + material.profiles).compactMap { data -> (Data, Int, Date)? in
            guard let profile = try? reader.details(from: data),
                  let rank = Self.authorizedProfileRank(profile, hostProfile: installedProfile,
                    host: host, guestBundleID: guest.bundleIdentifier, now: now),
                  let expiry = profile.expirationDate else { return nil }
            return (data, rank, expiry)
        }.sorted { a, b in a.1 == b.1 ? a.2 > b.2 : a.1 > b.1 }.first
        guard let selected else { throw BoxSigningError.guestProfileUnavailable }
        let selectedProfile = try reader.details(from: selected.0)
        guard let expectedApplicationID = Self.exactGuestApplicationIdentifier(
            profileApplicationID: selectedProfile.applicationIdentifier,
            profileBundleID: selectedProfile.bundleIdentifier,
            guestBundleID: guest.bundleIdentifier
        ) else { throw BoxSigningError.guestProfileUnavailable }
        try Task.checkCancellation()
        guard SealLCConvertGuestExecutable(guest.executableURL) else {
            throw BoxSigningError.guestConversionUnsupported
        }
        let converted = try BoxGuestImageInspector.inspect(guest.executableURL, convertedExecutable: true)
        guard Set(converted.map(\.architecture)) == Set(guest.architectures) else {
            throw BoxSigningError.guestConversionUnsupported
        }
        try Task.checkCancellation()
        try await SideSignAppSigner.signAppBundle(at: guest.bundleURL,
            certificateData: material.certificate, privateKeyData: material.privateKey,
            teamID: host.teamIdentifier, teamName: host.teamIdentifier, isFreeTeam: false,
            mainBundleID: guest.bundleIdentifier,
            profiles: [.init(bundleID: guest.bundleIdentifier, data: selected.0)],
            useExplicitTargetProfiles: true)
        try Task.checkCancellation()

        // Reuse the upstream checkCodeSignature kernel calls after the real
        // re-sign, in addition to verifying the bundle's signature and identity.
        do {
            _ = try BoxGuestImageInspector.inspect(guest.executableURL, verifySystemSignature: true, convertedExecutable: true)
        } catch {
            throw BoxSigningError.guestSignatureInvalid
        }
        let verified = SignatureVerifier.verify(url: guest.bundleURL, deep: true, strict: true)
        let identity = try AppBundleSigningIdentityReader().readMainTarget(bundleURL: guest.bundleURL)
        guard verified.isValid, identity.status == .complete,
              identity.bundleIdentifier == guest.bundleIdentifier,
              identity.teamIdentifier == host.teamIdentifier,
              identity.signerCertificateSHA256.lowercased() == host.certificateSHA256.lowercased(),
              identity.applicationIdentifier == selectedProfile.applicationIdentifier,
              let access = identity.signedAccessIdentity,
              access.applicationIdentifier == expectedApplicationID,
              Self.hasDisjointKeychainAccess(hostGroups: host.protectedKeychainGroups,
                  guestApplicationID: access.applicationIdentifier, guestGroups: access.keychainAccessGroups),
              try Data(contentsOf: guest.bundleURL.appendingPathComponent("embedded.mobileprovision")) == selected.0 else {
            throw BoxSigningError.guestSignatureInvalid
        }
    }

    private static func validateGuestTree(_ bundleURL: URL) throws {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var scanError: Error?
        guard let enumerator = fm.enumerator(at: bundleURL, includingPropertiesForKeys: keys,
            options: [], errorHandler: { _, error in scanError = error; return false }) else {
            throw BoxSigningError.guestSignatureInvalid
        }
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isSymbolicLink == false, values.isDirectory == true || values.isRegularFile == true else {
                throw BoxSigningError.guestSignatureInvalid
            }
            if values.isDirectory == true, ["app", "appex", "xpc"].contains(url.pathExtension.lowercased()) {
                throw BoxSigningError.unsupportedNestedTargets
            }
        }
        if let scanError { throw scanError }

    }

    /// The effective signed access groups, not the profile's allowed templates,
    /// determine which keychain items an application may access.
    static func hasDisjointKeychainAccess(hostGroups: Set<String>,
                                          guestApplicationID: String,
                                          guestGroups: [String]?) -> Bool {
        let groups = Set((guestGroups ?? []) + [guestApplicationID])
        let concrete: (String) -> Bool = { !$0.isEmpty && !$0.contains("*") }
        return !hostGroups.isEmpty && hostGroups.allSatisfy(concrete)
            && groups.allSatisfy(concrete) && hostGroups.isDisjoint(with: groups)
    }

    /// Preserve the selected profile's App ID prefix, including legacy prefixes.
    static func exactGuestApplicationIdentifier(profileApplicationID: String?,
                                                profileBundleID: String?,
                                                guestBundleID: String) -> String? {
        guard let appID = profileApplicationID, let pattern = profileBundleID,
              !pattern.isEmpty, !guestBundleID.isEmpty, !guestBundleID.contains("*"),
              let separator = appID.firstIndex(of: "."), separator != appID.startIndex,
              !appID[..<separator].contains("*"),
              appID[appID.index(after: separator)...] == pattern else { return nil }
        if pattern.hasSuffix(".*"), pattern.filter({ $0 == "*" }).count == 1 {
            let prefix = String(pattern.dropLast())
            guard guestBundleID.hasPrefix(prefix), guestBundleID.count > prefix.count else { return nil }
        } else if pattern != "*" {
            guard !pattern.contains("*"), pattern == guestBundleID else { return nil }
        }
        return String(appID[...separator]) + guestBundleID
    }

    /// Require an exact or supported wildcard application authorization,
    /// the same signer, and conservative coverage of the installed profile's
    /// device set. With no known current-device binding we do not guess.
    static func authorizedProfileRank(_ candidate: ProvisioningProfileReader.Details,
                                      hostProfile: ProvisioningProfileReader.Details,
                                      host: BoxHostSigningIdentity, guestBundleID: String,
                                      now: Date) -> Int? {
        guard host.expiresAt > now, candidate.teamIdentifier == host.teamIdentifier,
              hostProfile.teamIdentifier == host.teamIdentifier,
              let expiry = candidate.expirationDate, expiry > now,
              candidate.creationDate.map({ $0 <= now }) != false,
              let pattern = candidate.bundleIdentifier,
              Self.exactGuestApplicationIdentifier(profileApplicationID: candidate.applicationIdentifier,
                  profileBundleID: pattern, guestBundleID: guestBundleID) != nil,
              candidate.developerCertificates.contains(where: {
                  $0.sha256Fingerprint.lowercased() == host.certificateSHA256.lowercased()
              }),
              let rank = ImportedSigningCertificate.profileMatchSpecificity(pattern, bundleID: guestBundleID),
              pattern.filter({ $0 == "*" }).count <= 1,
              !guestBundleID.contains("*") else { return nil }
        if candidate.provisionsAllDevices { return rank }
        let installedDevices = Set(hostProfile.deviceIdentifiers)
        guard !hostProfile.provisionsAllDevices, !installedDevices.isEmpty,
              installedDevices.isSubset(of: Set(candidate.deviceIdentifiers)) else { return nil }
        return rank
    }

    static func matchesCertificate(_ certificate: Data, host: BoxHostSigningIdentity, now: Date) -> Bool {
        let der: Data?
        if certificate.first == 0x30 {
            der = certificate
        } else {
            der = String(data: certificate, encoding: .utf8).flatMap { text in
                Data(base64Encoded: text.split(whereSeparator: \.isNewline)
                    .filter { !$0.hasPrefix("-----") }.joined(), options: .ignoreUnknownCharacters)
            }
        }
        guard let der, host.expiresAt > now,
              let validity = X509CertificateValidityReader.validity(from: der),
              validity.notBefore <= now, validity.notAfter > now else { return false }
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        return fingerprint == host.certificateSHA256.lowercased()
    }

    static func validate(_ target: SignedTargetIdentity, now: Date) throws -> BoxHostSigningIdentity {
        guard target.kind == .mainApp, target.status == .complete,
              !target.teamIdentifier.isEmpty, !target.bundleIdentifier.isEmpty,
              !target.profileUUID.isEmpty, !target.signerSerialNumber.isEmpty,
              target.signerCertificateSHA256.utf8.count == 64,
              target.signerCertificateSHA256.utf8.allSatisfy({
                  (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
              }),
              let certificateExpiry = target.signerCertificateExpirationDate,
              let distribution = target.signerUsesDistributionCertificate,
              let access = target.signedAccessIdentity else {
            throw BoxSigningError.hostIdentityUnavailable
        }
        let signedAppID = access.applicationIdentifier
        guard target.profileExpirationDate > now else { throw BoxSigningError.hostProfileExpired }
        guard certificateExpiry > now else { throw BoxSigningError.hostCertificateExpired }
        // Match the actual signed application identifier to the profile, not
        // the profile template alone. Wildcards only authorize a suffix.
        let pattern = target.applicationIdentifier
        let authorized: Bool
        if pattern.hasSuffix(".*") && pattern.filter({ $0 == "*" }).count == 1 {
            let prefix = String(pattern.dropLast())
            authorized = signedAppID.hasPrefix(prefix) && signedAppID.count > prefix.count
        } else {
            authorized = !pattern.contains("*") && pattern == signedAppID
        }
        guard authorized, !signedAppID.contains("*"),
              let separator = signedAppID.firstIndex(of: "."),
              separator != signedAppID.startIndex,
              signedAppID[signedAppID.index(after: separator)...] == target.bundleIdentifier else {
            throw BoxSigningError.hostProfileMismatch
        }
        return BoxHostSigningIdentity(teamIdentifier: target.teamIdentifier,
                                      certificateSHA256: target.signerCertificateSHA256.lowercased(),
                                      expiresAt: min(target.profileExpirationDate, certificateExpiry),
                                      usesDistributionCertificate: distribution,
                                      certificateSerialNumber: target.signerSerialNumber,
                                      protectedKeychainGroups: Set((access.keychainAccessGroups ?? []) + [signedAppID]))
    }
}
