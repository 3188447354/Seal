import Foundation

struct ProvisioningProfileBinding: Codable, Equatable, Sendable {
    let bundleIdentifier: String
    let profileUUID: String?
    let profileName: String?
    let teamIdentifier: String
    let creationDate: Date?
    let expirationDate: Date
    let certificateSerialNumbers: [String]
    let deviceIdentifiers: [String]
    let entitlements: [String: ProvisioningEntitlementValue]

    var entitlementKeys: [String] {
        entitlements.keys.sorted()
    }

    func validated(
        expectedTeamID: String,
        expectedBundleID: String,
        expectedCertificateSerialNumber: String,
        expectedDeviceIdentifier: String,
        now: Date = Date(),
        requestedAfter: Date? = nil,
        minimumRemainingLifetime: TimeInterval? = nil,
        minimumValidityDuration: TimeInterval? = nil
    ) throws -> ProvisioningProfileBinding {
        guard teamIdentifier.caseInsensitiveCompare(expectedTeamID) == .orderedSame else {
            throw Self.failure(
                reason: "描述文件 Team 与当前签名 Team 不一致。",
                code: "SEAL-PROFILE-310"
            )
        }
        guard bundleIdentifier.caseInsensitiveCompare(expectedBundleID) == .orderedSame else {
            throw Self.failure(
                reason: "描述文件 Bundle ID 与当前签名目标不一致。",
                code: "SEAL-PROFILE-311"
            )
        }
        guard expirationDate > now else {
            throw Self.failure(
                reason: "Apple 返回的描述文件已经过期。",
                code: "SEAL-PROFILE-312"
            )
        }
        if let requestedAfter {
            try validateFreshness(
                now: now,
                requestedAfter: requestedAfter,
                minimumRemainingLifetime: minimumRemainingLifetime,
                minimumValidityDuration: minimumValidityDuration
            )
        }
        let normalizedExpectedSerial = Self.normalizedSerial(expectedCertificateSerialNumber)
        let normalizedSerials = Set(certificateSerialNumbers.map(Self.normalizedSerial))
        guard normalizedSerials.contains(normalizedExpectedSerial) else {
            throw Self.failure(
                reason: "描述文件不包含当前签名证书。",
                code: "SEAL-PROFILE-313"
            )
        }
        guard deviceIdentifiers.contains(where: {
            $0.caseInsensitiveCompare(expectedDeviceIdentifier) == .orderedSame
        }) else {
            throw Self.failure(
                reason: "描述文件不包含当前设备。",
                code: "SEAL-PROFILE-314"
            )
        }
        return self
    }

    func validateFreshness(
        now: Date = Date(),
        requestedAfter: Date,
        minimumRemainingLifetime: TimeInterval? = nil,
        minimumValidityDuration: TimeInterval? = nil
    ) throws {
        guard let creationDate else {
            throw Self.failure(
                reason: "Apple 返回的描述文件缺少生成时间信息，无法确认它是本轮新生成的。",
                code: "SEAL-PROFILE-315"
            )
        }
        guard creationDate >= requestedAfter else {
            throw Self.failure(
                reason: "Apple 返回的是本轮请求之前生成的旧描述文件。",
                code: "SEAL-PROFILE-315a"
            )
        }
        guard expirationDate > now else {
            throw Self.failure(
                reason: "Apple 返回的描述文件已经过期。",
                code: "SEAL-PROFILE-312"
            )
        }
        if let minimumRemainingLifetime,
           expirationDate.timeIntervalSince(now) < minimumRemainingLifetime {
            throw Self.failure(
                reason: "Apple 返回的描述文件剩余有效期不足要求。",
                code: "SEAL-PROFILE-316"
            )
        }
        if let minimumValidityDuration,
           expirationDate.timeIntervalSince(creationDate) < minimumValidityDuration {
            throw Self.failure(
                reason: "Apple 返回的描述文件有效期不足要求。",
                code: "SEAL-PROFILE-316"
            )
        }
    }

    static func validateEntitlements(
        requested: [String: ProvisioningEntitlementValue],
        profile: [String: ProvisioningEntitlementValue],
        bundleIdentifier: String
    ) throws {
        // An empty App Groups array contains no requested group. Apple may omit
        // the entitlement entirely in that case; nonempty arrays stay enforced.
        let requested = requested.filter { key, value in
            !(key == "com.apple.security.application-groups" && value == .array([]))
        }
        let valuesManagedBySigner: Set<String> = [
            "com.apple.developer.team-identifier",
            "application-identifier",
            "keychain-access-groups",
            "get-task-allow"
        ]
        let missing = Set(requested.keys)
            .subtracting(profile.keys)
            .subtracting(valuesManagedBySigner)
            .sorted()
        guard missing.isEmpty else {
            throw Self.failure(
                title: "权限缺失",
                reason: "描述文件未授权 \(bundleIdentifier) 请求的权限：\(missing.joined(separator: "、"))。",
                code: "SEAL-ENTITLEMENT-401"
            )
        }

        let mismatched = requested.keys.sorted().filter { key in
            guard valuesManagedBySigner.contains(key) == false,
                  let requestedValue = requested[key],
                  let profileValue = profile[key] else {
                return false
            }
            return profileValue.permits(requestedValue) == false
        }
        guard mismatched.isEmpty else {
            throw Self.failure(
                title: "权限不一致",
                reason: "描述文件中的权限值与 \(bundleIdentifier) 请求不一致：\(mismatched.joined(separator: "、"))。",
                code: "SEAL-ENTITLEMENT-402"
            )
        }
    }

    static func validateEntitlements(
        requestedKeys: Set<String>,
        profileKeys: Set<String>,
        bundleIdentifier: String
    ) throws {
        let requested = Dictionary(uniqueKeysWithValues: requestedKeys.map {
            ($0, ProvisioningEntitlementValue.bool(true))
        })
        let profile = Dictionary(uniqueKeysWithValues: profileKeys.map {
            ($0, ProvisioningEntitlementValue.bool(true))
        })
        try validateEntitlements(
            requested: requested,
            profile: profile,
            bundleIdentifier: bundleIdentifier
        )
    }

    private static func normalizedSerial(_ value: String) -> String {
        SigningCertificateSelectionPolicy.normalizedSerialNumber(value)
    }

    private static func failure(title: String = "描述文件校验失败", reason: String, code: String) -> ImportFailure {
        ImportFailure(
            title: title,
            reason: reason,
            recovery: "重新签名一次（Seal 会自动拉取新的描述文件）；仍失败时先到「我的」→「签名证书」确认账号和证书状态，再\(ImportFailure.sendLogToAuthor)",
            code: code
        )
    }
}
