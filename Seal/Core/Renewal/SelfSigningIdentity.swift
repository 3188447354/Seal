import Foundation

enum IdentityReadStatus: String, Codable, Sendable {
    case complete
    /// CMS 签名者可确认，描述文件缺失或不匹配。已签入的访问身份可用于判断覆盖兼容性。
    case signerIdentified
    case unreadable
    case inconsistentArchitectures
    case signerNotAuthorizedByProfile
}

struct SignedTargetIdentity: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case mainApp, appExtension }
    let kind: Kind
    let bundleIdentifier: String
    let teamIdentifier: String
    let applicationIdentifier: String
    let profileUUID: String
    let profileExpirationDate: Date
    let signerSerialNumber: String
    let signerCertificateSHA256: String
    let status: IdentityReadStatus
    /// 从签名后的 Mach-O entitlements 读取；只用于 Seal 自更新前确认本机数据访问身份。
    /// 旧事务没有此字段，解码为 nil 并由自替换匹配逻辑兼容处理。
    let signedAccessIdentity: SignedAppAccessIdentity?
    let signedEntitlements: [String: ProvisioningEntitlementValue]?
    let signerUsesDistributionCertificate: Bool?
    let signerCertificateExpirationDate: Date?

    init(
        kind: Kind,
        bundleIdentifier: String,
        teamIdentifier: String,
        applicationIdentifier: String,
        profileUUID: String,
        profileExpirationDate: Date,
        signerSerialNumber: String,
        signerCertificateSHA256: String,
        status: IdentityReadStatus,
        signedAccessIdentity: SignedAppAccessIdentity? = nil,
        signedEntitlements: [String: ProvisioningEntitlementValue]? = nil,
        signerUsesDistributionCertificate: Bool? = nil,
        signerCertificateExpirationDate: Date? = nil
    ) {
        self.kind = kind
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.applicationIdentifier = applicationIdentifier
        self.profileUUID = profileUUID
        self.profileExpirationDate = profileExpirationDate
        self.signerSerialNumber = signerSerialNumber
        self.signerCertificateSHA256 = signerCertificateSHA256
        self.status = status
        self.signedAccessIdentity = signedAccessIdentity
        self.signedEntitlements = signedEntitlements
        self.signerUsesDistributionCertificate = signerUsesDistributionCertificate
        self.signerCertificateExpirationDate = signerCertificateExpirationDate
    }

    /// 对旧版持久化事务兼容：预期快照缺少新字段时允许它作为通配；新快照则严格比较。
    func matchesRecordedIdentity(of actual: Self, allowingMissingAccessIdentity: Bool = false) -> Bool {
        kind == actual.kind
            && bundleIdentifier == actual.bundleIdentifier
            && teamIdentifier == actual.teamIdentifier
            && applicationIdentifier == actual.applicationIdentifier
            && profileUUID == actual.profileUUID
            && profileExpirationDate == actual.profileExpirationDate
            && signerSerialNumber == actual.signerSerialNumber
            && signerCertificateSHA256 == actual.signerCertificateSHA256
            && status == actual.status
            && (signedAccessIdentity == actual.signedAccessIdentity
                || (allowingMissingAccessIdentity && signedAccessIdentity == nil))
    }

    var isComplete: Bool { status == .complete }
}

/// 实际写入签名的应用标识和钥匙串访问组。证书序列号不属于本机数据访问身份。
struct SignedAppAccessIdentity: Codable, Equatable, Sendable {
    let applicationIdentifier: String
    /// 保留原顺序：iOS 默认使用访问组数组中的第一项。
    let keychainAccessGroups: [String]?

    func preservesAccess(from current: Self) -> Bool {
        let currentGroups = current.keychainAccessGroups ?? [current.applicationIdentifier]
        let candidateGroups = keychainAccessGroups ?? [applicationIdentifier]
        return applicationIdentifier == current.applicationIdentifier
            && candidateGroups.first == currentGroups.first
            && Set(currentGroups).isSubset(of: Set(candidateGroups))
    }
}

struct InstalledIdentity: Codable, Equatable, Sendable {
    let bundleURL: URL
    let version: String
    let buildNumber: String
    let targets: [SignedTargetIdentity]
    let readErrors: [String]

    var mainTarget: SignedTargetIdentity? {
        targets.first { $0.kind == .mainApp }
    }

    var isComplete: Bool {
        readErrors.isEmpty && mainTarget != nil && targets.allSatisfy(\.isComplete)
    }

    /// 可安全用于自替换前置判断与当前签名者保护。
    /// `signerIdentified` 可提供 CMS 签名者和已签入的访问身份，仍不证明描述文件有效；
    /// 因此它不能让候选安装通过 `CandidateIdentity.matches`，但也不应抹掉已读出的真实签名者。
    var canSafelyIdentifySigners: Bool {
        guard readErrors.isEmpty,
              let mainTarget,
              targets.isEmpty == false,
              mainTarget.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else { return false }

        let targetIDs = targets.map { $0.bundleIdentifier.lowercased() }
        guard Set(targetIDs).count == targetIDs.count else { return false }

        return targets.allSatisfy { target in
            let hasBundleID = target.bundleIdentifier
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasSigner = target.signerSerialNumber
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let signerWasRead = target.status == .complete || target.status == .signerIdentified
            return hasBundleID && hasSigner && signerWasRead
        }
    }

    /// 身份读取失败时的可读诊断摘要（每个非 complete 目标的状态 + readErrors），
    /// 用于日志与错误文案定位「主程序还是扩展、描述文件问题还是 CMS 签名问题」。
    var readFailureSummary: String {
        var parts: [String] = []
        for target in targets where !target.isComplete {
            let label = target.kind == .mainApp
                ? "主程序(\(target.bundleIdentifier))"
                : "扩展(\(target.bundleIdentifier))"
            parts.append("\(label)=\(target.status.rawValue)")
        }
        parts.append(contentsOf: readErrors)
        return parts.isEmpty ? "未知" : parts.joined(separator: " | ")
    }

    var mainTargetForSelfUpdate: SignedTargetIdentity? {
        guard let mainTarget, !mainTarget.teamIdentifier.isEmpty, !mainTarget.bundleIdentifier.isEmpty else { return nil }
        if mainTarget.isComplete { return mainTarget }
        guard mainTarget.status == .signerIdentified, !mainTarget.signerSerialNumber.isEmpty,
              mainTarget.signedAccessIdentity != nil else { return nil }
        return mainTarget
    }

    /// 比较「当前仍是安装前旧包」时使用。历史事务没有签名访问身份字段，需兼容其旧快照；
    /// 新事务写入了该字段后则必须精确一致。
    func matchesRecordedBaseline(_ expected: Self) -> Bool {
        guard bundleURL == expected.bundleURL,
              version == expected.version,
              buildNumber == expected.buildNumber,
              readErrors == expected.readErrors else { return false }
        let expectedTargets = expected.targets.sorted(by: CandidateIdentity.orderTargets)
        let actualTargets = targets.sorted(by: CandidateIdentity.orderTargets)
        guard expectedTargets.count == actualTargets.count else { return false }
        return zip(expectedTargets, actualTargets).allSatisfy { expectedTarget, actualTarget in
            expectedTarget.matchesRecordedIdentity(
                of: actualTarget,
                allowingMissingAccessIdentity: true
            )
        }
    }

    static func unknown(bundleIdentifier: String) -> Self {
        Self(
            bundleURL: URL(fileURLWithPath: "/unknown/\(bundleIdentifier).app"),
            version: "",
            buildNumber: "",
            targets: [],
            readErrors: ["由旧版 handoff 迁移，缺少安装前真实身份快照"]
        )
    }
}

struct CandidateIdentity: Codable, Equatable, Sendable {
    let transactionID: UUID
    let ipaSHA256: String
    let version: String
    let buildNumber: String
    let targets: [SignedTargetIdentity]

    var mainBundleIdentifier: String {
        targets.first(where: { $0.kind == .mainApp })?.bundleIdentifier ?? ""
    }

    func matches(_ installed: InstalledIdentity) -> Bool {
        guard installed.isComplete,
              version == installed.version,
              buildNumber == installed.buildNumber else { return false }
        let expectedTargets = targets.sorted(by: Self.orderTargets)
        let installedTargets = installed.targets.sorted(by: Self.orderTargets)
        guard expectedTargets.count == installedTargets.count else { return false }
        return zip(expectedTargets, installedTargets).allSatisfy { expectedTarget, actualTarget in
            expectedTarget.matchesRecordedIdentity(
                of: actualTarget,
                allowingMissingAccessIdentity: true
            )
        }
    }

    static func orderTargets(_ lhs: SignedTargetIdentity, _ rhs: SignedTargetIdentity) -> Bool {
        if lhs.bundleIdentifier != rhs.bundleIdentifier {
            return lhs.bundleIdentifier < rhs.bundleIdentifier
        }
        if lhs.kind != rhs.kind {
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
        if lhs.teamIdentifier != rhs.teamIdentifier {
            return lhs.teamIdentifier < rhs.teamIdentifier
        }
        if lhs.applicationIdentifier != rhs.applicationIdentifier {
            return lhs.applicationIdentifier < rhs.applicationIdentifier
        }
        if lhs.profileUUID != rhs.profileUUID {
            return lhs.profileUUID < rhs.profileUUID
        }
        if lhs.profileExpirationDate != rhs.profileExpirationDate {
            return lhs.profileExpirationDate < rhs.profileExpirationDate
        }
        if lhs.signerSerialNumber != rhs.signerSerialNumber {
            return lhs.signerSerialNumber < rhs.signerSerialNumber
        }
        if lhs.signerCertificateSHA256 != rhs.signerCertificateSHA256 {
            return lhs.signerCertificateSHA256 < rhs.signerCertificateSHA256
        }
        return lhs.status.rawValue < rhs.status.rawValue
    }

    static func legacy(
        transactionID: UUID,
        bundleIdentifier: String,
        teamIdentifier: String,
        profileUUID: String,
        certificateSerialNumber: String
    ) -> Self {
        Self(
            transactionID: transactionID,
            ipaSHA256: "",
            version: "",
            buildNumber: "",
            targets: [.init(
                kind: .mainApp,
                bundleIdentifier: bundleIdentifier,
                teamIdentifier: teamIdentifier,
                applicationIdentifier: "",
                profileUUID: profileUUID,
                profileExpirationDate: .distantPast,
                signerSerialNumber: certificateSerialNumber,
                signerCertificateSHA256: "",
                status: .unreadable
            )]
        )
    }
}

enum SelfManagementState: String, Codable, Sendable {
    case externalBootstrap
    case preparingLocalIdentity
    case localIdentityReady
    case awaitingReplacementConfirmation
    case selfManaged
    case recoveryRequired
}

/// 首次接管时，Seal 必须完整重签一次，才能把当前签名证书的私钥保存到本机。
/// 之后运行身份与本机私钥匹配，普通 profile-only 续签继续可用。
enum SelfSigningBootstrapPolicy {
    static func requiresFullResign(
        isSeal: Bool,
        signerSerialNumber: String?,
        signerHasLocalPrivateKey: Bool
    ) -> Bool {
        guard isSeal,
              let signerSerialNumber,
              signerSerialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else { return false }
        return signerHasLocalPrivateKey == false
    }
}

enum LocalSigningCertificateLookup {
    /// 证书材料可能属于已丢失的旧账号 UUID；只要钥匙串里的有效私钥序列号与运行包签名者相同，
    /// 就能证明 Seal 已完成本机接管。
    static func hasMatchingPrivateKey(
        serialNumber: String,
        in secrets: [AccountSecret],
        isAvailable: (AccountSecret, String) -> Bool
    ) -> Bool {
        let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
        guard normalizedSerial.isEmpty == false else { return false }
        return secrets.contains { isAvailable($0, normalizedSerial) }
    }
}
