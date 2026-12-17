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

/// 只记录差异类型，不输出团队、组名或用户凭据。
enum SelfAccessMismatch: Error, Equatable, Sendable {
    case running
    case candidate
    case profile
    case team
    case bundle
    case identifier
    case defaultGroup
    case missingGroup
    case unauthorizedDefault
    case unauthorizedGroup
    case keychain(KeychainStep, Int32? = nil)

    enum KeychainStep: String, Sendable {
        case inventory = "枚举条目"
        case unexpectedGroup = "原访问组无法确认"
        case missingAccount = "缺少条目账号属性"
        case missingProtection = "缺少条目保护属性"
        case protectedItem = "条目保护属性无法识别"
        case sourceProtectionChanged = "原条目保护条件已变化"
        case destinationProtectionChanged = "新组保护条件不一致"
        case read = "读取原条目"
        case add = "写入新组"
        case verify = "回读新组"
        case conflict = "同名凭据不一致"
        case accountFormat = "账号凭据格式无法确认"
        case accountIdentity = "账号身份不一致"
        case accountSession = "登录凭据不一致"
        case certificateHistory = "证书私钥或历史记录不一致"
        case provisioningState = "Anisette 注册信息不一致"
        case vaultKey = "凭据库密钥不一致"
        case importedCertificate = "导入证书材料不一致"
        case recoveryMaterial = "安装恢复材料不一致"
        case sourceCredential = "软件源凭据不一致"

        var requiresDiagnostics: Bool {
            switch self {
            case .conflict, .accountFormat, .accountIdentity, .accountSession, .certificateHistory,
                 .provisioningState, .vaultKey, .importedCertificate, .recoveryMaterial, .sourceCredential,
                 .missingAccount, .missingProtection, .protectedItem, .destinationProtectionChanged:
                true
            default: false
            }
        }
    }

    var diagnostic: String {
        switch self {
        case .running: "当前签名身份不可读或已变化"
        case .candidate: "新包签名身份不可读"
        case .profile: "无法确认主描述文件授权"
        case .team: "签名团队不一致"
        case .bundle: "Bundle ID 不一致"
        case .identifier: "application-identifier 不一致"
        case .defaultGroup: "keychain-access-groups 默认组变化"
        case .missingGroup: "keychain-access-groups 缺少原访问组"
        case .unauthorizedDefault: "描述文件未授权原默认钥匙串组"
        case .unauthorizedGroup: "描述文件未授权原附加钥匙串组"
        case let .keychain(step, status):
            "本机凭据核验失败（\(step.rawValue)）" + (status.map { " OSStatus=\($0)" } ?? "")
        }
    }

    var failure: ImportFailure {
        if case let .keychain(step, _) = self {
            return ImportFailure(
                title: "请保留当前 Seal",
                reason: "暂时无法确认更新后能否继续使用本机凭据。",
                recovery: step.requiresDiagnostics
                    ? "请导出诊断日志联系作者，请勿卸载 Seal。"
                    : "请重新打开 Seal 后重试。若仍失败，请导出诊断日志联系作者。",
                code: "SEAL-SELF-132",
                retryDisposition: .manual
            )
        }
        return ImportFailure(
            title: "已停止 Seal 自签操作",
            reason: diagnostic,
            recovery: "请保留当前 Seal，使用原团队及匹配原访问组的描述文件签名",
            code: "SEAL-SELF-131",
            retryDisposition: .manual
        )
    }
}

/// 实际写入签名的应用标识和钥匙串访问组。证书序列号不属于本机数据访问身份。
struct SignedAppAccessIdentity: Codable, Equatable, Sendable {
    let applicationIdentifier: String
    /// 保留原顺序：iOS 默认使用访问组数组中的第一项。
    let keychainAccessGroups: [String]?

    var orderedGroups: [String] {
        guard let keychainAccessGroups, !keychainAccessGroups.isEmpty else { return [applicationIdentifier] }
        return keychainAccessGroups
    }

    // 只识别由本应用 App ID 前缀生成的精确模板。不能把其他团队或自定义共享组
    // 当成应用默认组。真正切换前还须核验本机钥匙串，不能直接用此值放行。
    var desktopTemplateReplacement: Self? {
        let parts = applicationIdentifier.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !applicationIdentifier.contains("*"),
              orderedGroups.first == String(parts[0]) + ".*",
              orderedGroups.dropFirst().allSatisfy({ !$0.isEmpty && !$0.contains("*") }) else { return nil }
        return Self(applicationIdentifier: applicationIdentifier,
                    keychainAccessGroups: [applicationIdentifier] + orderedGroups.dropFirst().filter { $0 != applicationIdentifier })
    }

    func preservesAccess(from current: Self) -> Bool {
        mismatch(from: current) == nil
    }

    func mismatch(from current: Self) -> SelfAccessMismatch? {
        guard applicationIdentifier == current.applicationIdentifier else { return .identifier }
        guard orderedGroups.first == current.orderedGroups.first else { return .defaultGroup }
        guard Set(current.orderedGroups).isSubset(of: Set(orderedGroups)) else { return .missingGroup }
        return nil
    }

    // 仅记录组的形态和数量，不把 Team、组名或钥匙串内容带出设备。
    func accessSummary(for profile: ProvisioningProfileBinding) -> String {
        let first = orderedGroups.first ?? ""
        let kind: String
        if first == applicationIdentifier { kind = "应用默认组" }
        else if first.contains("*") { kind = "通配模板" }
        else if first.hasPrefix(String(applicationIdentifier.prefix { $0 != "." }) + ".") { kind = "同前缀自定义组" }
        else { kind = "其他前缀组" }
        let authorization: String
        if case .array(let groups) = profile.entitlements["keychain-access-groups"] {
            authorization = "授权组数=\(groups.count)"
        } else { authorization = "无授权组数组" }
        return "原默认组=\(kind)，原组数=\(orderedGroups.count)，\(authorization)"
    }

    // Apple ID 自签使用显式 App ID。旧账号的 App ID 前缀不一定等于 Team ID。
    func profileMismatch(_ profile: ProvisioningProfileBinding, team: String, bundle: String) -> SelfAccessMismatch? {
        guard profile.teamIdentifier == team else { return .team }
        guard profile.bundleIdentifier == bundle else { return .bundle }
        guard profile.entitlements["application-identifier"] == .string(applicationIdentifier),
              !applicationIdentifier.contains("*"),
              applicationIdentifier.split(separator: ".", maxSplits: 1).last.map(String.init) == bundle
        else { return .identifier }
        // 没有显式组时，系统仍提供 application-identifier 默认组。
        if orderedGroups.allSatisfy({ $0 == applicationIdentifier }) { return nil }
        for (index, group) in orderedGroups.enumerated() {
            guard !group.isEmpty, !group.contains("*"),
                  profile.entitlements["keychain-access-groups"]?.permits(.array([.string(group)])) == true
            else { return index == 0 ? .unauthorizedDefault : .unauthorizedGroup }
        }
        return nil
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

    /// 更新前比较两个实际签入的主程序，不能用描述文件的授权模板推断访问组。
    func preservesMainAppAccess(from running: InstalledIdentity) -> Bool {
        mainAppAccessMismatch(from: running) == nil
    }

    func mainAppAccessMismatch(
        from running: InstalledIdentity,
        verifyTemplate: ((SignedAppAccessIdentity) throws -> SignedAppAccessIdentity)? = nil
    ) -> SelfAccessMismatch? {
        guard let current = running.mainTargetForSelfUpdate,
              let currentAccess = current.signedAccessIdentity else { return .running }
        guard let next = targets.first(where: { $0.kind == .mainApp }),
              let nextAccess = next.signedAccessIdentity else { return .candidate }
        guard next.teamIdentifier == current.teamIdentifier else { return .team }
        guard next.bundleIdentifier == current.bundleIdentifier else { return .bundle }
        if let replacement = currentAccess.desktopTemplateReplacement, let verifyTemplate {
            if let mismatch = nextAccess.mismatch(from: replacement) { return mismatch }
            do {
                return try verifyTemplate(currentAccess) == replacement ? nil : .defaultGroup
            } catch let mismatch as SelfAccessMismatch {
                return mismatch
            } catch {
                return .keychain(.verify)
            }
        }
        return nextAccess.mismatch(from: currentAccess)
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

/// 首次接管时，Seal 用本机持有私钥的证书完整重签一次，不需要外部工具的原私钥。
/// 之后运行身份与本机私钥匹配，普通 profile-only 续签继续可用。
enum SelfSigningBootstrapPolicy {
    static func matchesPreparedSigner(current: String, prepared: String) -> Bool {
        let signer = SigningCertificateSelectionPolicy.normalizedSerialNumber(current)
        return !signer.isEmpty && signer != "0"
            && signer == SigningCertificateSelectionPolicy.normalizedSerialNumber(prepared)
    }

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
