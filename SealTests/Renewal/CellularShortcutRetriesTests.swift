import Testing
@testable import Seal

struct CellularShortcutRetriesTests {
    @Test func consecutiveStallsStopAfterThreeRetries() {
        var budget = CellularShortcutRetries(token: "A")
        let decisions = (0..<4).map { _ in budget.allowRetry(token: "A") }
        #expect(decisions == [true, true, true, false])
        budget.reset(token: "A")
        let next = budget.allowRetry(token: "A")
        #expect(next)
    }

    @Test func restoredRoundIgnoresOtherRounds() {
        var budget = CellularShortcutRetries()
        let first = budget.allowRetry(token: "A")
        let stale = budget.allowRetry(token: "B")
        #expect(first && !stale)
        budget.reset(token: "B")
        let decisions = (0..<3).map { _ in budget.allowRetry(token: "A") }
        #expect(decisions == [true, true, false])
    }
}
