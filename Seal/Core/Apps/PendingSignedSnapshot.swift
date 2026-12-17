import Foundation

/// 两阶段提交的草稿：签名/续签阶段先写这里，确认成功后整体转正到 AppRecord 顶层。
/// nil = 无进行中的签名/续签。UI 只读顶层 committed 值，不读这里。
struct PendingSignedSnapshot: Codable, Equatable, Sendable {
    var expiryDate: Date?
    var provisioningProfileUUID: String?
    var provisioningProfileName: String?
    var provisioningProfileCreationDate: Date?
    var provisioningProfileExpirationDate: Date?
    var certificateSerialNumber: String?
    var signingTargets: [SigningTargetRecord]
    var extensionSnapshots: [PendingExtensionSnapshot]
    /// 内存限制设置随签名产物暂存；只有安装核验成功后才转为 AppRecord 的已应用状态。
    var appliedMemoryLimitMode: Int? = nil
    var installedPluginPaths: [String]? = nil
    var customizationChanged: Bool? = nil
    var otaSubmittedAt: Date? = nil
    var usesPublicOTA: Bool? = nil
    // Only present during a paired certificate overwrite. Legacy certificate attempts are OTA.
    var pairedCertificateInstall: Bool? = nil
    var networkRoute: OperationNetworkRoute? = nil
    var identity: SigningIdentity? = nil
    var renewalRoundID: UUID? = nil
    /// 普通安装的本次设备命令标识。仅当 native 安装超时/取消后仍在设备端执行时保留，
    /// 用于拒绝旧尝试迟到结果覆盖新尝试，并在结果到达后结算。
    var installAttemptID: UUID? = nil
    var wasInstalledBeforeAttempt: Bool = false

    struct PendingExtensionSnapshot: Codable, Equatable, Sendable {
        var bundleIdentifier: String
        var provisioningProfileUUID: String?
        var provisioningProfileName: String?
        var provisioningProfileExpirationDate: Date?
        var certificateSerialNumber: String?
    }

    struct SigningIdentity: Codable, Equatable, Sendable {
        var bundleIdentifier: String
        let accountID: UUID?
        let teamID: String
        let deviceIdentifier: String?
        let signedAt: Date
        let entitlementValidationStatus: String
        let capabilityValidationStatus: String
        let extensionProfileStrategy: AppExtensionProfileStrategy
        let extensions: [AppExtensionRecord]
        let removedExtensionBundleIdentifiers: [String]

        func apply(to app: inout AppRecord) {
            app.mappedBundleIdentifier = bundleIdentifier
            app.preferredBundleIdentifier = bundleIdentifier
            app.accountID = accountID
            app.signingTeamID = teamID
            app.signedDeviceIdentifier = deviceIdentifier
            app.lastSignedAt = signedAt
            app.entitlementValidationStatus = entitlementValidationStatus
            app.capabilityValidationStatus = capabilityValidationStatus
            app.extensionProfileStrategy = extensionProfileStrategy
            app.extensions = extensions
            app.removedExtensionBundleIdentifiers = removedExtensionBundleIdentifiers
        }
    }
}

extension PendingSignedSnapshot {
    private enum CodingKeys: String, CodingKey {
        case expiryDate
        case provisioningProfileUUID
        case provisioningProfileName
        case provisioningProfileCreationDate
        case provisioningProfileExpirationDate
        case certificateSerialNumber
        case signingTargets
        case extensionSnapshots
        case appliedMemoryLimitMode
        case installedPluginPaths
        case customizationChanged
        case otaSubmittedAt
        case usesPublicOTA
        case pairedCertificateInstall
        case networkRoute
        case identity
        case renewalRoundID
        case installAttemptID
        case wasInstalledBeforeAttempt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        expiryDate = try container.decodeIfPresent(Date.self, forKey: .expiryDate)
        provisioningProfileUUID = try container.decodeIfPresent(String.self, forKey: .provisioningProfileUUID)
        provisioningProfileName = try container.decodeIfPresent(String.self, forKey: .provisioningProfileName)
        provisioningProfileCreationDate = try container.decodeIfPresent(Date.self, forKey: .provisioningProfileCreationDate)
        provisioningProfileExpirationDate = try container.decodeIfPresent(Date.self, forKey: .provisioningProfileExpirationDate)
        certificateSerialNumber = try container.decodeIfPresent(String.self, forKey: .certificateSerialNumber)
        signingTargets = try container.decode([SigningTargetRecord].self, forKey: .signingTargets)
        extensionSnapshots = try container.decode([PendingExtensionSnapshot].self, forKey: .extensionSnapshots)
        appliedMemoryLimitMode = try container.decodeIfPresent(Int.self, forKey: .appliedMemoryLimitMode)
        installedPluginPaths = try container.decodeIfPresent([String].self, forKey: .installedPluginPaths)
        customizationChanged = try container.decodeIfPresent(Bool.self, forKey: .customizationChanged)
        otaSubmittedAt = try container.decodeIfPresent(Date.self, forKey: .otaSubmittedAt)
        usesPublicOTA = try container.decodeIfPresent(Bool.self, forKey: .usesPublicOTA)
        pairedCertificateInstall = try container.decodeIfPresent(Bool.self, forKey: .pairedCertificateInstall)
        networkRoute = try container.decodeIfPresent(OperationNetworkRoute.self, forKey: .networkRoute)
        identity = try container.decodeIfPresent(SigningIdentity.self, forKey: .identity)
        renewalRoundID = try container.decodeIfPresent(UUID.self, forKey: .renewalRoundID)
        installAttemptID = try container.decodeIfPresent(UUID.self, forKey: .installAttemptID)
        wasInstalledBeforeAttempt = try container.decodeIfPresent(Bool.self, forKey: .wasInstalledBeforeAttempt) ?? false
    }
}

extension AppRecord {
    /// pending → committed 转正：安装/注入确认后，把草稿整体写到顶层并清空。
    /// 无 pending 时直接返回。UI 只读顶层。
    mutating func commitPendingSnapshot() {
        guard let pending = pendingSignedSnapshot else { return }
        pending.identity?.apply(to: &self)
        provisioningProfileUUID = pending.provisioningProfileUUID
        provisioningProfileName = pending.provisioningProfileName
        provisioningProfileCreationDate = pending.provisioningProfileCreationDate
        provisioningProfileExpirationDate = pending.provisioningProfileExpirationDate
        expiryDate = pending.expiryDate
        certificateSerialNumber = pending.certificateSerialNumber
        signingTargets = pending.signingTargets
        if let mode = pending.appliedMemoryLimitMode { appliedMemoryLimitMode = mode }
        if let paths = pending.installedPluginPaths { installedPluginPaths = paths }
        for snapshot in pending.extensionSnapshots {
            if let index = extensions.firstIndex(where: { $0.mappedBundleIdentifier == snapshot.bundleIdentifier }) {
                extensions[index].provisioningProfileUUID = snapshot.provisioningProfileUUID
                extensions[index].provisioningProfileName = snapshot.provisioningProfileName
                extensions[index].provisioningProfileExpirationDate = snapshot.provisioningProfileExpirationDate
                extensions[index].certificateSerialNumber = snapshot.certificateSerialNumber
            }
        }
        pendingSignedSnapshot = nil
    }

    /// 丢弃 pending（失败/回滚时），顶层保持旧的已确认值。
    mutating func discardPendingSnapshot() {
        pendingSignedSnapshot = nil
    }
}
