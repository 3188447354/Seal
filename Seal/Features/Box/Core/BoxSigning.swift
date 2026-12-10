import Foundation
import CodeSignKit

/// Public signing metadata only. Never contains a certificate private key,
/// account token, or an entitlement grant to a Guest.
struct BoxHostSigningIdentity: Equatable, Sendable {
    let teamIdentifier: String
    let certificateSHA256: String
    let expiresAt: Date
    let usesDistributionCertificate: Bool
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
                                      usesDistributionCertificate: distribution)
    }
}
