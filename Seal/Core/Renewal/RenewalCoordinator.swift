import Foundation

struct BatchRefreshResult: Equatable, Sendable {
    let total: Int
    let succeeded: Int
    let failed: Int
    /// 本轮**根本没执行**、等用户先处理的项（缺可用账号等）。
    /// 与 `failed` 分开计数：「试过了没成」和「没试，缺前置条件」需要不同的下一步动作。
    let needsAction: Int
    /// 安装已提交，等待设备核验。Seal 自替换由新进程读回运行身份。
    let awaitingConfirmation: Int

    /// 仍未成功（失败 + 待处理）。保留原有语义供既有 UI 使用。
    var remaining: Int { max(0, total - succeeded) }

    var canAdvancePredictiveWindow: Bool {
        isBalanced && failed == 0 && needsAction == 0 && awaitingConfirmation == 0
    }

    var allShortcutItemsVerified: Bool {
        total > 0 && succeeded == total && canAdvancePredictiveWindow
    }

    var shortcutSummary: String {
        let pending = awaitingConfirmation > 0 ? "，待确认 \(awaitingConfirmation) 个" : ""
        return "成功 \(succeeded) 个，失败 \(failed) 个，跳过 \(needsAction) 个\(pending)。"
    }

    /// 每一项都必须落进恰好一个桶里。等式不成立就说明有项被静默丢了 ——
    /// 这正是旧实现「批量续签完成，其实有应用没被处理」的病根。
    var isBalanced: Bool {
        succeeded + failed + needsAction + awaitingConfirmation == total
    }
}

enum BatchRefreshEvent: Sendable {
    case prepared(apps: [AppRecord])
    case resumedShortcut(roundID: UUID, completed: [BatchRefreshSession.Item])
    case addedCertificateRecovery(AppRecord)
    case started(total: Int)
    case appProgress(index: Int, total: Int, app: AppRecord, stage: SigningStage)
    /// 安装通道 AFC 上传的真实进度（0-1），仅 `.pushing` 阶段有值。
    ///
    /// 单独一个事件而不是塞进 `appProgress`：上传进度是**高频**回调（逐百分比），
    /// 混进阶段事件会让「阶段变化」这个低频信号被淹没，消费端也难以区分
    /// 「阶段推进了」和「同一个阶段里进度动了」。
    case appInstallProgress(index: Int, total: Int, app: AppRecord, progress: Double)
    /// 阶段内部可数的完成量（第 i / N 个 Bundle ID、第 i / N 份描述文件）。
    ///
    /// 与 `appInstallProgress` 同样**单独一个事件**、不塞进 `appProgress`：它也是高频回调，
    /// 混进阶段事件会把低频的「阶段推进」淹掉。
    case appWorkUnits(index: Int, total: Int, app: AppRecord, units: SigningWorkUnits)
    case appRenewalExecutionPath(index: Int, total: Int, app: AppRecord, path: RenewalExecutionPath)
    case appAwaitingSealConfirmation(index: Int, total: Int, app: AppRecord)
    case appAwaitingInstallationConfirmation(index: Int, total: Int, app: AppRecord, attemptID: UUID?)
    case appSucceeded(index: Int, total: Int, app: AppRecord)
    case appFailed(index: Int, total: Int, app: AppRecord, accountID: UUID?, failure: ImportFailure)
}

actor RenewalCoordinator {
    private let appStore: any AppStore
    private let signingCoordinator: SigningCoordinator
    private let queueStore: RefreshQueueStore
    private let planner: RefreshPlanner
    private let operationCoordinator: OperationCoordinator?
    private let defaultAccountIDProvider: (@Sendable () async -> UUID?)?
    private let accountsProvider: (@Sendable () async -> [AppleAccountRecord])?
    /// 逐项结果要落日志。
    ///
    /// 批量续签原来**一条逐项结果都不写** —— 「续签并安装成功」只在单签路径
    /// （`AppsViewModel.signAndInstall`）里写，而批量走的是本协调器直接调
    /// `SigningCoordinator.signAndInstall`。后果是真机上「某个 App 到底成没成」
    /// 只能靠推断（2026-09-17：用户取消批量后看到 App 像是重装了，却无法确认），
    /// 排障时拿到的只有日志，日志里却没有结论。
    private let logStore: SealLogStore?

    /// 本项续签**实际**走的路径，由 `SigningCoordinator` 在设备端身份核验之后回调写入。
    ///
    /// 🔴 结算时必须用它区分两件事（2026-09-25）：
    ///   · `.profileOnly` —— 只换描述文件，**进程不受影响** ⇒ 可以直接记成功；
    ///   · `.fullResign`  —— 重新签名 + **覆盖安装 Seal 自己** ⇒ 当前进程会被系统换掉
    ///     ⇒ 那一项必须保持 `running`，交给下次启动按真实运行包身份结算。
    /// 旧实现只按 `updated.isSeal` 判断，等于**假定 Seal 续签必然是自替换** ——
    /// 准入判据放行 profile-only 之后，这个假定会让「其实已经成功、进程也没重启」的
    /// 那一项永远停在等待确认里，重新变成 `SEAL-RENEW-007`「结果未知」。
    ///
    /// ⚠️ 判据用 `!= .profileOnly`（**没有明确确认是快路径就按保守处理**）：
    /// 信号缺失时保持旧行为，只会多一次「等待新进程核验」，不会把可能已被换掉的进程
    /// 谎报成已完成。
    ///
    /// 按 `appID` 隔离（2026-10-04 并行续签）：并行时上一项的 `.profileOnly`
    /// 绝不能泄漏到下一项（泄漏的后果是 Seal 那一项被误记成成功，而它其实换了进程）。
    /// 旧的单变量 + 每项重置在并行下是竞态。
    private var renewalExecutionPaths: [UUID: RenewalExecutionPath] = [:]
    private var isRunningRound = false
    // 只记本轮确认的本机加密钥匙不可用，不缓存瞬时钥匙串错误或任何凭据。
    private var unavailableKeyAccounts: Set<UUID> = []

    /// 记录本项续签实际走的路径。由 `@Sendable` 回调调用，故单独开一个 actor 方法。
    private func rememberRenewalExecutionPath(_ path: RenewalExecutionPath, for appID: UUID) {
        renewalExecutionPaths[appID] = path
    }

    /// 单个应用续签总尝试次数上限，仅临时网络故障允许重试。
    /// 重试前等待的基础秒数，第 n 次重试等待 baseRetryDelay * n。
    /// 涉及 Apple 限流自愈，刻意保守、不缩短；激进缩短会让 503 场景退避不足反而更慢。
    private let baseRetryDelay: UInt64 = 2_000_000_000
    /// 两个应用之间的间隔，给 Apple 服务器和本地安装通道缓冲。
    /// 应用内部本就含多段 Apple 往返（fetchTeams / App ID / profile），
    /// 此间隔仅兜底分批节奏；延续签优化从 1.5s 保守降至 0.75s，仍是「给服务器缓冲」语义。
    /// ⚠️ 2026-10-04 并行续签后不再使用：并行任务同时启动，项间延迟已无意义；
    /// Apple 限流由 `isRetryable` + 指数退避兜底。保留常量以备回退。
    private let interAppDelay: UInt64 = 750_000_000

    init(
        appStore: any AppStore,
        signingCoordinator: SigningCoordinator,
        queueStore: RefreshQueueStore,
        planner: RefreshPlanner = RefreshPlanner(),
        operationCoordinator: OperationCoordinator? = nil,
        defaultAccountIDProvider: (@Sendable () async -> UUID?)? = nil,
        accountsProvider: (@Sendable () async -> [AppleAccountRecord])? = nil,
        logStore: SealLogStore? = nil
    ) {
        self.appStore = appStore
        self.signingCoordinator = signingCoordinator
        self.queueStore = queueStore
        self.planner = planner
        self.operationCoordinator = operationCoordinator
        self.defaultAccountIDProvider = defaultAccountIDProvider
        self.accountsProvider = accountsProvider
        self.logStore = logStore
    }

    func refreshAll(
        triggerSource: RenewalTriggerSource = .manual,
        shortcutRoundID: UUID? = nil,
        manualRoundID: UUID? = nil,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        let apps = try await appStore.fetchAll()
        var queue = try await makeQueue(apps: apps)
        guard triggerSource == .shortcut else {
            let roundID = manualRoundID ?? UUID()
            for index in queue.indices { queue[index].resultRoundID = roundID }
            return try await run(queue: queue, triggerSource: triggerSource, progress: progress)
        }

        let savedQueue = try await queueStore.load()
        let installedApps = Dictionary(uniqueKeysWithValues: apps.filter(RefreshPlanner.isCandidate).map { ($0.id, $0) })
        // Re-entry with the same round ID may resume. A newly invoked shortcut has
        // a new ID and renews the full roster instead of inheriting old successes.
        if let interruptedRound = savedQueue.first(where: { item in
            guard let shortcutRoundID, item.shortcutRoundID == shortcutRoundID else { return false }
            return item.state == .completed || item.state == .pending || item.state == .unknown || item.state == .running
        })?.shortcutRoundID {
            let previousItems = savedQueue.filter { $0.shortcutRoundID == interruptedRound }
            let remaining = Set(previousItems.filter(\.needsFollowUp).map(\.appID))
            let completed = previousItems.filter { $0.state == .completed }
            queue.removeAll { !remaining.contains($0.appID) }
            for index in queue.indices {
                if let previous = previousItems.first(where: { $0.appID == queue[index].appID }),
                   previous.state == .unknown || previous.state == .running,
                   let app = installedApps[previous.appID] {
                    let canVerifyInstall = !app.isSeal && !app.usesImportedSigningCertificate
                        && app.pendingSignedSnapshot?.installAttemptID != nil
                    let canRenewProfiles = app.pendingSignedSnapshot == nil
                        && ProfileOnlyRenewalPolicy.hasPersistedTargetsForRenewal(app)
                    if !canVerifyInstall && !canRenewProfiles {
                        queue[index] = RefreshQueueItem(
                            id: previous.id, appID: previous.appID, accountID: nil, state: .requiresAction,
                            requiresActionReason: "上次续签或安装仍待确认，请先在 Seal 核对。"
                        )
                    }
                }
                queue[index].shortcutRoundID = interruptedRound
                queue[index].shortcutStartedAt = previousItems.first(where: { $0.appID == queue[index].appID })?
                    .shortcutStartedAt
            }
            return try await run(
                queue: queue, retaining: completed, resumedRoundID: interruptedRound,
                triggerSource: triggerSource, progress: progress
            )
        }

        let previous = savedQueue.filter(\.needsFollowUp)
        let interrupted = previous.filter {
            installedApps[$0.appID] != nil && ($0.state == .unknown || $0.state == .running)
        }
        // Revisit a pending installation through its own transaction check.
        // Other interrupted shortcut work can resume through profile-only renewal.
        let safeToResume = Set(interrupted.compactMap { item -> UUID? in
            guard let app = installedApps[item.appID] else { return nil }
            if !app.isSeal, !app.usesImportedSigningCertificate,
               app.pendingSignedSnapshot?.installAttemptID != nil { return item.appID }
            guard item.shortcutRoundID != nil, app.pendingSignedSnapshot == nil,
                  ProfileOnlyRenewalPolicy.hasPersistedTargetsForRenewal(app) else { return nil }
            return item.appID
        })
        let unverified = interrupted.filter { !safeToResume.contains($0.appID) }
        let unverifiedIDs = Set(unverified.map(\.appID))
        queue.removeAll { unverifiedIDs.contains($0.appID) }

        // A shortcut round accounts for the entire installed roster. Pending
        // installation results still need manual verification, but must be counted.
        queue.append(contentsOf: unverified.map { item in
            RefreshQueueItem(
                id: item.id, appID: item.appID, accountID: nil, state: .unknown,
                requiresActionReason: "上次续签或安装仍待确认，请先在 Seal 核对。"
            )
        })
        let now = Date()
        for index in queue.indices where queue[index].state != .unknown {
            queue[index].shortcutStartedAt = now
            queue[index].shortcutRoundID = shortcutRoundID
        }
        return try await run(queue: queue, triggerSource: triggerSource, progress: progress)
    }

    /// 预测式后台续签（2026-10-03）：只处理「窗口内会过期」的，不每轮全量。
    ///
    /// 窗口自适应（见 `PredictiveRenewalPolicy.backgroundWindow`）：快捷指令每天跑时
    /// 48h；低频触发时自动放宽到接近全量，避免「上周没到期被跳过、这周已过期」。
    /// 手动「续签全部」走 `refreshAll`（全量），**不受影响**。
    ///
    /// `lastPredictiveRun` 只在成功跑完一轮后更新 —— 失败/抛错时保持旧值，
    /// 下一轮窗口更大（包含更多应用），天然自愈。
    func refreshPredictive(
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        let apps = try await appStore.fetchAll()
        let now = Date()
        let window = PredictiveRenewalPolicy.backgroundWindow(
            lastRun: Self.lastPredictiveRun,
            now: now
        )
        let queue = try await makeQueue(apps: apps, predictiveWindow: window)
        let result = try await run(queue: queue, triggerSource: .background, progress: progress)
        if result.canAdvancePredictiveWindow {
            Self.lastPredictiveRun = now
        }
        try? await logStore?.append(
            category: .renewal,
            level: .info,
            message: "后台预测式续签：窗口 \(Int(window / 3600)) 小时，本轮纳入 \(result.total) 个应用",
            code: "SEAL-RENEW-028"
        )
        return result
    }

    /// 上一次后台预测式续签跑完的时间（UserDefaults 持久化，进程重启不丢）。
    private static let lastPredictiveRunKey = "seal.predictive.lastRenewalRun"
    private static var lastPredictiveRun: Date? {
        get {
            let raw = UserDefaults.standard.double(forKey: lastPredictiveRunKey)
            return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
        }
        set {
            if let date = newValue {
                UserDefaults.standard.set(date.timeIntervalSince1970, forKey: lastPredictiveRunKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lastPredictiveRunKey)
            }
        }
    }

    /// 续签轮次号（UserDefaults 持久化，进程重启不丢）。
    /// 日志轮次头"第 N 轮"用。只增不减。
    private static let roundNumberKey = "seal.renewal.roundNumber"
    private static let roundNumberLock = NSLock()
    static func nextRoundNumber() -> Int {
        roundNumberLock.withLock {
            let n = UserDefaults.standard.integer(forKey: roundNumberKey) + 1
            UserDefaults.standard.set(n, forKey: roundNumberKey)
            return n
        }
    }

    /// 只重试上一轮失败的应用，避免对已成功应用重复签名/上传/安装。
    func refreshFailedItems(
        appIDs: [UUID],
        triggerSource: RenewalTriggerSource = .manual,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        try await refresh(appIDs: appIDs, triggerSource: triggerSource, progress: progress)
    }

    /// 指定应用的续签入口。单项续签、失败项重试与“全部续签”都复用同一规划、排序、
    /// 持久化与 Seal-last 结算规则；调用方只决定选择哪几项。
    func refresh(
        appIDs: [UUID],
        triggerSource: RenewalTriggerSource = .manual,
        roundID: UUID = UUID(),
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        let apps = try await appStore.fetchAll()
        let selectedIDs = Set(appIDs)
        var queue = try await makeQueue(apps: apps).filter { selectedIDs.contains($0.appID) }
        for index in queue.indices { queue[index].resultRoundID = roundID }
        return try await run(queue: queue, triggerSource: triggerSource, progress: progress)
    }

    /// 启动恢复：把上一轮被中断留下的 `running` 项降级为 `unknown`。
    ///
    /// 进程被杀（崩溃 / 被系统回收 / **自己替换自己**）时正在跑的项，签名+安装可能已落地、
    /// 也可能只做了一半，**既不能当成功也不能当失败**。不做这一步它就会永久停在 `running`：
    /// 既不在失败列表（不会被重试），也不是 `completed`（不会被清理）。
    ///
    /// ⚠️ 但**已经拿到结论的项不许降级**：Seal 自替换时那一项的结果已经写进持久化载荷了，
    /// 盲目降级会让日志报假警报、队列留幽灵条目，而结果抽屉同时显示成功。
    /// 调用方负责把已知结论传进来（见 `AppsViewModel.recoverInterruptedQueueIfNeeded`）。
    ///
    /// - Parameter settled: 已经从持久化载荷拿到结论的项（appID → 状态）。
    @discardableResult
    func recoverInterruptedQueue(
        settled: [UUID: RefreshQueueItem.State] = [:],
        settledRoundID: UUID? = nil
    ) async throws -> RefreshQueueStore.RecoveryOutcome {
        guard !isRunningRound else { return .init() }
        return try await queueStore.recoverInterrupted(settled: settled, settledRoundID: settledRoundID)
    }

    /// 本轮结束后仍需处理的项（失败 / 未执行 / 结果未知），保持持久化顺序。
    func outstandingQueueItems() async throws -> [RefreshQueueItem] {
        try await queueStore.outstanding()
    }

    func acknowledgeShortcutResult(roundID: UUID) async throws {
        try await queueStore.removeCompleted(shortcutRoundID: roundID)
    }

    private func makeQueue(apps: [AppRecord], predictiveWindow: TimeInterval? = nil) async throws -> [RefreshQueueItem] {
        let fallbackAccountID: UUID?
        if let provider = defaultAccountIDProvider {
            fallbackAccountID = await provider()
        } else {
            fallbackAccountID = nil
        }
        let allAccounts: [AppleAccountRecord]
        if let provider = accountsProvider {
            allAccounts = await provider()
        } else {
            allAccounts = []
        }
        return planner.makeQueue(
            apps: apps,
            fallbackAccountID: fallbackAccountID,
            accounts: allAccounts,
            includeSeal: ProvisioningProfileReader.runningSealDistribution == nil,
            predictiveWindow: predictiveWindow
        )
    }

    private func run(
        queue: [RefreshQueueItem],
        retaining retainedItems: [RefreshQueueItem] = [],
        resumedRoundID: UUID? = nil,
        triggerSource: RenewalTriggerSource,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        guard !isRunningRound else {
            throw ImportFailure(
                title: "续签正在进行",
                reason: "当前续签完成后才能开始下一轮。",
                recovery: "等待当前续签完成",
                code: "SEAL-OP-001"
            )
        }
        isRunningRound = true
        defer {
            unavailableKeyAccounts.removeAll()
            isRunningRound = false
        }
        renewalExecutionPaths.removeAll()
        let apps = try await appStore.fetchAll()
        let appsByID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        let queuedApps = queue.compactMap { appsByID[$0.appID] }
        await progress(.prepared(apps: queuedApps))
        if let resumedRoundID {
            let alreadyCompleted = retainedItems.map { item in
                let app = appsByID[item.appID]
                return BatchRefreshSession.Item(
                    id: item.appID, name: app?.displayName ?? "已核验应用",
                    isSeal: app?.isSeal == true, state: .completed
                )
            }
            await progress(.resumedShortcut(roundID: resumedRoundID, completed: alreadyCompleted))
        }
        try await queueStore.replace(with: queue + retainedItems)
        return try await RenewalCertificateRound.$current.withValue(RenewalCertificateRound()) {
            if triggerSource != .manual {
                return try await BackgroundRenewalAnisette.$current.withValue(BackgroundRenewalAnisette()) {
                    try await process(queue: queue, retainedItems: retainedItems, triggerSource: triggerSource, progress: progress)
                }
            }
            return try await process(queue: queue, retainedItems: retainedItems, triggerSource: triggerSource, progress: progress)
        }
    }

    /// Retry only classified transient network errors. Authentication, certificate,
    /// storage and package failures need an explicit recovery action. Installation
    /// already has its own retry budget; do not multiply it by resigning the app.
    ///
    /// 🔴 **设备通道的瞬时失败也算可重试**（2026-09-26 构建 53 真机）：
    /// 后台触发的那一轮两项都以 `Minimuxer.MinimuxerError 1`（`NoConnection`）失败，
    /// 而同一构建、几分钟前的前台续签 2/2 成功 —— 那是**通道抖动**，不是记录有问题。
    /// 旧行为把它当成终态错误 ⇒ 整轮白做、用户必须手动再点一次。
    ///
    /// ⚠️ 这一条必须**排在网络错误判定之前**：通道错误的 `NSError` 域是
    /// `Minimuxer.MinimuxerError`，`AppleServiceFailurePolicy.isNetworkError` 认不出来。
    nonisolated static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if AppleServiceFailurePolicy.isAnisetteAllServersNetworkFailure(error) { return true }
        // 🔴 通道瞬时失败必须**先于** `ImportFailure` 的网络判定。安装链路把通道错误
        // **归类成带码的 `ImportFailure`**（`SEAL-INSTALL-70x` / `SEAL-VPN-001`）才抛上来，
        // 而下面那条 `SEAL-NET-` 前缀分支只认网络码 ⇒ 排到它后面等于没加
        //（构建 53 那个「通道抖动被当成终态错误」会换一层包装复现）。
        if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }
        if let failure = error as? ImportFailure {
            return failure.code == "SEAL-ANI-116" || failure.code.hasPrefix("SEAL-NET-")
        }
        return AppleServiceFailurePolicy.isNetworkError(error)
    }

    /// 批量续签的失败出口。原始异常只在这里进入分类器，避免下游按错误码或文案猜测原因。
    private func normalize(_ error: Error) -> ImportFailure {
        Self.normalizedFailure(for: error, operation: .batchRenew)
    }

    /// 纯函数，供每个续签入口使用同一份异常分类规则。
    nonisolated static func normalizedFailure(
        for error: Error,
        operation: FailureOperation
    ) -> ImportFailure {
        FailureClassifier.classify(
            error,
            operation: operation,
            origin: .signing
        )
    }

    /// 单项续签的结果（并行聚合用）。
    private enum ProcessItemOutcome: Sendable {
        case succeeded
        case failed
        case needsAction
        case awaitingConfirmation
    }

    private func process(
        queue: [RefreshQueueItem],
        retainedItems: [RefreshQueueItem],
        triggerSource: RenewalTriggerSource,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> BatchRefreshResult {
        let total = retainedItems.count + queue.count
        await progress(.started(total: total))
        guard total > 0 else {
            return BatchRefreshResult(total: 0, succeeded: 0, failed: 0, needsAction: 0, awaitingConfirmation: 0)
        }

        // 路径信号是「本轮」的临时状态（2026-10-08 问题6）：不清空的话，第二轮会读到
        // 第一轮的旧值，把"需自替换确认"误判成"普通成功"。
        renewalExecutionPaths.removeAll()

        // Date 仅供日志显示；耗时单独用单调时钟测量，避免系统校时影响计数。
        let roundStartUptime = ProcessInfo.processInfo.systemUptime
        let roundStart = (retainedItems + queue).compactMap(\.shortcutStartedAt).min() ?? Date()
        let roundNumber = Self.nextRoundNumber()
        async let usedWiFi = DeviceTunnelLink.hasUsableWiFi()
        let allowsShortcutAppReinstall = triggerSource == .shortcut ? await usedWiFi : false

        // 优先复用已验证的配对身份，连接检查推迟到写描述文件或安装之前。
        let batchDeviceIdentifier: String?
        if queue.contains(where: \.isExecutable) {
            let readinessStart = ContinuousClock.now
            var readinessAttempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    batchDeviceIdentifier = try await signingCoordinator.ensureChannelReadyForBatch()
                    break
                } catch {
                    readinessAttempt += 1
                    guard DeviceChannelTransientPolicy.isTransientChannelFailure(error),
                          RenewalExecutionPolicy.mayRetry(failures: readinessAttempt, elapsed: readinessStart.duration(to: .now)),
                          await SigningCoordinator.canContinueCurrentRound() else { throw error }
                    try await Task.sleep(for: .seconds(min(readinessAttempt, 5) * 2))
                    await signingCoordinator.clearRenewalChannelFailureCooldown()
                }
            }
        } else {
            batchDeviceIdentifier = nil
        }

        // ── 并行续签（2026-10-04）──
        //
        // 每项耗时的大头是 Apple Portal 网络 I/O（取描述文件），多项并行；
        // 设备注入由 `ProfileOnlyProvisioningProfileInstaller` 在 actor 内串行排队，
        // `misagent` 同一时间仍只有一项在写。
        //
        // Apple may invalidate the profile-only path after the batch starts.
        // Always run Seal after the other items have settled.
        let apps = try await appStore.fetchAll()
        let appsByID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        var parallelItems: [RefreshQueueItem] = []
        var serialLastItems: [RefreshQueueItem] = []
        for item in queue {
            if appsByID[item.appID]?.isSeal == true {
                serialLastItems.append(item)
            } else {
                parallelItems.append(item)
            }
        }
        // 原队列下标：日志里的「第 i/N 项」与串行时一致，不因并行重排。
        let offsetsByAppID = Dictionary(
            uniqueKeysWithValues: queue.enumerated().map { ($1.appID, $0 + retainedItems.count) }
        )

        var succeeded = retainedItems.count
        var failed = 0
        var needsAction = 0
        var awaitingConfirmation = 0
        // 轮次明细：按原队列顺序收集，供轮次总结日志用。
        // 并行完成顺序不定，用 offset 排序还原。
        var roundItems: [(offset: Int, item: RenewalRoundItem)] = []
        for (offset, item) in retainedItems.enumerated() {
            let app = appsByID[item.appID]
            roundItems.append((offset, RenewalRoundItem(
                appName: app?.displayName ?? "已核验应用",
                outcome: .succeeded,
                duration: 0,
                profileExpirationDate: app?.expiryDate ?? app?.provisioningProfileExpirationDate,
                failureCode: nil, failureReason: nil, failureRecovery: nil
            )))
        }

        // Prepare Seal's profile alongside ordinary apps, but never run its device
        // write/self replacement until the other items have settled.
        var selfPreparations: [UUID: Task<SigningCoordinator.PreparedRenewalProfile?, Error>] = [:]
        for item in serialLastItems {
            guard item.isExecutable, let app = appsByID[item.appID], app.isSeal else { continue }
            selfPreparations[item.appID] = Task { [signingCoordinator] in
                try await signingCoordinator.prepareSealProfileForRenewal(app: app, expectedDeviceIdentifier: batchDeviceIdentifier)
            }
        }
        defer { selfPreparations.values.forEach { $0.cancel() } }

        // 常规项并行：Portal 准备并发跑，注入在 actor 内排队。
        // 有一项抛关键错误（队列持久化失败 / 取消）时整组取消，与串行语义一致。
        //
        // ⚠️ 计数不用本地 `func tally`：Swift 6 下 actor 方法里的本地函数是
        // actor-isolated 闭包，捕获 `succeeded` 等变量会被判数据竞态。
        // 直接在循环里 switch 内联。
        try await withThrowingTaskGroup(of: (Int, ProcessItemOutcome, RenewalRoundItem).self) { group in
            for item in parallelItems {
                let offset = offsetsByAppID[item.appID] ?? 0
                group.addTask {
                    let (outcome, roundItem) = try await self.processItem(
                        item: item,
                        offset: offset,
                        total: total,
                        appsByID: appsByID,
                        batchDeviceIdentifier: batchDeviceIdentifier,
                        allowsFullReinstall: triggerSource == .manual
                            || (allowsShortcutAppReinstall && appsByID[item.appID]?.isSeal == false),
                        progress: progress
                    )
                    return (offset, outcome, roundItem)
                }
            }
            for try await (offset, outcome, roundItem) in group {
                switch outcome {
                case .succeeded: succeeded += 1
                case .failed: failed += 1
                case .needsAction: needsAction += 1
                case .awaitingConfirmation: awaitingConfirmation += 1
                }
                roundItems.append((offset: offset, item: roundItem))
            }
        }

        var finalTotal = total
        if triggerSource == .manual, awaitingConfirmation == 0, serialLastItems.isEmpty,
           let seal = apps.first(where: { $0.isSeal && $0.belongsInInstalledList && !$0.usesImportedSigningCertificate }),
           let accountID = try await signingCoordinator.deferredSealCertificateRecoveryAccount(
               for: seal, accountIDs: queue.compactMap(\.accountID)
           ) {
            var item = RefreshQueueItem(appID: seal.id, accountID: accountID)
            item.resultRoundID = queue.first?.settlementRoundID
            try await queueStore.appendIfAbsent(item)
            serialLastItems.append(item)
            finalTotal += 1
            await progress(.addedCertificateRecovery(seal))
        }
        // Seal can still renew via profiles while an ordinary installation awaits confirmation.
        for item in serialLastItems {
            try Task.checkCancellation()
            let offset = offsetsByAppID[item.appID] ?? total
            let (outcome, roundItem) = try await processItem(
                item: item,
                offset: offset,
                total: finalTotal,
                appsByID: appsByID,
                batchDeviceIdentifier: batchDeviceIdentifier,
                allowsFullReinstall: triggerSource == .manual && awaitingConfirmation == 0,
                preparedProfileTask: selfPreparations[item.appID],
                progress: progress
            )
            switch outcome {
            case .succeeded: succeeded += 1
            case .failed: failed += 1
            case .needsAction: needsAction += 1
            case .awaitingConfirmation: awaitingConfirmation += 1
            }
            roundItems.append((offset: offset, item: roundItem))
        }

        do {
            if awaitingConfirmation == 0, triggerSource != .shortcut { try await queueStore.removeCompleted() }
        } catch {
            throw Self.queuePersistenceFailure(
                reason: "已完成的续签任务未能从队列中清理。",
                code: "SEAL-RENEW-QUEUE-005"
            )
        }

        // ── 轮次总结日志（双层呈现的人话层）──
        // 按原队列顺序排好，拼字符串在后台做，不增加续签耗时。
        // 技术层（诊断码/逐项日志）已由各处的 SEAL-RENEW-020/503 等单独记录，
        // 这里只写人话总结；导出时两者同源（SealLogStore）。
        let roundDuration = max(0, ProcessInfo.processInfo.systemUptime - roundStartUptime)
        let roundEnd = Date()
        let sortedItems = roundItems.sorted { $0.offset < $1.offset }.map(\.item)
        let summary = RenewalRoundSummary(
            roundNumber: roundNumber,
            triggerSource: triggerSource,
            operation: .batchRenewal,
            startedAt: roundStart,
            endedAt: roundEnd,
            items: sortedItems,
            measuredDuration: roundDuration,
            networkRoute: await usedWiFi ? .wifi : nil
        )
        let hasFailure = summary.failedCount > 0 || summary.needsActionCount > 0
        let operationResult: SealLogEntry.OperationResult
        if summary.awaitingCount > 0 {
            operationResult = .notFinal
        } else if hasFailure {
            operationResult = .failure
        } else {
            operationResult = .success
        }
        try? await logStore?.append(
            category: .renewal,
            level: hasFailure ? .warning : .info,
            message: summary.humanReadableMessage(),
            code: "SEAL-RENEW-ROUND",
            operationResult: operationResult,
            operationSummary: summary
        )

        return BatchRefreshResult(
            total: finalTotal,
            succeeded: succeeded,
            failed: failed,
            needsAction: needsAction,
            awaitingConfirmation: awaitingConfirmation
        )
    }

    /// 单项续签（可并行）。从旧 `process()` 的串行循环体抽取，
    /// 逻辑逐行一致，只把 `continue` 换成 `return` 对应的结果。
    ///
    /// ⚠️ 路径信号按 `appID` 隔离（`renewalExecutionPaths[item.appID]`）：
    /// 并行时上一项的 `.profileOnly` 绝不能泄漏到下一项
    ///（泄漏的后果是 Seal 那一项被误记成成功，而它其实换了进程）。
    private func processItem(
        item: RefreshQueueItem,
        offset: Int,
        total: Int,
        appsByID: [UUID: AppRecord],
        batchDeviceIdentifier: String?,
        allowsFullReinstall: Bool,
        preparedProfileTask: Task<SigningCoordinator.PreparedRenewalProfile?, Error>? = nil,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> (outcome: ProcessItemOutcome, roundItem: RenewalRoundItem) {
        guard item.isExecutable,
              let accountID = item.accountID,
              let operationCoordinator else {
            return try await processRenewalItem(
                item: item,
                offset: offset,
                total: total,
                appsByID: appsByID,
                batchDeviceIdentifier: batchDeviceIdentifier,
                allowsFullReinstall: allowsFullReinstall,
                preparedProfileTask: preparedProfileTask,
                progress: progress
            )
        }
        let leaseWaitStart = ContinuousClock.now
        guard let lease = await operationCoordinator.beginWaiting(
            .renewing,
            appID: item.appID,
            accountID: accountID
        ) else {
            throw CancellationError()
        }
        let leaseWait = leaseWaitStart.duration(to: .now)
        if leaseWait >= .milliseconds(250) {
            try? await logStore?.append(
                category: .renewal,
                message: "批量续签：第 \(offset + 1)/\(total) 项等待操作权限 \(leaseWait.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))"
            )
        }
        do {
            let result = try await processRenewalItem(
                item: item,
                offset: offset,
                total: total,
                appsByID: appsByID,
                batchDeviceIdentifier: batchDeviceIdentifier,
                allowsFullReinstall: allowsFullReinstall,
                preparedProfileTask: preparedProfileTask,
                progress: progress
            )
            await operationCoordinator.end(lease)
            return result
        } catch {
            await operationCoordinator.end(lease)
            throw error
        }
    }

    private func processRenewalItem(
        item: RefreshQueueItem,
        offset: Int,
        total: Int,
        appsByID: [UUID: AppRecord],
        batchDeviceIdentifier: String?,
        allowsFullReinstall: Bool,
        preparedProfileTask: Task<SigningCoordinator.PreparedRenewalProfile?, Error>?,
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void
    ) async throws -> (outcome: ProcessItemOutcome, roundItem: RenewalRoundItem) {
        try Task.checkCancellation()
        // 单项计时使用单调时钟；Date 只负责日志时间戳。
        let itemStartUptime = ProcessInfo.processInfo.systemUptime
        // ── App 记录透传（性能优化 2026-10-04）──
        // process() 轮次开始时已查一次全表建字典，这里直接取，省 8N+3 次 CoreData 查询。
        // 重试时按需单条刷新（记录可能被改写）。
        var cachedApp = appsByID[item.appID]
        // App 名：轮次总结人话层用。查不到时用占位，不阻塞流程。
        let appName = cachedApp?.displayName ?? "未知应用"

        // 本轮不执行的项（缺可用账号等）。**不静默跳过**：计入 needsAction，
        // 并复用失败条目的呈现把原因摊给用户 —— 否则「批量续签完成」会掩盖
        // 「有应用根本没被处理」这个事实。
        guard item.isExecutable, let accountID = item.accountID else {
            let failure = Self.requiresActionFailure(reason: item.requiresActionReason)
            await emitFailure(
                progress: progress,
                offset: offset,
                total: total,
                item: item,
                failure: failure
            )
            let roundItem = RenewalRoundItem(
                appName: appName,
                outcome: .needsAction,
                duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                profileExpirationDate: nil,
                failureCode: failure.code,
                failureReason: failure.reason,
                failureRecovery: failure.recovery
            )
            return (.needsAction, roundItem)
        }

        guard let batchDeviceIdentifier else {
            // An executable item always passes the shared device check first.
            throw Self.normalizedFailure(
                for: NSError(domain: DeviceChannelTransientPolicy.minimuxerErrorDomain, code: 0),
                operation: .batchRenew
            )
        }
        // 先确认记录存在；具体最新状态在每次尝试时重新读取（失败可能已改写 Bundle ID/证书）
        guard cachedApp != nil else {
            // 本地记录确实不存在，无法续签
            let failure = Self.missingRenewalRecordFailure()
            try? await queueStore.markFailed(appID: item.appID, errorCode: failure.code)
            await emitFailure(progress: progress, offset: offset, total: total, item: item, failure: failure)
            let roundItem = RenewalRoundItem(
                appName: appName,
                outcome: .failed,
                duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                profileExpirationDate: nil,
                failureCode: failure.code,
                failureReason: failure.reason,
                failureRecovery: failure.recovery
            )
            return (.failed, roundItem)
        }

        let renewalRoundID = item.settlementRoundID ?? item.id
        let retryWindow = ContinuousClock.now
        var lastError: Error?
        var updatedRecord: AppRecord?

        var attempt = 0
        while true {
            try Task.checkCancellation()
            if unavailableKeyAccounts.contains(accountID) {
                lastError = CredentialRecoveryPolicy.unavailableKeyFailure(operation: .batchRenew)
                break
            }
            attempt += 1
            // 每次尝试都重新读取最新记录：首轮用透传的字典，重试按需单条刷新。
            if attempt > 1 {
                cachedApp = (try? await appStore.fetchAll())?.first(where: { $0.id == item.appID })
            }
            guard let app = cachedApp else {
                lastError = Self.missingRenewalRecordFailure()
                break
            }
            let generation = await signingCoordinator.channelRecoveryGeneration
            do {
                try Task.checkCancellation()
                try await queueStore.markRunning(appID: item.appID)
                let latestApp = app
                let preparedProfile = try await preparedProfileTask?.value
                try Task.checkCancellation()
                try Task.checkCancellation()
                let updated = try await signingCoordinator.signAndInstall(
                    appID: item.appID,
                    accountID: accountID,
                    requestedBundleIdentifier: latestApp.mappedBundleIdentifier ?? latestApp.preferredBundleIdentifier,
                    selectedCertificateSerialNumber: nil,
                    forceResign: true,
                    allowsFullReinstall: allowsFullReinstall,
                    prevalidatedBatchDeviceIdentifier: batchDeviceIdentifier,
                    prefetchedRenewalProfile: preparedProfile,
                    // ⚠️ 证书轮换子流程也会走这个回调，而它推进的是**另一个** App 的阶段。
                    // 批量链路**刻意仍用本项的 `latestApp` 当事件主体**：批量的
                    // 「Seal 自替换 ⇒ 回主屏」由队列自己的 Seal 项驱动（Seal 恒排最后），
                    // 若在这里改用信号主体，就会在队列中段交前台、把还没跑的项全丢掉。
                    // ⇒ 只取 `update.stage`，主体保持 `latestApp`（单签链路才用信号主体）。
                    progress: { update in
                        // 自更新上传开始不代表安装成功。进程被终止时保留 running，
                        // 下次启动恢复为 unknown；不能把仍运行旧包的续签记为完成。
                        await progress(
                            .appProgress(
                                index: offset + 1,
                                total: total,
                                app: latestApp,
                                stage: update.stage
                            )
                        )
                    },
                    onRenewalExecutionPath: { path in
                        // 先记进 actor（按 appID 隔离，结算要用它判断「Seal 是否真的重新安装了自己」），
                        // 再推给界面。顺序无关紧要，但两件事都必须做。
                        await self.rememberRenewalExecutionPath(path, for: item.appID)
                        await progress(
                            .appRenewalExecutionPath(
                                index: offset + 1,
                                total: total,
                                app: latestApp,
                                path: path
                            )
                        )
                    },
                    // 上传百分比单独走 appInstallProgress：抽屉要显示真实百分比，
                    // 否则「传输中」就是一个没有分母的黑盒（2026-09-16 真机反馈）。
                    onInstallProgress: { installProgress in
                        await progress(
                            .appInstallProgress(
                                index: offset + 1,
                                total: total,
                                app: latestApp,
                                progress: installProgress
                            )
                        )
                    },
                    // 上传完成的 1.01 哨兵在这里被补发成 `.installing` 阶段事件
                    // （批量 progress 回调只承载 SigningStage，看不到 Double 哨兵）。
                    // 覆盖本轮全部应用：Seal 靠它触发自动回主页，普通 App 靠它把抽屉
                    // 文案从「传输中」推进到「安装中」，不再整段静止。
                    //
                    // 实参顺序必须与 signAndInstall 的声明一致（onInstallProgress
                    // 在 broadcastsInstallStage 之前）—— 写反了是编译错误，
                    // 而本机没有 Swift 工具链、build-package 又不编译测试 target，
                    // 只有守卫 R09 能提前拦住（2026-09-16 实际踩到一次）。
                    broadcastsInstallStage: true,
                    // 阶段内部**可数**的完成量（注册第 i / N 个 Bundle ID、取第 i / N
                    // 份描述文件）。批量抽屉的轨道用它把那两格从「按 τ 慢爬」变成
                    // 「一格一格跳」；没有它的阶段仍走估算，界面上不报百分比。
                    onWorkUnits: { units in
                        await progress(
                            .appWorkUnits(
                                index: offset + 1,
                                total: total,
                                app: latestApp,
                                units: units
                            )
                        )
                    },
                    allowsSealCertificateRecovery: false,
                    renewalRoundID: renewalRoundID
                )
                updatedRecord = updated
                lastError = nil
                break
            } catch is CancellationError {
                do {
                    if item.shortcutStartedAt != nil {
                        try await queueStore.markUnknown(appID: item.appID)
                    } else {
                        try await queueStore.markPending(appID: item.appID)
                    }
                } catch {
                    throw Self.queuePersistenceFailure(
                        reason: "取消续签后，队列状态未能保存。",
                        code: "SEAL-RENEW-QUEUE-002"
                    )
                }
                throw CancellationError()
            } catch {
                lastError = error
                if Self.isRetryable(error),
                   RenewalExecutionPolicy.mayRetry(failures: attempt, elapsed: retryWindow.duration(to: .now), limit: 2),
                   await SigningCoordinator.canContinueCurrentRound() {
                    let isChannelFailure = DeviceChannelTransientPolicy.isTransientChannelFailure(error)
                    let retryStart = ContinuousClock.now
                    try? await logStore?.append(
                        category: .renewal,
                        level: .warning,
                        message: "批量续签：第 \(offset + 1)/\(total) 项，第 \(attempt) 次尝试失败："
                            + DeviceChannelTransientPolicy.diagnostic(error),
                        code: "SEAL-RENEW-503"
                    )
                    if isChannelFailure {
                        do {
                            let recoveredDevice = try await signingCoordinator.recoverInstallChannel(
                                after: error, generation: generation, attempt: min(attempt, 3)
                            )
                            guard recoveredDevice.caseInsensitiveCompare(batchDeviceIdentifier) == .orderedSame else { break }
                        } catch is CancellationError {
                            try await queueStore.markPending(appID: item.appID)
                            throw CancellationError()
                        } catch {
                            if !(error is HardTimeout.TimeoutError), !DeviceChannelTransientPolicy.isTransientChannelFailure(error) {
                                lastError = error
                                break
                            }
                            try await Task.sleep(for: .seconds(2))
                        }
                    } else {
                        do {
                            try await Task.sleep(nanoseconds: baseRetryDelay * UInt64(min(attempt, 10)))
                        } catch is CancellationError {
                            try await queueStore.markPending(appID: item.appID)
                            throw CancellationError()
                        }
                    }
                    try? await logStore?.append(
                        category: .renewal,
                        message: "批量续签：第 \(offset + 1)/\(total) 项"
                            + (isChannelFailure ? "设备通道恢复" : "网络重试等待")
                            + "耗时 \(retryStart.duration(to: .now).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))"
                    )
                    continue
                }
                break
            }
        }

        if let updated = updatedRecord {
            // ⚠️ 「Seal 续签」**不再必然**意味着自替换（2026-09-25）：准入判据放行后，
            // Seal 与普通应用一样可以只换描述文件，**进程不受影响** ⇒ 这一项就是
            // 一个正常的成功项，不需要「留给新进程核验」。
            // 只有 `fullResign`（重新签名 + 覆盖安装自己）才会把当前进程换掉。
            // ⇒ 判据是**实际路径**，不是应用身份；用 `!= .profileOnly` 让信号缺失时
            //   退回保守行为（多等一次核验，而不是谎报成功）。
            if updated.isSeal, renewalExecutionPaths[item.appID] != .profileOnly {
                // 自替换会杀掉当前进程；只有新进程读取运行包身份并与候选相符后，
                // 才能写 completed。队列保持 running，交给启动期对账结算。
                try? await logStore?.append(
                    category: .renewal,
                    message: "批量续签：Seal 覆盖安装已提交，等待新进程核验运行包身份",
                    code: "SEAL-RENEW-027"
                )
                await progress(
                    .appAwaitingSealConfirmation(
                        index: offset + 1,
                        total: total,
                        app: updated
                    )
                )
                let roundItem = RenewalRoundItem(
                    appName: updated.displayName,
                    outcome: .awaitingConfirmation,
                    duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                    profileExpirationDate: nil,
                    failureCode: nil,
                    failureReason: nil,
                    failureRecovery: nil
                )
                return (.awaitingConfirmation, roundItem)
            }
            try await queueStore.markCompleted(appID: item.appID)
            // 逐项成功留痕（含描述文件身份）。
            //
            // 缺这条日志时，「批量续签到底成没成」在日志里**完全查不到**：
            // 批量走 `SigningCoordinator.signAndInstall`，而「续签并安装成功」
            // 只在**单签**的 `AppsViewModel.signAndInstall` 里写。
            // 2026-09-17 真机实测 —— 用户续签 LiveContainer 时界面停在「安装中」，
            // 取消后无从判断到底装没装上（实际成功了），就是因为这里静默。
            //
            // 带上描述文件 UUID + 创建/到期时间：这三个字段是**自证**用的，
            // 用户可以在应用详情页对着看，确认记录指向的就是刚申请的那一份。
            try? await logStore?.append(
                category: .renewal,
                message: "批量续签：第 \(offset + 1)/\(total) 项成功 —— \(updated.mappedBundleIdentifier ?? updated.preferredBundleIdentifier ?? updated.originalBundleIdentifier)，描述文件 \(Self.describeProfile(updated))",
                code: "SEAL-RENEW-020",
                operationResult: .success
            )
            await progress(
                .appSucceeded(
                    index: offset + 1,
                    total: total,
                    app: updated
                )
            )
            let roundItem = RenewalRoundItem(
                appName: updated.displayName,
                outcome: .succeeded,
                duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                profileExpirationDate: updated.expiryDate ?? updated.provisioningProfileExpirationDate,
                failureCode: nil,
                failureReason: nil,
                failureRecovery: nil,
                profileOnly: renewalExecutionPaths[item.appID] == .profileOnly ? true : nil
            )
            return (.succeeded, roundItem)
        } else if let lastError {
            if let failure = lastError as? ImportFailure,
               MinimuxerInstallChannel.isWaitingForInstallResult(failure),
               let app = cachedApp {
                if app.isSeal {
                    await progress(.appAwaitingSealConfirmation(index: offset + 1, total: total, app: app))
                } else {
                    let record = try? await appStore.fetchAll().first(where: { $0.id == app.id })
                    let attemptID = record?.pendingSignedSnapshot?.installAttemptID
                    if attemptID != nil, record?.pendingSignedSnapshot?.renewalRoundID != renewalRoundID {
                        // A late callback can settle the old install, never this new request.
                        let reason = "上一次安装仍在等待设备确认，确认后请重新续签。"
                        let blocked = Self.requiresActionFailure(reason: reason)
                        try await queueStore.markRequiresAction(appID: item.appID, reason: reason)
                        await emitFailure(progress: progress, offset: offset, total: total, item: item, failure: blocked)
                        return (.needsAction, RenewalRoundItem(
                            appName: app.displayName, outcome: .needsAction,
                            duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                            profileExpirationDate: nil, failureCode: blocked.code,
                            failureReason: blocked.reason, failureRecovery: blocked.recovery
                        ))
                    }
                    try await queueStore.markAwaitingInstallation(appID: item.appID, attemptID: attemptID)
                    await progress(.appAwaitingInstallationConfirmation(
                        index: offset + 1, total: total, app: app, attemptID: attemptID
                    ))
                    NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                }
                return (.awaitingConfirmation, RenewalRoundItem(
                    appName: app.displayName,
                    outcome: .awaitingConfirmation,
                    duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                    profileExpirationDate: nil,
                    failureCode: nil,
                    failureReason: nil,
                    failureRecovery: nil
                ))
            }
            // 重试用尽，判失败
            let failure = normalize(lastError)
            if failure.code == CredentialRecoveryPolicy.unavailableKeyCode,
               unavailableKeyAccounts.insert(accountID).inserted {
                try? await logStore?.append(
                    category: .account, level: .warning,
                    message: "账号主存未命中，加密备份的解密钥匙不可用。本轮暂停该账号续签，保留原备份。",
                    code: failure.code
                )
            }
            if failure.condition == .unexpected {
                try? await logStore?.append(
                    category: .renewal, level: .error,
                    message: "应用续签失败：\(ErrorDiagnosticFormatter.diagnostic(for: lastError))",
                    code: failure.code
                )
            }
            do {
                try await queueStore.markFailed(
                    appID: item.appID,
                    errorCode: failure.code
                )
            } catch {
                throw Self.queuePersistenceFailure(
                    reason: "续签失败状态未能写入队列。",
                    code: "SEAL-RENEW-QUEUE-003"
                )
            }
            await emitFailure(progress: progress, offset: offset, total: total, item: item, failure: failure)
            let roundItem = RenewalRoundItem(
                appName: appName,
                outcome: .failed,
                duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
                profileExpirationDate: nil,
                failureCode: failure.code,
                failureReason: failure.reason,
                failureRecovery: failure.recovery
            )
            return (.failed, roundItem)
        }
        // 走到这里说明循环被 `break` 打断但既无成功也无错误（记录中途消失）——
        // 按失败计，避免静默丢项（`SEAL-RENEW-009` 的计数分桶要求总数对得上）。
        let roundItem = RenewalRoundItem(
            appName: appName,
            outcome: .failed,
            duration: max(0, ProcessInfo.processInfo.systemUptime - itemStartUptime),
            profileExpirationDate: nil,
            failureCode: "SEAL-RENEW-404",
            failureReason: "续签时未找到这个应用的本地记录，它可能已被删除。",
            failureRecovery: "重新导入 IPA 并签名安装"
        )
        return (.failed, roundItem)
    }

    /// `requiresAction` 项使用的错误码。
    ///
    /// UI 靠它把「本轮未执行」与「尝试后失败」分开计数：前者下一步是去补前置条件
    /// （例如添加账号），后者才是重试。混在一起会让用户以为「重试就能好」。
    static let requiresActionCode = "SEAL-RENEW-006"

    /// `requiresAction` 项复用失败条目的呈现，但错误码独立、文案必须是可执行引导。
    private static func requiresActionFailure(reason: String?) -> ImportFailure {
        ImportFailure(
            title: "本轮未执行，需要先处理",
            reason: reason ?? "该应用缺少续签所需的前置条件。",
            recovery: "按上述说明处理后重新续签",
            code: requiresActionCode
        )
    }

    /// 队列项所指向的本地记录已不存在，重试同一个 UUID 没有意义；必须重新导入来源 IPA。
    private static func missingRenewalRecordFailure() -> ImportFailure {
        ImportFailure(
            title: "无法续签应用",
            reason: "续签时未找到这个应用的本地记录，它可能已被删除。",
            recovery: "重新导入 IPA 并签名安装",
            code: "SEAL-RENEW-404",
            condition: .unexpected,
            action: .reimportIPA,
            retryDisposition: .manual,
            operation: .batchRenew,
            origin: .unknown
        )
    }

    /// 描述文件身份的**自证串**：UUID + 创建时间 + 到期时间。
    ///
    /// 为什么这三个字段必须进日志：`SEAL-RENEW-020` 要回答的是
    /// 「这次续签到底给我换了一份**新的**描述文件吗，还是只是重签了旧的那份」。
    /// 只写「成功」两个字回答不了 —— 用户 2026-09-17 的困惑正是这个。
    /// 有了创建时间，日志本身就能自证：创建时间 ≈ 本次续签时刻 ⇒ 是新申请的；
    /// 创建时间是几天前 ⇒ 复用了旧的（此时到期日会明显偏早，需要留意）。
    ///
    /// 用 ISO8601 而不是本地化格式：导出日志后要能直接和 Apple 门户返回的时间对上。
    ///
    /// 非 private：它是这条日志里**唯一可测的纯函数**，行为由
    /// `RenewalCoordinatorLogTests` 钉住。源码断言只能证明「日志里有这个字段」，
    /// 证明不了它真的把 UUID 与时间写了出来。
    static func describeProfile(_ record: AppRecord) -> String {
        let uuid = record.provisioningProfileUUID ?? "未知"
        let created = record.provisioningProfileCreationDate
            .map { SealLogTextFormatter.diagnosticTimestamp($0) } ?? "未知"
        let expires = record.provisioningProfileExpirationDate
            .map { SealLogTextFormatter.diagnosticTimestamp($0) } ?? "未知"
        return "\(uuid)（创建 \(created)，到期 \(expires)）"
    }

    /// 失败后重新读取一次最新应用记录、**落一条日志**、再推送失败事件。
    ///
    /// 🔴 **日志那一步是 2026-09-24 补的**：原来这里只推 UI 事件 ⇒ 真机日志里
    /// 「批量续签完成：共 3，成功 1，失败 2」之后**什么都没有**，失败的是谁、为什么，
    /// 全查不出来 —— 而逐项**成功**早就有 `SEAL-RENEW-020`。
    /// 排障时手上只有日志，日志里却没有结论，等于没有失败信息（构建 33 第二轮实证）。
    ///
    /// 文案用「未成功」而不是「失败」：这条路径同时服务 `failed`（试过了没成）
    /// 与 `needsAction`（没试，缺前置条件）两种项，后者说「失败」会误导 ——
    /// 两者由 `failure.code` 区分（`needsAction` 走 `requiresActionCode`）。
    private func emitFailure(
        progress: @escaping @Sendable (BatchRefreshEvent) async -> Void,
        offset: Int,
        total: Int,
        item: RefreshQueueItem,
        failure: ImportFailure
    ) async {
        let currentApps = (try? await appStore.fetchAll()) ?? []
        let app = currentApps.first(where: { $0.id == item.appID })
        try? await logStore?.append(
            category: .renewal,
            level: .error,
            message: "批量续签：第 \(offset + 1)/\(total) 项未成功 —— \(app?.name ?? "记录已不存在")，[\(failure.code)] \(failure.title)：\(failure.reason)",
            code: "SEAL-RENEW-030",
            operationResult: failure.code == Self.requiresActionCode ? .notFinal : .failure
        )
        if let app {
            await progress(
                .appFailed(
                    index: offset + 1,
                    total: total,
                    app: app,
                    accountID: item.accountID,
                    failure: failure
                )
            )
        }
    }

    private static func queuePersistenceFailure(reason: String, code: String) -> ImportFailure {
        ImportFailure(
            title: "续签队列异常",
            reason: reason,
            recovery: "检查本机存储后重试",
            code: code
        )
    }

}
