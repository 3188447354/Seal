import Foundation
import Testing
@testable import Seal

/// 「待恢复的批量续签结果」载荷 → 队列状态的映射。
///
/// 这条判据的错法**不崩、不编译失败**，只在真机上留下假警报与幽灵条目：
/// 2026-09-17 真机实测 —— Seal 自替换后日志报「1 个应用的结果未知，需要重新核验」，
/// 而结果抽屉同时显示 `succeeded: 2, failed: 0`。所以只能靠单测钉住。
@Suite("待恢复载荷 → 队列状态的映射")
struct PendingBatchResultPayloadTests {
    @Test
    func settledBatchResultKeepsTheInstalledAppActionSheetFromCompetingForPresentation() {
        #expect(
            BatchResultPresentationPolicy.shouldPresentBatchResultSheet(
                isPresentationRequested: false,
                hasBatchRefreshSession: true
            ) == false
        )
        #expect(
            BatchResultPresentationPolicy.shouldPresentBatchResultSheet(
                isPresentationRequested: true,
                hasBatchRefreshSession: true
            )
        )
        #expect(
            BatchResultPresentationPolicy.allowsInstalledAppAction(
                hasBatchResultSheet: true
            ) == false
        )
        #expect(
            BatchResultPresentationPolicy.allowsInstalledAppAction(
                hasBatchResultSheet: false
            )
        )
        #expect(
            BatchResultPresentationPolicy.shouldPresentInstalledAppAction(
                hasBatchResultSheet: true,
                hasInstalledAppAction: true
            ) == false
        )
        #expect(
            BatchResultPresentationPolicy.shouldPresentInstalledAppAction(
                hasBatchResultSheet: false,
                hasInstalledAppAction: true
            )
        )
        #expect(
            BatchResultPresentationPolicy.shouldFlushPendingResultPresentation(
                hasPendingRequest: true,
                isHostReady: true,
                isAppActive: true
            )
        )
        #expect(
            BatchResultPresentationPolicy.shouldFlushPendingResultPresentation(
                hasPendingRequest: true,
                isHostReady: true,
                isAppActive: false
            ) == false
        )
        #expect(
            BatchResultPresentationPolicy.shouldFlushPendingResultPresentation(
                hasPendingRequest: true,
                isHostReady: false,
                isAppActive: true
            ) == false
        )
    }

    private func payload(_ items: [[String: Any]]) -> [String: Any] {
        ["succeeded": 2, "failed": 0, "total": 2, "items": items]
    }

    /// Seal 自替换尚未由新进程核验前，绝不能提前结算为成功。
    @Test
    func awaitingSealConfirmationIsNotSettled() {
        let sealID = UUID()
        let states = PendingBatchResultPayload.settledQueueStates(from: payload([
            ["id": sealID.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
        ]))

        #expect(states[sealID] == nil)
    }

    @Test
    func nativeInstallationWaitIsCountedAndCanBeShownWithoutFailing() {
        let appID = UUID()
        let resultPayload: [String: Any] = [
            "total": 1,
            "items": [["id": appID.uuidString, "state": "awaitingInstallationConfirmation"]]
        ]
        let result = PendingBatchResultPayload.restoredResult(from: resultPayload)
        #expect(result.isBalanced)
        #expect(result.awaitingConfirmation == 1)
        #expect(result.failed == 0)
        #expect(PendingBatchResultPayload.isReadyForImmediatePresentation(resultPayload))
        #expect(PendingBatchResultPayload.settledQueueStates(from: resultPayload).isEmpty)
    }

    /// 只收「已定论」的两态。`running` / `waiting` / `preparingSealUpdate` 都没有结论
    /// —— 尤其 `running`：进程就是在这个状态下被杀的。
    @Test
    func onlySettledStatesAreMapped() {
        let completed = UUID()
        let failed = UUID()
        let running = UUID()
        let waiting = UUID()
        let preparing = UUID()
        let states = PendingBatchResultPayload.settledQueueStates(from: payload([
            ["id": completed.uuidString, "name": "A", "state": "completed"],
            ["id": failed.uuidString, "name": "B", "state": "failed"],
            ["id": running.uuidString, "name": "C", "state": "running"],
            ["id": waiting.uuidString, "name": "D", "state": "waiting"],
            ["id": preparing.uuidString, "name": "E", "state": "preparingSealUpdate"],
        ]))

        #expect(states[completed] == .completed)
        #expect(states[failed] == .failed)
        #expect(states[running] == nil)
        #expect(states[waiting] == nil)
        #expect(states[preparing] == nil)
        #expect(states.count == 2)
    }

    /// 空/缺失载荷 ⇒ 空映射（调用方据此退回「一律按未知处理」的保守行为）。
    @Test
    func missingOrEmptyPayloadYieldsNoSettledStates() {
        #expect(PendingBatchResultPayload.settledQueueStates(from: nil).isEmpty)
        #expect(PendingBatchResultPayload.settledQueueStates(from: [:]).isEmpty)
        #expect(PendingBatchResultPayload.settledQueueStates(from: ["items": "not an array"]).isEmpty)
        #expect(PendingBatchResultPayload.settledQueueStates(from: payload([])).isEmpty)
    }

    /// 单条畸形不该毁掉整份映射：其余项照旧能结算。
    @Test
    func malformedItemsAreSkippedWithoutLosingTheRest() {
        let good = UUID()
        let states = PendingBatchResultPayload.settledQueueStates(from: payload([
            ["id": "not-a-uuid", "name": "X", "state": "completed"],
            ["name": "没有 id", "state": "completed"],
            ["id": UUID().uuidString, "name": "没有 state"],
            ["id": good.uuidString, "name": "Y", "state": "failed"],
        ]))

        #expect(states.count == 1)
        #expect(states[good] == .failed)
    }

    /// 同一 app 出现两次时以**后者**为准（写入侧按顺序覆盖，读取侧要一致）。
    @Test
    func laterEntryWinsForTheSameApp() {
        let id = UUID()
        let states = PendingBatchResultPayload.settledQueueStates(from: payload([
            ["id": id.uuidString, "name": "A", "state": "running"],
            ["id": id.uuidString, "name": "A", "state": "completed"],
        ]))

        #expect(states[id] == .completed)
    }

    /// `settledQueueState` 与 `storageValue` 必须互逆（只对已定论的两态）。
    /// 少了一半就会漂移成「写进去是 completed、读出来当未知」。
    @Test
    func settledMappingRoundTripsThroughStorageValue() {
        for state in [BatchRefreshSession.Item.State.completed, .failed] {
            let restored = BatchRefreshSession.Item.State(storageValue: state.storageValue)
            #expect(restored.settledQueueState == state.settledQueueState)
        }
        // 未定论的四态必须都没有 settled 值
        for state in [BatchRefreshSession.Item.State.waiting, .running, .preparingSealUpdate, .awaitingSealConfirmation] {
            #expect(state.settledQueueState == nil)
        }
    }

    @Test
    func newProcessCanSettleOnlyTheAwaitingSealItem() throws {
        let seal = UUID()
        let other = UUID()
        let original = payload([
            ["id": other.uuidString, "name": "A", "isSeal": false, "state": "completed"],
            ["id": seal.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
        ])

        let settled = try #require(
            PendingBatchResultPayload.settlingSeal(in: original, to: .completed)
        )
        let items = try #require(settled["items"] as? [[String: Any]])

        #expect(items.first(where: { ($0["id"] as? String) == other.uuidString })?["state"] as? String == "completed")
        #expect(items.first(where: { ($0["id"] as? String) == seal.uuidString })?["state"] as? String == "completed")
        #expect(settled["succeeded"] as? Int == 2)
        #expect(settled["failed"] as? Int == 0)
    }

    @Test
    func failedSelfReplacementIsPersistedAsFailedInsteadOfSuccess() throws {
        let seal = UUID()
        let original = payload([
            ["id": seal.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
        ])

        let settled = try #require(
            PendingBatchResultPayload.settlingSeal(in: original, to: .failed)
        )

        #expect(settled["succeeded"] as? Int == 0)
        #expect(settled["failed"] as? Int == 1)
        #expect(PendingBatchResultPayload.settledQueueStates(from: settled)[seal] == .failed)
    }

    /// 新进程已经结算 Seal 后，恢复抽屉的汇总必须重新按条目计算；不能沿用旧进程的
    /// `awaitingConfirmation = 1`，否则界面会在已确认成功后仍显示“等待核验”。
    @Test
    func settledSealPayloadRestoresAsFullyCompletedResult() throws {
        let seal = UUID()
        let first = UUID()
        let second = UUID()
        let original = payload([
            ["id": first.uuidString, "name": "A", "isSeal": false, "state": "completed"],
            ["id": second.uuidString, "name": "B", "isSeal": false, "state": "completed"],
            ["id": seal.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
        ])
        let settled = try #require(
            PendingBatchResultPayload.settlingSeal(in: original, to: .completed)
        )

        #expect(PendingBatchResultPayload.restoredResult(from: settled) == BatchRefreshResult(
            total: 3,
            succeeded: 3,
            failed: 0,
            needsAction: 0,
            awaitingConfirmation: 0
        ))
    }

    /// 快捷指令已完成的批次可在用户从通知进入时立即展示；不应等待列表加载。
    @Test
    func settledPayloadIsReadyForImmediatePresentation() {
        let completed = UUID()
        let completedPayload: [String: Any] = [
            "total": 1,
            "items": [
                ["id": completed.uuidString, "name": "LiveContainer", "state": "completed"],
            ]
        ]
        #expect(PendingBatchResultPayload.isReadyForImmediatePresentation(completedPayload))
    }

    /// Seal 自替换还没有由新进程对账时，不能把旧进程的候选结果当成成功抽屉展示。
    @Test
    func awaitingSealPayloadWaitsForIdentityVerification() {
        let seal = UUID()
        let awaitingPayload: [String: Any] = [
            "total": 1,
            "items": [
                ["id": seal.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
            ]
        ]
        #expect(PendingBatchResultPayload.isReadyForImmediatePresentation(awaitingPayload) == false)
    }

    /// 写入中途的载荷不能因为“暂时没有 Seal 待核验项”就提前当作最终结果展示。
    @Test
    func runningPayloadWaitsForTheBatchToSettle() {
        let runningPayload: [String: Any] = [
            "total": 2,
            "items": [
                ["id": UUID().uuidString, "name": "A", "state": "completed"],
                ["id": UUID().uuidString, "name": "B", "state": "running"],
            ]
        ]

        #expect(PendingBatchResultPayload.isReadyForImmediatePresentation(runningPayload) == false)
    }

    /// 启动时界面可能先恢复旧载荷，随后 `SelfAppRegistrar` 才把 Seal 写成终态。
    /// 此时不能因为已经恢复过一次就永远保留旧抽屉，必须识别出持久化载荷发生了变化。
    @Test
    func settledPayloadHasADifferentRestorationFingerprint() throws {
        let seal = UUID()
        let original = payload([
            ["id": seal.uuidString, "name": "Seal", "isSeal": true, "state": "awaitingSealConfirmation"],
        ])
        let settled = try #require(
            PendingBatchResultPayload.settlingSeal(in: original, to: .completed)
        )

        #expect(
            PendingBatchResultPayload.restorationFingerprint(from: original)
                != PendingBatchResultPayload.restorationFingerprint(from: settled)
        )
    }
}
