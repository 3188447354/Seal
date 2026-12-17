import Foundation
import SwiftUI

enum AppValidityTone: Equatable, Sendable {
    case success
    case neutral
    case warning
    case danger

    var color: Color {
        switch self {
        case .success: .sealSuccess
        case .neutral: .sealTextSecondary
        case .warning: .sealWarning
        case .danger: .sealDanger
        }
    }
}

struct AppValidityPresentation: Equatable, Sendable {
    let text: String
    let detailText: String
    let tone: AppValidityTone
}

struct InstalledAppFeedbackPresentation: Equatable, Sendable {
    let title: String
    let tone: AppValidityTone
}

enum InstalledAppFeedbackPolicy {
    static func presentation(for app: AppRecord) -> InstalledAppFeedbackPresentation? {
        if app.pendingSignedSnapshot?.installAttemptID != nil {
            return InstalledAppFeedbackPresentation(title: "安装结果待确认", tone: .warning)
        }
        return switch app.signedArtifactStatus {
        case .awaitingVerification where app.isSeal: nil
        case .awaitingVerification:
            InstalledAppFeedbackPresentation(title: "安装结果待确认", tone: .warning)
        case .installFailed:
            InstalledAppFeedbackPresentation(title: "安装失败", tone: .danger)
        case .deviceUnavailable:
            InstalledAppFeedbackPresentation(title: "设备不可用", tone: .warning)
        default: nil
        }
    }
}

enum AppOperationKind: Equatable, Sendable {
    case signing
    case renewal
    case urgentRenewal
    case expiredRenewal
}

struct AppOperationPresentation: Equatable, Sendable {
    let kind: AppOperationKind
    let validity: AppValidityPresentation?

    init(app: AppRecord, now: Date = Date(), certificateExpiryFallback: Date? = nil) {
        let effectiveExpiry = AppSigningPresentationHelpers.effectiveExpirationDate(for: app)
            ?? (app.usesImportedSigningCertificate ? certificateExpiryFallback : nil)
        guard app.belongsInInstalledList, let expiryDate = effectiveExpiry else {
            kind = .signing
            validity = nil
            return
        }

        guard let remaining = SigningExpiryCountdown.remaining(until: expiryDate, now: now) else {
            if app.needsIPAImport, app.entitlementValidationStatus == "待核对设备描述文件" {
                kind = .renewal
                validity = AppValidityPresentation(text: "待核对", detailText: "连接设备后核对有效期", tone: .neutral)
                return
            }
            kind = .expiredRenewal
            validity = AppValidityPresentation(text: "已过期", detailText: "已过期", tone: .danger)
            return
        }

        if remaining.unit == .hours {
            kind = .urgentRenewal
            validity = AppValidityPresentation(text: remaining.text, detailText: remaining.text, tone: .danger)
            return
        }

        // 剩余天数**四舍五入**（2026-09-28 用户反馈）：免费账号 profile 恰好 7 天，
        // 刚签名完读到的剩余是 6.99 天 ⇒ 向下取整会显示「6天」，让人误以为寿命只有 6 天。
        // 四舍五入后刚签完即显示「7天」。
        // ⚠️ 刻意**不用**向上取整：`ceil` 会让「1天」只在恰好 24 小时那一瞬出现
        //（25 小时显示「2天」、23 小时走「小时」分支），把一天的刻度抹掉；
        // 四舍五入能同时保住「刚签完 = 7 天」与「1 天 = 0.5–1.5 天」两个刻度。
        let days = remaining.value
        // 紧急阈值与**显示的天数**同源（`days <= 3`）：数字与颜色必须说同一件事。
        // ⚠️ 若按真实剩余时间判（`interval < 4 * 86_400`），会出现「显示 4 天却是橙色告警」
        // 的半天窗口（剩余 3.5–4.0 天）—— 用户看到的是自相矛盾的一行。
        // 这与改动前的 `floor(...) <= 3` 是**同一种**「数字决定颜色」的形态，只是刻度换成四舍五入。
        let isUrgent = days <= 3
        kind = isUrgent ? .urgentRenewal : .renewal
        validity = AppValidityPresentation(
            text: remaining.text,
            detailText: remaining.text,
            // 充裕期（≥4天）用中性陈述，不使用 success 绿色：剩余可续签天数不是一种“成功”，
            // success 语义保留给证书校验可用（CertificateValidationStatus.available）。
            tone: isUrgent ? .warning : .neutral
        )
    }

    var sheetTitle: String { primaryAction }

    var primaryAction: String {
        switch kind {
        case .signing: "签名并安装"
        // 入口尚未完成身份核验，不能预告一定会安装新 IPA。
        case .renewal, .urgentRenewal, .expiredRenewal: "续签"
        }
    }
}

enum AppImportTimeFormatter {
    static func string(
        from date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let time = shared.dateFormat("HH:mm", calendar: calendar).string(from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            return "今天 \(time)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 \(time)"
        }
        return shared.dateFormat("M月d日 HH:mm", calendar: calendar).string(from: date)
    }

    /// `DateFormatter` 的构造代价是毫秒级，而这个函数在**每一行的 body 里**被调用
    /// （`ImportedAppRow` 的时间行与无障碍标签），批量续签期间每个进度 tick 都会重算全部行。
    /// 缓存按「格式 + 时区」为键：时区变了必须换实例，否则结果整体偏移。
    private static let shared = DateFormatCache()
}

/// 线程安全的 `DateFormatter` 缓存（键：格式 + 时区标识 + locale）。
private final class DateFormatCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: DateFormatter] = [:]

    func dateFormat(_ format: String, calendar: Calendar) -> DateFormatter {
        let key = "\(format)|\(calendar.timeZone.identifier)|\(calendar.identifier)"
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format

        lock.lock()
        // 两个调用方同时构造同一格式时，保留先写入的那个，避免同一 key 存两个实例。
        defer { lock.unlock() }
        if let existing = cache[key] { return existing }
        cache[key] = formatter
        return formatter
    }
}


enum ProfileDisplayStatus: Equatable, Sendable {
    case available
    case expiringSoon
    case expired
    case mismatch
    case pendingValidation
    case missing

    var title: String {
        switch self {
        case .available: "可用"
        case .expiringSoon: "临期"
        case .expired: "已过期"
        case .mismatch: "不匹配"
        case .pendingValidation: "待校验"
        case .missing: "未记录"
        }
    }

    var tone: AppValidityTone {
        switch self {
        case .available: .success
        case .expiringSoon: .warning
        case .expired, .mismatch: .danger
        case .pendingValidation, .missing: .neutral
        }
    }
}

enum AppSigningPresentationHelpers {
    static let renewNowAction = "立即续签"
    /// 签名 / 续签进行中的统一提示：**Seal 自续签与普通 App 同文案**。
    /// 整条链路由 Seal 自己申请后台保活，用户只要不锁屏、不切走即可；
    /// Seal 自续签的「退回主屏幕」由 Seal 自己完成，不再要求用户手按 Home。
    static let keepSealOpenTip = "请保持 Seal 打开，不要锁屏或切换 App。"
    /// Seal 自续签进入安装阶段（上传完成）后的提示。此时 Seal 会自动触发系统级
    /// 回主屏转场，让 iOS 用新版替换旧进程。文案提前说清楚，避免界面瞬间消失被误读成闪退。
    static let sealReturningHomeTip = "正在退回主屏幕，iOS 会用新版替换 Seal；替换完成后重新打开即可。"

    /// 本机私钥状态的说明，不作为续签路径判断。
    static let localCertificateRebuildNote = "本机未保存此证书私钥"
    static let firstSealRenewalNote = "首次使用，请续签一次 Seal，完成本机签名。"

    /// 完整说明（详情页 / 操作抽屉用，能折行读全）。
    static let localCertificateRebuildDetail =
        "本机未保存此证书私钥。续签会先尝试使用 Apple 账号中的有效证书更新描述文件；"
        + "只有 Apple 不再接受该证书时，才需要重新签名。"

    /// 该状态要不要在「证书序列号」行下面加一句说明；不需要时返回 `nil`。
    ///
    /// **只有 `.missingPrivateKey` 才说话**：`.ready` 是正常状态（说了就是噪音），
    /// `.undetermined`（读不到账号密钥）**不能**替用户下结论 —— 那会把「Keychain 暂时读不到」
    /// 说成「你没有证书」，把用户送去重签一次本来不需要重签的续签。
    ///
    /// ⚠️ 两段文案**各有归属，不要互相替代**（用户要求「文案写精准，位置也不要乱」）：
    ///   · `localCertificateNote(for:)` → **完整版**，用于详情页 / 操作抽屉（有空间折行读全，
    ///     用户在这里做「要不要点续签」的决定，需要知道「之后会怎样」）；
    ///   · `localCertificateCompactNote(for:)` → **紧凑版**，用于签名进度卡片
    ///     （那一段正在跑、卡片窄，一行说明本机私钥状态即可）。
    static func localCertificateNote(
        for availability: ProfileOnlyRenewalPolicy.LocalCertificateAvailability,
        isRunningSeal: Bool = false
    ) -> String? {
        availability == .missingPrivateKey ? (isRunningSeal ? firstSealRenewalNote : localCertificateRebuildDetail) : nil
    }

    /// 紧凑版说明（签名进度卡片用）。见上一条的分工说明。
    static func localCertificateCompactNote(
        for availability: ProfileOnlyRenewalPolicy.LocalCertificateAvailability
    ) -> String? {
        availability == .missingPrivateKey ? localCertificateRebuildNote : nil
    }

    /// 「有已导入的新版本还没装上」的说明（详情页 / 操作抽屉用）。
    ///
    /// 🔴 为什么必须有（2026-09-26 用户实测）：把新版 IPA 导入到**已安装**的 Seal 上时，
    /// 记录立刻被写成**新导入包**的版本号（`ImportWorkflow.makeSelfUpdateRecord`），
    /// 于是列表与详情页显示的是**新版本**，而设备上跑的仍是旧版 —— 用户看到的正是
    /// 「显示了 1.3.20，但『关于』里还是 1.3.19」。这句话把两者的关系说清楚：
    /// 列表上的版本号是**待安装的源包**，要续签一次才会真正生效。
    ///
    /// 措辞刻意分两段（与 `localCertificateRebuildDetail` 同一套写法）：
    ///   · 前半句说**这一次会发生什么**（会完整重签并安装）——
    ///     否则用户看到进度条在重传整包会以为「只是续签，怎么又重装了」；
    ///   · 后半句说**以后会怎样**（回到只更新描述文件）——
    ///     否则用户会以为「每次续签都要重装」。
    static let pendingUpdateDetail =
        "已导入的新包还没装上：本次续签会完整签名并安装，装完新包才真正生效；"
        + "之后续签回到只更新签名。"

    /// 该状态要不要说这句话；不需要时返回 `nil`。
    ///
    /// 判据与准入**同源**（`ProfileOnlyRenewalPolicy.hasPendingUpdateSource`）——
    /// 界面说「要重装」而准入走快路径（或反过来）都会让用户白等一次。
    ///
    /// ⚠️ 只对 Seal 生效：只有它自己的运行包能被 `Bundle.main` 读到
    ///（`runningVersion` 由调用方传 `Version.current`）。第三方应用的记录通道本来就会
    /// 因为「缺已装产物」回落完整重签，不需要这句话。
    static func pendingUpdateNote(
        for app: AppRecord,
        runningVersion: String?,
        runningBuildNumber: String? = nil
    ) -> String? {
        // 问题3修复：build 号一致不直接隐藏，继续走指纹判断（hasPendingUpdateSource 内部已处理）。
        // 同 build 异包导入时，靠指纹区分"已装"和"待装"。
        guard app.isSeal,
              ProfileOnlyRenewalPolicy.hasPendingUpdateSource(
                  recordedVersion: app.version,
                  runningVersion: runningVersion,
                  pendingUpdateSourceFingerprint: app.pendingUpdateSourceFingerprint,
                  installedFingerprint: app.installedFingerprint
              ) else {
            return nil
        }
        return pendingUpdateDetail
    }

    /// 证书序列号展示值：完整序列号（只留十六进制、转大写、不截断）。
    /// 行标题固定为「证书序列号」，因此这里不再重复「序列号 · 」前缀。
    static func certificateSerialText(serial: String?) -> String {
        guard let serial, serial.isEmpty == false else { return "签名时创建" }
        return fullSerial(serial)
    }

    static func fullSerial(_ value: String) -> String {
        let normalized = value.filter(\.isHexDigit).uppercased()
        return normalized.isEmpty ? value : normalized
    }

    /// 该应用**实际使用**的描述文件 UUID（独立于状态文案，供「描述文件」行独占一行展示）。
    /// 优先取顶层记录（安装确认后回写的真实 profile），顶层缺失时回退到签名 target，
    /// 主 target 优先于扩展 target —— 与「描述文件」行语义一致：这是主应用的 profile。
    static func profileUUIDText(for app: AppRecord) -> String {
        if let uuid = app.provisioningProfileUUID, uuid.isEmpty == false {
            return uuid
        }
        let targets = app.signingTargets
        let main = targets.first { target in
            guard let mapped = app.mappedBundleIdentifier else { return false }
            return target.bundleIdentifier.caseInsensitiveCompare(mapped) == .orderedSame
        }
        if let uuid = (main ?? targets.first)?.profileUUID, uuid.isEmpty == false {
            return uuid
        }
        return "未记录"
    }

    /// 描述文件创建时间：证明「这次续签真的换了一份本轮新生成的 profile」，
    /// 而不是沿用了旧文件（同版本续签只靠有效期看不出来，见 R07）。
    static func profileCreationDate(for app: AppRecord) -> Date? {
        if let date = app.provisioningProfileCreationDate { return date }
        let targets = app.signingTargets
        let main = targets.first { target in
            guard let mapped = app.mappedBundleIdentifier else { return false }
            return target.bundleIdentifier.caseInsensitiveCompare(mapped) == .orderedSame
        }
        return (main ?? targets.first)?.profileCreationDate
    }

    static func profileStatus(for app: AppRecord, now: Date = Date()) -> ProfileDisplayStatus {
        guard let expiration = profileExpirationDate(for: app) else {
            return app.belongsInInstalledList ? .missing : .pendingValidation
        }
        guard expiration > now else { return .expired }

        if let teamID = app.signingTeamID,
           app.signingTargets.isEmpty == false {
            let hasMatchingTeam = app.signingTargets.contains { target in
                target.teamIdentifier.caseInsensitiveCompare(teamID) == .orderedSame
            }
            if hasMatchingTeam == false { return .mismatch }
        }

        if let signedBundleID = app.mappedBundleIdentifier ?? app.preferredBundleIdentifier,
           app.signingTargets.isEmpty == false {
            let hasMatchingBundleID = app.signingTargets.contains { target in
                target.bundleIdentifier.caseInsensitiveCompare(signedBundleID) == .orderedSame
            }
            if hasMatchingBundleID == false { return .mismatch }
        }

        if let serial = app.certificateSerialNumber, serial.isEmpty == false,
           app.signingTargets.isEmpty == false {
            let expected = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
            let hasMatchingCertificate = app.signingTargets.contains { target in
                target.certificateSerialNumbers.contains { value in
                    SigningCertificateSelectionPolicy.normalizedSerialNumber(value) == expected
                }
            }
            if hasMatchingCertificate == false { return .mismatch }
        }

        if let deviceID = app.signedDeviceIdentifier, deviceID.isEmpty == false,
           app.signingTargets.isEmpty == false {
            let hasMatchingDevice = app.signingTargets.contains { target in
                target.deviceIdentifiers.contains { $0.caseInsensitiveCompare(deviceID) == .orderedSame }
            }
            if hasMatchingDevice == false { return .mismatch }
        }

        if expiration.timeIntervalSince(now) <= 4 * 86_400 { return .expiringSoon }
        return .available
    }

    static func profileExpirationDate(for app: AppRecord) -> Date? {
        let mainExpiry = app.provisioningProfileExpirationDate ?? app.expiryDate
        return ([mainExpiry].compactMap { $0 } + app.signingTargets.map(\.profileExpirationDate)).min()
    }

    static func effectiveExpirationDate(for app: AppRecord) -> Date? {
        app.effectiveSigningExpirationDate
    }
}
