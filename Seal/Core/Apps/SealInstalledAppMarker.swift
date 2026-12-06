import Foundation
import UniformTypeIdentifiers

enum SealInstalledAppMarker {
    enum SigningSource: String, Codable, CaseIterable, Equatable, Sendable {
        case appleID = "apple-id"
        case importedCertificate = "imported-certificate"
    }

    static let version = 2
    static let legacyTypeIdentifier = "com.mjorb.seal.installed-app"
    private static let typePrefix = "com.mjorb.seal.installed."

    static let artifactPrefix = "com.mjorb.seal.ota-artifact."
    static let certificateSerialTag = "com.mjorb.seal.signing-certificate"
    static let signingTimeTag = "com.mjorb.seal.signing-time"
    static let signingTeamTag = "com.mjorb.seal.signing-team"
    static let profileUUIDTag = "com.mjorb.seal.profile-uuid"
    static let profileExpirationTag = "com.mjorb.seal.profile-expiration"

    struct InstalledProfile: Equatable, Sendable {
        let uuid: String
        let expirationDate: Date
    }

    struct Evidence: Equatable, Sendable {
        let source: SigningSource
        let serial: String?
        let signedAt: Date?
        let team: String?
        var installedProfile: InstalledProfile? = nil
    }

    static func artifactIdentifier(in info: [String: Any]) -> String? {
        let declarations = info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        return declarations.compactMap { $0["UTTypeIdentifier"] as? String }.first(where: isArtifactIdentifier)
    }

    static func isArtifactIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(artifactPrefix)
            && UUID(uuidString: String(identifier.dropFirst(artifactPrefix.count))) != nil
    }

    static func isArtifactDeclared(_ identifier: String) -> Bool {
        isArtifactIdentifier(identifier) && UTType(identifier)?.isDeclared == true
    }

    static func typeIdentifier(for bundleIdentifier: String) -> String {
        typePrefix + bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func signingSourceIdentifier(_ source: SigningSource, bundleIdentifier: String) -> String {
        "com.mjorb.seal.signing.\(source.rawValue)." + bundleIdentifier.lowercased()
    }

    static func declaredSigningSource(for bundleIdentifier: String) -> SigningSource? {
        evidence(for: bundleIdentifier)?.source
    }

    static func evidence(for bundleIdentifier: String, info: [String: Any]? = nil) -> Evidence? {
        let declarations = info?["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        let candidates = SigningSource.allCases.compactMap { source -> Evidence? in
            let identifier = signingSourceIdentifier(source, bundleIdentifier: bundleIdentifier)
            let declaration = declarations.first { $0["UTTypeIdentifier"] as? String == identifier }
            let type = UTType(identifier)
            guard declaration != nil || type?.isDeclared == true else { return nil }
            let tags = declaration?["UTTypeTagSpecification"] as? [String: [String]]
            func value(_ name: String) -> String? {
                let options = tags?[name] ?? type?.tags[UTTagClass(rawValue: name)] ?? []
                return options.count == 1 ? options.first : nil
            }
            let date = value(signingTimeTag).flatMap(Double.init).flatMap { seconds -> Date? in
                guard seconds.isFinite, seconds > 0, seconds < Date().timeIntervalSince1970 + 86_400 else { return nil }
                return Date(timeIntervalSince1970: seconds)
            }
            var evidence = Evidence(source: source, serial: value(certificateSerialTag), signedAt: date, team: value(signingTeamTag))
            // Certificate installs replace the signed bundle when the profile changes.
            // Apple ID profile-only renewals can leave the original bundle's metadata stale.
            if source == .importedCertificate, let date, let uuid = value(profileUUIDTag),
               UUID(uuidString: uuid) != nil,
               let seconds = value(profileExpirationTag).flatMap(Double.init),
               seconds.isFinite, seconds > date.timeIntervalSince1970,
               seconds <= Date.distantFuture.timeIntervalSince1970 {
                evidence.installedProfile = InstalledProfile(uuid: uuid, expirationDate: Date(timeIntervalSince1970: seconds))
            }
            return evidence
        }
        if declarations.isEmpty { return candidates.count == 1 ? candidates.first : nil }
        let fromCurrentBundle = candidates.filter { evidence in
            declarations.contains { $0["UTTypeIdentifier"] as? String == signingSourceIdentifier(evidence.source, bundleIdentifier: bundleIdentifier) }
        }
        if !fromCurrentBundle.isEmpty { return fromCurrentBundle.count == 1 ? fromCurrentBundle.first : nil }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func markerVersion(in infoDictionary: [String: Any], for bundleIdentifier: String) -> Int? {
        let identifier = typeIdentifier(for: bundleIdentifier)
        let declarations = infoDictionary["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        return declarations.contains { declaration in
            let type = declaration["UTTypeIdentifier"] as? String
            if type == identifier { return true }
            guard type == legacyTypeIdentifier,
                  let tags = declaration["UTTypeTagSpecification"] as? [String: Any] else { return false }
            let bundleIDs = tags["com.mjorb.seal.bundle-id"] as? [String] ?? []
            return bundleIDs.contains { $0.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }
        }
            ? version
            : nil
    }

    static func isDeclared(for bundleIdentifier: String) -> Bool {
        let normalized = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.isEmpty == false,
              let type = UTType(typeIdentifier(for: normalized)) else {
            return false
        }
        if type.isDeclared || declaredSigningSource(for: normalized) != nil { return true }
        // Earlier packages used a shared UTI with the installed bundle ID as a tag.
        // Require a declaration for this exact tag rather than trusting the shared UTI alone.
        let tagClass = UTTagClass(rawValue: "com.mjorb.seal.bundle-id")
        return [normalized, normalized.lowercased()].contains { tag in
            UTType.types(tag: tag, tagClass: tagClass, conformingTo: nil).contains {
                $0.identifier == legacyTypeIdentifier && $0.isDeclared
            }
        }
    }
}
