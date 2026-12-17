import Foundation

/// 独立的维护作业：把原本挂在**读取路径**上的写操作收敛到一处，并统一加空闲租约。
///
/// 为什么顺序不能变：
/// 1. **记录恢复**（导入事务恢复 + 缺失记录补建）必须最先 —— 后面几步都依赖 DB 与文件已对齐。
/// 2. **Seal 自身注册**会重写 Seal 自己的应用目录，属于覆盖写操作。
/// 3. **孤儿文件清理**删的是本地文件。
/// 4. **旧描述文件清理**删的是设备端 profile，依赖前三步已把记录修正到位（保留集合来自记录），
///    所以放最后。
///
/// 每一步前后都检查 `MaintenanceGate.shouldAbort`：用户一旦开始签名 / 安装 / 续签，
/// 作业立即停止，并且**不再进入后续步骤**（尤其是删除）。
///
/// 另见 `MaintenanceGate` 的说明：维护作业永远不阻塞用户操作，非空闲就跳过本轮。
@MainActor
final class AppMaintenanceJob {
    /// 一轮维护的产出。分开记录「本地文件」与「设备 profile」两类删除，
    /// 便于在日志里区分「没清干净」到底是哪一类没跑。
    struct MaintenanceReport: Equatable, Sendable {
        var orphans: OrphanSweepReport
        /// 未接线 / 记录读取失败时是带 `skipped-*` stage 的空摘要，而不是 nil ——
        /// 「为什么一份都没删」必须留在结果里，不能只靠猜。
        var profiles: ProfileCleanupSummary
        /// 记录恢复里「设备端扫回」那一步的结果。同样带 `stage`，
        /// 「一条都没补」与「根本没扫」必须分得开。
        var recovered = InstalledRecordRecoverySummary()
    }

    enum Outcome: Equatable {
        /// 非空闲，本轮完全没动（没有写入、没有删除）。
        case skipped
        case completed(MaintenanceReport)
        /// 中途发现前台操作启动，已停止；`stage` 记录停在哪一步。
        case aborted(stage: String, reason: String)
        case failed(ImportFailure)
    }

    enum RecordRecoveryAttempt {
        case skipped
        case completed(changed: Bool)
        case unavailable
        case aborted
        case failed(changed: Bool)
    }

    private let sessionStart = Date()
    private let gate: any MaintenanceLeasing
    private let appStore: any AppStore
    private let fileStore: AppFileStore
    private let recovery: AppRecordRecovery?
    private let selfAppRegistrarTask: Task<SelfAppRegistrar?, Never>?
    private let logStore: SealLogStore?
    private let profileSweeper: (any StaleProfileSweeping)?
    private(set) var hasActiveWork = false
    var onWorkEnded: (() -> Void)?

    init(
        gate: any MaintenanceLeasing,
        appStore: any AppStore,
        fileStore: AppFileStore,
        recovery: AppRecordRecovery?,
        selfAppRegistrarTask: Task<SelfAppRegistrar?, Never>?,
        logStore: SealLogStore?,
        profileSweeper: (any StaleProfileSweeping)? = nil
    ) {
        self.gate = gate
        self.appStore = appStore
        self.fileStore = fileStore
        self.recovery = recovery
        self.selfAppRegistrarTask = selfAppRegistrarTask
        self.logStore = logStore
        self.profileSweeper = profileSweeper
    }

    /// Seal 自注册：**不受空闲门禁限制**，启动时无条件调用。
    ///
    /// 自安装重启后，记录里的版本/指纹落后于正在运行的包，"有新版本待安装"
    /// 标签会一直挂着。之前这段逻辑藏在 `run()` 里，而 `run()` 被
    /// `runMaintenanceIfIdle()` 的空闲检查挡掉，导致标签不消失，必须手动
    /// 切页才刷掉。现在摘出来单独跑，幂等且快（无变化时直接返回）。
    func syncSelfRecord(postNotification: Bool = true) async {
        guard let selfAppRegistrar = await selfAppRegistrarTask?.value else { return }
        // 首屏仅做本机对账，设备清理另取空闲租约。
        do {
            try await selfAppRegistrar.ensureRegistered()
            if postNotification {
                NotificationCenter.default.post(name: .sealSelfRecordUpdated, object: nil)
            }
        } catch {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "Seal 自身记录同步失败：\(error.localizedDescription)",
                code: "SEAL-SELF-001"
            )
        }
    }

    func run() async -> Outcome {
        guard let token = gate.tryAcquire() else { return .skipped }
        hasActiveWork = true
        defer { finish(token) }

        // ── 1. 记录恢复 ────────────────────────────────────────────────
        let recoveryResult = await performRecordRecovery(token: token)
        let recoverySummary: InstalledRecordRecoverySummary
        switch recoveryResult {
        case .completed(let summary):
            recoverySummary = summary
        case .aborted(let stage, let reason):
            return .aborted(stage: stage, reason: reason)
        case .failed(let failure):
            return .failed(failure)
        }

        // ── 2. Seal 自身注册已移至 `ensureSelfRegistered()`，启动时无条件调用，
        // 不再受空闲门禁限制。此处不再重复执行。

        // ── 3+4. 清理（孤儿文件 + 设备端旧描述文件）───────────────────
        return await performSweep(token: token, recoverySummary: recoverySummary)
    }

    /// 关键路径：只做记录恢复（设备扫描发现 App）。
    ///
    /// 新安装时这是已安装列表有数据的唯一来源，必须在首屏前完成；
    /// 孤儿清理与描述文件清理不阻塞首屏，走 `sweepIfIdle()` 延迟到后台。
    /// 区分完成、暂不可用与因占用跳过；只有实际补回记录或图标时才要求调用方重新 load。
    func restoreRecordsIfIdle() async -> RecordRecoveryAttempt {
        guard let token = gate.tryAcquire() else { return .skipped }
        hasActiveWork = true
        defer { finish(token) }
        let result = await performRecordRecovery(token: token)
        switch result {
        case .completed(let summary):
            let changed = summary.recovered > 0 || summary.iconsUpdated > 0
                || summary.recordsEnriched > 0
            if summary.stage != "skipped-no-candidates",
               summary.stage.hasPrefix("skipped-") {
                return .unavailable
            }
            if summary.stage.hasPrefix("failed-") {
                return .failed(changed: changed)
            }
            return .completed(changed: changed)
        case .aborted:
            return .aborted
        case .failed:
            return .failed(changed: false)
        }
    }

    /// Local LaunchServices recovery has no device or Apple-network dependency. Run it beside
    /// unrelated foreground work so a missing database record never hides an installed app.
    func restoreLocalRecords() async -> RecordRecoveryAttempt {
        await restoreInstalledApps(localInventoryOnly: true)
    }

    /// Confirm this OTA artifact before scanning every app and its icons.
    func restoreConfirmedOTAInstallations() async -> RecordRecoveryAttempt {
        await restoreInstalledApps(localInventoryOnly: true, installationsOnly: true)
    }

    /// Device inventory recovery is independent of local imports and account work. The scanner
    /// itself defers only when an active operation owns the same device service.
    func restoreInstalledApps(logEmptyResult: Bool = false) async -> RecordRecoveryAttempt {
        await restoreInstalledApps(localInventoryOnly: false, logEmptyResult: logEmptyResult)
    }

    private func restoreInstalledApps(
        localInventoryOnly: Bool,
        logEmptyResult: Bool = false,
        installationsOnly: Bool = false
    ) async -> RecordRecoveryAttempt {
        guard installationsOnly || hasActiveWork == false else { return .skipped }
        if !installationsOnly { hasActiveWork = true }
        defer {
            if !installationsOnly {
                hasActiveWork = false
                onWorkEnded?()
            }
        }
        guard let recovery else { return .completed(changed: false) }
        let summary = await recovery.restoreInstalledApps(
            localInventoryOnly: localInventoryOnly, installationsOnly: installationsOnly
        )
        if summary.shouldLog || logEmptyResult {
            try? await logStore?.append(
                category: .system,
                level: summary.stage.hasPrefix("failed") ? .warning : .info,
                message: summary.logMessage,
                code: "SEAL-RECOVER-001"
            )
        }
        if summary.stage.hasPrefix("skipped-"), summary.stage != "skipped-no-candidates" {
            return .unavailable
        }
        return .completed(
            changed: summary.recovered > 0
                || summary.iconsUpdated > 0
                || summary.recordsEnriched > 0
                || summary.installAttemptsReconciled > 0
        )
    }

    /// 仅在列表已展示、设备通道可用时补做自更新清理。路由变化不触发整轮维护。
    func cleanConfirmedProfilesIfIdle(
        canStart: @MainActor @Sendable () -> Bool
    ) async -> ProfileCleanupSummary? {
        guard let registrar = await selfAppRegistrarTask?.value,
              canStart(), !hasActiveWork, !Task.isCancelled, let token = gate.tryAcquire() else { return nil }
        hasActiveWork = true
        defer { finish(token) }
        return await registrar.cleanConfirmedProfilesIfNeeded { [weak self] in
            guard let self, !Task.isCancelled, canStart() else { return false }
            return !self.gate.shouldAbort(token)
        }
    }

    /// 非关键路径：孤儿文件清理 + 设备端旧描述文件清理。
    ///
    /// 不阻塞首屏，可在后台延迟执行。返回 nil 表示本轮被跳过或中途中止，
    /// 调用方无需重新 load（什么都没删）。
    func sweepIfIdle() async -> MaintenanceReport? {
        guard let token = gate.tryAcquire() else { return nil }
        hasActiveWork = true
        defer { finish(token) }
        let outcome = await performSweep(
            token: token,
            recoverySummary: InstalledRecordRecoverySummary()
        )
        if case .completed(let report) = outcome {
            return report
        }
        return nil
    }

    /// 操作完成后的本机清理，不连接设备、不扫描描述文件、不抢占前台操作。
    func sweepLocalStorageIfIdle() async -> OrphanSweepReport? {
        guard !Task.isCancelled, !hasActiveWork, let token = gate.tryAcquire() else { return nil }
        hasActiveWork = true
        defer { finish(token) }
        do { return try await sweepLocalFiles(token: token) }
        catch {
            try? await logStore?.append(category: .system, level: .warning,
                message: "自动存储维护暂未完成，下次空闲时重试")
            return nil
        }
    }

    private func sweepLocalFiles(token: UUID) async throws -> OrphanSweepReport? {
        guard gate.shouldAbort(token) == false else { return nil }
        let currentRecords = try await appStore.fetchAll()
        guard !Task.isCancelled, !gate.shouldAbort(token) else { return nil }
        let report = try await fileStore.clearOrphanedAppFiles(validAppIDs: Set(currentRecords.map(\.id)))
        guard !Task.isCancelled, !gate.shouldAbort(token) else { return report }
        let count = try await fileStore.clearAbandonedTemporaryFiles(before: sessionStart)
        if count > 0 {
            try? await logStore?.append(category: .system, message: "自动清理了 \(count) 项上次运行遗留的临时文件或目录")
        }
        return report
    }

    private func finish(_ token: UUID) {
        gate.end(token)
        hasActiveWork = false
        onWorkEnded?()
    }

    /// 步骤 1 的内部实现：`run()` 与 `restoreRecordsIfIdle()` 共用。
    private enum RecordRecoveryStepOutcome {
        case completed(InstalledRecordRecoverySummary)
        case aborted(stage: String, reason: String)
        case failed(ImportFailure)
    }

    private func performRecordRecovery(token: UUID) async -> RecordRecoveryStepOutcome {
        var recoverySummary = InstalledRecordRecoverySummary()
        if let recovery {
            do {
                recoverySummary = try await recovery.restoreMissingRecords()
            } catch let failure as ImportFailure {
                return .failed(failure)
            } catch {
                return .failed(Self.unexpectedFailure(stage: "记录恢复", error: error))
            }
            if gate.shouldAbort(token) {
                return .aborted(stage: "记录恢复", reason: "用户操作已开始")
            }
            // 只在**真的有候选**（或失败）时留痕：每次启动都写一条「扫了 0 个」
            // 只会把真实信号挤出环形缓冲（本仓已有的教训，见 R12 轮询降噪）。
            if recoverySummary.shouldLog {
                try? await logStore?.append(
                    category: .system,
                    level: recoverySummary.stage.hasPrefix("failed") ? .warning : .info,
                    message: recoverySummary.logMessage,
                    code: "SEAL-RECOVER-001"
                )
            }
        }
        return .completed(recoverySummary)
    }

    /// 步骤 3+4 的内部实现：`run()` 与 `sweepIfIdle()` 共用。
    private func performSweep(
        token: UUID,
        recoverySummary: InstalledRecordRecoverySummary
    ) async -> Outcome {
        // ── 3. 孤儿文件清理（本地删除）────────────────────────────────
        let orphanReport: OrphanSweepReport
        do {
            // 删除前复核 DB 引用：**现在**取一次有效 ID，不复用作业开始时或更早的快照。
            // 快照与删除之间只要有新记录写入，就会把新应用的文件目录当孤儿删掉。
            guard gate.shouldAbort(token) == false else {
                return .aborted(stage: "孤儿文件清理", reason: "用户操作已开始")
            }
            guard let report = try await sweepLocalFiles(token: token) else {
                return .aborted(stage: "本地文件清理", reason: "用户操作已开始")
            }
            orphanReport = report
        } catch let failure as ImportFailure {
            return .failed(failure)
        } catch {
            return .failed(Self.unexpectedFailure(stage: "孤儿文件清理", error: error))
        }

        // ── 4. 设备端旧描述文件清理（设备删除，最佳努力）─────────────────
        // 免费账号反复续签会在设备端累积 profile：Seal 自己、以及每个被签 App 的每个扩展
        // 各留一份。这里按「记录里当前在用的那一份」保留、其余删除。
        let profileOutcome = await sweepStaleProfiles(token: token)
        switch profileOutcome {
        case .aborted(let stage, let reason):
            return .aborted(stage: stage, reason: reason)
        case .done(let summary):
            return .completed(MaintenanceReport(
                orphans: orphanReport,
                profiles: summary,
                recovered: recoverySummary
            ))
        }
    }

    /// 第 4 步的执行结果。抽成内部枚举是为了让「中途被打断」能原样冒泡成 `.aborted`，
    /// 而不是被吞进一个可选的摘要里。
    private enum ProfileSweepOutcome {
        case done(ProfileCleanupSummary)
        case aborted(stage: String, reason: String)
    }

    private func sweepStaleProfiles(token: UUID) async -> ProfileSweepOutcome {
        guard let profileSweeper else { return .done(ProfileCleanupSummary(stage: "skipped-not-wired")) }
        guard gate.shouldAbort(token) == false else {
            return .aborted(stage: "描述文件清理", reason: "用户操作已开始")
        }
        let summary: ProfileCleanupSummary
        do {
            let records = try await appStore.fetchAll()
            let keep = Self.profileKeepMap(records: records)
            summary = await profileSweeper.sweepStaleProfiles(
                keepingByBundleID: keep,
                // ⚠️ 宽松集合：记录里出现过的**全部** Bundle ID（含扩展，**不**要求
                // `signedArtifactStatus == .installed`）。它与上面的 `keep` 是**两个不同
                // 的集合**，不要合并 —— `keep` 决定「留哪一份」（宁缺勿滥），
                // 本集合决定「谁不许成为回收候选」（宁滥勿缺）。
                // 少了它，`signedArtifactStatus` 一旦陈旧，扩展 ID 就会掉出保护范围，
                // 而扩展的设备端核验恒为「没装」⇒ 删掉正在用的扩展 profile。
                protectedBundleIDs: ProfileReclaimPolicy.protectedBundleIDs(records: records),
                // 顺带回收「换 Apple ID 后旧 Team 后缀」留下的孤儿 profile（实测 39 个
                // Bundle ID 变体、33 份孤儿）。这条路径是**唯一**覆盖全部 Seal 管理 App
                // 的批量清理点，也是唯一能清掉「已从 Seal 列表删掉的 App」的地方 ——
                // 那种情况记录里没有 base 可比对，只有 `.seal.` 中缀规则能捞到。
                // 每一条都要过设备端核验（会抛错的 `isAppInstalled` + 阳性对照），
                // 见 `DeviceProfileCleaner.removeProfiles` 阶段 B。
                reclaimSealOrphans: true
            )
        } catch {
            // 读不到记录 ⇒ 保留集合不可信 ⇒ 什么都不删。绝不因为这一步失败就让整轮维护失败。
            summary = ProfileCleanupSummary(stage: "skipped-record-read-failed")
        }
        try? await logStore?.append(
            category: .system,
            message: "设备端旧描述文件清理：\(summary.logMessage)",
            code: "SEAL-PROFILE-320"
        )
        return .done(summary)
    }

    /// 构造「Bundle ID → 必须保留的 profile UUID」—— **严格**集合。
    ///
    /// 只收**有明确记录**的应用：`provisioningProfileUUID` 缺失或为空的整条跳过。
    /// 宁可留着旧 profile（只是占地方），也绝不能猜错 —— 删掉正在用的那一份会让
    /// 已安装的 App 立刻无法启动（iOS 启动时会校验 profile 是否还在设备上）。
    ///
    /// ⚠️ **这个集合只回答「同一 Bundle ID 的多份 profile 留哪一份」，不回答
    /// 「谁不许成为回收候选」** —— 后者是 `ProfileReclaimPolicy.protectedBundleIDs(records:)`。
    /// 两者必须分开：本集合刻意宁缺勿滥（下面扩展的门槛就是例子），
    /// 拿它当候选过滤集合会把「因为拿不到可信 UUID 而没进集合」的 App 的扩展删掉。
    ///
    /// 扩展只在 `signedArtifactStatus == .installed` 时才进保留集合。原因：
    /// `SigningCoordinator.applySigningResult` 在**签名阶段**就会把扩展的 UUID 改成新产物的
    ///（不像顶层 profile 字段那样等安装校验通过），所以「签名成功但安装失败」时，
    /// 扩展记录指向的是一份设备上并不存在的 profile。拿它当保留集合，
    /// 会把真正在用的那一份删掉，扩展当场失效。
    static func profileKeepMap(records: [AppRecord]) -> [String: String] {
        var map: [String: String] = [:]
        for record in records {
            // 「哪个字段代表生效的 Bundle ID」只有一处实现（`ProfileReclaimPolicy`），
            // 不在这里再抄一遍 —— 同一条规则抄两份，迟早漂移。
            guard let bundleID = ProfileReclaimPolicy.effectiveBundleID(
                mapped: record.mappedBundleIdentifier,
                preferred: record.preferredBundleIdentifier
            ) else {
                continue
            }
            // 拿不到「当前在用的是哪一份」就整条跳过：宁可留着旧 profile（只是占地方），
            // 也绝不能猜错 —— 删掉正在用的那一份会让已安装的 App 立刻无法启动。
            guard let uuid = record.provisioningProfileUUID,
                  Self.isBlank(uuid) == false else {
                continue
            }
            map[bundleID] = uuid
            // 安装校验通过才说明 `extensions` 里的 UUID 就是设备上那一组。
            guard record.signedArtifactStatus == .installed else { continue }
            for extensionRecord in record.extensions {
                guard let extensionBundleID = extensionRecord.mappedBundleIdentifier,
                      Self.isBlank(extensionBundleID) == false,
                      let extensionUUID = extensionRecord.provisioningProfileUUID,
                      Self.isBlank(extensionUUID) == false else {
                    continue
                }
                map[extensionBundleID] = extensionUUID
            }
        }
        // Seal 自己：**永远不进保留集合**。
        //
        // 两条读数都证明过不可信，所以不再挑一个来用：
        //   · **记录值** —— 2026-09-25（构建 38）真机：自更新路径曾在签名阶段就把顶层
        //     `provisioningProfileUUID` 乐观推进，而安装可能没落盘（`SEAL-SELF-111`）⇒
        //     记录指向一份设备上并不存在的 profile。拿它当保留集合，设备上**正在用的那一份**
        //     会被判成旧账删掉 ⇒ Seal 当场打不开、「VPN 与设备管理」里的描述文件消失。
        //   · **运行时值** —— 2026-10-07 真机：profile-only 续签只注入新 profile、不重装 App，
        //     `Bundle.main` 里还是旧的 embedded profile ⇒ 保留集合若用运行时 UUID，
        //     刚注入的新 UUID 反而不在集合里 ⇒ 被当旧账删掉 ⇒ 下次续签又用回旧 profile。
        //
        // 索性**整条摘出去**（宁缺勿滥，与本函数开头「拿不到当前在用的是哪一份就整条跳过」
        // 是同一条纪律）：Seal 的 profile 于是走不到「路径 1」的删除分支，而它的 Bundle ID
        // 一定在 `protectedBundleIDs` 里 ⇒ 也不会成为回收候选。净效果是一份都不会被误删；
        // 代价只是本轮少清一份 Seal 的旧 profile，那条路径另有 `SEAL-PROFILE-322`
        // 自替换结算清理负责。
        if let seal = records.first(where: { $0.isSeal }),
           let sealBundleID = ProfileReclaimPolicy.effectiveBundleID(
               mapped: seal.mappedBundleIdentifier,
               preferred: seal.preferredBundleIdentifier
           ) {
            map.removeValue(forKey: sealBundleID)
        }
        return map
    }

    private static func isBlank(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func unexpectedFailure(stage: String, error: Error) -> ImportFailure {
        return ImportFailure(
            title: "本地维护未完成",
            reason: "\(stage)遇到未预期错误，已停止本轮维护，未完成的步骤下次启动会继续。",
            recovery: "下次打开 Seal 会自动继续",
            code: "SEAL-STORAGE-007"
        )
    }
}
