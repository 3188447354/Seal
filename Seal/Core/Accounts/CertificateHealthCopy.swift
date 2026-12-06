import Foundation

/// User actions for confirmed certificate problems; unknown checks stay unknown.
enum CertificateHealthIssue: Equatable {
    case accountRequiresReaddition
    case privateKeyMissing
    case materialDamaged
    case sealCertificateExpired
    case otherCertificateExpired
    case revoked
    case unconfirmed

    var title: String {
        switch self {
        case .accountRequiresReaddition: "需重新添加 Apple ID"
        case .privateKeyMissing: "本机私钥缺失"
        case .materialDamaged: "本机证书材料损坏"
        case .sealCertificateExpired: "Seal 的证书已过期"
        case .otherCertificateExpired: "其他应用的证书已过期"
        case .revoked: "证书已撤销或不存在"
        case .unconfirmed: "无法确认证书状态"
        }
    }

    var guidance: String {
        switch self {
        case .accountRequiresReaddition:
            CredentialRecoveryPolicy.readditionGuidance
        case .privateKeyMissing, .materialDamaged:
            "请重新添加为 Seal 签名的 Apple ID，然后在“已安装”中点击 Seal，续签一次。"
        case .sealCertificateExpired:
            "请在“已安装”中点击 Seal，重新签名。"
        case .otherCertificateExpired:
            "请在“已安装”中点击对应应用，重新签名。"
        case .revoked:
            "请重新添加对应的 Apple ID，再到“已安装”中重新签名受影响的应用。"
        case .unconfirmed:
            "请下拉刷新签名证书页，重新检查。若提示 Apple ID 需要验证，请重新添加该账号。"
        }
    }

    static func resolve(
        health: CertificateHealthStatus?,
        accountRequiresReaddition: Bool,
        isSealSigner: Bool?
    ) -> Self? {
        if accountRequiresReaddition { return .accountRequiresReaddition }
        guard let health else { return nil }
        if health.portalPresence == .invalid { return .revoked }
        if health.expirationState == .invalid {
            guard let isSealSigner else { return .unconfirmed }
            return isSealSigner ? .sealCertificateExpired : .otherCertificateExpired
        }
        // A temporarily unreadable keychain does not establish missing keys.
        if health.keychainReadable != .valid { return .unconfirmed }
        if health.appleIDMatch == .invalid { return .accountRequiresReaddition }
        if health.hasLocalCertificateMaterial == false { return .privateKeyMissing }
        if health.hasLocalCertificateMaterial == true, health.p12Readable == .invalid { return .materialDamaged }
        if health.localPrivateKey == .invalid { return .privateKeyMissing }
        return health.isUsable ? nil : .unconfirmed
    }
}
