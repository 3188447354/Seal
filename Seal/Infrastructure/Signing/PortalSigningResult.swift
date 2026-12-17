import Foundation

struct PortalSigningResult: Sendable {
    let mappedMainBundleID: String
    let mappedBundleIdentifiers: [String: String]
    let expirationDate: Date
    let signedIPAURL: URL
    let updatedSecret: AccountSecret
    let certificateSerialNumber: String
    let certificateExpirationDate: Date?
    let certificateMachineIdentifier: String?
    let deviceIdentifier: String
    let teamID: String
    let profileBindings: [String: ProvisioningProfileBinding]
    let applicationIdentifiers: [String: String]
    let extensionProfileStrategy: AppExtensionProfileStrategy
    let droppedExtensionBundleIdentifiers: [String]
    /// 用户设置，用于比对缓存与已安装记录；nil 表示自动判断。
    let memoryLimitOverride: Bool?
    let pluginInventory: IPAPluginArtifactInventory?

    var signedSnapshots: [String: SigningCompatibility.Snapshot] = [:]

    var effectiveExpirationDate: Date {
        min(
            profileBindings.values.map(\.expirationDate).min() ?? expirationDate,
            certificateExpirationDate ?? .distantFuture
        )
    }
}
