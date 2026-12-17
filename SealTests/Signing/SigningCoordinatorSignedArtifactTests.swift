import Foundation
import Testing
import ZIPFoundation
@testable import Seal

struct SigningCoordinatorSignedArtifactTests {
    @Test
    func selfOTARequiresNewProcessAndMatchingSignedArtifact() throws {
        let marker = SealInstalledAppMarker.artifactPrefix + UUID().uuidString
        let target = SignedTargetIdentity(
            kind: .mainApp, bundleIdentifier: "com.example.demo", teamIdentifier: "TEAM000001",
            applicationIdentifier: "TEAM000001.com.example.demo", profileUUID: UUID().uuidString,
            profileExpirationDate: .distantFuture, signerSerialNumber: "00AB",
            signerCertificateSHA256: "abcdef", status: .complete
        )
        let identity = InstalledIdentity(bundleURL: URL(fileURLWithPath: "/Demo.app"), version: "1.0",
                                         buildNumber: "1", targets: [target], readErrors: [])
        var entry = InstallRecoveryJournalEntry(
            attemptID: UUID(), appRecordID: UUID(), replacesInstalledRecordID: nil,
            bundleIdentifier: target.bundleIdentifier, relatedBundleIdentifiers: [target.bundleIdentifier],
            expectedVersion: "1.0", expectedBuildNumber: "1", teamIdentifier: target.teamIdentifier,
            markerVersion: 2, artifactMarker: marker, canReconcileFromInventory: true, pendingSnapshot: nil,
            expiryDate: .distantFuture, wasInstalledBeforeAttempt: true, startedAt: Date()
        )
        #expect(!entry.confirmsRunningSeal(identity, marker: marker))
        entry.selfOTASubmitter = InstallRecoveryJournalEntry.processToken
        #expect(!entry.confirmsRunningSeal(identity, marker: marker))
        entry.selfOTASubmitter = UUID()
        let reopened = try JSONDecoder().decode(InstallRecoveryJournalEntry.self, from: JSONEncoder().encode(entry))
        #expect(reopened.confirmsRunningSeal(identity, marker: marker))
        #expect(!reopened.confirmsRunningSeal(identity, marker: nil))
        #expect(!reopened.confirmsRunningSeal(identity, marker: marker + "0"))
        let previous = InstalledIdentity(bundleURL: identity.bundleURL, version: "0.9",
                                         buildNumber: "1", targets: [target], readErrors: [])
        #expect(!reopened.confirmsRunningSeal(previous, marker: marker))
        entry.phase = .prepared
        #expect(!entry.confirmsRunningSeal(identity, marker: marker))
    }

    @Test
    func selfOTAWithoutMarkerRequiresVersionChangeAndMatchingSigningIdentity() {
        let target = SignedTargetIdentity(
            kind: .mainApp, bundleIdentifier: "com.example.demo", teamIdentifier: "TEAM000001",
            applicationIdentifier: "TEAM000001.com.example.demo", profileUUID: UUID().uuidString,
            profileExpirationDate: .distantFuture, signerSerialNumber: "00AB",
            signerCertificateSHA256: "abcdef", status: .complete
        )
        let identity = InstalledIdentity(bundleURL: URL(fileURLWithPath: "/Demo.app"), version: "1.0",
                                         buildNumber: "1", targets: [target], readErrors: [])
        func receipt(team: String, serial: String, profile: String, changed: Bool) -> InstallRecoveryJournalEntry {
            let snapshot = PendingSignedSnapshot(
                expiryDate: nil, provisioningProfileUUID: profile, provisioningProfileName: nil,
                provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
                certificateSerialNumber: serial, signingTargets: [], extensionSnapshots: []
            )
            return InstallRecoveryJournalEntry(
                attemptID: UUID(), appRecordID: UUID(), replacesInstalledRecordID: nil,
                bundleIdentifier: target.bundleIdentifier, relatedBundleIdentifiers: [target.bundleIdentifier],
                expectedVersion: "1.0", expectedBuildNumber: "1", teamIdentifier: team, markerVersion: 2,
                selfOTASubmitter: UUID(), canConfirmVersionFromInventory: changed, canReconcileFromInventory: changed,
                pendingSnapshot: snapshot, expiryDate: nil, wasInstalledBeforeAttempt: true, startedAt: Date()
            )
        }
        let team = target.teamIdentifier
        let profile = target.profileUUID
        #expect(receipt(team: team, serial: "ab", profile: profile, changed: true).confirmsRunningSeal(identity, marker: nil))
        #expect(!receipt(team: team, serial: "ab", profile: profile, changed: false).confirmsRunningSeal(identity, marker: nil))
        #expect(!receipt(team: team, serial: "bc", profile: profile, changed: true).confirmsRunningSeal(identity, marker: nil))
        #expect(!receipt(team: team, serial: "ab", profile: UUID().uuidString, changed: true).confirmsRunningSeal(identity, marker: nil))
        #expect(!receipt(team: "TEAM000002", serial: "ab", profile: profile, changed: true).confirmsRunningSeal(identity, marker: nil))
    }

    @Test
    func oldSnapshotsRemainInstallableWithoutInheritingANewRenewal() throws {
        let old = Data(#"{"signingTargets":[],"extensionSnapshots":[]}"#.utf8)
        var snapshot = try JSONDecoder().decode(PendingSignedSnapshot.self, from: old)
        #expect(snapshot.renewalRoundID == nil)
        snapshot.renewalRoundID = UUID()
        let encoded = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(PendingSignedSnapshot.self, from: encoded) == snapshot)
    }

    @Test
    func recoveryClaimsOnlyOneSubmissionAndStopsAfterCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "SealInstall-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "InstallJournal.json")
        let original = InstallRecoveryJournalEntry(
            attemptID: UUID(), appRecordID: UUID(), replacesInstalledRecordID: nil,
            bundleIdentifier: "com.example.demo", relatedBundleIdentifiers: ["com.example.demo"],
            expectedVersion: "1.0", expectedBuildNumber: "1", teamIdentifier: nil,
            markerVersion: nil, canReconcileFromInventory: false, pendingSnapshot: nil,
            expiryDate: .distantFuture, wasInstalledBeforeAttempt: true, startedAt: Date()
        )
        try await InstallRecoveryJournalStore(fileURL: url).begin(original)
        let reopened = InstallRecoveryJournalStore(fileURL: url)
        let saved = try #require(try await reopened.entries().first)
        #expect(saved.attemptIndex == 0)
        var second = saved
        second.submissionIndex = 1
        let retry = second
        async let firstClaim = reopened.beginRetry(retry, after: saved)
        async let secondClaim = reopened.beginRetry(retry, after: saved)
        let outcomes = try await (firstClaim, secondClaim)
        #expect(outcomes.0 != outcomes.1)
        #expect(try await reopened.removeUnconfirmedOrphan(saved) == false)

        var extra = retry
        extra.submissionIndex = 2
        let restarted = InstallRecoveryJournalStore(fileURL: url)
        #expect(try await restarted.beginRetry(extra, after: retry) == false)

        try await reopened.stopAutomaticRecovery(attemptID: saved.attemptID)
        let cancelled = try #require(try await reopened.entries().first)
        #expect(cancelled.attemptID == saved.attemptID)
        #expect(cancelled.attemptIndex == 1)
        var third = cancelled
        third.submissionIndex = 2
        #expect(try await reopened.beginRetry(third, after: cancelled) == false)
    }

    @Test
    func removesOnlyTheObservedUnconfirmedInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "SealInstall-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = InstallRecoveryJournalStore(fileURL: root.appending(path: "InstallJournal.json"))
        let entry = InstallRecoveryJournalEntry(
            attemptID: UUID(), appRecordID: UUID(), replacesInstalledRecordID: nil,
            bundleIdentifier: "com.example.demo", relatedBundleIdentifiers: ["com.example.demo"],
            expectedVersion: "1", expectedBuildNumber: "1", teamIdentifier: nil,
            markerVersion: nil, canReconcileFromInventory: false, pendingSnapshot: nil,
            expiryDate: .distantFuture, wasInstalledBeforeAttempt: true, startedAt: Date()
        )
        try await journal.begin(entry)
        try await journal.markAwaitingVerification(attemptID: entry.attemptID)
        #expect(try await journal.removeUnconfirmedOrphan(entry) == false)

        let current = try #require(try await journal.entries().first)
        #expect(try await journal.removeUnconfirmedOrphan(current))
        #expect(try await journal.entries().isEmpty)
    }

    @Test
    func concurrentAndLateFailuresFromOneGenerationShareRecovery() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )
        let failure = ImportFailure(title: "连接失败", reason: "fixture", recovery: "重试", code: "SEAL-INSTALL-706b")
        let generation = await coordinator.channelRecoveryGeneration
        async let first = coordinator.recoverInstallChannel(after: failure, generation: generation, attempt: 1)
        async let second = coordinator.recoverInstallChannel(after: failure, generation: generation, attempt: 1)
        let (firstDevice, secondDevice) = try await (first, second)
        #expect(firstDevice == "DEVICE-1")
        #expect(secondDevice == firstDevice)
        _ = try await coordinator.recoverInstallChannel(after: failure, generation: generation, attempt: 1)
        #expect(await environment.installChannel.startCount == 1)
        #expect(await environment.installChannel.resetCount == 1)

        let nextGeneration = await coordinator.channelRecoveryGeneration
        _ = try await coordinator.recoverInstallChannel(after: failure, generation: nextGeneration, attempt: 1)
        #expect(await environment.installChannel.startCount == 2)
        #expect(await environment.installChannel.resetCount == 2)
    }

    @Test
    func installsPersistedSignedArtifactWithoutRunningSigningAgain() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let source = environment.root.appending(path: "AlreadySigned.ipa")
        try Self.makeMinimalValidIPA(
            at: source,
            bundleID: "com.example.demo.seal",
            executableName: "Demo"
        )
        let signedPath = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)
        let sha = try await environment.fileStore.sha256(relativePath: signedPath)
        let expiration = Date().addingTimeInterval(3 * 86_400)
        let app = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.example.demo",
            mappedBundleIdentifier: "com.example.demo.seal",
            name: "Demo",
            version: "1.0",
            buildNumber: "1",
            size: 18,
            state: .signed,
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: expiration,
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            signedIPARelativePath: signedPath,
            signedIPASHA256: sha,
            signedArtifactStatus: .available,
            preferredBundleIdentifier: "com.example.demo.seal",
            importedAt: Date()
        )
        try await environment.appStore.save(app)

        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )
        let result = try await coordinator.installSignedArtifact(appID: appID) { _ in }

        #expect(result.state == .installed)
        #expect(result.signedArtifactStatus == .installed)
        #expect(result.mappedBundleIdentifier == "com.example.demo.seal")
        #expect(await environment.installChannel.installCount == 1)
        #expect(await environment.installChannel.verifyCount == 1)
    }

    @Test
    func installsManuallySignedArtifactWithPendingProfileSnapshot() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let source = environment.root.appending(path: "ManuallySigned.ipa")
        try Self.makeMinimalValidIPA(
            at: source,
            bundleID: "com.example.demo.seal",
            executableName: "Demo"
        )
        let signedPath = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)
        let sha = try await environment.fileStore.sha256(relativePath: signedPath)
        let expiration = Date().addingTimeInterval(3 * 86_400)
        let app = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.example.demo",
            mappedBundleIdentifier: "com.example.demo.seal",
            name: "Demo",
            version: "1.0",
            buildNumber: "1",
            size: 18,
            state: .signed,
            signedDeviceIdentifier: "DEVICE-1",
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            signedIPARelativePath: signedPath,
            signedIPASHA256: sha,
            signedArtifactStatus: .available,
            preferredBundleIdentifier: "com.example.demo.seal",
            importedAt: Date(),
            pendingSignedSnapshot: PendingSignedSnapshot(
                expiryDate: expiration,
                provisioningProfileUUID: "PENDING-PROFILE",
                provisioningProfileName: "Pending",
                provisioningProfileCreationDate: nil,
                provisioningProfileExpirationDate: expiration,
                certificateSerialNumber: nil,
                signingTargets: [],
                extensionSnapshots: []
            )
        )
        try await environment.appStore.save(app)
        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )

        let result = try await coordinator.installSignedArtifact(appID: appID) { _ in }

        #expect(result.state == .installed)
        #expect(result.provisioningProfileExpirationDate == expiration)
        #expect(result.provisioningProfileUUID == "PENDING-PROFILE")
        #expect(result.pendingSignedSnapshot == nil)
        #expect(await environment.installChannel.installCount == 1)
    }

    @Test
    func sealInstallDelegatesOnePreparedTransaction() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let accountID = UUID()
        let source = environment.root.appending(path: "SealSigned.ipa")
        try Self.makeMinimalValidIPA(
            at: source,
            bundleID: "com.mjorb.seal",
            executableName: "Seal",
            extraInfoPlistEntries: [
                "UIFileSharingEnabled": true,
                "LSSupportsOpeningDocumentsInPlace": true
            ]
        )
        let signedPath = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)
        let sha = try await environment.fileStore.sha256(relativePath: signedPath)
        let app = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 18,
            state: .installed,
            expiryDate: Date().addingTimeInterval(3_600),
            accountID: accountID,
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: Date().addingTimeInterval(6 * 86_400),
            lastInstalledAt: Date(),
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            signedIPARelativePath: signedPath,
            signedIPASHA256: sha,
            signedArtifactStatus: .available,
            isSeal: true,
            importedAt: Date()
        )
        try await environment.appStore.save(app)
        let replacement = RecordingSelfReplacement()
        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel,
            selfReplacement: replacement
        )

        let result = try await coordinator.installSignedArtifact(appID: appID) { _ in }

        // Seal 安装必须委托给自替换事务：恰好 prepare 一次、submit 一次，
        // 当前进程不再直接触碰安装通道，也不在本进程内推进安装成功。
        #expect(await replacement.prepareCount == 1)
        #expect(await replacement.submitCount == 1)
        #expect(await replacement.preparedAppID == appID)
        #expect(await replacement.preparedAccountID == accountID)
        #expect(await replacement.preparedSignedPath == signedPath)
        #expect(await environment.installChannel.installCount == 0)
        #expect(await environment.installChannel.verifyCount == 0)
        #expect(result.signedArtifactStatus == .awaitingVerification)
        let stored = try #require(try await environment.appStore.fetchAll().first { $0.id == appID })
        #expect(stored.signedArtifactStatus == .awaitingVerification)
        #expect(stored.state == .installed)
    }

    @Test
    func sealInstallWithoutReplacementCoordinatorIsRejectedBeforeInstall() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let source = environment.root.appending(path: "SealSigned.ipa")
        try Self.makeMinimalValidIPA(
            at: source,
            bundleID: "com.mjorb.seal",
            executableName: "Seal",
            extraInfoPlistEntries: [
                "UIFileSharingEnabled": true,
                "LSSupportsOpeningDocumentsInPlace": true
            ]
        )
        let signedPath = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)
        let sha = try await environment.fileStore.sha256(relativePath: signedPath)
        let app = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 18,
            state: .installed,
            accountID: UUID(),
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: Date().addingTimeInterval(6 * 86_400),
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            signedIPARelativePath: signedPath,
            signedIPASHA256: sha,
            signedArtifactStatus: .available,
            isSeal: true,
            importedAt: Date()
        )
        try await environment.appStore.save(app)
        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )

        do {
            _ = try await coordinator.installSignedArtifact(appID: appID) { _ in }
            Issue.record("Seal install without a replacement coordinator must not reach the install channel")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-INSTALL-737")
        }
        #expect(await environment.installChannel.installCount == 0)
    }

    @Test
    func missingSignedFileIsKeptAsRecordAndMarkedMissing() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let app = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.example.demo",
            mappedBundleIdentifier: "com.example.demo.seal",
            name: "Demo",
            version: "1.0",
            buildNumber: "1",
            size: 18,
            state: .signed,
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: Date().addingTimeInterval(86_400),
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            signedIPARelativePath: "Apps/\(appID.uuidString)/Signed.ipa",
            signedIPASHA256: String(repeating: "a", count: 64),
            signedArtifactStatus: .available,
            preferredBundleIdentifier: "com.example.demo.seal",
            importedAt: Date()
        )
        try await environment.appStore.save(app)
        let coordinator = SigningCoordinator(
            appStore: environment.appStore,
            accountRepository: environment.accountRepository,
            keychain: KeychainVault(),
            fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )

        do {
            _ = try await coordinator.installSignedArtifact(appID: appID) { _ in }
            Issue.record("Expected missing signed artifact failure")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-INSTALL-711")
        }
        let records = try await environment.appStore.fetchAll()
        let stored = try #require(records.first { $0.id == appID })
        #expect(stored.state == .signed)
        #expect(stored.signedArtifactStatus == .missing)
    }

    @Test(arguments: ["SEAL-INSTALL-702l", "SEAL-INSTALL-702s", "SEAL-INSTALL-702"])
    func failedReplacementPreservesInstalledExpiryAndOriginalError(code: String) async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let appID = UUID()
        let source = environment.root.appending(path: "Replacement.ipa")
        try Self.makeMinimalValidIPA(at: source, bundleID: "com.example.demo.seal", executableName: "Demo")
        let path = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)
        let hash = try await environment.fileStore.sha256(relativePath: path)
        let oldExpiry = Date().addingTimeInterval(3600)
        let app = AppRecord(
            id: appID, originalBundleIdentifier: "com.example.demo",
            mappedBundleIdentifier: "com.example.demo.seal", name: "Demo", version: "1", buildNumber: "1",
            size: 1, state: .installed, expiryDate: oldExpiry,
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: Date().addingTimeInterval(6 * 86_400),
            lastInstalledAt: Date(), ipaRelativePath: "Apps/\(appID)/Original.ipa",
            signedIPARelativePath: path, signedIPASHA256: hash, signedArtifactStatus: .available,
            importedAt: Date()
        )
        try await environment.appStore.save(app)
        await environment.installChannel.rejectInstall(code: code)
        let coordinator = SigningCoordinator(
            appStore: environment.appStore, accountRepository: environment.accountRepository,
            keychain: KeychainVault(), fileStore: environment.fileStore,
            installChannel: environment.installChannel
        )
        do {
            _ = try await coordinator.installSignedArtifact(appID: appID) { _ in }
            Issue.record("A rejected replacement must never become successful")
        } catch let failure as ImportFailure {
            #expect(failure.code == code)
        }
        let stored = try #require(try await environment.appStore.fetchAll().first { $0.id == appID })
        #expect(stored.expiryDate == oldExpiry)
        #expect(stored.state == .installed)
        #expect(stored.signedArtifactStatus == .installFailed)
        #expect(stored.lastInstallFailureCode == code)
        #expect(await environment.installChannel.verifyCount == 0)
    }

    @Test(arguments: [
        "Payload/._Demo.app",
        "Payload/._Demo.app/Info.plist",
        "Payload/__MACOSX/Other.app/Info.plist",
        "__MACOSX/Payload/Demo.app/._Info.plist"
    ])
    func ignoresMacPackagingMetadata(path: String) throws {
        try validateMainAppFixture(extraPath: path, expectedFailure: nil)
    }

    @Test
    func stillRejectsASecondMainApp() throws {
        try validateMainAppFixture(extraPath: "Payload/Other.app/Info.plist", expectedFailure: "SEAL-INSTALL-723")
    }

    private func validateMainAppFixture(extraPath: String, expectedFailure: String?) throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let url = environment.root.appending(path: "Demo.ipa")
        try Self.makeMinimalValidIPA(
            at: url, bundleID: "com.example.demo", executableName: "Demo", extraPath: extraPath
        )
        let data = try Data(contentsOf: url)
        let validation = SignedArtifactValidator.validate(ipaData: data, expectedBundleID: "com.example.demo")
        #expect(validation.isValid == (expectedFailure == nil))
        #expect(validation.failureCode == expectedFailure)
        if expectedFailure == nil {
            #expect(SignedArtifactBundleIDReader.bundleIdentifier(in: data) == "com.example.demo")
        }
    }

    @Test
    func installationChecksTheExpectedExtensionInsideTheActualArchive() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Demo.ipa")
        let id = "com.example.demo.widget"
        try Self.makeMinimalValidIPA(at: url, bundleID: "com.example.demo", executableName: "Demo")
        let archive = try Archive(url: url, accessMode: .update)
        func validate() -> SignedArtifactValidationResult {
            SignedArtifactValidator.validate(archive: archive, expectedBundleID: "com.example.demo",
                                             expectedTargetBundleIDs: [id])
        }
        func add(_ name: String, data: Data) throws {
            try archive.addEntry(with: "Payload/Demo.app/PlugIns/Widget.appex/" + name,
                                 type: .file, uncompressedSize: Int64(data.count)) { offset, count in
                data.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        #expect(validate().failureCode == "SEAL-INSTALL-722")
        try add("Info.plist", data: PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": "Widget"], format: .binary, options: 0
        ))
        #expect(validate().failureCode == "SEAL-INSTALL-730")
        try add("Widget", data: Data([1]))
        #expect(validate().failureCode == "SEAL-INSTALL-729")
        #expect(SignedArtifactValidator.validate(
            archive: archive, expectedBundleID: "com.example.demo",
            expectedTargetBundleIDs: [id], checksProfileEntries: false
        ).isValid)
        try add("embedded.mobileprovision", data: Data([1]))
        #expect(validate().isValid)
    }

    @Test
    func rejectsMissingExecutableDeclaration() throws {
        try assertInvalidExecutable(nil)
    }

    @Test(arguments: ["", " ", ".", "..", "../outside", "dir/Demo", "dir\\Demo"])
    func rejectsUnsafeExecutableDeclaration(name: String) throws {
        try assertInvalidExecutable(name, entryName: name.isEmpty ? "Demo" : name)
    }

    @Test
    func rejectsEmptyExecutable() throws {
        try assertInvalidExecutable("Demo", data: Data())
    }

    private func assertInvalidExecutable(_ name: String?, data: Data = Data("fixture".utf8), entryName: String = "Demo") throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let source = environment.root.appending(path: "Invalid.ipa")
        try Self.makeMinimalValidIPA(at: source, bundleID: "com.example.demo", executableName: name, executableData: data, executableEntryName: entryName)
        let validation = SignedArtifactValidator.validate(
            ipaData: try Data(contentsOf: source), expectedBundleID: "com.example.demo"
        )
        #expect(validation.isValid == false)
        #expect(validation.failureCode == "SEAL-INSTALL-730")
    }

    @Test(arguments: ["1", "2", "3", "SEAL-INSTALL-702c", "SEAL-INSTALL-702i"])
    func pairedCertificateReplacementCommitsOnlyAfterVerification(_ scenario: String) async throws {
        let rejection = scenario.hasPrefix("SEAL-")
        #if !targetEnvironment(simulator)
        // A fake channel cannot register the IPA's random marker with LaunchServices.
        guard rejection else { return }
        #endif
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let version = rejection ? "2" : scenario
        let bundle = "org.example.certificatefixture"
        let original = AppRecord(
            originalBundleIdentifier: bundle, mappedBundleIdentifier: bundle, name: "Demo",
            version: "2", buildNumber: "1", size: 18, state: .installed, signingTeamID: "TEAM",
            capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
            ipaRelativePath: "old.ipa", importedAt: Date()
        )
        let id = UUID()
        let source = environment.root.appending(path: "Signed.ipa")
        try Self.makeMinimalValidIPA(
            at: source, bundleID: bundle, executableName: "Demo",
            extraInfoPlistEntries: [
                "CFBundleShortVersionString": version, "CFBundleVersion": "1",
                "UTExportedTypeDeclarations": [["UTTypeIdentifier": SealInstalledAppMarker.artifactPrefix + UUID().uuidString]]
            ]
        )
        let path = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: id)
        let hash = try await environment.fileStore.sha256(relativePath: path)
        var draft = AppRecord(
            id: id, originalBundleIdentifier: bundle, mappedBundleIdentifier: bundle, name: "Demo",
            version: version, buildNumber: "1", size: 18, state: .signed, expiryDate: .distantFuture,
            signingTeamID: "TEAM", certificateSerialNumber: "AB", signedDeviceIdentifier: "DEVICE-1",
            capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
            signingTargets: [.init(
                bundleIdentifier: bundle, profileUUID: "UUID", profileName: nil, profileCreationDate: nil,
                profileExpirationDate: .distantFuture, teamIdentifier: "TEAM", certificateSerialNumbers: ["AB"],
                deviceIdentifiers: ["DEVICE-1"]
            )],
            ipaRelativePath: path, signedIPARelativePath: path, signedIPASHA256: hash,
            signedArtifactStatus: .available, importedAt: Date(), replacesInstalledAppID: original.id
        )
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &draft)
        draft.pendingSignedSnapshot?.installedPluginPaths = []
        try await environment.appStore.save(original)
        try await environment.appStore.save(draft)
        await environment.installChannel.enablePairing()
        if rejection { await environment.installChannel.rejectInstall(code: scenario) }
        let journal = InstallRecoveryJournalStore(fileURL: environment.root.appending(path: "journal.json"))
        let coordinator = SigningCoordinator(
            appStore: environment.appStore, accountRepository: environment.accountRepository,
            keychain: KeychainVault(), fileStore: environment.fileStore,
            installChannel: environment.installChannel, installRecoveryJournal: journal
        )
        do {
            let result = try await coordinator.installSignedArtifact(appID: id) { _ in }
            #expect(!rejection)
            #expect(result.id == id && result.version == version)
            #expect(result.replacesInstalledAppID == nil)
            #expect(await environment.installChannel.verifyCount == 1)
        } catch let failure as ImportFailure {
            #expect(rejection)
            #expect(failure.code == scenario)
            if scenario == "SEAL-INSTALL-702i" { #expect(failure.title == "无法覆盖安装") }
        }
        #expect(await environment.installChannel.installCount == 1)
        let installed = try await environment.appStore.fetchAll().filter(\.belongsInInstalledList)
        #expect(installed.map(\.id) == [rejection ? original.id : id])
    }

    private func makeEnvironment() throws -> Environment {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealSignedArtifactTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        let cache = root.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let appStore = try CoreDataAppStore(inMemory: true)
        let accountRepository = ProtectedAccountRepository(
            fileURL: root.appending(path: "Accounts.json"),
            fileProtector: MarkerFileProtector()
        )
        return Environment(
            root: root,
            fileStore: AppFileStore(documentsDirectory: documents, cacheDirectory: cache),
            appStore: appStore,
            accountRepository: accountRepository,
            installChannel: SignedArtifactInstallChannel()
        )
    }
}

private extension SigningCoordinatorSignedArtifactTests {
    struct Environment {
        let root: URL
        let fileStore: AppFileStore
        let appStore: CoreDataAppStore
        let accountRepository: ProtectedAccountRepository
        let installChannel: SignedArtifactInstallChannel
    }
}

private actor RecordingSelfReplacement: SelfReplacing {
    private(set) var prepareCount = 0
    private(set) var submitCount = 0
    private(set) var preparedAppID: UUID?
    private(set) var preparedAccountID: UUID?
    private(set) var preparedSignedPath: String?

    func prepare(
        app: AppRecord,
        accountID: UUID,
        signedIPARelativePath: String,
        preloadedData: Data? = nil
    ) async throws -> SelfReplacementTransaction {
        prepareCount += 1
        preparedAppID = app.id
        preparedAccountID = accountID
        preparedSignedPath = signedIPARelativePath
        let id = UUID()
        return .make(
            id: id,
            accountID: accountID,
            preparedProcessID: UUID(),
            installedBefore: .unknown(bundleIdentifier: app.mappedBundleIdentifier ?? app.originalBundleIdentifier),
            candidate: .legacy(
                transactionID: id,
                bundleIdentifier: app.mappedBundleIdentifier ?? app.originalBundleIdentifier,
                teamIdentifier: "TEAM",
                profileUUID: "profile",
                certificateSerialNumber: "ABC"
            ),
            signedIPARelativePath: signedIPARelativePath
        )
    }

    func submitPrepared(
        transactionID: UUID,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws {
        submitCount += 1
    }

    func dropPreparedData(transactionID: UUID) async {}

    func reconcileAtLaunch() async throws -> SelfReplacementReconcileAction { .none }

    func settle() async throws -> SettledSelfReplacement {
        throw SelfReplacementStoreError.pendingNotFound
    }

    func closeAsNotInstalled() async throws {}

    func requireRecovery(reason: String) async throws {}

    func confirmInstalled(transactionID: UUID, cleanupRequestedAt: Date?) async throws {}
    func pendingProfileCleanup() async throws -> SelfReplacementTransaction? { nil }
    func recordProfileCleanup(transactionID: UUID, summary: String, retry: Bool) async throws {}
}

private actor SignedArtifactInstallChannel: InstallChannel {
    private(set) var startCount = 0
    private(set) var resetCount = 0
    private(set) var installCount = 0
    private(set) var verifyCount = 0
    private(set) var pushCount = 0
    private(set) var pushedInstallCount = 0
    private var installFailure: ImportFailure?
    private var paired = false

    func enablePairing() { paired = true }
    func verifiedConnectionSnapshot() async -> VerifiedDeviceConnection? {
        guard paired else { return nil }
        return .init(deviceIdentifier: "DEVICE-1", usesTunnel: true, usesLocalLoopback: false,
                     usedCellularRoute: false, needsRecheck: false)
    }
    func verifiedDeviceIdentifier() async -> String? { paired ? "DEVICE-1" : nil }

    func rejectInstall(code: String) {
        installFailure = ImportFailure(title: "安装失败", reason: "fixture rejection", recovery: "人工处理", code: code)
    }

    func start() async throws -> String {
        startCount += 1
        return "DEVICE-1"
    }
    func reset() async { resetCount += 1 }
    func diagnose() async -> InstallChannelDiagnostics { .empty }
    func isReady() async -> Bool { true }
    func pushIpa(ipaData: Data, bundleID: String) async throws {
        pushCount += 1
    }
    func installPushedIpa(bundleID: String, isSelfReplacement: Bool) async throws {
        pushedInstallCount += 1
    }
    func install(ipaData: Data, bundleID: String, isSelfReplacement: Bool) async throws {
        installCount += 1
        if let installFailure { throw installFailure }
    }
    func verifyInstalled(bundleID: String) async throws {
        verifyCount += 1
    }
}

private extension SigningCoordinatorSignedArtifactTests {
    /// 创建一个结构完整的最小有效 IPA（通过 SignedArtifactValidator 的所有检查）。
    static func makeMinimalValidIPA(
        at url: URL,
        bundleID: String,
        executableName: String?,
        executableData: Data = Data("fixture-executable".utf8),
        executableEntryName: String? = nil,
        extraInfoPlistEntries: [String: Any] = [:],
        extraPath: String? = nil
    ) throws {
        let entryName = executableEntryName ?? executableName ?? "Demo"
        let archive = try Archive(url: url, accessMode: .create)

        func addData(_ data: Data, _ path: String) throws {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + size))
                }
            )
        }

        if let extraPath {
            try addData(Data("fixture".utf8), extraPath)
        }

        // Info.plist
        var infoPlist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": "Demo"
        ]
        if let executableName { infoPlist["CFBundleExecutable"] = executableName }
        extraInfoPlistEntries.forEach { infoPlist[$0.key] = $0.value }
        let infoPlistData = try PropertyListSerialization.data(
            fromPropertyList: infoPlist,
            format: .xml,
            options: 0
        )
        try addData(infoPlistData, "Payload/Demo.app/Info.plist")

        // embedded.mobileprovision（模拟，内容不校验）
        try addData(Data("mock-mobileprovision".utf8), "Payload/Demo.app/embedded.mobileprovision")

        // Not a cryptographic signature fixture; exercise structural validation only.
        try addData(executableData, "Payload/Demo.app/\(entryName)")
    }
}
