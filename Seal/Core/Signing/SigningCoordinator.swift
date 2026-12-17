import Foundation
import UIKit
import CryptoKit
import os
import ZIPFoundation
@preconcurrency import AltSign

/// Disk identity prevents an older async step from recreating or overwriting a newer round.
struct CellularRenewalRoundIdentity: Codable, Equatable, Sendable {
    let token: String
    let attemptToken: String?

    var activeToken: String { attemptToken ?? token }
    func accepts(_ incoming: Self) -> Bool {
        token == incoming.token && activeToken == incoming.activeToken
    }
}

enum CellularRenewalPhasePolicy {
    static func phase(
        hasPending: Bool, readyCount: Int, hasOrdinaryReady: Bool,
        needsRestoration: Bool, flushPrepared: Bool
    ) -> String {
        if flushPrepared && hasOrdinaryReady { return "write" }
        if hasPending { return needsRestoration ? "restore" : "prepare" }
        return readyCount == 0 ? "done" : "write"
    }
}

/// 用户确认撤销所选证书后的执行结果。
struct KeylessCertificateSacrificeResult: Sendable {
    /// 实际撤销成功的证书序列号（原始格式，仅用于日志/比对）。
    let revokedSerials: [String]
    /// 因撤销而失效、需要重新签名安装的已装 App。
    let affectedInstalledApps: [AppRecord]
}

struct CertificateSacrificeCandidate: Identifiable, Sendable {
    let certificate: ApplePortalCertificateSnapshot
    let affectedAppCount: Int
    let isCurrentSealSigner: Bool

    var id: String { certificate.serialNumber }
}

enum CertificateSacrificeCandidateEmptyReason: Sendable {
    case recoverySessionEnded
    case currentSealSignerNotReturnedByApple
    case currentSealSignerHasLocalPrivateKey
    case currentSealSignerNotEligible
    case noKeylessDevelopmentCertificates
    case onlySealSignerAvailable
}

struct CertificateSacrificeCandidateLoadResult: Sendable {
    let candidates: [CertificateSacrificeCandidate]
    let emptyReason: CertificateSacrificeCandidateEmptyReason?
    let currentSealSignerOnAppleList: Bool?
    let currentSealSignerHasLocalPrivateKey: Bool?

    static func empty(_ reason: CertificateSacrificeCandidateEmptyReason) -> Self {
        Self(
            candidates: [],
            emptyReason: reason,
            currentSealSignerOnAppleList: nil,
            currentSealSignerHasLocalPrivateKey: nil
        )
    }
}

private actor CertificateRotationTransactionState {
    private var revokedSerials: [String] = []

    func record(_ serials: [String]) {
        revokedSerials.append(contentsOf: serials)
    }

    func snapshot() -> [String] {
        revokedSerials
    }
}

/// 签名入口的「记录就绪门」预算（纯函数，可单测）。
///
/// ## 背景（2026-10-22 真机，Seal-log-46，build 143）
///
/// 更新抽屉点「签名并更新」连败 3 次、每次 0 秒、码 `SEAL-SIGN-404`：
/// `signAndInstall` 入口只查**一次** `appStore.fetchAll()`，查不到就立即抛错。
/// 待更新的 Seal 记录是导入事务在签名之前不久才新建的独立记录（新 UUID、
/// `replacesInstalledAppID` 指向已安装记录），入口与写入/注册之间没有任何
/// 就绪确认 ⇒ 一次瞬时查不到就是终态失败，而且外层两条重试都不认 404
///（`AppsViewModel.signWithChannelRetry` 只重试通道瞬时失败、
/// `RenewalCoordinator.isRetryable` 只认通道/网络类）⇒ 用户连点连败。
///
/// ## 预算纪律（AGENTS.md §3：有外层重试的地方，内层预算必须短）
///
/// - 记录第一次就查到（绝大多数情况，含 profile-only 快路径）：**零**新增等待，
///   行为与旧实现逐字一致；
/// - 只在查不到时才复查：最多 `maxAttempts` 次，间隔 250/500/1000 ms，
///   最坏总等待 1.75 秒，且只落在「本来就会 0 秒失败」的那条路径上；
/// - 复查只解决「记录正在落盘/注册、马上就到」的短窗口；记录若已被删除，
///   等待不会把它变回来 —— 终态仍抛原来的 `SEAL-SIGN-404`（文案/恢复不变），
///   但会留一条带现存 Seal 记录清单的诊断日志，便于下次定位是谁删了它。
enum SignRecordReadinessPolicy {
    /// 总尝试次数（含第一次）：与批量续签 `RenewalCoordinator.maxAttempts`（3 次）
    /// 同量级再多一次 —— 入口复查的单价只是一次本地 DB 读，不发网络/设备请求。
    static let maxAttempts = 4

    /// 第 `attempt` 次查不到之后、下一次复查之前的等待（纳秒）。
    /// 下标 = 已完成的尝试次数 - 1；超出表长按最后一档封顶。
    static let recheckDelaysNanoseconds: [UInt64] = [
        250_000_000,   // 250 ms
        500_000_000,   // 500 ms
        1_000_000_000  // 1 s
    ]

    /// 第 `attempt` 次尝试查不到后，还要不要再复查一次。
    static func shouldRecheck(afterAttempt attempt: Int) -> Bool {
        attempt >= 1 && attempt < maxAttempts
    }

    /// 第 `attempt` 次尝试查不到后的等待时长（纳秒）。
    static func delayNanoseconds(afterAttempt attempt: Int) -> UInt64 {
        guard recheckDelaysNanoseconds.isEmpty == false else { return 0 }
        let index = min(max(1, attempt) - 1, recheckDelaysNanoseconds.count - 1)
        return recheckDelaysNanoseconds[index]
    }

    /// 最坏情况下就绪门引入的总等待（纳秒）：只发生在记录始终查不到时。
    static var worstCaseTotalDelayNanoseconds: UInt64 {
        var total: UInt64 = 0
        for attempt in 1..<maxAttempts {
            total += delayNanoseconds(afterAttempt: attempt)
        }
        return total
    }
}

actor SigningCoordinator {
    private let appStore: any AppStore
    private let accountRepository: any AccountRepository
    private let keychain: KeychainVault
    private let fileStore: AppFileStore
    private let installChannel: any InstallChannel
    private let portal: ApplePortalSigningService
    private let logStore: SealLogStore?
    private let selfReplacement: (any SelfReplacing)?
    private let certificateRecoveryJournal: CertificateRecoveryJournalStore?
    private let installRecoveryJournal: InstallRecoveryJournalStore?
    private let refreshQueueStore: RefreshQueueStore?
    private let operationCoordinator: OperationCoordinator?

    struct CellularRenewalItem: Codable, Sendable {
        let app: AppRecord
        let outcome: RenewalRoundItem.Outcome
        let duration: TimeInterval
        let failure: ImportFailure?
        var installedNewIPA: Bool? = nil

        var logItem: RenewalRoundItem {
            RenewalRoundItem(
                appName: app.displayName, outcome: outcome, duration: duration,
                profileExpirationDate: outcome == .succeeded ? app.expiryDate ?? app.provisioningProfileExpirationDate : nil,
                failureCode: failure?.code, failureReason: failure?.reason, failureRecovery: failure?.recovery,
                profileOnly: outcome == .succeeded ? installedNewIPA != true : nil
            )
        }
    }

    struct CellularRenewalResult: Sendable {
        let startedAt: Date
        let completedAt: Date?
        let items: [CellularRenewalItem]

        var counts: BatchRefreshResult {
            BatchRefreshResult(
                total: items.count, succeeded: items.filter { $0.outcome == .succeeded }.count,
                failed: items.filter { $0.outcome == .failed }.count,
                needsAction: items.filter { $0.outcome == .needsAction }.count,
                awaitingConfirmation: items.filter { $0.outcome == .awaitingConfirmation }.count
            )
        }
    }

    struct PreparedRenewalProfile: Codable, Sendable {
        let app: AppRecord
        let accountID: UUID
        let profile: ProfileOnlyPortalResult
    }

    private struct PreparedCellularReinstall: Codable, Sendable {
        let app: AppRecord
        let artifactSHA256: String
        let profileUUID: String
        let effectiveExpiry: Date
    }

    private struct CellularRenewalBatch: Codable, Sendable {
        let token: String
        let preparedAt: Date
        let startedAt: Date
        let deviceIdentifier: String
        var items: [PreparedRenewalProfile]
        var settled: [CellularRenewalItem]
        var writingAppID: UUID? = nil
        var completedAt: Date? = nil
        var reinstalls: [PreparedCellularReinstall]? = nil
    }

    private var legacyCellularJournalURL: URL {
        URL.applicationSupportDirectory.appending(path: "Seal/LegacyCellularRenewal.json")
    }

    private func readLegacyCellularBatch() throws -> CellularRenewalBatch {
        let batch = try JSONDecoder().decode(CellularRenewalBatch.self, from: Data(contentsOf: legacyCellularJournalURL))
        let hasStartedWriting = batch.writingAppID != nil || (batch.items.isEmpty && batch.reinstalls?.isEmpty != false)
            || batch.settled.contains { $0.outcome == .succeeded }
        let lifetime: TimeInterval = hasStartedWriting ? 48 * 60 * 60 : 10 * 60
        guard Date().timeIntervalSince(batch.preparedAt) < lifetime else {
            throw Self.cellularRenewalFailure("准备结果已失效，请恢复蜂窝数据后重新准备。")
        }
        return batch
    }

    func prepareCellularRenewal() async throws -> String {
        try await acquireCellularMutation()
        defer { cellularMutationInFlight = false }
        let startedAt = Date()
        let token = UUID().uuidString
        var settled: [CellularRenewalItem] = []
        guard let device = await installChannel.storedDeviceIdentifier(), !device.isEmpty else {
            throw Self.cellularRenewalFailure("请到「我的」→「设备」检查配对状态后重试。")
        }
        let previousToken = (try? readLegacyCellularBatch())?.token
        let apps = try await appStore.fetchAll()
            .filter { RefreshPlanner.isCandidate($0) }
            .sorted { !$0.isSeal && $1.isSeal }
        var items: [PreparedRenewalProfile] = []
        var reinstalls: [PreparedCellularReinstall] = []
        var firstFailure: Error?
        var verifiedSecrets: [UUID: AccountSecret] = [:]
        for app in apps {
            let started = ProcessInfo.processInfo.systemUptime
            let retryStart = ContinuousClock.now
            var failures = 0
            while true {
                try Task.checkCancellation()
                do {
                    if let item = try await prepareStagedCellularApp(app, device: device, verifiedSecrets: &verifiedSecrets) {
                        items.append(item)
                        await logPreparedCellularProfile(item, roundToken: token)
                    } else {
                        reinstalls.append(try await prepareCellularReinstall(app, device: device, token: token))
                    }
                    break
                } catch {
                    try Task.checkCancellation()
                    failures += 1
                    if Self.isCellularPreparationTransportFailure(error),
                       RenewalExecutionPolicy.mayRetry(failures: failures, elapsed: retryStart.duration(to: .now)),
                       await Self.canContinueCurrentRound() {
                        try await Task.sleep(for: .seconds(min(failures, 5) * 2))
                        continue
                    }
                    firstFailure = firstFailure ?? error
                    settled.append(cellularFailedItem(app, started: started, error: error))
                    try? await logStore?.append(category: .renewal, level: .warning,
                        message: "蜂窝续签准备失败：\(app.displayName) · \(ErrorDiagnosticFormatter.diagnostic(for: error))")
                    break
                }
            }
        }
        try Task.checkCancellation()
        guard !items.isEmpty || !reinstalls.isEmpty else {
            throw firstFailure ?? Self.cellularRenewalFailure("没有可续签的应用。")
        }
        let prepared = CellularRenewalBatch(
            token: token, preparedAt: Date(), startedAt: startedAt, deviceIdentifier: device,
            items: items, settled: settled, reinstalls: reinstalls
        )
        try saveLegacyCellularBatch(prepared, replacingPreviousRound: true)
        if let previousToken { await ShortcutRenewalActivity.endSuperseded(previousToken) }
        try? await logStore?.append(category: .renewal,
            message: "旧版蜂窝续签已创建新轮，轮次=\(Self.cellularRoundLogID(token))，开始=\(SealLogTextFormatter.diagnosticTimestamp(startedAt))，材料=本轮重新申请，不接续旧批次")
        return token
    }

    func hasPreparedCellularRenewal(token: String) -> Bool {
        (try? readLegacyCellularBatch().token) == token
    }

    func applyCellularRenewal(token: String) async throws -> CellularRenewalResult {
        try await acquireCellularMutation()
        defer { cellularMutationInFlight = false }
        guard var batch = try? readLegacyCellularBatch(), batch.token == token else {
            throw Self.cellularRenewalFailure("准备结果已失效，请恢复蜂窝数据后重新准备。")
        }
        if batch.items.isEmpty && batch.reinstalls?.isEmpty != false {
            return CellularRenewalResult(startedAt: batch.startedAt, completedAt: batch.completedAt, items: batch.settled)
        }
        let paused = await RequiresCellularRenewalIntent.waitForCellularPath(available: false, timeout: 3)
        try Task.checkCancellation()
        try? await logStore?.append(category: .renewal, level: .info,
            message: paused ? "蜂窝路径已退出，开始核验本地隧道。" : "蜂窝路径状态未稳定，直接核验本地隧道。")
        let device = try await startInstallChannelInCurrentRound(stagedCellular: true)
        guard device.caseInsensitiveCompare(batch.deviceIdentifier) == .orderedSame else {
            throw Self.cellularRenewalFailure("配对设备已变更，无法写入这批描述文件。")
        }
        while !batch.items.isEmpty || batch.reinstalls?.isEmpty == false {
            try Task.checkCancellation()
            // Both queues are prepared in ordinary-app-first order.
            if RenewalExecutionPolicy.shouldInstallFirst(
                hasOrdinaryProfile: batch.items.first?.app.isSeal == false,
                hasOrdinaryReinstall: batch.reinstalls?.first?.app.isSeal == false,
                hasAnyProfile: !batch.items.isEmpty
            ), let item = batch.reinstalls?.first {
                batch.writingAppID = item.app.id
                try saveLegacyCellularBatch(batch)
                if batch.settled.contains(where: { $0.outcome == .awaitingConfirmation }) {
                    batch.settled.append(.init(app: item.app, outcome: .needsAction, duration: 0,
                        failure: Self.cellularRenewalFailure("上一项安装尚待确认，本项已保留签名包。")))
                } else {
                    let result = try await applyCellularReinstall(item)
                    batch.settled.append(result)
                }
                batch.reinstalls?.removeFirst()
            } else if let item = batch.items.first {
                let shouldReadBack = batch.writingAppID == item.app.id
                batch.writingAppID = item.app.id
                try saveLegacyCellularBatch(batch)
                let attemptStarted = ProcessInfo.processInfo.systemUptime
                do {
                    try Task.checkCancellation()
                    let app = try await writeCellularProfile(
                        item, checkPreviousWrite: shouldReadBack, stagedCellular: true
                    )
                    batch.settled.append(.init(app: app, outcome: .succeeded,
                        duration: ProcessInfo.processInfo.systemUptime - attemptStarted, failure: nil))
                } catch {
                    try Task.checkCancellation()
                    if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { throw error }
                    batch.settled.append(.init(app: item.app, outcome: .failed,
                        duration: ProcessInfo.processInfo.systemUptime - attemptStarted,
                        failure: (error as? ImportFailure) ?? Self.cellularRenewalFailure(error.localizedDescription)))
                    try? await logStore?.append(category: .renewal, level: .error, message: "蜂窝续签写入失败：\(item.app.displayName) · \(ErrorDiagnosticFormatter.diagnostic(for: error))")
                }
                batch.items.removeFirst()
            }
            batch.writingAppID = nil
            if batch.items.isEmpty && batch.reinstalls?.isEmpty != false { batch.completedAt = Date() }
            try saveLegacyCellularBatch(batch)
        }
        return CellularRenewalResult(startedAt: batch.startedAt, completedAt: batch.completedAt, items: batch.settled)
    }

    func acknowledgeLegacyCellularRenewal(token: String) throws {
        let batch = try readLegacyCellularBatch()
        guard batch.token == token, batch.items.isEmpty, batch.reinstalls?.isEmpty != false else { return }
        try FileManager.default.removeItem(at: legacyCellularJournalURL)
    }

    private struct CellularRenewalJournal: Codable {
        let token: String
        let startedAt: Date
        let device: String
        var pending: [AppRecord]
        var prepared: [PreparedRenewalProfile] = []
        var results: [CellularRenewalItem] = []
        var lastChannelFailure: String? = nil
        var writingAppID: UUID? = nil
        var needsCellularRestoration: Bool? = nil
        var flushPreparedBeforeMoreOnlineWork: Bool? = nil
        var preparationFailures: CellularPreparationFailures? = nil
        var attemptToken: String? = nil
        var completedAt: Date? = nil
        var reinstalls: [PreparedCellularReinstall]? = nil

        var activeToken: String { attemptToken ?? token }

        var readyCount: Int { prepared.count + (reinstalls?.count ?? 0) }

        var hasOrdinaryReady: Bool {
            prepared.contains(where: { !$0.app.isSeal }) || reinstalls?.contains(where: { !$0.app.isSeal }) == true
        }

        var phase: String {
            CellularRenewalPhasePolicy.phase(
                hasPending: !pending.isEmpty, readyCount: readyCount,
                hasOrdinaryReady: hasOrdinaryReady,
                needsRestoration: needsCellularRestoration == true,
                flushPrepared: flushPreparedBeforeMoreOnlineWork == true
            )
        }
    }

    private var cellularVerifiedSecrets: [UUID: AccountSecret] = [:]
    private var cellularMutationInFlight = false

    private func acquireCellularMutation() async throws {
        while cellularMutationInFlight {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        cellularMutationInFlight = true
    }

    private nonisolated static var cellularJournalURL: URL {
        URL.applicationSupportDirectory.appending(path: "Seal/CellularRenewal.json")
    }

    // A cold-start shortcut must still restore the network it switched off,
    // even before the view model and the signing services have loaded.
    nonisolated static func savedCellularRestorationToken() -> String? {
        guard let data = try? Data(contentsOf: cellularJournalURL),
              let header = try? JSONDecoder().decode(CellularRestorationRecord.self, from: data) else { return nil }
        return header.restorationToken
    }

    func beginStagedCellularRenewal(appIDs: [UUID]? = nil) async throws -> String {
        try await acquireCellularMutation()
        defer { cellularMutationInFlight = false }
        guard let device = await installChannel.storedDeviceIdentifier(), !device.isEmpty else {
            throw Self.cellularRenewalFailure("请到「我的」→「设备」检查配对状态后重试。")
        }
        guard stagedCellularRestorationToken() == nil else {
            throw Self.cellularRenewalFailure("请先恢复上次续签关闭的蜂窝数据。")
        }
        let previousToken = (try? readCellularJournal(allowExpired: true))?.activeToken
        let apps = RefreshPlanner.cellularCandidates(try await appStore.fetchAll(), appIDs: appIDs)
        guard !apps.isEmpty else { throw Self.cellularRenewalFailure("没有可续签的应用。") }
        let journal = CellularRenewalJournal(
            token: UUID().uuidString, startedAt: Date(), device: device, pending: apps
        )
        cellularVerifiedSecrets.removeAll()
        try saveCellularJournal(journal, replacingPreviousRound: true)
        if let previousToken { await ShortcutRenewalActivity.endSuperseded(previousToken) }
        try? await logStore?.append(category: .renewal,
            message: "分步蜂窝续签已创建新轮，轮次=\(Self.cellularRoundLogID(journal.activeToken))，开始=\(SealLogTextFormatter.diagnosticTimestamp(journal.startedAt))，应用=\(apps.count)，材料=本轮重新申请，不接续旧批次")
        return journal.token
    }

    func stagedCellularPhase(token: String) throws -> String {
        try readCellularJournal(token: token).phase
    }

    func markStagedCellularOffline(token: String) throws {
        var journal = try readCellularJournal(token: token)
        guard journal.phase == "write" else {
            throw Self.cellularRenewalFailure("没有待写入的描述文件。")
        }
        journal.needsCellularRestoration = true
        try saveCellularJournal(journal)
    }

    func stagedCellularRestorationToken() -> String? {
        Self.savedCellularRestorationToken()
    }

    func stagedCellularResultRoundID(token: String) throws -> UUID {
        let journal = try readCellularJournal(token: token)
        guard let id = UUID(uuidString: journal.token) else {
            throw Self.cellularRenewalFailure("无法识别本轮续签结果。")
        }
        return id
    }

    func confirmStagedCellularRestoration(token: String) throws {
        var journal = try readCellularJournal(token: token, allowExpired: true)
        guard journal.needsCellularRestoration == true else { return }
        journal.needsCellularRestoration = nil
        try saveCellularJournal(journal)
    }

    func advanceStagedCellularRenewal(token: String) async throws {
        try await acquireCellularMutation()
        defer { cellularMutationInFlight = false }
        var journal = try readCellularJournal(token: token)
        try Task.checkCancellation()
        let total = journal.pending.count + journal.readyCount + journal.results.count
        if journal.phase == "restore" {
            throw Self.cellularRenewalFailure("请先恢复蜂窝数据，再获取剩余应用的描述文件。")
        }
        if journal.phase == "prepare" {
            await ShortcutRenewalActivity.update(token, detail: "正在获取描述文件", total: total)
            let preparationStart = ProcessInfo.processInfo.systemUptime
            var apps = Array(journal.pending.prefix(2))
            if let seal = journal.pending.first(where: { $0.isSeal }),
               !apps.contains(where: { $0.id == seal.id }) {
                apps.append(seal)
            }
            let device = journal.device
            let cachedSecrets = cellularVerifiedSecrets
            let results = try await withThrowingTaskGroup(
                of: (Int, PreparedRenewalProfile?, CellularRenewalItem?, AccountSecret?, Error?).self
            ) { group in
                for (index, app) in apps.enumerated() {
                    group.addTask {
                        let started = ProcessInfo.processInfo.systemUptime
                        var verifiedSecrets = cachedSecrets
                        var mayRetry = true
                        while true {
                            do {
                                let prepared = try await self.prepareStagedCellularApp(
                                    app, device: device, verifiedSecrets: &verifiedSecrets
                                )
                                if let prepared {
                                    return (index, prepared, nil, verifiedSecrets[prepared.accountID], nil)
                                }
                                return (index, nil, nil, nil, nil)
                            } catch {
                                try Task.checkCancellation()
                                guard Self.isCellularPreparationTransportFailure(error) else {
                                    return (index, nil, await self.cellularFailedItem(app, started: started, error: error), nil, nil)
                                }
                                guard mayRetry else { return (index, nil, nil, nil, error) }
                                mayRetry = false
                                try await Task.sleep(for: .seconds(1))
                            }
                        }
                    }
                }
                var results: [(Int, PreparedRenewalProfile?, CellularRenewalItem?, AccountSecret?, Error?)] = []
                for try await result in group { results.append(result) }
                return results.sorted { $0.0 < $1.0 }
            }
            try Task.checkCancellation()
            var unresolved: [AppRecord] = []
            var transportFailure: Error?
            var failures = journal.preparationFailures ?? CellularPreparationFailures()
            for (index, prepared, item, secret, deferredError) in results {
                if let deferredError {
                    let app = apps[index]
                    if failures.shouldDefer(app.id) {
                        unresolved.append(app)
                        transportFailure = transportFailure ?? deferredError
                    } else {
                        journal.results.append(cellularFailedItem(app, started: preparationStart, error: deferredError))
                    }
                } else if let prepared {
                    journal.prepared.append(prepared)
                    await logPreparedCellularProfile(prepared, roundToken: journal.activeToken)
                    cellularVerifiedSecrets[prepared.accountID] = secret
                } else if let item {
                    journal.results.append(item)
                    if let accountID = item.app.accountID, item.outcome == .failed {
                        cellularVerifiedSecrets.removeValue(forKey: accountID)
                    }
                } else {
                    let app = apps[index]
                    let started = ProcessInfo.processInfo.systemUptime
                    do {
                        let reinstall = try await prepareCellularReinstall(app, device: device, token: journal.token)
                        journal.reinstalls = (journal.reinstalls ?? []) + [reinstall]
                    } catch {
                        try Task.checkCancellation()
                        if Self.isCellularPreparationTransportFailure(error), failures.shouldDefer(app.id) {
                            unresolved.append(app)
                            transportFailure = transportFailure ?? error
                        } else {
                            journal.results.append(cellularFailedItem(app, started: started, error: error))
                        }
                    }
                }
            }
            journal.preparationFailures = failures
            let preparedIDs = Set(apps.map(\.id))
            journal.pending.removeAll { preparedIDs.contains($0.id) }
            journal.pending.append(contentsOf: unresolved)
            // Seal can prepare early, but its device write remains last.
            journal.prepared = journal.prepared.filter { !$0.app.isSeal }
                + journal.prepared.filter { $0.app.isSeal }
            journal.lastChannelFailure = transportFailure.map { _ in "暂时无法连接 Apple 服务" }
            journal.flushPreparedBeforeMoreOnlineWork = transportFailure != nil && journal.hasOrdinaryReady
            try saveCellularJournal(journal)
            // Only back off when the whole slice stalled. New items and partial
            // results must continue even when an earlier account is unreachable.
            if let transportFailure, journal.phase == "prepare",
               unresolved.count == apps.count, journal.pending.count == unresolved.count {
                throw transportFailure
            }
            return
        }
        let ordinaryReinstall = journal.reinstalls?.first(where: { !$0.app.isSeal })
        if RenewalExecutionPolicy.shouldInstallFirst(
            hasOrdinaryProfile: journal.prepared.contains(where: { !$0.app.isSeal }),
            hasOrdinaryReinstall: ordinaryReinstall != nil, hasAnyProfile: !journal.prepared.isEmpty
        ), let item = ordinaryReinstall ?? (journal.pending.isEmpty ? journal.reinstalls?.first : nil) {
            await ShortcutRenewalActivity.update(token, detail: "正在安装并核验 \(item.app.displayName)", total: total)
            journal.writingAppID = item.app.id
            try saveCellularJournal(journal)
            let result: CellularRenewalItem
            do {
                if journal.results.contains(where: { $0.outcome == .awaitingConfirmation }) {
                    result = .init(app: item.app, outcome: .needsAction, duration: 0,
                        failure: Self.cellularRenewalFailure("上一项安装尚待确认，本项已保留签名包。"))
                } else {
                    result = try await applyCellularReinstall(item)
                }
            } catch {
                try Task.checkCancellation()
                journal.lastChannelFailure = (error as? ImportFailure)?.reason ?? error.localizedDescription
                try saveCellularJournal(journal)
                throw error
            }
            journal.results.append(result)
            journal.lastChannelFailure = nil
            journal.reinstalls?.removeAll { $0.app.id == item.app.id }
            journal.writingAppID = nil
            if journal.readyCount == 0 { journal.flushPreparedBeforeMoreOnlineWork = nil }
            try saveCellularJournal(journal)
            return
        }
        guard let item = journal.prepared.first else { return }
        await ShortcutRenewalActivity.update(token, detail: "正在连接本地通道", total: total)
        try Task.checkCancellation()
        // A channel failure leaves the item in the journal for the next step of this workflow.
        let device: String
        do {
            device = try await installChannel.startForStagedCellularRenewal()
        } catch {
            try Task.checkCancellation()
            journal.lastChannelFailure = (error as? ImportFailure)?.title ?? "无法连接本地设备通道"
            try? saveCellularJournal(journal)
            throw error
        }
        guard device.caseInsensitiveCompare(journal.device) == .orderedSame else {
            throw Self.cellularRenewalFailure("配对设备已变更，无法写入这批描述文件。")
        }
        journal.lastChannelFailure = nil
        try Task.checkCancellation()
        await ShortcutRenewalActivity.update(token, detail: "正在写入并核验 \(item.app.displayName)",
            completed: journal.results.filter { $0.outcome == .succeeded }.count, total: total)
        let started = ProcessInfo.processInfo.systemUptime
        let checkPreviousWrite = journal.writingAppID == item.app.id
        journal.writingAppID = item.app.id
        try saveCellularJournal(journal)
        do {
            let current = try await appStore.fetchAll().first { $0.id == item.app.id }
            if let current, Self.hasSameCellularSigningIdentity(current, as: item) {
                if Self.cellularSnapshotChanged(current, from: item.app) {
                    if try await confirmedNewerCellularProfiles(current, replacing: item) {
                        journal.results.append(.init(app: current, outcome: .succeeded,
                            duration: ProcessInfo.processInfo.systemUptime - started, failure: nil))
                        try? await logStore?.append(category: .renewal,
                            message: "蜂窝续签已读回确认：\(current.displayName) 的有效期已延长。")
                    } else {
                        journal.pending.append(current)
                    }
                } else if item.profile.materials.contains(where: { $0.binding.expirationDate <= Date() }) {
                    journal.pending.append(current)
                } else {
                    let app = try await writeCellularProfile(item, checkPreviousWrite: checkPreviousWrite,
                        stagedCellular: true, defersTransportRetry: true)
                    journal.results.append(.init(app: app, outcome: .succeeded,
                        duration: ProcessInfo.processInfo.systemUptime - started, failure: nil))
                }
            } else {
                journal.results.append(.init(app: current ?? item.app, outcome: .needsAction, duration: 0,
                    failure: Self.cellularRenewalFailure("安装状态或签名身份已变化，请检查这项应用后重新续签。")))
            }
        } catch {
            try Task.checkCancellation()
            if DeviceChannelTransientPolicy.isTransientChannelFailure(error)
                || (error as? ImportFailure)?.code == "SEAL-OP-001" {
                journal.lastChannelFailure = (error as? ImportFailure)?.title ?? "本地设备通道已中断"
                try? saveCellularJournal(journal)
                throw error
            }
            journal.results.append(cellularFailedItem(item.app, started: started, error: error))
        }
        journal.prepared.removeFirst()
        if journal.readyCount == 0 { journal.flushPreparedBeforeMoreOnlineWork = nil }
        journal.writingAppID = nil
        try saveCellularJournal(journal)
    }

    private static func cellularSnapshotChanged(_ current: AppRecord, from original: AppRecord) -> Bool {
        current.lastSignedAt != original.lastSignedAt
            || current.lastInstalledAt != original.lastInstalledAt
            || current.signingTargets != original.signingTargets
    }

    private static func hasSameCellularSigningIdentity(_ current: AppRecord, as item: PreparedRenewalProfile) -> Bool {
        guard current.belongsInInstalledList, current.pendingSignedSnapshot?.installAttemptID == nil,
              current.mappedBundleIdentifier == item.app.mappedBundleIdentifier else { return false }
        // Older records can lack a complete signer. The existing write path validates these.
        guard cellularSnapshotChanged(current, from: item.app) else { return true }
        let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(item.profile.certificateSerialNumber)
        let bundles = [item.profile.mappedMainBundleID] + item.app.extensions.compactMap(\.mappedBundleIdentifier)
        return current.accountID == item.accountID
            && current.effectiveSigningTeamID?.caseInsensitiveCompare(item.profile.teamID) == .orderedSame
            && current.signedDeviceIdentifier?.caseInsensitiveCompare(item.profile.deviceIdentifier) == .orderedSame
            && current.certificateSerialNumber.map(SigningCertificateSelectionPolicy.normalizedSerialNumber) == serial
            && current.signingTargets.count == bundles.count
            && Set(current.signingTargets.map(\.bundleIdentifier)) == Set(bundles)
    }

    private func confirmedNewerCellularProfiles(_ current: AppRecord, replacing item: PreparedRenewalProfile) async throws -> Bool {
        try await validatePreparedSealProfile(item, current: current)
        guard let previousExpiry = item.app.expiryDate, let currentExpiry = current.expiryDate,
              currentExpiry > max(previousExpiry, Date()),
              let main = current.signingTargets.first(where: { $0.bundleIdentifier == item.profile.mappedMainBundleID })
        else { return false }
        let bindings = current.signingTargets.compactMap { target -> ProvisioningProfileBinding? in
            guard let uuid = target.profileUUID, !uuid.isEmpty,
                  let expected = item.profile.binding(forBundle: target.bundleIdentifier),
                  let expectedCreation = expected.creationDate,
                  let actualCreation = target.profileCreationDate,
                  actualCreation >= expectedCreation,
                  target.profileExpirationDate >= expected.expirationDate,
                  target.profileExpirationDate >= currentExpiry,
                  target.teamIdentifier.caseInsensitiveCompare(item.profile.teamID) == .orderedSame,
                  target.deviceIdentifiers.contains(where: {
                      $0.caseInsensitiveCompare(item.profile.deviceIdentifier) == .orderedSame
                  }) else { return nil }
            return ProvisioningProfileBinding(
                bundleIdentifier: uuid == main.profileUUID ? main.bundleIdentifier : target.bundleIdentifier,
                profileUUID: uuid, profileName: target.profileName, teamIdentifier: target.teamIdentifier,
                creationDate: target.profileCreationDate, expirationDate: target.profileExpirationDate,
                certificateSerialNumbers: target.certificateSerialNumbers, deviceIdentifiers: target.deviceIdentifiers,
                entitlements: target.entitlements
            )
        }
        guard bindings.count == current.signingTargets.count else { return false }
        return try await ProfileOnlyProvisioningProfileInstaller.shared.verifyExistingProfiles(
            bindings, certificateSerialNumber: item.profile.certificateSerialNumber,
            channel: installChannel, expectedDeviceIdentifier: item.profile.deviceIdentifier,
            operationCoordinator: operationCoordinator
        )
    }

    func finishStagedCellularRenewal(token: String) throws -> CellularRenewalResult {
        let journal = try readCellularJournal(token: token)
        guard journal.needsCellularRestoration != true else {
            throw Self.cellularRenewalFailure("请先确认蜂窝数据已恢复。")
        }
        guard journal.pending.isEmpty, journal.readyCount == 0 else {
            if let lastChannelFailure = journal.lastChannelFailure {
                throw Self.cellularRenewalFailure("\(lastChannelFailure)，尚有 \(journal.readyCount) 个应用未完成写入核验。")
            }
            throw Self.cellularRenewalFailure("本轮续签尚未完成。重新运行快捷指令时，将重新申请描述文件。")
        }
        return CellularRenewalResult(startedAt: journal.startedAt, completedAt: journal.completedAt, items: journal.results)
    }

    func stagedCellularWaitingMessage(token: String) throws -> String? {
        let journal = try readCellularJournal(token: token)
        let remaining = journal.pending.count + journal.readyCount
        guard remaining > 0 else { return nil }
        let report = CellularRenewalResult(startedAt: journal.startedAt, completedAt: nil, items: journal.results)
        let reason = journal.lastChannelFailure ?? "本轮续签已暂停"
        return "\(reason)。\(report.counts.shortcutSummary)另有 \(remaining) 个未完成。重新运行将申请新一轮描述文件。"
    }

    func acknowledgeStagedCellularRenewal(token: String) throws {
        _ = try finishStagedCellularRenewal(token: token)
        try FileManager.default.removeItem(at: Self.cellularJournalURL)
        cellularVerifiedSecrets.removeAll()
    }

    private func readCellularJournal(token: String? = nil, allowExpired: Bool = false) throws -> CellularRenewalJournal {
        let journal = try JSONDecoder().decode(
            CellularRenewalJournal.self, from: Data(contentsOf: Self.cellularJournalURL)
        )
        guard (token == nil || token == journal.activeToken),
              allowExpired || Date().timeIntervalSince(journal.startedAt) < 48 * 60 * 60 else {
            throw Self.cellularRenewalFailure("续签凭据已失效，请重新开始。")
        }
        return journal
    }

    private func saveCellularJournal(_ journal: CellularRenewalJournal, replacingPreviousRound: Bool = false) throws {
        var journal = journal
        if journal.phase == "done", journal.completedAt == nil { journal.completedAt = Date() }
        try writeCellularJournal(journal, at: Self.cellularJournalURL,
            identity: .init(token: journal.token, attemptToken: journal.attemptToken),
            replacingPreviousRound: replacingPreviousRound)
    }

    private func saveLegacyCellularBatch(_ batch: CellularRenewalBatch, replacingPreviousRound: Bool = false) throws {
        try writeCellularJournal(batch, at: legacyCellularJournalURL,
            identity: .init(token: batch.token, attemptToken: nil),
            replacingPreviousRound: replacingPreviousRound)
    }

    private func writeCellularJournal(
        _ journal: some Encodable, at url: URL,
        identity: CellularRenewalRoundIdentity, replacingPreviousRound: Bool
    ) throws {
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if replacingPreviousRound {
            // Retain one private audit snapshot, including uncertain write UUIDs. It is
            // never loaded as new-round material, and no device profiles are deleted.
            if files.fileExists(atPath: url.path) {
                let previous = try Data(contentsOf: url)
                let archive = url.deletingPathExtension().appendingPathExtension("previous.json")
                try previous.write(to: archive, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        } else {
            guard let current = try? JSONDecoder().decode(CellularRenewalRoundIdentity.self, from: Data(contentsOf: url)),
                  current.accepts(identity) else {
                throw Self.cellularRenewalFailure("本轮续签已结束或已重新开始，旧结果不会覆盖新一轮。")
            }
        }
        try JSONEncoder().encode(journal).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    nonisolated static func isCellularPreparationTransportFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let failure = error as? ImportFailure {
            return failure.condition == .appleRequestTransportUnavailable
                || failure.condition == .authenticationEnvironmentServiceUnavailable
        }
        if AppleServiceFailurePolicy.isAnisetteAllServersNetworkFailure(error) { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            // Retry the handshake, with system trust evaluation still enabled.
            let code = URLError.Code(rawValue: nsError.code)
            if code == .secureConnectionFailed { return true }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
           isCellularPreparationTransportFailure(underlying) { return true }
        return AppleServiceFailurePolicy.isNetworkError(error)
    }

    private static func isCellularReinstallFallback(_ error: Error) -> Bool {
        guard let failure = error as? ImportFailure else { return false }
        return ["SEAL-PROFILE-332", "SEAL-PROFILE-335", "SEAL-ENTITLEMENT-401", "SEAL-ENTITLEMENT-402"].contains(failure.code)
    }

    private func cellularFailedItem(_ app: AppRecord, started: TimeInterval, error: Error) -> CellularRenewalItem {
        .init(app: app, outcome: .failed, duration: ProcessInfo.processInfo.systemUptime - started,
            failure: (error as? ImportFailure) ?? Self.cellularRenewalFailure(error.localizedDescription))
    }

    /// Scoped to the caller's current batch. No profile cache survives into a new run.
    func prepareSealProfileForRenewal(
        app: AppRecord, expectedDeviceIdentifier: String?
    ) async throws -> PreparedRenewalProfile? {
        guard app.isSeal, !app.usesImportedSigningCertificate else { return nil }
        let savedDevice = if let expectedDeviceIdentifier { expectedDeviceIdentifier }
            else { await installChannel.storedDeviceIdentifier() }
        guard let device = savedDevice, !device.isEmpty else { return nil }
        var verifiedSecrets: [UUID: AccountSecret] = [:]
        do {
            try Task.checkCancellation()
            try? await logStore?.append(category: .renewal, message: "Seal 本轮描述文件开始并行准备，实际写入仍在其他应用结束后执行")
            let prepared = try await prepareStagedCellularApp(app, device: device, verifiedSecrets: &verifiedSecrets)
            try Task.checkCancellation()
            return prepared
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ImportFailure where ProvisioningProfileBinding.hasExhaustedRenewalRetry(failure) {
            // The serial write phase must settle this item, not start a second request pair.
            throw failure
        } catch {
            if !Task.isCancelled {
                try? await logStore?.append(category: .renewal, level: .info,
                    message: "Seal 并行材料准备未完成，执行到 Seal 时重新核对并按原流程处理：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
            }
            return nil
        }
    }

    private func prepareStagedCellularApp(
        _ app: AppRecord, device: String, verifiedSecrets: inout [UUID: AccountSecret]
    ) async throws -> PreparedRenewalProfile? {
        try Task.checkCancellation()
        let live = await liveProfileOnlyIdentity(for: app)
        let accounts = try await accountRepository.fetchAll()
        let resolution = RenewalAccountResolver.resolve(
            recordedAccountID: app.accountID, recordedTeamID: live?.teamIdentifier ?? app.effectiveSigningTeamID,
            accounts: accounts, fallbackAccountID: nil
        )
        guard case .resolved(let accountID) = resolution else {
            throw Self.cellularRenewalFailure(RefreshPlanner.reason(for: resolution, hasAddedAccounts: !accounts.isEmpty))
        }
        guard let account = accounts.first(where: { $0.id == accountID }),
           !app.isSealUpdateCandidate,
           !app.needsIPAImport || ProfileOnlyRenewalPolicy.hasPersistedTargetsForRenewal(app),
           let target = app.mappedBundleIdentifier,
           let serial = ProfileOnlyRenewalPolicy.effectiveCertificateSerialNumber(app: app, liveIdentity: live),
           !MemoryLimitPreference.requiresFullResign(for: app),
           await shouldUseProfileOnlyRenewal(
             app: app, liveIdentity: live, teamIdentifier: account.teamID, deviceIdentifier: device,
             targetBundleIdentifier: target, selectedCertificateSerialNumber: serial,
             forceResign: true, installAfterSigning: true
           ) else { return nil }

        // Don't request a profile that the write phase cannot verify.
        if app.isSeal, live == nil {
            throw Self.cellularRenewalFailure("请在「已安装」中单独续签 Seal。")
        }
        // Both versions of the cellular shortcut and batch prefetch use this path.
        // nil sends this item to full signing, never to profile injection.
        if app.isSeal, try await requiresSealBootstrap(app, live: live, accounts: accounts) {
            try? await logStore?.append(category: .renewal,
                message: "Seal 首次本机接管：跳过描述文件预取，转完整重签并安装。")
            return nil
        }

        try Task.checkCancellation()
        do {
            let secret: AccountSecret
            if let verified = verifiedSecrets[account.id] {
                secret = verified
            } else {
                guard let stored = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                    throw Self.cellularRenewalFailure("请重新验证用于续签的 Apple ID。")
                }
                secret = try await ensurePortalSession(account: account, secret: stored, operation: .validateAccount)
                verifiedSecrets[account.id] = secret
            }
            try Task.checkCancellation()
            let profile = try await prepareCellularProfile(
                app: app, account: account, secret: secret, device: device,
                target: target, serial: serial, live: live
            )
            try Task.checkCancellation()
            return .init(app: app, accountID: account.id, profile: profile)
        } catch where Self.isCellularReinstallFallback(error) {
            verifiedSecrets.removeValue(forKey: account.id)
            return nil
        } catch {
            verifiedSecrets.removeValue(forKey: account.id)
            throw error
        }
    }

    private func prepareCellularReinstall(_ app: AppRecord, device: String, token: String) async throws -> PreparedCellularReinstall {
        guard let roundID = UUID(uuidString: token),
              let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.belongsInInstalledList, current.mappedBundleIdentifier == app.mappedBundleIdentifier,
              let bundleID = current.mappedBundleIdentifier,
              let previousExpiry = current.effectiveSigningExpirationDate else {
            throw Self.cellularRenewalFailure("无法核对当前应用的安装身份或有效期，无法准备覆盖安装。")
        }
        let signedApp: AppRecord
        if let snapshot = current.pendingSignedSnapshot,
           snapshot.networkRoute == .cellular, let identity = snapshot.identity,
           snapshot.renewalRoundID == roundID, identity.bundleIdentifier == bundleID,
           identity.deviceIdentifier?.caseInsensitiveCompare(device) == .orderedSame,
           snapshot.expiryDate.map({ $0 > max(previousExpiry, Date()) }) == true,
           current.hasSignedArtifact,
           let signedPath = current.signedIPARelativePath,
           (try? await fileStore.exists(relativePath: signedPath)) == true {
            signedApp = current
        } else {
            guard current.pendingSignedSnapshot?.installAttemptID == nil else {
                throw Self.cellularRenewalFailure("上一次覆盖安装还未确认，请先检查安装结果。")
            }
            guard (try? await fileStore.exists(relativePath: current.ipaRelativePath)) == true else {
                throw Self.cellularRenewalFailure("此应用需要重新签名，请先导入原始 IPA。")
            }
            let accounts = try await accountRepository.fetchAll()
            let resolution = RenewalAccountResolver.resolve(
                recordedAccountID: current.accountID, recordedTeamID: current.effectiveSigningTeamID,
                accounts: accounts, fallbackAccountID: nil
            )
            guard case .resolved(let accountID) = resolution else {
                throw Self.cellularRenewalFailure(RefreshPlanner.reason(for: resolution, hasAddedAccounts: !accounts.isEmpty))
            }
            signedApp = try await signAndInstall(
                appID: current.id, accountID: accountID, requestedBundleIdentifier: bundleID,
                installAfterSigning: false, forceResign: true, requiresFullReinstall: true,
                deferredSigningDeviceIdentifier: device, signingNetworkRoute: .cellular,
                progress: { _ in }, allowsSealCertificateRecovery: false, stagesCellularReinstall: true,
                renewalRoundID: roundID
            )
        }
        guard let hash = signedApp.signedIPASHA256, let snapshot = signedApp.pendingSignedSnapshot,
              snapshot.renewalRoundID == roundID,
              let profileUUID = snapshot.provisioningProfileUUID,
              let expiry = snapshot.expiryDate, expiry > max(previousExpiry, Date()) else {
            throw Self.cellularRenewalFailure("新签名包的有效期没有延长，无法完成续签。")
        }
        return .init(app: current, artifactSHA256: hash, profileUUID: profileUUID, effectiveExpiry: expiry)
    }

    private func applyCellularReinstall(_ item: PreparedCellularReinstall) async throws -> CellularRenewalItem {
        let started = ProcessInfo.processInfo.systemUptime
        func success(_ app: AppRecord) -> CellularRenewalItem {
            .init(app: app, outcome: .succeeded, duration: ProcessInfo.processInfo.systemUptime - started,
                  failure: nil, installedNewIPA: true)
        }
        do {
            guard let current = try await appStore.fetchAll().first(where: { $0.id == item.app.id }),
                  current.signedIPASHA256 == item.artifactSHA256 else {
                throw Self.cellularRenewalFailure("已签名的续签包已被替换，请重新准备续签。")
            }
            if current.signedArtifactStatus == .installed, current.pendingSignedSnapshot == nil,
               current.provisioningProfileUUID?.caseInsensitiveCompare(item.profileUUID) == .orderedSame {
                return success(current)
            }
            if current.isSeal, let selfReplacement {
                switch try await selfReplacement.reconcileAtLaunch() {
                case .none: break
                default: throw MinimuxerInstallChannel.installReplyUnavailableFailure
                }
            }
            guard !Self.cellularSnapshotChanged(current, from: item.app),
                  current.pendingSignedSnapshot?.provisioningProfileUUID == item.profileUUID,
                  item.effectiveExpiry > Date() else {
                throw Self.cellularRenewalFailure("应用签名状态已变化，请重新准备续签。")
            }
            let installed = try await installSignedArtifact(
                appID: current.id, showsConnectionStage: false, usesCellularLoopback: true,
                expectedArtifactSHA256: item.artifactSHA256, progress: { _ in }
            )
            guard installed.signedArtifactStatus == .installed, installed.pendingSignedSnapshot == nil else {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            return success(installed)
        } catch let failure as ImportFailure where MinimuxerInstallChannel.isWaitingForInstallResult(failure) {
            let latest = try await appStore.fetchAll().first(where: { $0.id == item.app.id })
            guard let latest, latest.signedIPASHA256 == item.artifactSHA256 else { throw failure }
            if !latest.isSeal, latest.signedArtifactStatus == .installed, latest.pendingSignedSnapshot == nil,
               latest.provisioningProfileUUID?.caseInsensitiveCompare(item.profileUUID) == .orderedSame {
                return success(latest)
            }
            guard latest.isSeal || latest.pendingSignedSnapshot?.installAttemptID != nil else { throw failure }
            return .init(app: latest, outcome: .awaitingConfirmation,
                         duration: ProcessInfo.processInfo.systemUptime - started, failure: failure)
        } catch {
            try Task.checkCancellation()
            if DeviceChannelTransientPolicy.isTransientChannelFailure(error) || (error as? ImportFailure)?.code == "SEAL-OP-001" {
                throw error
            }
            return cellularFailedItem(item.app, started: started, error: error)
        }
    }

    nonisolated private static func cellularRoundLogID(_ token: String) -> String {
        "r" + token.replacingOccurrences(of: "-", with: "").prefix(12)
    }

    private func logPreparedCellularProfile(_ item: PreparedRenewalProfile, roundToken: String) async {
        for material in item.profile.materials {
            let binding = material.binding
            let uuid = "p" + (binding.profileUUID ?? "unknown").replacingOccurrences(of: "-", with: "").prefix(12)
            let created = binding.creationDate.map(SealLogTextFormatter.diagnosticTimestamp) ?? "未提供"
            try? await logStore?.append(category: .renewal,
                message: "蜂窝续签材料：轮次=\(Self.cellularRoundLogID(roundToken))，应用=\(item.app.displayName)，目标=\(binding.bundleIdentifier)，描述文件=\(uuid)，创建=\(created)，到期=\(SealLogTextFormatter.diagnosticTimestamp(binding.expirationDate))")
        }
    }

    private func prepareCellularProfile(
        app: AppRecord, account: AppleAccountRecord, secret: AccountSecret, device: String,
        target: String, serial: String, live: LiveProfileOnlyIdentity?
    ) async throws -> ProfileOnlyPortalResult {
        let root = try await fileStore.signingWorkspace(appID: app.id)
        defer { try? FileManager.default.removeItem(at: root) }
        return try await portal.prepareProfileOnlyRenewal(
            app: app, account: account, secret: secret, deviceIdentifier: device,
            originalIPAURL: try? await fileStore.fileURL(relativePath: app.ipaRelativePath),
            workspaceRoot: root, targetBundleIdentifier: target, certificateSerialNumber: serial,
            liveIdentity: live, progress: { _ in }
        )
    }

    // A restored batch may predate a self-update, account change or Keychain change.
    private func validatePreparedSealProfile(_ item: PreparedRenewalProfile, current: AppRecord) async throws {
        guard current.isSeal || item.app.isSeal else { return }
        let live = await liveProfileOnlyIdentity(for: current)
        guard current.isSeal, item.app.isSeal, !current.usesImportedSigningCertificate,
              !current.isSealUpdateCandidate,
              let live, live.teamIdentifier.caseInsensitiveCompare(item.profile.teamID) == .orderedSame,
              SelfSigningBootstrapPolicy.matchesPreparedSigner(
                  current: live.certificateSerialNumber, prepared: item.profile.certificateSerialNumber
              ) else {
            throw Self.cellularRenewalFailure("Seal 签名身份已变化，请在「已安装」中重新续签 Seal。")
        }
        let accounts = try await accountRepository.fetchAll()
        if try await requiresSealBootstrap(current, live: live, accounts: accounts) {
            throw Self.cellularRenewalFailure("请在「已安装」中单独续签 Seal，完成首次本机签名。")
        }
        try Task.checkCancellation()
    }

    private func writeCellularProfile(
        _ item: PreparedRenewalProfile, checkPreviousWrite: Bool = false, stagedCellular: Bool = false,
        defersTransportRetry: Bool = false
    ) async throws -> AppRecord {
        guard let current = try await appStore.fetchAll().first(where: { $0.id == item.app.id }),
              current.belongsInInstalledList,
              current.mappedBundleIdentifier == item.app.mappedBundleIdentifier else {
            throw Self.cellularRenewalFailure("应用签名状态已变化，请重新准备。")
        }
        try await validatePreparedSealProfile(item, current: current)
        let targets = current.signingTargets.map(\.bundleIdentifier)
        let bindings = item.profile.resolvedBindings(forBundleIdentifiers: targets)
        let expectedTargets = [item.profile.mappedMainBundleID] + item.app.extensions.compactMap(\.mappedBundleIdentifier)
        let alreadyCommitted = !targets.isEmpty && bindings.count == targets.count
            && Set(targets) == Set(expectedTargets)
            && current.signingTargets.allSatisfy { target in
                guard let uuid = bindings[target.bundleIdentifier]?.profileUUID else { return false }
                return target.profileUUID == uuid
            }
        guard current.lastSignedAt == item.app.lastSignedAt,
              current.lastInstalledAt == item.app.lastInstalledAt,
              current.signingTargets == item.app.signingTargets || alreadyCommitted else {
            throw Self.cellularRenewalFailure("应用签名状态已变化，请重新准备。")
        }
        return try await installPreparedRenewal(
            item.profile, app: current, accountID: item.accountID,
            checkPreviousWrite: checkPreviousWrite || alreadyCommitted, stagedCellular: stagedCellular,
            defersTransportRetry: defersTransportRetry, progress: { _ in }
        )
    }

    private static func cellularRenewalFailure(_ reason: String) -> ImportFailure {
        failure(reason: reason, recovery: "确认蜂窝数据已开启后重试。", code: "SEAL-RENEW-CELLULAR")
    }

    private(set) var channelRecoveryGeneration = 0
    private var channelRecovery: (generation: Int, stagedCellular: Bool, task: Task<String, Error>)?

    init(
        appStore: any AppStore,
        accountRepository: any AccountRepository,
        keychain: KeychainVault,
        fileStore: AppFileStore,
        installChannel: any InstallChannel,
        portal: ApplePortalSigningService = ApplePortalSigningService(),
        logStore: SealLogStore? = nil,
        selfReplacement: (any SelfReplacing)? = nil,
        certificateRecoveryJournal: CertificateRecoveryJournalStore? = nil,
        installRecoveryJournal: InstallRecoveryJournalStore? = nil,
        refreshQueueStore: RefreshQueueStore? = nil,
        operationCoordinator: OperationCoordinator? = nil
    ) {
        self.appStore = appStore
        self.accountRepository = accountRepository
        self.keychain = keychain
        self.fileStore = fileStore
        self.installChannel = installChannel
        self.portal = portal
        self.logStore = logStore
        self.selfReplacement = selfReplacement
        self.certificateRecoveryJournal = certificateRecoveryJournal
        self.installRecoveryJournal = installRecoveryJournal
        self.refreshQueueStore = refreshQueueStore
        self.operationCoordinator = operationCoordinator
    }

    /// Concurrent failures from the same connection share one recovery, even if
    /// one caller reaches this point just after another finished reconnecting.
    func recoverInstallChannel(
        after error: Error,
        generation: Int,
        attempt: Int,
        stagedCellular: Bool = false
    ) async throws -> String {
        try Task.checkCancellation()
        let task: Task<String, Error>
        if let recovery = channelRecovery, recovery.stagedCellular == stagedCellular,
           recovery.generation == channelRecoveryGeneration || generation != channelRecoveryGeneration {
            task = recovery.task
        } else {
            let reset = DeviceChannelTransientPolicy.requiresChannelResetBeforeRetry(error)
            let routeBudget = Duration.nanoseconds(
                Int64(DeviceChannelTransientPolicy.retryDelayNanoseconds(forAttempt: attempt))
            )
            let currentGeneration = channelRecoveryGeneration
            task = Task {
                defer { self.channelRecoveryGeneration += 1 }
                return try await HardTimeout.run(seconds: 75) { [installChannel] in
                    if reset {
                        while MinimuxerInstallChannel.nativeInstallCommandIsActive() {
                            try await Task.sleep(for: .seconds(2))
                        }
                    }
                    try Task.checkCancellation()
                    return try await ProfileOnlyProvisioningProfileInstaller.shared.recoverChannel(
                        installChannel, reset: reset, routeBudget: routeBudget, stagedCellular: stagedCellular
                    )
                }
            }
            channelRecovery = (currentGeneration, stagedCellular, task)
        }
        // Cancellation detaches this caller without canceling the shared recovery.
        return try await HardTimeout.run(seconds: 76) { try await task.value }
    }

    /// 已验证的配对记录足以申请描述文件。没有记录时才连接设备获取 UDID。
    func clearRenewalChannelFailureCooldown() async {
        await installChannel.clearFailureCooldown()
    }

    func ensureChannelReadyForBatch() async throws -> String {
        if let device = await installChannel.verifiedDeviceIdentifier() { return device }
        let startedAt = ContinuousClock.now
        do {
            // `start()` 会校验缓存 RSD 会话仍存活。将这个已核验的 UDID 传给本轮每个
            // App，避免 N 个 App 重复做同一轮隧道/RSD 诊断。
            let deviceIdentifier = try await installChannel.start()
            let elapsed = startedAt.duration(to: .now)
            try? await logStore?.append(
                category: .renewal,
                level: .info,
                message: "批量续签设备通道检查完成：耗时 \(elapsed.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))"
            )
            return deviceIdentifier
        } catch {
            let elapsed = startedAt.duration(to: .now)
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "批量续签设备通道检查失败：耗时 \(elapsed.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))；通道启动流程已完成自身重试：\(DeviceChannelTransientPolicy.diagnostic(error))",
                code: "SEAL-RENEW-CHANNEL-002"
            )
            throw error
        }
    }

    /// 预测 Seal 本轮是否走 profile-only（2026-10-04 并行优化）。
    ///
    /// 保守预测：只有**高度确信**是 profile-only 时才返回 true。
    /// 误判的代价不对称 —— 预测 profile-only 但实际 fullResign ⇒ 进程在并行中被杀（灾难）；
    /// 预测 fullResign 但实际 profile-only ⇒ 只是 Seal 多等一轮（无害）。
    /// 因此任何不确定都返回 false（走保守的串行殿后）。
    ///
    /// 检查的是 Seal 走 fullResign 的主要触发条件：
    /// - 有新版待安装（pendingSelfUpdateSource）
    /// - 无法确认已安装签名者
    /// - 账号不匹配
    ///
    /// ⚠️ 预测条件必须与 `shouldUseProfileOnlyRenewal` 的 guard 对齐（2026-10-08）：
    /// 预测只查 admissionDecision + 证书，执行时还查「账号一致、Bundle ID 一致、
    /// 设备绑定」—— 漏查会导致"预测走快路径、实际走完整重签"，Seal 在并行组里
    /// 被杀进程，整轮续签结果丢失。拿不准的一律返回 false（串行殿后，无害）。
    ///
    /// ⚠️ 本签名的字面形式不能改（R117④ 守卫做字符串断言）；完整判据在双参重载里。
    /// 无队列上下文时，用记录自身的绑定账号做预测（最优近似）。
    func predictsProfileOnlyForSeal(app: AppRecord) async -> Bool {
        await predictsProfileOnlyForSeal(app: app, accountID: app.accountID)
    }

    /// 带队列账号的预测（批量续签用）：`accountID` 取自队列项，`RenewalAccountResolver`
    /// 可能解析出与记录绑定不同的账号，此时执行侧必回落 fullResign，预测必须判 false。
    func predictsProfileOnlyForSeal(app: AppRecord, accountID: UUID?) async -> Bool {
        guard app.isSeal else { return false }
        // 执行侧要求 app.accountID == 传入的 accountID；队列没账号时无法预测。
        guard let accountID, app.accountID == accountID else { return false }
        let renewalPolicy = policy(for: app)
        // 直接调策略的 admissionDecision，不手写重复逻辑（防两处分叉）
        let predicted: ProfileOnlyRenewalPolicy.Decision =
            await renewalPolicy.admissionDecision(for: app)
        guard case .eligible = predicted else { return false }
        let liveIdentity = await renewalPolicy.liveIdentity(for: app)
        if let liveIdentity {
            guard let knownAccounts = try? await accountRepository.fetchAll() else { return false }
            guard let signerHasLocalPrivateKey = try? await hasLocalPrivateKey(
                for: liveIdentity.certificateSerialNumber, accounts: knownAccounts
            ) else { return false }
            if SelfSigningBootstrapPolicy.requiresFullResign(
                isSeal: true,
                signerSerialNumber: liveIdentity.certificateSerialNumber,
                signerHasLocalPrivateKey: signerHasLocalPrivateKey
            ) {
                return false
            }
        } else {
            // A recorded serial alone cannot predict a safe parallel self-renewal.
            return false
        }
        // 已安装签名证书必须可确认；Seal 只有在本机已有匹配私钥后才可走 profile-only。
        guard ProfileOnlyRenewalPolicy.effectiveCertificateSerialNumber(
            app: app, liveIdentity: liveIdentity
        ) != nil else { return false }
        // —— 以下三项是 shouldUseProfileOnlyRenewal 有、旧预测没有的 ——
        // ① Bundle ID 一致：执行侧 targetBundleIdentifier 按同一规则计算。
        guard let targetBundleIdentifier = try? BundleIDPolicy.targetBundleIdentifier(
            for: app,
            requestedBundleIdentifier: app.mappedBundleIdentifier ?? app.preferredBundleIdentifier
        ),
        app.mappedBundleIdentifier?.caseInsensitiveCompare(targetBundleIdentifier) == .orderedSame
        else { return false }
        // ② 设备绑定：拿不到设备标识时无法确认，保守返回 false。
        guard let deviceIdentifier = await installChannel.storedDeviceIdentifier(),
              !deviceIdentifier.isEmpty,
              ProfileOnlyRenewalPolicy.isBoundToCurrentDevice(
                  app: app,
                  deviceIdentifier: deviceIdentifier,
                  liveIdentity: liveIdentity
              )
        else { return false }
        // ③ BoxLiveProcess 能力一次性迁移待执行时，执行侧必回落完整
        // 重签，预测必须同步判 false（只读标记，不在此消费）。
        guard await boxLiveProcessCapabilityMigrationMarker() == nil else { return false }
        return true
    }

    /// 签名入口取记录：带 `SignRecordReadinessPolicy` 就绪门的有界复查。
    ///
    /// 第一次查到立即返回（常态路径零新增等待）；查不到才按策略短等复查。
    /// `fetchAll` 本身抛错时**不**复查、原样上抛 —— 那是存储故障，不是「记录未就绪」，
    /// 混进复查只会把真实故障拖慢 1.75 秒再以错误形态出现。
    /// 预算耗尽仍查不到时返回 nil（由调用点抛各自的终态错误，诊断日志的码由
    /// `diagnosticCode` 传入 —— 签名入口是 `SEAL-SIGN-404`、已签名包安装入口
    /// `installSignedArtifact` 是 `SEAL-INSTALL-719`，两处不串码），并留一条诊断：
    /// 把当时现存的 Seal 记录（ID 前缀 / 状态 / 是否待替换）写进日志 —— 2026-10-22
    /// 那次 404 连败的事后排查就卡在这里：轮次总结只剩错误码，是哪条记录、
    /// 当时还存不存在别的 Seal 记录，全被日志环形缓冲挤掉了，无从归因。
    private func fetchRecordForSigning(
        appID: UUID,
        diagnosticCode: String
    ) async throws -> AppRecord? {
        for attempt in 1...SignRecordReadinessPolicy.maxAttempts {
            if let record = try await appStore.fetchAll().first(where: { $0.id == appID }) {
                if record.isSeal && !record.isStandaloneSealCopy {
                    try SealReplacementVersion.validate(record.version, installedRenewal: record.belongsInInstalledList)
                }
                return record
            }
            guard SignRecordReadinessPolicy.shouldRecheck(afterAttempt: attempt) else {
                let sealRecords = (try? await appStore.fetchAll())?
                    .filter { $0.isSeal }
                    .map { record in
                        "\(record.id.uuidString.prefix(8))/\(record.state.rawValue)"
                            + (record.replacesInstalledAppID == nil ? "" : "/待替换")
                    } ?? []
                try? await logStore?.append(
                    category: .signing,
                    level: .error,
                    message: "应用记录缺失诊断：appID \(appID.uuidString.prefix(8)) 经 "
                        + "\(SignRecordReadinessPolicy.maxAttempts) 次复查仍不在应用库中；"
                        + "现存 Seal 记录：\(sealRecords.isEmpty ? "无" : sealRecords.joined(separator: "、"))",
                    code: diagnosticCode
                )
                return nil
            }
            try? await logStore?.append(
                category: .signing,
                level: .warning,
                message: "应用记录暂未就绪（第 \(attempt)/\(SignRecordReadinessPolicy.maxAttempts) 次查询未命中 appID \(appID.uuidString.prefix(8))），短暂等待后复查"
            )
            try await Task.sleep(
                nanoseconds: SignRecordReadinessPolicy.delayNanoseconds(afterAttempt: attempt)
            )
        }
        return nil
    }

    func signAndInstall(
        appID: UUID,
        accountID: UUID,
        requestedBundleIdentifier: String? = nil,
        selectedCertificateSerialNumber: String? = nil,
        installAfterSigning: Bool = true,
        forceResign: Bool = false,
        requiresFullReinstall: Bool = false,
        allowsFullReinstall: Bool = true,
        // 批量续签复用本轮从配对记录或设备查到的 UDID。
        prevalidatedBatchDeviceIdentifier: String? = nil,
        deferredSigningDeviceIdentifier: String? = nil,
        signingNetworkRoute: OperationNetworkRoute? = nil,
        prefetchedRenewalProfile: PreparedRenewalProfile? = nil,
        pauseCellularForInstallation: (@Sendable () async throws -> Bool)? = nil,
        connectWiFiVPN: (@Sendable () async -> Bool)? = nil,
        onCellularInstallationFinished: @Sendable () async -> Void = {},
        // 阶段信号**自带主体**（见 `SigningStageUpdate`）：证书轮换子流程推进的是
        // **另一个** App 的阶段，调用方不能假定它等于会话主体。
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        // 证书序列号一旦确定（复用缓存或新申请）即回传，供 UI 显示真实证书，
        // 避免只持有“签名开始时快照”而在失败回看时误显示“证书未准备”。
        onCertificateResolved: @Sendable @escaping (String) async -> Void = { _ in },
        // 已安装应用的续签路径只有在当前账号、设备与签名身份均完成核验后才能确定。
        // UI 据此区分「仅更新描述文件」与「完整重签并安装」，不能从用户入口猜测。
        onRenewalExecutionPath: @Sendable @escaping (RenewalExecutionPath) async -> Void = { _ in },
        // 安装阶段 IPC 传输进度（0-1），透传到 InstallChannel 的上传回调。
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        // 仅批量续签置 true：调用方的进度回调只承载 SigningStage，接不到安装通道的
        // Double 哨兵，所以上传完成时必须由这里补发一次 `.installing`。
        //
        // 覆盖范围是**本轮全部应用**（不只 Seal）：普通 App 在批量里同样会在上传完成后
        // 进入长达数分钟的 installd 安装期，不补发就整段停在「传输中」（2026-09-16 真机反馈）。
        // 单签路径保持 false —— 它的 UI 自己订阅 1.01 哨兵（SigningProgressView.onChange
        // 据此触发 Seal 回主页），保持单一来源，避免同一事件两条路径都切阶段。
        broadcastsInstallStage: Bool = false,
        // 阶段内部**可数**的完成量（第 i / N 个 Bundle ID、第 i / N 份描述文件）。
        // 界面据此决定环上要不要给百分比：有出处才给数字，没有就转弧不报数
        //（2026-09-19 设计讨论 —— 既不用假预估骗人，也不让界面全程静止）。
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void = { _ in },
        isCertificateRecoveryRun: Bool = false,
        allowsSealCertificateRecovery: Bool = true,
        stagesCellularReinstall: Bool = false,
        renewalRoundID: UUID = UUID()
    ) async throws -> AppRecord {
        let signingOperationStart = ContinuousClock.now
        try? await logStore?.append(
            category: .system,
            level: .info,
            message: "[SEAL-OP] 签名并安装: appID \(appID.uuidString.prefix(8)), 强制重签=\(forceResign)"
        )
        guard var app = try await fetchRecordForSigning(
            appID: appID,
            diagnosticCode: "SEAL-SIGN-404"
        ) else {
            throw Self.failure(
                reason: "未找到要签名的应用记录。",
                recovery: "重新导入 IPA",
                code: "SEAL-SIGN-404"
            )
        }
        if installAfterSigning { app = try await recoverUnsubmittedInstall(app) }
        let renewingInstalledApp = forceResign && installAfterSigning && app.belongsInInstalledList
            && !app.isSealUpdateCandidate
        let mayUsePending = RenewalExecutionPolicy.mayUseArtifact(
            renewing: renewingInstalledApp, roundID: renewalRoundID,
            artifactRoundID: app.pendingSignedSnapshot?.renewalRoundID,
            previousExpiry: app.effectiveSigningExpirationDate,
            artifactExpiry: app.pendingSignedSnapshot?.expiryDate
        )
        if installAfterSigning, Self.mayHavePendingNativeInstall(app) {
            if let settled = try await checkExistingNativeInstall(app, mayResubmit: mayUsePending) {
                if mayUsePending { return settled }
                // A late result belongs to the previous transaction. Renew the
                // verified installation against its new committed baseline.
                app = settled
            } else {
                guard let current = try await fetchRecordForSigning(appID: appID, diagnosticCode: "SEAL-SIGN-404") else {
                    throw Self.renewalIdentityChanged
                }
                app = current
                guard app.pendingSignedSnapshot?.installAttemptID == nil else {
                    throw MinimuxerInstallChannel.installReplyUnavailableFailure
                }
            }
        }
        if app.isSeal == false,
           app.state == .installed,
           app.hasSignedArtifact == false,
           app.signedArtifactStatus == nil,
           case .requiresFullResign = ProfileOnlyRenewalPolicy.evaluate(app: app),
           (try? await fileStore.exists(relativePath: app.ipaRelativePath)) == false {
            throw Self.failure(
                reason: "「\(app.displayName)」没有可用于完整重签的本地 IPA。",
                recovery: "导入该应用的原始 IPA 后重试；profile-only 续签会从本地权限记录或原始 IPA 重建续签数据。",
                code: "SEAL-RECOVER-002"
            )
        }
        // 一次读全，两个用途：① 找本次要签的账号；② 给「绑定账号是否悬空」这条判据提供
        // **现存账号集合**（`SigningCertificateSelectionPolicy`，理由见 SEAL-AUTH-111 的注释）。
        let knownAccounts = try await accountRepository.fetchAll()
        guard var account = knownAccounts.first(where: {
            $0.id == accountID
        }) else {
            throw Self.failure(
                reason: "签名账号记录不存在",
                recovery: "添加 Apple ID",
                code: "SEAL-AUTH-105"
            )
        }
        if app.isSeal {
            guard let currentSeal = await SelfAppMetadata.installedIdentitySnapshot(),
                  currentSeal.canSafelyIdentifySigners,
                  let currentSealMainTarget = currentSeal.mainTargetForSelfUpdate else {
                throw ImportFailure(
                    title: "无法确认当前 Seal 身份",
                    reason: "Seal 无法读取当前安装包的 Team ID 或 Bundle ID。为保护 Apple ID、证书和本机数据，本次更新已停止。",
                    recovery: "重新打开 Seal 后重试",
                    code: "SEAL-SELF-116",
                    condition: .unexpected,
                    action: .restartSeal,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
            }
            guard !app.usesImportedSigningCertificate,
                  currentSealMainTarget.signerUsesDistributionCertificate != true else {
                throw ImportFailure(
                    title: "请使用付费证书更新 Seal",
                    reason: "当前 Seal 是证书签名版，需要使用可为当前 Bundle ID 签名的同团队证书。",
                    recovery: "前往签名证书，选择或导入对应的证书和描述文件",
                    code: "SEAL-SELF-118",
                    condition: .signedArtifactInvalid,
                    route: .certificates,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
            }
            let currentSealTeam = currentSealMainTarget.teamIdentifier
            let targetBundleIdentifier = try BundleIDPolicy.targetBundleIdentifier(
                for: app,
                requestedBundleIdentifier: requestedBundleIdentifier
            )
            guard targetBundleIdentifier.caseInsensitiveCompare(
                currentSealMainTarget.bundleIdentifier
            ) == .orderedSame else {
                throw ImportFailure(
                    title: "Seal 更新包身份不一致",
                    reason: "当前 Seal 的 Bundle ID 是 \(currentSealMainTarget.bundleIdentifier)，更新包是 \(targetBundleIdentifier)。不同 Bundle ID 会被系统视为另一款 App，原有 Apple ID 和本机数据无法迁移。",
                    recovery: "重新导入与当前 Seal Bundle ID 相同的更新包",
                    code: "SEAL-SELF-117",
                    condition: .signedArtifactInvalid,
                    action: .reimportIPA,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
            }
            guard account.teamID.caseInsensitiveCompare(currentSealTeam) == .orderedSame else {
                throw ImportFailure(
                    title: "无法跨团队更新 Seal",
                    reason: "当前 Seal 属于团队 \(currentSealTeam)，所选账号属于团队 \(account.teamID)。跨团队签名会改变应用容器与 Keychain 访问组，原有 Apple ID 和本机数据无法迁移。",
                    recovery: "添加或验证当前团队的 Apple ID 后重试",
                    code: "SEAL-AUTH-115",
                    condition: .accountVerificationRequired,
                    action: .addAccount,
                    route: .account,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .authentication
                )
            }
        }
        let knownAccountIDs = Set(knownAccounts.map(\.id))
        guard var secret = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
            account.status = .needsVerification
            account.verificationFailureReason = .localCredentialsMissing
            try? await accountRepository.save(account)
            throw Self.failure(
                reason: "本机 Keychain 中缺少当前 Apple ID 的登录凭据。",
                recovery: "重新验证 Apple ID",
                code: "SEAL-AUTH-105a"
            )
        }
        let previouslyRevokedSerials: [String]
        if isCertificateRecoveryRun {
            previouslyRevokedSerials = []
        } else if let certificateRecoveryJournal {
            do {
                previouslyRevokedSerials = try await certificateRecoveryJournal
                    .revokedSerialNumbers(for: accountID)
            } catch {
                throw ImportFailure(
                    title: "证书恢复记录无法读取",
                    reason: "本机保存的证书恢复记录无法读取，为避免漏掉受影响应用，本次签名已停止。",
                    recovery: "保留当前数据，重新启动 Seal 后重试；如仍失败请导出日志",
                    code: "SEAL-CERT-240a"
                )
            }
        } else {
            previouslyRevokedSerials = []
        }
        try await validateAccountSession(
            account: account,
            secret: secret,
            selectedAccountID: accountID
        )
        secret = try await ensurePortalSession(
            account: account,
            secret: secret,
            operation: app.isSeal ? .renew : .sign
        )
        if let verifiedAccount = try await accountRepository.fetchAll().first(where: { $0.id == accountID }) {
            account = verifiedAccount
        }
        let normalizedSigningMaterial = try await normalizeCachedCertificateState(
            account: account,
            secret: secret
        )
        account = normalizedSigningMaterial.account
        secret = normalizedSigningMaterial.secret
        let accountBinding = try SigningCertificateSelectionPolicy.validateAccountAndTeam(
            for: app,
            account: account,
            knownAccountIDs: knownAccountIDs
        )
        // 账号绑定不可用（悬空 / 压根没记过）⇒ 本轮是按**同 Team** 放行的，必须留痕：
        // 否则日志里只看到「续签成功」，既说不出用的是哪个账号、也看不出「记录已经过期」。
        // ⚠️ 只记 email 的掩码形式（日志会脱敏 UUID）。
        // 🔴 两种成因**分开记**：悬空 = 用户删过 Apple ID（重新添加会拿到新 UUID）；
        //    缺绑定 = 这条记录是设备端扫回来的（本地从未签过）。两者下一步动作不同，
        //    折成一条会丢掉归因能力（2026-09-25 构建 43 真机：扫回的记录全部报
        //    `SEAL-AUTH-110`，日志里既没有回退记录、也看不出它其实是「扫回的」）。
        switch accountBinding {
        case .consistent:
            break
        case .recoveredFromDanglingBinding:
            try? await logStore?.append(
                category: .signing,
                level: .info,
                message: "续签账号回退：\(app.name) 记录的签名账号已不在账号库中，"
                    + "按同 Team（\(account.teamID)）改用 \(account.maskedEmail) 续签。",
                code: "SEAL-AUTH-111a"
            )
        case .recoveredFromMissingBinding:
            try? await logStore?.append(
                category: .signing,
                level: .info,
                message: "续签账号回退：\(app.name) 没有记录签名账号（设备端扫回重建的记录），"
                    + "按同 Team（\(account.teamID)）改用 \(account.maskedEmail) 续签。",
                code: "SEAL-AUTH-111b"
            )
        }
        let effectiveCertificateSerialNumber = try SigningCertificateSelectionPolicy
            .resolvedSerialNumber(
                for: app,
                account: account,
                requestedSerialNumber: selectedCertificateSerialNumber,
                knownAccountIDs: knownAccountIDs
            )
        // 尽早回传实际使用的证书序列号（覆盖复用缓存证书、直接走已签包的路径）。
        if let resolvedCertificateSerialNumber = effectiveCertificateSerialNumber {
            await onCertificateResolved(resolvedCertificateSerialNumber)
        }
        let targetBundleIdentifier = try BundleIDPolicy.targetBundleIdentifier(
            for: app,
            requestedBundleIdentifier: requestedBundleIdentifier
        )
        try await bindInstalledOverwrite(&app, bundleIdentifier: targetBundleIdentifier)
        let workspaceRoot = try await fileStore.signingWorkspace(appID: appID)
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }
        let originalState = app.state
        let originalSecret = secret
        let originalAccount = account
        var didPersistNewSignedArtifact = false
        let certificateRotationState = CertificateRotationTransactionState()
        // 自续签从证书轮换开始就不能被锁屏/切后台挂起。安装阶段原有保活只覆盖最后一步，
        // 无法保护撤证后到新包安装前的关键窗口，因此 Seal 自身持有贯穿整条链路的后台任务。
        //
        // ⚠️ 下面那条日志**只陈述保活的目的，不宣称覆盖了哪些步骤**（2026-09-26，构建 49 真机）。
        // 它写在**续签路径判定之前**（profile-only 会在 `renewProfilesOnly` 直接 return），
        // 条件只有「需贯穿保活 && installAfterSigning」⇒ 走 profile-only 时照样打印。
        // 旧文案「覆盖证书、描述文件、签名和安装」因此与同一秒的「续签路径已确认：仅更新
        // 描述文件；不会重新签名、打包或安装 IPA。」自相矛盾（真机 11:57:02 两行紧邻）——
        // 用户要求「没有做的事不写」，所以改成陈述这个后台任务干什么，两条路径上都成立。
        let selfRenewalBackgroundTask = await MainActor.run {
            policy(for: app).needsExtendedBackgroundTask && installAfterSigning
                ? UIApplication.shared.beginBackgroundTask(withName: "Seal Self Renewal")
                : UIBackgroundTaskIdentifier.invalid
        }
        if selfRenewalBackgroundTask != .invalid {
            try? await logStore?.append(category: .renewal, message: "Seal 自续签事务：后台保活已启动，避免续签过程中被锁屏或切后台挂起")
        }
        defer {
            if selfRenewalBackgroundTask != .invalid {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(selfRenewalBackgroundTask)
                }
            }
        }
        // 阶段信号必须**自带主体**：证书轮换子流程会在同一条父会话里推进**另一个** App
        // （含 Seal 自己）的阶段，调用方若用「会话主体」去判断就会得出错误结论
        //（构建 31 真机：Seal 自替换不回主屏 ⇒ 抽屉停在「正在验证安装」）。
        // `app` 是会被后续步骤改写的 `var`，而 `@Sendable` 闭包不能捕获可变局部变量
        // ⇒ 先取一份不可变快照（主体只用到 id / 显示名 / 是否 Seal，三者全程不变）。
        let signingSubject = SigningStageSubject(app: app)
        let pairedDevice = deferredSigningDeviceIdentifier ?? prevalidatedBatchDeviceIdentifier
        let verifiedDevice = if let pairedDevice { pairedDevice } else { await installChannel.verifiedDeviceIdentifier() }
        let deferredDevice = installAfterSigning ? verifiedDevice : nil
        let connectPrepared: (@Sendable () async throws -> OperationNetworkRoute?)?
        if let deferredDevice {
            connectPrepared = {
                try await self.connectPreparedAppleIDInstallation(
                    deferredDevice, pauseCellular: pauseCellularForInstallation, connectWiFiVPN: connectWiFiVPN
                )
            }
        } else {
            connectPrepared = nil
        }
        // 本轮的证书轮换可能撤销旧证书 ⇒ 受影响的已安装应用必须重签重装。
        // 记下**真正恢复成功的** appID：失败路径要靠它算出「还有谁没恢复」，
        // 否则日志只能说「有影响」、说不出「是谁」（见 `failureWithRotationConsequence`）。
        var recoveredAffectedAppIDs: Set<UUID> = []

        do {
            try Task.checkCancellation()
            let deviceIdentifier: String
            if let deferredDevice {
                deviceIdentifier = deferredDevice
            } else if installAfterSigning {
                await progress(.init(stage: .waitingForChannel, subject: signingSubject))
                deviceIdentifier = try await startInstallChannelInCurrentRound(connectWiFiVPN: connectWiFiVPN)
            } else if let storedDeviceIdentifier = await installChannel.storedDeviceIdentifier(),
                      !storedDeviceIdentifier.isEmpty {
                deviceIdentifier = storedDeviceIdentifier
            } else {
                throw Self.failure(
                    reason: "请到「我的」→「设备」检查配对状态。",
                    recovery: "检查设备连接",
                    code: "SEAL-PAIR-203b"
                )
            }
            if deferredDevice == nil && installAfterSigning {
                try await updateState(appID: appID, stage: .preparingAccount)
            }
            await progress(.init(stage: .preparingAccount, subject: signingSubject))

            // 续签 = 覆盖安装**已经存在**的应用（`belongsInInstalledList` 只对已装应用为真）。
            // 单独立一个名字，是因为下面三处都要用同一个判据，写三遍必然漂移。
            let isInstalledRenewal = app.belongsInInstalledList && forceResign && installAfterSigning
            // 🔴 **记录之外的实时身份通道**（2026-09-26，构建 46 真机）。
            //
            // `ProfileOnlyRenewalPolicy.evaluate(app:)` 只看持久化记录，而 Seal 自身的记录
            // 由 `SelfAppRegistrar` 维护 —— 它**从不写** `signedDeviceIdentifier` /
            // `signingTargets` / `signedIPARelativePath`（⇒ `hasSignedArtifact` 恒为 false）
            // ⇒ 2026-09-25 那次「不按身份排除 Seal」在真机上**一次都没生效过**。
            // 构建 46 日志证据：01:24:30「开始续签：Seal」紧接着就是「续签路径已确认：
            // 需要完整重签并安装」，而且**没有** `SEAL-PROFILE-363` ⇒ 是在准入处就返回了 false。
            //
            // 上游 SideStore 的 `refresh` 准入是**已安装产物的签名证书**，不看记录；
            // 本仓对自身的等价物就是后台读取运行包的 CMS 身份快照。
            let liveProfileOnlyIdentity = await liveProfileOnlyIdentity(for: app)
            var useProfileOnlyRenewal = if app.isSealUpdateCandidate || requiresFullReinstall {
                false
            } else {
                await shouldUseProfileOnlyRenewal(
                    app: app,
                    liveIdentity: liveProfileOnlyIdentity,
                    teamIdentifier: account.teamID,
                    deviceIdentifier: deviceIdentifier,
                    targetBundleIdentifier: targetBundleIdentifier,
                    selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                    forceResign: forceResign,
                    installAfterSigning: installAfterSigning
                )
            }
            if useProfileOnlyRenewal, MemoryLimitPreference.requiresFullResign(for: app) {
                useProfileOnlyRenewal = false
                let requestedMode = MemoryLimitPreference.mode(app.originalBundleIdentifier)
                let appliedMode = app.appliedMemoryLimitMode.map { String($0) } ?? "未知"
                try? await logStore?.append(
                    category: .renewal,
                    level: .info,
                    message: "提高内存限制设置与已安装包不一致（当前 \(requestedMode)，已应用 \(appliedMode)），本次完整签名一次以应用新设置：\(app.name)",
                    code: "SEAL-PROFILE-368"
                )
            }
            if useProfileOnlyRenewal, app.isSeal,
               try await requiresSealBootstrap(app, live: liveProfileOnlyIdentity, accounts: knownAccounts,
                                           preferredAccountID: accountID, preferredSecret: secret) {
                useProfileOnlyRenewal = false
                try? await logStore?.append(
                    category: .renewal,
                    level: .info,
                    message: "首次本机接管：本机未保存原安装包的签名私钥，本次将完整重签 Seal。"
                )
            }
            // The channel was verified above; injection still handles connection
            // loss and verifies every fresh profile by reading it back.
            var profileOnlyRequiresNewCertificate = false
            var installedEntitlementsForFallback: [String: [String: ProvisioningEntitlementValue]] = [:]
            if stagesCellularReinstall, !app.isSeal,
               let running = await InstalledAppScanner().signingIdentity(for: targetBundleIdentifier),
               running.isComplete, running.canSafelyIdentifySigners,
               running.targets.allSatisfy({ $0.signedEntitlements != nil }) {
                installedEntitlementsForFallback = Dictionary(uniqueKeysWithValues: running.targets.compactMap { target in
                    target.signedEntitlements.map { (target.bundleIdentifier, $0) }
                })
            }
            if isInstalledRenewal, !allowsFullReinstall, !useProfileOnlyRenewal {
                throw Self.failure(
                    reason: "本应用需要重新签名并覆盖安装。",
                    recovery: "请在 Seal 内手动处理",
                    code: "SEAL-PROFILE-332"
                )
            }
            if isInstalledRenewal {
                await onRenewalExecutionPath(
                    useProfileOnlyRenewal ? .profileOnly : .fullResign
                )
            }
            if installAfterSigning, mayUsePending, (!forceResign || app.pendingSignedSnapshot?.identity != nil),
               (!isInstalledRenewal || allowsFullReinstall), !requiresFullReinstall,
               SignedArtifactSnapshot.canReuseCustomization(app),
               MemoryLimitPreference.cachedArtifactMatchesPreference(for: app),
               let cachedInstall = try await installCachedSignedIPAIfPossible(
                app: app,
                account: account,
                targetBundleIdentifier: targetBundleIdentifier,
                certificateSerialNumber: effectiveCertificateSerialNumber,
                deviceIdentifier: deviceIdentifier,
                connectForInstallation: connectPrepared,
                progress: progress,
                onInstallProgress: onInstallProgress,
                broadcastsInstallStage: broadcastsInstallStage
            ) {
                await onCellularInstallationFinished()
                return cachedInstall
            }

            if useProfileOnlyRenewal {
                let preflightElapsed = signingOperationStart.duration(to: .now)
                try? await logStore?.append(
                    category: .renewal,
                    level: .info,
                    message: "profile-only 续签前置检查耗时：\(preflightElapsed.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))：\(app.name)"
                )
                // 设备端不做旧 profile 前置枚举；新 profile 注入后由 installer 逐份读回确认。
                guard let profileOnlyCertificateSerialNumber =
                    ProfileOnlyRenewalPolicy.effectiveCertificateSerialNumber(
                        app: app,
                        liveIdentity: liveProfileOnlyIdentity
                    ) else {
                    throw Self.failure(
                        reason: "无法确认当前安装包的签名证书。",
                        recovery: "重新读取安装包身份后重试",
                        code: "SEAL-PROFILE-361"
                    )
                }
                do {
                    let renewed = try await renewProfilesOnly(
                        app: app,
                        account: account,
                        secret: secret,
                        deviceIdentifier: deviceIdentifier,
                        certificateSerialNumber: profileOnlyCertificateSerialNumber,
                        liveIdentity: liveProfileOnlyIdentity,
                        prefetchedProfile: prefetchedRenewalProfile,
                        // 快路径不会读取此文件；旧记录缺签名目标时才由门户层解包回退。
                        // 原包缺失不能阻断已有完整身份的描述文件续签。
                        originalIPAURL: try? await fileStore.fileURL(relativePath: app.ipaRelativePath),
                        workspaceRoot: workspaceRoot,
                        targetBundleIdentifier: targetBundleIdentifier,
                        connectForWriting: connectPrepared,
                        progress: progress,
                        onWorkUnits: onWorkUnits,
                        onCertificateResolved: onCertificateResolved
                    )
                    await onCellularInstallationFinished()
                    return renewed
                } catch let failure as ImportFailure where allowsFullReinstall
                    && ["SEAL-PROFILE-335", "SEAL-ENTITLEMENT-401", "SEAL-ENTITLEMENT-402"].contains(failure.code) {
                    if failure.code == "SEAL-PROFILE-335" {
                        profileOnlyRequiresNewCertificate = true
                    } else {
                        guard !app.isSeal,
                              let running = await InstalledAppScanner().signingIdentity(for: targetBundleIdentifier),
                              running.isComplete, running.canSafelyIdentifySigners,
                              running.targets.allSatisfy({ $0.signedEntitlements != nil }) else {
                            throw failure
                        }
                        installedEntitlementsForFallback = Dictionary(uniqueKeysWithValues: running.targets.compactMap { target in
                            target.signedEntitlements.map { (target.bundleIdentifier, $0) }
                        })
                    }
                    useProfileOnlyRenewal = false
                    await onRenewalExecutionPath(.fullResign)
                    try? await logStore?.append(
                        category: .renewal,
                        level: .warning,
                        message: "仅更新描述文件无法完成，改为准备完整重签并核验签名产物：\(app.name)（\(failure.code)）"
                    )
                }
            }

            let originalURL = try await fileStore.fileURL(
                relativePath: app.ipaRelativePath
            )
            let preferredIconData: Data?
            // 自定义图标必须写入待签名 IPA；只更新 AppRecord 会让 Seal 内列表换图，
            // 但自替换安装到桌面的仍是原图。nil 时不改 IPA，保留 Seal 的 AppIcon 深色/着色资源。
            if let preferredIconPath = app.preferredIconRelativePath {
                preferredIconData = try await fileStore.read(relativePath: preferredIconPath)
            } else {
                preferredIconData = nil
            }
            // 不在每次签名前扫描设备并预先撤销证书。先尝试正常复用或申请；
            // 原有配额/身份失败回退仍走下方的安全检查和证书处理流程。
            let signSelectedSerial = profileOnlyRequiresNewCertificate
                ? selectedCertificateSerialNumber
                : effectiveCertificateSerialNumber
            let profileBaseline: AppRecord?
            if let replacedID = app.replacesInstalledAppID {
                profileBaseline = try await appStore.fetchAll().first {
                    $0.id == replacedID && $0.belongsInInstalledList
                }
            } else {
                profileBaseline = nil
            }
            let requiresExpirationExtension = stagesCellularReinstall
                || (isInstalledRenewal && !app.isSealUpdateCandidate && !requiresFullReinstall)
            let portalResult: PortalSigningResult = try await SigningMaterialQueue.shared.withAccess(accountID) {
                guard let latest = try await self.keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
                    throw CredentialRecoveryPolicy.unavailableKeyFailure(operation: .sign)
                }
                let currentSecret = secret.preservingSigningMaterial(from: latest)
                // 多份 Seal 可能共用同一个签名者。此时一律先核对全部引用。
                let installedRecords = try? await self.appStore.fetchAll()
                let hasOtherSeal = installedRecords?.contains {
                    $0.belongsInInstalledList && $0.isStandaloneSealCopy
                } ?? true
                let portalResult: PortalSigningResult
                do {
                    portalResult = try await self.portal.sign(
                        app: app,
                        account: account,
                        secret: currentSecret,
                        deviceIdentifier: deviceIdentifier,
                        originalIPAURL: originalURL,
                        workspaceRoot: workspaceRoot,
                        targetBundleIdentifier: targetBundleIdentifier,
                        preferredIconData: preferredIconData,
                        selectedCertificateSerialNumber: signSelectedSerial,
                        profileBaseline: profileBaseline,
                        requiresExpirationExtension: requiresExpirationExtension,
                        allowsCertificateRotation: !stagesCellularReinstall && !hasOtherSeal,
                        installedEntitlementsForFallback: installedEntitlementsForFallback,
                        persistSigningMaterial: { updatedSecret, serialNumber in
                            try await self.persistNewSigningMaterial(
                                updatedSecret,
                                serialNumber: serialNumber,
                                accountID: accountID,
                                originalSecret: originalSecret,
                                originalAccount: originalAccount
                            )
                        },
                        persistRevokedSigningMaterial: { updatedSecret, revokedSerials in
                            await certificateRotationState.record(revokedSerials)
                            try await self.recordCertificateRevocations(
                                revokedSerials,
                                accountID: accountID
                            )
                            try await self.persistRevokedSigningMaterial(
                                updatedSecret,
                                revokedSerials: revokedSerials,
                                accountID: accountID
                            )
                        },
                        progress: { stage in
                            await progress(SigningStageUpdate(stage: stage, subject: signingSubject))
                        },
                        onWorkUnits: onWorkUnits
                    )
                } catch let failure as ImportFailure where Self.isOrphanCertificateBlocking(failure) {
                    if stagesCellularReinstall, (try? await installChannel.isReady()) != true { throw failure }
                    // 同一账号可能刚完成证书写入。先复查钥匙串和 Apple 清单，再决定是否需要清理。
                    try Task.checkCancellation()
                    guard let refreshed = try await self.keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
                        throw failure
                    }
                    await self.portal.invalidateCertificatesCache(forTeamIdentifier: account.teamID)
                    let cleanupOutcome = try await self.autoCleanOrphanCertificatesIfPossible(
                        account: account,
                        secret: refreshed
                    )
                    guard cleanupOutcome == .cleaned || cleanupOutcome == .reusable,
                          let refreshedSecret = try await self.keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
                        if case .blockedByInUseKeylessCerts(let appNames, let deviceOnlyCount) = cleanupOutcome {
                            if policy(for: app).allowsRevocationPrompt == false {
                                // 自动清理回退不弹通用候选列表；Seal 自签失败有独立入口，
                                // 优先导入已有私钥，另选更换时才确认撤销当前证书。
                                throw failure
                            }
                            throw Self.inUseKeylessCertificatesFailure(
                                appNames: appNames,
                                deviceOnlyCount: deviceOnlyCount
                            )
                        }
                        throw failure
                    }
                    // 原绑定已随清理撤销，重试必须不带选中序列号，走「复用剩余证书或新建」。
                    let cleanupRetryWorkspaceRoot = workspaceRoot.appending(
                        path: "OrphanCleanupRetry-\(UUID().uuidString)"
                    )
                    portalResult = try await self.portal.sign(
                        app: app,
                        account: account,
                        secret: refreshedSecret,
                        deviceIdentifier: deviceIdentifier,
                        originalIPAURL: originalURL,
                        workspaceRoot: cleanupRetryWorkspaceRoot,
                        targetBundleIdentifier: targetBundleIdentifier,
                        preferredIconData: preferredIconData,
                        selectedCertificateSerialNumber: nil,
                        profileBaseline: profileBaseline,
                        requiresExpirationExtension: requiresExpirationExtension,
                        allowsCertificateRotation: false,
                        installedEntitlementsForFallback: installedEntitlementsForFallback,
                        persistSigningMaterial: { updatedSecret, serialNumber in
                            try await self.persistNewSigningMaterial(
                                updatedSecret,
                                serialNumber: serialNumber,
                                accountID: accountID,
                                originalSecret: originalSecret,
                                originalAccount: originalAccount
                            )
                        },
                        persistRevokedSigningMaterial: { updatedSecret, revokedSerials in
                            await certificateRotationState.record(revokedSerials)
                            try await self.recordCertificateRevocations(
                                revokedSerials,
                                accountID: accountID
                            )
                            try await self.persistRevokedSigningMaterial(
                                updatedSecret,
                                revokedSerials: revokedSerials,
                                accountID: accountID
                            )
                        },
                        progress: { stage in
                            await progress(SigningStageUpdate(stage: stage, subject: signingSubject))
                        },
                        onWorkUnits: onWorkUnits
                    )
                }

                // 历史 P12 被复用时也要持久化当前绑定；只保存新建路径会留下旧绑定。
                let persistedSecret = try await self.keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier)
                if persistedSecret != portalResult.updatedSecret {
                    try await self.persistNewSigningMaterial(
                        portalResult.updatedSecret,
                        serialNumber: portalResult.certificateSerialNumber,
                        accountID: accountID,
                        originalSecret: persistedSecret ?? originalSecret,
                        originalAccount: account
                    )
                }
                account.certificateSerialNumber = portalResult.certificateSerialNumber
                account.selectedCertificateSerialNumber = portalResult.certificateSerialNumber
                account.status = .verified
                account.verificationFailureReason = nil
                account.lastVerifiedAt = Date()
                try await self.accountRepository.save(account)
                return portalResult
            }

            let signedOutput = portalResult.signedIPAURL
            let digest = Task.detached(priority: .utility) { try AppFileStore.streamingSHA256(url: signedOutput) }
            defer { digest.cancel() }

            // Check the actual output of the signer before storing it or installing it.
            // Inventory from the input IPA is an expectation only; it is never proof that
            // those libraries survived signing or carry valid signatures.
            let signedPluginPaths = if let expected = portalResult.pluginInventory {
                try IPAPluginEdit.validateSignedArtifact(expected: expected, signedIPA: signedOutput)
            } else {
                try IPAPluginEdit.validateSignedArtifact(sourceIPA: originalURL, signedIPA: signedOutput)
            }
            try? await logStore?.append(
                category: .signing,
                level: .info,
                message: signedPluginPaths.isEmpty
                    ? "签名产物插件核验通过：无可加载插件"
                    : "签名产物插件核验通过：\(signedPluginPaths.joined(separator: "、"))"
            )

            // 新申请证书路径：portal 返回后序列号才最终确定，再回传一次（幂等）。
            await onCertificateResolved(portalResult.certificateSerialNumber)

            let signedSHA256 = try await withTaskCancellationHandler {
                try await digest.value
            } onCancel: {
                digest.cancel()
            }
            try Task.checkCancellation()
            let signedPath = try await fileStore.storeSignedIPA(
                sourceURL: signedOutput,
                appID: appID
            )
            // 两阶段提交：签名阶段写 pending 草稿，安装校验通过后转正；
            // Seal 自替换会杀本进程，由新进程的 SelfAppRegistrar 确认转正。
            applySigningResult(
                portalResult,
                signedPath: signedPath,
                accountID: accountID,
                to: &app
            )
            app.signedIPASHA256 = signedSHA256
            // ── 记录文件指纹（性能优化 2026-10-04）：缓存复用前先比对 size+mtime，
            // 命中则跳过 1.5GB 全量 SHA256。
            if let url = try? await fileStore.fileURL(relativePath: signedPath) {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                    app.signedIPAFileSize = (attrs[.size] as? NSNumber)?.int64Value
                    app.signedIPAModificationDate = attrs[.modificationDate] as? Date
                }
            }
            app.pendingSignedSnapshot?.installedPluginPaths = signedPluginPaths
            app.pendingSignedSnapshot?.networkRoute = signingNetworkRoute
            if renewingInstalledApp || stagesCellularReinstall {
                app.pendingSignedSnapshot?.renewalRoundID = renewalRoundID
            }
            app.signedArtifactStatus = policy(for: app).statusAfterSigning(
                originalState: originalState
            )
            app.lastInstallFailureCode = nil
            app.lastInstallFailureReason = nil
            app.state = originalState == .installed ? .installed : .signed
            try await appStore.save(app)
            didPersistNewSignedArtifact = true
            await operationCoordinator?.didSignApp(accountID: accountID)

            let locallyRevokedSerials = await certificateRotationState.snapshot()
            let rotationRevokedSerials = Array(Set(locallyRevokedSerials + previouslyRevokedSerials)).sorted()
            if app.isSeal, !stagesCellularReinstall, rotationRevokedSerials.isEmpty == false {
                recoveredAffectedAppIDs.formUnion(
                    await resignAppsAffectedByCertificateRotation(
                        revokedSerials: rotationRevokedSerials,
                        accountID: accountID,
                        excludingAppID: appID,
                        includeSeal: false,
                        progress: progress,
                        isCertificateRecoveryRun: true
                    )
                )
            }

            guard installAfterSigning else { return app }

            // 签名期间设备仍可能断开；再次核验只拦安装，不回滚已落盘的签名包。
            // 后续重试将复用该包，不再重复签名或申请 App ID。
            do {
                if let connectPrepared {
                    await progress(SigningStageUpdate(stage: .waitingForChannel, subject: signingSubject, detail: SigningStageUpdate.preparingInstallation))
                    if let route = try await connectPrepared() { app.pendingSignedSnapshot?.networkRoute = route }
                } else {
                    try await installChannel.requireReadyForSigning()
                }
            } catch {
                try Task.checkCancellation()
                if deferredDevice != nil, DeviceChannelTransientPolicy.isTransientChannelFailure(error) {
                    let detail = (error as? ImportFailure)?.reason ?? ErrorDiagnosticFormatter.diagnostic(for: error)
                    try? await logStore?.append(
                        category: .installation,
                        level: .warning,
                        message: "签名包已保存，安装通道未就绪：\(detail)",
                        code: "SEAL-CELL-SIGN-001"
                    )
                    throw ImportFailure(
                        title: "请连接设备后继续安装",
                        reason: detail,
                        recovery: "在待安装列表重试安装。",
                        code: "SEAL-CELL-SIGN-001",
                        condition: .tunnelUnavailable,
                        action: .reinstallFromSignedArtifact,
                        retryDisposition: .manual,
                        operation: .install,
                        origin: .deviceChannel
                    )
                }
                guard DeviceChannelTransientPolicy.isTransientChannelFailure(error),
                      await Self.canContinueCurrentRound() else { throw error }
                _ = try await connectPreparedAppleIDInstallation(deviceIdentifier, pauseCellular: nil)
            }
            try Task.checkCancellation()

            try? await logStore?.append(
                category: .installation,
                message: "签名产物核验通过：证书 …\(SigningCertificateSelectionPolicy.normalizedSerialNumber(portalResult.certificateSerialNumber).suffix(8))，应用有效期至 \(SealLogTextFormatter.diagnosticTimestamp(portalResult.effectiveExpirationDate))；设备通道已就绪，开始安装"
            )
            // 覆盖安装 Seal 会终止当前进程；安装前强制镜像，确保本轮证书/profile
            // 证据以及受影响应用恢复结果已经写入 Documents/Seal-log.txt。
            await logStore?.flush()

            let installed = try await installSignedIPA(
                app: app,
                signedPath: signedPath,
                bundleIdentifier: portalResult.mappedMainBundleID,
                expirationDate: portalResult.effectiveExpirationDate,
                progress: progress,
                onInstallProgress: onInstallProgress,
                broadcastsInstallStage: broadcastsInstallStage
            )
            await onCellularInstallationFinished()
            if app.isSeal == false, rotationRevokedSerials.isEmpty == false {
                recoveredAffectedAppIDs.formUnion(
                    await resignAppsAffectedByCertificateRotation(
                        revokedSerials: rotationRevokedSerials,
                        accountID: accountID,
                        excludingAppID: appID,
                        includeSeal: allowsSealCertificateRecovery,
                        progress: progress,
                        isCertificateRecoveryRun: true
                    )
                )
            }
            if isCertificateRecoveryRun == false, rotationRevokedSerials.isEmpty == false {
                await finishCertificateRecoveryIfComplete(
                    revokedSerials: rotationRevokedSerials,
                    accountID: accountID,
                    appID: appID,
                    alreadyRecovered: recoveredAffectedAppIDs
                )
            }
            // 自更新的接管确认由下次启动核对运行包完成；不在这里撤销旧证书。
            return installed
        } catch is CancellationError {
            // The install transaction may already have written a newer snapshot or settled.
            if let current = try? await appStore.fetchAll().first(where: { $0.id == app.id }),
               current.pendingSignedSnapshot?.installAttemptID == nil,
               current.signedArtifactStatus != .awaitingVerification,
               current.lastInstalledAt == app.lastInstalledAt {
                var restored = current
                restored.state = current.signedIPARelativePath != nil && originalState != .installed
                    ? .signed : originalState
                _ = try await appStore.saveReconciled(restored, ifCurrent: current)
            }
            // 取消同样可能发生在撤销之后：`throw CancellationError()` 不会弹窗，
            // 但后果仍在（证书已被撤销、App 已经打不开）⇒ 至少把「谁没能恢复」写进日志。
            let cancelledRevokedSerials = await certificateRotationState.snapshot()
            let cancelledPending = await pendingRotationRecovery(
                revokedSerials: cancelledRevokedSerials,
                appID: appID,
                alreadyRecovered: recoveredAffectedAppIDs
            )
            if cancelledPending.isEmpty == false {
                try? await logStore?.append(
                    category: .renewal,
                    level: .error,
                    message: "证书轮换事务：本轮已撤销 \(cancelledRevokedSerials.count) 张旧证书后被取消 ⇒ \(cancelledPending.count) 个受影响应用未自动恢复：\(cancelledPending.prefix(4).map(\.name).joined(separator: "、"))",
                    code: "SEAL-CERT-240"
                )
            }
            throw CancellationError()
        } catch let failure as ImportFailure {
            // 只有明确凭据/本地凭据问题才写入 needsVerification；网络、限流、107 会话过期不写。
            if let verificationReason = AppleServiceFailurePolicy.verificationFailureReason(for: failure) {
                account.status = .needsVerification
                account.verificationFailureReason = verificationReason
                try? await accountRepository.save(account)
            }
            // 撤销已经发生、而恢复没能执行 ⇒ 把后果摊给用户。
            // **保留原 code**（按钮动作按 code 判定），只往 reason 追加后果。
            let reported = await failureWithRotationConsequence(
                failure,
                revokedSerials: await certificateRotationState.snapshot(),
                appID: appID,
                alreadyRecovered: recoveredAffectedAppIDs
            )
            if MinimuxerInstallChannel.isWaitingForInstallResult(reported) {
                throw reported
            }
            if didPersistNewSignedArtifact || reported.code.hasPrefix("SEAL-INSTALL-") {
                app.state = originalState == .installed ? .installed : .signed
                app.signedArtifactStatus = ["SEAL-CELL-SIGN-001", "SEAL-CELL-SIGN-002", "SEAL-VPN-011"].contains(reported.code)
                    ? .available : .installFailed
                app.lastInstallFailureCode = reported.code
                app.lastInstallFailureReason = reported.reason
            } else {
                app.state = originalState == .installed ? .installed : originalState
            }
            try await persistAppState(app)
            throw reported
        } catch {
            // 非 ImportFailure 的意外错误同样可能发生在撤销之后 ⇒ 也要如实告知。
            // ⚠️ 用户文案不再带 `[域 码]`（2026-10-04 MJ 要求去术语）；
            // 诊断改走日志（下行 logStore.append），R92⑧ 已同步更新。
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "SEAL-INSTALL-500 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-INSTALL-500"
            )
            let unexpected = Self.failure(
                reason: "安装失败了，遇到了未知错误。\(ImportFailure.sendLogToAuthor)。",
                recovery: "知道了",
                code: "SEAL-INSTALL-500"
            )
            let reported = await failureWithRotationConsequence(
                unexpected,
                revokedSerials: await certificateRotationState.snapshot(),
                appID: appID,
                alreadyRecovered: recoveredAffectedAppIDs
            )
            if didPersistNewSignedArtifact {
                app.state = originalState == .installed ? .installed : .signed
                app.signedArtifactStatus = .installFailed
                app.lastInstallFailureCode = "SEAL-INSTALL-500"
                app.lastInstallFailureReason = reported.reason
            } else {
                app.state = originalState == .installed ? .installed : originalState
            }
            try await persistAppState(app)
            // 只有**真的包装过**（存在未恢复的受影响应用）才替换抛出物；
            // 没包装时保持原样，免得把一个「非 ImportFailure 的意外错误」
            // 悄悄变成 ImportFailure、改变上层的分支走向。
            throw reported == unexpected ? error : reported
        }
    }


    /// 取「运行产物的实时签名身份」，作为记录之外的第二条续签准入通道。
    ///
    /// 委托给规矩盒子：只有自管理应用才读取 `Bundle.main` 的签名身份快照，
    /// 对第三方调用会得到 **Seal 自己**的身份，造成假阳性。
    private func liveProfileOnlyIdentity(for app: AppRecord) async -> LiveProfileOnlyIdentity? {
        await policy(for: app).liveIdentity(for: app)
    }

    /// Manual cellular renewal needs the foreground signing UI for certificate recovery.
    /// The signing path checks again before requesting a profile or issuing a certificate.
    func needsForegroundSealRenewal(_ app: AppRecord) async -> Bool {
        guard app.isSeal, !app.usesImportedSigningCertificate else { return false }
        guard let accounts = try? await accountRepository.fetchAll() else { return true }
        guard let live = await liveProfileOnlyIdentity(for: app) else { return true }
        return (try? await requiresSealBootstrap(app, live: live, accounts: accounts)) ?? true
    }

    private func requiresSealBootstrap(
        _ app: AppRecord, live: LiveProfileOnlyIdentity?, accounts: [AppleAccountRecord],
        preferredAccountID: UUID? = nil, preferredSecret: AccountSecret? = nil
    ) async throws -> Bool {
        guard app.isSeal, !app.usesImportedSigningCertificate,
              let serial = ProfileOnlyRenewalPolicy.effectiveCertificateSerialNumber(app: app, liveIdentity: live)
        else { return false }
        let hasKey = try await hasLocalPrivateKey(
            for: serial, accounts: accounts, preferredAccountID: preferredAccountID, preferredSecret: preferredSecret
        )
        return SelfSigningBootstrapPolicy.requiresFullResign(
            isSeal: app.isSeal, signerSerialNumber: serial, signerHasLocalPrivateKey: hasKey
        )
    }

    private func hasLocalPrivateKey(
        for serialNumber: String,
        accounts: [AppleAccountRecord],
        preferredAccountID: UUID? = nil,
        preferredSecret: AccountSecret? = nil
    ) async throws -> Bool {
        func matches(_ secrets: [AccountSecret]) -> Bool {
            LocalSigningCertificateLookup.hasMatchingPrivateKey(
                serialNumber: serialNumber, in: secrets
            ) { secret, serial in
                SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: serial) != nil
            }
        }
        if let preferredSecret, matches([preferredSecret]) { return true }
        var readError: Error?
        for account in accounts {
            if account.id == preferredAccountID, preferredSecret != nil {
                continue
            }
            do {
                if let secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier),
                   matches([secret]) { return true }
            } catch {
                readError = error
            }
        }
        // A failed query cannot establish that a certificate is missing.
        let unindexedSecrets = try await keychain.loadAllSecrets()
        if matches(unindexedSecrets) { return true }
        if let readError { throw readError }
        return false
    }

    private func shouldUseProfileOnlyRenewal(
        app: AppRecord,
        liveIdentity: LiveProfileOnlyIdentity?,
        teamIdentifier: String,
        deviceIdentifier: String,
        targetBundleIdentifier: String,
        selectedCertificateSerialNumber: String?,
        forceResign: Bool,
        installAfterSigning: Bool
    ) async -> Bool {
        // 🔴 先算决策、再进 guard：guard 里只判 `case .eligible`，被拒的**理由**会被吞掉，
        // 而「为什么这次没走快路径」正是真机排查的第一问（见下面 `SEAL-PROFILE-365`）。
        let decision = ProfileOnlyRenewalPolicy.evaluate(app: app, liveIdentity: liveIdentity)
        // 非续签场景（首次签名 / 签完不装到设备）本就不走快路径，不是「被拒」，不留痕。
        guard forceResign, installAfterSigning else { return false }
        // 以下逐项判、逐项留痕（`SEAL-PROFILE-367`）：旧实现是一道复合 guard，
        // 除「更新源未安装」外其余拒绝全部静默 —— 偶发完整重签在日志里无从归因。
        guard (liveIdentity?.teamIdentifier ?? app.signingTeamID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(teamIdentifier) == .orderedSame else {
            await logProfileOnlyRejection(
                app: app,
                token: "teamMismatch",
                detail: "记录里的签名团队与当前账号团队不一致"
            )
            return false
        }
        guard app.mappedBundleIdentifier?.caseInsensitiveCompare(targetBundleIdentifier) == .orderedSame else {
            await logProfileOnlyRejection(
                app: app,
                token: "bundleIdentifierMismatch",
                detail: "记录里的目标 Bundle ID 与本次签名目标不一致"
            )
            return false
        }
        guard ProfileOnlyRenewalPolicy.isBoundToCurrentDevice(
            app: app,
            deviceIdentifier: deviceIdentifier,
            liveIdentity: liveIdentity
        ) else {
            await logProfileOnlyRejection(
                app: app,
                token: "deviceBindingMismatch",
                detail: "记录未绑定到当前设备"
            )
            return false
        }
        guard case .eligible = decision else {
            // 🔴 **「已导入的更新源尚未安装」必须留痕**（2026-09-26 用户实测）。
            //
            // 这条拒绝以前是**静默**的：guard 只判 `case .eligible`，被拒的理由被丢掉
            // ⇒ 真机上只能看到「续签路径已确认：需要完整重签并安装」，
            // 查不出是「记录不完整」「Bundle ID 对不上」还是「有更新没装」。
            // 而这一条的后果最反直觉：用户导入新版本、点续签，界面照旧显示新版本号，
            // 实际跑的却还是旧版 —— 用户报的正是「是不是续签的还是 1.3.19」。
            //
            // ⚠️ 归因必须**精确**：只有 `decision` 恰好是这一条时才说这句话，
            // 不能把「别的判据拦下的」也算到它头上，日志只记录实际命中的原因。
            if case .requiresFullResign(.pendingSelfUpdateSource) = decision {
                try? await logStore?.append(
                    category: .renewal,
                    level: .warning,
                    message: "profile-only 快路径不可用（\(ProfileOnlyRenewalPolicy.describe(.pendingSelfUpdateSource))）："
                        + "记录里的版本 \(app.version) 与正在运行的版本不一致，"
                        + "本次改为完整重签并安装，装完新版本才真正生效：\(app.name)",
                    code: "SEAL-PROFILE-365"
                )
            } else if case .requiresFullResign(let reason) = decision {
                await logProfileOnlyRejection(
                    app: app,
                    token: String(describing: reason),
                    detail: ProfileOnlyRenewalPolicy.describe(reason)
                )
            }
            return false
        }
        guard let storedSerial = ProfileOnlyRenewalPolicy.effectiveCertificateSerialNumber(
            app: app,
            liveIdentity: liveIdentity
        ) else {
            await logProfileOnlyRejection(
                app: app,
                token: "missingCertificateSerial",
                detail: "记录里没有可用的证书序列号"
            )
            return false
        }
        if let selectedCertificateSerialNumber,
           SigningCertificateSelectionPolicy.normalizedSerialNumber(selectedCertificateSerialNumber)
               != SigningCertificateSelectionPolicy.normalizedSerialNumber(storedSerial) {
            await logProfileOnlyRejection(
                app: app,
                token: "certificateSerialMismatch",
                detail: "本轮选中的证书与记录里的签名证书不一致"
            )
            return false
        }
        // 一次性迁移：种子修复前签出的 Seal，BoxLiveProcess 缺内存能力
        // 与客钥匙串组；profile-only 续签永远补不回来，必须完整重签
        // 一次。标记按 Team+Bundle 记，迁移尝试过就不再每轮强制重签
        // （描述文件本身不授权时完整重签也补不齐，不能无限自替换）。
        if app.isSeal, let migrationMarker = await boxLiveProcessCapabilityMigrationMarker() {
            UserDefaults.standard.set(true, forKey: migrationMarker)
            await logProfileOnlyRejection(
                app: app,
                token: "boxLiveProcessCapabilityMigration",
                detail: "运行中的 BoxLiveProcess 缺少内存能力或客钥匙串组，本次完整重签一次补齐"
            )
            return false
        }
        return true
    }

    /// Whether the running Seal's BoxLiveProcess still lacks capabilities
    /// that only a full re-sign can add, and the one-time migration for
    /// this team/bundle has not been attempted yet.
    private func boxLiveProcessCapabilityMigrationMarker() async -> String? {
        guard let snapshot = await SelfAppMetadata.installedIdentitySnapshot(),
              let main = snapshot.mainTarget,
              let liveProcess = snapshot.targets.first(where: {
                  $0.kind == .appExtension && $0.bundleIdentifier.hasSuffix(".BoxLiveProcess")
              }) else {
            return nil
        }
        let markerKey = Self.boxLiveProcessMigrationMarkerKey(
            teamIdentifier: liveProcess.teamIdentifier,
            bundleIdentifier: main.bundleIdentifier
        )
        guard !UserDefaults.standard.bool(forKey: markerKey) else { return nil }
        let missing = SealKeychainAccessGroupPolicy.liveProcessCapabilitiesMissing(
            teamIdentifier: liveProcess.teamIdentifier,
            keychainGroups: liveProcess.signedAccessIdentity?.keychainAccessGroups,
            increasedMemoryLimit:
                liveProcess.signedEntitlements?["com.apple.developer.kernel.increased-memory-limit"] == .bool(true)
        )
        return missing ? markerKey : nil
    }

    private static func boxLiveProcessMigrationMarkerKey(
        teamIdentifier: String, bundleIdentifier: String
    ) -> String {
        "seal.box.liveprocess-capability-migration.v1.\(teamIdentifier).\(bundleIdentifier)"
    }

    /// profile-only 被拒的**结构化留痕**（`SEAL-PROFILE-367`，2026-10-24）。
    ///
    /// 此前只有「更新源未安装」一条有日志（`SEAL-PROFILE-365`），其余拒绝
    /// （记录缺产物 / 身份不完整 / 扩展集不全 / 团队或 Bundle ID 对不上 /
    /// 未绑定当前设备 / 证书序列号缺失或对不上）全部静默回落完整重签 ——
    /// 真机日志只能看到「走了完整重签」，查不出为什么，偶发完整重签长期
    /// 无从定位。本方法把**实际命中的那一个**原因以稳定 token 落日志，
    /// 排查时按 token 统计即可。归因精确性与 365 同标准：只记当前这道
    /// 判据命中的原因，不把别的判据拦下的算进来。
    private func logProfileOnlyRejection(
        app: AppRecord,
        token: String,
        detail: String
    ) async {
        try? await logStore?.append(
            category: .renewal,
            level: .warning,
            message: "profile-only 快路径不可用（原因 \(token)）：\(detail)，本次改为完整重签并安装：\(app.name)",
            code: "SEAL-PROFILE-367"
        )
    }

    private func renewProfilesOnly(
        app: AppRecord,
        account: AppleAccountRecord,
        secret: AccountSecret,
        deviceIdentifier: String,
        certificateSerialNumber: String,
        liveIdentity: LiveProfileOnlyIdentity?,
        prefetchedProfile: PreparedRenewalProfile?,
        originalIPAURL: URL?,
        workspaceRoot: URL,
        targetBundleIdentifier: String,
        connectForWriting: (@Sendable () async throws -> OperationNetworkRoute?)?,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        onWorkUnits: @escaping @Sendable (SigningWorkUnits) async -> Void,
        onCertificateResolved: @escaping @Sendable (String) async -> Void
    ) async throws -> AppRecord {
        // ── 分阶段打点（2026-10-04 签名优化）──
        // 先测量再优化：各阶段耗时进日志，真机验证时才能定位瓶颈。
        let renewStart = ContinuousClock.now
        let portalStart = ContinuousClock.now
        let profileServiceTaintHealed: @Sendable () async -> Void = { [logStore] in
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "profile-only 续签：上一轮描述文件服务探测超时，已等原生调用结束并重建设备连接",
                code: "SEAL-PROFILE-355"
            )
        }
        let result: ProfileOnlyPortalResult
        if let prepared = prefetchedProfile,
           app.isSeal, prepared.app.id == app.id, prepared.accountID == account.id,
           !Self.cellularSnapshotChanged(app, from: prepared.app),
           prepared.profile.mappedMainBundleID == targetBundleIdentifier,
           prepared.profile.teamID.caseInsensitiveCompare(account.teamID) == .orderedSame,
           prepared.profile.deviceIdentifier.caseInsensitiveCompare(deviceIdentifier) == .orderedSame,
           SigningCertificateSelectionPolicy.normalizedSerialNumber(prepared.profile.certificateSerialNumber)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(certificateSerialNumber),
           !prepared.profile.materials.isEmpty,
           prepared.profile.materials.allSatisfy({ $0.binding.expirationDate > Date() }),
           ([targetBundleIdentifier] + app.extensions.compactMap(\.mappedBundleIdentifier)).allSatisfy({
               prepared.profile.binding(forBundle: $0) != nil
           }) {
            result = prepared.profile
            try? await logStore?.append(category: .renewal, message: "Seal 已采用本轮并行准备的描述文件，开始设备写入与读回核验")
        } else {
            result = try await portal.prepareProfileOnlyRenewal(
                app: app,
                account: account,
                secret: secret,
                deviceIdentifier: deviceIdentifier,
                originalIPAURL: originalIPAURL,
                workspaceRoot: workspaceRoot,
                targetBundleIdentifier: targetBundleIdentifier,
                certificateSerialNumber: certificateSerialNumber,
                liveIdentity: liveIdentity,
                // 门户服务仍按 `(SigningStage)` 回调 —— 它只关心「走到哪一步」、
                // 不知道也不需要知道「这是谁的应用」⇒ 在**边界**补上主体即可
                // （这里推的恒是 `app` 自己的阶段）。不要为此把 `SigningStageUpdate`
                // 透传到整个门户服务层，那会把改动扩散到 4 个签名入口。
                progress: { stage in
                    await progress(SigningStageUpdate(stage: stage, app: app))
                },
                onWorkUnits: onWorkUnits
            )
        }
        let portalElapsed = portalStart.duration(to: .now)
        let serviceCheckStart = ContinuousClock.now
        let stagedCellular = try await connectForWriting?() == .cellular
        try Task.checkCancellation()
        // 并行预热发生在 Apple 返回之前。以写入前的探测结果为准，
        // 让已恢复的设备连接继续使用这次取得的描述文件。
        if !stagedCellular {
            let finalPrewarmOutcome = await ProfileOnlyProvisioningProfileInstaller.shared.prewarmMisagentService(
                channel: installChannel,
                operationCoordinator: operationCoordinator,
                onTaintHealed: profileServiceTaintHealed
            )
            if case .failed(let failure) = finalPrewarmOutcome {
                guard DeviceChannelTransientPolicy.isTransientChannelFailure(failure),
                      await Self.canContinueCurrentRound() else { throw failure }
                let recoveredDevice = try await startInstallChannelInCurrentRound(after: failure)
                guard recoveredDevice.caseInsensitiveCompare(deviceIdentifier) == .orderedSame else {
                    throw Self.renewalIdentityChanged
                }
            }
        }
        try Task.checkCancellation()
        let serviceCheckElapsed = serviceCheckStart.duration(to: .now)
        await onCertificateResolved(result.certificateSerialNumber)
        let renewedApp = try await installPreparedRenewal(
            result, app: app, accountID: account.id, stagedCellular: stagedCellular, progress: progress
        )
        let totalElapsed = renewStart.duration(to: .now)
        try? await logStore?.append(
            category: .renewal,
            level: .info,
            message: "描述文件续签：联网准备 \(portalElapsed)，设备检查 \(serviceCheckElapsed)，总耗时 \(totalElapsed)"
        )
        return renewedApp
    }

    private static var renewalIdentityChanged: ImportFailure {
        failure(
            reason: "本轮续签期间应用的安装记录发生变化，无法提交新的到期时间。",
            recovery: "重新读取应用后再续签",
            code: "SEAL-PROFILE-369"
        )
    }

    private func installPreparedRenewal(
        _ result: ProfileOnlyPortalResult,
        app: AppRecord,
        accountID: UUID,
        checkPreviousWrite: Bool = false,
        stagedCellular: Bool = false,
        defersTransportRetry: Bool = false,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void
    ) async throws -> AppRecord {
        guard let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.belongsInInstalledList,
              current.mappedBundleIdentifier == app.mappedBundleIdentifier,
              current.lastSignedAt == app.lastSignedAt,
              current.lastInstalledAt == app.lastInstalledAt,
              current.signingTargets == app.signingTargets else {
            throw Self.renewalIdentityChanged
        }
        guard current.pendingSignedSnapshot?.installAttemptID == nil else {
            throw Self.failure(
                reason: "这个应用有一笔安装正在等待系统确认，暂时无法更新描述文件。",
                recovery: "确认安装结果后再续签",
                code: "SEAL-PROFILE-369"
            )
        }
        var renewedApp = current
        // 目标 → 描述文件的解析：共享主描述文件时多个目标指向同一份（见 `resolvedBindings`）。
        let renewedTargetBundleIdentifiers = [result.mappedMainBundleID]
            + app.extensions.compactMap(\.mappedBundleIdentifier)
        let resolvedBindings = result.resolvedBindings(
            forBundleIdentifiers: renewedTargetBundleIdentifiers
        )
        guard let certificateExpirationDate = result.certificateExpirationDate,
              certificateExpirationDate > Date() else {
            throw Self.failure(
                reason: "本轮无法确认签名证书仍有效。",
                recovery: "重新申请描述文件后续签",
                code: "SEAL-PROFILE-316"
            )
        }
        let alreadyCommitted = checkPreviousWrite && resolvedBindings.count == renewedTargetBundleIdentifiers.count
            && resolvedBindings.allSatisfy { bundleID, binding in
                guard let uuid = binding.profileUUID else { return false }
                return current.signingTargets.contains {
                    $0.bundleIdentifier == bundleID && $0.profileUUID == uuid
                }
            }
        if !alreadyCommitted {
            try ProfileOnlyRenewalRecordUpdater.validateExtension(
                app: current,
                resolvedBindings: resolvedBindings,
                certificateExpirationDate: certificateExpirationDate
            )
        }
        let installedIdentity = if current.isSeal {
            await SelfAppMetadata.installedIdentitySnapshot()
        } else {
            await InstalledAppScanner().signingIdentity(for: result.mappedMainBundleID)
        }
        if let installedIdentity, installedIdentity.canSafelyIdentifySigners {
            try ProfileOnlyRenewalRecordUpdater.validateInstalledIdentity(
                installedIdentity,
                resolvedBindings: resolvedBindings,
                teamID: result.teamID,
                certificateSerialNumber: result.certificateSerialNumber
            )
        }
        try ProfileOnlyRenewalRecordUpdater.apply(
            resolvedBindings: resolvedBindings,
            teamID: result.teamID,
            certificateSerialNumber: result.certificateSerialNumber,
            deviceIdentifier: result.deviceIdentifier,
            accountID: accountID,
            certificateExpirationDate: certificateExpirationDate,
            to: &renewedApp
        )
        let profileInstaller = ProfileOnlyProvisioningProfileInstaller.shared
        let deviceIdentifier = result.deviceIdentifier
        let profileServiceTaintHealed: @Sendable () async -> Void = { [logStore] in
            try? await logStore?.append(category: .renewal, level: .warning, message: "已重建描述文件服务连接。")
        }
        // ── 污染自愈已搬进 actor（2026-10-04 并行续签）──
        //
        // 旧位置（这里）在并行下有竞态：A 项 `consume` 后还没拿到注入串行权，
        // B 项的 `consume` 看到污染就 `reset()` ⇒ 把 A 正在用的通道拆掉。
        // 现在「消费 + 重置 + 注入」三者在
        // `ProfileOnlyProvisioningProfileInstaller.installAndVerify` 的串行临界区里
        // 原子完成（拿锁后先消费，为真则 reset + start 再注入）。
        // R93② 的判据已同步改到查 actor（见 verify-release-safety.py）。
        var attempt = 0
        let writeStart = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            attempt += 1
            let generation = channelRecoveryGeneration
            do {
                try await profileInstaller.installAndVerify(
                    result.materials,
                    certificateSerialNumber: result.certificateSerialNumber,
                    channel: installChannel,
                    operationCoordinator: operationCoordinator,
                    checkPreviousWrite: stagedCellular || checkPreviousWrite || attempt > 1,
                    expectedDeviceIdentifier: deviceIdentifier,
                    stagedCellular: stagedCellular,
                    // actor 在串行排队后若发现污染（363 提前标记 / 上一项注入失败留下），
                    // 会自己消费 + 重置；这里只负责留痕（`SEAL-PROFILE-355`）。
                    onTaintHealed: profileServiceTaintHealed,
                    // 设备注入子阶段上报：阶段仍是 .preparingProfiles（轨道预算模型要求
                    // 它独占第 5 格，切阶段会让轨道往回跳），只把子状态经 detail 送界面——
                    // 界面据此把标题切到「正在更新描述文件」、提示换成子状态文案、
                    // 圆环切回不确定转弧，满格不再定格。
                    onProgress: { event in
                        let detail: String
                        switch event {
                        case .waitingForTurn:
                            detail = "正在等待其他应用完成续签"
                        case .healingTaint:
                            detail = "正在重建设备连接"
                        case .injecting(let index, let total):
                            detail = total <= 1
                                ? "正在注入描述文件"
                                : "正在注入第 \(index)/\(total) 份描述文件"
                        case .verifyingReadback:
                            detail = "正在核对描述文件"
                        case .retryingConnection:
                            detail = "注入未响应，正在重试"
                        }
                        await progress(SigningStageUpdate(stage: .preparingProfiles, app: app, detail: detail))
                    }
                )
                break
            } catch {
                guard !defersTransportRetry, DeviceChannelTransientPolicy.isTransientChannelFailure(error),
                      RenewalExecutionPolicy.mayRetry(failures: attempt, elapsed: writeStart.duration(to: .now)),
                      await Self.canContinueCurrentRound() else { throw error }
                guard certificateExpirationDate > Date(),
                      result.materials.allSatisfy({ $0.binding.expirationDate > Date() }) else { throw error }
                await progress(SigningStageUpdate(
                    stage: .preparingProfiles, app: app, detail: "正在重连，已完成的描述文件会保留"
                ))
                try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
                do {
                    let recoveredDevice = try await recoverInstallChannel(
                        after: error, generation: generation, attempt: min(attempt, 3), stagedCellular: stagedCellular
                    )
                    guard recoveredDevice.caseInsensitiveCompare(deviceIdentifier) == .orderedSame else {
                        throw Self.renewalIdentityChanged
                    }
                } catch {
                    guard error is HardTimeout.TimeoutError || DeviceChannelTransientPolicy.isTransientChannelFailure(error) else {
                        throw error
                    }
                    continue
                }
            }
        }
        // A cancelled older round must not publish an old expiry after a new round starts.
        try Task.checkCancellation()
        // 两阶段提交：设备端已逐份读回确认（注入阶段），现在把 pending 转正
        if alreadyCommitted { return current }
        ProfileOnlyRenewalRecordUpdater.commitVerifiedRenewal(to: &renewedApp)
        if try await appStore.saveReconciled(renewedApp, ifCurrent: current) == false {
            // A scan can change display metadata while the device is writing.
            // Rebase the verified profiles only if the installed signing state is still the same.
            guard let latest = try await appStore.fetchAll().first(where: { $0.id == current.id }),
                  latest.belongsInInstalledList,
                  latest.mappedBundleIdentifier == current.mappedBundleIdentifier,
                  latest.lastInstalledAt == current.lastInstalledAt,
                  latest.lastSignedAt == current.lastSignedAt,
                  latest.signingTeamID == current.signingTeamID,
                  latest.accountID == current.accountID,
                  latest.certificateSerialNumber == current.certificateSerialNumber,
                  latest.provisioningProfileUUID == current.provisioningProfileUUID,
                  latest.signingTargets == current.signingTargets,
                  latest.extensions == current.extensions,
                  latest.pendingSignedSnapshot == current.pendingSignedSnapshot else {
                throw Self.renewalIdentityChanged
            }
            renewedApp = latest
            try ProfileOnlyRenewalRecordUpdater.apply(
                resolvedBindings: resolvedBindings, teamID: result.teamID,
                certificateSerialNumber: result.certificateSerialNumber, deviceIdentifier: deviceIdentifier,
                accountID: accountID, certificateExpirationDate: certificateExpirationDate, to: &renewedApp
            )
            ProfileOnlyRenewalRecordUpdater.commitVerifiedRenewal(to: &renewedApp)
            guard try await appStore.saveReconciled(renewedApp, ifCurrent: latest) else {
                throw Self.renewalIdentityChanged
            }
        }
        // ⚠️ 报**两个数**：注入了几份描述文件 vs 覆盖了几个目标。共享模式下这两个数**不相等**
        // （1 份覆盖 9 个目标）—— 只报一个数会让真机上「为什么只注入 1 份」变成新的疑点 ✗。
        let verifiedProfiles = resolvedBindings
            .sorted { $0.key < $1.key }
            .map { bundleIdentifier, binding in
                "\(bundleIdentifier)：\(binding.profileUUID ?? "缺失")"
            }
            .joined(separator: "；")
        try? await logStore?.append(
            category: .renewal,
            message: "profile-only 续签已由设备端逐份读回确认"
                + "（注入 \(result.materials.count) 份描述文件、覆盖 \(resolvedBindings.count) 个目标）："
                + verifiedProfiles
        )
        return renewedApp
    }


    /// 只有「本机无私钥/绑定失效/证书名额满」这几类阻断才可能由孤儿证书清理盘活。
    /// 名额满有两条平行归类路径，必须全部覆盖：204a（按 Apple 错误文案归类）
    /// 与 204b（`createSigningIdentity` 按 isCertificateLimitError 归类）——
    /// 2026-09-14 真机踩到：只挂 204a 时 204b 直接抛给用户，无感清理完全不触发。
    /// 非 static 以便测试直接构造 actor 调用之外的纯判定 → 保持 static 供单测断言。
    static func isOrphanCertificateBlocking(_ failure: ImportFailure) -> Bool {
        failure.code == "SEAL-CERT-204a"
            || failure.code == "SEAL-CERT-204b"
            || failure.code == "SEAL-CERT-204c"
            || failure.code == "SEAL-CERT-204d"
    }

    private enum OrphanCleanupOutcome: Equatable {
        case reusable
        /// 撤掉 ≥1 张孤儿证书，名额已释放，可重试签名。
        case cleaned
        /// 设备端核验或远端清单不可用：无法精准判定，回退原始错误手动处理。
        case unavailable
        /// 没有可安全撤销的孤儿证书，但存在「本机无私钥且仍在被已装 App 使用」的
        /// 证书占位 —— 静默撤会让这些 App 立即失效，必须升级为用户确认（SEAL-CERT-204e）。
        case blockedByInUseKeylessCerts(appNames: [String], deviceOnlyCount: Int)
        /// 连无钥匙证书都没有（与触发条件矛盾，防御分支）。
        case noCandidates
        /// 有候选但全部撤销失败，名额未释放。
        case revokeFailed
    }

    /// 仍可由用户挑选盘活（SEAL-CERT-204e）：账号下存在「本机无私钥」的证书，
    /// 但它们仍被本机已安装应用使用，静默撤销会让这些应用立即打不开。
    private static func inUseKeylessCertificatesFailure(
        appNames: [String],
        deviceOnlyCount: Int
    ) -> ImportFailure {
        let affected: String
        if appNames.isEmpty {
            affected = "这些证书仍被本机 \(deviceOnlyCount) 个其他来源的应用使用"
        } else {
            let extra = deviceOnlyCount > 0 ? "，另有 \(deviceOnlyCount) 个其他来源的应用" : ""
            affected = "仍在使用旧证书的应用：\(appNames.joined(separator: "、"))\(extra)"
        }
        return ImportFailure(
            title: "证书名额被占用",
            reason: "Apple 账号下的旧证书在本机没有对应的私钥，无法继续用于签名；但仍有应用靠它们运行。\(affected)。",
            recovery: "查看可选证书并挑选一张，确认后 Seal 会尝试完成本次签名，并恢复本机已记录的受影响应用。",
            code: "SEAL-CERT-204e"
        )
    }

    /// 绑定还在但本机已没有对应私钥 → 该绑定永远不可用（signingIdentity 会校验 P12），
    /// 清掉让后续签名走「无绑定 → 复用剩余证书或新建」，避免反复撞 204c/204d。
    private func clearUnusableCertificateBinding(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async {
        guard let bound = secret.certificateSerialNumber,
              bound.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: bound) == nil else { return }
        var clearedSecret = secret
        clearedSecret.certificateP12 = nil
        clearedSecret.certificateSerialNumber = nil
        clearedSecret.certificateMachineIdentifier = nil
        try? await keychain.save(clearedSecret, for: account.id)
        var clearedAccount = account
        clearedAccount.certificateSerialNumber = nil
        clearedAccount.selectedCertificateSerialNumber = nil
        try? await accountRepository.save(clearedAccount)
    }

    /// 证书选择抽屉的候选只用于展示；展示后仍可能发生变化，因此撤销前必须重新读取 Apple 清单。
    func certificateSacrificeCandidates(
        accountID: UUID,
        allowSealSigner: Bool = false
    ) async throws -> CertificateSacrificeCandidateLoadResult {
        guard let account = try await accountRepository.fetchAll().first(where: {
            $0.id == accountID
        }) else {
            throw Self.failure(
                reason: "签名账号记录不存在",
                recovery: "添加 Apple ID",
                code: "SEAL-AUTH-105"
            )
        }
        guard let storedSecret = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
            throw Self.failure(
                reason: "本机 Keychain 中缺少当前 Apple ID 的登录凭据。",
                recovery: "重新验证 Apple ID",
                code: "SEAL-AUTH-105a"
            )
        }
        let secret = try await ensurePortalSession(
            account: account,
            secret: storedSecret,
            operation: .validateAccount
        )
        let inventoryService = ApplePortalInventoryService(teamCache: portal.teamCache)
        try? await logStore?.append(
            category: .signing,
            level: .info,
            message: "证书候选读取开始：强制请求 Apple 清单，Team 末尾 …\(account.teamID.suffix(4))"
        )
        let inventory: ApplePortalInventory
        do {
            inventory = try await inventoryService.fetchInventory(
                account: account,
                secret: secret,
                scope: .certificates
            )
        } catch {
            try? await logStore?.append(
                category: .signing,
                level: .error,
                message: "证书候选读取失败：Apple 清单请求未完成（\(ErrorDiagnosticFormatter.diagnostic(for: error))）"
            )
            throw error
        }
        // 与签名链路 secret.p12(for:) 同口径：current + 历史 map 里全部可用 P12。
        var localUsableSerials = Set<String>()
        for certificate in inventory.certificates {
            guard SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: certificate.serialNumber) != nil
            else { continue }
            localUsableSerials.insert(
                SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
            )
        }
        // Align with SideStore: the replacement flow only offers iOS Development certificates.
        let iOSDevelopmentCertificates = inventory.certificates.filter { certificate in
            CertificateCleanupPolicy.isIOSDevelopmentCertificate(name: certificate.certificateName)
        }
        let candidates = CertificateCleanupPolicy.sacrificeCandidates(
            certificates: iOSDevelopmentCertificates,
            localUsableSerials: localUsableSerials
        )
        let apps = (try? await appStore.fetchAll()) ?? []
        let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
        guard let runningIdentity,
              runningIdentity.canSafelyIdentifySigners,
              let mainTarget = runningIdentity.mainTarget,
              mainTarget.signerSerialNumber.isEmpty == false else {
            let summary = runningIdentity?.readFailureSummary ?? "installedIdentity 读取失败"
            try? await logStore?.append(
                category: .signing,
                level: .warning,
                message: "证书候选列表阻断：无法确认 Seal 真实签名身份（\(summary)）"
            )
            throw Self.failure(
                reason: "无法确认当前 Seal 的真实签名证书，为保护 Seal 已停止撤销。",
                recovery: "重启 Seal 后重试",
                code: "SEAL-CERT-230"
            )
        }
        let sealProtectedSerials = Set(runningIdentity.targets.map {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.signerSerialNumber)
        })
        let currentSealSigner = SigningCertificateSelectionPolicy.normalizedSerialNumber(
            mainTarget.signerSerialNumber
        )
        let currentSealCertificate = inventory.certificates.first {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) == currentSealSigner
        }
        let currentSealSignerHasLocalKey = localUsableSerials.contains(currentSealSigner)
        let protected = candidates.filter { certificate in
            let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
            if allowSealSigner {
                // Seal 自身恢复时只允许释放当前主 App 使用的证书，不能把其他旧证书
                // 混进 Seal 的恢复选择，避免撤销对象和当前 Seal 签名身份不一致。
                return serial == currentSealSigner
            }
            // 普通 App 的签名恢复保护 Seal 主程序与扩展正在使用的所有证书。
            return sealProtectedSerials.contains(serial) == false
        }
        let resultCandidates = protected.map { certificate in
            let affected = CertificateRevocationImpact.affectedApps(
                serialNumber: certificate.serialNumber,
                apps: apps
            )
            let isCurrentSealSigner = sealProtectedSerials.contains(
                SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
            )
            return CertificateSacrificeCandidate(
                certificate: certificate,
                affectedAppCount: affected.count,
                isCurrentSealSigner: isCurrentSealSigner
            )
        }
        // Seal 自身恢复只显示当前主 App 正在使用的证书；绝不回退到其他旧证书。
        // 普通 App 的路径则排除 Seal 主程序和扩展正在使用的所有证书。
        let visibleCandidateCount = resultCandidates.count
        let emptyReason: CertificateSacrificeCandidateEmptyReason?
        if visibleCandidateCount > 0 {
            emptyReason = nil
        } else if allowSealSigner {
            if currentSealCertificate == nil {
                emptyReason = .currentSealSignerNotReturnedByApple
            } else if currentSealSignerHasLocalKey {
                emptyReason = .currentSealSignerHasLocalPrivateKey
            } else {
                // A keyless current signer should have appeared in resultCandidates.
                // Fail closed and expose the mismatch rather than suggesting a retry loop.
                emptyReason = .currentSealSignerNotEligible
            }
        } else if candidates.isEmpty {
            emptyReason = .noKeylessDevelopmentCertificates
        } else {
            emptyReason = .onlySealSignerAvailable
        }
        let reasonName: String
        switch emptyReason {
        case .some(.recoverySessionEnded): reasonName = "recovery-session-ended"
        case .some(.currentSealSignerNotReturnedByApple): reasonName = "seal-signer-absent-from-apple-list"
        case .some(.currentSealSignerHasLocalPrivateKey): reasonName = "seal-signer-has-local-key"
        case .some(.currentSealSignerNotEligible): reasonName = "seal-signer-not-eligible"
        case .some(.noKeylessDevelopmentCertificates): reasonName = "no-keyless-development-certificates"
        case .some(.onlySealSignerAvailable): reasonName = "only-seal-signer-candidate"
        case nil: reasonName = "candidates-available"
        }
        try? await logStore?.append(
            category: .signing,
            level: emptyReason == nil ? .info : .warning,
            message: "证书候选读取完成：Apple 返回 \(inventory.certificates.count) 张，本机私钥 \(localUsableSerials.count) 张，当前 Seal 签名者末尾 …\(currentSealSigner.suffix(8))，远端匹配=\(currentSealCertificate == nil ? "否" : "是")，当前签名者本机私钥=\(currentSealSignerHasLocalKey ? "有" : "无")，可见候选 \(visibleCandidateCount) 张，状态=\(reasonName)"
        )
        return CertificateSacrificeCandidateLoadResult(
            candidates: resultCandidates,
            emptyReason: emptyReason,
            currentSealSignerOnAppleList: currentSealCertificate != nil,
            currentSealSignerHasLocalPrivateKey: currentSealSignerHasLocalKey
        )
    }

    /// 执行前重拉 Apple 清单并重新验证候选资格，只撤销指定证书；由证书页主按钮触发。
    func revokeKeylessCertificateAfterConfirmation(
        accountID: UUID,
        serialNumber selectedSerialNumber: String,
        allowSealSigner: Bool = false
    ) async throws -> KeylessCertificateSacrificeResult {
        let candidateResult = try await certificateSacrificeCandidates(
            accountID: accountID,
            allowSealSigner: allowSealSigner
        )
        let candidates = candidateResult.candidates
        let selectedNormalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(selectedSerialNumber)
        guard let candidate = candidates.first(where: {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.certificate.serialNumber) == selectedNormalized
        }) else {
            throw Self.failure(
                reason: "这张证书已不可撤销，Apple 证书清单可能已经变化。",
                recovery: "重新读取证书列表后再选择",
                code: "SEAL-CERT-204g"
            )
        }
        guard let account = try await accountRepository.fetchAll().first(where: { $0.id == accountID }),
              let storedSecret = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier) else {
            throw Self.failure(
                reason: "无法读取 Apple ID 或本机登录凭据。",
                recovery: "重新验证 Apple ID",
                code: "SEAL-AUTH-105a"
            )
        }
        let secret = try await ensurePortalSession(
            account: account,
            secret: storedSecret,
            operation: .validateAccount
        )
        if candidate.isCurrentSealSigner {
            try await portal.preflightSealTakeover(account: account, secret: secret, selectedSerial: selectedNormalized)
            try Task.checkCancellation()
        }
        let certificateService = ApplePortalCertificateService(logStore: logStore, teamCache: portal.teamCache)
        do {
            try await certificateService.revokeCertificate(
                serialNumber: candidate.certificate.serialNumber,
                account: account,
                secret: secret
            )
        } catch {
            try? await logStore?.append(
                category: .signing,
                level: .error,
                message: "撤销所选证书失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-CERT-204f"
            )
            // 请求可能已在 Apple 侧完成，但响应中途丢失。重新读取清单确认状态；
            // 只在所选证书仍存在时报告失败，避免用户重复撤销或卡在额度满状态。
            guard let refreshedCandidates = try? await certificateSacrificeCandidates(
                accountID: accountID,
                allowSealSigner: allowSealSigner
            ) else {
                throw Self.failure(
                    reason: "Apple 未确认本次撤销结果，当前无法读取最新证书状态。",
                    recovery: "重新读取证书列表后再继续",
                    code: "SEAL-CERT-204f"
                )
            }
            let remainsAvailable = refreshedCandidates.candidates.contains {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0.certificate.serialNumber)
                    == selectedNormalized
            }
            guard remainsAvailable == false else {
                throw Self.failure(
                    reason: "Apple 未能撤销所选证书。当前证书仍在账号中，本次签名没有继续。",
                    recovery: "检查网络后重新读取证书列表",
                    code: "SEAL-CERT-204f"
                )
            }
        }
        try await recordCertificateRevocations([candidate.certificate.serialNumber], accountID: accountID)
        await clearUnusableCertificateBinding(account: account, secret: secret)
        let apps = (try? await appStore.fetchAll()) ?? []
        let affected = CertificateRevocationImpact.affectedApps(
            serialNumber: candidate.certificate.serialNumber,
            apps: apps
        )
        try? await logStore?.append(
            category: .signing,
            message: "用户确认后撤销证书 …\(selectedNormalized.suffix(6))；受影响待重签应用 \(affected.count) 个"
        )
        return KeylessCertificateSacrificeResult(
            revokedSerials: [candidate.certificate.serialNumber],
            affectedInstalledApps: affected
        )
    }

    /// 自动盘活：精准撤销「四重条件全过」的孤儿证书，释放名额后由调用方清绑定重试。
    ///
    /// 无感的前提（任一不满足即返回 false，原错误照常提示用户手动处理）：
    /// - 设备端核验必须成功：签名场景设备已连接，misagent dump 可用；dump 失败 =
    ///   无法确认「没有其他工具装的 App 在用这张证书」，绝不盲撤；
    /// - 远端清单必须拉到：判定基于当下 Apple 侧状态，不用缓存；
    /// - 至少成功撤销一张（名额没有释放时重试无意义）。
    ///
    /// 本机无引用无法证明其他 Seal 未使用它。仅清理已确认过期的证书。
    private func autoCleanOrphanCertificatesIfPossible(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws -> OrphanCleanupOutcome {
        // 设备引用检查：`referencedCertificateSerials()` 返回 nil（枚举失败）时，
        // 保守起见视作「无法确认设备端引用」，跳过清理（fail closed）。
        let deviceReferenced = await DeviceProfileInspector.referencedCertificateSerials(
            using: operationCoordinator,
            waitForAvailability: true
        )
        // 决策必须用**最新**的远端清单：缓存的 inventory 可能已过期，
        // 用过期清单做撤销决策会误删刚建好的证书。
        let inventoryService = ApplePortalInventoryService(teamCache: portal.teamCache)
        guard let inventory = try? await inventoryService.fetchInventory(
            account: account,
            secret: secret,
            scope: .certificates
        ) else {
            try? await logStore?.append(
                category: .signing,
                message: "证书自动清理跳过：无法获取 Apple 最新证书清单"
            )
            return .unavailable
        }

        // 与签名链路 secret.p12(for:) 同口径：current + 历史 map 里全部可用 P12。
        var localUsableSerials = Set<String>()
        for certificate in inventory.certificates {
            guard SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: certificate.serialNumber) != nil
            else { continue }
            localUsableSerials.insert(
                SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
            )
        }

        if inventory.certificates.contains(where: { remote in
            guard let local = SigningCertificateMaterialPolicy.availableCertificate(
                secret: secret, serialNumber: remote.serialNumber
            ) else { return false }
            return SigningCertificateMaterialPolicy.reuseStatus(local) == .reusable
        }) {
            try? await logStore?.append(category: .signing, message: "复查发现可用签名证书，保留已有证书并重试签名")
            return .reusable
        }

        guard let apps = try? await appStore.fetchAll() else { return .unavailable }
        // Seal 自保护：前置清理绝不碰 Seal 的真实签名证书，哪怕本机已无私钥。
        // 撤了 Seal 下次启动直接「不再可用」，变砖。
        //
        // 只相信真实 CMS 签名者（installedIdentity），不信描述文件授权列表、不信 DB 记录：
        // 授权列表可能包含并未实际签名的证书，DB 记录可能是旧值（2026-09-15 真机确认）。
        // 身份读不出来时无法证明任何一张证书不是 Seal 的命，自动清理整体关闭。
        let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
        guard runningIdentity?.canSafelyIdentifySigners == true,
              let sealActualSigner = runningIdentity?.mainTarget?.signerSerialNumber else {
            let summary = runningIdentity?.readFailureSummary ?? "installedIdentity 读取失败"
            try? await logStore?.append(
                category: .signing,
                message: "证书自动清理跳过：无法确认当前 Seal 的真实签名证书（\(summary)），保留现有证书"
            )
            return .unavailable
        }
        let plan = CertificateCleanupPolicy.makePlan(
            certificates: inventory.certificates,
            apps: apps,
            localUsableSerials: localUsableSerials,
            deviceReferencedSerials: deviceReferenced,
            sealActualSignerSerialNumber: sealActualSigner,
            identityConfidence: runningIdentity?.mainTarget?.status ?? .unreadable
        )
        let reuseStatuses = inventory.certificates.compactMap { certificate -> SigningCertificateReuseStatus? in
            guard let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: certificate.serialNumber) else { return nil }
            return SigningCertificateMaterialPolicy.reuseStatus(local)
        }
        let reusableCount = reuseStatuses.filter { $0 == .reusable }.count
        let shortLifetimeCount = reuseStatuses.filter { $0 == .insufficientLifetime }.count
        let invalidValidityCount = reuseStatuses.filter { $0 == .invalidValidity }.count
        try? await logStore?.append(
            category: .signing,
            message: "证书检查：远端 \(inventory.certificates.count) 张，本机有私钥 \(plan.localPrivateKeyCount) 张，可复用 \(reusableCount) 张，有效期不足 \(shortLifetimeCount) 张，日期无法核验 \(invalidValidityCount) 张；Seal 在用但无私钥 \(plan.protectedSealWithoutKeyCount) 张；设备核验\(plan.deviceVerified ? "已完成" : "不可用")"
        )
        guard plan.revocable.isEmpty == false else {
            try? await logStore?.append(
                category: .signing,
                message: "证书自动清理跳过：没有已核验无引用且无本机私钥的证书；保留当前签名身份"
            )
            return .noCandidates
        }

        let certificateService = ApplePortalCertificateService(logStore: logStore, teamCache: portal.teamCache)
        // 一次只释放一张，撤销结果未知时不能继续尝试下一张。
        guard let certificate = plan.revocable.first(where: {
            SigningCertificateMaterialPolicy.permitsAutomaticCleanup($0)
        }) else { return .noCandidates }
        try Task.checkCancellation()
        do {
            try await certificateService.revokeCertificate(
                serialNumber: certificate.serialNumber,
                account: account,
                secret: secret
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try? await logStore?.append(
                category: .signing, level: .error,
                message: "未确认空闲证书撤销结果，停止自动清理"
            )
            return .revokeFailed
        }
        try await recordCertificateRevocations([certificate.serialNumber], accountID: account.id)
        await clearUnusableCertificateBinding(account: account, secret: secret)
        try? await logStore?.append(category: .signing, message: "已释放一个经设备核验无引用的开发证书名额")
        return .cleaned
    }

    func distributionUpdateAction(for app: AppRecord) async -> String? {
        guard ProvisioningProfileReader.runningSealDistribution != nil,
              !app.isStandaloneSealCopy,
              !app.belongsInInstalledList,
              let selfReplacement,
              !app.ipaRelativePath.isEmpty,
              app.originalBundleIdentifier.caseInsensitiveCompare(BundleIDPolicy.canonicalSealBundleIdentifier()) == .orderedSame
                || app.originalBundleIdentifier.caseInsensitiveCompare(Bundle.main.bundleIdentifier ?? "") == .orderedSame,
              let candidate = try? await selfReplacement.distributionCandidate(relativePath: app.ipaRelativePath) else {
            return nil
        }
        let versionComparison = Version.compareIfValid(candidate.version, Version.current)
        let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let comparison = versionComparison == .orderedSame
            ? Version.compareIfValid(candidate.buildNumber, currentBuild)
            : versionComparison
        if comparison == .orderedDescending { return "安装更新" }
        if comparison == .orderedAscending { return "安装旧版本" }
        return "覆盖安装"
    }

    func installDistributionUpdate(
        _ app: AppRecord,
        pauseCellularForInstallation: (@Sendable () async throws -> Bool)? = nil,
        onHandoff: @escaping @MainActor @Sendable () -> Void
    ) async throws {
        guard let selfReplacement else { throw IdentityReadFailure.incompleteIdentity }
        let connect: (@Sendable () async throws -> String)?
        if let pauseCellularForInstallation {
            connect = { try await self.startCellularInstallationChannel(pauseCellularForInstallation) }
        } else {
            connect = nil
        }
        let transaction = try await selfReplacement.prepareDistributionReplacement(
            relativePath: app.ipaRelativePath,
            cellularConnection: connect
        )
        defer { Task { await selfReplacement.dropPreparedData(transactionID: transaction.id) } }
        try await selfReplacement.submitPrepared(transactionID: transaction.id) { progress in
            if InstallStageBridge.shouldEmitInstalling(uploadProgress: progress, enabled: true) {
                await onHandoff()
            }
        }
    }

    /// Keep the installed identity independent of the pending IPA and its version.
    /// A readable on-device signature takes precedence over a potentially stale Seal record.
    private func certificateOverwriteTargets(
        for app: AppRecord, bundleID: String
    ) async -> [String: ImportedSigningCertificate.InstalledTarget] {
        guard !app.isSeal, !app.isStandaloneSealCopy else { return [:] }
        let prior: AppRecord?
        if app.belongsInInstalledList {
            prior = app
        } else if let records = try? await appStore.fetchAll() {
            prior = BundleIDPolicy.installedOverwriteTarget(for: bundleID, app: app, in: records)
        } else {
            prior = nil
        }
        guard let prior, (prior.mappedBundleIdentifier ?? prior.originalBundleIdentifier) == bundleID else { return [:] }
        var targets: [String: ImportedSigningCertificate.InstalledTarget] = [:]
        for record in prior.signingTargets {
            targets[record.bundleIdentifier] = .init(record)
        }
        if let identity = await InstalledAppScanner().signingIdentity(for: bundleID),
           identity.mainTarget?.bundleIdentifier == bundleID {
            for target in identity.targets where target.isComplete || target.status == .signerIdentified {
                if let actual = ImportedSigningCertificate.InstalledTarget(
                    bundleID: target.bundleIdentifier, team: target.teamIdentifier, appID: target.applicationIdentifier
                ) { targets[target.bundleIdentifier] = actual }
            }
        }
        return targets
    }

    // Only use previously signed entitlements as evidence, never the full
    // profile allowances. A matching bundle name alone does not identify an update.
    private static func groupHistory(_ records: [AppRecord], app: AppRecord, mainID: String, team: String)
        -> (previous: CertificateAppGroups.Choices, occupied: Set<String>) {
        var previous: CertificateAppGroups.Choices = [:]
        var occupied = Set<String>()
        for record in records {
            let same = (record.id == app.id || record.id == app.replacesInstalledAppID)
                && record.originalBundleIdentifier == app.originalBundleIdentifier
                && (record.mappedBundleIdentifier ?? record.originalBundleIdentifier) == mainID
            for target in record.signingTargets + (record.pendingSignedSnapshot?.signingTargets ?? []) {
                guard let actual = target.signedPermissions else { continue }
                let groups = CertificateAppGroups.identifiers(actual)
                if same && target.teamIdentifier == team {
                    if groups.count == 1 { previous[target.bundleIdentifier] = groups.first }
                } else {
                    occupied.formUnion(groups)
                }
            }
        }
        return (previous, occupied)
    }

    func previewAppGroups(for app: AppRecord, identity: ImportedSigningCertificate,
                          bundleID: String) async throws -> [CertificateAppGroups] {
        let ipa = try await fileStore.fileURL(relativePath: app.ipaRelativePath)
        let device = await installChannel.verifiedDeviceIdentifier()
        let installed = await certificateOverwriteTargets(for: app, bundleID: bundleID)
        let scan = Task.detached(priority: .userInitiated) {
            let profiles = identity.profileCandidatesForSigning()
            let targets = try IPAAppGroupPreview.read(ipa, bundleID: bundleID)
            let now = Date()
            return targets.map { target in
                let ranked = ImportedSigningCertificate.rankedProfiles(
                    profiles, bundleID: target.id, requested: target.permissions, device: device, now: now,
                    installed: installed[target.id]
                )
                return ImportedSigningCertificate.GroupProfiles(
                    bundleID: target.id, requested: target.permissions,
                    ranked: ranked, device: device, now: now
                ).plan
            }
        }
        return try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
    }

    func signWithImportedCertificate(
        source: AppRecord,
        identity: ImportedSigningCertificate,
        requestedBundleID: String? = nil,
        appGroupChoices: CertificateAppGroups.Choices = [:],
        reviewAppGroups: @Sendable (CertificateAppGroups.Review) async throws -> CertificateAppGroups.Choices,
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void
    ) async throws -> AppRecord {
        let appID = source.id
        guard var app = try await fetchRecordForSigning(appID: appID, diagnosticCode: "SEAL-CERT-502"),
              identity.expires > Date() else {
            throw ImportedSigningCertificate.failure("应用记录不可用或证书已过期。")
        }
        if SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app) { return app }
        if SignedArtifactSnapshot.pendingPairedCertificateInstall(app) {
            if let settled = try await checkExistingNativeInstall(app, mayResubmit: false) { return settled }
            guard let current = try await appStore.fetchAll().first(where: { $0.id == appID }),
                  current.pendingSignedSnapshot?.installAttemptID == nil else {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            app = current
        }
        if !appGroupChoices.isEmpty {
            guard source.ipaRelativePath == app.ipaRelativePath, source.importedAt == app.importedAt,
                  source.originalBundleIdentifier == app.originalBundleIdentifier, source.size == app.size else {
                throw ImportedSigningCertificate.failure("原始 IPA 已变化，请重新选择 App Group。")
            }
        }
        let available = identity.profileCandidatesForSigning()
        let targetID = try identity.targetBundleID(for: app, requested: requestedBundleID)
        guard BundleIDPolicy.validationError(for: targetID, allowsEmoji: true) == nil else {
            throw ImportedSigningCertificate.failure("Bundle ID 格式无效。")
        }
        var runningSealKeychainGroups: [String]?
        var runningSealFallbackAccess: SignedAppAccessIdentity?
        if app.isSeal {
            guard let running = await SelfAppMetadata.installedIdentitySnapshot(),
                  let runningMain = running.mainTargetForSelfUpdate,
                  runningMain.teamIdentifier == identity.team,
                  runningMain.bundleIdentifier == targetID else {
                throw ImportedSigningCertificate.failure("更新运行中的 Seal 需要匹配当前签名团队和 Bundle ID。")
            }
            guard let original = runningMain.signedAccessIdentity else {
                throw Self.selfReplacementFailure(.candidateAccessChanged)
            }
            let access: SignedAppAccessIdentity
            do {
                access = try SealKeychainAccessGroup.verifiedAccess(original)
            } catch let mismatch as SelfAccessMismatch {
                try? await logStore?.append(category: .signing, level: .error,
                    message: "Seal 证书重签前核验未通过：\(mismatch.diagnostic)", code: mismatch.failure.code)
                throw mismatch.failure
            }
            runningSealKeychainGroups = access.orderedGroups
            runningSealFallbackAccess = access
        }
        let root = try await fileStore.signingWorkspace(appID: appID)
        defer { try? FileManager.default.removeItem(at: root) }
        let ipa = try await fileStore.fileURL(relativePath: app.ipaRelativePath)
        let workspace = SigningWorkspace()
        let originalID = app.originalBundleIdentifier
        let name = app.preferredDisplayName
        let icon = if let path = app.preferredIconRelativePath {
            try await fileStore.read(relativePath: path)
        } else { nil as Data? }
        await progress(.init(stage: .preparingBundle, app: app))
        let prepared = try await Task.detached(priority: .userInitiated) {
            try workspace.prepare(ipaURL: ipa, workspaceRoot: root, originalBundleID: originalID,
                                  teamID: identity.team, targetMainBundleID: targetID, preferredDisplayName: name,
                                  preferredIconData: icon, signingSource: .importedCertificate,
                                  signingCertificateSerial: identity.serial)
        }.value
        try Task.checkCancellation()
        let targets = try workspace.signedBundleTargets(in: prepared)
        let widgetID = targets.first { $0.bundleURL.lastPathComponent == SealWidgetSnapshot.extensionBundleName }?.bundleIdentifier
        // Older standalone records may lack the copy flag. Identify their
        // companion from the prepared bundle without treating them as self-updates.
        let declaredOriginalID = Bundle(url: prepared.appURL)?
            .object(forInfoDictionaryKey: "SealOriginalBundleIdentifier") as? String
        let hasSealCompanion = widgetID != nil
            && declaredOriginalID?.caseInsensitiveCompare(BundleIDPolicy.canonicalSealBundleIdentifier()) == .orderedSame
        let signsSealBundle = app.isSeal || app.isStandaloneSealCopy || hasSealCompanion
        let appGroupsEntitlementKey = SigningCompatibility.groups
        guard appGroupChoices.isEmpty || (!signsSealBundle &&
              Set(appGroupChoices.keys).isSubset(of: targets.map(\.bundleIdentifier))) else {
            throw ImportedSigningCertificate.failure("应用或扩展已变化，请重新选择 App Group。")
        }
        var requestedPermissions: [String: SigningCompatibility.Snapshot] = [:]
        var requestedAppGroupsByBundleID: [String: [String]] = [:]
        for target in targets {
            guard let application = ALTApplication(fileURL: target.bundleURL),
                  let entitlements = try? application.readEntitlements() else {
                throw ImportedSigningCertificate.failure("无法读取应用或扩展的签名权限，请重新导入完整的 IPA。")
            }
            requestedPermissions[target.bundleIdentifier] = SigningCompatibility.snapshot(
                Dictionary(uniqueKeysWithValues: entitlements.map { ($0.key.rawValue, $0.value) })
            )
            let groups = entitlements[ALTEntitlement(rawValue: appGroupsEntitlementKey)] as? [String] ?? []
            requestedAppGroupsByBundleID[target.bundleIdentifier] = Array(Set(groups)).sorted()
        }
        guard !available.isEmpty else {
            throw ImportedSigningCertificate.failure("证书缺少可读取的描述文件。")
        }
        let now = Date()
        let device = await installChannel.verifiedDeviceIdentifier()
        let installed = await certificateOverwriteTargets(for: app, bundleID: targetID)
        let rankedProfiles = targets.map { target in
            (target: target, candidates: ImportedSigningCertificate.rankedProfiles(
                available, bundleID: target.bundleIdentifier,
                requested: requestedPermissions[target.bundleIdentifier] ?? [:], device: device, now: now,
                installed: installed[target.bundleIdentifier]
            ))
        }

        var preferredProfiles: [String: Data] = [:]
        var sharedWidgetGroups: [String] = []
        var sharedWidgetKeychainGroup: String?
        let mainID = prepared.mappedMainBundleID
        let boxLiveProcessID = targets.first { $0.bundleURL.lastPathComponent == "BoxLiveProcess.appex" }?.bundleIdentifier
        let tunnelID = targets.first { $0.bundleURL.lastPathComponent == SealSignedCapabilities.packetTunnelBundleName }?.bundleIdentifier
        func expectedApplicationID(_ binding: ProvisioningProfileBinding, bundleID: String) -> String? {
            guard case .string(let profileAppID) = binding.entitlements["application-identifier"],
                  profileAppID.hasSuffix(binding.bundleIdentifier) else { return nil }
            return ImportedSigningCertificate.signedApplicationIdentifier(
                profileAppID: profileAppID, profileBundleID: binding.bundleIdentifier, targetBundleID: bundleID
            )
        }

        if signsSealBundle, let hosts = rankedProfiles.first(where: { $0.target.bundleIdentifier == mainID })?.candidates {
            let tunnel = rankedProfiles.first { $0.target.bundleIdentifier == tunnelID }?.candidates.first {
                Self.authorizesSealPacketTunnel($0.binding)
            }
            let vpnHost = tunnel.flatMap { _ in hosts.first { Self.authorizesSealPacketTunnel($0.binding) } }
            if let vpnHost { preferredProfiles[mainID] = vpnHost.data }
            let requested = (requestedAppGroupsByBundleID[mainID] ?? [])
                + (widgetID.flatMap { requestedAppGroupsByBundleID[$0] } ?? [])
                + [SealWidgetSnapshot.group]
            if let widgetID, let widgets = rankedProfiles.first(where: { $0.target.bundleIdentifier == widgetID })?.candidates {
                let orderedHosts = tunnel == nil ? hosts : hosts.sorted {
                    Self.authorizesSealPacketTunnel($0.binding) && !Self.authorizesSealPacketTunnel($1.binding)
                }
                let key = SealWidgetSnapshot.widgetKeychainEntitlementKey
                var keychainFallback: (host: Data, widget: Data, group: String)?
                sharedProfiles: for host in orderedHosts {
                    let hostGroups = Self.appGroupRules(in: host.binding.entitlements[appGroupsEntitlementKey])
                    let hostKeychain = Self.appGroupRules(in: host.binding.entitlements[key])
                    for widget in widgets {
                        let widgetGroups = Self.appGroupRules(in: widget.binding.entitlements[appGroupsEntitlementKey])
                        let shared = SealWidgetSnapshot.commonAppGroups(host: hostGroups, widget: widgetGroups, requested: requested)
                        let canPreserveHostKeychain = runningSealKeychainGroups?.allSatisfy {
                            SealWidgetSnapshot.permitsWidgetKeychainGroup($0, in: hostKeychain)
                        } ?? true
                        let keychainGroup = canPreserveHostKeychain
                            ? expectedApplicationID(host.binding, bundleID: mainID).flatMap {
                                SealWidgetSnapshot.widgetKeychainGroup(hostApplicationID: $0, hostRules: hostKeychain,
                                    widgetRules: Self.appGroupRules(in: widget.binding.entitlements[key]))
                            } : nil
                        if keychainFallback == nil, let keychainGroup {
                            keychainFallback = (host.data, widget.data, keychainGroup)
                        }
                        guard let group = shared.first else { continue }
                        preferredProfiles[mainID] = host.data
                        preferredProfiles[widgetID] = widget.data
                        sharedWidgetGroups = [group]
                        sharedWidgetKeychainGroup = keychainGroup
                        break sharedProfiles
                    }
                }
                if sharedWidgetGroups.isEmpty, let fallback = keychainFallback {
                    preferredProfiles[mainID] = fallback.host
                    preferredProfiles[widgetID] = fallback.widget
                    sharedWidgetKeychainGroup = fallback.group
                }
            }
            let chosenMain = hosts.first { $0.data == preferredProfiles[mainID] } ?? hosts.first
            if let tunnelID, let tunnel, let chosenMain, Self.authorizesSealPacketTunnel(chosenMain.binding) {
                preferredProfiles[tunnelID] = tunnel.data
            }
            if widgetID == nil {
                try? await logStore?.append(category: .signing, level: .warning,
                    message: "待签名的 Seal 安装包没有包含小组件扩展。")
            } else if !sharedWidgetGroups.isEmpty {
                try? await logStore?.append(category: .signing, level: .info,
                    message: "证书签名：Seal 和小组件使用共同授权的 App Group。")
            } else if sharedWidgetKeychainGroup != nil {
                try? await logStore?.append(category: .signing, level: .info,
                    message: "证书签名：Seal 和小组件使用共同授权的专用钥匙串组。")
            } else {
                try? await logStore?.append(category: .signing, level: .warning,
                    message: "证书签名：所选描述文件未共同授权 Seal 和小组件的数据共享。")
            }
        }

        var profileBindings: [String: ProvisioningProfileBinding] = [:]
        var universalTargets = Set<String>()
        var unmatchedBundleIDs = Set<String>()
        var material: [SideSignAppSigner.ProfileMaterial] = []
        var plannedGroups: [String: [String]] = [:]
        let groupProfiles: [ImportedSigningCertificate.GroupProfiles] = signsSealBundle ? [] : rankedProfiles.map {
            let id = $0.target.bundleIdentifier
            return .init(bundleID: id, requested: requestedPermissions[id] ?? [:],
                         ranked: $0.candidates, device: device, now: now)
        }
        let groupPlans = groupProfiles.map(\.plan)
        for plan in groupPlans where plan.planned(selecting: appGroupChoices[plan.bundleID]) == nil {
            throw ImportedSigningCertificate.profileAuthorizationFailure("请重新选择此描述文件已授权的 App Group。")
        }
        // Use the actual prepared targets and their selected profiles, even if the
        // editor was never opened. Do not scan or unpack the source a second time.
        var resolvedGroups = appGroupChoices
        if groupPlans.contains(where: { $0.needsReplacement && !$0.options.isEmpty && appGroupChoices[$0.bundleID] == nil }) {
            let records = (try? await appStore.fetchAll()) ?? []
            try Task.checkCancellation()
            let history = Self.groupHistory(records, app: app, mainID: mainID, team: identity.team)
            if let parent = records.first(where: { $0.id == app.replacesInstalledAppID }),
               parent.belongsInInstalledList, parent.usesImportedSigningCertificate,
               parent.originalBundleIdentifier == app.originalBundleIdentifier,
               (parent.mappedBundleIdentifier ?? parent.originalBundleIdentifier) == mainID,
               parent.effectiveSigningTeamID == identity.team, parent.pendingSignedSnapshot == nil {
                let saved = ImportedSigningCertificate.savedAppGroups(for: parent, package: identity.id, bundleID: mainID)
                for plan in groupPlans where resolvedGroups[plan.bundleID] == nil {
                    if let group = plan.restorable(saved) { resolvedGroups[plan.bundleID] = group }
                }
            }
            if let review = CertificateAppGroups.review(groupPlans, mainID: mainID, explicit: resolvedGroups,
                                                        previous: history.previous, occupied: history.occupied) {
                try Task.checkCancellation()
                let accepted = try await reviewAppGroups(review)
                try Task.checkCancellation()
                guard review.accepts(accepted), identity.expires > Date(),
                      let current = try await appStore.fetchAll().first(where: { $0.id == appID }),
                      current.ipaRelativePath == app.ipaRelativePath, current.importedAt == app.importedAt,
                      current.originalBundleIdentifier == app.originalBundleIdentifier, current.size == app.size,
                      try identity.targetBundleID(for: current, requested: requestedBundleID) == mainID else {
                    throw ImportedSigningCertificate.failure("应用或证书已变化，请重新选择 App Group。")
                }
                resolvedGroups.merge(accepted) { existing, _ in existing }
            }
        }
        for (index, entry) in rankedProfiles.enumerated() {
            let (target, candidates) = entry
            let id = target.bundleIdentifier
            let choice = resolvedGroups[id]
            let selected: ImportedSigningCertificate.ProfileCandidate
            if let choice, !signsSealBundle {
                guard let authorized = groupProfiles[index].profile(for: choice, now: Date()) else {
                    throw ImportedSigningCertificate.profileAuthorizationFailure("请重新选择此描述文件已授权的 App Group。")
                }
                selected = authorized
            } else if let candidate = candidates.first(where: { $0.data == preferredProfiles[id] }) ?? candidates.first {
                selected = candidate
            } else {
                throw ImportedSigningCertificate.profileAuthorizationFailure("\(id) 缺少匹配且有效的描述文件。")
            }
            if !ImportedSigningCertificate.allows(selected.binding.bundleIdentifier, bundleID: id) {
                unmatchedBundleIDs.insert(id)
            } else if selected.distribution == .enterprise {
                universalTargets.insert(id)
            }
            profileBindings[id] = selected.binding
            material.append(.init(bundleID: id, data: selected.data))
            guard !signsSealBundle else { continue }
            let plan = groupPlans[index]
            guard let planned = plan.planned(selecting: choice) else {
                throw ImportedSigningCertificate.profileAuthorizationFailure("请重新选择此描述文件已授权的 App Group。")
            }
            plannedGroups[id] = planned
            if let choice { try workspace.applyAppGroup(choice, to: target, plan: plan) }
            if !plan.original.isEmpty || choice != nil {
                let role = target.isMainApplication ? "主应用" : "扩展"
                let mode = appGroupChoices[id] != nil ? "指定" : choice != nil ? "已确认替代" :
                    (plan.needsReplacement ? "不使用" : "同名匹配")
                try? await logStore?.append(category: .signing, level: planned.isEmpty ? .warning : .info,
                    message: "证书签名 App Group · \(role)原有 \(plan.original.count) 个，同名 \(plan.retained.count) 个，可选 \(plan.options.count) 个，\(mode)，计划写入 \(planned.count) 个。")
            }
        }
        if !unmatchedBundleIDs.isEmpty {
            try? await logStore?.append(category: .signing, level: .warning,
                message: "证书签名保留 IPA 的 Bundle ID 与单份描述文件的签名标识，由 iOS 核验。",
                code: "SEAL-CERT-OTA")
        }
        var additionalWidgetGroups: [String: [String]] = [:]
        var additionalWidgetKeychainGroups: [String: [String]] = [:]
        if let widgetID, !sharedWidgetGroups.isEmpty {
            // BoxLiveProcess shares the group container (Box guest data
            // lives there; the extension cannot mmap guest code from the
            // host-private directory). It joins only when its own
            // profile authorizes the shared group; writing ALTAppGroups
            // for a group the extension is not entitled to would make
            // the runtime believe the group path works and black-screen
            // the guest, so the unauthorized case strips the declared
            // widget group instead and launch falls back to escape
            // staging.
            additionalWidgetGroups = [mainID: sharedWidgetGroups, widgetID: sharedWidgetGroups]
            var boxGroupAuthorized = false
            if let boxLiveProcessID, let boxBinding = profileBindings[boxLiveProcessID] {
                boxGroupAuthorized = Self.authorizedAppGroupCount(
                    requested: sharedWidgetGroups,
                    profile: boxBinding,
                    entitlementKey: appGroupsEntitlementKey
                ) == sharedWidgetGroups.count
                if boxGroupAuthorized {
                    additionalWidgetGroups[boxLiveProcessID] = sharedWidgetGroups
                } else {
                    try? await logStore?.append(category: .signing, level: .warning,
                        message: "证书签名：BoxLiveProcess 描述文件未授权共享 App Group，Box 多任务将走逃逸通道（客拷入扩展容器）。")
                }
            }
            for target in targets where additionalWidgetGroups[target.bundleIdentifier] != nil {
                let infoURL = target.bundleURL.appending(path: "Info.plist")
                guard let info = NSMutableDictionary(contentsOf: infoURL) else { continue }
                let oldGroups = info["ALTAppGroups"] as? [String] ?? []
                info["ALTAppGroups"] = Array(Set(oldGroups.filter { !SealWidgetSnapshot.isWidgetGroup($0) } + sharedWidgetGroups)).sorted()
                try info.write(to: infoURL)
            }
            if let boxLiveProcessID, !boxGroupAuthorized,
               let boxTarget = targets.first(where: { $0.bundleIdentifier == boxLiveProcessID }) {
                let infoURL = boxTarget.bundleURL.appending(path: "Info.plist")
                if let info = NSMutableDictionary(contentsOf: infoURL) {
                    let oldGroups = info["ALTAppGroups"] as? [String] ?? []
                    info["ALTAppGroups"] = oldGroups.filter { !SealWidgetSnapshot.isWidgetGroup($0) }
                    try info.write(to: infoURL)
                }
            }
        } else if signsSealBundle, boxLiveProcessID != nil {
            // No shared group at all (no widget, or profiles share
            // none): Box multitask will use escape staging at launch.
            try? await logStore?.append(category: .signing, level: .warning,
                message: "证书签名：未取得 Seal 与扩展共同授权的 App Group，Box 多任务将走逃逸通道（客拷入扩展容器）。")
        }
        if signsSealBundle, let widgetID,
           let widget = targets.first(where: { $0.bundleIdentifier == widgetID }),
           let hostProfile = profileBindings[mainID], let widgetProfileUUID = profileBindings[widgetID]?.profileUUID {
            let hint = SealWidgetHostProfile(record: .init(id: mainID.lowercased(), name: "Seal",
                startsAt: hostProfile.creationDate, expiresAt: hostProfile.expirationDate),
                widgetBundleID: widgetID, widgetProfileUUID: widgetProfileUUID)
            try JSONEncoder().encode(hint).write(to: widget.bundleURL.appending(path: SealWidgetHostProfile.fileName), options: .atomic)
            if let sharedWidgetKeychainGroup {
                additionalWidgetKeychainGroups = [mainID: [sharedWidgetKeychainGroup], widgetID: [sharedWidgetKeychainGroup]]
            }
        }
        try workspace.addOTAArtifactMarker(in: prepared.appURL)
        let memoryLimit = MemoryLimitPreference.override(app.originalBundleIdentifier)
        await progress(.init(stage: .signing, app: app))
        let signatureTime = Date()
        try workspace.setInstalledAppMarker(
            in: prepared.appURL, bundleID: prepared.mappedMainBundleID, source: .importedCertificate,
            certificateSerial: identity.serial, team: identity.team, signedAt: signatureTime,
            installedProfile: profileBindings[prepared.mappedMainBundleID]
        )
        // 导入证书签 Seal 本体时同样合并 Box 客组：运行组保序在前，
        // 无运行身份的独立 Seal 包以自身签名 App ID 组在前；客组只追加
        // 所选主描述文件实际授权的部分。首个运行组未获授权时 fail
        // closed：整表被签名器丢弃会让已登录 Apple ID 静默失效。
        let mainAppKeychainAccessGroups: [String]?
        if signsSealBundle {
            let baseGroups = runningSealKeychainGroups ?? [
                profileBindings[mainID].flatMap {
                    expectedApplicationID($0, bundleID: mainID)
                } ?? "\(identity.team).\(mainID)"
            ]
            guard let merged = SealKeychainAccessGroupPolicy.validatedMergedGroups(
                runningGroups: baseGroups,
                teamIdentifier: identity.team,
                authorizedRules: Self.appGroupRules(
                    in: profileBindings[mainID]?.entitlements["keychain-access-groups"]
                ),
                defaultGroup: profileBindings[mainID].flatMap {
                    expectedApplicationID($0, bundleID: mainID)
                } ?? "\(identity.team).\(mainID)"
            ) else {
                throw ImportedSigningCertificate.failure(
                    "所选描述文件未授权当前 Seal 凭据所在的钥匙串组，继续签名会让已登录账号失效；请换用授权该组的描述文件。"
                )
            }
            mainAppKeychainAccessGroups = merged
            // BoxLiveProcess 的种子组带占位 Team 前缀，导入证书路径按
            // 通配规则解析时会全被滤掉；显式补 1...127 客组（签名器只
            // 写入扩展描述文件实际授权的子集），不补裸组。
            if let boxLiveProcessID {
                additionalWidgetKeychainGroups[boxLiveProcessID] =
                    SealKeychainAccessGroupPolicy.guestGroups(teamIdentifier: identity.team)
            }
        } else {
            mainAppKeychainAccessGroups = runningSealKeychainGroups
        }
        try await SideSignAppSigner.signAppBundle(
            at: prepared.appURL, removeAppClipAssociation: prepared.removedAppClip,
            certificateData: identity.certificate, privateKeyData: identity.privateKey,
            teamID: identity.team, teamName: identity.name, isFreeTeam: false,
            mainBundleID: prepared.mappedMainBundleID, mainAppKeychainAccessGroups: mainAppKeychainAccessGroups,
            mainAppIncreasedMemoryLimit: memoryLimit,
            profiles: material, useExplicitTargetProfiles: true,
            additionalAppGroupsByTarget: additionalWidgetGroups,
            additionalKeychainGroupsByTarget: additionalWidgetKeychainGroups,
            increasedMemoryLimitTargets: signsSealBundle
                ? Set([boxLiveProcessID].compactMap { $0 }) : [],
            mappedGroups: plannedGroups, preferredAppGroups: resolvedGroups,
            packetTunnelTargets: signsSealBundle ? (tunnelID.map { Set([mainID, $0]) } ?? []) : [],
            onDiagnostic: { [logStore] line in
                Task { try? await logStore?.append(category: .signing, level: .info, message: line) }
            }
        )
        var applicationIDs: [String: String] = [:]
        var signedSnapshots: [String: SigningCompatibility.Snapshot] = [:]
        for target in targets {
            guard let profile = material.first(where: { $0.bundleID == target.bundleIdentifier }),
                  try Data(contentsOf: target.bundleURL.appending(path: "embedded.mobileprovision")) == profile.data,
                  let binding = profileBindings[target.bundleIdentifier],
                  let expectedAppID = expectedApplicationID(binding, bundleID: target.bundleIdentifier),
                  let application = ALTApplication(fileURL: target.bundleURL),
                  let signedEntitlements = try? application.readEntitlements(),
                  let appID = signedEntitlements[ALTEntitlement.applicationIdentifier] as? String else {
                throw ImportedSigningCertificate.failure("签名产物中的描述文件或 App ID 不匹配。")
            }
            guard appID == expectedAppID else {
                throw ImportedSigningCertificate.failure("签名产物中的描述文件或 App ID 不匹配。")
            }
            if let expected = plannedGroups[target.bundleIdentifier] {
                let actual = signedEntitlements[ALTEntitlement(rawValue: appGroupsEntitlementKey)] as? [String]
                guard CertificateAppGroups.matchesSignature(actual, expected: expected,
                                                          preferred: resolvedGroups[target.bundleIdentifier]) else {
                    throw ImportedSigningCertificate.failure("App Group 写入核验失败，请重新选择已授权的组。")
                }
                if !expected.isEmpty {
                    let role = target.isMainApplication ? "主应用" : "扩展"
                    try? await logStore?.append(category: .signing, level: .info,
                        message: "证书签名 App Group · \(role)已写入并核对 \(expected.count) 个。")
                }
            }
            if target.bundleIdentifier == prepared.mappedMainBundleID, let runningSealFallbackAccess {
                let groups = signedEntitlements[ALTEntitlement(rawValue: "keychain-access-groups")] as? [String]
                let access = SignedAppAccessIdentity(
                    applicationIdentifier: appID, keychainAccessGroups: groups?.isEmpty == false ? groups : nil
                )
                if let mismatch = access.mismatch(from: runningSealFallbackAccess) {
                    try? await logStore?.append(category: .signing, level: .error,
                        message: "Seal 证书重签后核验未通过：\(mismatch.diagnostic)", code: "SEAL-SELF-117")
                    throw Self.selfReplacementFailure(.candidateAccessChanged)
                }
            }
            if let expected = additionalWidgetKeychainGroups[target.bundleIdentifier] {
                let key = ALTEntitlement(rawValue: SealWidgetSnapshot.widgetKeychainEntitlementKey)
                if !Set(expected).isSubset(of: signedEntitlements[key] as? [String] ?? []) {
                    try? await logStore?.append(category: .signing, level: .warning,
                        message: "小组件专用钥匙串组未写入签名：\(target.bundleIdentifier)")
                }
            }
            if let expectedGroups = additionalWidgetGroups[target.bundleIdentifier] {
                let signedGroups = signedEntitlements[ALTEntitlement(rawValue: appGroupsEntitlementKey)] as? [String] ?? []
                if !Set(expectedGroups).isSubset(of: signedGroups) {
                    try? await logStore?.append(
                        category: .signing, level: .warning,
                        message: "小组件共享组未写入签名：\(target.bundleIdentifier)"
                    )
                }
            }
            signedSnapshots[target.bundleIdentifier] = SigningCompatibility.snapshot(
                Dictionary(uniqueKeysWithValues: signedEntitlements.map { ($0.key.rawValue, $0.value) })
            )
            applicationIDs[target.bundleIdentifier] = appID
        }
        guard let mainProfile = profileBindings[prepared.mappedMainBundleID] else {
            throw ImportedSigningCertificate.failure("签名产物缺少主应用描述文件。")
        }
        if !signsSealBundle, let old = installed[mainID] {
            let sameTeam = old.team == identity.team
            let sameID = old.appID == applicationIDs[mainID]
            try? await logStore?.append(
                category: .signing, level: sameTeam && sameID ? .info : .warning,
                message: "证书覆盖签名核对，团队一致=\(sameTeam)，主应用签名标识一致=\(sameID)。",
                code: "SEAL-CERT-OTA"
            )
        }
        let output = root.appending(path: "imported-certificate.ipa")
        try await Task.detached(priority: .userInitiated) {
            try workspace.package(prepared, outputURL: output)
        }.value
        try Task.checkCancellation()
        let plugins = if let expected = prepared.pluginInventory {
            try IPAPluginEdit.validateSignedArtifact(expected: expected, signedIPA: output)
        } else {
            try IPAPluginEdit.validateSignedArtifact(sourceIPA: ipa, signedIPA: output)
        }
        let digest = Task.detached(priority: .utility) { try AppFileStore.streamingSHA256(url: output) }
        defer { digest.cancel() }
        let result = PortalSigningResult(
            mappedMainBundleID: prepared.mappedMainBundleID, mappedBundleIdentifiers: prepared.bundleIDMappings,
            expirationDate: mainProfile.expirationDate, signedIPAURL: output,
            updatedSecret: AccountSecret(email: "", accountIdentifier: "", dsid: "", authToken: "", password: nil),
            certificateSerialNumber: identity.serial, certificateExpirationDate: identity.expires,
            certificateMachineIdentifier: nil, deviceIdentifier: device ?? "",
            teamID: identity.team, profileBindings: profileBindings, applicationIdentifiers: applicationIDs,
            extensionProfileStrategy: .independentProfiles,
            droppedExtensionBundleIdentifiers: app.extensions.map(\.originalBundleIdentifier).filter { prepared.bundleIDMappings[$0] == nil },
            memoryLimitOverride: memoryLimit,
            pluginInventory: prepared.pluginInventory,
            signedSnapshots: signedSnapshots
        )
        let hash = try await withTaskCancellationHandler {
            try await digest.value
        } onCancel: {
            digest.cancel()
        }
        try Task.checkCancellation()
        let signedPath = try await fileStore.storeSignedIPA(sourceURL: output, appID: appID)
        let originalState = app.state
        applySigningResult(
            result, signedPath: signedPath, accountID: nil, universalTargets: universalTargets,
            signingTime: signatureTime,
            entitlementValidationStatus: unmatchedBundleIDs.isEmpty ? "已按 embedded.mobileprovision 校验" : "由 iOS 核验描述文件",
            to: &app
        )
        app.pendingSignedSnapshot?.installedPluginPaths = plugins
        SignedArtifactSnapshot.stageCertificateIPA(in: &app, sha256: hash, originalState: originalState)
        try await appStore.save(app)
        identity.rememberPackage(for: appID, sha256: hash, bundleID: mainID, appGroupChoices: resolvedGroups)
        try Task.checkCancellation()
        return try await installSignedArtifact(
            appID: appID, expectedArtifactSHA256: hash,
            onInstallProgress: onInstallProgress, progress: progress
        )
    }

    private static func authorizesSealPacketTunnel(_ profile: ProvisioningProfileBinding) -> Bool {
        appGroupRules(in: profile.entitlements[SealSignedCapabilities.networkExtensionKey])
            .contains(SealSignedCapabilities.packetTunnelValue)
    }

    private static func appGroupRules(in value: ProvisioningEntitlementValue?) -> [String] {
        guard case .array(let entries) = value else { return [] }
        return entries.compactMap {
            guard case .string(let identifier) = $0 else { return nil }
            return identifier
        }
    }

    private static func authorizedAppGroupCount(
        requested: [String],
        profile: ProvisioningProfileBinding,
        entitlementKey: String
    ) -> Int {
        guard requested.isEmpty == false,
              case .array(let authorizedValues)? = profile.entitlements[entitlementKey]
        else { return 0 }

        return requested.reduce(into: 0) { count, groupIdentifier in
            let requestedValue = ProvisioningEntitlementValue.string(groupIdentifier)
            if authorizedValues.contains(where: { $0.permits(requestedValue) }) {
                count += 1
            }
        }
    }

    private func connectPreparedAppleIDInstallation(
        _ deviceIdentifier: String,
        pauseCellular: (@Sendable () async throws -> Bool)?,
        connectWiFiVPN: (@Sendable () async -> Bool)? = nil
    ) async throws -> OperationNetworkRoute? {
        let cellularOnly: Bool? = if pauseCellular != nil {
            try? await RequiresCellularRenewalIntent.resolveNetwork()
        } else {
            nil
        }
        try Task.checkCancellation()
        let connectedDevice: String
        let route: OperationNetworkRoute?
        if cellularOnly == true, let pauseCellular {
            do {
                connectedDevice = try await startCellularInstallationChannel(pauseCellular)
                route = .cellular
            } catch let failure as ImportFailure where failure.code == "SEAL-CELL-SIGN-002" {
                guard await DeviceTunnelLink.hasUsableWiFi() else { throw failure }
                connectedDevice = try await startInstallChannelInCurrentRound(connectWiFiVPN: connectWiFiVPN)
                route = .wifi
            }
        } else {
            connectedDevice = try await startInstallChannelInCurrentRound(connectWiFiVPN: connectWiFiVPN)
            route = cellularOnly == false ? .wifi : nil
        }
        guard connectedDevice.caseInsensitiveCompare(deviceIdentifier) == .orderedSame else {
            throw Self.failure(reason: "当前连接的设备与签名授权设备不同。", recovery: "连接原配对设备后重试", code: "SEAL-PAIR-205")
        }
        return route
    }

    nonisolated static func cellularSwitchFailure(
        _ title: String = "无法切换蜂窝网络",
        reason: String = "快捷指令没有完成蜂窝网络切换。",
        recovery: String = "检查「Seal 自动续签」的名称和回环 VPN，允许访问「设置」后重试安装。"
    ) -> ImportFailure {
        ImportFailure(title: title, reason: reason, recovery: recovery,
                      code: "SEAL-CELL-SIGN-002", condition: .tunnelUnavailable,
                      action: .reinstallFromSignedArtifact, retryDisposition: .manual,
                      operation: .install, origin: .deviceChannel)
    }

    private func startCellularInstallationChannel(
        _ pauseCellular: (@Sendable () async throws -> Bool)?
    ) async throws -> String {
        guard let pauseCellular else { return try await startInstallChannelInCurrentRound() }
        guard try await pauseCellular() else { throw Self.cellularSwitchFailure() }
        return try await startInstallChannelInCurrentRound(stagedCellular: true)
    }

    private func startInstallChannelInCurrentRound(
        stagedCellular: Bool = false, after initialError: Error? = nil,
        connectWiFiVPN: (@Sendable () async -> Bool)? = nil
    ) async throws -> String {
        var attempt = initialError == nil ? 0 : 1
        var recoveryError = initialError
        let retryStart = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let generation = channelRecoveryGeneration
            do {
                if let recoveryError {
                    return try await recoverInstallChannel(
                        after: recoveryError, generation: generation, attempt: min(attempt, 3),
                        stagedCellular: stagedCellular
                    )
                }
                return if stagedCellular {
                    try await installChannel.startForCellularInstallation(briefly: false)
                } else {
                    try await DeviceConnectionLogContext.$handlesExternalVPN.withValue(connectWiFiVPN != nil) {
                        try await installChannel.start()
                    }
                }
            } catch {
                if !stagedCellular, (error as? ImportFailure)?.code == "SEAL-VPN-011",
                   let connectWiFiVPN {
                    try Task.checkCancellation()
                    let ready = await connectWiFiVPN()
                    try Task.checkCancellation()
                    guard ready else { throw error }
                    // One new handshake, never relaunch the shortcut in this loop.
                    return try await DeviceConnectionLogContext.$handlesExternalVPN.withValue(true) {
                        try await installChannel.startForLocalInstallation()
                    }
                }
                let mayRetry = DeviceChannelTransientPolicy.isTransientChannelFailure(error)
                    || (recoveryError != nil && error is HardTimeout.TimeoutError)
                guard mayRetry,
                      RenewalExecutionPolicy.mayRetryConnection(
                          failures: attempt + 1, elapsed: retryStart.duration(to: .now), stagedCellular: stagedCellular
                      ),
                      await Self.canContinueCurrentRound() else { throw error }
                // Retain the original reset reason if a shared recovery times out.
                if !(error is HardTimeout.TimeoutError) { recoveryError = error }
                attempt += 1
                try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
            }
        }
    }

    func hasUnsettledSelfInstallation() async throws -> Bool {
        guard let selfReplacement else { return false }
        return try await selfReplacement.reconcileAtLaunch() != .none
    }

    /// Use only a live connection to this same paired device. No VPN launch, pairing
    /// prompt or network change. iOS still validates the signed package in either route.
    private func pairedCertificateOverwriteDevice(
        _ app: AppRecord, candidate: AppRecord, bundleID: String, publicOTA: Bool,
        signedIPA: URL, expiry: Date?
    ) async throws -> String? {
        guard SignedArtifactSnapshot.canUsePairedCertificateOverwrite(app, publicOTA: publicOTA),
              let expiry, expiry > Date(), installRecoveryJournal != nil,
              let connection = await installChannel.verifiedConnectionSnapshot(), !connection.needsRecheck,
              let device = await installChannel.verifiedDeviceIdentifier(), !device.isEmpty,
              PairingDeviceIdentity.matches(connection.deviceIdentifier, device),
              !candidate.signingTargets.isEmpty,
              PreInstallValidation.validate(app: candidate, bundleIdentifier: bundleID, deviceIdentifier: device,
                  accountTeamID: candidate.signingTeamID, certificateSerialNumber: candidate.certificateSerialNumber) == .ok,
              let info = SignedArtifactBundleIDReader.mainInfoDictionary(at: signedIPA),
              info["CFBundleIdentifier"] as? String == bundleID,
              SealInstalledAppMarker.artifactIdentifier(in: info) != nil,
              await installChannel.isReady() else { return nil }
        try Task.checkCancellation()
        guard let checked = try? await installChannel.checkExistingConnection(
            prefersCellularLoopback: connection.usedCellularRoute
        ), PairingDeviceIdentity.matches(checked, device) else {
            try Task.checkCancellation()
            return nil
        }
        try Task.checkCancellation()
        return checked
    }

    func installSignedArtifact(
        appID: UUID,
        showsConnectionStage: Bool = true,
        pauseCellularForInstallation: (@Sendable () async throws -> Bool)? = nil,
        connectWiFiVPN: (@Sendable () async -> Bool)? = nil,
        usesCellularLoopback: Bool = false,
        expectedArtifactSHA256: String? = nil,
        resumingAttempt: InstallRecoveryJournalEntry? = nil,
        usePublicOTA: Bool = false,
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void
    ) async throws -> AppRecord {
        try? await logStore?.append(
            category: .system,
            level: .info,
            message: "[SEAL-OP] 安装已签名包: appID \(appID.uuidString.prefix(8))"
        )
        guard var app = try await fetchRecordForSigning(
            appID: appID,
            diagnosticCode: "SEAL-INSTALL-719"
        ) else {
            throw Self.failure(
                reason: "本机签名包记录不完整。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-719"
            )
        }
        if let expectedArtifactSHA256, app.signedIPASHA256 != expectedArtifactSHA256 {
            throw Self.cellularRenewalFailure("本轮签名的 IPA 已变化，请重新选择安装。")
        }
        guard SignedArtifactSnapshot.canReuseCustomization(app) else {
            throw Self.failure(reason: "应用名称或图标已修改。", recovery: "重新签名", code: "SEAL-INSTALL-719")
        }
        if resumingAttempt == nil { app = try await recoverUnsubmittedInstall(app) }
        if resumingAttempt == nil, Self.mayHavePendingNativeInstall(app) {
            if let settled = try await checkExistingNativeInstall(app) { return settled }
            guard let current = try await appStore.fetchAll().first(where: { $0.id == appID }),
                  current.signedIPASHA256 == app.signedIPASHA256,
                  current.pendingSignedSnapshot?.installAttemptID == nil else {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            app = current
        }
        var validationApp = SignedArtifactSnapshot.installationValidationRecord(from: app)
        guard let signedPath = app.signedIPARelativePath,
              let expectedSHA256 = app.signedIPASHA256,
              let bundleIdentifier = validationApp.mappedBundleIdentifier else {
            throw Self.failure(
                reason: "本机签名包记录不完整。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-719"
            )
        }
        guard try await fileStore.exists(relativePath: signedPath) else {
            app.signedArtifactStatus = .missing
            try await persistAppState(app)
            throw Self.failure(
                reason: "本机保存的签名包文件缺失。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-711"
            )
        }
        let certificatePackage = validationApp.usesImportedSigningCertificate
        if usePublicOTA {
            guard certificatePackage, expectedArtifactSHA256 == expectedSHA256 else {
                throw SealPublicOTAInstaller.failure("签名包已变化，请重新选择要安装的应用。")
            }
            guard app.signedArtifactStatus != .awaitingVerification,
                  !(await SealLocalOTAInstaller.shared.hasSubmitted(
                      bundleID: bundleIdentifier, artifactSHA256: expectedSHA256
                  )) else {
                throw SealPublicOTAInstaller.failure("上一次安装已交给 iOS，请先查看主屏幕上的安装结果。")
            }
        }
        // The local server's in-memory handoff disappears on relaunch. The
        // persisted pending state still requires an independent installation check.
        if certificatePackage, SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app) {
            await progress(.init(stage: .verifying, app: app,
                                 detail: SigningStageUpdate.waitingForInstallConfirmation))
            return app
        }
        let ipaURL = try await fileStore.fileURL(relativePath: signedPath)
        // OTA reads the file directly. The native channel still reuses the same
        // mapped bytes for validation and its existing installation API.
        let cachedData: Data?
        let actualSHA256: String
        if certificatePackage {
            cachedData = nil
            let digest = Task.detached(priority: .utility) { try AppFileStore.streamingSHA256(url: ipaURL) }
            actualSHA256 = try await withTaskCancellationHandler {
                try await digest.value
            } onCancel: {
                digest.cancel()
            }
        } else {
            let data = try await fileStore.read(relativePath: signedPath)
            cachedData = data
            actualSHA256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        guard actualSHA256.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            app.signedArtifactStatus = .damaged
            try await persistAppState(app)
            throw Self.failure(
                reason: "本机签名包的 SHA-256 校验不一致。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-712"
            )
        }
        let recordedExpirationDate = validationApp.expiryDate ?? validationApp.provisioningProfileExpirationDate
        guard BundleIDPolicy.validationError(for: bundleIdentifier, allowsEmoji: validationApp.usesImportedSigningCertificate) == nil else {
            app.signedArtifactStatus = .damaged
            try await persistAppState(app)
            throw Self.failure(
                reason: "本机签名包的 Bundle ID 记录不完整或格式无效。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-716"
            )
        }

        try await bindInstalledOverwrite(&app, bundleIdentifier: bundleIdentifier)
        var pairedDevice: String?
        if certificatePackage {
            if !app.isSeal, app.replacesInstalledAppID != nil || app.belongsInInstalledList {
                let inFlight = try await installRecoveryJournal?.entries().contains {
                    $0.phase == .awaitingDeviceConfirmation && $0.appRecordID != app.id
                        && $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
                        && Date().timeIntervalSince($0.verificationRequestedAt ?? $0.startedAt)
                            < ($0.pendingSnapshot?.usesPublicOTA == true ? 3600 : InstallRecoveryJournalEntry.confirmationGrace)
                }
                guard inFlight != true, await !SealLocalOTAInstaller.shared.isSupplyingInstallation(for: bundleIdentifier) else {
                    throw SealLocalOTAInstaller.failure("上一次安装仍在进行中，请稍后检查安装结果。")
                }
            }
            validationApp.signingTargets = SignedArtifactProfileReader.restoringUniversalAuthorization(
                for: validationApp.signingTargets, at: ipaURL
            )
            if app.pendingSignedSnapshot != nil {
                app.pendingSignedSnapshot?.signingTargets = validationApp.signingTargets
            }
            pairedDevice = try await pairedCertificateOverwriteDevice(
                app, candidate: validationApp, bundleID: bundleIdentifier, publicOTA: usePublicOTA,
                signedIPA: ipaURL, expiry: recordedExpirationDate
            )
            try Task.checkCancellation()
        }
        if certificatePackage, pairedDevice == nil {
            let targets = validationApp.signingTargets
            guard let archive = try? Archive(url: ipaURL, accessMode: .read) else {
                throw ImportFailure(title: "安装前验证失败", reason: "签名包不是有效的 IPA。",
                                    recovery: "重新签名后再安装", code: "SEAL-INSTALL-721")
            }
            let packageSize = try ipaURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let packageSize, packageSize > 0 else {
                throw ImportFailure(title: "安装前验证失败", reason: "请重新签名后安装。",
                                    recovery: "重新签名", code: "SEAL-INSTALL-721")
            }
            try await checkInstallStorage(archive, packageBytes: UInt64(packageSize))
            // Older records may lack the expiry. Read it for the install receipt
            // when possible, but leave profile authorization to iOS.
            let expirationDate = recordedExpirationDate ?? validationApp.effectiveSigningExpirationDate
                ?? SignedArtifactProfileReader.authorizationDetails(in: archive).compactMap(\.expirationDate).min()
            let validation = SignedArtifactValidator.validate(
                archive: archive, expectedBundleID: bundleIdentifier,
                expectedTargetBundleIDs: targets.map(\.bundleIdentifier),
                checksProfileEntries: false
            )
            if !validation.isValid {
                throw ImportFailure(title: "安装前验证失败", reason: validation.failureReason ?? "签名包结构不完整。",
                                    recovery: "重新签名后再安装", code: validation.failureCode ?? "SEAL-INSTALL-720")
            }
            try? await logStore?.append(
                category: .installation, level: .info,
                message: "付费证书签名包结构已核对，准备通过\(usePublicOTA ? "公网" : "本机") OTA 提交 iOS 验证。",
                code: "SEAL-OTA-ROUTE"
            )
            guard let info = SignedArtifactBundleIDReader.mainInfoDictionary(in: archive),
                  let build = info["CFBundleVersion"] as? String else {
                throw SealLocalOTAInstaller.failure("签名包缺少构建号。")
            }
            if Bundle.main.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
                try SealReplacementVersion.validate(info["CFBundleShortVersionString"] as? String,
                                                    installedRenewal: app.belongsInInstalledList)
            }
            let handoff: SealLocalOTAInstaller.Handoff?
            let publicURL: URL?
            if usePublicOTA {
                await progress(.init(stage: .pushing, app: app, detail: SealPublicOTAInstaller.uploadStage))
                publicURL = try await SealPublicOTAInstaller.prepare(
                    ipa: ipaURL, bundleID: bundleIdentifier, build: build,
                    title: app.displayName, sha256: expectedSHA256.lowercased(), progress: onInstallProgress
                )
                handoff = nil
            } else {
                publicURL = nil
                await progress(.init(stage: .pushing, app: app, detail: "正在准备本机安装"))
                let local: SealLocalOTAInstaller.Handoff
                do {
                    local = try await SealLocalOTAInstaller.shared.prepare(
                        ipa: ipaURL, bundleID: bundleIdentifier, build: build, title: app.displayName,
                        artifactSHA256: expectedSHA256, onProgress: { fraction in
                            Task { await onInstallProgress(fraction) }
                        }
                    )
                } catch let failure as ImportFailure where failure.code == SealLocalOTAInstaller.identityUnavailableCode {
                    app.signedArtifactStatus = .available
                    app.lastInstallFailureCode = failure.code
                    app.lastInstallFailureReason = failure.reason
                    try await persistAppState(app)
                    throw failure
                } catch {
                    try Task.checkCancellation()
                    throw SealLocalOTAInstaller.failure("本机 HTTPS 安装服务未能启动。")
                }
                do {
                    var retries = 2
                    while let accessFailure = await SealLocalOTAInstaller.shared.manifestAccessFailure(local) {
                        try Task.checkCancellation()
                        guard retries > 0, accessFailure.isTransient, await Self.canContinueCurrentRound() else {
                            throw SealLocalOTAInstaller.failure(accessFailure.reason)
                        }
                        retries -= 1
                        try await Task.sleep(for: .seconds(2))
                    }
                } catch {
                    await SealLocalOTAInstaller.shared.cancel(local.id)
                    throw error
                }
                handoff = local
            }
            let previous = app
            let attemptID = UUID()
            let records = (try? await appStore.fetchAll()) ?? []
            let baseline = app.replacesInstalledAppID.flatMap { id in records.first { $0.id == id } }
                ?? (app.belongsInInstalledList ? app : nil)
            let version = info["CFBundleShortVersionString"] as? String ?? app.version
            app.signedArtifactStatus = .awaitingVerification
            app.lastInstallFailureCode = nil
            app.lastInstallFailureReason = nil
            SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
            app.pendingSignedSnapshot?.installAttemptID = attemptID
            app.pendingSignedSnapshot?.pairedCertificateInstall = nil
            app.pendingSignedSnapshot?.otaSubmittedAt = Date()
            app.pendingSignedSnapshot?.usesPublicOTA = usePublicOTA
            app.pendingSignedSnapshot?.wasInstalledBeforeAttempt = baseline != nil
            // An already-declared marker proves these exact signed bytes are
            // installed as well. Keep it so retrying the same artifact can settle.
            let artifactMarker = SealInstalledAppMarker.artifactIdentifier(in: info)
            let entry = InstallRecoveryJournalEntry(
                attemptID: attemptID,
                appRecordID: app.id,
                replacesInstalledRecordID: app.replacesInstalledAppID,
                bundleIdentifier: bundleIdentifier,
                relatedBundleIdentifiers: validationApp.signingTargets.map(\.bundleIdentifier),
                expectedVersion: version,
                expectedBuildNumber: build,
                teamIdentifier: validationApp.signingTeamID,
                markerVersion: SealInstalledAppMarker.markerVersion(in: info, for: bundleIdentifier),
                artifactMarker: artifactMarker,
                selfOTASubmitter: Bundle.main.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
                    ? InstallRecoveryJournalEntry.processToken : nil,
                canConfirmVersionFromInventory: baseline == nil
                    || baseline?.version != version || baseline?.buildNumber != build,
                canReconcileFromInventory: artifactMarker != nil || baseline == nil
                    || baseline?.version != version || baseline?.buildNumber != build,
                pendingSnapshot: app.pendingSignedSnapshot,
                phase: .prepared,
                expiryDate: expirationDate,
                wasInstalledBeforeAttempt: baseline != nil,
                startedAt: Date()
            )
            do {
                try Task.checkCancellation()
                try await installRecoveryJournal?.begin(entry)
                try await persistAppState(app)
                await progress(.init(stage: .pushing, app: app,
                    detail: SigningStageUpdate.confirmSystemInstallation))
                try Task.checkCancellation()
                try await installRecoveryJournal?.markSubmitted(attemptID: attemptID, submissionIndex: 0)
                if let publicURL {
                    guard await SealPublicOTAInstaller.open(publicURL) else {
                        throw SealPublicOTAInstaller.failure("iOS 未接受安装链接。")
                    }
                } else if let handoff, !(await SealLocalOTAInstaller.shared.open(handoff)) {
                    throw SealLocalOTAInstaller.failure("iOS 未接受安装链接。")
                }
            } catch {
                if let handoff { await SealLocalOTAInstaller.shared.cancel(handoff.id) }
                try? await installRecoveryJournal?.remove(attemptID: attemptID)
                try? await persistAppState(previous)
                throw error
            }
            let certificate = validationApp.certificateSerialNumber.map {
                let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
                return String(SHA256.hash(data: Data(serial.utf8)).description.suffix(10))
            } ?? "无记录"
            let profiles = validationApp.signingTargets.map { target in
                let profile = target.profileUUID.map {
                    String(SHA256.hash(data: Data($0.uppercased().utf8)).description.suffix(10))
                } ?? "无记录"
                return "\(target.bundleIdentifier)=\(profile)"
            }.joined(separator: "，")
            try? await logStore?.append(
                category: .installation, level: .info,
                message: "已提交 \(app.displayName) 的\(usePublicOTA ? "公网" : "本机") OTA 安装链接，任务 \(attemptID)，证书指纹 \(certificate)，描述文件指纹 \(profiles)，IPA 指纹 \(expectedSHA256.prefix(12))。",
                code: "SEAL-OTA-HANDOFF"
            )
            return app
        }

        guard let expirationDate = recordedExpirationDate else {
            throw Self.failure(
                reason: "本机签名包记录不完整。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-719"
            )
        }
        guard expirationDate > Date() else {
            app.signedArtifactStatus = .expired
            try await persistAppState(app)
            throw Self.failure(
                reason: "本机签名包的描述文件已经过期。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-713"
            )
        }

        if showsConnectionStage {
            await progress(SigningStageUpdate(stage: .waitingForChannel, app: app, detail: SigningStageUpdate.preparingInstallation))
        }
        var nativeData = cachedData
        if pairedDevice != nil {
            // The file may have been replaced while the device was being checked.
            let bytes = try await fileStore.read(relativePath: signedPath)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
                throw Self.failure(reason: "本机签名包的 SHA-256 校验不一致。", recovery: "重新签名", code: "SEAL-INSTALL-712")
            }
            nativeData = bytes
            try? await logStore?.append(category: .installation, level: .info,
                message: "证书覆盖安装使用已连接的配对设备，等待系统安装回执。", code: "SEAL-OTA-ROUTE")
        }
        let currentDeviceIdentifier = if let pairedDevice {
            pairedDevice
        } else if let pauseCellularForInstallation {
            try await startCellularInstallationChannel(pauseCellularForInstallation)
        } else if let resumingAttempt {
            try await startNativeRecoveryChannel(resumingAttempt)
        } else {
            try await startInstallChannelInCurrentRound(stagedCellular: usesCellularLoopback, connectWiFiVPN: connectWiFiVPN)
        }
        // 三入口共用校验：**逐个 target** 核对（主程序 + 每个扩展）。
        // 此前这里只查主 target，于是「主 profile 有效、扩展 profile 已过期」的包
        // 能一路走到设备端，失败信息还是设备端的模糊错误。
        if case let .rejected(failure) = PreInstallValidation.validate(
            app: validationApp,
            bundleIdentifier: bundleIdentifier,
            deviceIdentifier: currentDeviceIdentifier,
            accountTeamID: validationApp.signingTeamID,
            certificateSerialNumber: validationApp.certificateSerialNumber
        ) {
            if resumingAttempt != nil { throw failure }
            app.signedArtifactStatus = PreInstallValidation.artifactStatus(forCode: failure.code)
            try await persistAppState(app)
            throw failure
        }

        if usesCellularLoopback || pauseCellularForInstallation != nil {
            app.pendingSignedSnapshot?.networkRoute = .cellular
        }
        do {
            return try await installSignedIPA(
                app: app,
                signedPath: signedPath,
                bundleIdentifier: bundleIdentifier,
                expirationDate: expirationDate,
                progress: progress,
                onInstallProgress: onInstallProgress,
                // 没有上传回调的调用者也需要收到安装阶段。
                // 上传完成时由签名侧补发 `.installing`。少了它，Seal 的
                // 「重新安装」永远等不到「该回主屏了」，自替换会在 installd 阶段
                // 一直等旧进程让位（与批量续签同一条规则，见 `InstallStageBridge`）。
                broadcastsInstallStage: true,
                preloadedData: nativeData,
                resumingAttempt: resumingAttempt
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as ImportFailure {
            if resumingAttempt != nil || MinimuxerInstallChannel.isWaitingForInstallResult(failure) { throw failure }
            app.state = app.state == .installed ? .installed : .signed
            app.signedArtifactStatus = .installFailed
            app.lastInstallFailureCode = failure.code
            app.lastInstallFailureReason = failure.reason
            try await persistAppState(app)
            throw failure
        } catch {
            if resumingAttempt != nil { throw error }
            app.state = app.state == .installed ? .installed : .signed
            app.signedArtifactStatus = .installFailed
            app.lastInstallFailureCode = "SEAL-INSTALL-500"
            // ⚠️ 用户文案不再带 `[域 码]`（2026-10-04 MJ 要求去术语）；
            // 诊断改走日志（下行 logStore.append），R92⑧ 已同步更新。
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "SEAL-INSTALL-500 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-INSTALL-500"
            )
            app.lastInstallFailureReason = "安装失败了，遇到了未知错误。\(ImportFailure.sendLogToAuthor)。"
            try await persistAppState(app)
            throw error
        }
    }

    private func persistNewSigningMaterial(
        _ updatedSecret: AccountSecret,
        serialNumber: String,
        accountID: UUID,
        originalSecret: AccountSecret,
        originalAccount: AppleAccountRecord
    ) async throws {
        // 轮换链路可能已经撤销旧证书并把清空后的状态持久化。补偿基线必须读取
        // 此刻的 Keychain/账号记录，不能回滚到函数入口那张已被 Apple 撤销的证书。
        let rollbackSecret = (try? await keychain.load(accountID: accountID, accountIdentifier: originalAccount.accountIdentifier)) ?? originalSecret
        let currentAccounts = try? await accountRepository.fetchAll()
        let rollbackAccount = currentAccounts?.first(where: { $0.id == accountID }) ?? originalAccount
        do {
            try await keychain.save(updatedSecret, for: accountID)
            guard let reloaded = try await keychain.load(accountID: accountID, accountIdentifier: rollbackAccount.accountIdentifier),
                  reloaded.certificateSerialNumber?.caseInsensitiveCompare(serialNumber) == .orderedSame,
                  let p12 = reloaded.certificateP12,
                  let certificate = try? ALTCertificate(p12Data: p12, password: nil),
                  certificate.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame else {
                throw Self.failure(
                    reason: "签名证书已从 Apple 获取，但写入本机 Keychain 后未能通过校验（重载的证书序列号与预期不一致）。",
                    recovery: "请稍后重试",
                    code: "SEAL-CERT-210"
                )
            }

            var updatedAccount = originalAccount
            updatedAccount.certificateSerialNumber = serialNumber
            updatedAccount.selectedCertificateSerialNumber = serialNumber
            updatedAccount.status = .verified
            updatedAccount.verificationFailureReason = nil
            updatedAccount.lastVerifiedAt = Date()
            try await accountRepository.save(updatedAccount)
        } catch {
            let originalError = error
            var rollbackFailures: [String] = []
            do {
                try await keychain.save(rollbackSecret, for: accountID)
            } catch {
                rollbackFailures.append("Keychain")
            }
            do {
                try await accountRepository.save(rollbackAccount)
            } catch {
                rollbackFailures.append("账号记录")
            }
            if rollbackFailures.isEmpty == false {
                throw Self.failure(
                    reason: "证书保存失败，之前的修改也没能完全恢复原状（可能受影响：\(rollbackFailures.joined(separator: "、"))）。",
                    recovery: "重新验证 Apple ID 后检查证书状态",
                    code: "SEAL-CERT-215"
                )
            }
            throw originalError
        }
    }

    private func persistRevokedSigningMaterial(
        _ updatedSecret: AccountSecret,
        revokedSerials: [String],
        accountID: UUID
    ) async throws {
        try await keychain.save(updatedSecret, for: accountID)
        guard var updatedAccount = try await accountRepository.fetchAll().first(where: {
            $0.id == accountID
        }) else {
            throw Self.failure(
                reason: "旧证书已撤销，但未找到对应账号记录，无法持久化轮换状态。",
                recovery: "重新添加并验证 Apple ID",
                code: "SEAL-CERT-228"
            )
        }
        let revoked = Set(revokedSerials.map {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
        })
        if let serial = updatedAccount.certificateSerialNumber,
           revoked.contains(SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)) {
            updatedAccount.certificateSerialNumber = nil
        }
        if let serial = updatedAccount.selectedCertificateSerialNumber,
           revoked.contains(SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)) {
            updatedAccount.selectedCertificateSerialNumber = nil
        }
        try await accountRepository.save(updatedAccount)
        try? await logStore?.append(
            category: .signing,
            message: "证书轮换事务：Apple 已撤销 \(revokedSerials.count) 张旧证书，本机绑定已同步清除"
        )
        await logStore?.flush()
    }

    private func recordCertificateRevocations(_ serialNumbers: [String], accountID: UUID) async throws {
        guard let certificateRecoveryJournal else { return }
        do {
            try await certificateRecoveryJournal.record(
                accountID: accountID,
                revokedSerialNumbers: serialNumbers
            )
        } catch {
            try? await logStore?.append(
                category: .renewal,
                level: .error,
                message: "证书已撤销，但受影响应用的恢复记录未能持久保存：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-CERT-240a"
            )
            await logStore?.flush()
            throw error
        }
        try? await logStore?.append(
            category: .renewal,
            level: .warning,
            message: "证书恢复任务已保存：账号 \(accountID.uuidString.prefix(8))，涉及 \(serialNumbers.count) 张证书；下次签名成功后继续恢复受影响应用",
            code: "SEAL-CERT-240"
        )
        await logStore?.flush()
    }

    /// 受旧证书影响的已安装应用（**纯函数**，便于单测）。
    ///
    /// 🔴 **刻意不按 `accountID` 过滤**（2026-09-24，用户拍板）。
    ///
    /// 这里原来有一条 `candidate.accountID == accountID`，它让三个条件**互斥**：
    /// - 「本机无私钥」要求该 accountID 在 keychain 里**没有条目** ⇒ 只有**删过账号**
    ///   （`SettingsViewModel.deleteAccount` 会 `keychain.delete`）或**重装 Seal** 才可能；
    /// - 而 `deleteAccount` **刻意不碰应用**（原文：「关联应用保留原账号绑定，用于防止
    ///   误用其他账号续签」）⇒ 已装 App 的 `accountID` 指向**已删除的 UUID**；
    ///   重新添加时 `duplicateAccount == nil` ⇒ 建**新 UUID** ⇒ 恒不相等。
    ///
    /// ⇒ 后果是**恢复永远不触发**（2026-09-24 连续两轮真机「自动续签 0 个」实证）。
    /// 那不是「保守」，是**失效**：撤销已经发生、App 已经打不开，恢复却一声不响地跳过。
    ///
    /// 判据其实**只需要证书序列号**：撤销的是某个 account 名下的证书，
    /// 序列号全局唯一 ⇒ 「谁的签名材料里含这个序列号，谁就受这次撤销影响」。
    /// **把 accountID 过滤加回来之前，先读上面这段。**
    static func appsAffectedByCertificateRotation(
        in apps: [AppRecord],
        revokedSerials: [String],
        excludingAppID: UUID,
        includeSeal: Bool
    ) -> [AppRecord] {
        let revoked = Set(revokedSerials.map {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
        })
        guard revoked.isEmpty == false else { return [] }
        return apps.filter { candidate in
            guard candidate.id != excludingAppID,
                  (candidate.state == .installed || candidate.isSeal),
                  includeSeal || candidate.isSeal == false else { return false }
            let serials = [candidate.certificateSerialNumber]
                .compactMap { $0 }
                + candidate.signingTargets.flatMap(\.certificateSerialNumbers)
            return serials.contains {
                revoked.contains(SigningCertificateSelectionPolicy.normalizedSerialNumber($0))
            }
        }.sorted { lhs, rhs in
            if lhs.isSeal != rhs.isSeal { return lhs.isSeal == false }
            return lhs.name < rhs.name
        }
    }

    func deferredSealCertificateRecoveryAccount(
        for seal: AppRecord, accountIDs: [UUID]
    ) async throws -> UUID? {
        guard let certificateRecoveryJournal, seal.isSeal,
              let teamID = seal.effectiveSigningTeamID else { return nil }
        let accounts = try await accountRepository.fetchAll()
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        let signers = Set(([seal.certificateSerialNumber].compactMap { $0 }
            + seal.signingTargets.flatMap(\.certificateSerialNumbers)).map(normalize)).subtracting([""])
        for account in accounts where accountIDs.contains(account.id)
            && account.teamID.caseInsensitiveCompare(teamID) == .orderedSame
            && AccountAvailabilityPolicy.isSelectable(account) {
            let revoked = try await certificateRecoveryJournal.revokedSerialNumbers(for: account.id)
            if !signers.isDisjoint(with: revoked.map(normalize)) { return account.id }
        }
        return nil
    }

    /// 证书轮换事务：把受旧证书影响的已安装应用逐个重新签名安装（Seal 始终最后）。
    ///
    /// ⚠️ **这条子流程推进的是「另一个 App」的阶段**，所以两件事都必须做对：
    ///
    /// 1. **`progress` 必须原样透传**。这里原来是 `progress: { _ in }` ——
    ///    子流程每一次阶段变化都被丢掉，抽屉就停在**父会话的最后一个阶段**
    ///    （构建 31 真机：父会话是 LiveContainer，`.verifying` 之后卡了 56 秒，
    ///    用户看到的是「正在验证安装」）。
    /// 2. **`broadcastsInstallStage` 必须是 true**。子流程只透传阶段、接不到安装通道的
    ///    `Double` 哨兵；而 Seal 自己就在受影响列表里，它的自替换必须拿到
    ///    `.installing` 才会触发「回主屏让 iOS 完成替换」—— 否则 installd 一直等旧进程
    ///    让位，直到 `waitForSelfReplacement` 的 894 秒上限才抛错。
    ///    （与批量续签同一条规则，见 `InstallStageBridge`。）
    ///
    /// 主体由 `SigningStageUpdate` 跟着信号走，调用方**不能**用父会话身份去判断
    /// 「这次的自替换是谁的」—— 那是同一个坑的另一半。
    ///
    /// 返回**成功恢复的 appID 集合** —— 失败路径要靠它算出「还有谁没恢复」，
    /// 见 `failureWithRotationConsequence`。
    @discardableResult
    private func resignAppsAffectedByCertificateRotation(
        revokedSerials: [String],
        accountID: UUID,
        excludingAppID: UUID,
        includeSeal: Bool,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        isCertificateRecoveryRun: Bool = false
    ) async -> Set<UUID> {
        guard let apps = try? await appStore.fetchAll() else { return [] }
        let affected = Self.appsAffectedByCertificateRotation(
            in: apps,
            revokedSerials: revokedSerials,
            excludingAppID: excludingAppID,
            includeSeal: includeSeal
        )
        guard affected.isEmpty == false else { return [] }
        try? await logStore?.append(
            category: .renewal,
            message: "证书轮换事务：自动续签 \(affected.count) 个受旧证书影响的已安装应用，Seal 始终最后安装"
        )
        var recovered: Set<UUID> = []
        for candidate in affected {
            do {
                _ = try await signAndInstall(
                    appID: candidate.id,
                    accountID: accountID,
                    requestedBundleIdentifier: candidate.mappedBundleIdentifier ?? candidate.preferredBundleIdentifier,
                    selectedCertificateSerialNumber: nil,
                    forceResign: true,
                    progress: progress,
                    broadcastsInstallStage: true,
                    isCertificateRecoveryRun: true,
                    allowsSealCertificateRecovery: includeSeal
                )
                recovered.insert(candidate.id)
                try? await logStore?.append(
                    category: .renewal,
                    message: "证书轮换事务：受影响应用 \(candidate.name) 已重新签名安装"
                )
            } catch {
                try? await logStore?.append(
                    category: .renewal,
                    level: .error,
                    message: "证书轮换事务：受影响应用 \(candidate.name) 自动恢复失败 \(ErrorDiagnosticFormatter.diagnostic(for: error))"
                )
            }
        }
        return recovered
    }

    private func finishCertificateRecoveryIfComplete(
        revokedSerials: [String],
        accountID: UUID,
        appID: UUID,
        alreadyRecovered: Set<UUID>
    ) async {
        guard let certificateRecoveryJournal else { return }
        let pending = await pendingRotationRecovery(
            revokedSerials: revokedSerials,
            appID: appID,
            alreadyRecovered: alreadyRecovered
        )
        guard pending.isEmpty else {
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "证书恢复任务仍有 \(pending.count) 个应用未完成；已保留记录，下一次签名成功后继续：\(pending.prefix(4).map(\.name).joined(separator: "、"))",
                code: "SEAL-CERT-240"
            )
            return
        }
        do {
            try await certificateRecoveryJournal.clear(accountID: accountID)
            try? await logStore?.append(
                category: .renewal,
                message: "证书恢复任务已全部完成并清除持久记录"
            )
        } catch {
            try? await logStore?.append(
                category: .renewal,
                level: .error,
                message: "证书恢复已完成，但本机任务记录未能清除：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-CERT-240a"
            )
        }
    }

    /// 本轮撤销后**仍未恢复**的受影响应用（空 = 没有撤销、或受影响的应用都恢复完了）。
    ///
    /// 单独抽出来是因为有**三条出口**要问同一个问题（`ImportFailure` 分支、
    /// 非 `ImportFailure` 分支、取消分支）—— 三处各写一遍必然漂移成
    /// 「修了一条、漏了另外两条」，本仓库反复踩过。
    private func pendingRotationRecovery(
        revokedSerials: [String],
        appID: UUID,
        alreadyRecovered: Set<UUID>
    ) async -> [AppRecord] {
        guard revokedSerials.isEmpty == false else { return [] }
        return Self.appsAffectedByCertificateRotation(
            in: (try? await appStore.fetchAll()) ?? [],
            revokedSerials: revokedSerials,
            excludingAppID: appID,
            includeSeal: true
        ).filter { alreadyRecovered.contains($0.id) == false }
    }

    /// 撤销已经发生、而恢复没能执行 —— 必须**如实告知**。
    ///
    /// 背景：`certificateRotationState` 是**本次调用的局部量**（撤销记录不跨调用），
    /// 而两处恢复调用点都在**成功路径**上 ⇒ 一旦后面失败，受影响应用的恢复就
    /// **永久丢失**：用户只看到「安装失败」，不知道别的 App 已经被撤销的证书废掉、
    /// 已经打不开了（2026-09-24 构建 33 第一轮真机：`17:04:28` 撤销 → `17:04:32` 外层失败，
    /// 日志里对「那几个受影响的 App 怎么办」一个字都没有）。
    ///
    /// 这里**不自动补跑恢复**：失败很可能意味着通道不可用，此刻去重签只会再失败一次，
    /// 还会把真正的原因埋掉。只做两件事 —— 留痕（`SEAL-CERT-240`）＋ 把后果写进
    /// 用户看得到的 `reason`。
    ///
    /// **保留原 `code`**：`InstallFailureActionPolicy` 按 code 决定按钮动作，
    /// 换码会把「重试」换成别的动作，而「重试」正是这里该给的下一步。
    /// 也**不用** `recovery: "知道了"` —— 那条约定是给「本轮什么都没改」的失败用的，
    /// 而这里**确实改了**（撤销了证书）。
    private func failureWithRotationConsequence(
        _ failure: ImportFailure,
        revokedSerials: [String],
        appID: UUID,
        alreadyRecovered: Set<UUID>
    ) async -> ImportFailure {
        let pending = await pendingRotationRecovery(
            revokedSerials: revokedSerials,
            appID: appID,
            alreadyRecovered: alreadyRecovered
        )
        guard pending.isEmpty == false else { return failure }
        let names = pending.prefix(4).map(\.name).joined(separator: "、")
        let overflow = pending.count > 4 ? " 等 \(pending.count) 个" : ""
        try? await logStore?.append(
            category: .renewal,
            level: .error,
            message: "证书轮换事务：本轮已撤销 \(revokedSerials.count) 张旧证书，但后续失败（\(failure.code)）⇒ \(pending.count) 个受影响应用未自动恢复：\(names)\(overflow)",
            code: "SEAL-CERT-240"
        )
        return ImportFailure(
            title: failure.title,
            reason: failure.reason + "\n\n另需注意：本轮已撤销 \(revokedSerials.count) 张旧证书，\(pending.count) 个受影响的已安装应用（\(names)\(overflow)）未能自动恢复，它们可能已无法打开，请把这些应用重新签名安装一次。",
            recovery: failure.recovery,
            code: failure.code
        )
    }

    /// 已安装应用保留核验过的身份，新产物在安装核验后统一提交。
    private func applySigningResult(
        _ result: PortalSigningResult,
        signedPath: String,
        accountID: UUID?,
        universalTargets: Set<String> = [],
        signingTime: Date = Date(),
        entitlementValidationStatus: String = "已按 embedded.mobileprovision 校验",
        to app: inout AppRecord
    ) {
        let mainBinding = result.profileBindings[result.mappedMainBundleID]
        app.signedIPARelativePath = signedPath
        let newSigningTargets = result.profileBindings
            .map { bundleIdentifier, binding in
                SigningTargetRecord(
                    binding: binding,
                    signedBundleIdentifier: bundleIdentifier,
                    provisionsAllDevices: universalTargets.contains(bundleIdentifier) ? true : nil,
                    applicationIdentifier: result.applicationIdentifiers[bundleIdentifier],
                    signedPermissions: result.signedSnapshots[bundleIdentifier]
                )
            }
            .sorted { $0.bundleIdentifier < $1.bundleIdentifier }

        var signedExtensions = app.extensions.filter {
            !result.droppedExtensionBundleIdentifiers.contains($0.originalBundleIdentifier)
        }
        var extensionSnapshots: [PendingSignedSnapshot.PendingExtensionSnapshot] = []
        for index in signedExtensions.indices {
            let mapped = result.mappedBundleIdentifiers[
                signedExtensions[index].originalBundleIdentifier
            ]
            signedExtensions[index].mappedBundleIdentifier = mapped
            if let mapped, let binding = result.profileBindings[mapped] {
                extensionSnapshots.append(
                    PendingSignedSnapshot.PendingExtensionSnapshot(
                        bundleIdentifier: mapped,
                        provisioningProfileUUID: binding.profileUUID,
                        provisioningProfileName: binding.profileName,
                        provisioningProfileExpirationDate: binding.expirationDate,
                        certificateSerialNumber: result.certificateSerialNumber
                    )
                )
            }
        }
        let identity = PendingSignedSnapshot.SigningIdentity(
            bundleIdentifier: result.mappedMainBundleID,
            accountID: accountID,
            teamID: result.teamID,
            deviceIdentifier: result.deviceIdentifier.isEmpty ? nil : result.deviceIdentifier,
            signedAt: signingTime,
            entitlementValidationStatus: entitlementValidationStatus,
            capabilityValidationStatus: accountID == nil
                ? AppRecord.importedCertificateValidationStatus : "已按 Apple App ID 与描述文件校验",
            extensionProfileStrategy: result.extensionProfileStrategy,
            extensions: signedExtensions,
            removedExtensionBundleIdentifiers: result.droppedExtensionBundleIdentifiers
        )
        if !app.belongsInInstalledList { identity.apply(to: &app) }
        app.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: result.effectiveExpirationDate,
            provisioningProfileUUID: mainBinding?.profileUUID,
            provisioningProfileName: mainBinding?.profileName,
            provisioningProfileCreationDate: mainBinding?.creationDate,
            provisioningProfileExpirationDate: mainBinding?.expirationDate,
            certificateSerialNumber: result.certificateSerialNumber,
            signingTargets: newSigningTargets,
            extensionSnapshots: extensionSnapshots,
            appliedMemoryLimitMode: MemoryLimitPreference.appliedMode(
                for: result.memoryLimitOverride
            ),
            identity: identity
        )
    }

    private func installCachedSignedIPAIfPossible(
        app: AppRecord,
        account: AppleAccountRecord,
        targetBundleIdentifier: String,
        certificateSerialNumber: String?,
        deviceIdentifier: String,
        connectForInstallation: (@Sendable () async throws -> OperationNetworkRoute?)?,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        broadcastsInstallStage: Bool = false
    ) async throws -> AppRecord? {
        let candidate = SignedArtifactSnapshot.installationValidationRecord(from: app)
        guard !candidate.signingTargets.isEmpty, candidate.signingTargets.allSatisfy({ target in
            guard let actual = target.signedPermissions, !actual.isEmpty else { return false }
            return SigningCompatibility.invalidKeys(actual, profile: target.entitlements).isEmpty
        }) else { return nil }
        guard let signedPath = app.signedIPARelativePath,
              let expectedSHA256 = app.signedIPASHA256,
              let mappedBundleIdentifier = candidate.mappedBundleIdentifier,
              mappedBundleIdentifier.caseInsensitiveCompare(targetBundleIdentifier) == .orderedSame,
              candidate.accountID == account.id,
              candidate.signingTeamID?.caseInsensitiveCompare(account.teamID) == .orderedSame,
              let storedSerial = candidate.certificateSerialNumber,
              let certificateSerialNumber,
              // 序列号跨来源比对必须归一化（去前导零）：直接字符串比对会把同一张证书
              // 判成「已被轮换」，于是缓存永远命中不了、每次都白重签一遍。
              SigningCertificateSelectionPolicy.normalizedSerialNumber(storedSerial)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(certificateSerialNumber),
              candidate.signedDeviceIdentifier?.caseInsensitiveCompare(deviceIdentifier) == .orderedSame,
              let pendingExpiration = candidate.expiryDate ?? candidate.provisioningProfileExpirationDate,
              pendingExpiration > Date(),
              app.signedArtifactStatus != .installed,
              app.pendingSignedSnapshot != nil || app.state != .installed else {
            return nil
        }

        // 缓存复用路径此前**完全不查 target 明细**：主 profile 有效、扩展 profile 已过期的包
        // 会被直接复用并装到设备上。这里补上与其他两条入口相同的校验；
        // 不通过就返回 nil，让调用方回落到重新签名（而不是把坏包装到设备上）。
        if case .rejected = PreInstallValidation.validate(
            app: candidate,
            bundleIdentifier: mappedBundleIdentifier,
            deviceIdentifier: deviceIdentifier,
            accountTeamID: account.teamID,
            certificateSerialNumber: certificateSerialNumber
        ) {
            return nil
        }

        let cachedData: Data
        do {
            let cachedURL = try await fileStore.fileURL(relativePath: signedPath)
            // ── size+mtime 快检（性能优化 2026-10-04）──
            // 文件未被改动时跳过 1.5GB 全量 SHA256（约 1.5–3 秒）。
            var skipHash = false
            if let expectedSize = app.signedIPAFileSize,
               let expectedDate = app.signedIPAModificationDate,
               let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
               let actualSize = (attrs[.size] as? NSNumber)?.int64Value,
               let actualDate = attrs[.modificationDate] as? Date {
                skipHash = (actualSize == expectedSize) && (actualDate == expectedDate)
            }
            // 性能：读一次、内存哈希（2026-10-04），省一次大包全文件磁盘读。
            cachedData = try await fileStore.read(relativePath: signedPath)
            if !skipHash {
                let actualSHA256 = SHA256.hash(data: cachedData).map { String(format: "%02x", $0) }.joined()
                guard actualSHA256.caseInsensitiveCompare(expectedSHA256) == .orderedSame else { return nil }
            }
        } catch {
            return nil
        }
        var app = app
        if let connectForInstallation {
            await progress(.init(stage: .waitingForChannel, app: app, detail: SigningStageUpdate.preparingInstallation))
            if let route = try await connectForInstallation() { app.pendingSignedSnapshot?.networkRoute = route }
        }
        return try await installSignedIPA(
            app: app,
            signedPath: signedPath,
            bundleIdentifier: mappedBundleIdentifier,
            expirationDate: pendingExpiration,
            progress: progress,
            onInstallProgress: onInstallProgress,
            broadcastsInstallStage: broadcastsInstallStage,
            preloadedData: cachedData
        )
    }

    private static func mayHavePendingNativeInstall(_ app: AppRecord) -> Bool {
        guard !app.isSeal else { return false }
        if app.signedArtifactUsesImportedCertificate {
            return SignedArtifactSnapshot.pendingPairedCertificateInstall(app)
        }
        if app.pendingSignedSnapshot?.installAttemptID != nil { return true }
        guard app.signedArtifactStatus == .installFailed, let code = app.lastInstallFailureCode else {
            return false
        }
        // Older builds sometimes overwrote the app's transaction reference.
        return ["SEAL-INSTALL-702p", "SEAL-INSTALL-702t", "SEAL-INSTALL-707b"].contains(code)
    }

    func resumePendingNativeInstall(appID: UUID) async throws -> AppRecord? {
        guard let app = try await appStore.fetchAll().first(where: { $0.id == appID }),
              Self.mayHavePendingNativeInstall(app) else { return nil }
        let recovered = try await recoverUnsubmittedInstall(app)
        guard Self.mayHavePendingNativeInstall(recovered) else { return nil }
        return try await checkExistingNativeInstall(recovered, automatic: true)
    }

    /// A prepared journal entry has not authorized a system installation yet.
    private func recoverUnsubmittedInstall(_ app: AppRecord) async throws -> AppRecord {
        guard let attemptID = app.pendingSignedSnapshot?.installAttemptID,
              let installRecoveryJournal,
              let pending = try await installRecoveryJournal.entries().first(where: {
                  $0.attemptID == attemptID && $0.appRecordID == app.id && $0.phase == .prepared
              }) else { return app }
        let unresolved = MinimuxerInstallChannel.installReplyUnavailableFailure
        guard try await installRecoveryJournal.cancelPrepared(pending) else { throw unresolved }
        var available = app
        available.pendingSignedSnapshot?.installAttemptID = nil
        available.pendingSignedSnapshot?.wasInstalledBeforeAttempt = false
        available.state = SignedArtifactSnapshot.unconfirmedState(for: app, wasInstalled: pending.wasInstalledBeforeAttempt)
        available.signedArtifactStatus = .available
        available.lastInstallFailureCode = nil
        available.lastInstallFailureReason = nil
        guard try await appStore.saveReconciled(available, ifCurrent: app) else { throw unresolved }
        try await installRecoveryJournal.remove(attemptID: attemptID)
        return available
    }

    private func startNativeRecoveryChannel(_ entry: InstallRecoveryJournalEntry) async throws -> String {
        if entry.pendingSnapshot?.pairedCertificateInstall == true {
            guard let link = await installChannel.verifiedConnectionSnapshot(), !link.needsRecheck,
                  await installChannel.isReady(),
                  let device = await installChannel.verifiedDeviceIdentifier(),
                  PairingDeviceIdentity.matches(link.deviceIdentifier, device) else {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            return device
        }
        if entry.pendingSnapshot?.networkRoute == .cellular, !(await DeviceTunnelLink.hasUsableWiFi()) {
            return try await installChannel.startForCellularInstallation(briefly: false)
        }
        return try await installChannel.start()
    }

    /// A deleted draft cannot drive its own recovery. Before letting its replacement
    /// submit, apply the same device checks used when retrying a pending install.
    private func recoverPriorInstallationIfNeeded(for appID: UUID, bundleID: String) async throws {
        guard let installRecoveryJournal else { return }
        let blockers = try await installRecoveryJournal.entries().filter {
            $0.phase == .awaitingDeviceConfirmation && $0.appRecordID != appID
                && $0.bundleIdentifier.caseInsensitiveCompare(bundleID) == .orderedSame
        }
        guard !blockers.isEmpty else { return }
        let pending = MinimuxerInstallChannel.installReplyUnavailableFailure
        NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)

        let recordIDs = Set(try await appStore.fetchAll().map(\.id))
        let now = Date()
        guard blockers.allSatisfy({
            !recordIDs.contains($0.appRecordID)
                && now.timeIntervalSince($0.verificationRequestedAt ?? $0.startedAt)
                    >= InstallRecoveryJournalEntry.confirmationGrace
        }), !MinimuxerInstallChannel.nativeInstallCommandIsActive(),
            let sealID = Bundle.main.bundleIdentifier,
            await installChannel.installedAppPresence(bundleID: sealID) == .installed else { throw pending }

        let presence = await installChannel.installedAppPresence(bundleID: bundleID)
        let installedMarker: String? = if presence == .installed {
            await InstalledAppScanner().installedArtifactMarker(for: bundleID)
        } else {
            nil
        }
        for entry in blockers {
            try Task.checkCancellation()
            let canRuleOutOldInstall = presence == .notInstalled
                || (installedMarker != nil && entry.artifactMarker != nil && installedMarker != entry.artifactMarker)
            guard canRuleOutOldInstall,
                  !MinimuxerInstallChannel.nativeInstallCommandIsActive(),
                  await !SealLocalOTAInstaller.shared.isSupplyingInstallation(for: bundleID),
                  entry.artifactMarker.map({ !SealInstalledAppMarker.isArtifactDeclared($0) }) ?? true,
                  try await installRecoveryJournal.removeUnconfirmedOrphan(entry) else { throw pending }
            try? await PendingBatchResultStore.shared.settleInstallation(
                appID: entry.appRecordID, attemptID: entry.attemptID, to: .failed
            )
            try? await refreshQueueStore?.settleInstallation(
                appID: entry.appRecordID, attemptID: entry.attemptID, state: .failed
            )
            try? await logStore?.append(category: .installation,
                message: "已核验设备未安装上一次的签名包，结束已删除记录的安装事务：\(bundleID)")
        }
    }

    /// A tap while an earlier install is unresolved checks that transaction first.
    /// A fresh submission is possible after the device confirms absence or a different artifact.
    private func checkExistingNativeInstall(
        _ app: AppRecord,
        automatic: Bool = false,
        mayResubmit: Bool = true,
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void = { _ in }
    ) async throws -> AppRecord? {
        let pending = MinimuxerInstallChannel.installReplyUnavailableFailure
        guard let installRecoveryJournal else {
            if app.pendingSignedSnapshot?.installAttemptID != nil { throw pending }
            return nil
        }
        let entries = try await installRecoveryJournal.entries().filter {
            $0.appRecordID == app.id && $0.phase == .awaitingDeviceConfirmation
        }
        let entry: InstallRecoveryJournalEntry
        if entries.isEmpty {
            guard let snapshot = app.pendingSignedSnapshot, let attemptID = snapshot.installAttemptID else { return nil }
            let candidate = SignedArtifactSnapshot.installationValidationRecord(from: app)
            guard let path = app.signedIPARelativePath,
                  let url = try? await fileStore.fileURL(relativePath: path),
                  let info = SignedArtifactBundleIDReader.mainInfoDictionary(at: url),
                  let marker = SealInstalledAppMarker.artifactIdentifier(in: info),
                  let bundleID = info["CFBundleIdentifier"] as? String,
                  bundleID == candidate.mappedBundleIdentifier,
                  let expirationDate = candidate.effectiveSigningExpirationDate else { throw pending }
            entry = InstallRecoveryJournalEntry(
                attemptID: attemptID, appRecordID: app.id, replacesInstalledRecordID: app.replacesInstalledAppID,
                bundleIdentifier: bundleID, relatedBundleIdentifiers: candidate.signingTargets.map(\.bundleIdentifier),
                expectedVersion: info["CFBundleShortVersionString"] as? String ?? app.version,
                expectedBuildNumber: info["CFBundleVersion"] as? String ?? app.buildNumber,
                teamIdentifier: candidate.signingTeamID,
                markerVersion: SealInstalledAppMarker.markerVersion(in: info, for: bundleID),
                artifactMarker: marker, canConfirmVersionFromInventory: false, canReconcileFromInventory: true,
                pendingSnapshot: snapshot, expiryDate: expirationDate,
                wasInstalledBeforeAttempt: snapshot.wasInstalledBeforeAttempt, startedAt: Date()
            )
            guard try await installRecoveryJournal.restoreMissingAttempt(entry) else { throw pending }
        } else if let attemptID = app.pendingSignedSnapshot?.installAttemptID,
           let current = entries.first(where: { $0.attemptID == attemptID }) {
            entry = current
        } else {
            guard let path = app.signedIPARelativePath,
                  let url = try? await fileStore.fileURL(relativePath: path),
                  let info = SignedArtifactBundleIDReader.mainInfoDictionary(at: url),
                  let marker = SealInstalledAppMarker.artifactIdentifier(in: info),
                  let recovered = entries.last(where: { $0.artifactMarker == marker }),
                  let snapshot = recovered.pendingSnapshot else { throw pending }
            var restored = app
            restored.pendingSignedSnapshot = snapshot
            restored.pendingSignedSnapshot?.installAttemptID = recovered.attemptID
            restored.signedArtifactStatus = .awaitingVerification
            guard try await appStore.saveReconciled(restored, ifCurrent: app) else { throw pending }
            entry = recovered
        }
        let attemptID = entry.attemptID
        if let marker = entry.artifactMarker,
           await installArtifactIsPresent(marker, bundleID: entry.bundleIdentifier) {
            // Self OTA is settled by AppRecordRecovery against the newly running binary.
            guard entry.selfOTASubmitter == nil else { throw pending }
            await settleLateInstall(
                appID: app.id, attemptID: attemptID,
                bundleIdentifier: entry.bundleIdentifier,
                installedBundleIdentifiers: entry.relatedBundleIdentifiers,
                expirationDate: entry.expiryDate,
                installedAppMarkerVersion: entry.markerVersion,
                artifactMarker: marker, expectedProfileUUID: nil,
                isOverwrite: entry.wasInstalledBeforeAttempt,
                result: .success(()), requiresArtifactProof: true, submissionIndex: entry.attemptIndex
            )
            if let latest = try await appStore.fetchAll().first(where: { $0.id == app.id }),
               latest.signedArtifactStatus == .installed,
               latest.pendingSignedSnapshot?.installAttemptID == nil {
                return latest
            }
            throw pending
        }
        // Leave a late system result time to appear even after our own call returns.
        guard !automatic || entry.allowsAutomaticRetry else { throw pending }
        guard Date().timeIntervalSince(entry.verificationRequestedAt ?? entry.startedAt)
                >= InstallRecoveryJournalEntry.confirmationGrace,
              !MinimuxerInstallChannel.nativeInstallCommandIsActive() else { throw pending }
        guard let sealID = Bundle.main.bundleIdentifier,
              let device = try? await startNativeRecoveryChannel(entry),
              SignedArtifactSnapshot.installationValidationRecord(from: app).signedDeviceIdentifier
                  .map({ $0.caseInsensitiveCompare(device) == .orderedSame }) ?? true,
              await installChannel.installedAppPresence(bundleID: sealID) == .installed else {
            throw pending
        }
        let presence = await installChannel.installedAppPresence(bundleID: entry.bundleIdentifier)
        if presence != .notInstalled {
            guard presence == .installed, let marker = entry.artifactMarker,
                  let installedMarker = await InstalledAppScanner().installedArtifactMarker(for: entry.bundleIdentifier),
                  installedMarker != marker else { throw pending }
        }
        guard !MinimuxerInstallChannel.nativeInstallCommandIsActive(),
              entry.artifactMarker.map({ !SealInstalledAppMarker.isArtifactDeclared($0) }) ?? true,
              let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.pendingSignedSnapshot?.installAttemptID == attemptID else { throw pending }
        if mayResubmit, entry.canResubmitAutomatically, !app.signedArtifactUsesImportedCertificate {
            try Task.checkCancellation()
            return try await installSignedArtifact(
                appID: app.id, resumingAttempt: entry,
                onInstallProgress: onInstallProgress, progress: progress
            )
        }
        // Proven absent or replaced. Retire this attempt before signing a fresh renewal.
        var available = current
        available.pendingSignedSnapshot?.installAttemptID = nil
        available.signedArtifactStatus = .available
        available.lastInstallFailureCode = nil
        available.lastInstallFailureReason = nil
        guard try await appStore.saveReconciled(available, ifCurrent: current) else { throw pending }
        try await PendingBatchResultStore.shared.settleInstallation(
            appID: app.id, attemptID: attemptID, to: .failed
        )
        try await refreshQueueStore?.settleInstallation(
            appID: app.id, attemptID: attemptID, state: .failed
        )
        try await installRecoveryJournal.remove(attemptID: attemptID)
        return nil
    }

    private func checkInstallStorage(_ archive: Archive, packageBytes: UInt64) async throws {
        let expanded = archive.reduce(UInt64(0)) { SealStorageBudget.adding($0, $1.uncompressedSize) }
        let required = SealStorageBudget.required(expanded: expanded, package: packageBytes)
        let free = SealStorageBudget.available(at: FileManager.default.temporaryDirectory)
        try? await logStore?.append(category: .installation,
            level: SealStorageBudget.permits(available: free, required: required) ? .info : .warning,
            message: "安装前：" + SealStorageBudget.snapshot(available: free, required: required))
        try SealStorageBudget.check(available: free, required: required, code: "SEAL-INSTALL-702s")
    }

    private func installSignedIPA(
        app: AppRecord,
        signedPath: String,
        bundleIdentifier: String,
        expirationDate: Date,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        onInstallProgress: @escaping @Sendable (Double) async -> Void = { _ in },
        broadcastsInstallStage: Bool = false,
        // 性能：预载入的 Data（2026-10-04）。缓存路径已读文件做 SHA256，
        // 传进来省一次全量磁盘读。不传则内部读取（签名新包路径）。
        preloadedData: Data? = nil,
        resumingAttempt: InstallRecoveryJournalEntry? = nil
    ) async throws -> AppRecord {
        let signedData: Data
        if let preloadedData {
            signedData = preloadedData
        } else {
            signedData = try await fileStore.read(relativePath: signedPath)
        }
        var updated = app
        // 大文件应用/游戏真机「签到后面 Seal 直接闪退」多为 iOS jetsam 杀进程，
        // 而进程被杀后日志不会留任何结论。这里在内存峰值最大的安装入口留一条
        // 资源快照：包多大、系统还允许本进程用多少，下一次崩溃后可直接判定。
        let availableMB = Int(os_proc_available_memory()) / 1_048_576
        let packageMB = signedData.count / 1_048_576
        try? await logStore?.append(
            category: .installation,
            level: packageMB >= 1024 ? .warning : .info,
            message: "安装前资源快照：签名包 \(packageMB) MB，本进程可用内存约 \(availableMB) MB"
                + (packageMB >= 1024 ? "（超过 1 GB，iOS 可能在传输阶段因内存不足终止 Seal）" : "")
        )
        // 安装期间申请后台保活，防止锁屏/切后台时 iOS 挂起网络连接
        let bgTask = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "Seal IPA Install")
        }
        defer {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(bgTask)
            }
        }

        // 所有安装路径（缓存复用/新签/续签）的唯一漏斗：安装前确保设备通道就绪。
        // 签名或缓存包校验结束后已连接设备，这里处理传输前连接丢失的情况，避免
        // isReady() 为假直接抛 channelNotReady。
        if try await !installChannel.isReady() {
            if app.signedArtifactUsesImportedCertificate {
                throw MinimuxerInstallChannel.readinessFailure(for: nil)
            }
            if let resumingAttempt {
                _ = try await startNativeRecoveryChannel(resumingAttempt)
            } else {
                _ = try? await installChannel.start()
            }
        }

        // 性能：Archive 只打开一次（2026-10-04）。bundleIdentifier + validate +
        // mainInfoDictionary + embeddedProfiles 原先各 parse 一遍中央目录。
        guard let sharedArchive = try? Archive(data: signedData, accessMode: .read) else {
            throw ImportFailure(
                title: "安装前验证失败",
                reason: "签名后 IPA 不是有效的 ZIP 压缩包，无法解析。",
                recovery: "重新签名后再安装",
                code: "SEAL-INSTALL-721"
            )
        }

        try await checkInstallStorage(sharedArchive, packageBytes: UInt64(signedData.count))
        // 对齐官方 idevice：安装/校验以「成品包内 Info.plist 的真实 Bundle ID」为准，
        // 外部计算值仅在包内回读失败时回退，消除暂存路径 / ClientOptions / 包内 ID 不一致。
        let mainInfoDictionary = SignedArtifactBundleIDReader.mainInfoDictionary(in: sharedArchive)
        let packageBundleIdentifier = mainInfoDictionary?["CFBundleIdentifier"] as? String
        let effectiveBundleID = packageBundleIdentifier.flatMap { $0.isEmpty ? nil : $0 }
            ?? bundleIdentifier
        if Bundle.main.bundleIdentifier?.caseInsensitiveCompare(effectiveBundleID) == .orderedSame {
            try SealReplacementVersion.validate(mainInfoDictionary?["CFBundleShortVersionString"] as? String,
                                                installedRenewal: app.belongsInInstalledList)
        }
        let installedAppMarkerVersion = mainInfoDictionary.flatMap {
            SealInstalledAppMarker.markerVersion(in: $0, for: effectiveBundleID)
        }
        let artifactMarker = mainInfoDictionary.flatMap { SealInstalledAppMarker.artifactIdentifier(in: $0) }
        let knownOverwrite = app.belongsInInstalledList || app.replacesInstalledAppID != nil
        let priorPresence = knownOverwrite
            ? ProfileReclaimPolicy.InstallProbe.installed
            : await installChannel.installedAppPresence(bundleID: effectiveBundleID)
        let isOverwrite = priorPresence != .notInstalled
        var expectedProfileUUID = app.pendingSignedSnapshot?.provisioningProfileUUID
        if isOverwrite, artifactMarker == nil {
            // A reused profile cannot distinguish an old package from a replacement.
            let previousProfile = await InstalledAppScanner().signingIdentity(for: effectiveBundleID)?.mainTarget
            if previousProfile?.isComplete != true
                || previousProfile?.profileUUID.caseInsensitiveCompare(expectedProfileUUID ?? "") == .orderedSame {
                expectedProfileUUID = nil
            }
        }
        let verifiedProfileUUID = expectedProfileUUID
        // 非标准包上回读值可能与外部计算值不同：以装到设备上的真实 ID 为准回写记录，
        // 否则后续续签用旧计算值做 lookup 会找不到应用，陷入重复签名。
        if effectiveBundleID != bundleIdentifier {
            if updated.pendingSignedSnapshot?.identity != nil {
                updated.pendingSignedSnapshot?.identity?.bundleIdentifier = effectiveBundleID
            } else {
                updated.mappedBundleIdentifier = effectiveBundleID
            }
        }

        // 安装前结构验证：确保签名后 IPA 包含 Payload/*.app、Info.plist、
        // embedded.mobileprovision、主可执行文件，避免把损坏包传到设备端
        // （设备端 installd 对结构损坏的包可能误报 MissingPackagePath 或模糊错误）。
        let signedCandidate = SignedArtifactSnapshot.installationValidationRecord(from: updated)
        let validation = SignedArtifactValidator.validate(
            archive: sharedArchive,
            expectedBundleID: effectiveBundleID,
            expectedTargetBundleIDs: signedCandidate.signingTargets.map(\.bundleIdentifier)
        )
        guard validation.isValid else {
            let reason = validation.failureReason ?? "签名后 IPA 结构验证未通过"
            let code = validation.failureCode ?? "SEAL-INSTALL-720"
            updated.state = app.state == .installed ? .installed : .signed
            updated.signedArtifactStatus = .installFailed
            updated.lastInstallFailureCode = code
            updated.lastInstallFailureReason = reason
            try await persistAppState(updated)
            throw ImportFailure(
                title: "安装前验证失败",
                reason: reason,
                recovery: "重新签名后再安装",
                code: code
            )
        }

        // Recheck the exact archive sent to installation_proxy. Never resurrect a missing
        // signed inventory from pending metadata or the unsigned input IPA.
        let installedPluginPaths: [String]
        if let expected = updated.pendingSignedSnapshot?.installedPluginPaths {
            installedPluginPaths = try IPAPluginEdit.validateSignedArtifact(
                expectedPluginPaths: expected,
                signedArchive: sharedArchive
            )
        } else if let sourceURL = try? await fileStore.fileURL(relativePath: updated.ipaRelativePath) {
            installedPluginPaths = try IPAPluginEdit.validateSignedArtifact(
                sourceIPA: sourceURL,
                signedArchive: sharedArchive
            )
        } else {
            installedPluginPaths = try IPAPluginEdit.validateSignedArtifact(signedArchive: sharedArchive)
        }
        updated.pendingSignedSnapshot?.installedPluginPaths = installedPluginPaths
        try? await logStore?.append(
            category: .installation,
            level: .info,
            message: installedPluginPaths.isEmpty
                ? "安装前插件核验通过：无可加载插件"
                : "安装前插件核验通过：\(installedPluginPaths.joined(separator: "、"))"
        )

        // 安装统一走本地通道（LocalDevVPN + Minimuxer + installation_proxy）。
        // OTA（itms-services）路线已按决策下线：安装一律经设备安装服务完成。
        if app.isSeal {
            guard let selfInfo = SignedArtifactBundleIDReader.mainInfoDictionary(in: signedData),
                  selfInfo["UIFileSharingEnabled"] as? Bool == true,
                  selfInfo["LSSupportsOpeningDocumentsInPlace"] as? Bool == true else {
                throw ImportFailure(
                    title: "Seal 文件共享配置缺失",
                    reason: "签名后的 Seal 包没有保留 Documents 文件共享配置，继续安装会让 Files 中的 Seal 日志目录消失。",
                    recovery: "重新获取完整 Seal IPA 后再续签",
                    code: "SEAL-INSTALL-735"
                )
            }
            // 自替换走持久事务：本进程只 prepare + 提交一次安装，是否落盘成功
            // 由安装后启动的新进程读取真实签名身份对账确认，当前进程绝不自判成功。
            guard let selfReplacement, let accountID = signedCandidate.accountID else {
                throw ImportFailure(
                    title: "Seal 自更新事务未就绪",
                    reason: "Seal 自更新需要的内部状态或账号记录缺失，已停止安装并保留当前 Seal。",
                    recovery: "重新启动 Seal 后再续签",
                    code: "SEAL-INSTALL-737"
                )
            }
            do {
                // 性能：signedData 已在内存（上面刚读过做验证），直接传给 prepare 复用，
                // 避免 prepare 再读一次 30MB 文件（双份内存）。
                let transaction = try await selfReplacement.prepare(
                    app: updated,
                    accountID: accountID,
                    signedIPARelativePath: signedPath,
                    preloadedData: signedData
                )
                // prepare 与 submitPrepared 之间隔着 updateState/progress，
                // 若抛错 submitPrepared 走不到，30MB 缓存会泄漏。这里兜底删掉。
                defer {
                    Task { await selfReplacement.dropPreparedData(transactionID: transaction.id) }
                }
                try await updateState(appID: app.id, stage: .pushing)
                await progress(SigningStageUpdate(stage: .pushing, app: app))
                try await selfReplacement.submitPrepared(
                    transactionID: transaction.id,
                    progress: bridgedInstallProgress(
                        app: app,
                        broadcastsInstallStage: broadcastsInstallStage,
                        progress: progress,
                        onInstallProgress: onInstallProgress
                    )
                )
                updated.signedArtifactStatus = .awaitingVerification
                try await appStore.save(updated)
                return updated
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as ImportFailure {
                throw failure
            } catch let failure as SelfReplacementFailure {
                // SEAL-SELF-105 的 detail 进日志，用户文案保持干净
                if case .runningIdentityUnknown(let readErrors) = failure {
                    try? await logStore?.append(
                        category: .installation,
                        level: .error,
                        message: "SEAL-SELF-105 底层诊断：\(readErrors.isEmpty ? "主程序或网络扩展的签名身份读取不完整" : readErrors.joined(separator: " | "))",
                        code: "SEAL-SELF-105"
                    )
                }
                throw Self.selfReplacementFailure(failure)
            } catch {
                // ⚠️ 用户文案不再带 `[域 码]`（2026-10-04 MJ 要求去术语）；
                // 诊断改走日志（下行 logStore.append），R92⑧ 已同步更新。
                try? await logStore?.append(
                    category: .installation,
                    level: .error,
                    message: "SEAL-SELF-109 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-SELF-109"
                )
                throw Self.failure(
                    reason: "Seal 更新失败了，请重试。",
                    recovery: "知道了",
                    code: "SEAL-SELF-109"
                )
            }
        }

        try await recoverPriorInstallationIfNeeded(for: app.id, bundleID: effectiveBundleID)

        if let resumingAttempt {
            guard artifactMarker == resumingAttempt.artifactMarker,
                  !MinimuxerInstallChannel.nativeInstallCommandIsActive(),
                  let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
                  current.pendingSignedSnapshot?.installAttemptID == resumingAttempt.attemptID else {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            if let marker = resumingAttempt.artifactMarker,
               await installArtifactIsPresent(marker, bundleID: effectiveBundleID) {
                await settleLateInstall(
                    appID: app.id, attemptID: resumingAttempt.attemptID,
                    bundleIdentifier: effectiveBundleID,
                    installedBundleIdentifiers: resumingAttempt.relatedBundleIdentifiers,
                    expirationDate: resumingAttempt.expiryDate,
                    installedAppMarkerVersion: resumingAttempt.markerVersion,
                    artifactMarker: marker, expectedProfileUUID: nil,
                    isOverwrite: resumingAttempt.wasInstalledBeforeAttempt,
                    result: .success(()), requiresArtifactProof: true,
                    submissionIndex: resumingAttempt.attemptIndex
                )
                guard let confirmed = try await appStore.fetchAll().first(where: { $0.id == app.id }),
                      confirmed.signedArtifactStatus == .installed,
                      confirmed.pendingSignedSnapshot?.installAttemptID == nil else {
                    throw MinimuxerInstallChannel.installReplyUnavailableFailure
                }
                return confirmed
            }
        }
        let installAttemptID = resumingAttempt?.attemptID ?? UUID()
        let submissionIndex = resumingAttempt.map { $0.attemptIndex + 1 } ?? 0
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &updated)
        updated.pendingSignedSnapshot?.installedPluginPaths = installedPluginPaths
        updated.pendingSignedSnapshot?.installAttemptID = installAttemptID
        if signedCandidate.usesImportedSigningCertificate {
            updated.pendingSignedSnapshot?.pairedCertificateInstall = true
        }
        updated.pendingSignedSnapshot?.wasInstalledBeforeAttempt = priorPresence == .installed
        let installedBundleIdentifiers = [effectiveBundleID]
            + signedCandidate.extensions.compactMap(\.mappedBundleIdentifier)

        if let installRecoveryJournal {
            let wasInstalledBeforeAttempt = updated.pendingSignedSnapshot?.wasInstalledBeforeAttempt == true
            let recordsBeforeAttempt = (try? await appStore.fetchAll()) ?? []
            let baselineRecord = updated.replacesInstalledAppID.flatMap { replacedID in
                recordsBeforeAttempt.first(where: { $0.id == replacedID })
            } ?? app
            let canConfirmVersion = priorPresence == .notInstalled
                || (knownOverwrite && (baselineRecord.version != updated.version
                    || baselineRecord.buildNumber != updated.buildNumber))
            let entry = InstallRecoveryJournalEntry(
                attemptID: installAttemptID,
                appRecordID: updated.id,
                replacesInstalledRecordID: updated.replacesInstalledAppID,
                bundleIdentifier: effectiveBundleID,
                relatedBundleIdentifiers: installedBundleIdentifiers,
                expectedVersion: updated.version,
                expectedBuildNumber: updated.buildNumber,
                teamIdentifier: signedCandidate.signingTeamID,
                markerVersion: installedAppMarkerVersion,
                artifactMarker: artifactMarker,
                canConfirmVersionFromInventory: canConfirmVersion,
                canReconcileFromInventory: artifactMarker != nil || canConfirmVersion,
                pendingSnapshot: updated.pendingSignedSnapshot,
                phase: .prepared,
                expiryDate: expirationDate,
                wasInstalledBeforeAttempt: wasInstalledBeforeAttempt,
                submissionIndex: submissionIndex,
                startedAt: Date()
            )
            do {
                if let resumingAttempt {
                    guard try await installRecoveryJournal.beginRetry(entry, after: resumingAttempt) else {
                        throw MinimuxerInstallChannel.installReplyUnavailableFailure
                    }
                } else {
                    try await installRecoveryJournal.begin(entry)
                }
                if resumingAttempt == nil { try await appStore.save(updated) }
            } catch let failure as ImportFailure {
                throw failure
            } catch {
                updated.pendingSignedSnapshot?.installAttemptID = app.pendingSignedSnapshot?.installAttemptID
                updated.pendingSignedSnapshot?.wasInstalledBeforeAttempt =
                    app.pendingSignedSnapshot?.wasInstalledBeforeAttempt ?? false
                try? await appStore.save(updated)
                try? await logStore?.append(
                    category: .installation,
                    level: .error,
                    message: "无法持久化安装事务，已阻止提交设备安装：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-INSTALL-707j",
                    operationResult: .failure
                )
                throw Self.failure(
                    reason: "无法保存安装恢复记录，已停止安装。请检查 Seal 的可用存储空间后重试。",
                    recovery: "检查设备存储空间后重试",
                    code: "SEAL-INSTALL-707j"
                )
            }
        } else if resumingAttempt == nil {
            try await appStore.save(updated)
        }

        var installationVerified = false
        var installationCommandCompleted = false
        var submissionStarted = false
        do {
            if resumingAttempt != nil,
               try await appStore.fetchAll().first(where: { $0.id == app.id })?
                   .pendingSignedSnapshot?.installAttemptID != installAttemptID {
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            }
            try await updateState(appID: app.id, stage: .pushing)
            await progress(SigningStageUpdate(stage: .pushing, app: app))
            try Task.checkCancellation()
            try await installRecoveryJournal?.markSubmitted(attemptID: installAttemptID, submissionIndex: submissionIndex)
            submissionStarted = true
            let uncertainReply: ImportFailure?
            do {
                try await installChannel.install(
                    ipaData: signedData,
                    bundleID: effectiveBundleID,
                    isSelfReplacement: false,
                    onProgress: bridgedInstallProgress(
                        app: app,
                        broadcastsInstallStage: broadcastsInstallStage,
                        progress: progress,
                        onInstallProgress: onInstallProgress
                    ),
                    onLateCompletion: { [weak self] result in
                        await self?.settleLateInstall(
                            appID: app.id,
                            attemptID: installAttemptID,
                            bundleIdentifier: effectiveBundleID,
                            installedBundleIdentifiers: installedBundleIdentifiers,
                            expirationDate: expirationDate,
                            installedAppMarkerVersion: installedAppMarkerVersion,
                            artifactMarker: artifactMarker,
                            expectedProfileUUID: verifiedProfileUUID,
                            isOverwrite: isOverwrite,
                            result: result,
                            submissionIndex: submissionIndex
                        )
                    }
                )
                uncertainReply = nil
            } catch let failure as ImportFailure
                where failure.code == MinimuxerInstallChannel.installReplyUnavailableFailure.code {
                uncertainReply = failure
            }
            // Even after a lost reply, the candidate may already be installed.
            installationCommandCompleted = true

            try await updateState(appID: app.id, stage: .verifying)
            await progress(SigningStageUpdate(stage: .verifying, app: app))
            let verificationStart = ContinuousClock.now
            do {
                try await verifyInstalledArtifact(
                    bundleID: effectiveBundleID, marker: artifactMarker,
                    profileUUID: verifiedProfileUUID, isOverwrite: isOverwrite,
                    replyUnavailable: uncertainReply != nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard let uncertainReply else { throw error }
                try? await logStore?.append(
                    category: .installation,
                    level: .warning,
                    message: "安装回执丢失后的设备核验未完成：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: uncertainReply.code
                )
                throw uncertainReply
            }
            installationVerified = true
            let verificationDuration = verificationStart.duration(to: .now)
            try? await logStore?.append(
                category: .installation,
                message: "安装核验完成，耗时 \(verificationDuration)；旧描述文件留待空闲维护处理。"
            )
            let dismissedRecordRemoved = DismissedInstalledRecordTombstones.remove(installedBundleIdentifiers)
            if dismissedRecordRemoved {
                try? await logStore?.append(
                    category: .installation,
                    level: .info,
                    message: "安装核验成功，已清除同 Bundle ID 的旧列表移除标记。"
                )
            }

            updated.state = .installed
            updated.signedArtifactStatus = .installed
            updated.installedAppMarkerVersion = installedAppMarkerVersion
            updated.lastInstallFailureCode = nil
            updated.lastInstallFailureReason = nil
            updated.hasPendingSelfUpdateSource = false
            if let pending = updated.pendingUpdateSourceFingerprint {
                updated.installedFingerprint = pending
            }
            updated.pendingUpdateSourceFingerprint = nil
            // 安装校验已通过 —— 此刻才允许把「设备上运行的构建」的顶层 profile 身份
            // 推进到刚装上的这一份（R08）。
            SignedArtifactSnapshot.advanceInstalled(
                of: &updated,
                bundleIdentifier: effectiveBundleID,
                expiryDate: expirationDate
            )
            updated.lastInstalledAt = Date()
            // 覆盖更新在设备核验成功后才切换记录；旧记录删除与新记录转正必须同一个
            // AppStore 事务提交，不能留下“旧记录没了、新记录还没落盘”的窗口。
            if let replacedID = updated.replacesInstalledAppID {
                var committed = updated
                committed.replacesInstalledAppID = nil
                try await appStore.commitInstalledReplacement(committed, replacing: replacedID)
                updated = committed
            } else {
                try await appStore.save(updated)
            }
            await InstalledAppRecoveryReceipt.preserveInstalled(updated, fileStore: fileStore)
            do {
                if resumingAttempt != nil {
                    try await PendingBatchResultStore.shared.settleInstallation(
                        appID: app.id, attemptID: installAttemptID, to: .completed
                    )
                    try await refreshQueueStore?.settleInstallation(
                        appID: app.id, attemptID: installAttemptID, state: .completed
                    )
                    NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                }
                try await installRecoveryJournal?.markAppRecordCommitted(attemptID: installAttemptID)
                try await installRecoveryJournal?.remove(attemptID: installAttemptID)
            } catch {
                // Keep the journal. Startup reconciliation will see the already committed row
                // and remove it after comparing the installed identity again.
                try? await logStore?.append(
                    category: .installation,
                    level: .warning,
                    message: "安装和列表记录已提交，但清理安装事务文件失败；下次恢复会复核：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-INSTALL-707j"
                )
            }
            try? await logStore?.append(
                category: .installation,
                level: .info,
                message: "安装核验通过，插件清单已写入应用记录：\(updated.installedPluginPaths?.count ?? 0) 个"
            )
            // 不在安装事务里启动清理：当前操作占用设备租约，清理会等待查询闸门。
            // 下次启动的空闲维护会重新读取最新记录并获取设备维护租约；忙时跳过。
            return updated
        } catch {
            if installationVerified {
                // 设备事实已确认；若本地数据库提交失败，让应用列表按安装清单补账。
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
            }
            // An existing Bundle ID may belong to the previous signing generation.
            // Never convert an installation/verification/persistence failure into success
            // using lookup alone, and never clean profiles on this failure path.
            let installMayStillBeRunning = submissionStarted && (error is CancellationError
                || (error as? ImportFailure).map(MinimuxerInstallChannel.isWaitingForInstallResult) == true
                || installationCommandCompleted
                || installationVerified)
            if installMayStillBeRunning {
                // 超时或取消只结束 Swift 侧等待；底层同步安装仍可能完成。保留 attemptID，
                // 迟到结果会核验设备并结算；期间重复安装由 Minimuxer 的 native command gate 拦住。
                if var current = try? await appStore.fetchAll().first(where: { $0.id == app.id }),
                   current.pendingSignedSnapshot?.installAttemptID == installAttemptID {
                    let beforeVerification = current
                    current.state = SignedArtifactSnapshot.unconfirmedState(
                        for: current, wasInstalled: current.pendingSignedSnapshot?.wasInstalledBeforeAttempt == true
                    )
                    current.signedArtifactStatus = .awaitingVerification
                    if let failure = error as? ImportFailure {
                        current.lastInstallFailureCode = failure.code
                        current.lastInstallFailureReason = failure.reason
                    }
                    _ = try? await appStore.saveReconciled(current, ifCurrent: beforeVerification)
                }
                try? await installRecoveryJournal?.markAwaitingVerification(attemptID: installAttemptID)
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                if error is CancellationError || Task.isCancelled {
                    try? await installRecoveryJournal?.stopAutomaticRecovery(attemptID: installAttemptID)
                    throw CancellationError()
                }
                if !installationVerified, let installRecoveryJournal, resumingAttempt == nil {
                    if let recovered = try await waitForNativeInstallRecovery(
                        appID: app.id, attemptID: installAttemptID, bundleID: effectiveBundleID,
                        artifactMarker: artifactMarker, journal: installRecoveryJournal,
                        onInstallProgress: onInstallProgress, progress: progress
                    ) {
                        return recovered
                    }
                }
                if let failure = error as? ImportFailure,
                   MinimuxerInstallChannel.isWaitingForInstallResult(failure) { throw failure }
                throw MinimuxerInstallChannel.installReplyUnavailableFailure
            } else {
                // 安装已明确失败。保留签名包核验资料供用户重试，清除已结束的尝试编号。
                updated.pendingSignedSnapshot?.installAttemptID = nil
                updated.pendingSignedSnapshot?.wasInstalledBeforeAttempt = false
                if resumingAttempt != nil {
                    let failure = error as? ImportFailure
                    updated.state = SignedArtifactSnapshot.unconfirmedState(for: updated, wasInstalled: priorPresence == .installed)
                    updated.signedArtifactStatus = .installFailed
                    updated.lastInstallFailureCode = failure?.code
                    updated.lastInstallFailureReason = failure?.reason
                }
                do {
                    try await appStore.save(updated)
                    if resumingAttempt != nil {
                        try await PendingBatchResultStore.shared.settleInstallation(
                            appID: app.id, attemptID: installAttemptID, to: .failed
                        )
                        try await refreshQueueStore?.settleInstallation(
                            appID: app.id, attemptID: installAttemptID, state: .failed
                        )
                    }
                    try? await installRecoveryJournal?.remove(attemptID: installAttemptID)
                } catch {
                    // The native install command returned a definitive failure; leave an entry
                    // only if the store could not persist its failure state. Recovery remains
                    // conservative and will not promote a mismatching installed build.
                }
            }
            if error is CancellationError { throw CancellationError() }
            // Preserve the original rejection instead of replacing it with a connection error.
            if let importFailure = error as? ImportFailure {
                let failure: ImportFailure
                if importFailure.code == "SEAL-INSTALL-702i", knownOverwrite,
                   signedCandidate.usesImportedSigningCertificate {
                    failure = ImportFailure(
                        title: "无法覆盖安装",
                        reason: "请保留原应用，选择与原应用签名标识匹配的证书和描述文件。",
                        recovery: "知道了", code: importFailure.code, condition: importFailure.condition,
                        action: importFailure.action, route: importFailure.route,
                        retryDisposition: importFailure.retryDisposition, operation: importFailure.operation,
                        origin: importFailure.origin, diagnosticID: importFailure.diagnosticID
                    )
                } else {
                    failure = importFailure
                }
                throw await installDiagnosticsAppended(failure, signedPath: signedPath)
            }
            let base = ImportFailure(
                title: "安装失败",
                reason: "安装未完成。如桌面已出现云下载图标但点击无法安装，通常是签名或描述文件的问题：先到「我的」→「签名证书」确认证书状态，再重新安装。",
                recovery: "先到「我的」→「签名证书」确认证书状态，再重新安装",
                code: "SEAL-INSTALL-702b"
            )
            throw await installDiagnosticsAppended(base, signedPath: signedPath)
        }
    }

    @MainActor
    static func canContinueCurrentRound() -> Bool {
        UIApplication.shared.applicationState != .background
            || UIApplication.shared.backgroundTimeRemaining > 8
    }

    private func waitForNativeInstallRecovery(
        appID: UUID, attemptID: UUID, bundleID: String, artifactMarker: String?,
        journal: InstallRecoveryJournalStore,
        onInstallProgress: @escaping @Sendable (Double) async -> Void,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void
    ) async throws -> AppRecord? {
        // Stop waiting after the confirmation grace plus one device probe.
        // The journal remains authoritative for late device replies.
        let deadline = ContinuousClock.now.advanced(by: .seconds(InstallRecoveryJournalEntry.confirmationGrace + 30))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard await Self.canContinueCurrentRound() else { return nil }
            guard let current = try await appStore.fetchAll().first(where: { $0.id == appID }) else { return nil }
            guard current.pendingSignedSnapshot?.installAttemptID == attemptID else {
                if current.signedArtifactStatus == .installed, let artifactMarker,
                   await installArtifactIsPresent(artifactMarker, bundleID: bundleID) { return current }
                return nil
            }
            guard let entry = try await journal.entries().first(where: { $0.attemptID == attemptID }),
                  entry.automaticRecoveryCancelled != true else { return nil }
            await progress(.init(stage: .verifying, app: current, detail: SigningStageUpdate.waitingForInstallConfirmation))
            do {
                return try await checkExistingNativeInstall(
                    current, automatic: true,
                    onInstallProgress: onInstallProgress, progress: progress
                )
            } catch let failure as ImportFailure
                where MinimuxerInstallChannel.isWaitingForInstallResult(failure) {
                if !entry.allowsAutomaticRetry { return nil }
            } catch is CancellationError {
                try? await journal.stopAutomaticRecovery(attemptID: attemptID)
                throw CancellationError()
            }
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                try? await journal.stopAutomaticRecovery(attemptID: attemptID)
                throw error
            }
        }
        return nil
    }

    private func installArtifactIsPresent(_ marker: String, bundleID: String) async -> Bool {
        if SealInstalledAppMarker.isArtifactDeclared(marker) { return true }
        return await InstalledAppScanner().installedArtifactMarker(for: bundleID) == marker
    }

    private func verifyInstalledArtifact(
        bundleID: String, marker: String?, profileUUID: String?, isOverwrite: Bool,
        replyUnavailable: Bool = false
    ) async throws {
        #if !targetEnvironment(simulator)
        if replyUnavailable, let marker {
            // A new artifact marker is tied to this signed IPA and can be read
            // locally even if the pairing connection just disappeared.
            for attempt in 0..<8 {
                try Task.checkCancellation()
                if attempt > 0 { try await Task.sleep(for: .milliseconds(400)) }
                if SealInstalledAppMarker.isArtifactDeclared(marker) { return }
            }
            if await installArtifactIsPresent(marker, bundleID: bundleID) { return }
        }
        #endif
        try await installChannel.verifyInstalled(bundleID: bundleID)
        #if !targetEnvironment(simulator)
        guard isOverwrite || replyUnavailable else { return }
        if let marker {
            for attempt in 0..<(replyUnavailable ? 1 : 8) {
                try Task.checkCancellation()
                if attempt != 0 { try await Task.sleep(for: .milliseconds(400)) }
                if SealInstalledAppMarker.isArtifactDeclared(marker) { return }
            }
            if await InstalledAppScanner().installedArtifactMarker(for: bundleID) == marker { return }
        }
        // A readable installed package can confirm legacy artifacts or a registration that is lagging.
        if !replyUnavailable, marker == nil, let profileUUID,
           let identity = await InstalledAppScanner().signingIdentity(for: bundleID),
           let mainTarget = identity.mainTarget, mainTarget.isComplete,
           mainTarget.profileUUID.caseInsensitiveCompare(profileUUID) == .orderedSame {
            return
        }
        throw Self.failure(
            reason: "系统尚未确认本次覆盖安装的签名包。",
            recovery: "稍后刷新已安装列表查看结果",
            code: "SEAL-INSTALL-707b"
        )
        #endif
    }

    private func settleLateInstall(
        appID: UUID,
        attemptID: UUID,
        bundleIdentifier: String,
        installedBundleIdentifiers: [String],
        expirationDate: Date?,
        installedAppMarkerVersion: Int?,
        artifactMarker: String?,
        expectedProfileUUID: String?,
        isOverwrite: Bool,
        result: Result<Void, HardTimeout.LateCompletionError>,
        requiresArtifactProof: Bool = false,
        submissionIndex: Int = 0
    ) async {
        if let installRecoveryJournal {
            guard let active = try? await installRecoveryJournal.entries().first(where: { $0.attemptID == attemptID }),
                  active.attemptIndex == submissionIndex else { return }
        }
        let replyUnavailable: Bool
        if case .failure(let failure) = result {
            replyUnavailable = failure.installReplyUnavailable
        } else {
            replyUnavailable = requiresArtifactProof
        }
        let records: [AppRecord]
        do {
            records = try await appStore.fetchAll()
        } catch {
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "安装迟到结果无法读取本地应用记录：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-INSTALL-707b"
            )
            return
        }
        guard var app = records.first(where: { $0.id == appID }) else {
            // 用户可能在取消前台等待后删除了记录；设备端命令不可取消，成功后仍须按
            // 设备事实解除删除屏蔽，并启动本机/设备清单恢复，否则桌面已安装而 Seal 永远不显示。
            if case .failure = result, !replyUnavailable {
                try? await installRecoveryJournal?.remove(attemptID: attemptID)
                try? await logStore?.append(
                    category: .installation,
                    level: .warning,
                    message: "安装迟到失败结果对应的本地记录已不存在：\(bundleIdentifier)"
                )
                return
            }
            do {
                try await verifyInstalledArtifact(
                    bundleID: bundleIdentifier, marker: artifactMarker,
                    profileUUID: expectedProfileUUID, isOverwrite: isOverwrite,
                    replyUnavailable: replyUnavailable
                )
                _ = DismissedInstalledRecordTombstones.remove(installedBundleIdentifiers)
                try? await installRecoveryJournal?.markAwaitingVerification(attemptID: attemptID)
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                try? await logStore?.append(
                    category: .installation,
                    level: .warning,
                    message: "设备安装已核验成功，但本地记录已不存在；已解除删除屏蔽并请求恢复应用记录：\(bundleIdentifier)",
                    operationResult: .success
                )
            } catch {
                try? await logStore?.append(
                    category: .installation,
                    level: .error,
                    message: "本地记录已不存在，且迟到安装结果核验失败：\(bundleIdentifier)，\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: (error as? ImportFailure)?.code ?? "SEAL-INSTALL-707b",
                    operationResult: .failure
                )
            }
            return
        }
        guard app.pendingSignedSnapshot?.installAttemptID == attemptID else {
            try? await logStore?.append(
                category: .installation,
                level: .warning,
                message: "忽略已过期安装尝试的迟到结果：\(bundleIdentifier)，attempt=\(attemptID.uuidString.prefix(8))"
            )
            return
        }

        var needsDeviceVerification = replyUnavailable
        var deviceVerified = false
        do {
            if case .failure(let detail) = result, !replyUnavailable {
                throw Self.failure(
                    reason: "设备端安装命令最终失败：\(detail)",
                    recovery: "检查设备连接后重新安装",
                    code: "SEAL-INSTALL-702b"
                )
            }
            needsDeviceVerification = true
            try await verifyInstalledArtifact(
                bundleID: bundleIdentifier, marker: artifactMarker,
                profileUUID: expectedProfileUUID, isOverwrite: isOverwrite,
                replyUnavailable: replyUnavailable
            )
            deviceVerified = true
            _ = DismissedInstalledRecordTombstones.remove(installedBundleIdentifiers)

            app.state = .installed
            app.signedArtifactStatus = .installed
            app.installedAppMarkerVersion = installedAppMarkerVersion
            app.lastInstallFailureCode = nil
            app.lastInstallFailureReason = nil
            app.hasPendingSelfUpdateSource = false
            if let pending = app.pendingUpdateSourceFingerprint {
                app.installedFingerprint = pending
            }
            app.pendingUpdateSourceFingerprint = nil
            SignedArtifactSnapshot.advanceInstalled(
                of: &app,
                bundleIdentifier: bundleIdentifier,
                expiryDate: expirationDate
            )
            app.lastInstalledAt = Date()
            if let replacedID = app.replacesInstalledAppID {
                app.replacesInstalledAppID = nil
                try await appStore.commitInstalledReplacement(app, replacing: replacedID)
            } else {
                try await appStore.save(app)
            }
            await InstalledAppRecoveryReceipt.preserveInstalled(app, fileStore: fileStore)
            try await PendingBatchResultStore.shared.settleInstallation(
                appID: appID, attemptID: attemptID, to: .completed
            )
            try await refreshQueueStore?.settleInstallation(
                appID: appID, attemptID: attemptID, state: .completed
            )
            try? await installRecoveryJournal?.markAppRecordCommitted(attemptID: attemptID)
            try? await installRecoveryJournal?.remove(attemptID: attemptID)
            NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
            try? await logStore?.append(
                category: .installation,
                level: .info,
                message: "安装命令迟到完成且设备核验通过：\(app.name)（\(bundleIdentifier)）",
                operationResult: .success
            )
        } catch {
            guard var current = try? await appStore.fetchAll().first(where: { $0.id == appID }) else {
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                return
            }
            guard current.pendingSignedSnapshot?.installAttemptID == attemptID else { return }
            if let installRecoveryJournal {
                guard let active = try? await installRecoveryJournal.entries().first(where: { $0.attemptID == attemptID }),
                      active.attemptIndex == submissionIndex else { return }
            }
            if needsDeviceVerification && deviceVerified == false {
                current.state = SignedArtifactSnapshot.unconfirmedState(
                    for: current, wasInstalled: current.pendingSignedSnapshot?.wasInstalledBeforeAttempt == true
                )
                current.signedArtifactStatus = .awaitingVerification
                try? await appStore.save(current)
                try? await installRecoveryJournal?.markAwaitingVerification(attemptID: attemptID)
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                try? await logStore?.append(
                    category: .installation,
                    level: .warning,
                    message: "迟到安装结果尚待设备清单核验；保留事务等待后续核验：\(bundleIdentifier)，\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-INSTALL-707j"
                )
                return
            }
            if deviceVerified {
                // The device is authoritative. If local commit failed, preserve the pending
                // snapshot and sidecar so launch recovery can retry instead of turning a proven
                // installation into a terminal failure.
                current.state = SignedArtifactSnapshot.unconfirmedState(
                    for: current, wasInstalled: current.pendingSignedSnapshot?.wasInstalledBeforeAttempt == true
                )
                current.signedArtifactStatus = .awaitingVerification
                try? await appStore.save(current)
                NotificationCenter.default.post(name: .sealInstalledRecordRecoveryRequested, object: nil)
                try? await logStore?.append(
                    category: .installation,
                    level: .error,
                    message: "设备端已确认安装，但迟到结果写入应用记录失败；保留事务供下次恢复：\(bundleIdentifier)，\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-INSTALL-707j",
                    operationResult: .failure
                )
                return
            }
            let wasInstalled = current.pendingSignedSnapshot?.wasInstalledBeforeAttempt == true
            current.state = SignedArtifactSnapshot.unconfirmedState(for: current, wasInstalled: wasInstalled)
            current.signedArtifactStatus = .installFailed
            current.lastInstallFailureCode = (error as? ImportFailure)?.code ?? "SEAL-INSTALL-707b"
            current.lastInstallFailureReason = (error as? ImportFailure)?.reason
                ?? "安装命令已返回，但设备暂时无法确认安装结果。"
            current.discardPendingSnapshot()
            do {
                try await appStore.save(current)
                try await PendingBatchResultStore.shared.settleInstallation(
                    appID: appID, attemptID: attemptID, to: .failed
                )
                try await refreshQueueStore?.settleInstallation(
                    appID: appID, attemptID: attemptID, state: .failed
                )
                try? await installRecoveryJournal?.remove(attemptID: attemptID)
            } catch {
                // Preserve the sidecar when even the terminal failure cannot be committed.
            }
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "安装命令迟到结果未能结算为成功：\(bundleIdentifier)，\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: current.lastInstallFailureCode,
                operationResult: .failure
            )
        }
    }

    /// 把安装通道的上传进度回调包成「进度 + 阶段」双通道。
    ///
    /// 两个安装分支（Seal 自替换 / 普通安装）共用同一份包装，原因是这条规则**必须对称**：
    /// 上传完成（>1.0 哨兵）之后 installd 才开始安装，而安装期间没有任何进度回报。
    /// 批量续签的 `progress` 回调只承载 `SigningStage`，接不到 Double 哨兵 ——
    /// 不补发 `.installing` 的话，普通 App 会从上传完成到装完整段停在「传输中」
    ///（2026-09-16 真机反馈的「卡在传输那没反应」）；Seal 则会漏掉驱动自动回主页的信号。
    ///
    /// 单签路径 `broadcastsInstallStage == false`：UI 自己订阅 1.01 哨兵切阶段，
    /// 这里不重复发，保持「谁负责切阶段」只有一个来源。
    ///
    /// `app` 只用来取**主体快照**（`SigningStageSubject`）：补发的 `.installing` 必须说清
    /// 「这是谁在安装」，否则证书轮换子流程里的 Seal 自替换会被当成父会话那个 App
    ///（构建 31 真机：回主屏永不触发）。先取快照再建闭包，避免闭包捕获 `AppRecord`。
    private func bridgedInstallProgress(
        app: AppRecord,
        broadcastsInstallStage: Bool,
        progress: @escaping @Sendable (SigningStageUpdate) async -> Void,
        onInstallProgress: @escaping @Sendable (Double) async -> Void
    ) -> @Sendable (Double) async -> Void {
        let subject = SigningStageSubject(app: app)
        return { installProgress in
            if InstallStageBridge.shouldEmitInstalling(
                uploadProgress: installProgress,
                enabled: broadcastsInstallStage
            ) {
                await progress(SigningStageUpdate(stage: .installing, subject: subject))
            }
            await onInstallProgress(installProgress)
        }
    }

    /// 安装成功后清理设备端旧描述文件，保留**本次刚装进设备的那一组** profile。
    ///
    /// 一次安装会为每个扩展各装一份 profile，所以保留集合必须按「产物内嵌的全部 profile」
    /// 来算，不能只认主 Bundle ID —— 否则扩展的旧 profile 会一直堆（2026-09-16 真机：
    /// LiveContainer 的 ShareExtension 一天内累积 6 份，Seal 自身累积 17 份）。
    ///
    /// 安装失败时把自诊断信息（Seal 构建号 + 签名包结构摘要）写入日志，
    /// 使日志导出无需传输 IPA 即可还原安装时的包结构（Frameworks 目录、
    /// 根目录 framework 等），用于远程定位 installd discovery 类错误。
    /// ⚠️ 2026-10-04 起不再拼进用户可见的 reason（MJ 要求去术语），改走日志。
    private func installDiagnosticsAppended(
        _ failure: ImportFailure,
        signedPath: String
    ) async -> ImportFailure {
        var parts: [String] = []
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            parts.append("Seal构建\(build)")
        }
        guard let url = try? await fileStore.fileURL(relativePath: signedPath),
              let archive = try? Archive(url: url, accessMode: .read) else {
            parts.append("签名包不可读")
            try? await logStore?.append(
                category: .installation,
                level: .warning,
                message: "安装诊断（\(failure.code)）：\(parts.joined(separator: "；"))",
                code: failure.code
            )
            return failure
        }
        var entryCount = 0
        var hasFrameworksEntry = false
        var rootFrameworkNames: Set<String> = []
        for entry in archive {
            entryCount += 1
            let path = entry.path
            if path.contains("/Frameworks") { hasFrameworksEntry = true }
            let components = path.split(separator: "/")
            if components.count == 3, components.first == "Payload",
               components[2].hasSuffix(".framework") {
                rootFrameworkNames.insert(String(components[2]))
            }
        }
        parts.append("IPA条目\(entryCount)")
        parts.append("Frameworks条目:\(hasFrameworksEntry ? "有" : "无")")
        if rootFrameworkNames.isEmpty == false {
            parts.append("根framework:\(rootFrameworkNames.joined(separator: ","))")
        }
        try? await logStore?.append(
            category: .installation,
            level: .warning,
            message: "安装诊断（\(failure.code)）：\(parts.joined(separator: "；"))",
            code: failure.code
        )
        return failure
    }

    private func validateAccountSession(
        account: AppleAccountRecord,
        secret: AccountSecret,
        selectedAccountID: UUID
    ) async throws {
        guard secret.accountIdentifier == account.accountIdentifier else {
            throw Self.failure(
                reason: "本地 Keychain 凭据与当前 Apple ID 记录不一致。",
                recovery: "重新验证 Apple ID",
                code: "SEAL-AUTH-106"
            )
        }

        guard account.teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw Self.failure(
                reason: "此 Apple ID 还没有可用的开发者团队，无法创建 App ID 或证书。",
                recovery: "前往 developer.apple.com 同意开发者协议后重试，或改用其他 Apple ID",
                code: "SEAL-AUTH-109"
            )
        }
    }

    private func ensurePortalSession(
        account: AppleAccountRecord,
        secret: AccountSecret,
        operation: FailureOperation
    ) async throws -> AccountSecret {
        let refreshed = try await portal.ensureCurrentSession(
            account: account,
            secret: secret,
            operation: operation
        )
        guard refreshed.authToken != secret.authToken
            || refreshed.dsid != secret.dsid
            || refreshed.usesCompatibleMacIdentity != secret.usesCompatibleMacIdentity else {
            if account.status != .verified || account.verificationFailureReason != nil {
                var verifiedAccount = account
                verifiedAccount.status = .verified
                verifiedAccount.verificationFailureReason = nil
                verifiedAccount.lastVerifiedAt = Date()
                try await accountRepository.save(verifiedAccount)
            }
            return secret
        }
        try await keychain.save(refreshed, for: account.id)
        if account.status != .verified || account.verificationFailureReason != nil {
            var verifiedAccount = account
            verifiedAccount.status = .verified
            verifiedAccount.verificationFailureReason = nil
            verifiedAccount.lastVerifiedAt = Date()
            try await accountRepository.save(verifiedAccount)
        }
        try? await logStore?.append(
            category: .account,
            message: "Apple ID 会话已恢复并保存；原有本机签名证书材料保留"
        )
        return refreshed
    }

    private func normalizeCachedCertificateState(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws -> (account: AppleAccountRecord, secret: AccountSecret) {
        var updatedAccount = account
        var updatedSecret = secret
        var accountChanged = false

        let storedSerial = secret.certificateSerialNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUsableLocalPrivateKey = storedSerial.flatMap {
            SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: $0)
        } != nil

        if hasUsableLocalPrivateKey == false,
           secret.certificateSerialNumber != nil || secret.certificateP12 != nil {
            // 当前绑定损坏不能抹掉历史 P12；慢速签名仍能复用其他有效身份。
            updatedSecret.certificateP12 = nil
            updatedSecret.certificateSerialNumber = nil
            updatedSecret.certificateMachineIdentifier = nil
            try await keychain.save(updatedSecret, for: account.id)
            updatedAccount.certificateSerialNumber = nil
            updatedAccount.selectedCertificateSerialNumber = nil
            accountChanged = true
        } else {
            if updatedAccount.certificateSerialNumber != storedSerial {
                updatedAccount.certificateSerialNumber = storedSerial
                accountChanged = true
            }
            if updatedAccount.selectedCertificateSerialNumber != storedSerial {
                updatedAccount.selectedCertificateSerialNumber = storedSerial
                accountChanged = true
            }
        }

        if accountChanged {
            try await accountRepository.save(updatedAccount)
        }
        return (updatedAccount, updatedSecret)
    }

    private func persistAppState(_ app: AppRecord) async throws {
        do {
            try await appStore.save(app)
        } catch {
            throw Self.failure(
                reason: "签名状态未能写入本机数据库。",
                recovery: "检查本机存储空间后重试",
                code: "SEAL-SIGN-DB-001"
            )
        }
    }

    private func persistAccountState(_ account: AppleAccountRecord) async throws {
        do {
            try await accountRepository.save(account)
        } catch {
            throw Self.failure(
                reason: "Apple ID 状态未能写入本机数据库。",
                recovery: "检查本机存储空间后重试",
                code: "SEAL-AUTH-DB-001"
            )
        }
    }

    private func updateState(appID: UUID, stage: SigningStage) async throws {
        guard var app = try await appStore.fetchAll().first(where: {
            $0.id == appID
        }) else { return }
        app.state = stage.appState
        try await appStore.save(app)
    }

    private static func failure(
        reason: String,
        recovery: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(
            title: Self.title(for: code),
            reason: reason,
            recovery: recovery,
            code: code
        )
    }

    /// 把 NSError 展开成可供排查的诊断串：域+码+系统描述+关键 userInfo。
    /// 用于 SEAL-INSTALL-500 / SEAL-SELF-109 等"未预期错误"的日志
    /// （2026-10-04：MJ 要求能查到根因）。经 LogPrivacyRedactor 脱敏后写入日志。
    /// 按错误码模块段给报错一个贴合语义的 title，避免所有错误都显示「无法完成签名」。
    private static func title(for code: String) -> String {
        if code == "SEAL-APPID-DEVICELIMIT" { return "应用数量已达上限" }
        if code.hasPrefix("SEAL-INSTALL-") { return "安装失败" }
        if code.hasPrefix("SEAL-SELF-") { return "Seal 自更新中止" }
        if code.hasPrefix("SEAL-AUTH-DB-") || code.hasPrefix("SEAL-SIGN-DB-") { return "本机数据错误" }
        if code.hasPrefix("SEAL-AUTH-") { return "无法使用账号" }
        if code.hasPrefix("SEAL-PAIR-") { return "设备配对失败" }
        if code.hasPrefix("SEAL-CERT-") { return "证书处理失败" }
        if code.hasPrefix("SEAL-APPID-") { return "应用标识被拒" }
        if code.hasPrefix("SEAL-BUNDLE-") { return "Bundle ID 冲突" }
        // 通道/隧道类失败（含 SEAL-VPN-001）必须有自己的标题，否则会落到「无法完成签名」，
        // 让用户以为是签名本身出错，而真正要做的是恢复设备连接。
        if code.hasPrefix("SEAL-VPN-") { return "无法连接设备" }
        return "无法完成签名"
    }

    /// 自更新安装阶段（prepare/submit）抛出的裸 SelfReplacementFailure 此前会被上层兜成
    /// 笼统的 SEAL-SIGN-500，掩盖真实原因；这里转成带明确错误码与可操作引导的 ImportFailure。
    private static func selfReplacementFailure(_ failure: SelfReplacementFailure) -> ImportFailure {
        switch failure {
        case .runningIdentityUnknown:
            return ImportFailure(
                title: "无法确认当前 Seal 的签名身份",
                reason: "安装前无法确认正在运行的 Seal 由哪个证书签名，为避免装上后打不开，已停止本次自更新。详细原因已写入日志。",
                recovery: "先用当前 Apple ID 在 Seal 里完整签名并安装一次 Seal（而不是续签），之后就能正常续签了",
                code: "SEAL-SELF-105"
            )
        case .bundleShapeChanged:
            return ImportFailure(
                title: "Seal 自更新包结构不一致",
                reason: "签名后的 Seal 包里的主程序/扩展组合与当前运行的 Seal 不一致，已停止安装以保证更新后仍能正常使用。",
                recovery: "重新获取完整的新版 Seal IPA 后再续签",
                code: "SEAL-SELF-106"
            )
        case .extensionRemovalRequiresComputerInstall:
            return ImportFailure(
                title: "Seal 已更新为无扩展版",
                reason: "当前安装的 Seal 仍包含内置网络扩展（旧版），新版 Seal 已移除内置扩展、改依赖外部设备隧道。两版包结构不同，无法在 Seal 内直接覆盖更新。",
                recovery: "请用电脑安装助手安装一次新版 Seal",
                code: "SEAL-SELF-110"
            )
        case .localSigningIdentityUnavailable:
            return ImportFailure(
                title: "Seal 自更新缺少可用签名证书",
                reason: "本次签名用到的证书在本机已不可用（私钥缺失或已被撤销），无法完成自更新。",
                recovery: "在「我的」→「签名证书」检查证书状态后重试",
                code: "SEAL-SELF-107"
            )
        case .candidateAccessChanged:
            return ImportFailure(
                title: "更新包无法保留 Seal 的数据访问",
                reason: "更新包的应用标识或钥匙串访问组与当前 Seal 不兼容。",
                recovery: "请保留当前 Seal，使用原团队及匹配原访问组的描述文件签名",
                code: "SEAL-SELF-117",
                retryDisposition: .manual
            )
        case .candidateChanged:
            return ImportFailure(
                title: "Seal 自更新签名包被改动",
                reason: "准备安装的 Seal 签名包在校验后被修改（SHA-256 不一致），已停止安装。",
                recovery: "重新签名后再安装",
                code: "SEAL-SELF-108"
            )
        }
    }

    /// Seal records can be stale. Bind an exact local match for bookkeeping and let
    /// iOS decide whether the signed identity is allowed to replace the installed app.
    private func bindInstalledOverwrite(_ app: inout AppRecord, bundleIdentifier: String) async throws {
        guard !app.isSeal else { return }
        if Bundle.main.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame {
            throw Self.failure(
                reason: "此 Bundle ID 与正在运行的 Seal 相同。",
                recovery: "请使用 Seal 自更新。",
                code: "SEAL-BUNDLE-004"
            )
        }
        guard !app.belongsInInstalledList else { return }
        let records = try await appStore.fetchAll()
        let target = BundleIDPolicy.installedOverwriteTarget(for: bundleIdentifier, app: app, in: records)
        if app.signedArtifactUsesImportedCertificate, !app.isStandaloneSealCopy,
           let requested = app.replacesInstalledAppID, target?.id != requested {
            throw ImportFailure(
                title: "覆盖目标已变化", reason: "请刷新已安装列表，重新选择要覆盖的应用。",
                recovery: "重新导入 IPA", code: "SEAL-IPA-217", action: .reimportIPA,
                retryDisposition: .manual, operation: .install, origin: .installer
            )
        }
        guard target?.id != app.replacesInstalledAppID else { return }
        app.replacesInstalledAppID = target?.id
        if target != nil { app.mappedBundleIdentifier = bundleIdentifier }
        try await persistAppState(app)
    }

}

private extension SigningStage {
    var appState: AppState {
        switch self {
        case .waitingForChannel: .waitingForInstallChannel
        case .preparingAccount: .waitingForAccount
        // 解压 / 重签 / 重新打包属于「签名工作」本身，复用 `.signing`。
        // ⚠️ 刻意**不**给 `AppState` 加新 case —— 它是 `Codable` 且被持久化，
        // 加 case 会波及所有 switch 与旧数据；这里只需要一个正确的**文案**。
        case .preparingBundle: .signing
        case .preparingCertificate: .preparingCertificate
        case .preparingAppID, .preparingProfiles: .preparingProfiles
        case .signing: .signing
        case .pushing, .installing: .installing
        case .verifying: .verifying
        }
    }
}
