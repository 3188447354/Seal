import Foundation
import Testing
@testable import Seal

struct SealUsageStatisticsTests {
    private actor Sink {
        var calls: [(SealUsageStatistics.Report, Bool)] = []
        func append(_ report: SealUsageStatistics.Report, first: Bool, succeed: Bool = true) -> Bool {
            calls.append((report, first))
            return succeed
        }
    }

    @Test func onlyAskAfterForegroundSetupAndNeverReAskAfterChoice() {
        for choice in [SealUsageConsent.declined, .undecided, .allowed] {
            #expect(choice.action(available: false, foreground: true, idle: true, details: false) == .none)
            #expect(choice.action(available: true, foreground: false, idle: true, details: false) == .none)
        }
        #expect(SealUsageConsent.undecided.action(available: true, foreground: true, idle: false, details: false) == .none)
        #expect(SealUsageConsent.undecided.action(available: true, foreground: true, idle: true, details: false) == .ask)
        #expect(SealUsageConsent.undecided.action(available: true, foreground: true, idle: true, details: true) == .details)
        #expect(SealUsageConsent.declined.action(available: true, foreground: true, idle: true, details: true) == .none)
        #expect(SealUsageConsent.allowed.action(available: true, foreground: true, idle: true, details: false) == .report)
    }

    @Test func analyticsSwitchReflectsSavedChoiceAndNeverOptsInOnRead() throws {
        #expect(SealUsageConsent.key == "seal.usage.consent.v1")
        for raw in ["undecided", "declined", "allowed"] {
            var choice = try #require(SealUsageConsent(rawValue: raw))
            #expect(choice.isSharing == (raw == "allowed"))
            #expect(choice.rawValue == raw)
            choice.isSharing = true
            #expect(choice.action(available: true, foreground: true, idle: false, details: false) == .report)
            choice.isSharing = false
            #expect(choice == .declined)
            #expect(choice.action(available: true, foreground: true, idle: true, details: false) == .none)
        }
    }

    @Test func privacyDetailsExplainTheReportBeforeAndAfterConsent() {
        #expect(SealUsageConsent.title == "共享分析")
        let notice = SealUsageConsent.details
        for field in ["使用日期", "Seal 版本", "iOS 主版本", "签名方式", "安装标识", "180 天", SealUsageConsent.title] {
            #expect(notice.contains(field))
        }
    }

    @Test func noConsentCreatesNoFilesAndSendsNothing() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = Sink()
        await SealUsageStatistics(directory: folder).record(version: "1.0", system: 18, signing: .unknown,
            allowed: { false }, send: { await sink.append($0, first: $1) })
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await sink.calls.isEmpty)
    }

    @Test func retriesKeepIdentityAndUpdatesDoNotDuplicateActivation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = Sink()
        let midnight = Date(timeIntervalSince1970: 20_000 * 86400 - 8 * 3600)
        let yesterday = midnight.addingTimeInterval(-1)
        let stats = SealUsageStatistics(directory: folder)
        await stats.record(now: yesterday, version: "1.0", system: 18, signing: .account,
            allowed: { true }, send: { await sink.append($0, first: $1, succeed: false) })
        for (time, allow) in [(yesterday, true), (yesterday, true), (midnight, false), (midnight, true)] {
            await SealUsageStatistics(directory: folder).record(now: time, version: "1.1", system: 18,
                signing: .certificate, allowed: { allow }, send: { await sink.append($0, first: $1) })
        }
        let calls = await sink.calls
        #expect(calls.map { $0.1 } == [true, true, false])
        #expect(calls.map { $0.0.day } == [19999, 19999, 20000])
        #expect(Set(calls.map { $0.0.installation }).count == 1)
        let report = try #require(calls.last?.0)
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        #expect(Set(fields.keys) == ["installation", "version", "day", "system", "signing"])
    }

    @Test func simultaneousForegroundEventsOnlySendOnce() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = Sink()
        let stats = SealUsageStatistics(directory: folder)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await stats.record(version: "1.1", system: 17, signing: .account,
                        allowed: { true }, send: { await sink.append($0, first: $1) })
                }
            }
        }
        #expect(await sink.calls.count == 1)
    }
}

struct SealLaunchPromptTests {
    @Test func launchOrderAndInterruptions() {
        func next(_ finished: Bool = false, mandatory: Bool = false, incoming: Bool = false,
                  network: Bool = false, vpn: Bool = false, notifications: Bool = false,
                  welcome: Bool = false, guiding: Bool = false, resume: Bool = false,
                  integrity: Bool = false, update: Bool = false, announcement: Bool = false) -> SealLaunchPrompt? {
            SealLaunchPrompt.next(mandatory: mandatory, incoming: incoming, finished: finished,
                                  network: network, vpn: vpn, notifications: notifications,
                                  welcome: welcome, guiding: guiding, resume: resume,
                                  integrity: integrity, update: update, announcement: announcement)
        }
        #expect(next(mandatory: true, incoming: true, network: true) == .update)
        #expect(next(incoming: true, vpn: true) == nil)
        #expect(next(network: true, vpn: true, notifications: true) == .network)
        #expect(next(vpn: true, notifications: true) == .vpn)
        #expect(next(notifications: true, welcome: true) == .notifications)
        #expect(next() == .finish)
        #expect(next(true, welcome: true, integrity: true) == .welcome)
        #expect(next(true, guiding: true, resume: true, update: true) == .guide)
        #expect(next(true, guiding: true, announcement: true) == nil)
        #expect(next(true, integrity: true, update: true) == .integrity)
        #expect(next(true, update: true, announcement: true) == .update)
        #expect(next(true, announcement: true) == .announcement)
        #expect(next(true) == nil)
    }
}
