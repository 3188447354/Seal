import CryptoKit
import Foundation
import Testing
@testable import Seal

struct AutomaticRenewalShortcutImportTests {
    @Test
    func signedCopiesHaveDistinctSuccessCancelAndErrorRoutes() throws {
        let primary = SealShortcutCallback.scheme(for: "com.mjorb.seal")
        let other = SealShortcutCallback.scheme(for: "com.mjorb.seal.Second")
        #expect(primary != other)
        let legacy = ["seal", primary, "com-mjorb-seal-Second"]
        #expect(SealShortcutCallback.resolve(identifier: "com.mjorb.seal.Second", registered: legacy)
                == "com-mjorb-seal-second")
        #expect(SealShortcutCallback.resolve(identifier: "com.mjorb.seal.Second", registered: legacy + [other])
                == other)
        #expect(SealShortcutCallback.resolve(identifier: "com.mjorb.seal", registered: legacy) == primary)
        var types: [[String: Any]] = [["CFBundleURLSchemes": ["seal", "other", primary]]]
        for _ in 0..<2 { SealShortcutCallback.rewrite(&types, for: "com.mjorb.seal.Second") }
        #expect(types[0]["CFBundleURLSchemes"] as? [String] == ["seal", "other", other])
        let id = UUID()
        let url = try #require(AutomaticRenewalShortcut.runURL(id: id, includesRequestID: true, callbackScheme: other))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.first { $0.name == "text" }?.value == id.uuidString)
        for outcome in AutomaticRenewalShortcut.Outcome.allCases {
            let item = try #require(items.first { $0.name == "x-" + outcome.rawValue })
            #expect(item.value == "\(other)://renew-shortcut-result?id=\(id.uuidString)&outcome=\(outcome.rawValue)")
        }
    }

    @Test(arguments: [0, 1, 2])
    func onlyUsesCurrentOrOriginalBundledWorkflow(available: Int) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "org.example.seal"
        let current = original + ".TEAM000001"
        let identifiers = [original + ".TEAM000002", original, current]
        for identifier in identifiers.prefix(available + 1) {
            let hash = SHA256.hash(data: Data(identifier.lowercased().utf8))
                .map { String(format: "%02x", $0) }.joined()
            let folder = root.appending(path: "RenewalShortcuts/\(hash)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(identifier.utf8).write(to: folder.appending(path: "Seal 自动续签.shortcut"))
        }
        let info = ["CFBundleIdentifier": current, "SealOriginalBundleIdentifier": original]
        try PropertyListEncoder().encode(info).write(to: root.appending(path: "Info.plist"))
        let bundle = try #require(Bundle(url: root))
        let file = AutomaticRenewalShortcut.bundledFile(in: bundle)
        if available == 0 {
            #expect(file == nil)
        } else {
            let contents = try Data(contentsOf: #require(file))
            #expect(contents == Data(identifiers[available].utf8))
        }
    }

    @Test(arguments: ["SealRenewal.shortcut", "Seal 自动续签.shortcut", "Seal Φç¬σè¿τ╗¡τ¡╛.shortcut"])
    func preservesNameAndBytesWhenSharing(filename: String) throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appending(path: "Seal.bundle")
        let original = "com.mjorb.seal"
        let hash = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = root.appending(path: "RenewalShortcuts/\(hash)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = Data("AEA1-sample".utf8)
        try data.write(to: folder.appending(path: filename))
        let info = ["CFBundleIdentifier": original + ".OTHER", "SealOriginalBundleIdentifier": original]
        try PropertyListEncoder().encode(info).write(to: root.appending(path: "Info.plist"))
        let bundle = try #require(Bundle(url: root))
        let file = try #require(try AutomaticRenewalShortcut.prepareShareFile(in: bundle, temporaryDirectory: temp))
        #expect(file.lastPathComponent == "Seal 自动续签.shortcut")
        #expect(try Data(contentsOf: file) == data)
    }

    @Test
    func obsoleteShortcutSettingIsIgnoredWithoutBreakingPurchase() throws {
        let json = #"{"schemaVersion":1,"announcements":[],"links":{"shortcut":false,"certificatePurchase":"https://example.org/cert"}}"#
        let config = try JSONDecoder().decode(SealClientConfiguration.self, from: Data(json.utf8))
        #expect(config.certificatePurchaseURL?.absoluteString == "https://example.org/cert")
    }
}

struct ShortcutVPNRunTests {
    @Test
    func editorOpensExactShortcutWithoutStartingWork() throws {
        let url = try #require(AutomaticRenewalShortcut.editorURL)
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "shortcuts")
        #expect(parts.host == "open-shortcut")
        #expect(parts.queryItems == [URLQueryItem(name: "name", value: AutomaticRenewalShortcut.name)])
    }

    @Test(arguments: [true, false])
    func overlappingEmptyPreflightPreservesOnlyOriginalDecision(enabled: Bool) {
        var run = ShortcutVPNRun()
        let original = run.prepare(hasWork: true, active: [], firstUse: false, mode: enabled ? "disconnect" : "keep")
        run.observedConnectAction(original)
        let empty = run.prepare(hasWork: false, active: [], firstUse: false, mode: "disconnect")
        #expect(!run.shouldConnect(empty))
        run.finish(empty, verified: true)
        let ignored = run.consumePlan(empty)
        #expect(ignored == .expired)
        run.finish(original, verified: true)
        let result = run.consumePlan(original)
        #expect(result == (enabled ? .disconnect : .disabled))
        let repeated = run.consumePlan(original)
        #expect(repeated == .expired)
    }

    @Test(arguments: [true, false])
    func singleAppWithoutVPNConnectsBeforeClaimingOnlyThatApp(disconnect: Bool) throws {
        let now = Date()
        let appID = UUID()
        var request = RenewalShortcutHandoff(id: UUID(), appIDs: [appID], createdAt: now)
        let url = try #require(AutomaticRenewalShortcut.runURL(id: request.id, includesRequestID: true))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let token = try #require(items.first { $0.name == "text" }?.value)
        let inspected = request.inspect(UUID(uuidString: token), now: now)
        #expect(inspected)
        var run = ShortcutVPNRun()
        let ticket = run.prepare(hasWork: inspected, active: [], firstUse: false,
                                 mode: disconnect ? "disconnect" : "keep")
        #expect(run.shouldConnect(ticket))
        run.observedConnectAction(ticket)
        let started = request.claim(now: now.addingTimeInterval(5))
        #expect(started)
        #expect(request.appIDs == [appID])
        run.finish(ticket, verified: started)
        let result = run.consumePlan(ticket)
        #expect(result == (disconnect ? .disconnect : .disabled))
    }

    @Test
    func managedRunsConnectTheSelectedVPNBeforeDisconnecting() {
        let states: [Set<String>?] = [nil, [], ["existing"], ["existing", "other"]]
        for active in states {
            for first in [false, true] {
                for enabled in [false, true] {
                    for success in [false, true] {
                        var run = ShortcutVPNRun()
                        let id = run.prepare(hasWork: true, active: active, firstUse: first,
                                             mode: enabled ? "disconnect" : "keep")
                        #expect(run.shouldConnect(id) == (enabled || active?.isEmpty == true))
                        if run.shouldConnect(id) { run.observedConnectAction(id) }
                        run.finish(id, verified: success)
                        let result = run.consumePlan(id)
                        #expect((result == .disconnect) == (enabled && success))
                        let replay = run.consumePlan(id)
                        #expect(replay == .expired)
                    }
                }
            }
        }
    }

    @Test
    func unrelatedOrUnfinishedRunsNeverDisconnect() {
        var run = ShortcutVPNRun()
        let old = run.prepare(hasWork: true, active: [], firstUse: false, mode: "disconnect")
        run.observedConnectAction(old)
        run.finish(old, verified: true)
        let current = run.prepare(hasWork: true, active: ["other"], firstUse: false, mode: "disconnect")
        run.observedConnectAction(old)
        let stale = run.consumePlan(old)
        #expect(stale == .expired)
        run.finish(current, verified: true)
        let missingAction = run.consumePlan(current)
        #expect(missingAction == .noConnection)
        let empty = run.prepare(hasWork: false, active: [], firstUse: true, mode: "disconnect")
        #expect(!run.shouldConnect(empty))
        run.observedConnectAction(empty)
        run.finish(empty, verified: true)
        let skipped = run.consumePlan(empty)
        #expect(skipped == .noConnection)
        let unknown = run.prepare(hasWork: true, active: [], firstUse: true, mode: "unknown")
        run.observedConnectAction(unknown)
        run.finish(unknown, verified: true)
        let disabled = run.consumePlan(unknown)
        #expect(disabled == .disabled)
    }

    @Test
    func disconnectDependsOnlyOnTheSwitchAndVerifiedSuccessForThisRun() {
        for active: Set<String>? in [nil, [], ["vpn"], ["vpn", "device"]] {
            for first in [true, false] {
                for enabled in [true, false] {
                    for success in [true, false] {
                        var run = ShortcutVPNRun()
                        let id = run.prepare(hasWork: true, active: active, firstUse: first)
                        #expect(run.shouldConnect(id) == (first || active?.isEmpty == true))
                        run.finish(id, verified: success)
                        let decision = run.consume(id, disconnect: enabled)
                        #expect(decision == (success && enabled))
                        let replay = run.consume(id, disconnect: true)
                        #expect(!replay)
                    }
                }
            }
        }
    }

    @Test
    func noWorkCancelledAndSupersededRunsCannotDisconnect() {
        var run = ShortcutVPNRun()
        let empty = run.prepare(hasWork: false, active: [], firstUse: true)
        #expect(!run.shouldConnect(empty))
        run.finish(empty, verified: false)
        let noWork = run.consume(empty, disconnect: true)
        #expect(!noWork)
        let late = run.prepare(hasWork: false, active: ["vpn"], firstUse: false)
        run.finish(late, verified: true)
        let completedAfterLoading = run.consume(late, disconnect: true)
        #expect(completedAfterLoading)
        let previous = run.prepare(hasWork: true, active: [], firstUse: true)
        run.finish(previous, verified: true)
        let current = run.prepare(hasWork: true, active: ["vpn"], firstUse: false)
        let stale = run.consume(previous, disconnect: true)
        #expect(!stale)
        run.finish(previous, verified: true)
        let cancelled = run.consume(current, disconnect: true)
        #expect(!cancelled)
    }

    @Test
    func requireEveryRenewalToBeVerified() {
        func approved(_ total: Int, _ ok: Int, _ failed: Int, _ skipped: Int, _ pending: Int) -> Bool {
            BatchRefreshResult(total: total, succeeded: ok, failed: failed, needsAction: skipped,
                               awaitingConfirmation: pending).allShortcutItemsVerified
        }
        #expect(approved(3, 3, 0, 0, 0))
        #expect(!approved(0, 0, 0, 0, 0))
        #expect(!approved(3, 2, 1, 0, 0))
        #expect(!approved(3, 2, 0, 1, 0))
        #expect(!approved(3, 2, 0, 0, 1))
        #expect(!approved(3, 3, 0, 0, 1))
    }
}

struct InstallationVPNRunTests {
    @Test
    func directWiFiRenewalNeverLaunchesCleanupButAnswersAnExistingRequest() {
        // Includes fallback to a full reinstall. The operation, not the signing strategy, decides.
        #expect(InstallationVPNRun.completion(hasRequest: false, isRenewal: true) == .stayInSeal)
        #expect(InstallationVPNRun.completion(hasRequest: false, isRenewal: false) == .checkWiFiCleanup)
        for renewal in [true, false] {
            #expect(InstallationVPNRun.completion(hasRequest: true, isRenewal: renewal) == .answerExisting)
        }
    }

    @Test
    func newTunnelEvidenceIsObservationalUnlessExplicitlyTesting() {
        typealias Mode = InstallationVPNRun.RestoreMode
        for kind in [CellularTunnelEvidence.Kind.shared, .dedicated, .unknown, .changed] {
            for legacy in [true, false] {
                let baseline = legacy && kind != .changed
                #expect(Mode.compatibility.permits(kind, legacy: legacy) == baseline)
                #expect(Mode.observe.permits(kind, legacy: legacy) == baseline)
                #expect(Mode.trial.permits(kind, legacy: legacy) == (baseline || kind == .shared))
            }
        }
    }

    @Test(arguments: ["install-connect", "install-keep"])
    func disconnectRequiresConfirmedRestorationOfThisRequest(ticket: String) {
        let id = UUID(), app = UUID()
        var run = InstallationVPNRun(id: id, appID: app, path: .cellular)
        run.requestedPause(request: id, evidence: nil)
        run.finish(app: app, installed: true, cancelled: false)
        run.confirmRestoration(request: UUID())
        #expect(run.restorationPending)
        #expect(!run.shouldDisconnect(request: id, mode: "disconnect", ticket: ticket))
        var timeout = run
        let expiredDecision = timeout.consume(request: id, mode: "disconnect", ticket: ticket)
        #expect(!expiredDecision)
        timeout.confirmRestoration(request: id)
        #expect(!timeout.shouldDisconnect(request: id, mode: "disconnect", ticket: ticket))
        run.confirmRestoration(request: id)
        #expect(!run.restorationPending)
        #expect(!run.shouldDisconnect(request: id, mode: "keep", ticket: ticket))
        #expect(run.shouldDisconnect(request: id, mode: "disconnect", ticket: ticket))
    }

    @Test
    func onlyObservedSharedRouteQualifiesForDataRestoration() {
        let shared = (host: "172.19.0.1", mask: "255.255.255.252")
        let local = (host: "10.7.1.1", mask: "255.255.255.255")
        #expect(DeviceTunnelLink.matchesSharedCellularTunnel([shared], dedicatedRoute: false))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([], dedicatedRoute: false))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([shared], dedicatedRoute: true))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([local], dedicatedRoute: true))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([shared, local], dedicatedRoute: false))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([("198.18.0.1", shared.mask)], dedicatedRoute: false))
        #expect(!DeviceTunnelLink.matchesSharedCellularTunnel([(shared.host, local.mask)], dedicatedRoute: false))
    }

    @Test(arguments: ["keep", "disconnect"])
    func earlyCellularRestoreDoesNotAuthorizeDisconnect(mode: String) {
        let id = UUID(), app = UUID()
        var run = InstallationVPNRun(id: id, appID: app, path: .cellular)
        run.receivedPlan = true
        run.supportsResultCheck = true
        let submitted = run.startedAt + .seconds(45)
        func release(_ seconds: Int) -> Bool {
            run.releaseCellularIfStalled(request: id, app: app, submittedAt: submitted,
                                          sharedTunnel: true, now: submitted + .seconds(seconds))
        }
        #expect(!release(12))
        run.requestedPause(request: id, evidence: nil)
        #expect(!release(11))
        #expect(release(12))
        #expect(!release(13))
        #expect(run.verified == nil)
        #expect(!run.shouldDisconnect(request: id, mode: mode, ticket: "install-connect"))
        run.finish(app: app, installed: true, cancelled: false)
        #expect(!run.shouldDisconnect(request: id, mode: mode, ticket: "install-connect"))
        run.confirmRestoration(request: id)
        let disconnect = run.consume(request: id, mode: mode, ticket: "install-connect")
        #expect(disconnect == (mode == "disconnect"))
    }

    @Test
    func excludesUnrelatedAndCompletedInstallationsFromEarlyRestore() {
        let id = UUID(), app = UUID()
        for path in [InstallationVPNRun.Path.cellular, .wifi, .cleanup] {
            var run = InstallationVPNRun(id: id, appID: app, path: path)
            run.requestedPause(request: id, evidence: nil)
            let issued = run.startedAt
            func release(_ request: UUID, _ target: UUID, _ at: ContinuousClock.Instant, shared: Bool = true) -> Bool {
                run.releaseCellularIfStalled(request: request, app: target, submittedAt: at,
                                              sharedTunnel: shared, now: issued + .seconds(60))
            }
            #expect(!release(id, app, issued))
            run.receivedPlan = true
            #expect(!release(id, app, issued))
            run.supportsResultCheck = true
            #expect(!release(id, app, issued, shared: false))
            #expect(!release(UUID(), app, issued))
            #expect(!release(id, UUID(), issued))
            #expect(!release(id, app, issued - .seconds(1)))
            if path != .cellular { #expect(!release(id, app, issued)) }
            run.finish(app: app, installed: false, cancelled: true)
            #expect(!release(id, app, issued))
            #expect(!run.releasedCellularEarly)
        }
    }

    @Test
    func anEarlyReturnPreventsALateDisconnect() {
        let id = UUID(), app = UUID()
        var run = InstallationVPNRun(id: id, appID: app, path: .wifi)
        run.markReturned()
        run.finish(app: app, installed: true, cancelled: false)
        #expect(run.verified == false)
        let decision = run.consume(request: id, mode: "disconnect", ticket: "install-connect")
        #expect(!decision)
    }

    @Test
    func eachInstallChecksTheSwitchExactlyOnce() {
        for mode in ["disconnect", "keep"] {
            let id = UUID(), app = UUID()
            var run = InstallationVPNRun(id: id, appID: app, path: .cellular)
            run.finish(app: app, installed: true, cancelled: false)
            let stale = run.consume(request: UUID(), mode: mode, ticket: "install-connect")
            let first = run.consume(request: id, mode: mode, ticket: "install-connect")
            let second = run.consume(request: id, mode: "disconnect", ticket: "install-connect")
            #expect(!stale)
            #expect(first == (mode == "disconnect"))
            #expect(!second)
        }
    }

    @Test
    func onlyVerifiedCurrentInstallMayDisconnect() {
        for path in [InstallationVPNRun.Path.wifi, .cellular] {
            let id = UUID(), app = UUID()
            var run = InstallationVPNRun(id: id, appID: app, path: path)
            run.finish(app: UUID(), installed: true, cancelled: false)
            #expect(run.verified == nil)
            #expect(!run.shouldDisconnect(request: id, mode: "disconnect", ticket: "install-connect"))
            run.finish(app: app, installed: true, cancelled: false)
            for ticket in ["install-connect", "install-keep"] {
                #expect(run.shouldDisconnect(request: id, mode: "disconnect", ticket: ticket))
                #expect(!run.shouldDisconnect(request: id, mode: "keep", ticket: ticket))
                #expect(!run.shouldDisconnect(request: id, mode: "", ticket: ticket))
                #expect(!run.shouldDisconnect(request: UUID(), mode: "disconnect", ticket: ticket))
            }
            for ticket in ["install-internal", "install-cleanup", ""] {
                #expect(!run.shouldDisconnect(request: id, mode: "disconnect", ticket: ticket))
            }
        }
    }

    @Test
    func failedOrCancelledInstallCannotBeOverriddenByLateSuccess() {
        for cancelled in [true, false] {
            let id = UUID(), app = UUID()
            var run = InstallationVPNRun(id: id, appID: app, path: .cellular)
            run.finish(app: app, installed: cancelled, cancelled: cancelled)
            run.finish(app: app, installed: true, cancelled: false)
            #expect(run.verified == false)
            #expect(!run.shouldDisconnect(request: id, mode: "disconnect", ticket: "install-connect"))
        }
    }

    @Test
    func previouslyConnectedWiFiUsesOnlyItsOwnCleanupTicket() {
        let id = UUID(), app = UUID()
        var run = InstallationVPNRun(id: id, appID: app, path: .cleanup)
        run.finish(app: app, installed: true, cancelled: false)
        #expect(run.shouldDisconnect(request: id, mode: "disconnect", ticket: "install-cleanup"))
        #expect(!run.shouldDisconnect(request: id, mode: "keep", ticket: "install-cleanup"))
        #expect(!run.shouldDisconnect(request: id, mode: "disconnect", ticket: "install-connect"))
    }
}
