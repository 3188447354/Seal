import Foundation
import Testing
@testable import Seal

struct RenewalExecutionPolicyTests {
    @Test func renewalOnlyAcceptsAnExtendedArtifactFromThisRound() {
        let round = UUID()
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        func accepts(_ id: UUID?, _ candidate: Date?, renewing: Bool = true) -> Bool {
            RenewalExecutionPolicy.mayUseArtifact(
                renewing: renewing, roundID: round, artifactRoundID: id,
                previousExpiry: expiry, artifactExpiry: candidate
            )
        }
        let extended = expiry.addingTimeInterval(1)
        #expect(accepts(round, extended))
        #expect(!accepts(UUID(), extended))
        #expect(!accepts(nil, extended))
        #expect(!accepts(round, nil))
        #expect(!accepts(round, expiry))
        #expect(!accepts(round, expiry.addingTimeInterval(-1)))
        #expect(accepts(nil, expiry, renewing: false))
    }

    @Test func retriesStopAtEitherBoundary() {
        #expect(RenewalExecutionPolicy.mayRetry(failures: 6, elapsed: .seconds(119)))
        #expect(!RenewalExecutionPolicy.mayRetry(failures: 7, elapsed: .seconds(1)))
        #expect(!RenewalExecutionPolicy.mayRetry(failures: 1, elapsed: .seconds(120)))
        #expect(RenewalExecutionPolicy.mayRetry(failures: 2, elapsed: .seconds(5), limit: 2))
        #expect(!RenewalExecutionPolicy.mayRetry(failures: 3, elapsed: .seconds(5), limit: 2))
    }

    @Test func preparationFailuresSurviveRelaunchAndRemainPerApp() throws {
        var budget = CellularPreparationFailures()
        let blocked = UUID()
        let next = UUID()
        let first = (0..<3).map { _ in budget.shouldDefer(blocked) }
        #expect(first == [true, true, true])
        var restored = try JSONDecoder().decode(CellularPreparationFailures.self, from: JSONEncoder().encode(budget))
        let exhausted = restored.shouldDefer(blocked)
        let available = restored.shouldDefer(next)
        #expect(!exhausted && available)
    }

    @Test func ordinaryWritesPrecedeSealInEveryMixedBatch() {
        for profile in [false, true] {
            for reinstall in [false, true] {
                for sealProfile in [false, true] {
                    let install = RenewalExecutionPolicy.shouldInstallFirst(
                        hasOrdinaryProfile: profile, hasOrdinaryReinstall: reinstall,
                        hasAnyProfile: profile || sealProfile
                    )
                    if profile { #expect(!install) }
                    else if reinstall { #expect(install) }
                    else { #expect(install == !sealProfile) }
                }
            }
        }
    }

    @Test func onlyRestoreCellularWhenRequestedByAnActiveAttempt() throws {
        func token(_ json: String) throws -> String? {
            try JSONDecoder().decode(CellularRestorationRecord.self, from: Data(json.utf8)).restorationToken
        }
        #expect(try token(#"{"token":"a","pending":[]}"#) == nil)
        #expect(try token(#"{"token":"a","needsCellularRestoration":false}"#) == nil)
        #expect(try token(#"{"token":"","needsCellularRestoration":true}"#) == nil)
        #expect(try token(#"{"token":"a","needsCellularRestoration":true}"#) == "a")
        #expect(try token(#"{"token":"a","attemptToken":"b","needsCellularRestoration":true}"#) == "b")
    }

    @Test func onlyConfirmedResultsAdvanceThePredictiveWindow() {
        let mixed = BatchRefreshResult(total: 4, succeeded: 1, failed: 1, needsAction: 1, awaitingConfirmation: 1)
        #expect(mixed.isBalanced)
        #expect(mixed.remaining == 3)
        #expect(mixed.shortcutSummary == "成功 1 个，失败 1 个，跳过 1 个，待确认 1 个。")
        #expect(!mixed.canAdvancePredictiveWindow)
        for other in [(1, 0, 0), (0, 1, 0), (0, 0, 1), (0, 0, 0)] {
            let partial = BatchRefreshResult(total: 2, succeeded: 1, failed: other.0,
                                              needsAction: other.1, awaitingConfirmation: other.2)
            #expect(!partial.canAdvancePredictiveWindow)
        }
        let done = BatchRefreshResult(total: 2, succeeded: 2, failed: 0, needsAction: 0, awaitingConfirmation: 0)
        #expect(done.canAdvancePredictiveWindow)
        #expect(!done.shortcutSummary.contains("待确认"))
    }
}
