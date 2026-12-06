import Foundation
import Security
import CryptoKit

struct ProvisioningProfileReader: Sendable {
    enum DistributionKind: Sendable {
        case enterprise
        case registeredDevices
        case distribution

        var title: String {
            switch self {
            case .enterprise: "企业分发证书（全设备）"
            case .registeredDevices: "分发证书（限设备）"
            case .distribution: "分发证书"
            }
        }
    }

    static let runningSealDistribution: DistributionKind? = {
        let url = Bundle.main.bundleURL.appending(path: "embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? ProvisioningProfileReader().distributionKind(from: data)
    }()

    func distributionKind(from data: Data) throws -> DistributionKind? {
        let profile = try plistDictionary(from: data)
        if (profile["ProvisionsAllDevices"] as? Bool) == true { return .enterprise }
        guard profile["ExpirationDate"] is Date,
              let entitlements = profile["Entitlements"] as? [String: Any],
              (entitlements["get-task-allow"] as? Bool) == false,
              let certificates = profile["DeveloperCertificates"] as? [Data],
              certificates.contains(where: Self.isDistributionCertificate) else { return nil }
        if let devices = profile["ProvisionedDevices"] as? [String], !devices.isEmpty {
            return .registeredDevices
        }
        return .distribution
    }

    private static func isDistributionCertificate(_ data: Data) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, data as CFData),
              let name = SecCertificateCopySubjectSummary(certificate) as String? else { return false }
        return name.hasPrefix("iPhone Distribution:") || name.hasPrefix("Apple Distribution:")
    }

    struct Summary: Sendable, Equatable {
        let expirationDate: Date?
        let teamIdentifier: String?
        let applicationIdentifier: String?
    }

    struct DeveloperCertificateIdentity: Sendable, Equatable {
        let serialNumber: String
        let sha256Fingerprint: String
    }

    struct Details: Sendable, Equatable {
        let uuid: String?
        let name: String?
        let creationDate: Date?
        let expirationDate: Date?
        let teamIdentifier: String?
        let applicationIdentifier: String?
        let bundleIdentifier: String?
        let deviceIdentifiers: [String]
        let provisionsAllDevices: Bool
        let developerCertificates: [DeveloperCertificateIdentity]
        let entitlements: [String: ProvisioningEntitlementValue]

        var certificateSerialNumbers: [String] {
            developerCertificates.map(\.serialNumber)
        }

        var entitlementKeys: [String] {
            entitlements.keys.sorted()
        }
    }

    func summary(from data: Data) throws -> Summary {
        let details = try details(from: data)
        return Summary(
            expirationDate: details.expirationDate,
            teamIdentifier: details.teamIdentifier,
            applicationIdentifier: details.applicationIdentifier
        )
    }

    func details(from data: Data) throws -> Details {
        details(in: try plistDictionary(from: data))
    }

    func details(from data: Data, matchingProfileUUIDs: Set<String>) throws -> Details? {
        let dictionary = try plistDictionary(from: data)
        guard let uuid = dictionary["UUID"] as? String,
              matchingProfileUUIDs.contains(uuid.lowercased()) else { return nil }
        return details(in: dictionary)
    }

    private func details(in dictionary: [String: Any]) -> Details {
        let teamIdentifier = (dictionary["TeamIdentifier"] as? [String])?.first
            ?? (dictionary["ApplicationIdentifierPrefix"] as? [String])?.first
        let entitlements = dictionary["Entitlements"] as? [String: Any] ?? [:]
        let applicationIdentifier = entitlements["application-identifier"] as? String
        let appIDPrefixes = (dictionary["ApplicationIdentifierPrefix"] as? [String] ?? [])
            + [teamIdentifier].compactMap { $0 }
        let bundleIdentifier = Self.bundleIdentifier(
            applicationIdentifier: applicationIdentifier,
            prefixes: appIDPrefixes
        )
        let certificateData = dictionary["DeveloperCertificates"] as? [Data] ?? []

        return Details(
            uuid: dictionary["UUID"] as? String,
            name: dictionary["Name"] as? String,
            creationDate: dictionary["CreationDate"] as? Date,
            expirationDate: dictionary["ExpirationDate"] as? Date,
            teamIdentifier: teamIdentifier,
            applicationIdentifier: applicationIdentifier,
            bundleIdentifier: bundleIdentifier,
            deviceIdentifiers: (dictionary["ProvisionedDevices"] as? [String]) ?? [],
            provisionsAllDevices: dictionary["ProvisionsAllDevices"] as? Bool == true,
            developerCertificates: certificateData.compactMap(Self.certificateIdentity),
            entitlements: entitlements.reduce(into: [:]) { result, item in
                if let value = ProvisioningEntitlementValue.make(from: item.value) {
                    result[item.key] = value
                }
            }
        )
    }

    func binding(from data: Data) throws -> ProvisioningProfileBinding {
        let details = try details(from: data)
        guard let expirationDate = details.expirationDate else {
            throw ImportFailure(
                title: "描述文件校验失败",
                reason: "描述文件没有 ExpirationDate。",
                recovery: "重新获取描述文件",
                code: "SEAL-PROFILE-315"
            )
        }
        guard let teamIdentifier = details.teamIdentifier,
              teamIdentifier.isEmpty == false else {
            throw ImportFailure(
                title: "描述文件校验失败",
                reason: "描述文件没有 TeamIdentifier / ApplicationIdentifierPrefix。",
                recovery: "重新获取描述文件",
                code: "SEAL-PROFILE-317"
            )
        }
        guard let bundleIdentifier = details.bundleIdentifier,
              bundleIdentifier.isEmpty == false else {
            throw ImportFailure(
                title: "描述文件校验失败",
                reason: "描述文件没有有效的 application-identifier / Bundle ID。",
                recovery: "重新获取描述文件",
                code: "SEAL-PROFILE-316"
            )
        }
        return ProvisioningProfileBinding(
            bundleIdentifier: bundleIdentifier,
            profileUUID: details.uuid,
            profileName: details.name,
            teamIdentifier: teamIdentifier,
            creationDate: details.creationDate,
            expirationDate: expirationDate,
            certificateSerialNumbers: details.certificateSerialNumbers,
            deviceIdentifiers: details.deviceIdentifiers,
            entitlements: details.entitlements
        )
    }

    func expirationDate(from data: Data) throws -> Date? {
        try summary(from: data).expirationDate
    }

    private func plistDictionary(from data: Data) throws -> [String: Any] {
        guard let dictionary = try SealEmbeddedProfile.propertyList(from: data) else {
            throw Self.invalidProfile
        }
        return dictionary
    }

    private static func bundleIdentifier(
        applicationIdentifier: String?,
        prefixes: [String]
    ) -> String? {
        guard let applicationIdentifier else { return nil }
        let matchingPrefix = prefixes
            .map { $0 + "." }
            .filter { applicationIdentifier.hasPrefix($0) }
            .max { $0.count < $1.count }
        guard let matchingPrefix else { return applicationIdentifier }
        return String(applicationIdentifier.dropFirst(matchingPrefix.count))
    }

    private static func certificateSerialNumber(_ data: Data) -> String? {
        guard let certificate = SecCertificateCreateWithData(nil, data as CFData),
              let serialData = SecCertificateCopySerialNumberData(certificate, nil) else {
            return nil
        }
        let serial = serialData as Data
        return serial.map { String(format: "%02X", $0) }.joined()
    }

    private static func certificateIdentity(_ data: Data) -> DeveloperCertificateIdentity? {
        guard let serialNumber = certificateSerialNumber(data) else { return nil }
        return developerCertificateIdentity(der: data, serialNumber: serialNumber)
    }

    static func developerCertificateIdentity(
        der data: Data,
        serialNumber: String
    ) -> DeveloperCertificateIdentity {
        let fingerprint = SHA256.hash(data: data)
            .map { String(format: "%02X", $0) }
            .joined()
        return DeveloperCertificateIdentity(
            serialNumber: serialNumber,
            sha256Fingerprint: fingerprint
        )
    }

    private static let invalidProfile = ImportFailure(
        title: "描述文件校验失败",
        reason: "无法解析 embedded.mobileprovision。",
        recovery: "重新获取描述文件",
        code: "SEAL-PROFILE-309"
    )
}
