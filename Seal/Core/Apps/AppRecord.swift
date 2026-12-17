import Foundation

struct AppRecord: Codable, Equatable, Identifiable, Sendable {
    static let deviceRecoveryWarning =
        "此记录由设备端扫回重建，本机没有该应用的原始 IPA；需要重新签名时，请先导入该应用的 IPA。"

    let id: UUID
    let originalBundleIdentifier: String
    var mappedBundleIdentifier: String?
    var name: String
    var version: String
    var buildNumber: String
    let size: Int64
    var iconRelativePath: String?
    var state: AppState
    var expiryDate: Date?
    var accountID: UUID?
    var signingTeamID: String?
    var certificateSerialNumber: String?
    var signedDeviceIdentifier: String?
    var provisioningProfileUUID: String?
    var provisioningProfileName: String?
    var provisioningProfileCreationDate: Date?
    var provisioningProfileExpirationDate: Date?
    var entitlementValidationStatus: String?
    var capabilityValidationStatus: String?
    var lastSignedAt: Date?
    var lastInstalledAt: Date?
    var removedExtensionBundleIdentifiers: [String]
    var signingTargets: [SigningTargetRecord]
    let ipaRelativePath: String
    var signedIPARelativePath: String?
    var signedIPASHA256: String?
    /// 已签包落盘时的文件大小 + 修改时间（性能优化 2026-10-04）：
    /// 缓存复用前先比对这两项，命中则跳过 1.5GB 全量 SHA256。
    var signedIPAFileSize: Int64?
    var signedIPAModificationDate: Date?
    var signedArtifactStatus: SignedArtifactStatus?
    /// 内存限制偏好最后一次实际签入并成功安装的状态：0 自动、1 开启、2 关闭；nil 为旧记录未知。
    var appliedMemoryLimitMode: Int?
    /// 已安装包内独立 UTI 标记的版本；nil 表示旧包或非 Seal 签名安装。
    var installedAppMarkerVersion: Int?
    var preferredBundleIdentifier: String?
    // Only an editable draft. Never use as an installed ID or an Apple ID signing target.
    var certificateBundleIDDraft: String?
    var preferredDisplayName: String?
    var preferredIconRelativePath: String?
    var lastInstallFailureCode: String?
    var lastInstallFailureReason: String?
    var pendingFileTransactionID: UUID?
    var hasPendingSelfUpdateSource: Bool
    /// 本机没有该应用的原始 IPA；已安装应用仍保留在已安装列表，完整重签前需重新导入 IPA。
    var needsIPAImport: Bool
    /// 待安装的自更新源包指纹（源 IPA 的 SHA256，导入 Seal 自身 IPA 时写入）。
    /// 续签准入用它判断「有没有待安装的更新源」：版本号相同时只能靠内容指纹区分。
    /// 自替换安装成功、结算完成后清掉（`SelfAppRegistrar.atomicallyApplyInstalledIdentity`），
    /// 因此它是自愈的 —— 不像 `hasPendingSelfUpdateSource` 那样装完还一直为真。
    var pendingUpdateSourceFingerprint: String?
    /// 已安装包的指纹（安装成功时写入）。导入时若新包指纹与它一致，说明是同一个包，
    /// 不标为待更新（避免重复导入同一包一直提示）。
    var installedFingerprint: String?
    let isSeal: Bool
    let isStandaloneSealCopy: Bool
    var isPinned: Bool
    let importedAt: Date
    var extensions: [AppExtensionRecord]
    var importWarnings: [String]
    var extensionProfileStrategy: AppExtensionProfileStrategy?
    /// 两阶段提交的草稿：签名/续签阶段先写这里，确认成功后整体转正到顶层。
    /// nil = 无进行中的签名/续签。UI 只读顶层 committed 值，不读这里。
    var pendingSignedSnapshot: PendingSignedSnapshot?
    /// nil 表示安装时未记录；空数组表示已确认包内没有可管理的插件。
    var installedPluginPaths: [String]?
    /// 覆盖更新时，指向被替换的已安装记录 ID。签名安装成功后，删除旧记录，本记录转正为已安装。
    /// nil = 普通导入，不是覆盖更新。
    var replacesInstalledAppID: UUID?

    init(
        id: UUID = UUID(),
        originalBundleIdentifier: String,
        mappedBundleIdentifier: String? = nil,
        name: String,
        version: String,
        buildNumber: String,
        size: Int64,
        iconRelativePath: String? = nil,
        state: AppState,
        expiryDate: Date? = nil,
        accountID: UUID? = nil,
        signingTeamID: String? = nil,
        certificateSerialNumber: String? = nil,
        signedDeviceIdentifier: String? = nil,
        provisioningProfileUUID: String? = nil,
        provisioningProfileName: String? = nil,
        provisioningProfileCreationDate: Date? = nil,
        provisioningProfileExpirationDate: Date? = nil,
        entitlementValidationStatus: String? = nil,
        capabilityValidationStatus: String? = nil,
        lastSignedAt: Date? = nil,
        lastInstalledAt: Date? = nil,
        removedExtensionBundleIdentifiers: [String] = [],
        signingTargets: [SigningTargetRecord] = [],
        ipaRelativePath: String,
        signedIPARelativePath: String? = nil,
        signedIPASHA256: String? = nil,
        signedIPAFileSize: Int64? = nil,
        signedIPAModificationDate: Date? = nil,
        signedArtifactStatus: SignedArtifactStatus? = nil,
        appliedMemoryLimitMode: Int? = nil,
        installedAppMarkerVersion: Int? = nil,
        preferredBundleIdentifier: String? = nil,
        certificateBundleIDDraft: String? = nil,
        preferredDisplayName: String? = nil,
        preferredIconRelativePath: String? = nil,
        lastInstallFailureCode: String? = nil,
        lastInstallFailureReason: String? = nil,
        pendingFileTransactionID: UUID? = nil,
        hasPendingSelfUpdateSource: Bool = false,
        pendingUpdateSourceFingerprint: String? = nil,
        installedFingerprint: String? = nil,
        needsIPAImport: Bool = false,
        isSeal: Bool = false,
        isStandaloneSealCopy: Bool = false,
        isPinned: Bool = false,
        importedAt: Date,
        extensions: [AppExtensionRecord] = [],
        importWarnings: [String] = [],
        extensionProfileStrategy: AppExtensionProfileStrategy? = nil,
        pendingSignedSnapshot: PendingSignedSnapshot? = nil,
        replacesInstalledAppID: UUID? = nil,
        installedPluginPaths: [String]? = nil
    ) {
        self.id = id
        self.originalBundleIdentifier = originalBundleIdentifier
        self.mappedBundleIdentifier = mappedBundleIdentifier
        self.name = name
        self.version = version
        self.buildNumber = buildNumber
        self.size = size
        self.iconRelativePath = iconRelativePath
        self.state = state
        self.expiryDate = expiryDate
        self.accountID = accountID
        self.signingTeamID = signingTeamID
        self.certificateSerialNumber = certificateSerialNumber
        self.signedDeviceIdentifier = signedDeviceIdentifier
        self.provisioningProfileUUID = provisioningProfileUUID
        self.provisioningProfileName = provisioningProfileName
        self.provisioningProfileCreationDate = provisioningProfileCreationDate
        self.provisioningProfileExpirationDate = provisioningProfileExpirationDate
        self.entitlementValidationStatus = entitlementValidationStatus
        self.capabilityValidationStatus = capabilityValidationStatus
        self.lastSignedAt = lastSignedAt
        self.lastInstalledAt = lastInstalledAt
        self.removedExtensionBundleIdentifiers = removedExtensionBundleIdentifiers
        self.signingTargets = signingTargets
        self.ipaRelativePath = ipaRelativePath
        self.signedIPARelativePath = signedIPARelativePath
        self.signedIPASHA256 = signedIPASHA256
        self.signedIPAFileSize = signedIPAFileSize
        self.signedIPAModificationDate = signedIPAModificationDate
        self.signedArtifactStatus = signedArtifactStatus
        self.appliedMemoryLimitMode = appliedMemoryLimitMode
        self.installedAppMarkerVersion = installedAppMarkerVersion
        let legacySealCopy = !isSeal && Self.hasLegacySealCopyIdentifier(preferredBundleIdentifier, id: id)
        self.certificateBundleIDDraft = certificateBundleIDDraft
        self.preferredBundleIdentifier = legacySealCopy && mappedBundleIdentifier == nil
            && signedIPARelativePath == nil && state != .installed ? nil : preferredBundleIdentifier
        self.preferredDisplayName = preferredDisplayName
        self.preferredIconRelativePath = preferredIconRelativePath
        self.lastInstallFailureCode = lastInstallFailureCode
        self.lastInstallFailureReason = lastInstallFailureReason
        self.pendingFileTransactionID = pendingFileTransactionID
        self.hasPendingSelfUpdateSource = hasPendingSelfUpdateSource
        self.needsIPAImport = needsIPAImport
        self.pendingUpdateSourceFingerprint = pendingUpdateSourceFingerprint
        self.installedFingerprint = installedFingerprint
        self.isSeal = isSeal
        self.isStandaloneSealCopy = isStandaloneSealCopy || legacySealCopy
        self.isPinned = isPinned
        self.importedAt = importedAt
        self.extensions = extensions
        self.importWarnings = importWarnings
        self.extensionProfileStrategy = extensionProfileStrategy
        self.pendingSignedSnapshot = pendingSignedSnapshot
        self.installedPluginPaths = installedPluginPaths
        self.replacesInstalledAppID = replacesInstalledAppID
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case originalBundleIdentifier
        case mappedBundleIdentifier
        case name
        case version
        case buildNumber
        case size
        case iconRelativePath
        case state
        case expiryDate
        case accountID
        case signingTeamID
        case certificateSerialNumber
        case signedDeviceIdentifier
        case provisioningProfileUUID
        case provisioningProfileName
        case provisioningProfileCreationDate
        case provisioningProfileExpirationDate
        case entitlementValidationStatus
        case capabilityValidationStatus
        case lastSignedAt
        case lastInstalledAt
        case removedExtensionBundleIdentifiers
        case signingTargets
        case ipaRelativePath
        case signedIPARelativePath
        case signedIPASHA256
        case signedIPAFileSize
        case signedIPAModificationDate
        case signedArtifactStatus
        case appliedMemoryLimitMode
        case installedAppMarkerVersion
        case preferredBundleIdentifier
        case certificateBundleIDDraft
        case preferredDisplayName
        case preferredIconRelativePath
        case lastInstallFailureCode
        case lastInstallFailureReason
        case pendingFileTransactionID
        case hasPendingSelfUpdateSource
        case pendingUpdateSourceFingerprint
        case installedFingerprint
        case needsIPAImport
        case isSeal
        case isStandaloneSealCopy
        case isPinned
        case importedAt
        case extensions
        case importWarnings
        case extensionProfileStrategy
        case pendingSignedSnapshot
        case installedPluginPaths
        case replacesInstalledAppID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        originalBundleIdentifier = try container.decode(String.self, forKey: .originalBundleIdentifier)
        mappedBundleIdentifier = try container.decodeIfPresent(String.self, forKey: .mappedBundleIdentifier)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decode(String.self, forKey: .version)
        buildNumber = try container.decode(String.self, forKey: .buildNumber)
        size = try container.decode(Int64.self, forKey: .size)
        iconRelativePath = try container.decodeIfPresent(String.self, forKey: .iconRelativePath)
        state = try container.decode(AppState.self, forKey: .state)
        expiryDate = try container.decodeIfPresent(Date.self, forKey: .expiryDate)
        accountID = try container.decodeIfPresent(UUID.self, forKey: .accountID)
        signingTeamID = try container.decodeIfPresent(String.self, forKey: .signingTeamID)
        certificateSerialNumber = try container.decodeIfPresent(String.self, forKey: .certificateSerialNumber)
        signedDeviceIdentifier = try container.decodeIfPresent(String.self, forKey: .signedDeviceIdentifier)
        provisioningProfileUUID = try container.decodeIfPresent(String.self, forKey: .provisioningProfileUUID)
        provisioningProfileName = try container.decodeIfPresent(String.self, forKey: .provisioningProfileName)
        provisioningProfileCreationDate = try container.decodeIfPresent(Date.self, forKey: .provisioningProfileCreationDate)
        provisioningProfileExpirationDate = try container.decodeIfPresent(Date.self, forKey: .provisioningProfileExpirationDate)
        entitlementValidationStatus = try container.decodeIfPresent(String.self, forKey: .entitlementValidationStatus)
        capabilityValidationStatus = try container.decodeIfPresent(String.self, forKey: .capabilityValidationStatus)
        lastSignedAt = try container.decodeIfPresent(Date.self, forKey: .lastSignedAt)
        lastInstalledAt = try container.decodeIfPresent(Date.self, forKey: .lastInstalledAt)
        removedExtensionBundleIdentifiers = try container.decodeIfPresent(
            [String].self,
            forKey: .removedExtensionBundleIdentifiers
        ) ?? []
        signingTargets = try container.decodeIfPresent(
            [SigningTargetRecord].self,
            forKey: .signingTargets
        ) ?? []
        ipaRelativePath = try container.decode(String.self, forKey: .ipaRelativePath)
        signedIPARelativePath = try container.decodeIfPresent(String.self, forKey: .signedIPARelativePath)
        signedIPASHA256 = try container.decodeIfPresent(String.self, forKey: .signedIPASHA256)
        signedIPAFileSize = try container.decodeIfPresent(Int64.self, forKey: .signedIPAFileSize)
        signedIPAModificationDate = try container.decodeIfPresent(Date.self, forKey: .signedIPAModificationDate)
        signedArtifactStatus = try container.decodeIfPresent(SignedArtifactStatus.self, forKey: .signedArtifactStatus)
        appliedMemoryLimitMode = try container.decodeIfPresent(Int.self, forKey: .appliedMemoryLimitMode)
        installedAppMarkerVersion = try container.decodeIfPresent(Int.self, forKey: .installedAppMarkerVersion)
        certificateBundleIDDraft = try container.decodeIfPresent(String.self, forKey: .certificateBundleIDDraft)
        preferredBundleIdentifier = try container.decodeIfPresent(String.self, forKey: .preferredBundleIdentifier)
        preferredDisplayName = try container.decodeIfPresent(String.self, forKey: .preferredDisplayName)
        preferredIconRelativePath = try container.decodeIfPresent(String.self, forKey: .preferredIconRelativePath)
        lastInstallFailureCode = try container.decodeIfPresent(String.self, forKey: .lastInstallFailureCode)
        lastInstallFailureReason = try container.decodeIfPresent(String.self, forKey: .lastInstallFailureReason)
        pendingFileTransactionID = try container.decodeIfPresent(UUID.self, forKey: .pendingFileTransactionID)
        hasPendingSelfUpdateSource = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasPendingSelfUpdateSource
        ) ?? false
        pendingUpdateSourceFingerprint = try container.decodeIfPresent(
            String.self,
            forKey: .pendingUpdateSourceFingerprint
        )
        installedFingerprint = try container.decodeIfPresent(
            String.self,
            forKey: .installedFingerprint
        )
        isSeal = try container.decodeIfPresent(Bool.self, forKey: .isSeal) ?? false
        let legacySealCopy = !isSeal && Self.hasLegacySealCopyIdentifier(preferredBundleIdentifier, id: id)
        isStandaloneSealCopy = try container.decodeIfPresent(Bool.self, forKey: .isStandaloneSealCopy) ?? legacySealCopy
        if legacySealCopy, mappedBundleIdentifier == nil, signedIPARelativePath == nil, state != .installed {
            preferredBundleIdentifier = nil
        }
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        importedAt = try container.decode(Date.self, forKey: .importedAt)
        extensions = try container.decodeIfPresent(
            [AppExtensionRecord].self,
            forKey: .extensions
        ) ?? []
        importWarnings = try container.decodeIfPresent(
            [String].self,
            forKey: .importWarnings
        ) ?? []
        extensionProfileStrategy = try container.decodeIfPresent(
            AppExtensionProfileStrategy.self,
            forKey: .extensionProfileStrategy
        )
        pendingSignedSnapshot = try container.decodeIfPresent(
            PendingSignedSnapshot.self,
            forKey: .pendingSignedSnapshot
        )
        installedPluginPaths = try container.decodeIfPresent([String].self, forKey: .installedPluginPaths)
        replacesInstalledAppID = try container.decodeIfPresent(UUID.self, forKey: .replacesInstalledAppID)
        needsIPAImport = try container.decodeIfPresent(Bool.self, forKey: .needsIPAImport) ?? false
    }

    var hasPersistedSigningIdentity: Bool {
        accountID != nil && hasPersistedSealSigningEvidence
    }

    /// 从已提交签名目标恢复 Team 身份，兼容早期记录缺失顶层 `signingTeamID` 的情况。
    /// 主应用目标优先；只有旧数据没有主目标时才取第一条有 Team 的目标。
    var effectiveSigningTeamID: String? {
        if let team = signingTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           team.isEmpty == false {
            return team
        }
        let mainBundleIdentifier = mappedBundleIdentifier ?? originalBundleIdentifier
        let mainTarget = signingTargets.first {
            $0.bundleIdentifier.caseInsensitiveCompare(mainBundleIdentifier) == .orderedSame
        }
        if let team = mainTarget?.teamIdentifier.trimmingCharacters(in: .whitespacesAndNewlines),
           team.isEmpty == false {
            return team
        }
        return signingTargets.lazy
            .map { $0.teamIdentifier.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.isEmpty == false }
    }

    private var hasPersistedSealSigningEvidence: Bool {
        let teamID = effectiveSigningTeamID ?? ""
        let hasCertificateSerial = certificateSerialNumber?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || signingTargets.contains { target in
                teamID.isEmpty == false
                    && target.teamIdentifier.caseInsensitiveCompare(teamID) == .orderedSame
                    && target.certificateSerialNumbers.contains {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    }
            }
        return mappedBundleIdentifier?.isEmpty == false
            && teamID.isEmpty == false
            && hasCertificateSerial
            && signedDeviceIdentifier?.isEmpty == false
            && provisioningProfileExpirationDate != nil
    }

    static let importedCertificateValidationStatus = "使用导入的描述文件"

    var effectiveSigningExpirationDate: Date? {
        let dates = [expiryDate, provisioningProfileExpirationDate].compactMap { $0 }
        return (dates + signingTargets.map(\.profileExpirationDate)).min()
    }

    var usesImportedSigningCertificate: Bool {
        !isUnsignedAfterUninstall && accountID == nil && capabilityValidationStatus == Self.importedCertificateValidationStatus
    }

    var signedArtifactUsesImportedCertificate: Bool {
        if let identity = pendingSignedSnapshot?.identity {
            return identity.capabilityValidationStatus == Self.importedCertificateValidationStatus
        }
        return usesImportedSigningCertificate
    }

    var signedArtifactBundleIdentifier: String? {
        pendingSignedSnapshot?.identity?.bundleIdentifier ?? mappedBundleIdentifier
    }

    var requiresExplicitRecoveredSigningAccount: Bool {
        !isSeal && belongsInInstalledList && needsIPAImport
            && importWarnings.contains(Self.deviceRecoveryWarning) && accountID == nil
            && !usesImportedSigningCertificate
    }

    var hasUnresolvedRecoveredSigningSource: Bool {
        !isSeal && belongsInInstalledList && needsIPAImport
            && importWarnings.contains(Self.deviceRecoveryWarning) && accountID == nil
            && !usesImportedSigningCertificate
            && capabilityValidationStatus != "已按 Apple App ID 与描述文件校验"
    }

    /// 批量续签只纳入 Seal 的持久化签名记录或带独立安装标记的恢复记录。
    var isSealManagedRenewalCandidate: Bool {
        isSeal || hasPersistedSealSigningEvidence || hasRecoveredSealSigningEvidence
    }

    private var hasRecoveredSealSigningEvidence: Bool {
        guard state == .installed,
              needsIPAImport,
              importWarnings.contains(Self.deviceRecoveryWarning),
              let team = signingTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
              team.isEmpty == false,
              mappedBundleIdentifier?.isEmpty == false else {
            return false
        }
        return installedAppMarkerVersion == SealInstalledAppMarker.version
    }

    /// 旧版设备扫描曾仅凭 Team/profile 建立记录。保留这些记录的数据，但在没有
    /// Seal 安装标记或本地安装证据时，不把它们当作 Seal 管理的应用展示或续签。
    private var isUnverifiedDeviceRecovery: Bool {
        !isSeal
            && state == .installed
            && installedAppMarkerVersion != SealInstalledAppMarker.version
            && lastInstalledAt == nil
            && signedArtifactStatus != .installed
            && hasPersistedSealSigningEvidence == false
            && signedIPARelativePath == nil
            && signedIPASHA256 == nil
            && (needsIPAImport || importWarnings.contains(Self.deviceRecoveryWarning) || size == 0)
    }

    /// 已记录或用户明确选择的策略优先；默认共享，能力不兼容的扩展单独申请 profile。
    var effectiveExtensionProfileStrategy: AppExtensionProfileStrategy {
        if let extensionProfileStrategy {
            return extensionProfileStrategy
        }
        return AppExtensionProfileStrategy.defaultFor(
            isSeal: isSeal,
            isLiveContainer: isLiveContainer
        )
    }

    private var isLiveContainer: Bool {
        let identifier = originalBundleIdentifier.lowercased()
        return identifier == "com.kdt.livecontainer"
            || identifier.hasPrefix("com.kdt.livecontainer.")
    }

    /// 逐目标签名时，独立扩展可由已提交 signingTargets 中的 profile UUID 还原，
    /// 不需要另存一份容易与签名记录失配的 Bundle ID 清单。
    var independentlyProvisionedExtensionBundleIdentifiers: Set<String> {
        let extensionBundleIDs = Set(extensions.compactMap(\.mappedBundleIdentifier))
        guard let mainProfileUUID = provisioningProfileUUID else { return [] }
        return Set(signingTargets.compactMap { target in
            guard extensionBundleIDs.contains(target.bundleIdentifier),
                  let profileUUID = target.profileUUID,
                  profileUUID.caseInsensitiveCompare(mainProfileUUID) != .orderedSame else { return nil }
            return target.bundleIdentifier
        })
    }

    var isUnsignedAfterUninstall: Bool {
        !isSeal && state == .imported && signedArtifactStatus == .missing
            && lastInstalledAt == nil && !hasSignedArtifact && replacesInstalledAppID == nil
    }

    var requiresLockedSigningIdentity: Bool {
        !isUnsignedAfterUninstall && hasPersistedSigningIdentity
    }

    var displayName: String {
        if let trimmed = preferredDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           trimmed.isEmpty == false {
            return trimmed
        }
        return name
    }

    var displayIconRelativePath: String? {
        preferredIconRelativePath ?? iconRelativePath
    }

    private static func hasLegacySealCopyIdentifier(_ identifier: String?, id: UUID) -> Bool {
        let expected = "\(BundleIDPolicy.canonicalSealBundleIdentifier()).copy.\(id.uuidString.prefix(12))"
        return identifier?.caseInsensitiveCompare(expected) == .orderedSame
    }

    var isSealUpdateCandidate: Bool {
        isSeal && (!belongsInInstalledList || hasPendingSelfUpdateSource || replacesInstalledAppID != nil)
    }

    var hasSignedArtifact: Bool {
        signedIPARelativePath?.isEmpty == false && signedIPASHA256?.isEmpty == false
    }

    /// 设备端确认卸载后，恢复为普通导入状态。
    /// 有可重新签名的源 IPA 时，签名 IPA 只是可再生缓存，应清除其元数据；
    /// 仅当源包不可用时才保留签名产物，以免让应用失去唯一可安装文件。
    mutating func markMissingOnDevice(preservingSignedArtifact: Bool = false) {
        let canReuseSignedIPA = preservingSignedArtifact && hasSignedArtifact
        state = canReuseSignedIPA ? .signed : .imported
        lastInstalledAt = nil
        if canReuseSignedIPA {
            signedArtifactStatus = .available
        } else {
            clearSignedIPACacheMetadata()
            signedArtifactStatus = .missing
            if !isSeal {
                mappedBundleIdentifier = nil
                preferredBundleIdentifier = nil
                accountID = nil
                signingTeamID = nil
                certificateSerialNumber = nil
                signedDeviceIdentifier = nil
                provisioningProfileUUID = nil
                provisioningProfileName = nil
                provisioningProfileCreationDate = nil
                provisioningProfileExpirationDate = nil
                expiryDate = nil
                entitlementValidationStatus = nil
                capabilityValidationStatus = nil
                signingTargets = []
                pendingSignedSnapshot = nil
                installedFingerprint = nil
                installedPluginPaths = nil
                installedAppMarkerVersion = nil
                appliedMemoryLimitMode = nil
                lastInstallFailureCode = nil
                lastInstallFailureReason = nil
            }
        }
    }

    /// 删除可再生的已签名 IPA 缓存元数据，不触碰设备上已安装应用的续签身份。
    /// 描述文件续签由已安装签名身份和 Apple 返回的新 profile 驱动；缓存不存在时仅不能离线重装。
    mutating func clearSignedIPACacheMetadata() {
        signedIPARelativePath = nil
        signedIPASHA256 = nil
        signedIPAFileSize = nil
        signedIPAModificationDate = nil
    }

    /// 供「应用不在设备上」等旧调用路径使用：缓存和已安装产物同时失效。
    mutating func clearSignedArtifact() {
        clearSignedIPACacheMetadata()
        signedArtifactStatus = .missing
    }

    var belongsInInstalledList: Bool {
        guard isUnverifiedDeviceRecovery == false else { return false }
        // 待签名的 Seal 更新包在设备核验成功前始终不进已安装列表。签名阶段会把
        // state 从 .imported 改成 .preflightPassed / .signing 等；若只排除 .imported，
        // 新旧 Seal 会在这段事务窗口并列显示。replacesInstalledAppID 仅在原子接管
        // commitInstalledReplacement 后清空，因此它是这里唯一可靠的可见性边界。
        if isSeal, replacesInstalledAppID != nil {
            return false
        }
        return isSeal || state == .installed || lastInstalledAt != nil || signedArtifactStatus == .installed
    }

    var belongsInSignedList: Bool {
        guard isUnverifiedDeviceRecovery == false,
              belongsInInstalledList == false,
              hasSignedArtifact else {
            return false
        }

        // 证书签名包的描述文件由 iOS 在 OTA 安装时核验。旧版标记过期的包仍可提交。
        switch signedArtifactStatus {
        case .available, .awaitingVerification, .installFailed, .deviceUnavailable, nil:
            return true
        case .expired:
            return signedArtifactUsesImportedCertificate
        case .installed, .damaged, .missing:
            return false
        }
    }

    var pluginImportTarget: String? {
        if requiresLockedSigningIdentity || replacesInstalledAppID != nil || belongsInInstalledList {
            return mappedBundleIdentifier ?? preferredBundleIdentifier
        }
        let drafts = Set([preferredBundleIdentifier, certificateBundleIDDraft].compactMap { value in
            value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty })
        return drafts.count == 1 ? drafts.first : nil
    }

    var canEditPlugins: Bool {
        !isSeal && !needsIPAImport && !ipaRelativePath.isEmpty
            && signedIPARelativePath == nil && pendingSignedSnapshot == nil
            && belongsInUnsignedList && AppState.replaceablePendingImportStates.contains(state)
    }

    // Scoped to the signing drawer. The source browser still targets unsigned imports only.
    var canManageSigningPlugins: Bool {
        if canEditPlugins { return true }
        guard !isSeal, state == .installed, usesImportedSigningCertificate,
              !needsIPAImport, !ipaRelativePath.isEmpty, ipaRelativePath != signedIPARelativePath,
              pendingSignedSnapshot == nil, replacesInstalledAppID == nil,
              signedArtifactStatus != .awaitingVerification else { return false }
        return true
    }

    func requiresTeamChangeConfirmation(to team: String) -> Bool {
        guard !isSeal, belongsInInstalledList, usesImportedSigningCertificate,
              let installedTeam = effectiveSigningTeamID else { return false }
        return installedTeam.caseInsensitiveCompare(team) != .orderedSame
    }

    var canBatchDeletePendingIPA: Bool {
        guard belongsInUnsignedList || belongsInSignedList,
              signedArtifactStatus != .awaitingVerification else { return false }
        switch state {
        case .preparingCertificate, .preparingProfiles, .signing, .waitingForInstallChannel,
             .installing, .verifying, .installed:
            return false
        default:
            return true
        }
    }

    var belongsInUnsignedList: Bool {
        guard isUnverifiedDeviceRecovery == false else { return false }
        // 待签名的 Seal 更新包在整个签名/安装事务内都留在待签名列表；成功接管后
        // replacesInstalledAppID 才会清空并进入已安装列表。
        if isSeal, replacesInstalledAppID != nil {
            return true
        }
        // A record without an IPA has no pending install to offer.
        if needsIPAImport && !hasSignedArtifact { return false }
        return belongsInInstalledList == false && belongsInSignedList == false
    }

    var userIdentityKeys: Set<String> {
        // 只比较实际签名后的 Bundle ID（mapped/preferred）
        // 不包含 originalBundleIdentifier：同一原始 IPA 可用不同 Bundle ID 签出多个副本同时安装
        [
            mappedBundleIdentifier,
            preferredBundleIdentifier
        ]
        .compactMap { value -> String? in
            guard let normalized = value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  normalized.isEmpty == false else { return nil }
            return normalized
        }
        .reduce(into: Set<String>()) { result, value in
            result.insert(value)
        }
    }

}
