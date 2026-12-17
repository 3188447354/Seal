import Foundation
import Testing
@testable import Seal

@Suite("Apple ID 总览同步范围")
struct ApplePortalInventoryRefreshTests {
    @Test
    func summaryRefreshUsesOneCompleteInventoryScope() {
        let scope = ApplePortalInventoryService.FetchScope.all

        #expect(scope.includesAppIDs)
        #expect(scope.includesCertificates)
    }
}

@Suite("Apple ID 分项缓存与并发刷新")
struct ApplePortalInventoryFreshnessTests {
    private let id = UUID()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func inventory(team: String = "A", age: TimeInterval = 0) -> ApplePortalInventory {
        ApplePortalInventory(
            accountID: id, teamID: team, teamName: team, appIDs: [], certificates: [],
            fetchedAt: now.addingTimeInterval(-age)
        )
    }

    @Test
    func appIDReadsDoNotExtendCertificateLifetime() {
        let old = inventory(age: 300).mergingUnrequestedData(from: nil, scope: .certificates)
        #expect(!old.hasAppIDInventory)
        #expect(old.hasRecentCertificates(at: now.addingTimeInterval(-1)))
        let updated = inventory().mergingUnrequestedData(from: old, scope: .appIDs)
        #expect(updated.hasAppIDInventory)
        #expect(updated.appIDsFetchedAt == now)
        #expect(!updated.hasRecentCertificates(at: now))
        #expect(updated.certificatesFetchedAt == old.fetchedAt)
    }

    @Test
    func emptyResultAndZeroQuotaReplaceOldValues() {
        let old = ApplePortalInventory(
            accountID: id, teamID: "A", teamName: "A",
            appIDs: [.init(identifier: "1", name: "One", bundleIdentifier: "com.example.one",
                           appIDExpirationDate: nil, provisioningProfileName: nil,
                           provisioningProfileExpirationDate: nil, provisioningProfileState: .unavailable)],
            certificates: [], fetchedAt: now.addingTimeInterval(-30),
            appIDQuota: .init(returnedCount: 1, maxQuantity: 10, availableQuantity: 9)
        )
        var response = inventory()
        response.appIDQuota = .init(returnedCount: 0, maxQuantity: 10, availableQuantity: 0)
        let updated = response.mergingUnrequestedData(from: old, scope: .appIDs)
        #expect(updated.usedBundleIDCount == 0)
        #expect(updated.appIDQuota?.availableQuantity == 0)
        let later = inventory().mergingUnrequestedData(from: updated, scope: .certificates)
        #expect(later.appIDQuota == updated.appIDQuota)
        #expect(later.appIDsFetchedAt == updated.appIDsFetchedAt)
        #expect(inventory().mergingUnrequestedData(from: later, scope: .appIDs).appIDQuota == nil)
    }

    @Test
    func legacyCacheIsDisplayOnlyAndCannotCrossTeams() throws {
        var legacy = inventory(age: 15)
        legacy.appIDQuota = .init(returnedCount: 2, maxQuantity: 10, availableQuantity: 8)
        let saved = try JSONEncoder().encode(legacy)
        let restored = try JSONDecoder().decode(ApplePortalInventory.self, from: saved)
        #expect(restored.hasAppIDInventory)
        #expect(!restored.hasRecentCertificates(at: now))
        let same = inventory().mergingUnrequestedData(from: restored, scope: .certificates)
        #expect(same.appIDQuota == legacy.appIDQuota)
        #expect(same.appIDsFetchedAt == nil)
        let other = inventory(team: "B").mergingUnrequestedData(from: same, scope: .certificates)
        #expect(!other.hasAppIDInventory)
        #expect(other.appIDQuota == nil)
    }

    @MainActor
    @Test
    func requestsJoinOnlyWhenCoveredAndReadAgainAfterSigning() async {
        typealias Scope = ApplePortalInventoryService.FetchScope
        let cases: [(Scope, Scope, Bool, [Scope])] = [
            (.all, .appIDs, false, [.all]),
            (.appIDs, .appIDs, false, [.appIDs]),
            (.certificates, .appIDs, false, [.certificates, .appIDs]),
            (.appIDs, .all, false, [.appIDs, .certificates]),
            (.all, .appIDs, true, [.all, .appIDs])
        ]
        for (first, next, force, expected) in cases {
            let queue = ApplePortalInventoryRefreshQueue()
            var calls: [Scope] = []
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (waiting, release) = AsyncStream<Void>.makeStream()
            let task = Task { @MainActor in
                await queue.refresh(accountID: id, scope: first) { scope, _ in
                    calls.append(scope)
                    signal.finish()
                    for await _ in waiting {}
                }
            }
            for await _ in started {}
            Task { @MainActor in release.finish() }
            await queue.refresh(accountID: id, scope: next, afterCurrent: force) { scope, _ in
                calls.append(scope)
            }
            await task.value
            #expect(calls == expected)
        }
    }

    @MainActor
    @Test
    func refreshAfterQuotaPublicationIsNotSwallowedByCertificateRead() async {
        let queue = ApplePortalInventoryRefreshQueue()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await queue.refresh(accountID: id, scope: .all) { _, ticket in
                queue.didPublishAppIDs(ticket)
                signal.finish()
                for await _ in waiting {}
            }
        }
        for await _ in started {}
        Task { @MainActor in release.finish() }
        var refreshed = false
        await queue.refresh(accountID: id, scope: .appIDs) { scope, _ in
            refreshed = scope == .appIDs
        }
        await task.value
        #expect(refreshed)
    }

    @MainActor
    @Test
    func invalidatedReadCannotPublish() async {
        let queue = ApplePortalInventoryRefreshQueue()
        await queue.refresh(accountID: id, scope: .all) { _, ticket in
            queue.invalidate(id)
            #expect(!queue.accepts(ticket))
        }
        await queue.refresh(accountID: id, scope: .appIDs) { _, ticket in
            #expect(queue.accepts(ticket))
        }
    }

    @MainActor
    @Test
    func batchTriggersOneReadPerChangedAccountAfterRelease() throws {
        let coordinator = OperationCoordinator()
        var reads: [UUID] = []
        coordinator.onSignedAppIDsChanged = { reads.append($0) }
        let lease = try #require(coordinator.begin(.renewing))
        let other = UUID()
        coordinator.didSignApp(accountID: id)
        coordinator.didSignApp(accountID: id)
        coordinator.didSignApp(accountID: other)
        #expect(reads.isEmpty)
        coordinator.end(lease)
        #expect(reads.count == 2)
        #expect(Set(reads) == [id, other])
    }
}
