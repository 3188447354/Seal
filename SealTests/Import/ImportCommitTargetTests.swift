import Foundation
import Testing
@testable import Seal

struct ImportCommitTargetTests {
    @Test func manualVersionChangesOfferCopyOnlyForTheRunningSeal() {
        let changes: [VersionCheckResult] = [
            .upgrade(oldVersion: "1", newVersion: "2"),
            .downgrade(oldVersion: "2", newVersion: "1"),
            .buildUpgrade(oldBuild: "1", newBuild: "2", version: "1"),
            .buildDowngrade(oldBuild: "2", newBuild: "1", version: "1")
        ]
        for change in changes {
            #expect(change.offersSealCopy(explicitUpdate: false, hasRunningTarget: true))
            #expect(!change.offersSealCopy(explicitUpdate: true, hasRunningTarget: true))
            #expect(!change.offersSealCopy(explicitUpdate: false, hasRunningTarget: false))
        }
        let others: [VersionCheckResult] = [
            .newApp, .unreadableVersion, .alreadyLatest(version: "1", installedAppID: UUID()),
            .missingInstalledVersion(newVersion: "1"), .sameVersionRecovery(version: "1")
        ]
        for result in others {
            #expect(!result.offersSealCopy(explicitUpdate: false, hasRunningTarget: true))
        }
    }

    @Test func signedSealUpgrade() {
        let installedID = UUID()
        let upgrades: [VersionCheckResult] = [
            .upgrade(oldVersion: "1.1.1.17", newVersion: "1.1.1.18"),
            .buildUpgrade(oldBuild: "1", newBuild: "2", version: "1.1")
        ]
        for result in upgrades {
            #expect(result.bindsSealUpdate(explicit: false, certificateImport: true))
            #expect(result.downloadTarget(isSelfUpdate: true, installedID: installedID)
                    == .replaceInstalled(appID: installedID))
            #expect(result.downloadTarget(isSelfUpdate: false, installedID: installedID) == .newCopy)
            #expect(!result.bindsSealUpdate(explicit: false, certificateImport: false))
        }
    }

    @Test func sameVersionAndCopies() {
        let id = UUID()
        let result = VersionCheckResult.alreadyLatest(version: "1.1", installedAppID: id)
        #expect(!result.bindsSealUpdate(explicit: false, certificateImport: true))
        #expect(result.bindsSealUpdate(explicit: true, certificateImport: true))
        #expect(result.downloadTarget(isSelfUpdate: true, installedID: id) == .newCopy)
    }

    @Test func downloadsDoNotSilentlyDowngrade() {
        let results: [VersionCheckResult] = [
            .downgrade(oldVersion: "2", newVersion: "1"), .unreadableVersion, .newApp,
            .buildDowngrade(oldBuild: "2", newBuild: "1", version: "1.1")
        ]
        for result in results {
            #expect(result.downloadTarget(isSelfUpdate: true, installedID: UUID()) == .newCopy)
        }
    }
}
