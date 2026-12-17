import NetworkExtension
import Testing
@testable import Seal

struct SealTunnelPolicyTests {
    @Test
    func liveSwitchTracksSystemSession() {
        for state: NEVPNStatus in [.connected, .connecting, .reasserting] {
            #expect(SealTunnelPolicy.switchIsOn(state))
        }
        for state: NEVPNStatus in [.invalid, .disconnected, .disconnecting] {
            #expect(!SealTunnelPolicy.switchIsOn(state))
        }
    }

    @Test
    func neverStartsForIdleShortcutOrUnknownVPN() {
        for allowed in [false, true] {
            for work in [false, true] {
                for shortcut in [true, false] {
                    for other: Bool? in [false, true, nil] {
                        let starts = SealTunnelPolicy.mayStart(
                            allowed: allowed, work: work, shortcut: shortcut, otherVPN: other
                        )
                        #expect(starts == (allowed && work && !shortcut && other == false))
                    }
                }
            }
        }
    }

    @Test
    func shortcutStopIsLimitedToCurrentSession() {
        let now = ContinuousClock.now
        var policy = SealTunnelPolicy(owner: .manual)
        policy.expectShortcutStop(now: now)
        let expectedStop = policy.sessionEnded(requestedStop: false, shortcut: false, now: now.advanced(by: .seconds(1)))
        #expect(!expectedStop)
        #expect(policy.owner == .none)
        policy.owner = .manual
        let newSession = policy.sessionEnded(requestedStop: false, shortcut: false, now: now.advanced(by: .seconds(2)))
        #expect(newSession)
        policy.owner = .automatic
        policy.expectShortcutStop(now: now)
        let expired = policy.sessionEnded(requestedStop: false, shortcut: false, now: now.advanced(by: .seconds(16)))
        #expect(expired)
        policy.owner = .manual
        let inProgress = policy.sessionEnded(requestedStop: false, shortcut: true, now: now)
        #expect(!inProgress)
    }

    @Test
    func lastTaskReleasesOnlyAutomaticSessionUnlessStopRequested() {
        for owner: SealTunnelPolicy.Owner in [.none, .manual, .automatic] {
            let policy = SealTunnelPolicy(owner: owner)
            #expect(!policy.shouldRelease(busy: true, requestedStop: false))
            #expect(!policy.shouldRelease(busy: true, requestedStop: true))
            #expect(policy.shouldRelease(busy: false, requestedStop: false) == (owner == .automatic))
            #expect(policy.shouldRelease(busy: false, requestedStop: true))
        }
    }
}
