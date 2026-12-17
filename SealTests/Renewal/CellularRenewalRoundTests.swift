import Foundation
import Testing
@testable import Seal

struct CellularRenewalRoundTests {
    @Test
    func selectedRetryRequiresMatchingInspectionAndCanOnlyStartOnce() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let requestID = UUID()
        let ids = [UUID(), UUID()]
        var request = RenewalShortcutHandoff(id: requestID, appIDs: ids, createdAt: now)
        #expect(request.claim(now: now) == false)
        #expect(request.inspect(nil, now: now) == false)
        #expect(request.inspect(UUID(), now: now) == false)
        #expect(request.inspect(requestID, now: now) == true)
        #expect(request.inspect(requestID, now: now) == false)
        let data = try JSONEncoder().encode(request)
        var restored = try JSONDecoder().decode(RenewalShortcutHandoff.self, from: data)
        #expect(restored.claim(now: now.addingTimeInterval(10)) == true)
        #expect(restored.appIDs == ids)
        #expect(restored.claim(now: now.addingTimeInterval(11)) == false)
        let consumed = try JSONEncoder().encode(restored)
        var restarted = try JSONDecoder().decode(RenewalShortcutHandoff.self, from: consumed)
        #expect(restarted.claim(now: now.addingTimeInterval(12)) == false)
    }

    @Test
    func expiredAndEmptySelectionsNeverBecomeAllApps() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let id = UUID()
        var empty = RenewalShortcutHandoff(id: id, appIDs: [], createdAt: now)
        #expect(empty.inspect(id, now: now) == false)
        #expect(empty.claim(now: now) == false)
        var late = RenewalShortcutHandoff(id: id, appIDs: [UUID()], createdAt: now)
        #expect(late.inspect(id, now: now.addingTimeInterval(60)) == false)
        #expect(late.inspect(id, now: now.addingTimeInterval(59)) == true)
        #expect(late.claim(now: now.addingTimeInterval(90)) == false)
    }

    @Test
    func fullRenewalStillAcceptsTheShortcutWithoutInput() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var all = RenewalShortcutHandoff(id: UUID(), appIDs: nil, createdAt: now)
        #expect(all.inspect(nil, now: now) == true)
        #expect(all.claim(now: now) == true)
        #expect(all.appIDs == nil)
    }

    @Test
    func sealOnlyPreparationNeverOvertakesUnfinishedOrdinaryApps() {
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: false, flushPrepared: true) == "prepare")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: true, flushPrepared: true) == "restore")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 2,
            hasOrdinaryReady: true, needsRestoration: false, flushPrepared: true) == "write")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: false, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: true, flushPrepared: false) == "write")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: false, readyCount: 0,
            hasOrdinaryReady: false, needsRestoration: false, flushPrepared: false) == "done")
    }

    @Test
    func aNewRoundNeverAcceptsAnOlderRoundsCompletion() {
        let current = CellularRenewalRoundIdentity(token: "new-round", attemptToken: nil)
        #expect(current.accepts(current))
        #expect(!current.accepts(.init(token: "old-round", attemptToken: nil)))
        #expect(!current.accepts(.init(token: "new-round", attemptToken: "old-attempt")))
    }

    @Test
    func legacyJournalsWithoutAttemptTokenKeepTheirIdentity() throws {
        let data = Data(#"{"token":"legacy-round","prepared":[]}"#.utf8)
        let identity = try JSONDecoder().decode(CellularRenewalRoundIdentity.self, from: data)
        #expect(identity.activeToken == "legacy-round")
        #expect(identity.accepts(.init(token: "legacy-round", attemptToken: nil)))
    }
}
