import Foundation

/// 一次导入要提交成什么。
///
/// 默认 `.newRecord`（新建一条待签名记录）—— 这也是「同一个 IPA 导入多个副本、
/// 用不同 Bundle ID 分别签名同时安装」那条路径的形态。
/// `.replaceInstalled` 是**覆盖更新**：用新导入的 IPA 替换一条**已安装**记录，
/// 由用户在导入确认页显式选择（判据见 `ImportReplacementPolicy`）。
enum ImportCommitTarget: Equatable, Sendable {
    case newRecord
    case newCopy
    case replaceInstalled(appID: UUID)
}

/// 版本比较结果：用于导入时判断是升级、同版本还是降级
enum VersionCheckResult: Equatable, Sendable {
    /// 新记录，没有已存在的同 Bundle ID 记录
    case newApp
    /// 高版本：正常升级，直接覆盖
    case upgrade(oldVersion: String, newVersion: String)
    /// 同版本同构建号：继续导入前需确认，覆盖目标固定为本次比较的记录
    case alreadyLatest(version: String, installedAppID: UUID)
    /// 同版本但原始 IPA 已丢失：允许用户重新导入以恢复可管理的源文件
    case sameVersionRecovery(version: String)
    /// 低版本：降级警告，需要用户二次确认
    case downgrade(oldVersion: String, newVersion: String)
    /// 同营销版本但构建号更高：视为升级（例如 v0.1.0 build 68 → build 69）
    case buildUpgrade(oldBuild: String, newBuild: String, version: String)
    /// 同营销版本但构建号更低：视为降级
    case buildDowngrade(oldBuild: String, newBuild: String, version: String)
    /// 已安装记录没有保存旧版本（例如重装 Seal 后从设备恢复的记录），新 IPA 版本有效，
    /// 可以按首次补录版本进入覆盖签名流程。
    case missingInstalledVersion(newVersion: String)
    /// 版本号无法按数字段解析，不猜测升级或降级
    case unreadableVersion
}

extension VersionCheckResult {
    /// 同一构建已有独立的选择弹窗，应用内主动检查更新仍只走自更新。
    func offersSealCopy(explicitUpdate: Bool, hasRunningTarget: Bool) -> Bool {
        guard hasRunningTarget, !explicitUpdate else { return false }
        switch self {
        case .upgrade, .downgrade, .buildUpgrade, .buildDowngrade: return true
        case .newApp, .alreadyLatest, .sameVersionRecovery, .missingInstalledVersion, .unreadableVersion:
            return false
        }
    }

    /// Explicit updater requests always keep the target. For the same build
    /// the existing confirmation still lets the user choose an independent copy.
    func bindsSealUpdate(explicit: Bool, certificateImport: Bool) -> Bool {
        if explicit { return true }
        if case .alreadyLatest = self { return false }
        return certificateImport
    }

    /// The download center stages a separate pending record. Only a verified
    /// upgrade may carry a link to the installed Seal; it never installs here.
    func downloadTarget(isSelfUpdate: Bool, installedID: UUID?) -> ImportCommitTarget {
        guard isSelfUpdate, let installedID else { return .newCopy }
        switch self {
        case .upgrade, .buildUpgrade: return .replaceInstalled(appID: installedID)
        default: return .newCopy
        }
    }
}
