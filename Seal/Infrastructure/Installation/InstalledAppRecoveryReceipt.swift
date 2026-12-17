import Foundation
import ImageIO
import Security
import UniformTypeIdentifiers

/// Small, device-local recovery data for a verified certificate installation. No IPA or key material is stored here.
struct InstalledAppRecoveryReceipt: Codable, Equatable, Sendable {
    let bundleIdentifier: String
    let originalBundleIdentifier: String
    let name: String
    let version: String
    let build: String
    let team: String
    let serial: String
    let signedAt: Date
    let installedAt: Date
    let size: Int64
    let profileUUID: String?
    let profileName: String?
    let profileCreationDate: Date?
    let profileExpirationDate: Date?
    let certificateName: String?
    let icon: Data?
    var source: SealInstalledAppMarker.SigningSource? = nil

    func matches(
        _ installed: DeviceInstalledApplicationSummary,
        team verifiedTeam: String?,
        signer: InstalledCertificateEvidence? = nil
    ) -> Bool {
        if let signer, normalizedSerial(signer.serial) != normalizedSerial(serial) { return false }
        let matchesSignedProfile = profileUUID.map { savedUUID in
            signer?.binding.profileUUID?.caseInsensitiveCompare(savedUUID) == .orderedSame
        } == true
        let marker = installed.signingEvidence
        let sourceMatches = marker.map { $0.source == (source ?? .importedCertificate) } ?? true
        let serialMatches = marker?.serial.map { normalizedSerial($0) == normalizedSerial(serial) }
        let timeMatches = marker?.signedAt.map { abs($0.timeIntervalSince(signedAt)) < 1 }
        let exactInstallation = sourceMatches && serialMatches == true && timeMatches == true
        let versionMatches = (!installed.shortVersion.isEmpty && installed.shortVersion == version
            && !installed.buildNumber.isEmpty && installed.buildNumber == build)
        let versionsDoNotConflict = (installed.shortVersion.isEmpty || installed.shortVersion == version)
            && (installed.buildNumber.isEmpty || installed.buildNumber == build)
        let teamMatches = verifiedTeam?.caseInsensitiveCompare(team) == .orderedSame
            || (verifiedTeam == nil && exactInstallation)
        return bundleIdentifier.caseInsensitiveCompare(installed.bundleIdentifier) == .orderedSame
            && (versionMatches || (exactInstallation && versionsDoNotConflict))
            && teamMatches && sourceMatches && serialMatches != false && timeMatches != false
            && (marker != nil || installed.sealManagedMarkerVersion != nil || matchesSignedProfile)
    }

    private func normalizedSerial(_ value: String) -> String {
        SigningCertificateSelectionPolicy.normalizedSerialNumber(value)
    }

    func restoring(_ record: inout AppRecord) {
        if record.name.isEmpty || record.name.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
            record.name = name
        }
        record.signingTeamID = team
        record.certificateSerialNumber = serial
        if source == .appleID {
            record.capabilityValidationStatus = "已按 Apple App ID 与描述文件校验"
        } else {
            record.accountID = nil
            record.capabilityValidationStatus = "使用导入的描述文件"
        }
        record.lastSignedAt = record.lastSignedAt ?? signedAt
        record.lastInstalledAt = record.lastInstalledAt ?? installedAt
        let profileMatches = record.provisioningProfileUUID.map { $0.caseInsensitiveCompare(profileUUID ?? "") == .orderedSame }
        if profileMatches != false {
            record.provisioningProfileUUID = record.provisioningProfileUUID ?? profileUUID
            record.provisioningProfileName = record.provisioningProfileName ?? profileName
            record.provisioningProfileCreationDate = record.provisioningProfileCreationDate ?? profileCreationDate
            record.provisioningProfileExpirationDate = record.provisioningProfileExpirationDate ?? profileExpirationDate
            record.expiryDate = record.expiryDate ?? profileExpirationDate
        }
    }

    static func preserveInstalled(_ record: AppRecord, fileStore: AppFileStore) async {
        #if targetEnvironment(simulator)
        return
        #else
        guard !record.isSeal, record.state == .installed, record.pendingSignedSnapshot == nil,
              record.usesImportedSigningCertificate || record.accountID != nil,
              let bundle = record.mappedBundleIdentifier, let team = record.effectiveSigningTeamID,
              let serial = record.certificateSerialNumber, !serial.isEmpty,
              let signedAt = record.lastSignedAt, let installedAt = record.lastInstalledAt,
              signedAt <= installedAt, !record.version.isEmpty, !record.buildNumber.isEmpty else { return }

        var originalIcon: Data?
        for path in AppIconDataResolver.iconRelativePaths(for: record) {
            if let data = try? await fileStore.read(relativePath: path) {
                originalIcon = data
                break
            }
        }
        let sourceIcon = originalIcon
        await Task.detached(priority: .utility) {
            let previous = read(for: bundle)
            let sameInstallation = previous?.installedAt == installedAt
                && previous?.serial == serial && previous?.team == team
            let icon = sourceIcon.flatMap(thumbnail) ?? (sameInstallation ? previous?.icon : nil)
            let certificates = (try? ImportedSigningCertificate.loadAll()) ?? []
            let certificateName = ImportedSigningCertificate.matching(record, in: certificates).map {
                $0.displayName(in: certificates)
            } ?? (sameInstallation ? previous?.certificateName : nil)
            let receipt = Self(
                bundleIdentifier: bundle, originalBundleIdentifier: record.originalBundleIdentifier,
                name: record.name, version: record.version, build: record.buildNumber,
                team: team, serial: serial, signedAt: signedAt, installedAt: installedAt,
                size: record.size, profileUUID: record.provisioningProfileUUID,
                profileName: record.provisioningProfileName, profileCreationDate: record.provisioningProfileCreationDate,
                profileExpirationDate: record.provisioningProfileExpirationDate,
                certificateName: certificateName, icon: icon,
                source: record.usesImportedSigningCertificate ? .importedCertificate : .appleID
            )
            if let previous, previous.installedAt > receipt.installedAt { return }
            if receipt != previous { receipt.save() }
        }.value
        #endif
    }

    static func read(for bundleIdentifier: String) -> Self? {
        #if targetEnvironment(simulator)
        return nil
        #else
        var query = query(for: bundleIdentifier)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
        #endif
    }

    private func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(self) else { return }
        let query = Self.query(for: bundleIdentifier)
        let values = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, values as CFDictionary) == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            if SecItemAdd(insert as CFDictionary, nil) == errSecDuplicateItem {
                SecItemUpdate(query as CFDictionary, values as CFDictionary)
            }
        }
    }

    private static func query(for bundleIdentifier: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mjorb.seal.installed-certificate-recovery",
            kSecAttrAccount as String: InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(bundleIdentifier)
        ]
    }

    private static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 96
              ] as CFDictionary),
              image.width == image.height, image.width >= 16 else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
