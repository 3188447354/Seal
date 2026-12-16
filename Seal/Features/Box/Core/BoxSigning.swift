import Foundation
import CodeSignKit
import SealLCMetadata
import CryptoKit
import SideSign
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
    /// How many of the 127 guest keychain groups the signed host identity
    /// actually carries (0...127). Below 127 guest keychain isolation is
    /// degraded; logged at inspect time, never silently assumed.
    var guestKeychainGroupCoverage: Int = 0
}

enum BoxSigningError: LocalizedError, Equatable {
    case hostIdentityUnavailable, hostSignatureInvalid, hostProfileMismatch
    case hostProfileExpired, hostCertificateExpired
    case localMaterialUnavailable, guestSignatureInvalid, guestConversionUnsupported

    var code: String {
        switch self {
        case .localMaterialUnavailable: "SEAL-BOX-501"
        case .guestConversionUnsupported: "SEAL-BOX-502"
        case .guestSignatureInvalid: "SEAL-BOX-504"
        case .hostIdentityUnavailable: "SEAL-BOX-505"
        case .hostSignatureInvalid: "SEAL-BOX-506"
        case .hostProfileMismatch: "SEAL-BOX-507"
        case .hostProfileExpired: "SEAL-BOX-508"
        case .hostCertificateExpired: "SEAL-BOX-509"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .hostIdentityUnavailable:
            message = "无法确认当前 Seal 的签名身份。请检查 Seal 的安装签名，必要时重新签名安装 Seal 后再启动应用。"
        case .hostSignatureInvalid:
            message = "Seal 主程序的签名完整性检查未通过。请重新签名安装 Seal 后再启动应用。"
        case .hostProfileMismatch:
            message = "Seal 的已签名应用标识与描述文件授权不一致。请重新签名安装 Seal 后再启动应用。"
        case .hostProfileExpired:
            message = "Seal 的描述文件已过期。请先续签 Seal 本体，再启动应用。"
        case .hostCertificateExpired:
            message = "Seal 的签名证书已过期。请先续签 Seal 本体，再启动应用。"
        case .localMaterialUnavailable:
            message = "本机没有与 Seal 本体相同的签名证书及私钥。请先在 Seal 里登录或导入与 Seal 本体相同的证书，再重试启动。"
        case .guestConversionUnsupported:
            message = "当前应用的 Mach-O 布局不支持转换，无法在 Box 中启动。请确认 IPA 未加密且为 iOS 真机包。"
        case .guestSignatureInvalid:
            message = "应用重签后的签名或身份验证失败，未启动。请重试；仍失败时重新导入该应用。"
        }
        return message + "（" + code + "）"
    }
}

/// Determines the installed host's actual signing identity and re-signs a
/// prepared Guest bundle with the host's own certificate (LiveContainer
/// model). The Guest is signed as the host bundle identifier with no
/// entitlements and no provisioning profile; the OS still authorizes the
/// host process that eventually loads it.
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
    /// publishes the resulting signed bundle, never this material.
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

    /// Convert and re-sign a prepared Guest bundle in place, following the
    /// LiveContainer model: the main executable becomes MH_DYLIB with a
    /// TweakLoader load command, nested appex/xpc executables are converted
    /// without injection, every Mach-O gets the ARM64e fixup, and the whole
    /// bundle is signed with the host certificate under the host bundle
    /// identifier and empty entitlements.
    ///
    /// `prepareBundleContents` runs after conversion (so the conversion
    /// flags are known) and before signing, letting the caller write files
    /// such as LCAppInfo.plist that the signature's CodeResources must seal.
    /// Returns the main executable's conversion flags.
    @discardableResult
    func signGuestBundle(_ guest: BoxPreparedGuest, host: BoxHostSigningIdentity,
                         hostBundleIdentifier: String, vault: KeychainVault,
                         now: Date = Date(),
                         prepareBundleContents: @Sendable (Int32) throws -> Void = { _ in }) async throws -> Int32 {
        guard let material = try await localMaterial(host, vault: vault, now: now) else {
            throw BoxSigningError.localMaterialUnavailable
        }
        try Task.checkCancellation()
        let flags = SealLCConvertGuestExecutableWithInjection(guest.executableURL, true)
        guard flags >= 0 else { throw BoxSigningError.guestConversionUnsupported }
        let converted = try BoxGuestImageInspector.inspect(guest.executableURL, convertedExecutable: true)
        guard Set(converted.map(\.architecture)) == Set(guest.architectures) else {
            throw BoxSigningError.guestConversionUnsupported
        }
        try Task.checkCancellation()
        let nestedFailures = Self.convertNestedExecutables(in: guest.bundleURL)
        if !nestedFailures.isEmpty {
            // Phase 1 does not run guest extensions, so a nested bundle
            // that cannot convert does not block the main guest -- but it
            // is recorded, never silently dropped.
            BoxLog.write("nested executable conversion failed count=\(nestedFailures.count) "
                + nestedFailures.joined(separator: ","))
        }
        try Task.checkCancellation()
        let fixupFailures = Self.fixupMachOFiles(in: guest.bundleURL)
        if fixupFailures.contains(guest.executableURL.standardizedFileURL.path) {
            throw BoxSigningError.guestConversionUnsupported
        }
        if !fixupFailures.isEmpty {
            BoxLog.write("arm64e fixup failed count=\(fixupFailures.count) "
                + fixupFailures.map { URL(fileURLWithPath: $0).lastPathComponent }
                    .joined(separator: ","))
        }
        try Task.checkCancellation()
        // LCAppInfo.plist (or any caller file) must exist before signing so
        // CodeResources seals its final contents, with flags already known.
        try prepareBundleContents(flags)
        try Task.checkCancellation()

        guard let certificate = X509Certificate(data: material.certificate) else {
            BoxLog.write("guest sign failed stage=material reason=certificate-unparsable")
            throw BoxSigningError.localMaterialUnavailable
        }
        let keyData: Data
        do {
            keyData = try KeyStore(certificate: certificate, privateKey: material.privateKey).exportP12()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            BoxLog.write("guest sign failed stage=p12-export error=\(Self.describe(error))")
            throw BoxSigningError.guestSignatureInvalid
        }
        do {
            try CodeSigner.sign(appPath: guest.bundleURL.path, keyData: keyData,
                                teamID: host.teamIdentifier,
                                identifierOverride: hostBundleIdentifier,
                                entitlementProvider: { _ in "" }, progress: {})
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            BoxLog.write("guest sign failed stage=code-signer error=\(Self.describe(error))")
            throw BoxSigningError.guestSignatureInvalid
        }
        try Task.checkCancellation()

        // Kernel signature check plus the signed identity: the Guest main
        // executable must carry the host identifier and team, no entitlements.
        do {
            _ = try BoxGuestImageInspector.inspect(guest.executableURL,
                                                   verifySystemSignature: true, convertedExecutable: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            BoxLog.write("guest sign failed stage=system-signature error=\(Self.describe(error))")
            throw BoxSigningError.guestSignatureInvalid
        }
        do {
            let parser = try CodeSignKit.MachOParser(url: guest.executableURL)
            let entitlements = Self.entitlementsState(parser)
            guard parser.bundleIdentifier() == hostBundleIdentifier,
                  parser.teamID() == host.teamIdentifier,
                  entitlements.isEmpty else {
                BoxLog.write("guest sign failed stage=identity "
                    + "identifier=\(parser.bundleIdentifier() ?? "<nil>") "
                    + "expectedIdentifier=\(hostBundleIdentifier) "
                    + "team=\(parser.teamID() ?? "<nil>") "
                    + "expectedTeam=\(host.teamIdentifier) "
                    + entitlements.summary)
                throw BoxSigningError.guestSignatureInvalid
            }
            BoxLog.write("guest sign ok identifier=\(hostBundleIdentifier) "
                + "team=\(host.teamIdentifier) " + entitlements.summary)
        } catch let error as BoxSigningError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            BoxLog.write("guest sign failed stage=identity-parse error=\(Self.describe(error))")
            throw BoxSigningError.guestSignatureInvalid
        }
        return flags
    }

    /// Underlying error in one log-safe line: dynamic type plus the
    /// localized description (BoxLog redacts paths/emails and truncates).
    private static func describe(_ error: Error) -> String {
        "\(type(of: error)): \(error.localizedDescription)"
    }

    /// Whether the signed Guest carries no entitlements, with a log summary.
    ///
    /// The Guest is signed with an empty entitlement provider, so
    /// CodeSignKit writes no entitlements slot at all (MachOSigner only
    /// emits slot 5/7 for non-empty XML) and `parser.entitlements()`
    /// throws `missingSignature` for the absent slot. That absence IS the
    /// empty state, not a parse failure -- treating it as invalid made
    /// every Guest fail SEAL-BOX-504 in 1.1.8. A present-but-unparsable
    /// blob still fails closed.
    private static func entitlementsState(
        _ parser: CodeSignKit.MachOParser
    ) -> (isEmpty: Bool, summary: String) {
        let entitlements: String
        do {
            entitlements = try parser.entitlements()
        } catch CodeSignKit.MachOParserError.missingSignature {
            return (true, "entitlements=none(no-slot)")
        } catch {
            return (false, "entitlements=unparsable error=\(describe(error))")
        }
        let trimmed = entitlements.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (true, "entitlements=empty-blob") }
        guard let data = trimmed.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any] else {
            return (false, "entitlements=unparsable bytes=\(trimmed.utf8.count)")
        }
        if dictionary.isEmpty { return (true, "entitlements=empty-dict") }
        // Key names only; values can carry team/group identifiers.
        let keys = dictionary.keys.sorted().joined(separator: ",")
        return (false, "entitlements=nonempty keys=\(keys)")
    }

    /// Convert appex/xpc main executables without TweakLoader injection.
    /// Phase 1 does not run Guest extensions, so a nested bundle that cannot
    /// be converted does not fail the whole preparation; it simply will not
    /// load. Returns the names that failed so the caller can record them.
    private static func convertNestedExecutables(in bundleURL: URL) -> [String] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let enumerator = fm.enumerator(at: bundleURL, includingPropertiesForKeys: keys,
                                             options: [], errorHandler: { _, _ in true }) else {
            return ["<enumeration failed>"]
        }
        var failures: [String] = []
        for case let url as URL in enumerator {
            if Task.isCancelled { return failures }
            guard ["appex", "xpc"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink == false else { continue }
            guard let executable = nestedExecutable(in: url) else {
                failures.append(url.lastPathComponent)
                continue
            }
            if SealLCConvertGuestExecutableWithInjection(executable, false) < 0 {
                failures.append(url.lastPathComponent)
            }
        }
        return failures
    }

    private static func nestedExecutable(in bundleURL: URL) -> URL? {
        let infoURL = bundleURL.appendingPathComponent("Info.plist")
        guard let values = try? infoURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= 1024 * 1024,
              let info = try? PropertyListSerialization.propertyList(
                from: Data(contentsOf: infoURL), options: [], format: nil) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String,
              !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        let executable = bundleURL.appendingPathComponent(name)
        guard let executableValues = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              executableValues.isRegularFile == true, executableValues.isSymbolicLink == false else { return nil }
        return executable
    }

    /// ARM64e slice fixup for every Mach-O file in the bundle. Only the
    /// 4-byte magic is read to classify a file; large binaries are never
    /// loaded whole. Returns standardized paths whose fixup failed; the
    /// caller fails preparation when the main executable is among them.
    private static func fixupMachOFiles(in bundleURL: URL) -> [String] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = fm.enumerator(at: bundleURL, includingPropertiesForKeys: keys,
                                             options: [], errorHandler: { _, _ in true }) else {
            return [bundleURL.standardizedFileURL.path]
        }
        var failures: [String] = []
        // MH_MAGIC_64 / MH_CIGAM_64 and FAT_MAGIC / FAT_CIGAM (+64-bit fat),
        // as stored byte order.
        let magics: Set<[UInt8]> = [
            [0xcf, 0xfa, 0xed, 0xfe], [0xfe, 0xed, 0xfa, 0xcf],
            [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
            [0xca, 0xfe, 0xba, 0xbf], [0xbf, 0xba, 0xfe, 0xca]
        ]
        for case let url as URL in enumerator {
            if Task.isCancelled { return failures }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let head = try? handle.read(upToCount: 4)
            try? handle.close()
            guard let head, head.count == 4, magics.contains([UInt8](head)) else { continue }
            if !SealLCFixupARM64eSlice(url) {
                failures.append(url.standardizedFileURL.path)
            }
        }
        return failures
    }

    /// Verify a resident prepared Guest before reuse: kernel signature,
    /// signed identity (host identifier + team, empty entitlements) and
    /// converted-image structure must all still hold. Any doubt returns
    /// false and the caller re-prepares from the original IPA.
    static func verifyPreparedGuest(executableURL: URL, host: BoxHostSigningIdentity,
                                    hostBundleIdentifier: String) -> Bool {
        do {
            _ = try BoxGuestImageInspector.inspect(executableURL,
                                                  verifySystemSignature: true,
                                                  convertedExecutable: true)
            let parser = try CodeSignKit.MachOParser(url: executableURL)
            let entitlements = entitlementsState(parser)
            let valid = parser.bundleIdentifier() == hostBundleIdentifier
                && parser.teamID() == host.teamIdentifier
                && entitlements.isEmpty
            if !valid {
                BoxLog.write("prepared guest reuse rejected "
                    + "identifier=\(parser.bundleIdentifier() ?? "<nil>") "
                    + "team=\(parser.teamID() ?? "<nil>") "
                    + entitlements.summary)
            }
            return valid
        } catch {
            BoxLog.write("prepared guest reuse rejected error=\(describe(error))")
            return false
        }
    }

    /// Expected guest keychain groups for a team, suffixes 1...127.
    static func expectedGuestKeychainGroups(teamIdentifier: String) -> Set<String> {
        Set((1...127).map { "\(teamIdentifier).com.mjorb.seal.box.shared.\($0)" })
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
        let signedGroups = Set((access.keychainAccessGroups ?? []) + [signedAppID])
        let coverage = expectedGuestKeychainGroups(teamIdentifier: target.teamIdentifier)
            .intersection(signedGroups).count
        if coverage < 127 {
            BoxLog.write("host signed identity carries \(coverage)/127 guest keychain groups; "
                + "guest keychain isolation may be degraded until Seal is re-signed")
        }
        return BoxHostSigningIdentity(teamIdentifier: target.teamIdentifier,
                                      certificateSHA256: target.signerCertificateSHA256.lowercased(),
                                      expiresAt: min(target.profileExpirationDate, certificateExpiry),
                                      usesDistributionCertificate: distribution,
                                      certificateSerialNumber: target.signerSerialNumber,
                                      protectedKeychainGroups: signedGroups,
                                      guestKeychainGroupCoverage: coverage)
    }
}
