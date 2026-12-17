import Foundation
import Testing
@testable import Seal

struct RefreshQueueStoreTests {
    @Test
    func persistsPendingAndCompletedItems() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RefreshQueueStore(
            fileURL: directory.appending(path: "RefreshQueue.json"),
            fileProtector: MarkerFileProtector()
        )
        let first = RefreshQueueItem(appID: UUID(), accountID: UUID())
        let second = RefreshQueueItem(appID: UUID(), accountID: UUID())

        try await store.replace(with: [first, second])
        try await store.markCompleted(appID: first.appID)
        let reloaded = try await store.load()

        #expect(reloaded.count == 2)
        #expect(reloaded.first(where: { $0.appID == first.appID })?.state == .completed)
        #expect(reloaded.first(where: { $0.appID == second.appID })?.state == .pending)
    }

    @Test
    func previousBatchCannotConfirmANewManualOrShortcutRenewal() async throws {
        for shortcut in [false, true] {
            let store = makeStore()
            let round = UUID()
            var item = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)
            if shortcut { item.shortcutRoundID = round } else { item.resultRoundID = round }
            try await store.replace(with: [item])
            let stale = try await store.recoverInterrupted(settled: [item.appID: .completed], settledRoundID: UUID())
            #expect(stale.settledFromResult == 0)
            #expect(try await store.load().first?.state == .unknown)
            let current = try await store.recoverInterrupted(settled: [item.appID: .completed], settledRoundID: round)
            #expect(current.settledFromResult == 1)
            #expect(try await store.load().first?.state == .completed)
        }
    }

    @Test
    func onlyMatchingInstallAttemptCanSettlePendingRenewal() async throws {
        let store = makeStore()
        let item = RefreshQueueItem(appID: UUID(), accountID: UUID())
        let attemptID = UUID()
        try await store.replace(with: [item])
        try await store.markAwaitingInstallation(appID: item.appID, attemptID: attemptID)

        try await store.settleInstallation(appID: item.appID, attemptID: UUID(), state: .failed)
        try await store.recoverInterrupted(settled: [item.appID: .completed])
        let waiting = try await store.load().first
        #expect(waiting?.state == .unknown)
        #expect(waiting?.installAttemptID == attemptID)

        try await store.settleInstallation(appID: item.appID, attemptID: attemptID, state: .completed)
        let completed = try await store.load().first
        #expect(completed?.state == .completed)
        #expect(completed?.installAttemptID == nil)
    }

    @Test
    func clearRemovesCompletedSelfRenewalQueue() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RefreshQueueStore(
            fileURL: directory.appending(path: "RefreshQueue.json"),
            fileProtector: MarkerFileProtector()
        )
        let completed = RefreshQueueItem(
            appID: UUID(),
            accountID: UUID(),
            state: .completed
        )

        try await store.replace(with: [completed])
        try await store.clear()

        #expect(try await store.load().isEmpty)
    }

    /// 启动恢复的核心：进程在「运行中」被杀留下的 `running` 项必须降级为 `unknown`。
    ///
    /// 不降级的话它会永久停在 `running`：既不在失败列表（不会被重试），
    /// 也不是 `completed`（不会被清理），用户看到的是一批「永远在跑」的幽灵条目。
    @Test
    func recoverInterruptedDowngradesRunningToUnknown() async throws {
        let store = makeStore()
        let interrupted = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)
        let untouched = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .pending)
        let done = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .completed)

        try await store.replace(with: [interrupted, untouched, done])
        let outcome = try await store.recoverInterrupted()
        let reloaded = try await store.load()

        #expect(outcome.downgraded == 1)
        #expect(outcome.downgradedAppIDs == [interrupted.appID])
        #expect(outcome.settledFromResult == 0)
        #expect(reloaded.first(where: { $0.appID == interrupted.appID })?.state == .unknown)
        // 非 running 的项一律不许被碰
        #expect(reloaded.first(where: { $0.appID == untouched.appID })?.state == .pending)
        #expect(reloaded.first(where: { $0.appID == done.appID })?.state == .completed)
    }

    @Test
    func recoverInterruptedIsNoOpWhenNothingIsRunning() async throws {
        let store = makeStore()
        try await store.replace(with: [RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .pending)])

        #expect(try await store.recoverInterrupted().downgraded == 0)
    }

    /// **本文件最重要的一条**：有**已定论**的结果时不许降级（2026-09-17 真机实测）。
    ///
    /// Seal 自己替换自己时，进程必然在队列项还是 `running` 的时候被杀 —— 但那一项的结果
    /// 其实已经写进持久化载荷了。旧实现盲目降级，于是同一个批次出现两份互相矛盾的结论：
    /// 日志报「1 个应用的结果未知，需要重新核验」（假警报）、队列里留下幽灵条目，
    /// 而结果抽屉同时显示 `succeeded: 2, failed: 0`。
    @Test
    func recoverInterruptedSettlesItemsThatAlreadyHaveAResult() async throws {
        let store = makeStore()
        let succeeded = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)
        let failed = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)
        let stillUnknown = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)

        try await store.replace(with: [succeeded, failed, stillUnknown])
        let outcome = try await store.recoverInterrupted(settled: [
            succeeded.appID: .completed,
            failed.appID: .failed,
        ])
        let reloaded = try await store.load()

        #expect(outcome.settledFromResult == 2)
        #expect(outcome.downgraded == 1)
        #expect(reloaded.first(where: { $0.appID == succeeded.appID })?.state == .completed)
        #expect(reloaded.first(where: { $0.appID == failed.appID })?.state == .failed)
        // 没有结论的那一项仍然要降级 —— 否则它会永久停在 running（幽灵条目）
        #expect(reloaded.first(where: { $0.appID == stillUnknown.appID })?.state == .unknown)
    }

    @Test
    func verifiedResultCanReplaceAnEarlierUnknownState() async throws {
        let store = makeStore()
        let seal = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .unknown)
        try await store.replace(with: [seal])

        let outcome = try await store.recoverInterrupted(settled: [seal.appID: .completed])

        #expect(outcome.settledFromResult == 1)
        #expect(try await store.load().first?.state == .completed)
    }

    /// 结算过的项**不能**再留在 `outstanding()` 里：否则恢复流程会重做已经成功的应用。
    @Test
    func settledItemsLeaveOutstanding() async throws {
        let store = makeStore()
        let succeeded = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)

        try await store.replace(with: [succeeded])
        _ = try await store.recoverInterrupted(settled: [succeeded.appID: .completed])

        #expect(try await store.outstanding().isEmpty)
    }

    /// 传了「已定论」的集合但队列里没有对应项时不该崩，也不该凭空造项。
    @Test
    func settledMapWithUnknownAppIDsIsIgnored() async throws {
        let store = makeStore()
        let running = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .running)

        try await store.replace(with: [running])
        let outcome = try await store.recoverInterrupted(settled: [UUID(): .completed])

        #expect(outcome.settledFromResult == 0)
        #expect(outcome.downgraded == 1)
        #expect(try await store.load().count == 1)
    }

    /// `outstanding()` 是「只重试失败与未完成项」的落点：已完成的绝不能出现在里面，
    /// 否则恢复流程会重做已经成功的应用（§4 明确要求「恢复不能重做 A」）。
    @Test
    func outstandingExcludesCompletedAndKeepsEverythingElse() async throws {
        let store = makeStore()
        let completed = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .completed)
        let failed = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .failed, lastErrorCode: "SEAL-NET-001")
        let unknown = RefreshQueueItem(appID: UUID(), accountID: UUID(), state: .unknown)
        let requiresAction = RefreshQueueItem(
            appID: UUID(),
            accountID: nil,
            state: .requiresAction,
            requiresActionReason: "缺账号"
        )

        try await store.replace(with: [completed, failed, unknown, requiresAction])
        let outstanding = try await store.outstanding()

        #expect(outstanding.contains(where: { $0.appID == completed.appID }) == false)
        #expect(outstanding.count == 3)
        // 持久化顺序必须保持
        #expect(outstanding.map(\.appID) == [failed.appID, unknown.appID, requiresAction.appID])
    }

    /// 从 requiresAction 走出去以后，旧原因不能残留成误导信息。
    @Test
    func requiresActionReasonIsClearedWhenStateMovesOn() async throws {
        let store = makeStore()
        let appID = UUID()
        try await store.replace(with: [RefreshQueueItem(appID: appID, accountID: nil)])

        try await store.markRequiresAction(appID: appID, reason: "缺账号")
        #expect(try await store.load().first?.requiresActionReason == "缺账号")

        try await store.markCompleted(appID: appID)
        let reloaded = try await store.load().first
        #expect(reloaded?.state == .completed)
        #expect(reloaded?.requiresActionReason == nil)
    }

    private func makeStore() -> RefreshQueueStore {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        return RefreshQueueStore(
            fileURL: directory.appending(path: "RefreshQueue.json"),
            fileProtector: MarkerFileProtector()
        )
    }
}
