import Foundation
import Testing
@testable import Seal

struct CertificateOTAStageTests {
    @Test
    func waitActionsFollowSystemHandoff() {
        #expect(!CertificateInstallWaitActions(paused: false, replacingSelf: false).showsCheck)
        #expect(CertificateInstallWaitActions(paused: true, replacingSelf: false).showsCheck)
        #expect(!CertificateInstallWaitActions(paused: false, replacingSelf: true).showsCheck)
        #expect(!CertificateInstallWaitActions(paused: true, replacingSelf: true).showsCheck)
    }

    @Test(arguments: [AppState.imported, .installed], [true, false])
    func freshCertificatePackageCanSubmitOnce(original: AppState, isSeal: Bool) {
        let draft = PendingSignedSnapshot(
            expiryDate: .distantFuture, provisioningProfileUUID: nil,
            provisioningProfileName: nil, provisioningProfileCreationDate: nil,
            provisioningProfileExpirationDate: nil, certificateSerialNumber: "CD",
            signingTargets: [], extensionSnapshots: []
        )
        var app = AppRecord(
            originalBundleIdentifier: "org.example.app", name: "Example",
            version: "2.0", buildNumber: "1", size: 42, state: original,
            certificateSerialNumber: "AB", capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
            ipaRelativePath: "Apps/Example.ipa",
            signedIPARelativePath: "Apps/Signed.ipa", signedIPASHA256: "old",
            signedIPAFileSize: 10, signedIPAModificationDate: .distantPast,
            signedArtifactStatus: .awaitingVerification,
            lastInstallFailureCode: "previous", lastInstallFailureReason: "previous",
            hasPendingSelfUpdateSource: isSeal, isSeal: isSeal, importedAt: Date(),
            pendingSignedSnapshot: draft
        )

        SignedArtifactSnapshot.stageCertificateIPA(in: &app, sha256: "new", originalState: original)

        #expect(app.signedArtifactStatus == .available)
        #expect(!SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app))
        #expect(app.state == (original == .installed ? AppState.installed : .signed))
        #expect(app.signedIPASHA256 == "new")
        #expect(app.signedIPAFileSize == nil)
        #expect(app.signedIPAModificationDate == nil)
        #expect(app.lastInstallFailureCode == nil)
        #expect(app.lastInstallFailureReason == nil)
        #expect(app.certificateSerialNumber == "AB")
        #expect(app.pendingSignedSnapshot == draft)

        // Older persisted submissions may not have an attempt ID.
        app.signedArtifactStatus = .awaitingVerification
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app))
        #expect(!SignedArtifactSnapshot.canRecheckUnconfirmedOTA(app, now: .distantFuture))
    }

    @Test(arguments: [false, true])
    func reopeningRequiresBothExpiryAndInstallationEvidence(publicOTA: Bool) throws {
        let submitted = Date()
        let attempt = UUID()
        var app = pendingApp()
        app.mappedBundleIdentifier = app.originalBundleIdentifier
        app.signedArtifactStatus = .awaitingVerification
        app.pendingSignedSnapshot?.installAttemptID = attempt
        app.pendingSignedSnapshot?.otaSubmittedAt = submitted
        app.pendingSignedSnapshot?.usesPublicOTA = publicOTA
        let entry = InstallRecoveryJournalEntry(
            attemptID: attempt, appRecordID: app.id, replacesInstalledRecordID: nil,
            bundleIdentifier: app.originalBundleIdentifier, relatedBundleIdentifiers: [],
            expectedVersion: app.version, expectedBuildNumber: app.buildNumber, teamIdentifier: nil,
            markerVersion: 2, artifactMarker: "target", canReconcileFromInventory: true,
            pendingSnapshot: app.pendingSignedSnapshot, expiryDate: nil,
            wasInstalledBeforeAttempt: false, startedAt: submitted
        )
        let deadline = submitted.addingTimeInterval(publicOTA ? 3600 : 180)
        let expected = app
        func checked(_ current: AppRecord, missing: Bool = false, marker: String? = nil,
                     receipt: InstallRecoveryJournalEntry? = nil, at time: Date? = nil) -> AppRecord? {
            SignedArtifactSnapshot.afterUnconfirmedOTACheck(
                current, expected: expected, entry: receipt ?? entry, confirmedMissing: missing,
                installedMarker: marker, now: time ?? deadline
            )
        }
        #expect(checked(app, missing: true, at: submitted.addingTimeInterval(-1)) == nil)
        #expect(checked(app, missing: true, at: deadline.addingTimeInterval(-1)) == nil)
        #expect(checked(app) == nil)
        #expect(checked(app, marker: "target") == nil)
        let ready = try #require(checked(app, missing: true))
        #expect(ready.signedArtifactStatus == .available)
        #expect(ready.pendingSignedSnapshot?.installAttemptID == nil)
        #expect(ready.pendingSignedSnapshot?.otaSubmittedAt == nil)
        #expect(ready.pendingSignedSnapshot?.usesPublicOTA == nil)
        #expect(ready.signedIPASHA256 == app.signedIPASHA256)
        #expect(ready.signedIPARelativePath == app.signedIPARelativePath)
        #expect(ready.pendingSignedSnapshot?.certificateSerialNumber == "CD")
        #expect(checked(app, marker: "old") == ready)
        var changed = entry
        changed.phase = .appRecordCommitted
        #expect(checked(app, missing: true, receipt: changed) == nil)
        changed = entry
        changed.selfOTASubmitter = InstallRecoveryJournalEntry.processToken
        #expect(checked(app, marker: "old", receipt: changed) == nil)
        changed.selfOTASubmitter = UUID()
        #expect(checked(app, missing: true, receipt: changed) == nil)
        #expect(checked(app, marker: "old", receipt: changed) == ready)
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(checked(app, missing: true) == nil)
        app = expected
        app.signedIPASHA256 = "another"
        #expect(checked(app, missing: true) == nil)
        app = expected
        app.signedArtifactStatus = .installed
        #expect(checked(app, missing: true) == nil)
    }

    @Test
    func cachedIPAHasAnAttemptSnapshotWithoutReplacingAnExistingDraft() throws {
        var app = pendingApp()
        app.certificateSerialNumber = "installed"
        let draft = app.pendingSignedSnapshot
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
        #expect(app.pendingSignedSnapshot == draft)
        app.pendingSignedSnapshot = nil
        app.provisioningProfileUUID = "installed-profile"
        app.extensions = [.init(name: "Widget", originalBundleIdentifier: "org.example.widget",
                                mappedBundleIdentifier: "org.example.widget", provisioningProfileUUID: "widget-profile")]
        let previous = app
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
        let snapshot = try #require(app.pendingSignedSnapshot)
        #expect(snapshot.certificateSerialNumber == "installed")
        #expect(snapshot.extensionSnapshots.first?.provisioningProfileUUID == "widget-profile")
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(app.pendingSignedSnapshot?.installAttemptID != nil)
        #expect(SignedArtifactSnapshot.installationValidationRecord(from: app) == previous)
    }

    @Test
    func verificationDeadlineDoesNotEnableAnotherSubmission() throws {
        let now = Date()
        var app = pendingApp()
        app.signedArtifactStatus = .awaitingVerification
        app.pendingSignedSnapshot?.otaSubmittedAt = now
        app.pendingSignedSnapshot?.usesPublicOTA = true
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(app))
        #expect(restored.pendingSignedSnapshot?.usesPublicOTA == true)
        #expect(restored.pendingSignedSnapshot?.otaSubmittedAt == now)
        #expect(SignedArtifactSnapshot.isWithinOTACheckWindow(now, now: now.addingTimeInterval(179)))
        #expect(!SignedArtifactSnapshot.isWithinOTACheckWindow(now, now: now.addingTimeInterval(180)))
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(restored))
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        #expect(app == restored)
    }

    @Test
    func customizationSurvivesReopeningAndStopsCachedInstall() throws {
        var app = pendingApp()
        #expect(SignedArtifactSnapshot.canReuseCustomization(app))
        app.preferredDisplayName = "New"
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(app))
        #expect(!SignedArtifactSnapshot.canReuseCustomization(restored))
        #expect(restored.pendingSignedSnapshot?.certificateSerialNumber == "CD")
        #expect(restored.signedIPASHA256 == "old")
        app.pendingSignedSnapshot = nil
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        #expect(!app.hasSignedArtifact)
        #expect(app.belongsInUnsignedList)
    }

    @Test(arguments: ["1", "2", "3"])
    func certificateReplacementKeepsOldCopyUntilVerified(version: String) throws {
        var previous = pendingApp()
        previous.version = "2"
        previous.state = .installed
        previous.mappedBundleIdentifier = previous.originalBundleIdentifier
        previous.signingTeamID = "TEAM"
        var draft = pendingApp()
        draft.version = version
        draft.mappedBundleIdentifier = previous.originalBundleIdentifier
        #expect(!SignedArtifactSnapshot.canUsePairedCertificateOverwrite(draft, publicOTA: false))
        draft.replacesInstalledAppID = previous.id
        #expect(SignedArtifactSnapshot.canUsePairedCertificateOverwrite(draft, publicOTA: false))
        #expect(!SignedArtifactSnapshot.canUsePairedCertificateOverwrite(draft, publicOTA: true))
        #expect(SignedArtifactSnapshot.unconfirmedState(for: draft, wasInstalled: true) == .signed)
        #expect(SignedArtifactSnapshot.unconfirmedState(for: previous, wasInstalled: true) == .installed)
        let submitted = Date()
        let attempt = UUID()
        draft.signedArtifactStatus = .awaitingVerification
        draft.pendingSignedSnapshot?.installAttemptID = attempt
        draft.pendingSignedSnapshot?.pairedCertificateInstall = true
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(draft))
        #expect(SignedArtifactSnapshot.pendingPairedCertificateInstall(restored))
        #expect(!SignedArtifactSnapshot.shouldWaitForSubmittedOTA(restored))
        #expect(!SignedArtifactSnapshot.canUsePairedCertificateOverwrite(restored, publicOTA: false))
        draft.pendingSignedSnapshot?.pairedCertificateInstall = nil
        draft.pendingSignedSnapshot?.otaSubmittedAt = submitted
        draft.pendingSignedSnapshot?.usesPublicOTA = false
        draft.pendingSignedSnapshot?.wasInstalledBeforeAttempt = true
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(draft))
        #expect(!SignedArtifactSnapshot.pendingPairedCertificateInstall(draft))
        let entry = InstallRecoveryJournalEntry(
            attemptID: attempt, appRecordID: draft.id, replacesInstalledRecordID: previous.id,
            bundleIdentifier: previous.originalBundleIdentifier, relatedBundleIdentifiers: [],
            expectedVersion: version, expectedBuildNumber: "1", teamIdentifier: "TEAM",
            markerVersion: 2, artifactMarker: "new", canConfirmVersionFromInventory: version != "2",
            canReconcileFromInventory: true, pendingSnapshot: draft.pendingSignedSnapshot, expiryDate: nil,
            wasInstalledBeforeAttempt: true, startedAt: submitted
        )
        func check(_ marker: String?, team: String = "TEAM", build: String = "1",
                   time: TimeInterval = 181, verifiedAbsence: Bool = false) -> AppRecord? {
            SignedArtifactSnapshot.afterUnconfirmedOTACheck(
                draft, expected: draft, entry: entry, confirmedMissing: false, installedMarker: nil,
                now: submitted.addingTimeInterval(time),
                installedCopy: .init(bundleID: previous.originalBundleIdentifier, version: "2",
                                     build: build, team: team, marker: marker,
                                     verifiedMarkerAbsence: verifiedAbsence), previous: previous
            )
        }
        #expect(check("new") == nil)
        #expect(check("old", time: 30) == nil)
        #expect(check("old")?.signedArtifactStatus == .available)
        #expect(check("old")?.replacesInstalledAppID == previous.id)
        #expect(check(nil, team: "OTHER") == nil)
        #expect(check(nil, build: "9") == nil)
        #expect((check(nil) != nil) == (version != "2"))
        #expect(check(nil, verifiedAbsence: true)?.signedArtifactStatus == .available)
        #expect(check(nil, team: "OTHER", verifiedAbsence: true) == nil)
        #expect(check(nil, time: 30, verifiedAbsence: true) == nil)
    }

    @Test
    func certificateOverwriteHonorsPreviousSignedIdentifierWithinEligibleProfiles() throws {
        typealias Certificate = ImportedSigningCertificate
        let now = Date()
        func profile(_ pattern: String, prefix: String, device: String = "PHONE",
                     valid: Bool = true) -> Certificate.ProfileCandidate {
            .init(data: Data(prefix.utf8), binding: .init(
                bundleIdentifier: pattern, profileUUID: UUID().uuidString, profileName: nil,
                teamIdentifier: "TEAM", creationDate: nil, expirationDate: valid ? .distantFuture : .distantPast,
                certificateSerialNumbers: ["new"], deviceIdentifiers: [device],
                entitlements: ["application-identifier": .string(prefix + "." + pattern)]
            ), distribution: .registeredDevices)
        }
        let id = "org.example"
        let old = try #require(Certificate.InstalledTarget(bundleID: id, team: "TEAM", appID: "OLD." + id))
        let exact = profile(id, prefix: "OTHER")
        let wildcard = profile("org.*", prefix: "OLD")
        func first(_ candidates: [Certificate.ProfileCandidate],
                   _ previous: Certificate.InstalledTarget?) -> Data? {
            Certificate.rankedProfiles(candidates, bundleID: id, requested: [:], device: "PHONE",
                                       now: now, installed: previous).first?.data
        }
        #expect(first([exact, wildcard], old) == wildcard.data)
        #expect(first([exact, wildcard], nil) == exact.data)
        #expect(first([exact, profile("*", prefix: "OLD", valid: false)], old) == exact.data)
        #expect(first([exact, profile("*", prefix: "OLD", device: "OTHER")], old) == exact.data)
        #expect(first([exact, profile("org.different", prefix: "OLD")], old) == exact.data)
        #expect(Certificate.InstalledTarget(bundleID: id, team: "TEAM", appID: "OLD.*") == nil)
        #expect(!old.matches(profile("*", prefix: "OTHER").binding))
    }

    private func pendingApp() -> AppRecord {
        AppRecord(originalBundleIdentifier: "org.example", name: "Example", version: "1", buildNumber: "1",
                  size: 42, state: .signed, capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
                  ipaRelativePath: "Apps/source.ipa", signedIPARelativePath: "Apps/signed.ipa",
                  signedIPASHA256: "old", signedArtifactStatus: .available, isSeal: false, importedAt: Date(),
                  pendingSignedSnapshot: PendingSignedSnapshot(
                    expiryDate: nil, provisioningProfileUUID: nil, provisioningProfileName: nil,
                    provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
                    certificateSerialNumber: "CD", signingTargets: [], extensionSnapshots: []
                  ))
    }
}
