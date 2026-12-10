import Foundation
import CodeSignKit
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
}

enum BoxSigningError: LocalizedError, Equatable {
    case hostIdentityUnavailable, hostSignatureInvalid, hostProfileMismatch
    case hostProfileExpired, hostCertificateExpired

    var errorDescription: String? {
        switch self {
        case .hostIdentityUnavailable: "无法确认当前 Seal 的签名身份。请检查 Seal 的安装签名。"
        case .hostSignatureInvalid: "Seal 主程序的签名完整性检查未通过。"
        case .hostProfileMismatch: "Seal 的已签名应用标识与描述文件授权不一致。"
        case .hostProfileExpired: "Seal 的描述文件已过期。"
        case .hostCertificateExpired: "Seal 的签名证书已过期。"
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

    /// The upstream JIT-less path requires the actual host certificate, not
    /// just another certificate from the same team. Only a boolean leaves
    /// this host-side lookup; no credential material is sent to the extension.
    func checkLocalMaterial(_ host: BoxHostSigningIdentity, vault: KeychainVault,
                            now: Date = Date()) async throws -> Bool {
        guard let serial = host.certificateSerialNumber, !serial.isEmpty, host.expiresAt > now else { return false }
        for material in try ImportedSigningCertificate.loadAll() {
            try Task.checkCancellation()
            guard !material.privateKey.isEmpty, material.expires > now,
                  material.team == host.teamIdentifier,
                  SigningCertificateSelectionPolicy.normalizedSerialNumber(material.serial)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(serial) else { continue }
            if Self.matchesCertificate(material.certificate, host: host, now: now) { return true }
        }
        for secret in try await vault.loadAllSecretsIncludingVault() {
            try Task.checkCancellation()
            guard let certificate = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: serial),
                  let data = certificate.data else { continue }
            if Self.matchesCertificate(data, host: host, now: now) { return true }
        }
        return false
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
              let signedAppID = target.signedAccessIdentity?.applicationIdentifier else {
            throw BoxSigningError.hostIdentityUnavailable
        }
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
                                      certificateSerialNumber: target.signerSerialNumber)
    }
}
