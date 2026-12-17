import Foundation

/// 液态玻璃的纯判据层：指定名单、版本门槛、diagnostic 分类与失败文案。
///
/// 范围定死（MJ 2026-12-17）：只有微信与 QQ（含 Seal 签的多开）能走这条路。
/// 其他应用不显示、不读、不碰——名单写死在这里，任何入口都必须先过
/// `SealGlassPolicy`，不许在 UI 或服务层另开判断。
enum SealGlassAppKind: String, Equatable, Sendable {
    case weChat
    case qq

    /// 指定名单（写死）：原始 Bundle ID。
    var designatedBundleIdentifier: String {
        switch self {
        case .weChat: "com.tencent.xin"
        case .qq: "com.tencent.mqq"
        }
    }

    var displayName: String {
        switch self {
        case .weChat: "微信"
        case .qq: "QQ"
        }
    }

    /// App Store 版探测用的 URL scheme（须与 project.yml 的
    /// LSApplicationQueriesSchemes 一致，守卫 R149 钉住）。
    var probeScheme: String {
        switch self {
        case .weChat: "weixin"
        case .qq: "mqq"
        }
    }

    /// 核心层进程运行检查用的进程名（不是 Bundle ID）。
    var processName: String {
        switch self {
        case .weChat: "WeChat"
        case .qq: "QQ"
        }
    }

    /// 液态玻璃实验开关存在的最低应用版本。
    var minimumAppVersion: String {
        switch self {
        case .weChat: "8.0.81"
        case .qq: "9.3.95"
        }
    }
}

/// 一个可操作液态玻璃的目标：Seal 签记录或 App Store 版指定应用行。
struct SealGlassTarget: Equatable, Identifiable, Sendable {
    enum Source: Equatable, Sendable {
        case sealSigned
        case appStore
    }

    let kind: SealGlassAppKind
    /// 设备上实际的 Bundle ID：Seal 签为 mapped（多开各一份），
    /// App Store 版为指定名单的原始 ID。
    let bundleIdentifier: String
    let displayName: String
    /// 已知版本（Seal 签记录有）；App Store 版未知为 nil，不假装判版本。
    let version: String?
    let source: Source

    var id: String { bundleIdentifier }
}

/// diagnostic 关键词 → 错误分类。关键词由 ObjC 核心层契约定死，
/// Swift 侧只按子串归类，不解析核心层文案。
enum SealGlassFailureCategory: Equatable, Sendable {
    /// 通道不可用 / 系统已修复（hotd0g-unavailable）。
    case channelUnavailable
    /// 签名形态不支持：通配符 application-identifier。
    case unsupportedSigningForm
    /// carrier 未设置，需引导选文件夹 / iCloud。
    case carrierNotSet
    /// 未登录或找不到实验缓存（mmexpt-not-found / qq-account-not-found）。
    case experimentCacheNotFound
    /// 应用或系统版本太旧。
    case versionTooOld
    /// 目标应用运行中。
    case targetRunning
    /// 找不到目标应用容器。
    case containerNotFound
    /// 其他未分类失败。
    case unknown

    var code: String {
        switch self {
        case .channelUnavailable: "SEAL-GLASS-001"
        case .unsupportedSigningForm: "SEAL-GLASS-002"
        case .carrierNotSet: "SEAL-GLASS-003"
        case .experimentCacheNotFound: "SEAL-GLASS-004"
        case .versionTooOld: "SEAL-GLASS-005"
        case .targetRunning: "SEAL-GLASS-006"
        case .containerNotFound: "SEAL-GLASS-007"
        case .unknown: "SEAL-GLASS-008"
        }
    }
}

enum SealGlassVersionGate: Equatable, Sendable {
    case allowed
    /// 版本未知（App Store 版 / 恢复记录空版本）：不假装判，靠核心层结果。
    case unknown
    case appTooOld(minimum: String)
    case systemTooOld(minimumMajor: Int)
}

enum SealGlassPolicy {
    /// 液态玻璃需要的最低 iOS 大版本。
    static let minimumSystemMajorVersion = 27

    static let designatedKinds: [SealGlassAppKind] = [.weChat, .qq]

    // MARK: - 指定应用识别

    /// 记录是否属于指定名单。原始 ID 精确匹配优先；恢复记录的原始 ID
    /// 可能还带着 `.seal.<TeamID>` 后缀，mapped/preferred 可能是
    /// `<指定ID>.<后缀>` 形态（多开/映射），这两类走前缀兜底。
    static func kind(forRecord record: AppRecord) -> SealGlassAppKind? {
        kind(
            originalBundleIdentifier: record.originalBundleIdentifier,
            mappedBundleIdentifier: record.mappedBundleIdentifier,
            preferredBundleIdentifier: record.preferredBundleIdentifier
        )
    }

    static func kind(
        originalBundleIdentifier: String,
        mappedBundleIdentifier: String?,
        preferredBundleIdentifier: String?
    ) -> SealGlassAppKind? {
        let original = normalized(originalBundleIdentifier)
        for kind in designatedKinds where original == kind.designatedBundleIdentifier {
            return kind
        }
        for kind in designatedKinds {
            let designated = kind.designatedBundleIdentifier
            // 恢复记录：原始 ID 未能剥掉 Seal 映射标记。
            if original.hasPrefix(designated + ".seal.") {
                return kind
            }
            for candidate in [mappedBundleIdentifier, preferredBundleIdentifier] {
                guard let candidate else { continue }
                let value = normalized(candidate)
                if value == designated || value.hasPrefix(designated + ".") {
                    return kind
                }
            }
        }
        return nil
    }

    /// Seal 签记录 → 目标。非指定应用返回 nil（不显示、不读、不碰）。
    static func target(forRecord record: AppRecord) -> SealGlassTarget? {
        guard let kind = kind(forRecord: record) else { return nil }
        let bundleIdentifier = record.mappedBundleIdentifier
            ?? record.preferredBundleIdentifier
            ?? record.originalBundleIdentifier
        let version = record.version.trimmingCharacters(in: .whitespacesAndNewlines)
        return SealGlassTarget(
            kind: kind,
            bundleIdentifier: bundleIdentifier,
            displayName: record.displayName,
            version: version.isEmpty ? nil : version,
            source: .sealSigned
        )
    }

    /// App Store 版指定应用行：URL scheme 探测到、且已安装记录里没有
    /// 同一实际 Bundle ID 时才加行（Seal 签多开的 mapped ID 不同，
    /// 不挡 App Store 版行；同 ID 已有记录则不重复加）。
    static func appStoreTargets(
        probedKinds: Set<SealGlassAppKind>,
        installedRecords: [AppRecord]
    ) -> [SealGlassTarget] {
        let installedIdentifiers = Set(installedRecords.map { record in
            normalized(
                record.mappedBundleIdentifier
                    ?? record.preferredBundleIdentifier
                    ?? record.originalBundleIdentifier
            )
        })
        return designatedKinds.compactMap { kind in
            guard probedKinds.contains(kind),
                  installedIdentifiers.contains(kind.designatedBundleIdentifier) == false
            else { return nil }
            return SealGlassTarget(
                kind: kind,
                bundleIdentifier: kind.designatedBundleIdentifier,
                displayName: kind.displayName,
                version: nil,
                source: .appStore
            )
        }
    }

    // MARK: - 版本门槛

    static func versionGate(
        kind: SealGlassAppKind,
        appVersion: String?,
        systemMajorVersion: Int
    ) -> SealGlassVersionGate {
        guard systemMajorVersion >= minimumSystemMajorVersion else {
            return .systemTooOld(minimumMajor: minimumSystemMajorVersion)
        }
        guard let appVersion,
              let comparison = Version.compareIfValid(appVersion, kind.minimumAppVersion)
        else { return .unknown }
        return comparison == .orderedAscending
            ? .appTooOld(minimum: kind.minimumAppVersion)
            : .allowed
    }

    // MARK: - diagnostic 分类

    static func category(forDiagnostic diagnostic: String) -> SealGlassFailureCategory {
        let text = diagnostic.lowercased()
        // 顺序即优先级：具体关键词先于宽泛的 carrier，
        // 避免 "carrier ... target-running" 之类复合诊断被宽泛词抢走。
        // 只看第一行：核心层 diagnostic 首行是分类关键词，后面跟的是
        // 诊断日志正文，正文里偶然出现的词不能抢分类。
        let firstLine = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        if firstLine.contains("target-running") { return .targetRunning }
        if firstLine.contains("mmexpt-not-found") || firstLine.contains("qq-account-not-found") {
            return .experimentCacheNotFound
        }
        if firstLine.contains("container-not-found") { return .containerNotFound }
        if firstLine.contains("carrier") { return .carrierNotSet }
        if firstLine.contains("application-identifier") { return .unsupportedSigningForm }
        if firstLine.contains("hotd0g-unavailable") || firstLine.contains("hotd0g-backoff") {
            return .channelUnavailable
        }
        return .unknown
    }

    // MARK: - 失败文案

    static func failure(
        category: SealGlassFailureCategory,
        target: SealGlassTarget,
        enabling: Bool,
        detail: String? = nil
    ) -> ImportFailure {
        let name = target.displayName
        let action = enabling ? "开启" : "关闭"
        let reason: String
        let recovery: String
        switch category {
        case .channelUnavailable:
            reason = "液态玻璃通道暂时不可用，\(name)无法\(action)液态玻璃。请完全退出\(name)后稍等一会儿再重试；如果反复出现，可能是系统已修复该入口，需等 Seal 更新适配。"
            recovery = "知道了"
        case .unsupportedSigningForm:
            reason = "Seal 当前的签名形态不支持这条通道（签名标识缺失、通配或不匹配），无法为\(name)\(action)液态玻璃。请重新签名安装 Seal 后再重试。"
            recovery = "知道了"
        case .carrierNotSet:
            // 载体由核心层自动从 iCloud 云盘获取，没有选文件夹的界面；
            // 文案只引导把 iCloud 云盘准备好，不许让用户去找不存在的入口。
            reason = "液态玻璃需要 iCloud 云盘作为载体文件夹，当前拿不到，Seal 无法把设置写进\(name)。请确认已登录 iCloud 并开启 iCloud 云盘，打开「文件」App 确认云盘能正常打开，再重试。"
            recovery = "知道了"
        case .experimentCacheNotFound:
            reason = "在\(name)里找不到实验开关缓存，通常是还没有登录\(name)，或登录后还没生成缓存。请先打开\(name)登录并使用一会儿，完全退出后再重试。"
            recovery = "知道了"
        case .versionTooOld:
            reason = detail ?? "\(name)或系统版本太旧，不支持液态玻璃。"
            recovery = "知道了"
        case .targetRunning:
            reason = "\(name)还在运行。请完全退出\(name)（上滑关闭，不要只切到后台），再重试\(action)液态玻璃。"
            recovery = "知道了"
        case .containerNotFound:
            reason = "找不到\(name)的数据容器，无法\(action)液态玻璃。请确认\(name)已安装并至少打开过一次。"
            recovery = "知道了"
        case .unknown:
            let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            reason = trimmed.isEmpty
                ? "为\(name)\(action)液态玻璃失败，未能确定原因。请完全退出\(name)后重试；仍失败时把 Seal 日志发给作者。"
                : "为\(name)\(action)液态玻璃失败：\(trimmed)。请完全退出\(name)后重试；仍失败时把 Seal 日志发给作者。"
            recovery = "知道了"
        }
        return ImportFailure(
            title: "无法\(action)液态玻璃",
            reason: reason,
            recovery: recovery,
            code: category.code
        )
    }

    static func versionTooOldFailure(
        target: SealGlassTarget,
        gate: SealGlassVersionGate,
        enabling: Bool
    ) -> ImportFailure {
        let detail: String
        switch gate {
        case .appTooOld(let minimum):
            detail = "\(target.displayName)版本太旧（当前 \(target.version ?? "未知")），液态玻璃需要 \(minimum) 或更高版本。请先更新\(target.displayName)。"
        case .systemTooOld(let minimumMajor):
            detail = "系统版本太旧，液态玻璃需要 iOS \(minimumMajor) 或更高版本。"
        case .allowed, .unknown:
            detail = "\(target.displayName)或系统版本太旧，不支持液态玻璃。"
        }
        return failure(category: .versionTooOld, target: target, enabling: enabling, detail: detail)
    }

    private static func normalized(_ bundleIdentifier: String) -> String {
        bundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
