import Foundation
import UIKit
@preconcurrency import AltSign

enum ApplePortalSigningStage {
    case account
    case device
    case preparingBundle
    case certificate
    case appID
    case provisioningProfile
    case signing
    case packaging
}

enum ApplePortalAppIDResolver {
    static func matches(
        existingBundleIdentifier: String,
        requestedBundleIdentifier: String
    ) -> Bool {
        existingBundleIdentifier.caseInsensitiveCompare(requestedBundleIdentifier) == .orderedSame
    }

    /// 创建 App ID 的**顺序**：主 App 必须排在最前。
    ///
    /// ⚠️ 顺序就是安全本身（2026-09-17）。免费账号的 App ID 名额是共享资源，而多扩展
    /// App 一次会连续建立多个 ID。主 App 优先能在名额不足时尽早给出准确失败，避免
    /// 先消耗扩展 ID 再发现主包无法完成；扩展永远不会被删除来换取半成品安装。
    ///
    /// 抽成纯函数是为了能写单测 —— 它的错法只在真机上可见：名额充足时两种顺序结果完全一样。
    static func preparationOrder(
        mappings: [String: String],
        mappedMainBundleID: String
    ) -> [(original: String, mapped: String)] {
        mappings
            .map { (original: $0.key, mapped: $0.value) }
            .sorted { lhs, rhs in
                let lhsIsMain = lhs.mapped == mappedMainBundleID
                let rhsIsMain = rhs.mapped == mappedMainBundleID
                if lhsIsMain != rhsIsMain { return lhsIsMain }
                return lhs.original < rhs.original
            }
    }
}

/// App ID 注册名额的预检策略。
///
/// Apple 的可见 App ID 数量和可注册额度不是同一个值。只有 Apple 在本次
/// `listAppIds` 回复中明确给出非负的 `availableQuantity`，才可以安全地在
/// 写入前拒绝；缺失或负数都必须交给 Apple 的 addAppID 请求最终裁决。
enum ApplePortalAppIDQuotaPolicy {
    static func shouldStopBeforeRegistration(required: Int, available: Int?) -> Bool {
        guard let available, available >= 0 else { return false }
        return required > available
    }
}

/// 已存在 App ID 的能力写入判据。
///
/// Apple 门户返回的 `features` 已经包含每个目标开关时，重复调用 `updateAppId` 没有任何
/// 产物收益，却可能被 Apple 以临时服务错误拒绝。保持与 SideStore 的短路语义一致：
/// 只补齐本次请求缺失或关闭的开关，不擅自关闭门户上已有的其他能力。
enum ApplePortalAppIDFeatureUpdatePolicy {
    static func needsPortalUpdate(
        currentFeatureValues: [String: String],
        targetFeatureValues: [String: String]
    ) -> Bool {
        targetFeatureValues.contains { feature, targetValue in
            currentFeatureValues[feature] ?? "false" != targetValue
        }
    }
}

enum ApplePortalSigningFailure {
    static func profileOnlyAppIDMissing() -> ImportFailure {
        ImportFailure.profileOnlyAppIDMissing(operation: .renew)
    }

    static func make(stage: ApplePortalSigningStage, error: Error) -> ImportFailure {
        if let failure = error as? ImportFailure, failure.code == "SEAL-MEMORY-101" { return failure }
        if AppleServiceFailurePolicy.isTemporaryAuthenticationRejection(error) {
            return AppleServiceFailurePolicy.temporaryAuthenticationRejectionFailure(
                underlying: error,
                operation: .sign,
                origin: .applePortal
            )
        }
        if AppleServiceFailurePolicy.isRateLimited(error) {
            return AppleServiceFailurePolicy.rateLimitedFailure(underlying: error)
        }
        // anisette 候选全灭必须排在泛化网络判据之前：它同为网络错误，但根源是
        // 本机网络连不上 anisette 服务，与 Apple 开发者服务无关（SEAL-ANI-116，
        // 与 FailureClassifier 同口径，见 parts-0152/part-6.md）。
        if AppleServiceFailurePolicy.transportAttribution(for: error) == .anisetteServersUnreachable {
            return AppleServiceFailurePolicy.anisetteServersUnreachableFailure(
                underlying: error,
                operation: .sign,
                origin: .applePortal
            )
        }
        if AppleServiceFailurePolicy.isNetworkError(error) {
            return AppleServiceFailurePolicy.networkFailure(
                underlying: error,
                code: "SEAL-NET-102",
                operation: .sign
            )
        }
        let diagnostic = ErrorDiagnosticFormatter.diagnostic(for: error)
        let details: (title: String, reason: String, recovery: String, code: String)
        switch stage {
        case .account:
            // 统一走 isSessionExpiredError，不再用 `diagnostic.contains("1100")` 这类子串匹配 ——
            // 形如 `com.example.app1100` 的 Bundle ID 报错会被误判成会话过期，
            // 把「Bundle ID 不可用」错报成「登录过期」，引导用户去做无用功。
            if ApplePortalSigningService.isSessionExpiredError(error) {
                details = (
                    "登录过期了",
                    "这个 Apple ID 的登录过期了，需要重新验证一次才能继续签名或续签。",
                    "去「我的」重新验证",
                    "SEAL-AUTH-107"
                )
            } else {
                details = (
                    "Apple 账户操作失败",
                    "Apple 返回了无法分类的账户错误。账号状态未改变。",
                    "重试",
                    "SEAL-VERIFY-500"
                )
            }
        case .device:
            details = (
                "设备注册失败",
                "Apple 返回：设备注册未完成。",
                "检查设备配对",
                "SEAL-DEVICE-203"
            )
        case .preparingBundle:
            return ImportFailure(
                title: "IPA 准备失败",
                reason: "Seal 在读取或解压原始 IPA、准备应用文件时遇到本地文件错误。此时还没有进入最终打包或设备安装。\n详情：\(diagnostic)",
                recovery: "重新导入该应用的原始 IPA 后重试；如果仍失败，请把原始 IPA 和最新日志一起发给作者。",
                code: "SEAL-SIGN-505",
                condition: .signedArtifactInvalid,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .sign,
                origin: .fileStore
            )
        case .certificate:
            return certificateFailure(error: error, diagnostic: diagnostic)
        case .appID:
            return appIDFailure(error: error, diagnostic: diagnostic)
        case .provisioningProfile:
            return ImportFailure(
                title: "Apple 未完成描述文件生成",
                reason: "Apple 未返回可识别的描述文件生成失败原因。此结果不能据此判断为网络、账号或扩展问题。",
                recovery: "稍后重新签名；若持续出现，请导出日志后联系支持。",
                code: "SEAL-PROFILE-303",
                condition: .unexpected,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .applePortal
            )
        case .signing:
            details = (
                "签名失败",
                "签名工具未能完成当前 IPA。\n详情：\(diagnostic)",
                "重试",
                "SEAL-SIGN-501"
            )
        case .packaging:
            details = (
                "打包失败",
                "签名后的 IPA 无法完成打包。\n详情：\(diagnostic)",
                "检查设备剩余存储空间后重试；仍失败请重新签名",
                "SEAL-SIGN-502"
            )
        }
        return ImportFailure(
            title: details.title,
            reason: details.reason,
            recovery: details.recovery,
            code: details.code
        )
    }

    fileprivate static func appIDFailure(error: Error, diagnostic: String) -> ImportFailure {
        let nsError = error as NSError
        let rawMessage = nsError.localizedDescription
        let normalized = rawMessage.lowercased()

        // 此时 Apple 返回了会话过期，但源码只有「发生于 App ID 注册」这一事实；
        // 它不足以证明账号已失效、服务限流或本地网络故障，不能将其中任何一种写成原因。
        if ApplePortalSigningService.isSessionExpiredError(error) {
            return ImportFailure(
                title: "Apple 未完成 App ID 注册",
                reason: "Apple 在注册 App ID 时返回了「会话已过期」。仅凭这一结果无法确认是登录状态、Apple 服务还是其他环节导致。",
                recovery: "等几分钟后重新签名；若仍提示会话已过期，再到「我的」重新验证 Apple ID。",
                code: "SEAL-AUTH-107",
                condition: .unexpected,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .applePortal
            )
        }

        if nsError.code == 3011
            || normalized.contains("bundle identifier is unavailable")
            || normalized.contains("already registered by another developer account")
            || normalized.contains("bundle identifier unavailable") {
            return ImportFailure(
                title: "Bundle ID 已被占用",
                reason: "这个 Bundle ID 已被其他开发者账号注册，当前账号无法使用。",
                recovery: "更换一个新的 Bundle ID，或使用注册该 Bundle ID 的原账号签名",
                code: "SEAL-APPID-302"
            )
        }

        // 免费账号 App ID 数量上限（7 天内最多注册 10 个）。
        // 覆盖 AltStore 老错误码 1009，以及新一代 AltSign 使用的 Apple 原生错误码 3013
        //（过去漏匹配 3013，落进下方通用「App ID 创建失败」分支，被误报成网络问题）。
        if Self.isAppIDRegistrationLimit(error, normalized: normalized) {
            return ImportFailure(
                title: "Apple 暂时拒绝新建 App ID",
                reason: "Apple 的 7 天注册额度暂不可用。列表中的 App ID 数量只代表当前仍存在的项目；近 7 天内已删除或替换的注册也可能计入额度。",
                recovery: "请等待最近一次新建满 7 天后再试，或使用已注册的 Bundle ID / 其他 Apple ID",
                code: "SEAL-APPID-304",
                condition: .appIDRegistrationLimit,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .applePortal
            )
        }

        return ImportFailure(
            title: "Apple 未完成 App ID 注册",
            reason: "Apple 未返回可识别的 App ID 注册失败原因。此结果不能据此判断为网络、账号或 Bundle ID 问题。",
            recovery: "稍后重新签名；若持续出现，请导出日志后联系支持。",
            code: "SEAL-APPID-303",
            condition: .unexpected,
            action: .waitThenRetry,
            retryDisposition: .manual,
            operation: .sign,
            origin: .applePortal
        )
    }

    /// 免费账号「7 天内最多注册 10 个 App ID」的识别。
    ///
    /// 关键点：该限制是 **Apple 的 7 天滑动窗口计数**，不是「当前存活的 App ID 数量」，
    /// 所以 `fetchAppIDs` 返回的 `existing.count`（当前存活数）少也可能命中 ——
    /// 本地预检放行后，真实 `addAppID` 仍会报错，必须靠这里兜底识别，避免误报成网络问题。
    /// 错误码时代差异：AltStore 老实现用 1009，新一代 AltSign 用 Apple 原生 3013。
    fileprivate static func isAppIDRegistrationLimit(
        _ error: Error,
        normalized: String
    ) -> Bool {
        let code = (error as NSError).code
        if code == 1009 || code == 3013 { return true }
        return normalized.contains("maximum")
            || normalized.contains("limit")
            || normalized.contains("too many")
            || normalized.contains("no more")
            || normalized.contains("every 7 days")
            || normalized.contains("10 app ids")
            || (normalized.contains("app id")
                && (normalized.contains("exceed") || normalized.contains("reached") || normalized.contains("register")))
    }

    private static func certificateFailure(error: Error, diagnostic: String) -> ImportFailure {
        let nsError = error as NSError
        let rawMessage = nsError.localizedDescription
        let normalized = rawMessage.lowercased()

        if let failure = CertificateRequestFailurePolicy.requestFailure(error: error, limitCode: "SEAL-CERT-204a") {
            return failure
        }

        if normalized.contains("network")
            || normalized.contains("timed out")
            || normalized.contains("cannot connect")
            || nsError.domain == NSURLErrorDomain {
            return ImportFailure(
                title: "Apple 证书请求未完成",
                reason: "与 Apple 证书服务的请求超时或未能连接。此结果不能据此判断为本地 Wi-Fi、设备隧道或账号问题。",
                recovery: "稍后重新签名；若持续出现，请导出日志后联系支持。",
                code: "SEAL-CERT-205",
                condition: .unexpected,
                action: .retry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .applePortal
            )
        }

        if normalized.contains("unauthorized")
            || normalized.contains("authentication")
            || normalized.contains("session")
            || normalized.contains("forbidden") {
            // Apple 的这些宽泛认证文本不能证明凭据失效或服务限流；
            // 因此只给出保守、可逆的等待重试出口，不把推测写成失败原因。
            return ImportFailure(
                title: "Apple 未完成证书请求",
                reason: "Apple 在证书请求阶段返回了认证相关信息，但未提供足以确认账号状态的具体原因。",
                recovery: "等几分钟后重新签名；若持续出现，再到「我的」重新验证 Apple ID。",
                code: "SEAL-AUTH-102c",
                condition: .unexpected,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .applePortal
            )
        }

        return ImportFailure(
            title: "Apple 未完成证书准备",
            reason: "Apple 未返回可识别的证书准备失败原因。此结果不能据此判断为网络或设备存储问题。",
            recovery: "稍后重新签名；若持续出现，请导出日志后联系支持。",
            code: "SEAL-CERT-203",
            condition: .unexpected,
            action: .waitThenRetry,
            retryDisposition: .manual,
            operation: .sign,
            origin: .applePortal
        )
    }

}

/// AltSign 回调式 API 的 async 包装 + 超时保护。
///
/// 意图：AltSign 内部 URLSession 没有设置超时，Apple 服务器不响应时回调永远不触发，UI 会永久卡住。
///
/// **必须用 `HardTimeout`（非结构化任务竞速），不能用 `withThrowingTaskGroup`。**
/// 任务组退出前必须等所有子任务结束，`cancelAll()` 只能设置协作取消标记；ALTAppleAPI 的回调一旦
/// 不返回，子任务就永远不结束，超时错误便永远抛不出来 —— 等于没有超时，UI 无限等待。
/// 本仓 `HardTimeout` 就是为修掉这个写法而写的（同类实现见 `AppleAccountClient.withTimeout`、
/// `MinimuxerInstallChannel.withHardTimeout`）。此处此前仍是 task group 写法，2026-09-14 修正。
/// Apple 开发者服务请求节流器。
///
/// **为什么需要它**：Apple 对免费账号（Personal Team）的开发者服务请求有频率限制。
/// 抖音这类「主 App + 8 个扩展」的 IPA 需要在 Phase 1 连续创建 9 个 App ID
///（每个还要 updateFeatures）、Phase 2 再连续申请 9 个描述文件 —— 短时间二十余次
/// 连发请求会触发 Apple 侧掐断会话，返回 1100 "Your session has expired. Please log in."。
///
/// **为什么可以判定是限流而不是真过期**（2026-09-16 用户日志）：每一次 AUTH-107 报错前
/// 1–3 秒都有一条「证书决策」成功日志。证书申请能成功，说明 session 在 Apple 服务端
/// 仍然有效；紧接着 App ID 阶段就报 1100，只可能是请求过密。这也解释了用户反馈的
/// 「无论怎样重新验证 Apple ID 都会报错失效」—— 重新登录拿到新 session，密集请求
/// 再次触发限流，形成死循环。
///
/// **为什么放在 `withAppleTimeout` 里**：它是所有 Apple 请求的唯一入口，
/// 一处覆盖全部调用点，不必逐个包装（也不会漏掉将来新增的调用）。
/// 节流器只在「相邻请求间隔小于下限」时才等待，因此对本来就慢的操作
///（如 `waitForCreatedCertificate` 的 500ms 轮询）零影响。
actor AppleRequestThrottle {
    static let shared = AppleRequestThrottle()

    /// 相邻 Apple 请求的最小间隔。取值依据：把二十余次连发拉长到数秒量级，
    /// 足以避开免费账号的短时频率限制，同时不让正常单 App 签名明显变慢。
    private static let minimumInterval: TimeInterval = 0.4

    private var lastRequestAt: Date?

    func wait() async {
        if let lastRequestAt {
            let elapsed = Date().timeIntervalSince(lastRequestAt)
            let remaining = Self.minimumInterval - elapsed
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
        lastRequestAt = Date()
    }
}

func withAppleTimeout<T: Sendable>(
    _ seconds: UInt64 = 20,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    // 先过全局节流，再发请求：这是所有 Apple 请求的必经之路。
    await AppleRequestThrottle.shared.wait()
    do {
        return try await HardTimeout.run(seconds: TimeInterval(seconds), operation)
    } catch is HardTimeout.TimeoutError {
        // 文案保持不变：上层按这条 description 归类，改动会波及错误码口径。
        throw URLError(.timedOut, userInfo: [
            NSLocalizedDescriptionKey: "Apple 服务器响应超时（\(seconds) 秒），请检查网络或代理后重试"
        ])
    }
}

actor ApplePortalSigningService {
    private struct SessionValidationKey: Hashable, Sendable {
        let accountIdentifier: String
        let teamIdentifier: String
        let operation: String
        let credentialFingerprint: String
    }

    private struct SessionValidationSnapshot: Sendable {
        let dsid: String
        let authToken: String
        let usesCompatibleMacIdentity: Bool
    }

    private struct SessionValidationFlight {
        let id: UUID
        let task: Task<SessionValidationSnapshot, Error>
    }

    private struct AppIDInventoryFlight {
        let id: UUID
        let generation: UInt64
        let bypassCache: Bool
        let task: Task<LegacyBox<ALTAppIDInventory>, Error>
    }

    private typealias PreviousProfile = ProvisioningProfileBinding.PreviousProfile
    private var recentRenewalResponses = ProvisioningProfileBinding.RecentResponses()
    private let anisetteProvider: any AnisetteProvider
    private let signingWorkspace: SigningWorkspace
    private let logStore: SealLogStore?
    // 对齐 AltStore：防止并发签名时重复创建 App Group
    // App Group 操作通过 actor 串行化；批量签名为串行循环，无并发创建风险

    // MARK: - 批量门户读缓存（2026-10-03，续签提速）
    //
    // 批量续签里 N 个 App 共享同一账号/Team：`fetchTeams` / `ensureDevice` / `fetchAppIDs`
    // 的返回对它们**完全相同**，逐 App 重拉是纯浪费（每个 1 次 Apple RTT，3 个 App 就是
    // 9 次冗余请求）。TTL 5 分钟 —— 一轮批量通常 1–2 分钟，覆盖它绰绰有余。
    //
    // ⚠️ 只缓存**读**：`fetchProvisioningProfile`（申请/重建描述文件）是写操作，
    // 逐目标必须真发（R33：写操作不开超时重试、不许合并）。
    // ⚠️ 写成功即失效：`addAppID` 成功后对应 Team 的 App ID 列表缓存立即清掉，
    // 否则同一批量里后一个 App 会拿着缺新 App ID 的旧列表去匹配。
    // ⚠️ `bundleIdentifierUnavailable` 的恢复性重拉必须 bypass —— 它就是要「再看一眼」
    // 远端到底有没有，不能拿缓存糊弄（见调用点的注释）。
    //
    // 状态全是 actor 私有、可变访问全被 actor 串行化 ⇒ 不需要 Sendable 标注。
    //
    // ⚠️ Team 列表缓存已于 2026-10-22 抽成跨服务共享的 `PortalTeamCache`：
    // 证书 / 库存服务与本服务共用同一份，会话验证的实时结果回填后，
    // 同一轮签名不再为同一份团队列表反复发 `listTeams`（详见该文件头注释）。
    private static let portalReadCacheTTL: TimeInterval = 5 * 60
    nonisolated let teamCache: PortalTeamCache
    private var cachedAppIDsByTeamIdentifier: [String: (inventory: ALTAppIDInventory, fetchedAt: Date)] = [:]
    private var appIDInventoryGenerationByTeamIdentifier: [String: UInt64] = [:]
    private var appIDInventoryFlightsByTeamIdentifier: [String: AppIDInventoryFlight] = [:]
    private var cachedDevicesByTeamAndDeviceIdentifier: [String: (device: ALTDevice, fetchedAt: Date)] = [:]
    // 性能：证书列表也加批量缓存（2026-10-04）。profile-only 准入和完整重签每 App
    // 各拉一次，同一 Team 一轮批量里不变。写成功（addCertificate）即失效。
    private var cachedCertificatesByTeamIdentifier: [String: (certs: [ALTX509Certificate], fetchedAt: Date)] = [:]
    // Only join the same session validation while it is actively running. The entry is
    // removed before the task completes.
    private var sessionValidationFlights: [SessionValidationKey: SessionValidationFlight] = [:]

    // MARK: 会话核验 TTL 缓存（2026-11-24，用户需求「签名全程无感提速」）
    //
    // 旧行为是「每次签名都实时核验、结果不缓存」（单飞只合并并发）⇒ 连续签 N 个 App
    // 就打 N 次 `listTeams`（每次 1–10 秒，网络差更久）。现在：
    //   ① 核验成功后的快照按「账号 + Team + 凭据指纹」缓存 10 分钟，TTL 内直接复用；
    //   ② 缓存快照的 authToken 必须与本次传入凭据一致 —— 重新登录换了 token ⇒ 自动失效；
    //   ③ 任何门户请求撞上会话过期（1100）即清空整份缓存（`withSessionRecovery` 的
    //      重试判定处），恢复路径随即真实重验，不会拿旧快照糊弄；
    //   ④ 撤销决策的最新证书清单等「必须看当下」的请求**不在此列**，依旧实时
    //      （2026-10-22 台账规则中仅「会话验证实时请求不省」一条被本缓存取代）。
    private static let sessionValidationTTL: TimeInterval = 10 * 60
    private var sessionValidationSnapshots: [SessionValidationCacheKey: (snapshot: SessionValidationSnapshot, validatedAt: Date)] = [:]

    /// 会话核验快照是否仍在 TTL 内 —— **纯函数**，可单测。
    static func isSessionValidationFresh(validatedAt: Date, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(validatedAt)
        return age >= 0 && age <= sessionValidationTTL
    }

    private struct SessionValidationCacheKey: Hashable, Sendable {
        let accountIdentifier: String
        let teamIdentifier: String
        let credentialFingerprint: String
    }

    /// 缓存条目是否仍新鲜 —— **纯函数**，判据与三处调用点同源（可单测）。
    static func isPortalReadCacheFresh(
        fetchedAt: Date,
        now: Date = Date(),
        ttl: TimeInterval = portalReadCacheTTL
    ) -> Bool {
        now.timeIntervalSince(fetchedAt) < ttl
    }

    static func shouldUseCachedTeams(
        bypassCache: Bool,
        fetchedAt: Date,
        now: Date = Date()
    ) -> Bool {
        bypassCache == false && isPortalReadCacheFresh(fetchedAt: fetchedAt, now: now)
    }

    /// App ID 写操作成功后调用：对应 Team 的列表缓存立即失效。
    private func invalidateAppIDsCache(forTeamIdentifier teamIdentifier: String) {
        cachedAppIDsByTeamIdentifier.removeValue(forKey: teamIdentifier)
        appIDInventoryGenerationByTeamIdentifier[teamIdentifier, default: 0] &+= 1
        // 已启动的只读请求可自然结束，但不能再覆盖写入后的新状态。
        appIDInventoryFlightsByTeamIdentifier.removeValue(forKey: teamIdentifier)
    }

    /// 证书写操作成功后调用：对应 Team 的证书列表缓存立即失效。
    func invalidateCertificatesCache(forTeamIdentifier teamIdentifier: String) {
        cachedCertificatesByTeamIdentifier.removeValue(forKey: teamIdentifier)
    }

    init(
        anisetteProvider: any AnisetteProvider = AnisetteV3Client(),
        signingWorkspace: SigningWorkspace = SigningWorkspace(),
        logStore: SealLogStore? = nil,
        teamCache: PortalTeamCache = PortalTeamCache()
    ) {
        self.anisetteProvider = anisetteProvider
        self.signingWorkspace = signingWorkspace
        self.logStore = logStore
        self.teamCache = teamCache
    }

    private func diagnostic(_ message: String, level: SealLogEntry.Level = .info) async {
        try? await logStore?.append(category: .signing, level: level, message: message)
    }

    /// 所有签名/续签门户请求统一按账号选择 Anisette 身份，避免登录成功后又切回旧身份。
    private func makeSession(
        for secret: AccountSecret,
        anisetteData: ALTAnisetteData
    ) -> ALTAppleAPISession {
        return AppleAuthenticationDiagnosis.makeAPISession(
            dsid: secret.dsid,
            authToken: secret.authToken,
            anisetteData: anisetteData,
            usesCompatibleMacIdentity: secret.usesCompatibleMacIdentity,
            xcodeVersion: AppleAccountClient.xcodeVersion
        )
    }

    /// Expired portal sessions are recovered before signing or renewal can perform writes.
    /// The Team lookup is read-only; one fresh-header retry distinguishes a transient 1100
    /// from an expired token before using the password stored in Keychain.
    func ensureCurrentSession(
        account: AppleAccountRecord,
        secret: AccountSecret,
        operation: FailureOperation = .sign
    ) async throws -> AccountSecret {
        let key = SessionValidationKey(
            accountIdentifier: secret.accountIdentifier,
            teamIdentifier: account.teamID,
            operation: operation.rawValue,
            credentialFingerprint: secret.credentialFingerprint
        )
        let flight: SessionValidationFlight
        let cacheKey = SessionValidationCacheKey(
            accountIdentifier: secret.accountIdentifier,
            teamIdentifier: account.teamID,
            credentialFingerprint: secret.credentialFingerprint
        )
        if let cached = sessionValidationSnapshots[cacheKey],
           Self.isSessionValidationFresh(validatedAt: cached.validatedAt),
           cached.snapshot.authToken == secret.authToken {
            // TTL 内且凭据未变：直接复用核验快照，不打 Apple（连续签名无感提速）。
            await diagnostic("复用 10 分钟内的会话核验结果，跳过实时核验")
            return secret.withNewSession(
                dsid: cached.snapshot.dsid,
                authToken: cached.snapshot.authToken,
                usesCompatibleMacIdentity: cached.snapshot.usesCompatibleMacIdentity
            )
        }
        if let existing = sessionValidationFlights[key] {
            flight = existing
            await diagnostic("加入同一账号正在进行的会话核验")
        } else {
            let flightID = UUID()
            let task = Task {
                try await self.runSessionValidationFlight(
                    id: flightID,
                    key: key,
                    account: account,
                    secret: secret,
                    operation: operation
                )
            }
            flight = SessionValidationFlight(id: flightID, task: task)
            sessionValidationFlights[key] = flight
        }

        let snapshot = try await flight.task.value
        try Task.checkCancellation()
        sessionValidationSnapshots[cacheKey] = (snapshot, Date())
        // Keep each caller's own AccountSecret, including its signing material.
        return secret.withNewSession(
            dsid: snapshot.dsid,
            authToken: snapshot.authToken,
            usesCompatibleMacIdentity: snapshot.usesCompatibleMacIdentity
        )
    }

    private func runSessionValidationFlight(
        id: UUID,
        key: SessionValidationKey,
        account: AppleAccountRecord,
        secret: AccountSecret,
        operation: FailureOperation
    ) async throws -> SessionValidationSnapshot {
        do {
            let validatedSecret = try await validateCurrentSession(
                account: account,
                secret: secret,
                operation: operation
            )
            if sessionValidationFlights[key]?.id == id {
                sessionValidationFlights.removeValue(forKey: key)
            }
            return SessionValidationSnapshot(
                dsid: validatedSecret.dsid,
                authToken: validatedSecret.authToken,
                usesCompatibleMacIdentity: validatedSecret.usesCompatibleMacIdentity
            )
        } catch {
            if sessionValidationFlights[key]?.id == id {
                sessionValidationFlights.removeValue(forKey: key)
            }
            throw error
        }
    }

    private func validateCurrentSession(
        account: AppleAccountRecord,
        secret: AccountSecret,
        operation: FailureOperation
    ) async throws -> AccountSecret {
        let altAccount = ALTAccount()
        altAccount.appleID = secret.email
        altAccount.identifier = secret.accountIdentifier

        do {
            // 2026-10-29 真机：同一个失效 token 连续重试 5 次，白等约 74 秒；
            // 重新登录随即成功。此处只短暂复查一次，并在每次读取时重新取
            // 一次性 anisette 请求头，避免复用已消耗的请求头造成假 1100。
            let teams = try await withSessionRecovery(
                "验证 Apple ID 会话",
                retriesOnTimeout: true,
                backoffs: [1_500_000_000]
            ) {
                let anisette = try await self.anisetteProvider.fetch()
                let session = self.makeSession(for: secret, anisetteData: anisette)
                return try await self.fetchTeams(
                    account: altAccount,
                    session: session,
                    bypassCache: true
                )
            }
            guard teams.contains(where: { $0.identifier == account.teamID }) else {
                throw Self.failure(
                    title: "Apple ID 团队不可用",
                    reason: "Apple 返回的团队列表中找不到当前账号保存的 Team。账号记录和本机证书没有被删除。",
                    recovery: "检查 Apple ID 团队状态后重试",
                    code: "SEAL-AUTH-112d"
                )
            }
            return secret
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard Self.isSessionExpiredError(error) else { throw error }
            throw ImportFailure(
                title: "Apple ID 需要重新验证",
                reason: "此账号的登录会话已过期。本机保留账号和签名证书。",
                recovery: "到「我的」重新验证此 Apple ID",
                code: "SEAL-AUTH-107",
                condition: .accountVerificationRequired,
                action: .reauthenticateAccount,
                route: .account,
                retryDisposition: .manual,
                operation: operation,
                origin: .authentication
            )
        }
    }

    /// 签名器诊断的**过滤规则**（见 `signApp` 里 `onDiagnostic` 的注释）。
    ///
    /// 做成**纯函数**是为了能单测 ✓ —— 它的错法两种都很隐蔽 ✗：
    /// 「过滤太松 ⇒ 刷爆 1000 条环形缓冲、把阶段/耗时挤掉」，
    /// 「过滤太紧 ⇒ 崩溃点那几行看不到」。两者都**不编译失败、也不崩** ✓。
    static func isUsefulSigningDiagnostic(_ message: String) -> Bool {
        // ① 真正签的 Mach-O（`signedCode=`）—— 定位崩溃就靠它 ✓
        if message.contains("signedCode=") { return true }
        // ② 有身份的可执行容器（`.app` / `.appex` / `.framework`）；
        //    纯资源 `.bundle`（抖音 150+ 个）一律丢掉 ✗
        guard message.contains("sealedBundle=") else { return false }
        return message.hasSuffix(".app")
            || message.hasSuffix(".appex")
            || message.hasSuffix(".framework")
    }

    private static func diagnosticDate(_ date: Date?) -> String {
        guard let date else { return "缺失" }
        return SealLogTextFormatter.diagnosticTimestamp(date)
    }

    /// 命中 1100「会话已过期」后的退避间隔。
    ///
    /// 见 `AppleRequestThrottle` 的说明：多扩展 App（抖音 = 主 App + 8 扩展）在 App ID
    /// 阶段密集请求会被 Apple 限流，返回的 1100 是「被掐断」而非「真过期」。
    /// 同一 session 往往仍然可用，退避后重试即可成功；重试耗尽才向上抛。
    ///
    /// ⚠️ **梯度从 1.5/4/8 延长到 1.5/4/8/20/40（2026-09-18 真机日志实锤）**：
    /// build 138 的 `Seal-log(18)` 里，抖音签名在「读取证书列表」撞限流，
    /// 1.5+4+8 = 13.5 秒三连退避**全部耗尽**后死于 `SEAL-AUTH-102c`
    /// —— 13.5 秒不够 Apple 放行。延长后累计 73.5 秒：
    /// - 真被限流 ⇒ 多等一分钟换来整轮签名成功，值得（抖音一轮本身要数分钟）；
    /// - session 真死 ⇒ 第一个撞上的请求付满梯度后上抛、整轮终止 ——
    ///   代价只有**一次** ~70 秒的等待，不会按请求数翻倍；
    /// - 每次退避前都有 `Task.checkCancellation()`，用户随时可取消，不会拖死 UI。
    /// ⚠️ **访问级别是 internal 而非 private**：`ApplePortalCertificateService`（证书轮换 / 清理路径）
    /// 也要用**同一组**间隔 —— 「同一条规则两条链路各抄一份」在本仓已踩过 6 次，
    /// 共用一份常量是防止两边漂移的唯一办法（守卫 R29 钉住这一点）。
    static let sessionRecoveryBackoffNanoseconds: [UInt64] = [
        1_500_000_000,
        4_000_000_000,
        8_000_000_000,
        20_000_000_000,
        40_000_000_000
    ]

    /// 是否为 Apple 的「会话已过期」错误（错误码 1100）。
    ///
    /// 只认错误码与官方英文文案，**不做** `diagnostic.contains("1100")` 这类宽泛匹配 ——
    /// 那会把恰好含 "1100" 的其他错误（如某些 UUID/数字串）误判成会话问题。
    ///
    /// 访问级别是 internal 而非 private：这条边界直接决定「哪些错误值得退避重试」，
    /// 必须能被单测锁住（`withSessionRecovery` 本身含十几秒退避，不适合单测）。
    static func isSessionExpiredError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == 1100 { return true }
        return nsError.localizedDescription.lowercased().contains("session has expired")
    }

    /// 对单个 Apple 请求做「退避重试」。
    ///
    /// 默认只重试会话过期（1100）这一种错误：Bundle ID 冲突、名额上限等都必须立即抛出，
    /// 否则会把本该快速失败的场景拖成十几秒的假等待。
    ///
    /// ⚠️ **`retriesOnTimeout` 只允许「读操作」置 true**（2026-09-18）。
    ///
    /// 为什么读可以、写绝对不行：
    /// - **读是幂等的**（`fetchAppIDs` / `fetchCertificates`）—— 超时重试最坏只是多花时间，
    ///   不会多出任何副作用。而**限流时 Apple 的响应会变慢**，20 秒超时后直接失败太脆；
    ///   而且超时**不是**会话过期（`isSessionExpiredError` 为假）⇒ 原先完全不重试。
    /// - **写绝不能重试超时**：`addCertificate` 的注释写得很清楚 ——
    ///   「请求超时**不代表失败** —— Apple 可能已经建好证书，只是响应没回来；
    ///   即使建好了也**拿不回来**（私钥随响应返回）⇒ **绝不盲目重试（会多占一个证书名额）**」。
    ///   `updateFeatures` 同理；`fetchProvisioningProfile` 可能在服务端生成新文件，也不重试超时。
    ///
    /// ⇒ 「读可重试超时、写不可」是**硬规则**，守卫 R33 同时钉住两侧。
    private func withSessionRecovery<T>(
        _ label: String,
        retriesOnTimeout: Bool = false,
        backoffs: [UInt64] = ApplePortalSigningService.sessionRecoveryBackoffNanoseconds,
        operation: () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        let delays: [UInt64] = [0] + backoffs
        for (attempt, delay) in delays.enumerated() {
            if delay > 0 {
                try Task.checkCancellation()
                // ⚠️ 措辞按**上一次失败的原因**分。超时与会话是两回事，不能混（2026-09-18 修）。
                //
                // ⚠️ **2026-09-19 再修一次：不再把 1100 说成「限流」** ✗
                // 这个分支的判据就是 `isSessionExpiredError`（Apple 的 **1100 会话已过期**），
                // 而旧文案写「Apple 会话疑似被限流」⇒ 两个害处：
                //   ① 把用户引向「等一会儿再试」—— 而**退避治不好会话过期** ✗（白等 73 秒）；
                //   ② 日志里**看不到 1100** 这个真正的码 ⇒ 排查时只能看到「疑似限流」这种推测 ✗。
                // 真机证据（构建 141）：两个不同 Apple ID、两次尝试，都是同一形态
                //（读证书列表 5 次退避后报 102c）⇒ 那不是「限流」这种账号级现象 ✓。
                let kind = lastError.map {
                    Self.isSessionExpiredError($0)
                        ? "Apple 会话已过期（1100）"
                        : "请求超时"
                } ?? "请求失败"
                await diagnostic(
                    "Apple \(kind)，退避 \(delay / 1_000_000_000) 秒后重试 \(label)（第 \(attempt) 次重试）"
                )
                try await Task.sleep(nanoseconds: delay)
            }
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let retryable = Self.isSessionExpiredError(error)
                    || (retriesOnTimeout && Self.isTimeoutError(error))
                guard retryable else { throw error }
                if Self.isSessionExpiredError(error) {
                    // 1100：缓存的会话核验快照已不可信，整份作废；
                    // 后续 ensureCurrentSession 会真实重验，不会拿旧快照糊弄。
                    sessionValidationSnapshots.removeAll()
                }
                lastError = error
            }
        }
        if let lastError {
            // ⚠️ **重试全部失败时给一条可执行的出路**（2026-09-19）。
            //
            // 会话过期（1100）**靠退避治不好** ⇒ 用户需要的是「下一步做什么」，
            // 而不是再看到一次「疑似限流」✗。出路按有效性排序：
            //   ① 到「我的」页**重新验证**该 Apple ID（刷新 authToken）；
            //   ② **换一个网络节点** —— 出口 IP 被 Apple 标记时，**同一账号怎么试都失败** ✗；
            //   ③ 换个账号（最后手段）。
            // 真机证据（构建 141）：**两个不同账号失败形态完全相同**
            // ⇒ 这正是「问题在网络出口 / 设备身份，而不在账号」的特征 ✓
            // ⇒ 所以文案必须把「换节点」这条说出来，否则用户只会在账号上打转 ✗。
            if Self.isSessionExpiredError(lastError) {
                await diagnostic(
                    "Apple 会话在 \(delays.count - 1) 次退避后仍过期（1100）："
                        + "退避治不好会话过期 ⇒ 先到「我的」页重新验证该 Apple ID；"
                        + "若**换账号后同样失败**，多半是当前网络出口被 Apple 标记，换个节点再试"
                )
            }
            throw lastError
        }
        throw ALTAppleAPIError.unknown()
    }


    func sign(
        app: AppRecord,
        account: AppleAccountRecord,
        secret: AccountSecret,
        deviceIdentifier: String,
        originalIPAURL: URL,
        workspaceRoot: URL,
        targetBundleIdentifier: String? = nil,
        preferredIconData: Data? = nil,
        selectedCertificateSerialNumber: String? = nil,
        profileBaseline: AppRecord? = nil,
        requiresExpirationExtension: Bool = false,
        allowsCertificateRotation: Bool = true,
        installedEntitlementsForFallback: [String: [String: ProvisioningEntitlementValue]] = [:],
        persistSigningMaterial: @escaping @Sendable (AccountSecret, String) async throws -> Void,
        persistRevokedSigningMaterial: @escaping @Sendable (AccountSecret, [String]) async throws -> Void,
        progress: @escaping @Sendable (SigningStage) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void = { _ in }
    ) async throws -> PortalSigningResult {
        let memoryLimitOverride = MemoryLimitPreference.override(app.originalBundleIdentifier)
        let secretState = SigningSecretState(secret)
        let persistence: @Sendable (AccountSecret, String) async throws -> Void = {
            updatedSecret, serialNumber in
            try await persistSigningMaterial(updatedSecret, serialNumber)
            await secretState.update(updatedSecret)
        }
        let revokedPersistence: @Sendable (AccountSecret, [String]) async throws -> Void = {
            updatedSecret, revokedSerials in
            try await persistRevokedSigningMaterial(updatedSecret, revokedSerials)
            await secretState.update(updatedSecret)
        }

        do {
            return try await signOnce(
                app: app,
                memoryLimitOverride: memoryLimitOverride,
                account: account,
                secret: await secretState.value(),
                deviceIdentifier: deviceIdentifier,
                originalIPAURL: originalIPAURL,
                workspaceRoot: workspaceRoot,
                targetBundleIdentifier: targetBundleIdentifier,
                preferredIconData: preferredIconData,
                selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                profileBaseline: profileBaseline,
                requiresExpirationExtension: requiresExpirationExtension,
                allowsCertificateRotation: allowsCertificateRotation,
                installedEntitlementsForFallback: installedEntitlementsForFallback,
                persistSigningMaterial: persistence,
                persistRevokedSigningMaterial: revokedPersistence,
                progress: progress,
                onWorkUnits: onWorkUnits
            )
        } catch let failure as ImportFailure where failure.code == "SEAL-AUTH-107" {
            if failure.hasStructuredSemantics { throw failure }
            // ⚠️ **不能无差别替换文案**（2026-09-18 真机：用户因此陷入死循环）。
            //
            // 这条 catch 的原意是「签名时是 LocalDevVPN 环境，自动重登要访问 Apple 认证服务器、
            // 网络不匹配必败 ⇒ 让用户去「我的」页面重新验证」。但它会把**所有** SEAL-AUTH-107
            // 都换成同一句话 —— 包括 `appIDFailure` 那条**特意按阶段区分过**的
            // 「Apple 暂时拒绝了请求 —— 本次证书申请刚成功，说明登录还在，更可能是限流，
            // 请先等几分钟再重试；仍失败再重新验证、或改用其它 Apple ID」。
            //
            // 覆盖的后果（用户 2026-09-18 实测原话：「重新添加 318***5*** 后我去签另一个应用
            // 是签名成功，我卸载后又签抖音 还是失败」）：用户读到「去重新验证」→ 真的去重新加
            // Apple ID → 再签 → 又被限流 → 又被要求验证。**这正是 appIDFailure 那段注释
            // 花了很大力气要避免的死循环，却被这里一句话推回去了。**
            //
            // ⇒ 保留原 failure 的 title / reason / recovery（它们已经按阶段区分好、且可执行），
            // 只**追加**一条「签名过程中无法替你重新登录」的环境说明。
            // 不标记 ID 失效这一意图也保持不变（code 仍是 SEAL-AUTH-107）。
            throw ImportFailure(
                title: failure.title,
                reason: failure.reason
                    + "\n\n另外：签名过程中 Seal 无法替你重新登录这个 Apple ID"
                    + "（此时网络要连着设备），需要重新验证的话请到「我的」页面操作。",
                recovery: failure.recovery,
                code: failure.code
            )
        } catch let failure as ImportFailure where Self.shouldRetryWithFreshSigningCertificate(failure) {
            var refreshedSecret = await secretState.value()
            refreshedSecret.certificateP12 = nil
            refreshedSecret.certificateSerialNumber = nil
            refreshedSecret.certificateMachineIdentifier = nil
            await secretState.update(refreshedSecret)
            let retryWorkspaceRoot = workspaceRoot.appending(path: "FreshCertificateRetry-\(UUID().uuidString)")
            return try await signOnce(
                app: app,
                memoryLimitOverride: memoryLimitOverride,
                account: account,
                secret: refreshedSecret,
                deviceIdentifier: deviceIdentifier,
                originalIPAURL: originalIPAURL,
                workspaceRoot: retryWorkspaceRoot,
                targetBundleIdentifier: targetBundleIdentifier,
                preferredIconData: preferredIconData,
                selectedCertificateSerialNumber: nil,
                profileBaseline: profileBaseline,
                requiresExpirationExtension: requiresExpirationExtension,
                allowsCertificateRotation: allowsCertificateRotation,
                installedEntitlementsForFallback: installedEntitlementsForFallback,
                persistSigningMaterial: persistence,
                persistRevokedSigningMaterial: revokedPersistence,
                progress: progress,
                onWorkUnits: onWorkUnits
            )
        } catch ALTAppleAPIError.invalidAnisetteData {
            await anisetteProvider.resetProvisioning()
            do {
                return try await signOnce(
                    app: app,
                    memoryLimitOverride: memoryLimitOverride,
                    account: account,
                    secret: await secretState.value(),
                    deviceIdentifier: deviceIdentifier,
                    originalIPAURL: originalIPAURL,
                    workspaceRoot: workspaceRoot,
                    targetBundleIdentifier: targetBundleIdentifier,
                    preferredIconData: preferredIconData,
                    selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                    profileBaseline: profileBaseline,
                    requiresExpirationExtension: requiresExpirationExtension,
                    allowsCertificateRotation: allowsCertificateRotation,
                    installedEntitlementsForFallback: installedEntitlementsForFallback,
                    persistSigningMaterial: persistence,
                    persistRevokedSigningMaterial: revokedPersistence,
                    progress: progress,
                    onWorkUnits: onWorkUnits
                )
            } catch let failure as ImportFailure {
                throw failure
            } catch {
                throw Self.failure(
                    title: "签名请求失败",
                    reason: "重设签名环境后，Apple 服务器仍未能完成签名请求（可能网络不稳定或 Apple 服务暂时不可用）。",
                    recovery: "检查网络后稍后重试；如持续失败请查看日志",
                    code: "SEAL-SIGN-503"
                )
            }
        }
    }

    /// 仅用于用户确认接管当前 Seal 证书。此时只能核对现有 App ID 授权，
    /// 不创建证书、不注册新标识。新证书签名前仍要核对最终描述文件。
    func preflightSealTakeover(account: AppleAccountRecord, secret: AccountSecret,
                               selectedSerial: String) async throws {
        do {
            guard let installed = await SelfAppMetadata.installedIdentitySnapshot(),
                  installed.canSafelyIdentifySigners,
                  let main = installed.mainTargetForSelfUpdate,
                  SigningCertificateSelectionPolicy.normalizedSerialNumber(main.signerSerialNumber) == selectedSerial,
                  let access = main.signedAccessIdentity else { throw SelfAccessMismatch.running }
            guard main.teamIdentifier == account.teamID else { throw SelfAccessMismatch.team }
            guard main.bundleIdentifier == Bundle.main.bundleIdentifier else { throw SelfAccessMismatch.bundle }
            let anisette = try await anisetteProvider.fetch()
            let session = makeSession(for: secret, anisetteData: anisette)
            let altAccount = ALTAccount()
            altAccount.appleID = secret.email
            altAccount.identifier = secret.accountIdentifier
            let teams = try await fetchTeams(account: altAccount, session: session)
            guard let team = teams.first(where: { $0.identifier == account.teamID }) else {
                throw SelfAccessMismatch.team
            }
            let ids = try await fetchAppIDs(team: team, session: session, bypassCache: true)
            guard let id = ids.first(where: { $0.bundleIdentifier == main.bundleIdentifier }) else {
                throw SelfAccessMismatch.bundle
            }
            let profile = try await fetchProvisioningProfile(for: id, team: team, session: session)
            _ = try await authorizedSealGroups(access, data: profile.data, team: main.teamIdentifier,
                                              bundle: main.bundleIdentifier)
            try Task.checkCancellation()
        } catch let mismatch as SelfAccessMismatch {
            await diagnostic("撤销前检查未通过，保留当前证书：\(mismatch.diagnostic)", level: .error)
            throw mismatch.failure
        } catch {
            await diagnostic("撤销前未能完成授权核对，保留当前证书", level: .warning)
            throw error
        }
    }

    private func authorizedSealGroups(_ access: SignedAppAccessIdentity, data: Data,
                                             team: String, bundle: String) async throws -> [String] {
        guard let binding = try? ProvisioningProfileReader().binding(from: data) else {
            throw SelfAccessMismatch.profile
        }
        let expected = access.desktopTemplateReplacement ?? access
        if let mismatch = expected.profileMismatch(binding, team: team, bundle: bundle) {
            await diagnostic("Seal 访问组核验：\(access.accessSummary(for: binding))", level: .warning)
            throw mismatch
        }
        if expected != access {
            await diagnostic("Seal 访问组核验：检测到电脑签名通配模板，核对本机凭据", level: .info)
        }
        return try SealKeychainAccessGroup.verifiedAccess(access).orderedGroups
    }

    /// Requests fresh provisioning profiles for an already installed app without
    /// re-signing its IPA. This path deliberately refuses to create, rotate, or
    /// revoke a certificate: a profile-only refresh can only preserve the exact
    /// signing identity that is already installed on the device.
    func prepareProfileOnlyRenewal(
        app: AppRecord,
        account: AppleAccountRecord,
        secret: AccountSecret,
        deviceIdentifier: String,
        originalIPAURL: URL?,
        workspaceRoot: URL,
        targetBundleIdentifier: String,
        certificateSerialNumber: String,
        liveIdentity: LiveProfileOnlyIdentity? = nil,
        progress: @escaping @Sendable (SigningStage) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void = { _ in }
    ) async throws -> ProfileOnlyPortalResult {
        await progress(.preparingAccount)
        // ── anisette 复用（性能优化 2026-10-04）──
        // 旧逻辑每进一个 Portal 阶段就 fetch 一次（共 3 次）；anisette 生成含
        // keychain 读 + 本地运算。快路径下三阶段间隔很短，复用同一份；
        // 慢路径（解压 30 秒+）仍在下方按需刷新（见 freshAnisette）。
        let anisette = try await anisetteProvider.fetch()
        var session = makeSession(for: secret, anisetteData: anisette)
        let altAccount = ALTAccount()
        altAccount.appleID = secret.email
        altAccount.identifier = secret.accountIdentifier
        let teams = try await fetchTeams(account: altAccount, session: session)
        guard let team = teams.first(where: { $0.identifier == account.teamID }) else {
            throw Self.failure(
                title: "Team 不匹配",
                reason: "Apple 返回的团队列表中已找不到已保存的 Team ID；无法安全续签现有应用。",
                recovery: "选择正确的 Apple ID 或重新完整签名",
                code: "SEAL-PROFILE-330"
            )
        }
        let deviceName = await MainActor.run { UIDevice.current.name }
        _ = try await ensureDevice(
            identifier: deviceIdentifier,
            name: deviceName,
            team: team,
            session: session
        )

        await progress(.preparingBundle)
        let installedTargetBundleIdentifiers = liveIdentity?.targetBundleIdentifiers
            ?? ([targetBundleIdentifier] + app.extensions.compactMap(\.mappedBundleIdentifier))
        // Renewal starts from shared main profile; the actual IPA entitlements decide
        // which extensions truly need their own profile.
        let renewalIndependentBundleIdentifiers: Set<String> = []
        let renewalStrategy: AppExtensionProfileStrategy = .sharedMainProfile
        // 🔴 **免解压快路径**（2026-09-29）：profile-only 续签只换描述文件、从不重签，
        // 它对权限的唯一需求就是「新描述文件仍授予旧描述文件授予过的那些键」。
        // 旧描述文件的 entitlements 已在 `app.signingTargets[].entitlements` 里落盘
        // （首签 `SigningCoordinator` 与上次 profile-only 续签 `ProfileOnlyRenewalRecordUpdater`
        // 两条路径都写）⇒ 直接从记录重建目标与权限集即可，**不必再解开 IPA 重读 Mach-O**。
        // 而 `prepare(.layoutOnly)` 仍要解压 + 改 Bundle ID，实测 **30–35 秒**
        // （根目录有 `.framework`/`.dylib` 的包更久）⇒ 这条省时的关键就在这。
        // 记录里没 entitlements（1.3.4x 之前的旧记录，解码落 `[:]`）⇒ 回落慢路径解压重建。
        func prepareLayoutOnlyWorkspace() throws -> PreparedSigningWorkspace {
            guard let originalIPAURL else {
                throw Self.failure(
                    title: "续签身份信息不完整",
                    reason: "本地记录缺少续签目标权限，且原始 IPA 不可用。",
                    recovery: "重新导入原始 IPA 后重试",
                    code: "SEAL-PROFILE-332"
                )
            }
            let prepared = try signingWorkspace.prepare(
                ipaURL: originalIPAURL,
                workspaceRoot: workspaceRoot,
                originalBundleID: app.originalBundleIdentifier,
                teamID: team.identifier,
                targetMainBundleID: targetBundleIdentifier,
                preferredDisplayName: app.preferredDisplayName,
                preferredIconData: nil,
                purpose: .layoutOnly
            )
            guard prepared.mappedMainBundleID.caseInsensitiveCompare(targetBundleIdentifier) == .orderedSame else {
                throw Self.failure(
                    title: "应用身份已变化",
                    reason: "本地 IPA 推导出的主 Bundle ID 与设备上已安装的应用不一致。",
                    recovery: "执行完整重签以重新建立安装身份",
                    code: "SEAL-PROFILE-331"
                )
            }
            guard Set(installedTargetBundleIdentifiers).count == installedTargetBundleIdentifiers.count,
                  Set(prepared.bundleIDMappings.values) == Set(installedTargetBundleIdentifiers) else {
                throw Self.failure(
                    title: "应用目标已变化",
                    reason: "本地 IPA 推导出的 App 与扩展目标集合和设备上已安装的应用不一致。",
                    recovery: "执行完整重签以重新建立应用身份",
                    code: "SEAL-PROFILE-331a"
                )
            }
            return prepared
        }
        let preparationInput: ProfileOnlyRenewalPreparation
        if let targets = Self.reconstructProfileOnlyRenewalTargets(
            app: app,
            targetBundleIdentifier: targetBundleIdentifier,
            installedTargetBundleIdentifiers: installedTargetBundleIdentifiers
        ) {
            preparationInput = .fastPath(targets)
        } else {
            preparationInput = .slowPath(try prepareLayoutOnlyWorkspace())
        }

        // 快路径下复用首份 anisette；慢路径（上方解压 30 秒+）才刷新，
        // 避免 one-time 值过期（性能优化 2026-10-04）。
        let freshAnisette: ALTAnisetteData
        if case .slowPath = preparationInput {
            // Preparing an IPA can take minutes. Renew the one-time anisette value
            // before every Apple portal phase, matching the full signing flow.
            freshAnisette = try await anisetteProvider.fetch()
        } else {
            freshAnisette = anisette
        }
        session = makeSession(for: secret, anisetteData: freshAnisette)
        await progress(.preparingCertificate)
        let renewalCertificate = try await existingProfileOnlyCertificate(
            expectedSerialNumber: certificateSerialNumber,
            team: team,
            session: session
        )

        let resolvedSerial = renewalCertificate.serialNumber

        let profileAnisette = freshAnisette
        session = makeSession(for: secret, anisetteData: profileAnisette)
        await progress(.preparingAppID)
        // Each response is checked against its own clock before being added to the batch.
        let requestedAt = ProvisioningProfileBinding.downloadBoundary(Date())
        let renewal = RenewalHistory(app: app)
        let recordedGroupsKey = ALTEntitlement.appGroups.rawValue
        // Rebuilding potentials from the original IPA must preserve the installed main
        // app's granted memory entitlement when that fact is available in the record.
        let installedMainMemoryLimit = app.signingTargets.contains {
            $0.bundleIdentifier == targetBundleIdentifier
                && $0.teamIdentifier == team.identifier
                && ($0.signedPermissions ?? $0.entitlements)[MemoryLimitPreference.entitlement] == .bool(true)
        }
        var recordedSealGroups: [String: [String]] = [:]
        if app.isSeal {
            for target in app.signingTargets where target.teamIdentifier == team.identifier {
                guard case .array(let values)? = (target.signedPermissions ?? target.entitlements)[recordedGroupsKey], !values.isEmpty else { continue }
                let identifiers = values.compactMap { value -> String? in
                    guard case .string(let identifier) = value, !identifier.isEmpty else { return nil }
                    return identifier
                }
                if identifiers.count == values.count {
                    recordedSealGroups[target.bundleIdentifier] = identifiers
                }
            }
        }
        let preparation: ProfilePreparation
        switch preparationInput {
        case .fastPath(let targets):
            do {
                preparation = try await renewalProvisioningProfiles(
                    targets: targets,
                    renewal: renewal,
                    mappedMainBundleID: targetBundleIdentifier,
                    team: team,
                    session: session,
                    appGroupRepair: (
                        certificateSerial: resolvedSerial,
                        deviceIdentifier: deviceIdentifier,
                        requestedAfter: requestedAt
                    ),
                    progress: progress,
                    onWorkUnits: onWorkUnits
                )
            } catch let failure as ImportFailure where failure.code == "SEAL-PROFILE-337" {
                let prepared = try prepareLayoutOnlyWorkspace()
                let fallbackAnisette = try await anisetteProvider.fetch()
                session = makeSession(for: secret, anisetteData: fallbackAnisette)
                preparation = try await provisioningProfiles(
                    memoryLimitOverride: installedMainMemoryLimit ? true : nil,
                    mappings: prepared.bundleIDMappings,
                    originalMainBundleID: app.originalBundleIdentifier,
                    mappedMainBundleID: prepared.mappedMainBundleID,
                    extensionProfileStrategy: renewalStrategy,
                    independentExtensionBundleIdentifiers: renewalIndependentBundleIdentifiers,
                    appName: app.displayName,
                    appURL: prepared.appURL,
                    workspace: prepared,
                    recordedSealGroups: recordedSealGroups,
                    renewal: renewal,
                    team: team,
                    session: session,
                    progress: progress,
                    onWorkUnits: onWorkUnits
                )
            }
        case .slowPath(let prepared):
            preparation = try await provisioningProfiles(
                memoryLimitOverride: installedMainMemoryLimit ? true : nil,
                mappings: prepared.bundleIDMappings,
                originalMainBundleID: app.originalBundleIdentifier,
                mappedMainBundleID: prepared.mappedMainBundleID,
                extensionProfileStrategy: renewalStrategy,
                independentExtensionBundleIdentifiers: renewalIndependentBundleIdentifiers,
                appName: app.displayName,
                appURL: prepared.appURL,
                workspace: prepared,
                recordedSealGroups: recordedSealGroups,
                renewal: renewal,
                team: team,
                session: session,
                progress: progress,
                onWorkUnits: onWorkUnits
            )
        }
        guard preparation.droppedExtensionBundleIdentifiers.isEmpty else {
            throw Self.failure(
                title: "扩展身份不完整",
                reason: "profile-only 续签不允许移除扩展；所有已安装目标必须取得新描述文件。",
                recovery: "执行完整重签并确认扩展配置",
                code: "SEAL-PROFILE-332"
            )
        }

        var materials: [ProfileOnlyProfileMaterial] = []
        for profile in preparation.profiles {
            let binding = try ProvisioningProfileReader().binding(from: profile.data).validated(
                expectedTeamID: team.identifier,
                expectedBundleID: profile.bundleIdentifier,
                expectedCertificateSerialNumber: resolvedSerial,
                expectedDeviceIdentifier: deviceIdentifier,
                requestedAfter: requestedAt
            )
            let previousTarget = app.signingTargets.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(binding.bundleIdentifier) == .orderedSame
            })
            try validateProfileIsNewerThanPrevious(binding, previous: previousTarget,
                mainProfileOf: binding.bundleIdentifier.caseInsensitiveCompare(targetBundleIdentifier) == .orderedSame ? app : nil,
                requiresExpirationExtension: true)
            guard binding.profileUUID?.isEmpty == false else {
                throw Self.failure(
                    title: "描述文件身份缺失",
                    reason: "Apple 返回的 \(binding.bundleIdentifier) 描述文件没有 UUID，无法在设备端精确读回核验。",
                    recovery: "执行完整重签以重新建立应用身份",
                    code: "SEAL-PROFILE-336"
                )
            }
            var requestedEntitlements = preparation.requestedEntitlements[binding.bundleIdentifier] ?? [:]
            if let groups = recordedSealGroups[binding.bundleIdentifier] {
                requestedEntitlements[recordedGroupsKey] = .array(groups.map { .string($0) })
            }
            try ProvisioningProfileBinding.validateEntitlements(
                requested: requestedEntitlements,
                profile: binding.entitlements,
                bundleIdentifier: binding.bundleIdentifier
            )
            materials.append(ProfileOnlyProfileMaterial(data: profile.data, binding: binding))
        }
        let bindings = Dictionary(uniqueKeysWithValues: materials.map {
            ($0.binding.bundleIdentifier, $0.binding)
        })
        // 完整性判据**按策略分叉**（2026-09-24）：
        //  · 独立模式：每个目标（主 App + 每个扩展）各一份描述文件 ⇒ 份数必须等于目标数；
        //  · 共享模式：门户里只有主 App 的 App ID ⇒ **只应**取回主 App 那一份，扩展嵌入的就是它
        //    （与设备端只登记这一份相符）。多一份说明「策略」与「门户实际返回」不一致，
        //    宁可失败也别猜 —— 猜错就是把扩展的描述文件漏续，而记录写着已续签 ✗。
        // ⚠️ 份数与结果都必须用门户实际执行的策略。共享能力不满足时，首签会在
        // 门户写入前停止并由用户明确选择独立签名；续签则沿用已记录的策略，不能猜测。
        let resolvedRenewalStrategy = preparation.extensionProfileStrategy
        let expectedProfileCount = 1 + preparation.independentExtensionBundleIdentifiers.count
        guard bindings[targetBundleIdentifier] != nil,
              bindings.count == expectedProfileCount else {
            throw Self.failure(
                title: "描述文件不完整",
                reason: "按已安装应用的扩展描述文件分配续签，本应取回 \(expectedProfileCount) 份，实际取回 \(bindings.count) 份。",
                recovery: "执行完整重签以重新建立应用身份",
                code: "SEAL-PROFILE-333"
            )
        }
        for target in app.signingTargets where liveIdentity == nil && installedTargetBundleIdentifiers.contains(target.bundleIdentifier) {
            guard let actual = target.signedPermissions else { continue }
            let id = target.bundleIdentifier
            let shared = !preparation.independentExtensionBundleIdentifiers.contains(id)
            let selected = bindings[id] ?? (shared ? bindings[targetBundleIdentifier] : nil)
            guard let selected, SigningCompatibility.invalidKeys(actual, profile: selected.entitlements).isEmpty else {
                throw Self.failure(title: "续签授权不足", reason: "新描述文件无法覆盖已安装应用或扩展的实际签名权限。",
                                   recovery: "检查签名材料后重新签名", code: "SEAL-ENTITLEMENT-402")
            }
        }
        return ProfileOnlyPortalResult(
            mappedMainBundleID: targetBundleIdentifier,
            teamID: team.identifier,
            certificateSerialNumber: resolvedSerial,
            deviceIdentifier: deviceIdentifier,
            materials: materials.sorted { $0.binding.bundleIdentifier < $1.binding.bundleIdentifier },
            extensionProfileStrategy: resolvedRenewalStrategy,
            independentExtensionBundleIdentifiers: preparation.independentExtensionBundleIdentifiers,
            certificateExpirationDate: renewalCertificate.expiryDate
        )
    }

    private func existingProfileOnlyCertificate(
        expectedSerialNumber: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTX509Certificate {
        let certificates = try await withSessionRecovery("核验当前签名证书", retriesOnTimeout: true) {
            try await fetchCertificates(team: team, session: session)
        }
        guard let certificate = certificates.first(where: {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(expectedSerialNumber)
        }) else {
            throw Self.failure(
                title: "当前证书已不可用",
                reason: "Apple 证书列表中已没有设备上当前应用使用的证书；继续注入 profile 无法恢复应用。",
                recovery: "执行完整重签以建立新的签名身份",
                code: "SEAL-PROFILE-335"
            )
        }
        guard certificate.expiryDate != .distantPast else {
            throw Self.failure(
                title: "无法确认签名证书有效期",
                reason: "Apple 没有提供可核验的签名证书到期时间。",
                recovery: "稍后重新续签",
                code: "SEAL-PROFILE-316"
            )
        }
        guard certificate.expiryDate > Date() else {
            throw Self.failure(
                title: "当前证书已过期",
                reason: "已安装应用的签名证书已经到期。",
                recovery: "执行完整重签以建立新的签名身份",
                code: "SEAL-PROFILE-335"
            )
        }
        return certificate
    }

    private static func shouldRetryWithFreshSigningCertificate(_ failure: ImportFailure) -> Bool {
        if failure.code == "SEAL-PROFILE-313" { return true }
        let message = "\(failure.title) \(failure.reason) \(failure.recovery)"
        return failure.title.localizedCaseInsensitiveContains("描述文件校验失败")
            && message.localizedCaseInsensitiveContains("证书")
    }

    private func signOnce(
        app: AppRecord,
        memoryLimitOverride: Bool?,
        account: AppleAccountRecord,
        secret: AccountSecret,
        deviceIdentifier: String,
        originalIPAURL: URL,
        workspaceRoot: URL,
        targetBundleIdentifier: String?,
        preferredIconData: Data?,
        selectedCertificateSerialNumber: String?,
        profileBaseline: AppRecord?,
        requiresExpirationExtension: Bool,
        allowsCertificateRotation: Bool,
        installedEntitlementsForFallback: [String: [String: ProvisioningEntitlementValue]],
        persistSigningMaterial: @escaping @Sendable (AccountSecret, String) async throws -> Void,
        persistRevokedSigningMaterial: @escaping @Sendable (AccountSecret, [String]) async throws -> Void,
        progress: @escaping @Sendable (SigningStage) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void = { _ in }
    ) async throws -> PortalSigningResult {
        var stage: ApplePortalSigningStage = .account
        var appIDContext: (team: ALTTeam, session: ALTAppleAPISession)?
        do {
            try Task.checkCancellation()
            await progress(.preparingAccount)
            // ⚠️ **把这段静默括起来**（2026-09-17 真机，构建 105）。
            //
            // 真机日志实测：`证书检查` 之后直接跳到 2 分钟后的失败，**中间一行都没有** ——
            // 而这一步恰好是最可能慢的一步（`anisetteProvider.fetch()` 要本地签名内核生成
            // 设备环境，代码在 `SEAL-AUTH-107t` 的文案里就写明「本地签名内核生成设备环境时
            // 卡住」）。没有这两行，「等了 2 分钟」无法归因到具体步骤。
            //
            // 与安装心跳同一条纪律：**长等待必须留下可判读的时间线**。
            // 成功路径也写（耗时是判断「是不是这步慢」的唯一依据），但不写心跳
            // —— 这一步正常是秒级，不需要周期性打点。
            let anisetteStartedAt = Date()
            await diagnostic("签名：正在准备设备环境（anisette）")
            let anisette = try await anisetteProvider.fetch()
            await diagnostic(
                "签名：设备环境已就绪，耗时 \(Int(Date().timeIntervalSince(anisetteStartedAt))) 秒"
            )
            // ⚠️ `var` 而不是 `let`：`prepare` 之后**必须重建一次**（换新的 anisette），
            // 理由见下面重建处那段注释（2026-09-19 真机根因）。
            var session = makeSession(for: secret, anisetteData: anisette)
            let altAccount = ALTAccount()
            altAccount.appleID = secret.email
            altAccount.identifier = secret.accountIdentifier
            let teams = try await fetchTeams(account: altAccount, session: session)
            try Task.checkCancellation()
            guard let team = teams.first(where: { $0.identifier == account.teamID }) else {
                throw Self.failure(
                    title: "Team 不匹配",
                    reason: "Apple 返回的团队列表中已找不到已保存的 Team ID；Seal 不会静默切换到其他 Team。",
                    recovery: "选择 Team",
                    code: "SEAL-AUTH-112d"
                )
            }
            let deviceName = await MainActor.run { UIDevice.current.name }
            stage = .device
            _ = try await ensureDevice(
                identifier: deviceIdentifier,
                name: deviceName,
                team: team,
                session: session
            )
            try Task.checkCancellation()

            // 这一步是读取、解压和改写源 IPA；只有真正调用 package() 时才算最终打包。
            stage = .preparingBundle
            guard FileManager.default.fileExists(atPath: originalIPAURL.path) else {
                throw ImportFailure(
                    title: "缺少原始 IPA",
                    reason: "完整重签需要本机保存的原始 IPA，但文件 \(originalIPAURL.lastPathComponent) 不存在。",
                    recovery: "重新导入该应用的原始 IPA 后再续签。",
                    code: "SEAL-SIGN-505",
                    condition: .signedArtifactInvalid,
                    action: .reimportIPA,
                    retryDisposition: .manual,
                    operation: app.belongsInInstalledList ? .renew : .sign,
                    origin: .fileStore
                )
            }

            // prepare repeats the check on its actual volume before extraction.
            if let required = try? signingWorkspace.requiredTemporarySpace(forIPAAt: originalIPAURL) {
                let free = SealStorageBudget.available(at: originalIPAURL.deletingLastPathComponent())
                await diagnostic("签名前：" + SealStorageBudget.snapshot(available: free, required: required))
                try SealStorageBudget.check(available: free, required: required, code: "SEAL-SIGN-405")
            }

            // ⚠️ **这一步单独占一个进度阶段**（2026-09-18 真机，构建 118）。
            //
            // 它只做本地工作（解压 / 改写 Bundle 结构 / 重签所有二进制 / 重新打包），
            // **完全不碰 Apple**，但抖音（**779.7 MB**）在这一步花了 **112 秒**。
            // 原先它被算进 `.preparingAccount`（文案「正在验证 Apple ID」、进度固定 **16%**）
            // ⇒ 用户盯着「正在验证 Apple ID 16%」等了 2 分钟，判断「Apple ID 验证卡住了」，
            // **于是去重新验证 Apple ID** —— 正是「重新验证 → 又被限流」死循环的入口。
            // 同一次日志里 3105（4.3 MB）与 LiveContainer（4.9 MB）是秒级
            // ⇒「只有抖音卡」的真正原因是**包大**，不是账号、不是限流。
            //
            // 顺带把耗时写进日志：「等了多久、花在哪一步」从此可归因（原来这段一行都没有）。
            await progress(.preparingBundle)
            let prepareStartedAt = Date()
            let extractionProgress: @Sendable (String) -> Void = { [weak self] message in
                Task { await self?.diagnostic("签名：\(message)") }
            }
            let prepared = try signingWorkspace.prepare(
                ipaURL: originalIPAURL,
                workspaceRoot: workspaceRoot,
                originalBundleID: app.originalBundleIdentifier,
                teamID: team.identifier,
                targetMainBundleID: targetBundleIdentifier,
                preferredDisplayName: app.preferredDisplayName,
                preferredIconData: preferredIconData,
                onProgress: extractionProgress
            )
            if !prepared.archiveNormalizationNotes.isEmpty {
                await diagnostic(
                    "IPA ZIP 重复路径处理：\(prepared.archiveNormalizationNotes.joined(separator: "；"))"
                )
            }
            if prepared.removedAppClip {
                await diagnostic("App Clip 已从签名副本移除，原始 IPA 保留。")
            }
            // ⚠️ **文案不许声称它没做的事**（2026-09-18 修正）。`prepare(...)` 只做
            // 「读中央目录 + 解压 + 结构改写 + 瘦身 + 归一化 + 删旧签名」——
            // **重签与打包都在它之后、不在这个计时窗口里**。原来那句写「（解压/改写/重签/打包）」
            // 会让人把这里误读成「四件事加起来 N 秒」，从而**去优化解压**，
            // 而真正可能的大头（1.46 GB 的 deflate 打包）**根本没被计时**。
            // ⚠️ **把 118 秒拆开**（2026-09-18）：`prepare` 内部有四次全树遍历，
            // 不拆就不知道瓶颈在**解压**还是在**遍历**（结构改写 / 瘦身 / 归一化）。
            // 两个数就足以定优化方向 —— 解压≈118 秒 ⇒ 瓶颈在解压；解压只有十几秒 ⇒ 瓶颈在遍历。
            let prepareSeconds = Date().timeIntervalSince(prepareStartedAt)
            let unzipSeconds = prepared.unzipSeconds
            await diagnostic(
                "签名：应用文件准备完成（解压 + 结构改写；重签与打包另计），耗时 \(Int(prepareSeconds)) 秒"
                    + "（解压 \(Int(prepared.unzipSeconds)) / 改写 \(Int(prepared.rewriteSeconds)) / 瘦身 \(Int(prepared.stripSeconds)) / 归一化 \(Int(prepared.normalizeSeconds)) 秒）"
            )
            try Task.checkCancellation()

            // ⚠️⚠️ **本地准备之后必须重建会话（换一份新的 anisette）**（2026-09-19 真机根因）✓
            //
            // anisette 里的 `X-Apple-I-MD` 是**一次性验证码**，有效期只有几十秒 ✗；
            // 而 `prepare` 的解压 + 三趟全树遍历要 **105–120 秒** ✗
            // ⇒ 拿两分钟前取的 anisette 去请求，Apple 判会话异常返回 **1100** ✗✗。
            //
            // 真机证据（构建 141，**两次尝试、两个不同 Apple ID，失败形态完全相同**）：
            //   23:56:05  「签名：设备环境已就绪」        ← anisette 在这里取
            //   23:56:06 → 23:58:09  本地准备 **120 秒**
            //   23:58:10  第一次 Apple 请求 ⇒ **1100** ✗（而 gap **之前**的请求**全部成功** ✓）
            // ⇒ 时间顺序完全对上：**anisette 取在前面、用在 120 秒之后** ✓
            //
            // 这也解释了为什么「换账号也一样失败」—— 它是**设备身份级**的，与账号无关 ✓。
            // 更早的请求（`fetchTeams` / `ensureDevice` / 证书检查）都在 gap **之前**，
            // 用的是当时还新鲜的那份 anisette，所以它们成功 ✓ —— 与日志完全一致 ✓。
            // ⚠️ **抽成闭包：每个阶段的 Apple 请求之前都要重建一次**（2026-09-19）。
            //
            // 这一条是**对照上游 AltStore 之后定下来的** ✓：
            // `AppManager` 把 `FetchAnisetteDataOperation` 排在
            // **本地打补丁之后、第一个 Apple 请求之前**，并让后续操作**显式依赖它** ——
            //     refreshAnisetteDataOperation.addDependency(patchAppOperation)
            //     fetchProvisioningProfilesOperation.addDependency(refreshAnisetteDataOperation)
            //
            // 但两者的 **Apple 工作窗口长度**差一个量级 ✗：
            //   - AltStore：刷完就**一次操作**取完描述文件 ✓ ⇒ 一份新鲜的够用；
            //   - Seal：App ID 阶段要发 **9 个 App ID × 2 次写请求** ✗ + 9 份描述文件 ✗
            //     ⇒ 远超 anisette 一次性码的寿命（真机证据：1100 都发生在 **App ID 阶段** ✓）。
            //
            // ⇒ **每个阶段的 Apple 请求之前都重建一次** ✓。多刷几次没有副作用：
            //   同一个 provider ⇒ machineID 不变 ✓，只是换一份新的验证码 ✓。
            //
            // ⚠️ 闭包里必须写 `self.`（Swift 要求显式捕获语义 ✗）；
            // 闭包**返回**新 session、由调用点赋值 —— 不让闭包去改捕获的 `var` ✓。
            let freshSession = { (label: String) async -> ALTAppleAPISession? in
                guard let freshAnisette = try? await self.anisetteProvider.fetch() else { return nil }
                await self.diagnostic("签名：已重建 Apple 会话（换新的 anisette 一次性码；\(label)）")
                return self.makeSession(for: secret, anisetteData: freshAnisette)
            }
            if let fresh = await freshSession("本地准备耗时 \(Int(prepareSeconds)) 秒") {
                session = fresh
            }

            // 证书轮换可能立刻让旧 profile 失效。磁盘容量、IPA 解包、Bundle 结构和
            // 本地重写必须全部先成功，确认已经具备可签产物后才允许触碰 Apple 证书。
            await progress(.preparingCertificate)
            stage = .certificate
            let identity = try await signingIdentity(
                account: account,
                isSeal: app.isSeal,
                allowsCertificateRotation: allowsCertificateRotation,
                secret: secret,
                team: team,
                session: session,
                deviceName: deviceName,
                selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                persistSigningMaterial: persistSigningMaterial,
                persistRevokedSigningMaterial: persistRevokedSigningMaterial
            )
            try Task.checkCancellation()

            // ⚠️ **App ID 阶段之前再刷一次**（2026-09-19）：这一阶段要连发
            // 9 个 App ID × 2 次写请求 ✗，是本轮里**最长**的 Apple 工作窗口，
            // 而真机上 1100 恰好都发生在这里 ✓。
            if let fresh = await freshSession("进入 App ID 阶段") {
                session = fresh
            }
            await progress(.preparingAppID)
            stage = .appID
            appIDContext = (team, session)
            let profileRequestStartedAt = Date()
            stage = .provisioningProfile
            let profilePreparation = try await provisioningProfiles(
                memoryLimitOverride: memoryLimitOverride,
                allowsAutomaticMemoryLimitForSharing: true,
                mappings: prepared.bundleIDMappings,
                originalMainBundleID: app.originalBundleIdentifier,
                mappedMainBundleID: prepared.mappedMainBundleID,
                // 完整重签按当前 IPA 的实际权限重新分配；描述文件续签仍沿用已安装拓扑。
                extensionProfileStrategy: .sharedMainProfile,
                appName: app.displayName,
                appURL: prepared.appURL,
                workspace: prepared,
                requestSealWidgetGroup: app.isSeal,
                requestOptionalFeatures: true,
                renewal: requiresExpirationExtension
                    ? RenewalHistory(app: profileBaseline ?? app, fallbackTargets: app.signingTargets) : nil,
                team: team,
                session: session,
                progress: progress,
                onWorkUnits: onWorkUnits
            )
            try Task.checkCancellation()
            guard profilePreparation.profiles.contains(where: {
                $0.bundleIdentifier == prepared.mappedMainBundleID
            }) else {
                throw Self.failure(
                    title: "主应用描述文件缺失",
                    reason: "Apple 未返回主应用（\(prepared.mappedMainBundleID)）的签名描述文件。",
                    recovery: "检查网络后重试；如持续失败请重新导入 IPA",
                    code: "SEAL-PROFILE-305"
                )
            }

            await progress(.signing)
            stage = .signing
            if !app.isSeal {
                try signingWorkspace.addOTAArtifactMarker(in: prepared.appURL)
            }
            let sharedProfileBundleIDs = try signingWorkspace
                .signedBundleTargets(in: prepared)
                .map(\.bundleIdentifier)
                .filter {
                    $0 == prepared.mappedMainBundleID
                        || profilePreparation.independentExtensionBundleIdentifiers.contains($0) == false
                }
            try await signApp(
                at: prepared.appURL,
                p12Data: identity.secret.certificateP12,
                mainBundleID: prepared.mappedMainBundleID,
                memoryLimitOverride: memoryLimitOverride,
                automaticallyEnablesMainMemoryLimit: profilePreparation.automaticallyEnablesMainMemoryLimit,
                profiles: profilePreparation.profiles,
                requestedPermissions: profilePreparation.requestedEntitlements,
                sharedProfileBundleIDs: sharedProfileBundleIDs,
                removeAppClipAssociation: prepared.removedAppClip,
                team: team,
                preserveRunningSealKeychainGroup: app.isSeal
            )
            try Task.checkCancellation()

            // 签名后的 bundle 集必须与准备阶段完全相同。描述文件、App Group 或门户异常
            // 绝不能通过删除 .appex 换取“可安装”的半成品；这条核验同时覆盖主包与每个
            // 扩展，阻止残缺产物进入打包和覆盖安装事务。
            let expectedSignedBundleIDs = Set(prepared.bundleIDMappings.values)
            let actualSignedBundleIDs = Set(
                try signingWorkspace.signedBundleTargets(in: prepared).map(\.bundleIdentifier)
            )
            guard actualSignedBundleIDs == expectedSignedBundleIDs else {
                throw Self.failure(
                    title: "签名产物不完整",
                    reason: "签名前后 Bundle 目标不一致，已拒绝安装不含全部扩展的 IPA。",
                    recovery: "重新签名；若持续发生，请导出日志并反馈。",
                    code: "SEAL-SIGN-412"
                )
            }

            let profileBindings = try validateEmbeddedProfiles(
                in: prepared,
                teamID: team.identifier,
                certificateSerialNumber: identity.certificate.serialNumber,
                deviceIdentifier: deviceIdentifier,
                previousTargets: app.signingTargets,
                previousApp: profileBaseline ?? app,
                requiresExpirationExtension: requiresExpirationExtension,
                requestedEntitlements: profilePreparation.requestedEntitlements,
                extensionProfileStrategy: profilePreparation.extensionProfileStrategy,
                independentExtensionBundleIdentifiers: profilePreparation.independentExtensionBundleIdentifiers,
                fetchedProfiles: profilePreparation.profiles,
                requestedAfter: ProvisioningProfileBinding.downloadBoundary(profileRequestStartedAt)
            )
            guard let mainBinding = profileBindings[prepared.mappedMainBundleID] else {
                throw Self.failure(
                    title: "描述文件校验失败",
                    reason: "签名完成后未找到主应用的 embedded.mobileprovision：\(prepared.mappedMainBundleID)。",
                    recovery: "重新获取描述文件",
                    code: "SEAL-PROFILE-317a"
                )
            }
            let certificateExpirationDate = identity.certificate.data
                .flatMap(X509CertificateValidityReader.validity(from:))?.notAfter
            if requiresExpirationExtension,
               let previousExpiry = (profileBaseline ?? app).effectiveSigningExpirationDate,
               min(profileBindings.values.map(\.expirationDate).min() ?? mainBinding.expirationDate,
                   certificateExpirationDate ?? .distantFuture) <= previousExpiry {
                throw Self.failure(
                    title: "应用有效期未延长",
                    reason: "本次签名的证书或描述文件未能延长当前应用的有效期。",
                    recovery: "检查签名证书后重新续签",
                    code: "SEAL-PROFILE-315a"
                )
            }
            let signedTargets = try signingWorkspace.signedBundleTargets(in: prepared)
            if let missing = installedEntitlementsForFallback.keys.sorted().first(where: { id in
                !signedTargets.contains(where: { $0.bundleIdentifier == id })
            }) {
                throw Self.failure(
                    title: "重签后无法保留扩展",
                    reason: "新签名包缺少原安装的扩展 \(missing)。",
                    recovery: "检查签名权限后重新续签",
                    code: "SEAL-ENTITLEMENT-402"
                )
            }
            var signedSnapshots: [String: SigningCompatibility.Snapshot] = [:]
            let applicationIdentifiers = try signedTargets.reduce(into: [String: String]()) {
                result, target in
                guard let application = ALTApplication(fileURL: target.bundleURL),
                      let signedEntitlements = try? application.readEntitlements(),
                      let identifier = signedEntitlements[ALTEntitlement.applicationIdentifier] as? String,
                      identifier.isEmpty == false,
                      identifier.contains("*") == false else {
                    throw Self.failure(
                        title: "签名身份校验失败",
                        reason: "无法从签名后的 \(target.bundleIdentifier) 读取完整 App ID，已停止生成签名包。",
                        recovery: "重新签名；若持续发生，请导出日志并反馈。",
                        code: "SEAL-SIGN-413"
                    )
                }
                if let required = installedEntitlementsForFallback[target.bundleIdentifier] {
                    let missing = required.keys.sorted().filter { key in
                        guard let requested = required[key],
                              let value = signedEntitlements[ALTEntitlement(rawValue: key)],
                              let signed = ProvisioningEntitlementValue.make(from: value) else { return true }
                        return !signed.permits(requested)
                    }
                    if !missing.isEmpty {
                        throw Self.failure(
                            title: "重签后无法保留权限",
                            reason: "\(target.bundleIdentifier) 的新签名未保留原应用权限：\(missing.joined(separator: "、"))。",
                            recovery: "检查签名权限后重新续签",
                            code: "SEAL-ENTITLEMENT-402"
                        )
                    }
                }
                signedSnapshots[target.bundleIdentifier] = SigningCompatibility.snapshot(
                    Dictionary(uniqueKeysWithValues: signedEntitlements.map { ($0.key.rawValue, $0.value) })
                )
                result[target.bundleIdentifier] = identifier
            }
            for (signedBundleID, binding) in profileBindings.sorted(by: { $0.key < $1.key }) {
                let serials = binding.certificateSerialNumbers.map {
                    "…" + SigningCertificateSelectionPolicy.normalizedSerialNumber($0).suffix(8)
                }.joined(separator: "、")
                await diagnostic(
                    "描述文件核验：目标=\(signedBundleID)，描述文件 Bundle=\(binding.bundleIdentifier)，UUID=\(binding.profileUUID ?? "缺失")，创建=\(Self.diagnosticDate(binding.creationDate))，到期=\(Self.diagnosticDate(binding.expirationDate))，证书=\(serials)，本轮新申请=是"
                )
            }

            stage = .packaging
            let signedIPAURL = prepared.rootURL.appending(path: "Signed.ipa")
            // 大包归档单独计时，ZIP64 路径会按大文件边界记录进度，便于从设备日志定位
            // 失败停在哪个资源。归档仍放在 Task.detached，避免长时间 I/O 饿死 actor 回调。
            let packageStartedAt = Date()
            await diagnostic("签名：开始写入最终 IPA 归档；ZIP64 大文件进度将记录在诊断日志")
            let archiveProgress: @Sendable (String) -> Void = { [weak self] message in
                Task { await self?.diagnostic("签名：\(message)") }
            }
            try await Task.detached(priority: .userInitiated) {
                try self.signingWorkspace.package(
                    prepared,
                    outputURL: signedIPAURL,
                    onProgress: archiveProgress
                )
            }.value
            await diagnostic(
                "签名：打包完成（ZIP/ZIP64，按文件类型压缩），耗时 \(Int(Date().timeIntervalSince(packageStartedAt))) 秒"
            )

            return PortalSigningResult(
                mappedMainBundleID: prepared.mappedMainBundleID,
                mappedBundleIdentifiers: prepared.bundleIDMappings,
                expirationDate: mainBinding.expirationDate,
                signedIPAURL: signedIPAURL,
                updatedSecret: identity.secret,
                certificateSerialNumber: identity.certificate.serialNumber,
                certificateExpirationDate: certificateExpirationDate,
                certificateMachineIdentifier: identity.certificate.machineIdentifier,
                deviceIdentifier: deviceIdentifier,
                teamID: team.identifier,
                profileBindings: profileBindings,
                applicationIdentifiers: applicationIdentifiers,
                extensionProfileStrategy: profilePreparation.extensionProfileStrategy,
                droppedExtensionBundleIdentifiers:
                    profilePreparation.droppedExtensionBundleIdentifiers,
                memoryLimitOverride: memoryLimitOverride,
                pluginInventory: prepared.pluginInventory,
                signedSnapshots: signedSnapshots
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch ALTAppleAPIError.invalidAnisetteData {
            throw ALTAppleAPIError(.invalidAnisetteData)
        } catch ALTAppleAPIError.maximumAppIDLimitReached {
            var refreshedInventory: ALTAppIDInventory?
            if let appIDContext {
                refreshedInventory = try? await fetchAppIDInventory(
                    team: appIDContext.team,
                    session: appIDContext.session,
                    bypassCache: true
                )
            }
            let refreshedAvailable = refreshedInventory?.availableQuantity
            let refreshedCount = refreshedInventory.map { String($0.appIDs.count) } ?? "未知"
            let availableDescription = refreshedAvailable.map { String($0) } ?? "未提供"
            let maxDescription = refreshedInventory?.maxQuantity.map { String($0) } ?? "未提供"
            await diagnostic(
                "Apple 拒绝新建 App ID 后已强制刷新清单：返回 \(refreshedCount) 项，"
                    + "可新建 \(availableDescription) 个，上限 \(maxDescription)"
            )
            let reason: String
            let recovery: String
            if refreshedAvailable == 0 {
                reason = "Apple 拒绝了本次 App ID 注册；刚刷新的 Apple 清单也显示当前可新建额度为 0。列表里有多少有效 App ID，不代表 7 天注册额度还剩多少。"
                recovery = "等待 Apple 注册额度恢复，或改用账号中已有的 Bundle ID 后重试"
            } else if let refreshedAvailable, refreshedAvailable > 0 {
                reason = "Apple 拒绝了本次 App ID 注册，但刚刷新的清单仍显示可新建 \(refreshedAvailable) 个。Apple 返回的清单与注册结果不一致，Seal 没有继续重复创建。"
                recovery = "稍后重新同步 Apple 清单再试；若仍不一致，请导出日志核对 Apple 返回值"
            } else {
                reason = "Apple 拒绝了本次 App ID 注册；Apple 未提供可用额度，当前列表数量不足以判断注册额度是否已恢复。"
                recovery = "稍后重新同步 Apple 清单再试；若仍失败，请导出日志核对 Apple 返回值"
            }
            throw Self.failure(
                title: "Apple 暂时拒绝新建 App ID",
                reason: reason,
                recovery: recovery,
                code: "SEAL-APPID-301"
            )
        } catch ALTAppleAPIError.incorrectCredentials {
            throw Self.failure(
                title: "Apple ID 凭据被拒绝",
                reason: "Apple 已明确拒绝当前登录凭据（可能密码已更改或账号被锁定）。",
                recovery: "前往「我的」页面重新登录该 Apple ID",
                code: "SEAL-AUTH-102d"
            )
        } catch ALTAppleAPIError.authenticationHandshakeFailed {
            throw ImportFailure(
                title: "登录握手未通过",
                reason: "与 Apple 的登录握手失败（常见原因：设备环境数据无效或系统时间偏差）。",
                recovery: "核对系统时间后重试；仍失败请检查 Anisette 设备环境。此错误不会把 Apple ID 标记为失效。",
                code: "SEAL-AUTH-102e",
                condition: .authenticationHandshakeRejected,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .sign,
                origin: .authentication
            )
        } catch let failure as ImportFailure {
            throw failure
        } catch {
            throw ApplePortalSigningFailure.make(stage: stage, error: error)
        }
    }

    private func fetchTeams(
        account: ALTAccount,
        session: ALTAppleAPISession,
        bypassCache: Bool = false
    ) async throws -> [ALTTeam] {
        // 批量缓存：同一账号的团队列表一轮批量里不变（见文件头 MARK 注释）。
        if bypassCache == false,
           let cached = await teamCache.cachedTeams(accountIdentifier: account.identifier) {
            return cached.value
        }
        let box: LegacyBox<[ALTTeam]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                    Self.resume(callback, value: teams, error: error)
                }
            }
        }
        // ⚠️ 成功就回填，**包括 bypass 的实时结果**（2026-10-22 门户提速）：
        // `ensureCurrentSession` 的会话验证是 bypass —— 它刚用实时请求确认了
        // 会话有效，紧接着的签名主流程却因旧实现「bypass 不写缓存」再冷拉一次
        // 同一份列表（慢网络 10–21 秒纯等待）。bypass 只管「读时不用旧缓存」，
        // 不该连「把刚拿到的新结果存下来」也一起禁掉；恢复性重拉同理，
        // 存的正是它刚确认过的最新列表。
        await teamCache.store(box.value, accountIdentifier: account.identifier)
        return box.value
    }

    private func ensureDevice(
        identifier: String,
        name: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTDevice {
        // 批量缓存：同一 Team + 同一设备，一轮批量里 ensure 一次就够
        //（`registerDevice` 是幂等的，设备已存在时直接返回；见文件头 MARK 注释）。
        let cacheKey = team.identifier + "\n" + identifier
        if let cached = cachedDevicesByTeamAndDeviceIdentifier[cacheKey],
           Self.isPortalReadCacheFresh(fetchedAt: cached.fetchedAt) {
            return cached.device
        }
        let devicesBox: LegacyBox<[ALTDevice]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchDevices(
                    for: team,
                    types: [.iphone, .ipad],
                    session: session
                ) { devices, error in
                    Self.resume(callback, value: devices, error: error)
                }
            }
        }
        if let device = devicesBox.value.first(where: { $0.identifier == identifier }) {
            cachedDevicesByTeamAndDeviceIdentifier[cacheKey] = (device, Date())
            return device
        }
        let deviceBox: LegacyBox<ALTDevice> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.registerDevice(
                    name: name,
                    identifier: identifier,
                    type: .iphone,
                    team: team,
                    session: session
                ) { device, error in
                    Self.resume(callback, value: device, error: error)
                }
            }
        }
        cachedDevicesByTeamAndDeviceIdentifier[cacheKey] = (deviceBox.value, Date())
        return deviceBox.value
    }

    /// 复用证书的最低剩余有效期：必须覆盖免费账号描述文件的 7 天寿命。
    /// 只查「当前未过期」会把明天就到期的证书签进新包，次日 iOS 判「尚未验证」闪退。

    private static func certificateReusable(_ certificate: ALTCertificate, now: Date = Date()) -> Bool {
        SigningCertificateMaterialPolicy.reuseStatus(certificate, now: now) == .reusable
    }

    private func signingIdentity(
        account: AppleAccountRecord,
        isSeal: Bool,
        allowsCertificateRotation: Bool,
        secret: AccountSecret,
        team: ALTTeam,
        session: ALTAppleAPISession,
        deviceName: String,
        selectedCertificateSerialNumber: String?,
        persistSigningMaterial: @escaping @Sendable (AccountSecret, String) async throws -> Void,
        persistRevokedSigningMaterial: @escaping @Sendable (AccountSecret, [String]) async throws -> Void
    ) async throws -> SigningIdentity {
        // 选中的证书与实际传给签名器的 P12 必须属于同一身份。切换失败不能退回旧私钥。
        func reuse(_ certificate: ALTCertificate, serial: String) throws -> SigningIdentity {
            guard let activated = secret.activated(for: serial, machineIdentifier: certificate.machineIdentifier) else {
                throw ImportFailure(
                    title: "请保留当前签名证书",
                    reason: "暂时无法核对本机保存的证书和私钥。",
                    recovery: "请导出诊断日志联系作者，请勿撤销证书。",
                    code: "SEAL-CERT-242",
                    retryDisposition: .manual
                )
            }
            return SigningIdentity(certificate: certificate, secret: activated)
        }

        // 快速路径：本地证书可读时先做"本地 + 可选校验"——能拉到 Apple 证书列表就比对，
        // 证书仍有效才复用本地证书；拉不到（大陆 IP 时限流很慢）则退回本地证书保持提速。
        // 否则本地证书已失效，落回慢速路径重新申请，避免旧证书配新描述文件触发 Rork 报
        // "Signing identity is not authorized by one of the provisioning profiles"。
        let effectiveSerial = selectedCertificateSerialNumber ?? secret.certificateSerialNumber
        if let serial = effectiveSerial,
           serial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
           let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: serial),
           let machineID = secret.machineIdentifier(for: serial),
           machineID.isEmpty == false {
            local.machineIdentifier = machineID
            // ⚠️ **不能再 `try?` 吞掉错误**（2026-09-18 真机）。
            // 原先这里写 `if let certificates = try? await fetchCertificates(...)`，错误被丢掉，
            // 于是日志只说「Apple 证书列表暂不可用」，**分不出是限流（1100）、超时还是网络**。
            // 而真机上这段静默可以长达 **112 秒**（抖音两次尝试都是：06:48:46→06:50:38、
            // 06:54:37→06:56:29，中间一行日志都没有）—— 没有任何线索可查。
            // ⇒ 记下**原因 + 耗时**，「暂不可用」才有判读价值。
            let fetchStartedAt = Date()
            var fetchedCertificates: [ALTX509Certificate]?
            var certificateFetchFailure: Error?
            do {
                fetchedCertificates = try await fetchCertificates(team: team, session: session)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                certificateFetchFailure = error
            }
            try Task.checkCancellation()
            // 列表拉取失败要记原因 + 耗时：原先只有一句「暂不可用」，分不出限流/超时/网络。
            if fetchedCertificates == nil {
                let fetchSeconds = Int(Date().timeIntervalSince(fetchStartedAt))
                var fetchReason = "原因未知"
                if let failure = certificateFetchFailure {
                    let ns = failure as NSError
                    let kind = Self.isSessionExpiredError(failure) ? "疑似限流（1100 会话过期）" : "非会话类错误"
                    fetchReason = "\(kind)；[\(ns.domain) \(ns.code)] \(ns.localizedDescription)"
                }
                await diagnostic("证书列表拉取失败：耗时 \(fetchSeconds) 秒；\(fetchReason)")
            }

            // 在生效列表且剩余有效期覆盖 7 天 profile 寿命才可复用：只查列表/只看当下未过期，
            // 会把「明天就到期的证书」签进新包，次日被 iOS 判「尚未验证」闪退。
            // 快速路径两支共用一份纯判定，让分支选择可单测（不再散在 actor private + 网络里）。
            let decision = SigningCertificateMaterialPolicy.fastPathReuseDecision(
                remoteSerials: fetchedCertificates?.map(\.serialNumber),
                targetSerialNumber: serial,
                reuseStatus: SigningCertificateMaterialPolicy.reuseStatus(local)
            )
            switch decision {
            case .reuseFromActiveList:
                await diagnostic("证书决策：复用 Apple 生效列表中的本机证书 …\(SigningCertificateSelectionPolicy.normalizedSerialNumber(serial).suffix(8))，剩余有效期已通过完整 7 天校验")
                return try reuse(local, serial: serial)
            case .reuseLocalWithoutList:
                await diagnostic("证书决策：Apple 证书列表暂不可用，复用本机证书 …\(SigningCertificateSelectionPolicy.normalizedSerialNumber(serial).suffix(8))；本地有效期已通过完整 7 天校验")
                return try reuse(local, serial: serial)
            case .fallThroughToSlowPath:
                break
            }
        }

        // 慢速路径：本地证书不可用，从 Apple 服务器获取证书列表。
        // ⚠️ **读操作 ⇒ 允许重试超时**（限流时 Apple 响应会变慢，20 秒超时后直接失败太脆；
        // 而超时不属于「会话过期」，原先完全不重试）。
        let certificates: [ALTX509Certificate] = try await withSessionRecovery("读取证书列表", retriesOnTimeout: true) {
            try await fetchCertificates(team: team, session: session)
        }
        try Task.checkCancellation()

        var reuseStatusBySerial: [String: SigningCertificateReuseStatus] = [:]
        for remote in certificates {
            guard let local = SigningCertificateMaterialPolicy.availableCertificate(
                secret: secret,
                serialNumber: remote.serialNumber
            ) else { continue }
            reuseStatusBySerial[remote.serialNumber] = SigningCertificateMaterialPolicy.reuseStatus(local)
        }
        let reusableCount = reuseStatusBySerial.values.filter { $0 == .reusable }.count
        let insufficientCount = reuseStatusBySerial.values.filter { $0 == .insufficientLifetime }.count
        let invalidCount = reuseStatusBySerial.values.filter { $0 == .invalidValidity }.count
        await diagnostic(
            "证书决策：远端 \(certificates.count) 张，可复用 \(reusableCount) 张，剩余不足 7 天 \(insufficientCount) 张，日期无效 \(invalidCount) 张，无本机私钥 \(certificates.count - reuseStatusBySerial.count) 张"
        )

        if let selectedCertificateSerialNumber,
           let remote = certificates.first(where: {
               SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) == SigningCertificateSelectionPolicy.normalizedSerialNumber(selectedCertificateSerialNumber)
           }),
           let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: selectedCertificateSerialNumber),
           Self.certificateReusable(local) {
            local.machineIdentifier = remote.machineIdentifier
            return try reuse(local, serial: selectedCertificateSerialNumber)
        }

        if let serial = secret.certificateSerialNumber,
           let remote = certificates.first(where: {
               SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) == SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
           }),
           let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: serial),
           Self.certificateReusable(local) {
            local.machineIdentifier = remote.machineIdentifier
            return try reuse(local, serial: serial)
        }

        // 根治「创建新证书覆盖旧 P12」的问题：新版本会按 serial 保留每一张
        // 自动创建过的 P12。当前绑定已被撤销时，先在这些历史材料里寻找仍在 Apple
        // 生效列表的证书；找到就自动修复绑定并无感复用，不申请新证书、不撤销旧 App。
        for remote in certificates {
            guard let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: remote.serialNumber),
                  Self.certificateReusable(local) else { continue }
            local.machineIdentifier = remote.machineIdentifier
            return try reuse(local, serial: remote.serialNumber)
        }

        // 运行包证书只用于安排轮换顺序：当前 Seal 的证书最后撤销，尽量缩短失效窗口。
        // 它同时决定撤销日志里「运行中Seal=是/否」说不说真话。
        // 只认真实 CMS 签名者：描述文件授权列表可能包含并未实际签名的证书（Task 10）。
        //
        // ⚠️ **必须无条件读，不能写成 `isSeal ? … : nil`**（2026-09-25，构建 38 真机）。
        // 撤销决策影响的是 **Seal 自己**，与「本轮在签谁」无关：签名第三方 App 时同样会把
        // 「Seal 正在用的那张」选进轮换候选 —— 本机无私钥 + 免费团队只有一个活动槽位 ⇒
        // 只能先撤销旧证书才能建新的，没有第二条路。
        // 旧写法只在 `isSeal == true` 时读 ⇒ 签第三方 App 时 `sealActualSignerSerials` 恒为空
        // ⇒ 每个候选的 `isRunningSealCertificate` 恒为 `false`、`rotationRank` 全是 2
        // ⇒ 日志打出「运行中Seal=否」，而「当前 Seal 在用证书排在最后」变成**假话**
        // ⇒ **Seal 的命根子证书被当成普通「无本机私钥」证书盲撤**。
        // 真机后果（构建 38，01:45:00）：签名 Guoguo 时撤销了 Seal 正在用的 …3DC8D5F3，
        // 随后那次自替换安装又没落盘 ⇒ Seal 停在「已被撤销证书签名的旧包」上，点开即闪退。
        let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
        let sealActualSignerSerials: Set<String>
        let sealSignerConfirmed: Bool
        if let runningIdentity,
           let target = runningIdentity.mainTarget,
           (target.status == .complete || target.status == .signerIdentified),
           target.signerSerialNumber.isEmpty == false {
            let signer = target.signerSerialNumber
            sealActualSignerSerials = [signer]
            sealSignerConfirmed = true
        } else {
            sealActualSignerSerials = []
            // 读不到运行身份时，无论本轮在签谁都值得记一条 —— 这正是「盲撤」风险最高的时刻。
            let summary = runningIdentity?.readFailureSummary ?? "installedIdentity 读取失败"
            await diagnostic("证书轮换前身份诊断：\(summary)", level: .warning)
            sealSignerConfirmed = false
        }

        // ⚠️ **不再「预判性轮换」—— 改成 SideStore 的「先创建」顺序**（2026-09-19，对照上游后改）。
        //
        // 原实现：免费团队 + 门户已有证书 ⇒ **先撤销旧证书、再创建新的** ✗
        //（当时的理由：免费团队只有一个活动槽位，继续 add 会确定性得到 3022/7460）。
        //
        // 但 SideStore 的 `CertificateProvisioningFlow` 是**先创建** ✓：
        //     复用活跃证书 → 不行 ⇒ 直接 `requestCertificate`（创建）
        //     → **只有创建失败**才进 `replaceCertificate`（撤销 → 再创建）
        //
        // ⇒ **差别出在「槽位其实可用」的时候**：Seal 的「不可用」是**本地判断** ✓
        //   （无本机私钥 / 剩余不足 7 天），可能比 Apple 的判定**更悲观** ✗
        //   ⇒ 于是**白撤掉一张本来还能用的证书** ✗✗。
        // ⇒ 而且「先创建」把「撤销了却没建成」的窗口压到**只在真的满时**才出现 ✓。
        //
        // ⇒ 现在统一走下面这条链路：**创建 → 撞 3022 → 才轮换** ✓
        //（免费团队撞 3022 的代价只是**一次注定失败的请求** ✓，可忽略；
        //  而**自动撤销能力保留** ✓ —— 撞 3022 后仍由 `rotateCertificatesAndCreateIdentity`
        //  撤销 + 重建，用户无需介入 ✓）。
        do {
            return try await createSigningIdentity(
                secret: secret,
                team: team,
                session: session,
                deviceName: deviceName,
                persistSigningMaterial: persistSigningMaterial
            )
        } catch let failure as ImportFailure where failure.code == "SEAL-CERT-204b" {
            // Seal 自身不能在后台静默撤销当前安装包证书；把额度错误交给失败抽屉，
            // 由用户在单页中选择证书并点击主按钮后，再继续自替换。
            if isSeal || !allowsCertificateRotation { throw failure }
            // 付费团队或 Apple 侧规则变化时，以明确 3022 为触发点执行同一轮换链路。
            let candidates = SigningCertificateMaterialPolicy.rotationCandidates(
                remoteSerialNumbers: certificates.map(\.serialNumber),
                reuseStatusBySerial: reuseStatusBySerial,
                runningSealSerialNumbers: sealActualSignerSerials
            ).filter(\.permitsDirectRotation)
            // 这里只能核实当前运行包。其他实例或缺少私钥的证书交由协调器核对设备引用，
            // 无法证明无人使用时保留证书，沿用用户确认入口。
            guard !candidates.isEmpty else { throw failure }
            return try await rotateCertificatesAndCreateIdentity(
                candidates: candidates,
                sealSignerConfirmed: sealSignerConfirmed,
                certificates: certificates,
                secret: secret,
                team: team,
                session: session,
                deviceName: deviceName,
                persistSigningMaterial: persistSigningMaterial,
                persistRevokedSigningMaterial: persistRevokedSigningMaterial
            )
        }
    }

    private func rotateCertificatesAndCreateIdentity(
        candidates: [SigningCertificateRotationCandidate],
        sealSignerConfirmed: Bool,
        certificates: [ALTX509Certificate],
        secret: AccountSecret,
        team: ALTTeam,
        session: ALTAppleAPISession,
        deviceName: String,
        persistSigningMaterial: @escaping @Sendable (AccountSecret, String) async throws -> Void,
        persistRevokedSigningMaterial: @escaping @Sendable (AccountSecret, [String]) async throws -> Void
    ) async throws -> SigningIdentity {
        // 规格硬规则：无法确认当前 Seal 真实签名证书 A 时，禁止自动撤销任何证书。
        // 「无本机私钥」的候选很可能就是运行中 Seal 的命根子证书（第三方工具签发的
        // 非标准结构读不出真实 signer），盲撤会让 Seal 重启后打不开。
        guard sealSignerConfirmed else {
            throw Self.certificateRotationBlockedForUnknownSealSigner()
        }
        await diagnostic("证书轮换：最多检查 \(candidates.count) 张不可用于完整 7 天签名的证书；逐张释放并立即尝试创建，当前 Seal 在用证书排在最后")
        // 免费团队只有一个活动槽位 ⇒ 撤销「Seal 正在用的那张」有时是**不可避免**的：
        // 不撤就建不出新证书，用户一个 App 都签不了。但后果必须说清 —— 撤销之后 Seal
        // 只能靠本事务末尾的自替换安装恢复；那一步一旦失败，Seal 立刻打不开
        // （真机构建 38 就是这样变砖的：撤销 …3DC8D5F3 后自替换没落盘）。
        let runningSealCandidates = candidates.filter { $0.isRunningSealCertificate }
        if runningSealCandidates.isEmpty == false {
            let serials = runningSealCandidates
                .map { SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) }
                .map { String($0.suffix(8)) }
                .joined(separator: "、")
            await diagnostic(
                "证书轮换：本轮将撤销 \(runningSealCandidates.count) 张 Seal 正在使用的证书（…\(serials)）；Seal 将在本事务末尾以新证书重新安装，安装完成前 Seal 自身不可用",
                level: .warning
            )
        }
        var updatedSecret = secret
        var revokedSerials: [String] = []
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            guard let certificate = certificates.first(where: {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(candidate.serialNumber)
            }) else { continue }
            let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(candidate.serialNumber)
            await diagnostic("证书轮换：撤销 …\(serial.suffix(8))，原因=\(rotationReasonText(candidate.reason))，运行中Seal=\(candidate.isRunningSealCertificate ? "是" : "否")")
            try await revokeCertificate(certificate, team: team, session: session)
            updatedSecret.removeStoredCertificateMaterial(serialNumber: candidate.serialNumber)
            revokedSerials.append(candidate.serialNumber)
            // 每撤销一张立刻持久化，避免进程在多张证书之间被系统终止后仍把已撤销
            // P12 当成有效材料；随后马上尝试创建，成功即停止继续撤销。
            try await persistRevokedSigningMaterial(updatedSecret, [candidate.serialNumber])
            // 加入 dismissal：避免 Apple 列表延迟导致已撤销证书在设置页重现。
            CertificateDismissalStore.dismiss(serialNumber: candidate.serialNumber)
            await diagnostic("证书轮换：已撤销并持久化 \(revokedSerials.count) 张，立即创建本机证书")
            do {
                let identity = try await createSigningIdentity(
                    secret: updatedSecret,
                    team: team,
                    session: session,
                    deviceName: deviceName,
                    persistSigningMaterial: persistSigningMaterial
                )
                let newSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(identity.certificate.serialNumber)
                await diagnostic("证书轮换：新证书已创建并保存，序列号末尾 …\(newSerial.suffix(8))")
                return identity
            } catch let failure as ImportFailure where failure.code == "SEAL-CERT-204b"
                && index + 1 < candidates.count {
                await diagnostic("证书轮换：释放一张后 Apple 仍返回 3022，继续处理下一张不可用证书", level: .warning)
            }
        }
        // ⚠️ 这条文案必须说清**后果**（2026-09-17）。
        //
        // 循环里是「先撤销、再创建」，而创建只在「3022 + 还有下一张」时才继续 ——
        // **其它错误直接抛出，而证书已经撤销了**。所以走到这里时，
        // **用那些证书签名的 App 已经无法启动**（这是本轮真机实测到的真实状态：
        // 某个账号 `证书检查：远端 0 张`，就是上一轮这么留下的）。
        //
        // 旧文案只说「已释放 N 张」+「稍后重试」，两个缺口：
        // ① 用户不会知道「为什么我的 App 突然打不开了」；
        // ② 若失败原因是会话失效（`SEAL-AUTH-102c` 那条路径），「稍后重试」是**无效建议** ——
        //    必须先重新验证账号。
        throw Self.failure(
            title: "证书轮换失败",
            reason: "已释放 \(revokedSerials.count) 张不可用证书，但 Apple 仍未允许创建新的本机签名身份。\n"
                + "用这些证书签名的 App 现在无法启动 —— 需要先让这个 Apple ID 恢复可用，"
                + "再把那些 App 重新签一次才能恢复。",
            recovery: "先确认这个 Apple ID 的登录仍然有效（必要时到「我的」重新验证），再重试",
            code: "SEAL-CERT-227"
        )
    }

    private func rotationReasonText(_ reason: SigningCertificateRotationReason) -> String {
        switch reason {
        case .missingPrivateKey: return "无本机私钥"
        case .insufficientLifetime: return "剩余不足7天"
        case .invalidValidity: return "证书日期无效"
        }
    }

    static func certificateRotationBlockedForUnknownSealSigner() -> ImportFailure {
        Self.failure(
            title: "无法确认当前 Seal 的签名证书",
            reason: "读不出当前 Seal 由哪张证书签名，为避免撤销后 Seal 打不开，已停止本次证书轮换。",
            recovery: "先用电脑的原签名工具覆盖安装一次 Seal，再回来续签",
            code: "SEAL-CERT-232"
        )
    }

    static func externalSealIdentityFailure(underlying: ImportFailure) -> ImportFailure {
        Self.failure(
            title: "Seal 尚未建立本机签名身份",
            reason: "当前 Seal 使用外部工具签发的证书，本机没有对应私钥。登录同一个 Apple ID 不会同步该私钥；为保护当前 Seal，已保留其证书。尝试创建本机证书时，Apple 拒绝了新增请求。\n\(underlying.reason)",
            recovery: "请先用原电脑签名工具为 Seal 续期以保持可用，再在电脑端检查该账号证书状态。待账号允许新建证书后，回到 Seal 再次续签；本页重复检查或重新登录不会补回外部私钥。",
            code: "SEAL-CERT-221"
        )
    }

    static func missingLocalPrivateKeyFailure(serialNumber: String) -> ImportFailure {
        let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
        return Self.failure(
            title: "本机缺少证书私钥",
            reason: "Apple 账号下仍有证书（序列号末尾 …\(normalizedSerial.suffix(12))），但本机没有可用的 P12 私钥。已安装的 App 仍可能继续运行，因为它们使用的是包内已签入的证书；新签名不能只靠 Apple 服务器上的公钥证书完成。",
            recovery: "请在「我的 → 签名证书 → Apple ID」导入原 Seal 导出的 P12 后重试。",
            code: "SEAL-CERT-204c"
        )
    }

    static func staleCertificateBindingFailure(
        serialNumber: String,
        availableCertificateCount: Int
    ) -> ImportFailure {
        let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
        let remainingText = availableCertificateCount == 0
            ? "Apple 账号当前没有可用的开发证书记录"
            : "Apple 账号还有 \(availableCertificateCount) 张证书，但它们不是本机当前绑定的那张"
        return Self.failure(
            title: "本机绑定的证书已不存在",
            reason: "本机记录绑定的证书序列号末尾为 …\(normalizedSerial.suffix(12))，Apple 侧已找不到它。\(remainingText)。已安装 App 仍可能继续运行，但不能用另一张证书的公钥冒充本机私钥签名。",
            recovery: "请在「我的」中核对账号证书清单及本机签名身份；若当前 Seal 来自电脑工具，请先用原工具保持 Seal 可用，再处理证书绑定。",
            code: "SEAL-CERT-204d"
        )
    }

    private func createSigningIdentity(
        secret: AccountSecret,
        team: ALTTeam,
        session: ALTAppleAPISession,
        deviceName: String,
        persistSigningMaterial: @escaping @Sendable (AccountSecret, String) async throws -> Void
    ) async throws -> SigningIdentity {
        try Task.checkCancellation()
        let round = RenewalCertificateRound.current
        if let round, await round.beginCreation(team: team.identifier) == false {
            throw Self.failure(
                title: "请重新核对签名证书",
                reason: "请稍后在「我的」中检查签名证书，再续签未完成的应用。",
                recovery: "检查签名证书",
                code: "SEAL-CERT-241"
            )
        }
        let requested: ALTCertificate
        do {
            // ⚠️ **证书创建也必须过 `withSessionRecovery`**（2026-09-17 补）。
            //
            // 另外两个 portal 变更（创建 App ID、申请描述文件）早就有它，**只有证书创建漏了** ——
            // 而同一条「遇 1100 退避重试」的规则漏在一条链路上，正是本仓反复踩的坑。
            //
            // 为什么这条最要紧：**证书是整条签名流程里第一个真正落到 Apple 侧的变更**，
            // 多扩展 App（抖音 = 主 App + 8 扩展）的上一次尝试刚连发过一批请求，
            // 这次一上来就可能撞上短时限流 ⇒ 返回 1100 ⇒ 被 `certificateFailure` 归类成
            // 「账号需要重新验证」⇒ 用户去重新验证、再签、又被限流（用户 2026-09-17 反馈的死循环）。
            //
            // 退避重试后仍失败才向上抛。顺带：`withSessionRecovery` 每次重试都会写
            // 「Apple 会话疑似被限流，退避 N 秒后重试 创建证书」—— 这条日志本身就是
            // 「到底是不是限流」的直接证据（此前证书阶段完全看不到这一层）。
            let created = try await withSessionRecovery("创建证书") {
                try await addCertificate(
                    team: team,
                    session: session,
                    deviceName: deviceName
                )
            }
            requested = created
        } catch {
            if let failure = CertificateRequestFailurePolicy.requestFailure(error: error) {
                if failure.code == "SEAL-CERT-204b" {
                    await round?.rejectedCreation(team: team.identifier)
                }
                try? await logStore?.append(
                    category: .signing, level: .error,
                    message: "SEAL-CERT-204b 底层诊断：\(CertificateRequestFailurePolicy.diagnostic(for: error))",
                    code: "SEAL-CERT-204b"
                )
                throw failure
            }
            throw error
        }

        do {
            // Cancellation after creation must enter the new-certificate cleanup path.
            try Task.checkCancellation()
            guard let certificate = try await waitForCreatedCertificate(
                serialNumber: requested.serialNumber,
                team: team,
                session: session
            ) else {
                throw Self.failure(
                    title: "证书创建结果不一致",
                    reason: "Apple 已返回新证书，但重新同步后无法确认该证书。",
                    recovery: "重新同步证书",
                    code: "SEAL-CERT-209a"
                )
            }
            let fullCert = ALTCertificate(x509: certificate, privateKey: requested.privateKey)
            guard Self.certificateReusable(fullCert) else {
                throw Self.failure(
                    title: "新证书有效期不足",
                    reason: "Apple 刚创建的证书无法覆盖一份完整 7 天描述文件，Seal 已停止使用该证书。",
                    recovery: "确认手机日期时间为自动设置后重试",
                    code: "SEAL-CERT-229"
                )
            }
            guard let p12 = try? fullCert.unencryptedP12Data() else {
                throw Self.failure(
                    title: "无法保存新证书",
                    reason: "Apple 已创建证书，但本机无法将证书与私钥合成 P12。",
                    recovery: "重试签名",
                    code: "SEAL-CERT-202a"
                )
            }

            var updatedSecret = secret
            updatedSecret.storeCertificateMaterial(
                p12: p12,
                serialNumber: certificate.serialNumber,
                machineIdentifier: certificate.machineIdentifier
            )

            try await persistSigningMaterial(updatedSecret, certificate.serialNumber)
            let validity = certificate.data.flatMap(X509CertificateValidityReader.validity(from:))
            await diagnostic(
                "新证书核验：序列号末尾 …\(SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber).suffix(8))，生效=\(Self.diagnosticDate(validity?.notBefore))，到期=\(Self.diagnosticDate(validity?.notAfter))，本机P12=已保存"
            )
            return SigningIdentity(certificate: fullCert, secret: updatedSecret)
        } catch {
            let cleanedUp = await cleanUpNewCertificate(
                serialNumber: requested.serialNumber,
                certificate: requested,
                team: team,
                session: session,
                secret: secret
            )
            guard cleanedUp else {
                throw Self.failure(
                    title: "证书清理未完成",
                    reason: "签名证书已创建，但后续处理失败；自动撤销该证书也失败，可能残留一个占用名额的证书。",
                    recovery: "请稍后重试",
                    code: "SEAL-CERT-215c"
                )
            }
            if let failure = error as? ImportFailure { throw failure }
            throw error
        }
    }

    private func waitForCreatedCertificate(
        serialNumber: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTX509Certificate? {
        let maxAttempts = 10
        let retryDelayNanoseconds: UInt64 = 500_000_000
        var lastFetchError: Error?
        var hadSuccessfulFetch = false

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()

            do {
                let certificates = try await fetchCertificates(team: team, session: session)
                hadSuccessfulFetch = true
                if let certificate = certificates.first(where: {
                    $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
                }) {
                    return certificate
                }
            } catch {
                lastFetchError = error
            }

            if attempt + 1 < maxAttempts {
                try await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }

        if hadSuccessfulFetch {
            return nil
        }
        if let lastFetchError {
            throw lastFetchError
        }
        return nil
    }
    private func cleanUpNewCertificate(
        serialNumber: String,
        certificate: ALTCertificate,
        team: ALTTeam,
        session: ALTAppleAPISession,
        secret: AccountSecret
    ) async -> Bool {
        if (try? await revokeCertificate(certificate.x509, team: team, session: session)) != nil {
            return true
        }

        await anisetteProvider.resetProvisioning()
        guard let anisette = try? await anisetteProvider.fetch() else { return false }
        let refreshedSession = makeSession(for: secret, anisetteData: anisette)
        guard let certificates = try? await fetchCertificates(
            team: team,
            session: refreshedSession
        ) else {
            return false
        }
        guard let exactCertificate = certificates.first(where: {
            $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            return true
        }
        return (try? await revokeCertificate(
            exactCertificate,
            team: team,
            session: refreshedSession
        )) != nil
    }

    private func fetchCertificates(
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> [ALTX509Certificate] {
        // 批量缓存：同一 Team 的证书列表一轮批量里不变（写成功即失效）。
        if let cached = cachedCertificatesByTeamIdentifier[team.identifier],
           Self.isPortalReadCacheFresh(fetchedAt: cached.fetchedAt) {
            return cached.certs
        }
        let box: LegacyBox<[ALTX509Certificate]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchCertificates(for: team, session: session) {
                    certificates, error in
                    Self.resume(callback, value: certificates, error: error)
                }
            }
        }
        cachedCertificatesByTeamIdentifier[team.identifier] = (box.value, Date())
        return box.value
    }

    /// 创建签名证书（写 API）。
    ///
    /// 超时的语义和读 API 完全不同，这里必须区别对待：
    /// - 请求超时**不代表失败** —— Apple 可能已经建好证书，只是响应没回来；
    /// - 即使建好了也**拿不回来** —— 私钥由 AltSign 在本地生成、只随响应返回，响应一丢就不可恢复。
    ///
    /// 所以这里绝不盲目重试（会多占一个证书名额），也绝不自动撤销（可能撤掉正要用的证书），
    /// 而是超时后**对账一次**远端证书列表，把「到底留下了什么」如实告诉用户（见 `OrphanReconciliation`）。
    private func addCertificate(
        team: ALTTeam,
        session: ALTAppleAPISession,
        deviceName: String
    ) async throws -> ALTCertificate {
        let machineName = certificateMachineName(deviceName: deviceName)
        do {
            let box: LegacyBox<ALTCertificate> = try await withAppleTimeout(30) {
                try await withCheckedThrowingContinuation {
                    continuation in
                    let callback = ContinuationBox(continuation)
                    ALTAppleAPI.shared.addCertificate(
                        machineName: machineName,
                        to: team,
                        session: session
                    ) { certificate, error in
                        Self.resume(callback, value: certificate, error: error)
                    }
                }
            }
            // 写成功即失效证书列表缓存（2026-10-04 批量缓存）。
            invalidateCertificatesCache(forTeamIdentifier: team.identifier)
            return box.value
        } catch {
            guard Self.isTimeoutError(error) else { throw error }
            let reconciliation = await reconcileCertificateCreation(
                machineName: machineName,
                team: team,
                session: session
            )
            throw Self.certificateCreationUnknownFailure(reconciliation)
        }
    }

    /// 写 API 超时后的对账结论。三种结果必须分开，不能把「无法确认」当成「没有创建」。
    /// 非 private：错误码与文案由单测直接断言（超时路径无法用真实 ALTAppleAPI 触发）。
    enum OrphanReconciliation {
        /// 远端列表里没有本次 machineName 对应的证书 —— 可判定创建未生效，重试是安全的。
        case none
        /// 远端确实多出了这张证书，但私钥已随丢失的响应一起没了；只能如实告知，
        /// 回收交给后续限额触发时的无感清理（证书页已只读，不再提供手动撤销入口）。
        case found(serialNumber: String)
        /// 对账请求本身也失败，无法判定。必须按「未知」处理。
        case inconclusive
    }

    /// 写 API 超时（`withAppleTimeout` 统一抛出的 `URLError.timedOut`）。
    static func isTimeoutError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .timedOut
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
    }

    /// 超时对账：按本次请求使用的 machineName 查远端证书列表。
    /// machineName 现在是固定友好名（如 `Seal-iPhone`），同一账号下可能有多张同名证书，
    /// 因此取「创建时间最新」的一张作为本次请求的产物，避免误认旧证书。
    private func reconcileCertificateCreation(
        machineName: String,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async -> OrphanReconciliation {
        guard let certificates = try? await fetchCertificates(team: team, session: session) else {
            return .inconclusive
        }
        let matches = certificates.filter { $0.machineName == machineName }
        guard let match = matches.max(by: { $0.creationDate < $1.creationDate }) else {
            return .none
        }
        return .found(serialNumber: match.serialNumber)
    }

    static func certificateCreationUnknownFailure(
        _ reconciliation: OrphanReconciliation
    ) -> ImportFailure {
        switch reconciliation {
        case let .found(serialNumber):
            return ImportFailure(
                title: "证书已创建但私钥已丢失",
                reason: "创建证书的请求超时，Apple 实际已创建证书（序列号 \(serialNumber)），但响应丢失，私钥无法取回，这张证书不能用于签名。",
                recovery: "请稍后重试",
                code: "SEAL-CERT-209b"
            )
        case .none:
            return ImportFailure(
                title: "证书创建未生效",
                reason: "创建证书的请求超时；对账后确认 Apple 并未创建该证书。",
                recovery: "重试签名",
                code: "SEAL-CERT-209c"
            )
        case .inconclusive:
            return ImportFailure(
                title: "证书创建结果未知",
                reason: "创建证书的请求超时，且对账请求同样失败，无法确认 Apple 是否已创建证书。此时盲目重试会多占一个证书名额。",
                recovery: "先到「我的」→「签名证书」确认是否多出一张证书，再决定是否重试",
                code: "SEAL-CERT-209d"
            )
        }
    }

    private func certificateMachineName(deviceName: String) -> String {
        let sanitizedDevice = deviceName
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let devicePart = sanitizedDevice.isEmpty ? "Device" : String(sanitizedDevice.prefix(18))
        return "Seal-\(devicePart)"
    }

    private func revokeCertificate(
        _ certificate: ALTX509Certificate,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws {
        try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.revoke(certificate, for: team, session: session) {
                    success, error in
                    if success {
                        callback.resume()
                    } else {
                        callback.resume(
                            throwing: error ?? URLError(.badServerResponse)
                        )
                    }
                }
            }
        }
    }

    private func provisioningProfiles(
        memoryLimitOverride: Bool? = nil,
        allowsAutomaticMemoryLimitForSharing: Bool = false,
        mappings: [String: String],
        originalMainBundleID: String,
        mappedMainBundleID: String,
        extensionProfileStrategy: AppExtensionProfileStrategy,
        independentExtensionBundleIdentifiers recordedIndependentBundleIdentifiers: Set<String>? = nil,
        appName: String,
        appURL: URL,
        workspace: PreparedSigningWorkspace,
        recordedSealGroups: [String: [String]] = [:],
        requestSealWidgetGroup: Bool = false,
        requestOptionalFeatures: Bool = false,
        renewal: RenewalHistory? = nil,
        team: ALTTeam,
        session: ALTAppleAPISession,
        progress: @escaping @Sendable (SigningStage) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void = { _ in }
    ) async throws -> ProfilePreparation {
        guard let mainApplication = ALTApplication(fileURL: appURL) else {
            throw Self.failure(
                title: "无法签名",
                reason: "应用结构无效，无法从 \(appURL.path) 解析出主应用（可能缺少 Info.plist 或可执行文件）。",
                recovery: "检查 IPA",
                code: "SEAL-SIGN-404a"
            )
        }
        var applications = [mainApplication.bundleIdentifier: mainApplication]
        for appExtension in mainApplication.appExtensions {
            applications[appExtension.bundleIdentifier] = appExtension
        }
        // ⚠️ **entitlements 取证**（2026-09-18）：`ALTApplication.entitlements` 的底层是
        // `try? LdidBridge.entitlements(at:) ?? ""` —— 读取失败会**静默**变成空串，不报错。
        // 空串 ⇒ 本次能力集为空 ⇒ 付费账号不会分配 App Group、免费账号的 features 比对恒空。
        // 这条只报**数量**（不报键名与值，无凭据风险），用来区分
        // 「IPA 本身没有 entitlements（砸壳时被剥掉）」和「读取失败」—— 前者无解，后者要修。
        let bundlesWithEntitlements = applications.values.filter {
            $0.entitlements.isEmpty == false
        }.count
        await diagnostic(
            "App 能力取证：共 \(applications.count) 个 bundle（主 App 1 + 扩展 \(applications.count - 1)），"
                + "其中带非空 entitlements 的 \(bundlesWithEntitlements) 个"
        )

        // ⚠️ **共享主描述文件的前提是「主 App 的能力集 ⊇ 每个保留扩展的能力集」**（2026-09-24 真机）。
        // 真机实证（构建 27）：`LiveProcess` 请求 `com.apple.developer.kernel.increased-memory-limit`，
        // 而它只声明在扩展上、不在主 App 上 ⇒ 共享模式下门户**只为主 App** 提交能力
        // ⇒ 主描述文件不授予它 ⇒ 签后逐 bundle 校验必报 `SEAL-ENTITLEMENT-401`
        // （LiveContainer 连续 5 次签不上）。
        // 完整签名可先申请主应用的内存权限；其余不兼容扩展仍走独立描述文件。
        // ⚠️ 拓扑判据与门户 feature 请求不能混为一谈：后者只能包含可提交 feature，
        // 前者必须保留原 IPA 中所有非签名器托管的能力，才能给 LiveProcess 一类扩展
        // 建立独立 App ID / profile / App Group 绑定。签后校验仍只使用可由 profile
        // 授予的请求集，避免把 Apple 不公开支持的能力伪报成 profile 缺失。
        // ⚠️ 用**赋值式**累加而不是 `Dictionary(uniqueKeysWithValues:)`：后者遇到重复键会
        // **直接 trap（崩溃）**，而 `mappings` 是 `[原始 ID: 映射后 ID]`，映射后 ID 在
        // 「扩展 ID 需要哈希缩短」那条路径上理论上存在碰撞面 —— 签名链路上崩溃远糟于静默取后者。
        // 下面 `requestedEntitlements` 也是同样的赋值式累加，两处**同源**才谈得上「判据一致」。
        // ── entitlements 缓存（性能优化 2026-10-04）：`ALTApplication.entitlements`
        // 底层是 `LdidBridge.entitlements(at:)`（Mach-O 解析），本函数内 4 处调用，
        // 这里一次取全缓存，后续透传，省重复解析。
        let missingApplications = Set(mappings.values).subtracting(applications.keys)
        guard missingApplications.isEmpty else {
            throw Self.failure(
                title: "无法读取应用组件",
                reason: "IPA 中缺少这些签名目标：\(missingApplications.sorted().joined(separator: "、"))。Seal 已在申请 App ID 前停止。",
                recovery: "重新导入完整 IPA 后重试",
                code: "SEAL-ENTITLEMENT-404"
            )
        }
        var cachedEntitlementsByBundleID: [String: [ALTEntitlement: any Sendable]] = [:]
        for (bundleID, application) in applications {
            do {
                cachedEntitlementsByBundleID[bundleID] = AppGroupOrderingPolicy.removingEmptyGroupDeclaration(
                    from: try application.readEntitlements(), groupKey: .appGroups
                )
            } catch {
                throw Self.failure(
                    title: "无法读取应用权限",
                    reason: "无法解析 \(bundleID) 的 Mach-O 权限声明：\(ErrorDiagnosticFormatter.diagnostic(for: error))。为避免错误共享或丢失能力，Seal 已在申请 App ID 前停止签名。",
                    recovery: "重新获取 IPA 后重试",
                    code: "SEAL-ENTITLEMENT-404"
                )
            }
        }
        if requestSealWidgetGroup,
           let widget = applications.values.first(where: {
               $0.fileURL.lastPathComponent == SealWidgetSnapshot.extensionBundleName
           }) {
            // BoxLiveProcess shares the same group container: Box guest
            // data lives there because the extension sandbox refuses to
            // mmap guest code from the host-private directory. It joins
            // the entitlement injection whenever present; the ALTAppGroups
            // declaration gate stays on main+widget so packages built
            // before the extension declared the group still qualify.
            let boxLiveProcess = applications.values.first(where: {
                $0.fileURL.lastPathComponent == "BoxLiveProcess.appex"
            })
            let targets = [mainApplication, widget] + [boxLiveProcess].compactMap { $0 }
            let declaresWidgetGroup = [mainApplication, widget].allSatisfy { target in
                let info = NSDictionary(contentsOf: target.fileURL.appending(path: "Info.plist"))
                return (info?["ALTAppGroups"] as? [String])?.contains(where: SealWidgetSnapshot.isWidgetGroup) == true
            }
            if declaresWidgetGroup {
                for target in targets {
                    let id = target.bundleIdentifier
                    let groups = cachedEntitlementsByBundleID[id]?[.appGroups] as? [String] ?? []
                    if !groups.contains(where: SealWidgetSnapshot.isWidgetGroup) {
                        cachedEntitlementsByBundleID[id]?[.appGroups] = groups + [SealWidgetSnapshot.group]
                    }
                }
            }
        }
        let appGroupBundleCount = cachedEntitlementsByBundleID.values.filter {
            ($0[.appGroups] as? [String])?.isEmpty == false
        }.count
        await diagnostic("App 能力取证：声明 App Group 的签名目标 \(appGroupBundleCount) 个（共 \(applications.count) 个）")
        if let enabled = memoryLimitOverride {
            let key = ALTEntitlement(rawValue: MemoryLimitPreference.entitlement)
            if enabled { cachedEntitlementsByBundleID[mappedMainBundleID]?[key] = true }
            else { cachedEntitlementsByBundleID[mappedMainBundleID]?.removeValue(forKey: key) }
        }
        if workspace.removedAppClip, var main = cachedEntitlementsByBundleID[mappedMainBundleID] {
            main.removeValue(forKey: ALTEntitlement(rawValue: "com.apple.developer.associated-appclip-app-identifiers"))
            let domainsKey = ALTEntitlement(rawValue: "com.apple.developer.associated-domains")
            if let domains = main[domainsKey] as? [String] {
                let retained = domains.filter { !$0.hasPrefix("appclips:") }
                if retained.isEmpty { main.removeValue(forKey: domainsKey) }
                else { main[domainsKey] = retained }
            }
            cachedEntitlementsByBundleID[mappedMainBundleID] = main
        }
        for (bundleID, groups) in recordedSealGroups where cachedEntitlementsByBundleID[bundleID] != nil {
            cachedEntitlementsByBundleID[bundleID]?[.appGroups] = groups
        }
        // BoxLiveProcess may have no recorded groups (extension added
        // after the installed build was signed): without this it would
        // get a freshly mapped group while main/widget keep the
        // recorded one, and host/extension would resolve different
        // containers. Give it the recorded widget group verbatim; the
        // mapping pass below keeps existing/suffixed names unchanged.
        if let recordedWidgetGroups = recordedSealGroups[mappedMainBundleID]?
            .filter(SealWidgetSnapshot.isWidgetGroup),
           !recordedWidgetGroups.isEmpty,
           let boxLiveProcess = applications.values.first(where: {
               $0.fileURL.lastPathComponent == "BoxLiveProcess.appex"
           }),
           recordedSealGroups[boxLiveProcess.bundleIdentifier] == nil,
           cachedEntitlementsByBundleID[boxLiveProcess.bundleIdentifier] != nil {
            let existing = cachedEntitlementsByBundleID[boxLiveProcess.bundleIdentifier]?[.appGroups] as? [String] ?? []
            cachedEntitlementsByBundleID[boxLiveProcess.bundleIdentifier]?[.appGroups] =
                existing.filter { !SealWidgetSnapshot.isWidgetGroup($0) } + recordedWidgetGroups
        }
        var existingGroupIdentifiers: [String] = []
        let hasAppGroupEntitlements = cachedEntitlementsByBundleID.values.contains { entitlements in
            (entitlements[.appGroups] as? [String])?.isEmpty == false
        }
        if hasAppGroupEntitlements {
            let availableAppGroups = try await withSessionRecovery("读取 App Groups") {
                try await fetchAppGroups(team: team, session: session)
            }
            existingGroupIdentifiers = availableAppGroups.map(\.groupIdentifier)
            for bundleID in Array(cachedEntitlementsByBundleID.keys) {
                guard var entitlements = cachedEntitlementsByBundleID[bundleID],
                      let groups = entitlements[.appGroups] as? [String] else { continue }
                if let originalGroups = recordedSealGroups[bundleID] {
                    guard Set(originalGroups).isSubset(of: Set(existingGroupIdentifiers)) else {
                        throw Self.failure(
                            title: "找不到原应用组",
                            reason: "当前开发团队缺少 Seal 已安装版本使用的应用组。",
                            recovery: "在原开发团队恢复应用组后再续签",
                            code: "SEAL-ENTITLEMENT-405"
                        )
                    }
                    continue
                }
                entitlements[.appGroups] = AppGroupIdentifierPolicy.mappedIdentifiers(
                    groups,
                    teamIdentifier: team.identifier,
                    existingIdentifiers: existingGroupIdentifiers
                )
                cachedEntitlementsByBundleID[bundleID] = entitlements
            }
        }
        var entitlementsByBundleID: [String: Set<String>] = [:]
        var entitlementValuesByBundleID: [String: [String: ProvisioningEntitlementValue]] = [:]
        // ⚠️ **期望集合取 `mappings.values`（映射后 Bundle ID），不是 `applications` 的键。**
        // 两者应一致（`ALTApplication` 是在 `SigningWorkspace` 改写 bundle ID **之后**加载的），
        // 但下面那个 `guard ... else { continue }` 会**静默跳过**读不到的 bundle ——
        // 那样 `entitlementsByBundleID` 就会缺键，而「缺键」与「真的是空集」在默认共享模式下
        // 含义完全不同（前者会让判据误以为该扩展什么都没要 ⇒ 共享 ⇒ 能力丢失）。
        // 把期望集合显式传下去，让 `sharedProfileBlocker` 能对「缺键」fail closed。
        let expectedBundleIdentifiers = Array(mappings.values)
        for mappedBundleID in expectedBundleIdentifiers {
            guard let rawEntitlements = cachedEntitlementsByBundleID[mappedBundleID] else { continue }
            let rawKeys = Set(rawEntitlements.keys.map(\.rawValue))
            entitlementsByBundleID[mappedBundleID] =
                AppExtensionProfileStrategy.profileTopologyEntitlements(from: rawKeys)
            var values: [String: ProvisioningEntitlementValue] = [:]
            for (entitlement, value) in rawEntitlements
                where AppExtensionProfileStrategy.profileTopologyEntitlements(from: [entitlement.rawValue])
                    .contains(entitlement.rawValue) {
                guard let converted = ProvisioningEntitlementValue.make(from: value) else {
                    throw Self.failure(
                        title: "应用权限无法解析",
                        reason: "\(mappedBundleID) 的权限 \(entitlement.rawValue) 包含无法比较的值类型，无法确认扩展能否共享主描述文件。",
                        recovery: "检查 IPA 权限后重试",
                        code: "SEAL-ENTITLEMENT-403"
                    )
                }
                values[entitlement.rawValue] = converted
            }
            entitlementValuesByBundleID[mappedBundleID] = values
        }
        let automaticallyEnablesMainMemoryLimit = allowsAutomaticMemoryLimitForSharing
            && extensionProfileStrategy != .independentProfiles
            && MemoryLimitPreference.shouldEnableForSharing(
                manualOverride: memoryLimitOverride,
                mainBundleID: mappedMainBundleID,
                entitlementsByBundleID: entitlementsByBundleID,
                entitlementValuesByBundleID: entitlementValuesByBundleID,
                expectedBundleIdentifiers: expectedBundleIdentifiers
            )
        if automaticallyEnablesMainMemoryLimit {
            let key = MemoryLimitPreference.entitlement
            cachedEntitlementsByBundleID[mappedMainBundleID]?[ALTEntitlement(rawValue: key)] = true
            entitlementsByBundleID[mappedMainBundleID]?.insert(key)
            entitlementValuesByBundleID[mappedMainBundleID]?[key] = .bool(true)
            await diagnostic("扩展共用主描述文件需要提高内存限制：本轮自动为主应用申请")
        }
        let detectedIndependentBundleIdentifiers: Set<String>
        if extensionProfileStrategy == .independentProfiles {
            detectedIndependentBundleIdentifiers = Set(expectedBundleIdentifiers.filter {
                $0 != mappedMainBundleID
            })
        } else {
            detectedIndependentBundleIdentifiers = AppExtensionProfileStrategy.independentBundleIdentifiers(
                mainBundleID: mappedMainBundleID,
                entitlementsByBundleID: entitlementsByBundleID,
                entitlementValuesByBundleID: entitlementValuesByBundleID,
                expectedBundleIdentifiers: expectedBundleIdentifiers
            )
        }
        let expectedExtensionBundleIdentifiers = Set(expectedBundleIdentifiers).subtracting([mappedMainBundleID])
        let independentExtensionBundleIdentifiers = detectedIndependentBundleIdentifiers
            .union(recordedIndependentBundleIdentifiers ?? [])
            .intersection(expectedExtensionBundleIdentifiers)
        let resolvedExtensionProfileStrategy = AppExtensionProfileStrategy.resolvedStrategy(
            mainBundleID: mappedMainBundleID,
            expectedBundleIdentifiers: expectedBundleIdentifiers,
            independentBundleIdentifiers: independentExtensionBundleIdentifiers
        )
        if detectedIndependentBundleIdentifiers.isEmpty == false,
           extensionProfileStrategy != .independentProfiles {
            let blockers = AppExtensionProfileStrategy.sharedProfileBlockers(
                mainBundleID: mappedMainBundleID,
                entitlementsByBundleID: entitlementsByBundleID,
                entitlementValuesByBundleID: entitlementValuesByBundleID,
                expectedBundleIdentifiers: expectedBundleIdentifiers
            )
            let details = blockers.map { blocker in
                blocker.isUnreadable
                    ? "\(blocker.extensionBundleID)：读不到能力声明（保守按不兼容处理）"
                    : "\(blocker.extensionBundleID)：需要 \(blocker.entitlements.joined(separator: "、"))"
            }.joined(separator: "；")
            await diagnostic(
                "签名：共享主描述文件不适用于以下扩展 —— \(details)。"
                    + "只为这些扩展申请独立 App ID 与描述文件，其余扩展继续共享主描述文件"
            )
        }

        // ⚠️ **Phase 1 的入口也要先留痕**（2026-09-18 真机）。
        // 下面那条完整的「名额」诊断要读 `existing`（账号已有列表），所以必须排在 `fetchAppIDs`
        // 之后 —— 而 `fetchAppIDs` 是 Phase 1 的**第一个**请求，它一旦被限流（1100），整轮直接抛出、
        // **那条诊断永远不会写**。真机后果：抖音两次尝试的日志里都**没有**名额诊断，
        // 反而看不出「它根本没走到建号这一步」。
        // ⇒ 先用一条不依赖 `existing` 的日志把入口钉住（只需要 N，不需要发请求）。
        let portalMappings = resolvedExtensionProfileStrategy.portalMappings(
            from: mappings,
            originalMainBundleID: originalMainBundleID,
            independentBundleIdentifiers: independentExtensionBundleIdentifiers
        )
        guard portalMappings[originalMainBundleID] == mappedMainBundleID else {
            throw Self.failure(
                title: "主应用标识无效",
                reason: "签名工作区缺少主应用的 Bundle ID 映射，无法申请新的描述文件。",
                recovery: "重新导入 IPA 后重试",
                code: "SEAL-PROFILE-319"
            )
        }
        let extensionAppIDCount = portalMappings.values.filter { $0 != mappedMainBundleID }.count
        let profileStrategyDescription = resolvedExtensionProfileStrategy == .sharedMainProfile
            ? "共享主描述文件"
            : resolvedExtensionProfileStrategy == .independentProfiles
                ? "所有扩展独立描述文件"
                : "兼容扩展共享、个别扩展独立描述文件"
        await diagnostic(
            "App ID 阶段开始：\(profileStrategyDescription)，"
                + "本次需 \(portalMappings.count) 个 App ID（主 App 1 + 扩展 \(extensionAppIDCount)），准备读取账号已有列表"
        )
        // ⚠️ 「读取 App ID 列表」的退避重试已下沉到 `fetchAppIDs` 内部（withSessionRecovery + 超时重试）。
        // 它是 Phase 1 的第一个请求，撞上短时限流（1100）若直接失败，失败点会排在名额诊断之前
        // ⇒ 日志里连「它走到哪一步」都看不出来。
        let appIDInventory = try await fetchAppIDInventory(team: team, session: session)
        var existing = appIDInventory.appIDs

        // 无条件写一条「App ID 名额」诊断（2026-09-17）。用户报「只有抖音签不上、重新加 ID 也不行」时，
        // 这条日志用来**排除假设**：`需新注册 K` 为 0 ⇒ 本次一个 App ID 都不用新建
        // ⇒ 不可能是「建号突发被限流」。
        // ⚠️ **不能用「账号存活 App ID 数」去算剩余名额** —— 上限是「7 天内注册数的滑动窗口」，
        // 不是「存活数 ≤ 10」。判据是失败时的**日志码**：SEAL-APPID-304 = 名额满 / SEAL-AUTH-107 = 限流。
        let reusableAppIDCount = portalMappings.values.filter { mapped in
            existing.contains {
                ApplePortalAppIDResolver.matches(
                    existingBundleIdentifier: $0.bundleIdentifier,
                    requestedBundleIdentifier: mapped
                )
            }
        }.count
        let newRegistrationCount = portalMappings.count - reusableAppIDCount
        let appleAvailableQuantity = appIDInventory.availableQuantity
        await diagnostic(
            "App ID 名额：本次需 \(portalMappings.count) 个（主 App 1 + 扩展 \(extensionAppIDCount)），"
                + "账号上已有 \(existing.count) 个、其中可复用 \(reusableAppIDCount) 个，"
                + "需新注册 \(newRegistrationCount) 个；Apple 返回可新注册 \(appleAvailableQuantity.map { String($0) } ?? "未提供") 个"
        )
        if ApplePortalAppIDQuotaPolicy.shouldStopBeforeRegistration(
            required: newRegistrationCount,
            available: appleAvailableQuantity
        ) {
            throw Self.failure(
                title: "Apple 暂时拒绝新建 App ID",
                reason: "Apple 当前仅允许新建 \(appleAvailableQuantity ?? 0) 个 App ID，但本次签名还需要 \(newRegistrationCount) 个。",
                recovery: "等待 Apple 恢复可用名额后再试，或签名已注册的应用。",
                code: "SEAL-APPID-304"
            )
        }
        // ⚠️ **取证：`fetchAppIDs` 到底会不会回填 `features`**（2026-09-18）。
        //
        // 为什么值得单独埋一条：一次抖音签名要发 32–41 次 Apple 请求，其中**一半**是 Phase 1 的
        // `updateFeatures`（每个 bundle ID 一次）。如果 App ID 已存在、且远端 features 与本次
        // 要设置的一致，这次请求就是**冗余**的 —— 而**减少请求量**正是「扩展多的 App 签不上」
        // （Apple 限流）最直接的解法。
        //
        // 但**绝不能盲改**：`ALTAppID.features` 在本仓代码里**只被写入、从未被读取**，
        // 无法证明 `fetchAppIDs` 会把它填上。若它恒为空，靠它跳过会**静默丢掉 entitlements**
        // （比现状更糟）⇒ 先取证，拿到真机日志确认后再决定要不要做这个优化。
        // 这条诊断要**直接回答「能省多少次请求」**，而不只是「features 是不是空的」——
        // 因为「跳过冗余 updateFeatures」正是砍掉一半 Apple 请求的关键，而它的前置条件
        // 是「远端 features 与本次要设置的**完全一致**」（不一致时跳过会静默丢能力）。
        // ⚠️ **查 `applications` 必须用 mapped ID**（2026-09-18 真机日志实锤修复）。
        // 字典是从 `prepared.appURL`（SigningWorkspace 已把 Info.plist 的
        // CFBundleIdentifier 改写成 mapped ID）解析出来的 ⇒ 键是 **mapped**；
        // 而这里的历史写法用 **original** ID 去查 ⇒ 永远落空 ⇒
        // ① `requestedEntitlements` 恒空（签出的包不带任何能力）；
        // ② features 诊断恒报「本次 []」（远端 ["TEAM000011"] vs 本次 [] 就是它）；
        // ③ 「跳过冗余 updateFeatures」优化永远不可能命中。
        func desiredFeatureKeys(mapped: String) -> Set<String> {
            guard let application = applications[mapped],
                  let cachedEntitlements = cachedEntitlementsByBundleID[mapped] else { return [] }
            return Set(
                filteredAppIDEntitlements(
                    from: application,
                    team: team,
                    cachedEntitlements: cachedEntitlements
                )
                    .keys
                    .compactMap { ALTFeature(entitlement: $0) }
                    .map { String(describing: $0) }
            )
        }
        var desiredKeysByMapped: [String: Set<String>] = [:]
        for (_, mapped) in portalMappings {
            desiredKeysByMapped[mapped] = desiredFeatureKeys(mapped: mapped)
        }
        // ⚠️ **值类型也必须报出来**（2026-09-18）—— 判据「键集相等 ⇒ 值也相等」
        // **只在所有值都是布尔开关时成立**。若某个能力的值是列表
        // （App Group / Associated Domains 之类），键集相等**不代表**值相等，
        // 跳过会**静默丢掉那个能力** ⇒ 那时这条优化就**不能做**。
        // 只报**类型名**（`Bool` / `Array<String>`…），不报值 —— 类型名不含任何凭据。
        func desiredFeatureTypeSummary(mapped: String) -> String? {
            guard let application = applications[mapped],
                  let cachedEntitlements = cachedEntitlementsByBundleID[mapped] else { return nil }
            var pairs: [(String, String)] = []
            for (entitlement, value) in filteredAppIDEntitlements(
                from: application,
                team: team,
                cachedEntitlements: cachedEntitlements
            ) {
                guard let feature = ALTFeature(entitlement: entitlement) else { continue }
                pairs.append((String(describing: feature), String(describing: type(of: value))))
            }
            guard pairs.isEmpty == false else { return nil }
            return pairs.sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        }
        // Keep the non-Sendable application objects on this actor (Swift 6.4).
        var typeSample: String?
        for mapped in portalMappings.values {
            if let summary = desiredFeatureTypeSummary(mapped: mapped) {
                typeSample = summary
                break
            }
        }
        var observedWithFeatures = 0
        var skipCandidates = 0
        var firstMismatch: String?
        for (_, mapped) in portalMappings {
            guard let matched = existing.first(where: {
                ApplePortalAppIDResolver.matches(
                    existingBundleIdentifier: $0.bundleIdentifier,
                    requestedBundleIdentifier: mapped
                )
            }) else { continue }
            let remoteKeys = Set(matched.features.keys.map { String(describing: $0) })
            guard remoteKeys.isEmpty == false else { continue }
            observedWithFeatures += 1
            let desired = desiredKeysByMapped[mapped] ?? []
            if remoteKeys == desired {
                skipCandidates += 1
            } else if firstMismatch == nil {
                firstMismatch = "\(mapped)：远端 \(remoteKeys.sorted()) vs 本次 \(desired.sorted())"
            }
        }
        await diagnostic(
            "App ID features 诊断：账号已有 \(existing.count) 个 App ID，"
                + "其中 \(observedWithFeatures) 个带回非空 features；"
                + "与本次要设置**完全一致**的有 \(skipCandidates) 个"
                + "（一致的那些理论上可跳过 updateFeatures ⇒ 能省 \(skipCandidates) 次请求）"
                + (firstMismatch.map { "；首个不一致样例 \($0)" } ?? "")
                + (typeSample.map { "；本次要设置的能力与值类型 \($0)" } ?? "")
        )

        // 不做「existing.count >= 10 就硬拦」的本地预检（原 SEAL-APPID-305）：
        // Apple 的真实上限是「7 天内最多注册 10 个 App ID」（滑动窗口），不是「当前存活 App ID ≤ 10」。
        // 7 天窗口滚动后，老 App ID 仍在存活列表、却已不算进当周窗口，账号可合法攒到 >10 个，
        // Apple 也照常放行注册——用 existing.count 一刀切会误拦。改为交给 Apple 裁决：真超限时
        // addAppID 返回 1009/3013，由 appIDFailure/isAppIDRegistrationLimit 兜底归类成 SEAL-APPID-304。
        // 主 App / 扩展若确实无法新建，Phase 1 会抛错或自动跳过签不了的扩展，语意不变。

        var preparedAppIDs: [(original: String, mapped: String, appID: ALTAppID)] = []
        var requestedEntitlements: [String: [String: ProvisioningEntitlementValue]] = [:]
        var droppedExtensionBundleIdentifiers: [String] = []

        // 共享模式虽然不为扩展请求 App ID/profile，仍必须提前保留每个扩展的真实权限请求，
        // 供签后同一份主 profile 做逐 bundle 校验；不能把缺权限伪装成“签名成功”。
        for mappedBundleID in mappings.values {
            guard let application = applications[mappedBundleID] else { continue }
            let entitlementSource = filteredAppIDEntitlements(
                from: application,
                team: team,
                cachedEntitlements: try cachedEntitlementsByBundleID[mappedBundleID] ?? application.readEntitlements()
            )
            var entitlementValues: [String: ProvisioningEntitlementValue] = [:]
            for (entitlement, value) in entitlementSource {
                guard let converted = ProvisioningEntitlementValue.make(from: value) else {
                    throw Self.failure(
                        title: "应用权限无法解析",
                        reason: "\(mappedBundleID) 的权限 \(entitlement.rawValue) 包含无法校验的值类型。",
                        recovery: "检查 IPA 权限后重试",
                        code: "SEAL-ENTITLEMENT-403"
                    )
                }
                entitlementValues[entitlement.rawValue] = converted
            }
            requestedEntitlements[mappedBundleID] = entitlementValues
        }

        // Phase 1: only read/create/update App IDs. No provisioning profile is fetched here.
        // 主 App 优先（见 `ApplePortalAppIDResolver.preparationOrder`）；任何目标失败都
        // 保留完整 IPA 并停止，不能删除扩展继续。
        for (originalBundleID, mappedBundleID) in ApplePortalAppIDResolver.preparationOrder(
            mappings: portalMappings,
            mappedMainBundleID: mappedMainBundleID
        ) {
            do {
                try Task.checkCancellation()

                var appID: ALTAppID
                if let found = existing.first(where: {
                    ApplePortalAppIDResolver.matches(
                        existingBundleIdentifier: $0.bundleIdentifier,
                        requestedBundleIdentifier: mappedBundleID
                    )
                }) {
                    appID = found
                } else {
                    do {
                        // 多扩展 App（如抖音）在 App ID 阶段密集建号，Apple 会掐断会话返回 1100。
                        // 退避重试后仍失败才向上抛，避免把限流误报成「登录过期」让用户白跑一趟重新验证。
                        let createdBox: LegacyBox<ALTAppID> =
                            try await withSessionRecovery("创建 App ID \(mappedBundleID)") {
                            try await withAppleTimeout {
                                try await withCheckedThrowingContinuation { continuation in
                                let callback = ContinuationBox(continuation)
                                    // App ID 名称必须是 ASCII，Apple 不允许中文等非 ASCII 字符（错误码 3009）
                                    // 官方 AltStore 用 Bundle ID 作为 App ID 名称，保证 ASCII 且唯一
                                    let appIDName = String(mappedBundleID.prefix(50))
                                    ALTAppleAPI.shared.addAppID(
                                        withName: appIDName,
                                        bundleIdentifier: mappedBundleID,
                                        team: team,
                                        session: session
                                    ) { created, error in
                                        Self.resume(callback, value: created, error: error)
                                    }
                                }
                            }
                        }
                        appID = createdBox.value
                        // 批量缓存失效：新建的 App ID 已落地，同一批量里后一个 App
                        // 不能拿着缺它的旧列表去匹配（见文件头 MARK 注释）。
                        invalidateAppIDsCache(forTeamIdentifier: team.identifier)
                    } catch ALTAppleAPIError.bundleIdentifierUnavailable {
                        // 🔴 恢复性重拉必须 bypass 缓存：Apple 刚说这个 bundle ID 已被占用，
                        // 说明远端有、而 `existing`（可能来自缓存）里没有 —— 此时读缓存
                        // 只会把旧列表再还回来，恢复路径直接失效。
                        let refreshed = try await fetchAppIDs(team: team, session: session, bypassCache: true)
                        guard let found = refreshed.first(where: {
                            ApplePortalAppIDResolver.matches(
                                existingBundleIdentifier: $0.bundleIdentifier,
                                requestedBundleIdentifier: mappedBundleID
                            )
                        }) else {
                            throw ALTAppleAPIError(.bundleIdentifierUnavailable)
                        }
                        appID = found
                    }
                    existing.append(appID)
                }

                // ⚠️ 同上：`applications` 的键是 **mapped** ID（workspace 已改写 Info.plist），
                // 历史 bug 用 original ID 查 ⇒ 恒 nil ⇒ 整段 entitlements 处理被跳过、
                // 签出的包不带任何能力（App Group、关联域名等全部丢失）。
                guard let application = applications[mappedBundleID],
                      let cachedEntitlements = cachedEntitlementsByBundleID[mappedBundleID] else {
                    throw Self.failure(
                        title: "无法读取应用权限",
                        reason: "无法读取签名目标 \(mappedBundleID) 的完整权限声明；Seal 已停止签名。",
                        recovery: "重新获取 IPA 后重试",
                        code: "SEAL-ENTITLEMENT-404"
                    )
                }
                do {
                    // ⚠️ **`updateFeatures` 也必须过退避重试**（2026-09-17 补）。
                    //
                    // 它是 Phase 1 里每个 bundle ID 的**第二次**门户写入（第一次是 addAppID），
                    // 所以抖音这种 9 扩展 App 一次签名要连发 **9 次** —— 与 addAppID 同等密集，
                    // 却一直没有退避重试。漏掉它有两种后果，而且**都不报错**：
                    // ① 主 App 的 updateFeatures 撞上 1100 ⇒ 落到下面那句
                    //    `guard mappedBundleID != mappedMainBundleID else { throw error }`
                    //    ⇒ **整个签名失败**，用户看到的只是「Apple ID 失效」；
                    // ② 扩展的 updateFeatures 撞上 1100 ⇒ 走降级分支把 entitlements **清空**继续签
                    //    ⇒ 签名「成功」，但扩展在真机上缺权限（静默降级比失败更难查）。
                    // 退避重试把这两种「把限流当成事实」的结局变回「等一会儿就好了」。
                    appID = try await withSessionRecovery("更新应用能力 \(mappedBundleID)") {
                        try await updateFeatures(
                            appID: appID,
                            application: application,
                            cachedEntitlements: cachedEntitlements,
                            team: team,
                            session: session
                        )
                    }
                    // Optional requests never alter the mandatory profile-validation set.
                    let optional = SigningCompatibility.requestedFeatures(
                        Dictionary(uniqueKeysWithValues: cachedEntitlements.compactMap { entry -> (String, ProvisioningEntitlementValue)? in
                            guard SigningCompatibility.optionalFeatures[entry.key.rawValue] != nil,
                                  let value = ProvisioningEntitlementValue.make(from: entry.value) else { return nil }
                            return (entry.key.rawValue, value)
                        }),
                        paid: requestOptionalFeatures && (team.type == .individual || team.type == .organization),
                        advertised: appID.advertisedFeatures,
                        enabled: Set(appID.features.keys)
                    )
                    for feature in optional {
                        guard let change = appID.copy() as? ALTAppID else { continue }
                        change.features = [feature: "true"]
                        do {
                            appID = try await submitUpdatedAppID(change, team: team, session: session)
                        } catch {
                            guard Self.isInvalidAppIDParameterError(error) else { throw error }
                            await diagnostic("签名：门户未接受可选能力 \(feature)，将依据实际描述文件授权处理。")
                        }
                    }
                    // 免费账号与付费账号同样分配 App Group（对齐 SideStore 上游：`Feature.freeFeatures`
                    // 含 `.appGroups`，`updateAppGroups` 对免费账号无条件执行）。
                    try await withSessionRecovery("分配 App Group \(mappedBundleID)") {
                        try await assignAppGroups(
                            appID: appID,
                            application: application,
                            cachedEntitlements: cachedEntitlements,
                            team: team,
                            session: session
                        )
                    }
                } catch {
                    // 完整 IPA 的任一扩展无法完成 App ID / capability / App Group
                    // 准备时，不能把它清空后继续产出一个表面成功的包。
                    throw ApplePortalSigningFailure.make(stage: .appID, error: error)
                }
                preparedAppIDs.append((originalBundleID, mappedBundleID, appID))
                // 真实信号：Bundle ID 是按个数推进的（抖音 = 主 App + 8 扩展 = 9 个）。
                // 用**已就绪的个数**而不是循环下标 —— 丢扩展的分支会少产出，
                // 分母取 `mappings.count` 时进度只会「走得慢一点」，不会假装已完成。
                await onWorkUnits(SigningWorkUnits(
                    stage: .preparingAppID,
                    done: preparedAppIDs.count,
                    total: portalMappings.count
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // App ID 阶段必须原样保留所有扩展；删除扩展会制造一个能安装但功能
                // 残缺的 IPA，且后续 profile-only 续签无法把二进制扩展补回来。
                throw ApplePortalSigningFailure.make(stage: .appID, error: error)
            }
        }

        // Phase 2: App IDs are settled; now fetch/generate real provisioning profiles.
        await progress(.preparingProfiles)
        var profiles: [ALTProvisioningProfile] = []
        for preparedAppID in preparedAppIDs {
            do {
                try Task.checkCancellation()
                // 同上：9 个 bundle ID 连续申请描述文件同样会触发限流。
                let profile = try await fetchProvisioningProfile(
                    for: preparedAppID.appID,
                    team: team,
                    session: session,
                    renewalBaselines: renewal?.baselines(
                        for: preparedAppID.mapped, mainID: mappedMainBundleID,
                        targets: expectedBundleIdentifiers, independent: independentExtensionBundleIdentifiers
                    )
                )
                profiles.append(profile)
                // 真实信号：描述文件也是一份一份取的，分母是 Phase 1 已就绪的个数。
                await onWorkUnits(SigningWorkUnits(
                    stage: .preparingProfiles,
                    done: profiles.count,
                    total: preparedAppIDs.count
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as ImportFailure {
                throw failure
            } catch {
                // 描述文件缺失与主包同等严重：不删除扩展，直接保留准确失败。
                throw ApplePortalSigningFailure.make(stage: .provisioningProfile, error: error)
            }
        }

        return ProfilePreparation(
            profiles: profiles,
            requestedEntitlements: requestedEntitlements,
            extensionProfileStrategy: resolvedExtensionProfileStrategy,
            independentExtensionBundleIdentifiers: independentExtensionBundleIdentifiers,
            droppedExtensionBundleIdentifiers: Array(Set(droppedExtensionBundleIdentifiers)),
            automaticallyEnablesMainMemoryLimit: automaticallyEnablesMainMemoryLimit
        )
    }

    /// 从应用记录重建 profile-only 续签所需的目标清单（免解压）。
    ///
    /// 返回 `nil` 表示记录缺任一目标的实授 entitlements（旧记录，`entitlements == 空字典`），
    /// 调用方应回落「解压 IPA 重建」的慢路径。目标顺序：主 App 在前、扩展随后（与安装记录一致）。
    private static func reconstructProfileOnlyRenewalTargets(
        app: AppRecord,
        targetBundleIdentifier: String,
        installedTargetBundleIdentifiers: [String]
    ) -> [ProfileOnlyRenewalTarget]? {
        let installedTargets = installedTargetBundleIdentifiers
        guard Set(installedTargets).count == installedTargets.count else { return nil }
        var targets: [ProfileOnlyRenewalTarget] = []
        targets.reserveCapacity(installedTargets.count)
        for bundleIdentifier in installedTargets {
            guard let record = app.signingTargets.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
            }), record.entitlements.isEmpty == false else {
                return nil
            }
            targets.append(ProfileOnlyRenewalTarget(
                mappedBundleIdentifier: bundleIdentifier,
                entitlements: record.signedPermissions ?? record.entitlements
            ))
        }
        return targets
    }

    /// 续签先读取新描述文件；缺少现有签名所需的应用组时恢复当前团队的绑定。
    /// 缺少 App ID 时由调用方回落到 IPA 能力解析与标准 App ID 准备流程。
    private func renewalProvisioningProfiles(
        targets: [ProfileOnlyRenewalTarget],
        renewal: RenewalHistory,
        mappedMainBundleID: String,
        team: ALTTeam,
        session: ALTAppleAPISession,
        appGroupRepair: (certificateSerial: String, deviceIdentifier: String, requestedAfter: Date),
        progress: @escaping @Sendable (SigningStage) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void
    ) async throws -> ProfilePreparation {
        guard targets.contains(where: {
            $0.mappedBundleIdentifier.caseInsensitiveCompare(mappedMainBundleID) == .orderedSame
        }) else {
            throw Self.failure(
                title: "主应用标识无效",
                reason: "应用记录缺少主应用的续签目标，无法申请新的描述文件。",
                recovery: "重新导入 IPA 后重试",
                code: "SEAL-PROFILE-319"
            )
        }
        var entitlementsByBundleIdentifier: [String: Set<String>] = [:]
        var entitlementValuesByBundleIdentifier: [String: [String: ProvisioningEntitlementValue]] = [:]
        for target in targets {
            let topologyKeys = AppExtensionProfileStrategy.profileTopologyEntitlements(
                from: Set(target.entitlements.keys)
            )
            entitlementsByBundleIdentifier[target.mappedBundleIdentifier] = topologyKeys
            entitlementValuesByBundleIdentifier[target.mappedBundleIdentifier] =
                target.entitlements.filter { topologyKeys.contains($0.key) }
        }

        let expectedBundleIdentifiers = targets.map(\.mappedBundleIdentifier)
        let independentExtensionBundleIdentifiers =
            AppExtensionProfileStrategy.independentBundleIdentifiers(
                mainBundleID: mappedMainBundleID,
                entitlementsByBundleID: entitlementsByBundleIdentifier,
                entitlementValuesByBundleID: entitlementValuesByBundleIdentifier,
                expectedBundleIdentifiers: expectedBundleIdentifiers
            )
        let extensionProfileStrategy = AppExtensionProfileStrategy.resolvedStrategy(
            mainBundleID: mappedMainBundleID,
            expectedBundleIdentifiers: expectedBundleIdentifiers,
            independentBundleIdentifiers: independentExtensionBundleIdentifiers
        )
        let portalTargets = targets.filter {
            $0.mappedBundleIdentifier == mappedMainBundleID
                || independentExtensionBundleIdentifiers.contains($0.mappedBundleIdentifier)
        }.sorted {
            if $0.mappedBundleIdentifier == mappedMainBundleID { return true }
            if $1.mappedBundleIdentifier == mappedMainBundleID { return false }
            return $0.mappedBundleIdentifier < $1.mappedBundleIdentifier
        }

        func matchingAppID(_ target: ProfileOnlyRenewalTarget, in inventory: [ALTAppID]) -> ALTAppID? {
            inventory.first {
                ApplePortalAppIDResolver.matches(
                    existingBundleIdentifier: $0.bundleIdentifier,
                    requestedBundleIdentifier: target.mappedBundleIdentifier
                )
            }
        }

        var existing = try await fetchAppIDs(team: team, session: session)
        if portalTargets.contains(where: { matchingAppID($0, in: existing) == nil }) {
            existing = try await fetchAppIDs(team: team, session: session, bypassCache: true)
        }
        var preparedAppIDs: [(mapped: String, appID: ALTAppID)] = []
        for target in portalTargets {
            try Task.checkCancellation()
            guard let appID = matchingAppID(target, in: existing) else {
                throw ApplePortalSigningFailure.profileOnlyAppIDMissing()
            }
            preparedAppIDs.append((target.mappedBundleIdentifier, appID))
        }

        await progress(.preparingProfiles)
        var profiles: [ALTProvisioningProfile] = []
        for prepared in preparedAppIDs {
            try Task.checkCancellation()
            let baselines = renewal.baselines(
                for: prepared.mapped, mainID: mappedMainBundleID,
                targets: expectedBundleIdentifiers, independent: independentExtensionBundleIdentifiers
            )
            let profile = try await fetchProvisioningProfile(
                for: prepared.appID,
                team: team,
                session: session,
                renewalBaselines: baselines
            )
            if let target = targets.first(where: { $0.mappedBundleIdentifier == prepared.mapped }) {
                profiles.append(try await restoreRenewalAppGroupsIfNeeded(
                    profile: profile, appID: prepared.appID, target: target,
                    team: team, session: session, certificateSerial: appGroupRepair.certificateSerial,
                    deviceIdentifier: appGroupRepair.deviceIdentifier, requestedAfter: appGroupRepair.requestedAfter,
                    renewalBaselines: baselines
                ))
            } else {
                profiles.append(profile)
            }
            await onWorkUnits(SigningWorkUnits(
                stage: .preparingProfiles,
                done: profiles.count,
                total: preparedAppIDs.count
            ))
        }

        // 请求集 = 旧描述文件实授的 entitlements（键：实际目标 Bundle ID）。
        // 验证侧（`validateEntitlements`）据此对新描述文件逐键对账；共享模式下扩展嵌入主描述文件、
        // 但验证只遍历 `profiles`（共享模式只有主 App 一份），所以键集以门户返回为准即可。
        var requestedEntitlements: [String: [String: ProvisioningEntitlementValue]] = [:]
        for target in targets {
            requestedEntitlements[target.mappedBundleIdentifier] = target.entitlements
        }

        return ProfilePreparation(
            profiles: profiles,
            requestedEntitlements: requestedEntitlements,
            extensionProfileStrategy: extensionProfileStrategy,
            independentExtensionBundleIdentifiers: independentExtensionBundleIdentifiers,
            droppedExtensionBundleIdentifiers: [],
            automaticallyEnablesMainMemoryLimit: false
        )
    }

    private func restoreRenewalAppGroupsIfNeeded(
        profile: ALTProvisioningProfile,
        appID: ALTAppID,
        target: ProfileOnlyRenewalTarget,
        team: ALTTeam,
        session: ALTAppleAPISession,
        certificateSerial: String,
        deviceIdentifier: String,
        requestedAfter: Date,
        renewalBaselines: [PreviousProfile],
        allowRecordRefresh: Bool = true
    ) async throws -> ALTProvisioningProfile {
        let key = ALTEntitlement.appGroups.rawValue
        guard case .array(let values)? = target.entitlements[key], !values.isEmpty else { return profile }
        let identifiers = values.compactMap { value -> String? in
            guard case .string(let identifier) = value, !identifier.isEmpty else { return nil }
            return identifier
        }
        guard identifiers.count == values.count else { return profile }

        let binding = try ProvisioningProfileReader().binding(from: profile.data).validated(
            expectedTeamID: team.identifier,
            expectedBundleID: target.mappedBundleIdentifier,
            expectedCertificateSerialNumber: certificateSerial,
            expectedDeviceIdentifier: deviceIdentifier,
            requestedAfter: requestedAfter
        )
        if binding.entitlements[key]?.permits(.array(values)) == true { return profile }
        let currentGroups: [String]
        switch binding.entitlements[key] {
        case nil:
            currentGroups = []
        case .array(let existing)?:
            currentGroups = existing.compactMap {
                guard case .string(let identifier) = $0, !identifier.isEmpty else { return nil }
                return identifier
            }
            guard currentGroups.count == existing.count else { return profile }
        default:
            return profile
        }
        try ProvisioningProfileBinding.validateEntitlements(
            requested: target.entitlements.filter { $0.key != key },
            profile: binding.entitlements,
            bundleIdentifier: binding.bundleIdentifier
        )

        let inventory = try await fetchAppIDs(team: team, session: session, bypassCache: true)
        let matches = inventory.filter {
            $0.bundleIdentifier.caseInsensitiveCompare(target.mappedBundleIdentifier) == .orderedSame
        }
        guard matches.count == 1, let current = matches.first else { return profile }
        if current.identifier != appID.identifier {
            guard allowRecordRefresh else { return profile }
            // The cached App ID was replaced. Verify the current record's profile before attempting a write.
            let freshProfile = try await fetchProvisioningProfile(
                for: current, team: team, session: session, renewalBaselines: renewalBaselines
            )
            return try await restoreRenewalAppGroupsIfNeeded(
                profile: freshProfile, appID: current, target: target, team: team, session: session,
                certificateSerial: certificateSerial, deviceIdentifier: deviceIdentifier,
                requestedAfter: requestedAfter, renewalBaselines: renewalBaselines, allowRecordRefresh: false
            )
        }
        let available = try await fetchAppGroups(team: team, session: session)
        let expected = AppGroupOrderingPolicy.canonicalize(currentGroups + identifiers)
        let groups = expected.compactMap { id in available.first { $0.groupIdentifier == id } }
        guard groups.count == expected.count else { return profile }
        try Task.checkCancellation()
        defer { invalidateAppIDsCache(forTeamIdentifier: team.identifier) }
        if current.features[.appGroups].map(Self.featureValueText) != "true" {
            guard let updated = current.copy() as? ALTAppID else { return profile }
            updated.features = current.features
            updated.features[.appGroups] = "true"
            let result = try await submitUpdatedAppID(updated, team: team, session: session)
            guard result.identifier == current.identifier else { return profile }
        }
        try Task.checkCancellation()
        try await submitAppGroupAssignment(groups, appID: current, team: team, session: session)
        await diagnostic("快续签：已恢复当前团队的 \(expected.count) 个应用组绑定，重新申请描述文件")
        return try await fetchProvisioningProfile(
            for: current, team: team, session: session, renewalBaselines: renewalBaselines
        )
    }

    /// - Parameter bypassCache: `bundleIdentifierUnavailable` 的恢复性重拉传 `true` ——
    ///   它就是要「再看一眼」远端到底有没有这个 App ID，不能拿缓存糊弄。
    ///   其余调用点一律走批量缓存（见文件头 MARK 注释）。
    private func fetchAppIDs(
        team: ALTTeam,
        session: ALTAppleAPISession,
        bypassCache: Bool = false
    ) async throws -> [ALTAppID] {
        try await fetchAppIDInventory(team: team, session: session, bypassCache: bypassCache).appIDs
    }

    private func fetchAppIDInventory(
        team: ALTTeam,
        session: ALTAppleAPISession,
        bypassCache: Bool = false
    ) async throws -> ALTAppIDInventory {
        if bypassCache == false,
           let cached = cachedAppIDsByTeamIdentifier[team.identifier],
           Self.isPortalReadCacheFresh(fetchedAt: cached.fetchedAt) {
            return cached.inventory
        }

        let currentGeneration = appIDInventoryGenerationByTeamIdentifier[team.identifier, default: 0]
        if let active = appIDInventoryFlightsByTeamIdentifier[team.identifier],
           active.generation == currentGeneration,
           bypassCache == false || active.bypassCache {
            return try await awaitAppIDInventoryFlight(active)
        }

        if bypassCache {
            // 强制刷新不能加入普通冷缓存请求；失效旧代，确保旧响应不会回填缓存。
            invalidateAppIDsCache(forTeamIdentifier: team.identifier)
        }

        let generation = appIDInventoryGenerationByTeamIdentifier[team.identifier, default: 0]
        let flightID = UUID()
        let task = Task {
            try await self.runAppIDInventoryFlight(
                id: flightID,
                generation: generation,
                team: team,
                session: session
            )
        }
        let flight = AppIDInventoryFlight(
            id: flightID,
            generation: generation,
            bypassCache: bypassCache,
            task: task
        )
        appIDInventoryFlightsByTeamIdentifier[team.identifier] = flight
        return try await awaitAppIDInventoryFlight(flight)
    }

    private func awaitAppIDInventoryFlight(_ flight: AppIDInventoryFlight) async throws -> ALTAppIDInventory {
        // 每个等待者可立即响应取消；只读共享请求继续完成，并由 flight 自己更新缓存。
        // 5 分钟兜底仅用于解除挂死等待；足以覆盖 6 次 20 秒读请求、既有退避及门户节流。
        // 普通取消会立即返回，底层只读共享请求仍可完成并更新缓存。
        let box = try await HardTimeout.run(seconds: 300, cancelsWorkOnTimeout: false) {
            try await flight.task.value
        }
        try Task.checkCancellation()
        return box.value
    }

    private func runAppIDInventoryFlight(
        id: UUID,
        generation: UInt64,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> LegacyBox<ALTAppIDInventory> {
        do {
            // ⚠️ 读操作（R33）：限流时 Apple 响应会变慢，超时重试最坏只多花时间（幂等），故开超时重试。
            let box: LegacyBox<ALTAppIDInventory> = try await withSessionRecovery(
                "读取 App ID 列表",
                retriesOnTimeout: true
            ) {
                try await withAppleTimeout {
                    try await withCheckedThrowingContinuation { continuation in
                        let callback = ContinuationBox(continuation)
                        ALTAppleAPI.shared.fetchAppIDInventory(for: team, session: session) { inventory, error in
                            Self.resume(callback, value: inventory, error: error)
                        }
                    }
                }
            }
            if appIDInventoryFlightsByTeamIdentifier[team.identifier]?.id == id,
               appIDInventoryGenerationByTeamIdentifier[team.identifier, default: 0] == generation {
                cachedAppIDsByTeamIdentifier[team.identifier] = (box.value, Date())
                appIDInventoryFlightsByTeamIdentifier.removeValue(forKey: team.identifier)
            }
            return box
        } catch {
            if appIDInventoryFlightsByTeamIdentifier[team.identifier]?.id == id {
                appIDInventoryFlightsByTeamIdentifier.removeValue(forKey: team.identifier)
            }
            throw error
        }
    }

    private func fetchProvisioningProfile(
        for appID: ALTAppID,
        team: ALTTeam,
        session: ALTAppleAPISession,
        renewalBaselines: [PreviousProfile]? = nil
    ) async throws -> ALTProvisioningProfile {
        // Each signing operation requests its own profile. Retry a confirmed stale
        // response once, but never remove a profile while preparing its replacement.
        return try await withSessionRecovery("申请描述文件 \(appID.bundleIdentifier)") {
            try await requestProvisioningProfile(
                appID: appID,
                team: team,
                session: session,
                renewalBaselines: renewalBaselines
            )
        }
    }

    private func requestProvisioningProfile(
        appID: ALTAppID,
        team: ALTTeam,
        session: ALTAppleAPISession,
        renewalBaselines: [PreviousProfile]?
    ) async throws -> ALTProvisioningProfile {
        let requestStartedAt = Date()
        let firstBox: LegacyBox<ALTProvisioningProfile> = try await withAppleTimeout(30) {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchProvisioningProfile(
                    for: appID,
                    deviceType: .iphone,
                    team: team,
                    session: session
                ) { profile, error in
                    Self.resume(callback, value: profile, error: error)
                }
            }
        }
        // Verify Apple's response before considering any retry. Removing a portal
        // profile during replacement can invalidate an installation still using it.
        let candidate = firstBox.value

        do {
            try validateFreshProfile(
                candidate,
                requestStartedAt: requestStartedAt, renewalBaselines: renewalBaselines
            )
            return candidate
        } catch let failure as ImportFailure where ProvisioningProfileBinding.canReapply(after: failure) {
            await diagnostic("描述文件未通过核验（\(failure.code)），重新申请一次", level: .warning)
            try Task.checkCancellation()
            if renewalBaselines != nil && failure.code == "SEAL-PROFILE-315a" {
                // Do not ask for a second issuance in the same CMS clock second.
                try await Task.sleep(for: .seconds(1))
            }
            let retryStartedAt = Date()
            let retryBox: LegacyBox<ALTProvisioningProfile> = try await withAppleTimeout(30) {
                try await withCheckedThrowingContinuation { continuation in
                    let callback = ContinuationBox(continuation)
                    ALTAppleAPI.shared.fetchProvisioningProfile(
                        for: appID,
                        deviceType: .iphone,
                        team: team,
                        session: session
                    ) { profile, error in
                        Self.resume(callback, value: profile, error: error)
                    }
                }
            }
            do {
                try validateFreshProfile(
                    retryBox.value,
                    requestStartedAt: retryStartedAt, renewalBaselines: renewalBaselines
                )
            } catch let second as ImportFailure where renewalBaselines != nil
                && ProvisioningProfileBinding.canReapply(after: second) {
                throw ProvisioningProfileBinding.exhaustedRenewalFailure(second)
            }
            return retryBox.value
        }
    }

    private func validateFreshProfile(
        _ profile: ALTProvisioningProfile,
        requestStartedAt: Date, renewalBaselines: [PreviousProfile]?
    ) throws {
        let receivedAt = Date()
        let binding = try ProvisioningProfileReader().binding(from: profile.data)
        if let renewalBaselines {
            try recentRenewalResponses.record(binding)
            try binding.validateRenewalResponse(
                requestStartedAt: requestStartedAt, portalDate: profile.portalResponseDate,
                previous: renewalBaselines, now: receivedAt
            )
        } else {
            try binding.validateFreshness(requestedAfter: ProvisioningProfileBinding.downloadBoundary(requestStartedAt))
        }
    }


    /// 只有 Apple 接受本次能力配置时才返回；能力更新失败会停止签名，不生成缺少权限的成功产物。
    private func updateFeatures(
        appID: ALTAppID,
        application: ALTApplication,
        cachedEntitlements: [ALTEntitlement: any Sendable],
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTAppID {
        let filteredEntitlements = filteredAppIDEntitlements(
            from: application,
            team: team,
            cachedEntitlements: cachedEntitlements
        )
        // 对齐 SideStore `updateFeatures`：updateAppId 只发 feature 开关（"true"/"false"），
        // 绝不把 entitlements 值（app-groups 数组、increased-memory-limit 等）一起打包进去。
        // AltSign 旧框架的 `update` 会额外把 `appID.entitlements` 塞进 `entitlements` 参数，
        // 免费账号被 Apple 3001 拒（provided parameters are invalid）即源于此；
        // App Group 的实际 group 分配走后面单独的 `assignAppGroups`（assign 端点）。
        var features: [ALTFeature: Any] = [:]
        for (entitlement, value) in filteredEntitlements {
            if let feature = ALTFeature(entitlement: entitlement) {
                features[feature] = Self.featureEnabled(value) ? "true" : "false"
            }
        }
        if let groups = filteredEntitlements[.appGroups] as? [String],
           groups.isEmpty == false {
            features[.appGroups] = "true"
        }

        let currentFeatureValues = Dictionary(
            uniqueKeysWithValues: appID.features.map { feature, value in
                (String(describing: feature), Self.featureValueText(value))
            }
        )
        let targetFeatureValues = Dictionary(
            uniqueKeysWithValues: features.map { feature, value in
                (String(describing: feature), Self.featureValueText(value))
            }
        )

        // If there is nothing Apple needs to toggle, keep the existing App ID as-is.
        // This avoids sending empty or signer-managed entitlement payloads that Apple
        // rejects as "provided parameters are invalid" for free accounts.
        guard ApplePortalAppIDFeatureUpdatePolicy.needsPortalUpdate(
            currentFeatureValues: currentFeatureValues,
            targetFeatureValues: targetFeatureValues
        ) else {
            await diagnostic("签名：\(appID.bundleIdentifier) 的 App ID 能力已满足本次请求，跳过重复更新")
            try await enableMemoryCapabilityIfRequested(appID: appID, cachedEntitlements: cachedEntitlements, team: team, session: session)
            return appID
        }

        guard let updated = appID.copy() as? ALTAppID else {
            throw Self.failure(
                title: "无法签名",
                reason: "应用能力更新失败：Apple 返回的 App ID 无法复制，未能写入新的应用能力（如 App Groups、推送等权限）。",
                recovery: "检查网络后重试；如持续失败请重新导入 IPA",
                code: "SEAL-PROFILE-304"
            )
        }
        updated.features = features
        // `updated.entitlements` 保持 `copy()` 后的空字典 —— 不再把 entitlements 值塞给 Apple，
        // 这正是免费账号 3001 的根因（见上方注释）。App Group 由 `APG3427HIY` 开关启用，
        // 具体 group 的绑定由 `assignAppGroups` 单独走 assign 端点完成。
        do {
            let result = try await submitUpdatedAppID(updated, team: team, session: session)
            try await enableMemoryCapabilityIfRequested(appID: result, cachedEntitlements: cachedEntitlements, team: team, session: session)
            return result
        } catch {
            guard Self.isInvalidAppIDParameterError(error), team.type == .free else {
                throw error
            }
            // ⚠️ **必须报出「被拒的是哪些能力」**（2026-09-24，构建 30 真机）。
            // 原先的降级诊断只说「这组能力」，拿到日志**无法归因** —— 而 3001
            // （`provided parameters are invalid`）至少有两种成因、后续动作完全不同：
            //   ① 免费账号根本不支持这条能力（那 Seal 就该在提交前就不发它）；
            //   ② 这组能力里有一条取值/组合非法（那要单独剔除那一条、保住其余）。
            // 构建 30 的实测：抖音与 LiveContainer 的**主 App**都被 3001 拒，
            // 抖音照样能签（扩展不依赖被拒的能力）、LiveContainer 却装不上 ⇒
            // 说明「被拒的具体是哪一条」才是关键，而当时日志里**一个字都没有** ✗。
            // ⚠️ 只报**能力名**（`rawValue`），不报值 —— 值里可能含 App Group 之类的标识。
            // ⚠️ 这条只说「拒了什么」；「影响了哪些 bundle」由调用点的诊断说，两条不重复。
            let rejectedEntitlementNames = filteredEntitlements.keys.map { $0.rawValue }.sorted()
            let names = rejectedEntitlementNames.isEmpty ? "（空能力集）" : rejectedEntitlementNames.joined(separator: "、")
            await diagnostic(
                "签名停止：Apple 拒绝 \(appID.bundleIdentifier) 的能力配置（3001）；"
                    + "没有清空权限后伪装成功。涉及能力：\(names)"
            )
            throw Self.failure(
                title: "Apple 拒绝应用能力",
                reason: "Apple 拒绝了 \(appID.bundleIdentifier) 的能力配置（3001）。Seal 没有移除这些权限继续签名。涉及能力：\(names)。\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                recovery: "检查 IPA 所需能力与 Apple ID 支持范围后重试",
                code: "SEAL-PROFILE-304"
            )
        }
    }

    private func enableMemoryCapabilityIfRequested(appID: ALTAppID, cachedEntitlements: [ALTEntitlement: any Sendable], team: ALTTeam, session: ALTAppleAPISession) async throws {
        if Self.featureEnabled(cachedEntitlements[ALTEntitlement(rawValue: MemoryLimitPreference.entitlement)] ?? false) {
            do {
                try await ALTAppleAPI.sharedAPI.enableIncreasedMemoryLimit(appID: appID, team: team, session: session)
            } catch {
                await diagnostic("内存能力申请失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
                throw Self.failure(title: "无法开启提高内存限制", reason: "Apple 未确认该应用的内存权限授权。\(error.localizedDescription)", recovery: "重试签名，或在签名选项中关闭提高内存限制后重试。", code: "SEAL-MEMORY-101")
            }
        }
    }

    private func filteredAppIDEntitlements(
        from application: ALTApplication,
        team: ALTTeam,
        cachedEntitlements: [ALTEntitlement: any Sendable]
    ) -> [ALTEntitlement: any Sendable] {
        let signerManagedEntitlements: Set<String> = [
            "application-identifier",
            "com.apple.developer.team-identifier",
            "keychain-access-groups",
            "get-task-allow"
        ]
        var filtered: [ALTEntitlement: any Sendable] = [:]
        // 权限已在门户资源申请前用 throwing reader 完整读取；不能在这里退回静默空字典。
        for (entitlement, value) in cachedEntitlements {
            if signerManagedEntitlements.contains(entitlement.rawValue) {
                continue
            }
            if team.type == .free,
               ALTFreeDeveloperCanUseEntitlement(entitlement) == false {
                continue
            }
            // Legacy features use updateAppId; increased-memory-limit uses the v1 capability API.
            // Both remain in the requested set so profile validation cannot silently drop permission.
            if entitlement.rawValue == MemoryLimitPreference.entitlement, !Self.featureEnabled(value) { continue }
            guard ALTFeature(entitlement: entitlement) != nil
                    || entitlement.rawValue == MemoryLimitPreference.entitlement else { continue }
            if entitlement == .appGroups, let groups = value as? [String] {
                guard groups.isEmpty == false else { continue }
                // 读取 IPA entitlement 后已按当前团队现有组或团队后缀映射；这里只统一顺序。
                filtered[entitlement] = AppGroupOrderingPolicy.canonicalize(groups)
            } else {
                filtered[entitlement] = value
            }
        }
        return filtered
    }

    private func submitUpdatedAppID(
        _ updated: ALTAppID,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTAppID {
        let box: LegacyBox<ALTAppID> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.update(
                    updated,
                    team: team,
                    session: session
                ) { appID, error in
                    Self.resume(callback, value: appID, error: error)
                }
            }
        }
        return box.value
    }

    private static func isInvalidAppIDParameterError(_ error: Error) -> Bool {
        let nsError = error as NSError
        let normalized = "\(nsError.domain) \(nsError.code) \(nsError.localizedDescription) \(String(describing: error))".lowercased()
        return nsError.code == 3001
            || normalized.contains("3001")
            || normalized.contains("provided parameters are invalid")
    }

    /// 对齐 SideStore `updateFeatures` 的 isEnabled 判据：数组看是否非空、布尔取值、其余默认开。
    private static func featureEnabled(_ value: any Sendable) -> Bool {
        if let bool = value as? Bool {
            return bool
        }
        if let array = value as? [Any] {
            return array.isEmpty == false
        }
        return true
    }

    private static func featureValueText(_ value: Any) -> String {
        if let bool = value as? Bool {
            return bool ? "true" : "false"
        }
        if let number = value as? NSNumber {
            return number.boolValue ? "true" : "false"
        }
        if let string = value as? String {
            return string.lowercased()
        }
        return String(describing: value).lowercased()
    }

    private func fetchAppGroups(
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> [ALTAppGroup] {
        let fetchedBox: LegacyBox<[ALTAppGroup]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation { continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchAppGroups(for: team, session: session) { groups, error in
                    Self.resume(callback, value: groups, error: error)
                }
            }
        }
        return fetchedBox.value
    }

    private func assignAppGroups(
        appID: ALTAppID,
        application: ALTApplication,
        cachedEntitlements: [ALTEntitlement: any Sendable],
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws {
        guard let appGroupsValue = cachedEntitlements[.appGroups] else { return }
        guard let mappedGroups = appGroupsValue as? [String] else {
            throw Self.failure(
                title: "应用组权限格式无效",
                reason: "无法读取 \(application.bundleIdentifier) 的 App Groups 声明，Seal 已停止签名。",
                recovery: "重新获取 IPA 后重试",
                code: "SEAL-ENTITLEMENT-403"
            )
        }
        guard mappedGroups.isEmpty == false else { return }
        var available = try await fetchAppGroups(team: team, session: session)
        // App Group 操作通过 actor 串行化；批量签名为串行循环，无并发创建风险
        // 2026-10-10：规范化后按默认字符串序排序，保证同一集合永远得到同一顺序。
        // 背景：原包 entitlement 里 app-groups 数组的顺序是任意的（不同构建可能不同，
        // 如 LiveContainer 主包与 LiveContainer2：两个组集合相同但顺序相反）；运行
        // 时取第 0 个当共享目录，顺序不同会导致两个 App 用不同的共享目录、互相看不见。
        // 注意用默认 `<`（区分大小写）：对本案即 [SideStore, AltStore]，主包第 0 个
        // 本来就是 SideStore，排序后不变，已转共享的数据不受影响。
        let identifiers = AppGroupOrderingPolicy.canonicalize(mappedGroups)
        var assigned: [ALTAppGroup] = []
        for identifier in identifiers {
            try Task.checkCancellation()
            if let existing = available.first(where: {
                $0.groupIdentifier == identifier
            }) {
                assigned.append(existing)
                continue
            }
            let suffix = identifier.split(separator: ".").last.map(String.init) ?? "Group"
            let createdBox: LegacyBox<ALTAppGroup> =
                try await withAppleTimeout {
                    try await withCheckedThrowingContinuation { continuation in
                    let callback = ContinuationBox(continuation)
                        ALTAppleAPI.shared.addAppGroup(
                            withName: "Seal Group \(suffix)",
                            groupIdentifier: identifier,
                            team: team,
                            session: session
                        ) { group, error in
                            Self.resume(callback, value: group, error: error)
                        }
                    }
                }
            available.append(createdBox.value)
            assigned.append(createdBox.value)
        }

        try await submitAppGroupAssignment(assigned, appID: appID, team: team, session: session)
        await diagnostic("App Group 授权完成：\(application.bundleIdentifier) 已分配 \(identifiers.count) 个 IPA 声明的应用组")
    }

    private func submitAppGroupAssignment(
        _ groupsToAssign: [ALTAppGroup],
        appID: ALTAppID,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws {
        try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.assign(
                    appID,
                    to: groupsToAssign,
                    team: team,
                    session: session
                ) { success, error in
                    if success {
                        callback.resume()
                    } else {
                        callback.resume(
                            throwing: error ?? URLError(.badServerResponse)
                        )
                    }
                }
            }
        }
    }

    private func validateEmbeddedProfiles(
        in workspace: PreparedSigningWorkspace,
        teamID: String,
        certificateSerialNumber: String,
        deviceIdentifier: String,
        previousTargets: [SigningTargetRecord],
        previousApp: AppRecord,
        requiresExpirationExtension: Bool,
        requestedEntitlements: [String: [String: ProvisioningEntitlementValue]],
        extensionProfileStrategy: AppExtensionProfileStrategy,
        independentExtensionBundleIdentifiers: Set<String>,
        fetchedProfiles: [ALTProvisioningProfile],
        requestedAfter: Date
    ) throws -> [String: ProvisioningProfileBinding] {
        let reader = ProvisioningProfileReader()
        var bindings: [String: ProvisioningProfileBinding] = [:]

        for target in try signingWorkspace.signedBundleTargets(in: workspace) {
            let profileURL = target.bundleURL.appending(path: "embedded.mobileprovision")
            guard FileManager.default.fileExists(atPath: profileURL.path) else {
                throw Self.failure(
                    title: "描述文件校验失败",
                    reason: "\(target.bundleIdentifier) 没有 embedded.mobileprovision。主应用和每个保留扩展都必须包含本轮可验证的描述文件。",
                    recovery: "重新获取描述文件",
                    code: "SEAL-PROFILE-318"
                )
            }
            let data = try Data(contentsOf: profileURL)
            // Only the exact CMS bytes validated during the portal request can be installed.
            if requiresExpirationExtension, !fetchedProfiles.contains(where: { $0.data == data }) {
                throw Self.failure(
                    title: "描述文件校验失败",
                    reason: "签名包中的描述文件与本轮申请结果不一致。",
                    recovery: "重新续签",
                    code: "SEAL-PROFILE-315a"
                )
            }
            let binding = try reader.binding(from: data)
                .validated(
                    expectedTeamID: teamID,
                    expectedBundleID: extensionProfileStrategy.expectedProfileBundleID(
                        for: target.bundleIdentifier,
                        mappedMainBundleID: workspace.mappedMainBundleID,
                        independentBundleIdentifiers: independentExtensionBundleIdentifiers
                    ),
                    expectedCertificateSerialNumber: certificateSerialNumber,
                    expectedDeviceIdentifier: deviceIdentifier,
                    requestedAfter: requestedAfter
                )
            let previousTarget = (previousApp.signingTargets + previousTargets).first {
                $0.bundleIdentifier.caseInsensitiveCompare(target.bundleIdentifier) == .orderedSame
            }
            try validateProfileIsNewerThanPrevious(binding, previous: previousTarget,
                mainProfileOf: target.bundleIdentifier.caseInsensitiveCompare(workspace.mappedMainBundleID) == .orderedSame
                    ? previousApp : nil,
                requiresExpirationExtension: requiresExpirationExtension)
            try ProvisioningProfileBinding.validateEntitlements(
                requested: requestedEntitlements[target.bundleIdentifier] ?? [:],
                profile: binding.entitlements,
                bundleIdentifier: target.bundleIdentifier
            )
            bindings[target.bundleIdentifier] = binding
        }
        return bindings
    }

    /// A new network request alone is not proof that Apple returned a newly generated profile.
    /// Compare against the last profile Seal recorded for this target and fail closed unless
    /// the returned creation date is newer. Reusing an unchanged UUID/date is always rejected.
    private func validateProfileIsNewerThanPrevious(
        _ binding: ProvisioningProfileBinding,
        previous: SigningTargetRecord?,
        mainProfileOf previousApp: AppRecord?,
        requiresExpirationExtension: Bool
    ) throws {
        try binding.validateAdvance(
            over: RenewalHistory.baseline(target: previous, main: previousApp),
            requiresExpirationExtension: requiresExpirationExtension
        )
    }

    /// Run the same comparison before signing, while a single stale response can still
    /// be retried. One main profile may also serve several installed extensions.
    private struct RenewalHistory {
        let app: AppRecord
        var fallbackTargets: [SigningTargetRecord] = []

        static func baseline(target: SigningTargetRecord?, main: AppRecord?) -> PreviousProfile {
            PreviousProfile(
                uuid: target?.profileUUID ?? main?.provisioningProfileUUID,
                creationDate: target?.profileCreationDate ?? main?.provisioningProfileCreationDate,
                expirationDate: target?.profileExpirationDate ?? main?.provisioningProfileExpirationDate ?? main?.expiryDate
            )
        }

        func baselines(
            for profileID: String, mainID: String, targets: [String], independent: Set<String>
        ) -> [PreviousProfile] {
            let history = app.signingTargets + fallbackTargets
            return targets.compactMap { id in
                let owner = independent.contains(id) ? id : mainID
                guard owner == profileID else { return nil }
                let target = history.first { $0.bundleIdentifier.caseInsensitiveCompare(id) == .orderedSame }
                if target == nil, id != mainID, let ext = app.extensions.first(where: {
                    $0.mappedBundleIdentifier?.caseInsensitiveCompare(id) == .orderedSame
                }) {
                    return PreviousProfile(uuid: ext.provisioningProfileUUID, creationDate: nil,
                                           expirationDate: ext.provisioningProfileExpirationDate)
                }
                return Self.baseline(target: target, main: id == mainID ? app : nil)
            }
        }
    }

    private func signApp(
        at appURL: URL,
        p12Data: Data?,
        mainBundleID: String,
        memoryLimitOverride: Bool? = nil,
        automaticallyEnablesMainMemoryLimit: Bool = false,
        profiles: [ALTProvisioningProfile],
        requestedPermissions: [String: SigningCompatibility.Snapshot],
        sharedProfileBundleIDs: [String],
        removeAppClipAssociation: Bool,
        // ★ **上游签名器需要团队信息**（2026-09-19，换 `SideSign` 后新增 ✓）。
        // `SideSign` 的 `Team(identifier:name:type:)` 要这三样 ✓：
        //   - `identifier` ⇒ `team.identifier` ✓
        //   - `name`       ⇒ `team.name` ✓
        //   - `type`       ⇒ **免费团队传 `.free`** ✓，否则 `.individual` ✓
        //     （⚠️ 上游的 `TeamType` 只有 `unknown`/`organization`/`individual`/`free` ✗，
        //       **没有 `.paid`** —— 别写成 `.paid` 会编译失败 ✗）
        team: ALTTeam,
        preserveRunningSealKeychainGroup: Bool
    ) async throws {
        guard let p12Data, p12Data.isEmpty == false else {
            throw ApplePortalSigningFailure.make(
                stage: .signing,
                error: SideSignAppSigner.SignError.missingCertificate
            )
        }

        // 用 AltSign 自己的 ALTCertificate 解析 P12（OpenSSL 实现，与上游一致）。
        // 不能用 iOS 原生 SecPKCS12Import（OpenSSL 生成的无密码 P12 报 errSecAuthFailed），
        // 也不能用 rork-sign 自带 PKCS12 解析器（与 Apple/OpenSSL 的 MAC KDF 不兼容）。
        let altCert: ALTCertificate
        do {
            altCert = try ALTCertificate(p12Data: p12Data, password: nil)
        } catch {
            throw ApplePortalSigningFailure.make(
                stage: .signing,
                error: SideSignAppSigner.SignError.identityImportFailed(
                    "ALTCertificate 解析 P12 失败：\(error.localizedDescription)，请重新登录 Apple ID"
                )
            )
        }

        guard let certificateData = altCert.data, certificateData.isEmpty == false else {
            throw ApplePortalSigningFailure.make(
                stage: .signing,
                error: SideSignAppSigner.SignError.missingCertificate
            )
        }
        let privateKeyData = altCert.privateKey

        // 在 actor 上先提取 Sendable 数据（ALTProvisioningProfile 是 ObjC 非 Sendable 类型）
        let materials = profiles.map {
            SideSignAppSigner.ProfileMaterial(bundleID: $0.bundleIdentifier, data: $0.data)
        }
        // 更新 Seal 时沿用运行包的默认钥匙串组。描述文件中的 Team.* 是
        // 授权模板，不能直接作为更新包的默认组，否则旧账号凭据不可见。
        var mainAppKeychainAccessGroups: [String]?
        if preserveRunningSealKeychainGroup {
            do {
                guard let main = try? AppBundleSigningIdentityReader().readMainTarget(bundleURL: Bundle.main.bundleURL),
                      let access = main.signedAccessIdentity else { throw SelfAccessMismatch.running }
                guard main.teamIdentifier == team.identifier else { throw SelfAccessMismatch.team }
                guard main.bundleIdentifier == mainBundleID else { throw SelfAccessMismatch.bundle }
                guard let data = materials.first(where: { $0.bundleID == mainBundleID })?.data else {
                    throw SelfAccessMismatch.profile
                }
                let runningGroups = try await authorizedSealGroups(
                    access, data: data, team: main.teamIdentifier, bundle: mainBundleID
                )
                // Box guest groups append after the running groups
                // (order preserved, credentials stay in the first
                // group); only groups the main profile actually
                // authorizes are appended. authorizedSealGroups has
                // already fail-closed on the running identity, so a
                // plain merge is correct here.
                let authorizedRules: [String] = {
                    guard let binding = try? ProvisioningProfileReader().binding(from: data),
                          case .array(let values)? =
                            binding.entitlements["keychain-access-groups"] else {
                        return []
                    }
                    return values.compactMap {
                        guard case .string(let rule) = $0 else { return nil }
                        return rule
                    }
                }()
                mainAppKeychainAccessGroups = SealKeychainAccessGroupPolicy.mergedGroups(
                    runningGroups: runningGroups,
                    teamIdentifier: team.identifier,
                    authorizedRules: authorizedRules
                )
            } catch let mismatch as SelfAccessMismatch {
                await diagnostic("Seal 重签前检查未通过：\(mismatch.diagnostic)", level: .error)
                throw mismatch.failure
            }
        }

        // BoxLiveProcess 补 1...127 客组与内存能力（签名器只写入其描述
        // 文件实际授权的部分）：种子缺失的旧包靠这里补齐，种子齐全时
        // 与已声明组去重合并，不补裸组。
        let boxLiveProcessBundleID = preserveRunningSealKeychainGroup
            ? materials.first {
                $0.bundleID.caseInsensitiveCompare(mainBundleID + ".BoxLiveProcess") == .orderedSame
                    || $0.bundleID.hasSuffix(".BoxLiveProcess")
            }?.bundleID
            : nil
        let additionalKeychainGroupsByTarget: [String: [String]] = boxLiveProcessBundleID.map {
            [$0: SealKeychainAccessGroupPolicy.guestGroups(teamIdentifier: team.identifier)]
        } ?? [:]

        // 防御性校验：签名前确认主描述文件确实授权了当前证书。若证书已在 Apple 侧被
        // 轮换/吊销，这里用明确的序列号对照报错，避免落到 Rork 的模糊报错。
        // 序列号跨来源比对须先归一化（AltSign 剥前导 0、Security 框架保留前导 0），
        // 否则同一证书会因前导 0 差异被误判为“已被轮换”。
        let chosenSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(altCert.serialNumber)
        let mainAuthData = materials.first(where: {
            $0.bundleID.caseInsensitiveCompare(mainBundleID) == .orderedSame
        })?.data ?? materials.first?.data
        // ── 主描述文件解析复用（性能优化 2026-10-04）：下方 appGroups 写入循环
        // 会再次解析同一份 mainAuthData（含 X.509 + 指纹），这里解析一次透传。
        let mainAuthDetailsForGroups: ProvisioningProfileReader.Details? = {
            guard let mainAuthData,
                  let authDetails = try? ProvisioningProfileReader().details(from: mainAuthData) else {
                return nil
            }
            return authDetails
        }()
        if let mainAuthData,
           let authDetails = mainAuthDetailsForGroups {
            let authorizedSerials = authDetails.certificateSerialNumbers
                .map { SigningCertificateSelectionPolicy.normalizedSerialNumber($0) }
            if authorizedSerials.contains(chosenSerial) == false {
                throw ApplePortalSigningFailure.make(
                    stage: .signing,
                    error: SideSignAppSigner.SignError.signFailed(
                        "所选证书 \(chosenSerial) 不在主描述文件授权列表 [\(authorizedSerials.joined(separator: ", "))] 中，证书可能已在 Apple 侧被轮换"
                    )
                )
            }
        }
        // ⚠️ **重签单独计时**（2026-09-18）：33 个 Mach-O 逐个串行重签（引擎无任何并发），
        // 原先**完全没有埋点** ⇒ 「大包签名慢」慢在哪一段只能靠猜。
        // 计时放在 detached **外面**，覆盖「写 appGroups + 重签」这一整段
        //（写 Info.plist 是毫秒级，可忽略）。
        let resignStartedAt = Date()
        // 签名是 CPU 密集型同步操作，丢到后台线程，避免长时间占用 actor
        //
        // ⚠️ 返回值**刻意丢弃**（`_ =`，2026-09-20）✗ —— 它原来是「新算 / 缓存命中」计数，
        // 而**上游签名器没有缓存** ⇒ 那个计数**恒为 `(0, 0)`** ✓ ⇒ 记进日志只会误导排查 ✗
        //（详见下面那条 `await diagnostic` 的注释 ✓）。
        // 保留 `SigningCacheStats` 类型本身只是为了**不动闭包的返回类型** ✓。
        _ = try await Task.detached(priority: .userInitiated) {
            // 对齐 AltStore：签名前把每个描述文件的 appGroups 写入对应 bundle 的 Info.plist。
            // 共享主描述文件时，SideSign 会将这同一份 profile 嵌入每个保留扩展；元数据也必须
            // 同步写入这些扩展，特别是文件提供者的 NSExtensionFileProviderDocumentGroup。
            let reader = ProvisioningProfileReader()
            let metadataMaterials: [SideSignAppSigner.ProfileMaterial]
            if sharedProfileBundleIDs.isEmpty == false,
               let mainMaterial = materials.first(where: {
                   $0.bundleID.caseInsensitiveCompare(mainBundleID) == .orderedSame
               }) ?? materials.first {
                let sharedMaterials = sharedProfileBundleIDs.map {
                    SideSignAppSigner.ProfileMaterial(bundleID: $0, data: mainMaterial.data)
                }
                let independentMaterials = materials.filter { material in
                    sharedProfileBundleIDs.contains(where: { sharedBundleID in
                        sharedBundleID.caseInsensitiveCompare(material.bundleID) == .orderedSame
                    }) == false
                }
                metadataMaterials = sharedMaterials + independentMaterials
            } else {
                metadataMaterials = materials
            }
            var widgetGroupsByBundleID: [String: [String]] = [:]
            for material in metadataMaterials {
                let groups: [String]
                // ── 主描述文件解析复用（性能优化 2026-10-04）：上方防御性检查已解析过
                // 同一份 mainAuthData，直接复用，省一次 CMS 全解析。
                let details: ProvisioningProfileReader.Details?
                if let cached = mainAuthDetailsForGroups,
                   material.data == mainAuthData {
                    details = cached
                } else {
                    details = try? reader.details(from: material.data)
                }
                if let details,
                   case let .array(values) = details.entitlements["com.apple.security.application-groups"] {
                    // 2026-10-10：与 assignAppGroups 侧保持一致的确定性排序。
                    // 描述文件里的数组顺序同样不可靠（Apple 原样保留 assign 顺序）；
                    // ALTAppGroups 写入 Info.plist 的顺序决定运行时的第 0 个共享目录，
                    // 必须与 assign 侧一致，否则两端看到的第 0 个仍可能不同。
                    groups = AppGroupOrderingPolicy.canonicalize(values.compactMap { v in
                        if case let .string(s) = v { return s }
                        return nil
                    })
                } else {
                    groups = []
                }
                // A BoxLiveProcess profile with no groups must still
                // get its ALTAppGroups rewritten (to empty): leaving
                // the declared base group in place would make the
                // launch preflight believe the group path works.
                // Other bundles keep the old skip behavior.
                guard groups.isEmpty == false
                    || material.bundleID.hasSuffix(".BoxLiveProcess")
                else { continue }

                let bundleURL: URL
                if material.bundleID.caseInsensitiveCompare(mainBundleID) == .orderedSame {
                    bundleURL = appURL
                } else {
                    // 扩展：在 PlugIns 目录中按 CFBundleIdentifier 匹配
                    let pluginsURL = appURL.appendingPathComponent("PlugIns")
                    guard let pluginFiles = try? FileManager.default.contentsOfDirectory(
                        at: pluginsURL, includingPropertiesForKeys: nil
                    ) else { continue }
                    guard let matched = pluginFiles.first(where: { ext in
                        guard ext.pathExtension == "appex" else { return false }
                        let info = NSDictionary(
                            contentsOf: ext.appendingPathComponent("Info.plist")
                        )
                        let bid = info?["CFBundleIdentifier"] as? String
                        return bid?.caseInsensitiveCompare(material.bundleID) == .orderedSame
                    }) else { continue }
                    bundleURL = matched
                }

                let infoURL = bundleURL.appendingPathComponent("Info.plist")
                guard let infoDictionary = NSMutableDictionary(contentsOf: infoURL) else { continue }
                let originalGroups = infoDictionary["ALTAppGroups"] as? [String] ?? []
                if preserveRunningSealKeychainGroup,
                   bundleURL == appURL || bundleURL.lastPathComponent == SealWidgetSnapshot.extensionBundleName,
                   originalGroups.contains(where: SealWidgetSnapshot.isWidgetGroup) {
                    widgetGroupsByBundleID[material.bundleID] = groups.filter(SealWidgetSnapshot.isWidgetGroup)
                }
                infoDictionary["ALTAppGroups"] = groups

                // 文件提供者扩展：替换 NSExtensionFileProviderDocumentGroup
                if var extInfo = infoDictionary["NSExtension"] as? [String: Any],
                   let originalGroup = extInfo["NSExtensionFileProviderDocumentGroup"] as? String {
                    let matched = groups.first(where: { $0.contains(originalGroup) }) ?? groups.first
                    if let matched {
                        extInfo["NSExtensionFileProviderDocumentGroup"] = matched
                        infoDictionary["NSExtension"] = extInfo
                    }
                }

                try? infoDictionary.write(to: infoURL)
            }

            // 从主应用描述文件提取映射后的 appGroups —— **只喂给下面那行诊断日志** ✓
            //（2026-09-19：上游签名器**自己**从描述文件派生 entitlements ✓，
            //  不再需要调用方把 appGroups 传进去 ✗）。
            let mainProfileData = materials.first(where: {
                $0.bundleID.caseInsensitiveCompare(mainBundleID) == .orderedSame
            })?.data ?? materials.first?.data
            let appGroups: [String]
            if let data = mainProfileData,
               let details = try? ProvisioningProfileReader().details(from: data),
               case let .array(values) = details.entitlements["com.apple.security.application-groups"] {
                appGroups = AppGroupOrderingPolicy.canonicalize(values.compactMap { v in
                    if case let .string(s) = v { return s }
                    return nil
                })
            } else {
                appGroups = []
            }

            // 2026-10-10：App Group 确定性排序的可见性。
            // 上游签名器（CodeSignerAPI.prepare）在写二进制前会对 app-groups 按字母排序，
            // 这里只在「排序改变了顺序」时打一条，方便真机核验修没修好。
            if appGroups.count > 1 {
                let sortedGroups = appGroups.sorted()
                if sortedGroups != appGroups {
                    await self.diagnostic(
                        "签名：\(mainBundleID) 的 App Group 顺序已按字母排序后写入二进制"
                            + "（描述文件原顺序：\(appGroups.joined(separator: "、"))；"
                            + "排序后：\(sortedGroups.joined(separator: "、"))）"
                    )
                }
            }

            // ⚠️ **重签前的最后一行**（2026-09-19 真机，构建 147）：
            // Seal 在 `signing` 阶段**直接闪退** ✗（两次都在同一位置，日志到此为止，
            // 没有 error、没有打包、没有安装）⇒ 导出日志里连
            // 「死在重签**前**还是重签**中**」都分不出来 ✗。
            //
            // 这一行把问题**一分为二** ✓：
            //   - 下次崩溃**没有**这一行 ⇒ 死在 Swift 侧准备（描述文件 / entitlements / appGroups）；
            //   - **有**这一行 ⇒ 死在**签名器内部** ✓（现在是上游 `SideSign` → `CodeSignKit` ✓）。
            //     ⚠️ **2026-09-19 起这里更弱了** ✗：上游只有 `verboseLog`（走 `print`
            //     ⇒ **进不了 SealLogStore** ✗）与 `signApp(progress:)`（只有计数、没有回调 ✗）
            //     ⇒ **「死在哪个 bundle」在日志里看不出来** ✗，只能靠「日志戛然而止」推断 ✓。
            // ⚠️ 必须写 `self.` —— 这行在闭包里（`Task { ... }.value`），
            // 不写会编译失败：`call to method 'diagnostic' in closure requires
            // explicit use of 'self' to make capture semantics explicit` ✗
            //（2026-09-19 实际踩到，`6569269` 因此红了一轮 CI ✗）
            await self.diagnostic(
                "签名：开始重签（逐 Mach-O 串行）—— 待签描述文件 \(materials.count) 份、"
                    + "appGroups \(appGroups.count) 个、主 Bundle \(mainBundleID)"
            )
            // ★ **换成上游（SideStore）的签名器** ✓（2026-09-19，用户死命令：「一个代码不漏地抄，
            //   签名器不一样你就换」✓）。
            //
            // 上游链路：`SideSign.AppBundleSigner.signApp` → `CodeSignKit.CodeSigner.sign` ✓
            // 内存策略（逐行查证 ✓）：mmap 读 + 复制出新 Data 再改 ⇒ **全程 1 份** ✓
            // 而 rork-sign 是「整块读 + 原地改 ⇒ COW 复制」⇒ **峰值 2 份** ✗
            //（真机 `JetsamEvent`：Seal `rpages 129697 × 16KB = 2.11 GB` ⇒ 被 jetsam 杀掉，
            //  并连带杀掉后台的网易云 / LocalDevVPN ✗✗）
            //
            // ⚠️ 上游签名器**没有签名缓存** ✗（rork-sign 的 `SigningCacheOptions` 是它独有的 ✓）
            //   ⇒ 接受「每次全量重签」✓，换来的是**内存峰值减半** ✓。
            //
            // ⚠️ 上游的逐 bundle 诊断走它自己的 `verboseLog` / `debugLog` ✗ —— **不进 SealLogStore** ✓，
            //   所以这里不再接 `onDiagnostic` ✓。`Self.isUsefulSigningDiagnostic` **保留、暂无调用点** ✓
            //   （守卫 R48 只要求过滤规则本身还在 ✓）—— 将来若接上游 `progress:`，直接复用它 ✓。
            try await SideSignAppSigner.signAppBundle(
                at: appURL,
                removeAppClipAssociation: removeAppClipAssociation,
                certificateData: certificateData,
                privateKeyData: privateKeyData,
                teamID: team.identifier,
                teamName: team.name,
                isFreeTeam: team.type == .free,
                mainBundleID: mainBundleID,
                mainAppKeychainAccessGroups: mainAppKeychainAccessGroups,
                mainAppIncreasedMemoryLimit: memoryLimitOverride,
                automaticallyEnablesMainMemoryLimit: automaticallyEnablesMainMemoryLimit,
                // `materials` 本身就是 `SideSignAppSigner.ProfileMaterial` ✓
                //（上面的构造已经改过来了 ✓）⇒ 直接传，不必再 map 一遍 ✓
                profiles: materials,
                additionalAppGroupsByTarget: widgetGroupsByBundleID,
                additionalKeychainGroupsByTarget: additionalKeychainGroupsByTarget,
                increasedMemoryLimitTargets: Set(additionalKeychainGroupsByTarget.keys),
                mappedGroups: requestedPermissions.mapValues { values -> [String] in
                    guard case let .array(groups) = values[SigningCompatibility.groups] else { return [] }
                    return groups.compactMap { value in
                        guard case let .string(group) = value else { return nil }
                        return group
                    }
                },
                onDiagnostic: { [weak self] line in
                    Task { await self?.diagnostic(line) }
                }
            )
            // 上游没有签名缓存 ⇒ 命中数恒为 0 ✓
            return SigningCacheStats(signed: 0, cached: 0)
        }.value
        // ⚠️ **不再报「缓存命中」**（2026-09-20，换签名器之后）✗ ——
        // 上游 `SideSign` / `CodeSignKit` **没有签名缓存** ✓ ⇒ 那个数**恒为 0** ✗。
        // 旧文案写着「续签同一个 App 时命中数应当接近总数」，那是给**已删除的 `rork-sign`**
        //（它有 `SigningCacheOptions` ✓）写的 ⇒ 留着会让下一次排查**以为「缓存没生效」** ✗，
        // 而日志是唯一的排障通道 ✓ ⇒ 必须直说现状 ✓。
        //（真机 `Seal-log(28).txt` 构建 175 上实测：`新算 0 个 / 缓存命中 0 个`，
        //  但两个 App 都签成并装上了 ⇒ 那个 0 不代表任何问题 ✓。）
        await diagnostic(
            "签名：重签完成（逐 Mach-O 串行），耗时 \(Int(Date().timeIntervalSince(resignStartedAt))) 秒"
                + "（上游签名器无缓存 ⇒ 每次全量重签）"
        )
    }

    /// 统一转发 AltSign 回调结果。
    ///
    /// 第一参数是 `ContinuationBox`（而非裸 `CheckedContinuation`）：ALTAppleAPI 可能
    /// 成功/失败都回调、或在超时之后迟到回调，裸 continuation 第二次 resume 会直接
    /// 触发 `SWIFT TASK CONTINUATION MISUSE` 致命崩溃。盒子保证只有第一个结果生效。
    private static func resume<Value>(
        _ callback: ContinuationBox<LegacyBox<Value>>,
        value: Value?,
        error: Error?
    ) {
        if let value {
            callback.resume(returning: LegacyBox(value))
        } else {
            callback.resume(throwing: error ?? URLError(.badServerResponse))
        }
    }

    private static func failure(
        title: String,
        reason: String,
        recovery: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(title: title, reason: reason, recovery: recovery, code: code)
    }
}

private struct SigningIdentity {
    let certificate: ALTCertificate
    let secret: AccountSecret
}

private struct ProfilePreparation {
    let profiles: [ALTProvisioningProfile]
    let requestedEntitlements: [String: [String: ProvisioningEntitlementValue]]
    let extensionProfileStrategy: AppExtensionProfileStrategy
    let independentExtensionBundleIdentifiers: Set<String>
    let droppedExtensionBundleIdentifiers: [String]
    let automaticallyEnablesMainMemoryLimit: Bool
}

/// profile-only 续签的单个目标：实际（映射后）Bundle ID + 旧描述文件实授的 entitlements。
private struct ProfileOnlyRenewalTarget {
    let mappedBundleIdentifier: String
    let entitlements: [String: ProvisioningEntitlementValue]
}

/// profile-only 续签「描述文件申请」的两种输入：
/// · `.fastPath`：记录里已有实授 entitlements，直接复用（免解压）；
/// · `.slowPath`：旧记录无 entitlements，回落解压 IPA 重建的 `PreparedSigningWorkspace`。
private enum ProfileOnlyRenewalPreparation {
    case fastPath([ProfileOnlyRenewalTarget])
    case slowPath(PreparedSigningWorkspace)
}

struct ProfileOnlyProfileMaterial: Codable, Sendable {
    let data: Data
    let binding: ProvisioningProfileBinding
}

struct ProfileOnlyPortalResult: Codable, Sendable {
    let mappedMainBundleID: String
    let teamID: String
    let certificateSerialNumber: String
    let deviceIdentifier: String
    let materials: [ProfileOnlyProfileMaterial]
    /// 本次续签**实际使用的**策略（取自应用记录，见 `prepareProfileOnlyRenewal`）。
    let extensionProfileStrategy: AppExtensionProfileStrategy
    let independentExtensionBundleIdentifiers: Set<String>

    var certificateExpirationDate: Date? = nil

    var profileBindings: [String: ProvisioningProfileBinding] {
        Dictionary(uniqueKeysWithValues: materials.map {
            ($0.binding.bundleIdentifier, $0.binding)
        })
    }

    /// 某个目标（主 App / 扩展）**实际依赖的那一份**描述文件。
    ///
    /// ⚠️ 共享模式下扩展嵌入的就是主 App 那一份（`materials` 里只有它）⇒ 必须按**主 App 的键**
    /// 去取。若照独立模式那样用扩展自己的 Bundle ID 去查，会查不到 ⇒ 记录更新器抛
    /// `SEAL-PROFILE-342`「缺少扩展的已核验描述文件」，把一次成功的续签误报成失败 ✗。
    func binding(forBundle bundleIdentifier: String) -> ProvisioningProfileBinding? {
        switch extensionProfileStrategy {
        case .sharedMainProfile:
            return profileBindings[mappedMainBundleID]
        case .independentProfiles:
            return profileBindings[bundleIdentifier]
        case .selectiveProfiles:
            return independentExtensionBundleIdentifiers.contains(bundleIdentifier)
                ? profileBindings[bundleIdentifier]
                : profileBindings[mappedMainBundleID]
        }
    }

    /// 目标 → 描述文件的解析结果：**键是实际目标 Bundle ID**，值是它依赖的那一份描述文件。
    /// 共享模式下多个键会指向同一个值（这是对的：它们真的共用一份）。
    func resolvedBindings(
        forBundleIdentifiers bundleIdentifiers: [String]
    ) -> [String: ProvisioningProfileBinding] {
        var resolved: [String: ProvisioningProfileBinding] = [:]
        for bundleIdentifier in bundleIdentifiers {
            guard let binding = binding(forBundle: bundleIdentifier) else { continue }
            resolved[bundleIdentifier] = binding
        }
        return resolved
    }
}

private actor SigningSecretState {
    private var secret: AccountSecret

    init(_ secret: AccountSecret) {
        self.secret = secret
    }

    func update(_ secret: AccountSecret) {
        self.secret = secret
    }

    func value() -> AccountSecret {
        secret
    }
}
