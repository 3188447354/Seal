import Foundation
import Testing
@testable import Seal

@Suite("已安装页设备查询预算")
struct InstalledAppRefreshProbePolicyTests {
    @Test
    func recentRemovalDoesNotLetLocalRecoveryImmediatelyRestoreTheOldRow() async {
        let removed = RecentUninstalls()
        await removed.record("com.example.App", now: 10)
        let current = await removed.identifiers(now: 11)
        #expect(current == ["com.example.app"])
        let expired = await removed.identifiers(now: 10 + InstalledAppRefreshProbePolicy.postInstallVisibilityGrace)
        #expect(expired.isEmpty)
    }

    @Test
    func cellularInventoryProbeRequiresAnIdleForegroundAndAnExistingTunnel() {
        func allowed(candidates: Bool = true, foreground: Bool = true, busy: Bool = false, tunnel: Bool = true) -> Bool {
            InstalledAppRefreshProbePolicy.canProbeUnresolvedInventory(
                hasCandidates: candidates, foreground: foreground, busy: busy, hasTunnel: tunnel
            )
        }
        #expect(allowed())
        #expect(!allowed(candidates: false))
        #expect(!allowed(foreground: false))
        #expect(!allowed(busy: true))
        #expect(!allowed(tunnel: false))
    }

    @Test
    func refreshProbeFailsFastWithoutBorrowingInstallationBudget() {
        #expect(InstalledAppRefreshProbePolicy.timeoutSeconds == 2)
    }

    @Test
    func localSnapshotNeedsSealAsPositiveControl() {
        #expect(
            InstalledAppRefreshProbePolicy.hasPositiveControl(
                controlBundleIdentifier: "com.mjorb.seal.device",
                installedBundleIdentifiers: ["com.example.music"]
            ) == false
        )
        #expect(
            InstalledAppRefreshProbePolicy.hasPositiveControl(
                controlBundleIdentifier: "com.mjorb.seal.device",
                installedBundleIdentifiers: ["COM.MJORB.SEAL.DEVICE"]
            )
        )
    }

    @Test
    func acceptsNonemptyLaunchServicesSnapshotWhenItOmitsTheRunningApp() {
        #expect(
            InstalledAppRefreshProbePolicy.canUseLocalSnapshot(
                controlBundleIdentifier: "com.mjorb.seal.device",
                installedBundleIdentifiers: ["com.example.music"]
            )
        )
        #expect(
            InstalledAppRefreshProbePolicy.canUseLocalSnapshot(
                controlBundleIdentifier: "com.mjorb.seal.device",
                installedBundleIdentifiers: []
            ) == false
        )
    }

    @Test
    func newInstallIsProtectedFromAStaleInventory() {
        let installedAt = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(!InstalledAppRefreshProbePolicy.canReconcileAbsence(
            lastInstalledAt: installedAt, now: installedAt.addingTimeInterval(1)
        ))
        #expect(InstalledAppRefreshProbePolicy.canReconcileAbsence(
            lastInstalledAt: installedAt,
            now: installedAt.addingTimeInterval(InstalledAppRefreshProbePolicy.postInstallVisibilityGrace)
        ))
    }

    @Test
    func localSnapshotMatchesBundleIDsCaseInsensitively() {
        #expect(
            InstalledAppRefreshProbePolicy.contains(
                "com.example.music",
                in: ["COM.EXAMPLE.MUSIC"]
            )
        )
        #expect(
            InstalledAppRefreshProbePolicy.contains(
                "com.example.video",
                in: ["com.example.music"]
            ) == false
        )
    }
}
