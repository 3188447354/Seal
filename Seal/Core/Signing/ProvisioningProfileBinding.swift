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

    private static let profileRequestClockTolerance: TimeInterval = 10 * 60

    private static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    static func downloadBoundary(_ start: Date) -> Date {
        wholeSecond(start).addingTimeInterval(-profileRequestClockTolerance)
    }

    // Use this response's portal clock only. A blanket ten-minute window would also
    // admit profiles from earlier, uncommitted rounds. CMS dates have second precision.
    static func renewalRequestBoundary(
        _ start: Date, portalDate: Date? = nil, receivedAt: Date = Date()
    ) -> Date {
        let local = wholeSecond(start)
        let elapsed = receivedAt.timeIntervalSince(start)
        guard let portalDate, elapsed >= 0, elapsed <= 30,
              abs(portalDate.timeIntervalSince(receivedAt)) <= profileRequestClockTolerance
        else { return local }
        // CreationDate and creationTimestamp have whole-second precision. Use the
        // same clock for both. Network latency must never turn into a replay window.
        let serverSecond = wholeSecond(portalDate)
        let crossedSecond = wholeSecond(receivedAt) > local
        return crossedSecond ? serverSecond.addingTimeInterval(-1) : serverSecond
    }

    // Only remember identities, never the profile bytes. This also covers a previous
    // round that fetched a profile but failed before committing it to the app record.
    struct RecentResponses {
        private struct Key: Hashable {
            let team: String
            let bundle: String
            let uuid: String
        }
        private var seen: [Key: ContinuousClock.Instant] = [:]

        mutating func record(_ binding: ProvisioningProfileBinding, at now: ContinuousClock.Instant = .now) throws {
            guard let uuid = binding.profileUUID, !uuid.isEmpty else {
                throw ImportFailure(
                    title: "描述文件校验失败", reason: "无法确认描述文件标识。",
                    recovery: "请稍后重试。", code: "SEAL-PROFILE-315"
                )
            }
            let key = Key(team: binding.teamIdentifier.lowercased(), bundle: binding.bundleIdentifier.lowercased(),
                          uuid: uuid.lowercased())
            seen = seen.filter { $0.value > now }
            guard seen[key] == nil else {
                throw ImportFailure(
                    title: "描述文件未更新", reason: "本次获取的描述文件与上次相同。",
                    recovery: "请稍后重试续签。", code: "SEAL-PROFILE-315a"
                )
            }
            seen[key] = now.advanced(by: .seconds(ProvisioningProfileBinding.profileRequestClockTolerance))
        }
    }

    static func canReapply(after failure: ImportFailure) -> Bool {
        ["SEAL-PROFILE-315", "SEAL-PROFILE-315a", "SEAL-PROFILE-316"].contains(failure.code)
    }

    // A certificate lookup can also report 316. Mark only the second rejected
    // profile response so prefetch never suppresses an unrelated recovery path.
    static func exhaustedRenewalFailure(_ failure: ImportFailure) -> ImportFailure {
        ImportFailure(
            title: failure.title, reason: failure.reason, recovery: failure.recovery, code: failure.code,
            condition: .provisioningProfileIncomplete, action: .retry, retryDisposition: .manual,
            operation: .renew, origin: .provisioning, diagnosticID: failure.diagnosticID
        )
    }

    static func hasExhaustedRenewalRetry(_ failure: ImportFailure) -> Bool {
        failure.origin == .provisioning && failure.condition == .provisioningProfileIncomplete
            && failure.operation == .renew && canReapply(after: failure)
    }

    struct PreviousProfile: Sendable {
        let uuid: String?
        let creationDate: Date?
        let expirationDate: Date?
    }

    func validateAdvance(over previous: PreviousProfile, requiresExpirationExtension: Bool) throws {
        if let uuid = previous.uuid, uuid.caseInsensitiveCompare(profileUUID ?? "") == .orderedSame {
            throw ImportFailure(
                title: "Apple 没有更新描述文件",
                reason: "Apple 返回了和上一份相同的描述文件 UUID，当前安装未变更。",
                recovery: "稍后重试签名或续签",
                code: "SEAL-PROFILE-315a"
            )
        }
        if let previousCreationDate = previous.creationDate {
            guard let creationDate, creationDate > previousCreationDate else {
                throw ImportFailure(
                    title: "Apple 没有更新描述文件",
                    reason: "Apple 返回的描述文件生成时间没有晚于 Seal 记录的上一份，已停止续签，没有安装旧文件。",
                    recovery: "稍后重新续签；如果持续出现，请导出日志",
                    code: "SEAL-PROFILE-315a"
                )
            }
        }
        if requiresExpirationExtension, let previousExpiration = previous.expirationDate,
           expirationDate <= previousExpiration {
            throw ImportFailure(
                title: "描述文件有效期未延长",
                reason: "Apple 返回的到期时间没有比当前描述文件更晚，当前安装未变更。",
                recovery: "稍后重试续签；如果持续出现，请导出日志",
                code: "SEAL-PROFILE-315a"
            )
        }
    }

    func validateRenewalResponse(
        requestStartedAt: Date, portalDate: Date?, previous: [PreviousProfile], now: Date = Date()
    ) throws {
        let boundary = Self.renewalRequestBoundary(requestStartedAt, portalDate: portalDate, receivedAt: now)
        try validateFreshness(now: now, requestedAfter: boundary)
        for baseline in previous {
            try validateAdvance(over: baseline, requiresExpirationExtension: true)
        }
    }

    func validateFreshness(
        now: Date = Date(),
        requestedAfter: Date,
        minimumRemainingLifetime: TimeInterval? = nil,
        minimumValidityDuration: TimeInterval? = nil
    ) throws {
        guard let creationDate else {
            throw ImportFailure(
                title: "描述文件校验失败",
                reason: "无法读取描述文件的生成时间。",
                recovery: "请稍后重试。",
                code: "SEAL-PROFILE-315"
            )
        }
        guard creationDate >= requestedAfter else {
            throw ImportFailure(
                title: "描述文件校验失败",
                reason: "无法确认描述文件是本次生成的。",
                recovery: "请稍后重试。若仍失败，请检查系统日期与时间。",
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
