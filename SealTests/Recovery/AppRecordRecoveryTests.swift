import Foundation
import Testing
@testable import Seal

struct AppRecordRecoveryTests {
    @Test
    func otaCheckWithoutConfirmationCanProceedToLocalInspection() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let journal = InstallRecoveryJournalStore(fileURL: environment.root.appending(path: "attempts.json"))
        let entry = InstallRecoveryJournalEntry(
            attemptID: UUID(), appRecordID: UUID(), replacesInstalledRecordID: nil,
            bundleIdentifier: "org.example.pending", relatedBundleIdentifiers: [],
            expectedVersion: "1", expectedBuildNumber: "1", teamIdentifier: nil,
            markerVersion: 2, canReconcileFromInventory: true, pendingSnapshot: nil,
            expiryDate: nil, wasInstalledBeforeAttempt: false, startedAt: Date()
        )
        try await journal.begin(entry)
        let recovery = AppRecordRecovery(
            appStore: environment.appStore, fileStore: environment.fileStore,
            deviceScanner: OfflineIconInstalledAppScanner(bundleIdentifier: entry.bundleIdentifier, iconData: Data()),
            installRecoveryJournal: journal
        )
        let result = await recovery.restoreInstalledApps(localInventoryOnly: true, installationsOnly: true)
        #expect(result.stage == "done")
        #expect(result.installAttemptsReconciled == 0)
        #expect(try await journal.entries() == [entry])
        #expect(try await environment.appStore.fetchAll().isEmpty)
    }

    @Test
    func restoresPendingRecordFromAPreservedOriginalIPA() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let appID = UUID()
        let staged = try await environment.fileStore.stage(sourceURL: source)
        _ = try await environment.fileStore.commit(
            staged: staged,
            appID: appID,
            iconData: nil
        )

        try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore
        ).restoreMissingRecords()

        let records = try await environment.appStore.fetchAll()
        let restored = try #require(records.first)
        #expect(restored.id == appID)
        #expect(restored.originalBundleIdentifier == "com.example.demo")
        #expect(restored.state == .imported)
        #expect(restored.accountID == nil)
    }

    @Test
    func orphanWithSignedIPAIsRecoveredAsSignedAwaitingVerification() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let appID = UUID()
        let staged = try await environment.fileStore.stage(sourceURL: source)
        _ = try await environment.fileStore.commit(staged: staged, appID: appID, iconData: nil)
        _ = try await environment.fileStore.storeSignedIPA(sourceURL: source, appID: appID)

        try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore
        ).restoreMissingRecords()

        let restored = try #require(try await environment.appStore.fetchAll().first)
        #expect(restored.state == .signed)
        #expect(restored.signedArtifactStatus == .awaitingVerification)
        #expect(restored.signedIPASHA256?.isEmpty == false)
        #expect(restored.accountID == nil)
    }

    @Test
    func doesNotCreateADuplicateForAnExistingSealRecord() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let source = try IPAArchiveFixture.make(
            apps: [.init(bundleIdentifier: "com.mjorb.seal")]
        )
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let staleAppID = UUID()
        let currentAppID = UUID()
        let staged = try await environment.fileStore.stage(sourceURL: source)
        _ = try await environment.fileStore.commit(
            staged: staged,
            appID: staleAppID,
            iconData: nil
        )
        let currentStaged = try await environment.fileStore.stage(sourceURL: source)
        let files = try await environment.fileStore.commit(
            staged: currentStaged,
            appID: currentAppID,
            iconData: nil
        )
        try await environment.appStore.save(
            AppRecord(
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                size: 1,
                state: .installed,
                ipaRelativePath: files.ipaRelativePath,
                isSeal: true,
                importedAt: Date()
            )
        )

        try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore
        ).restoreMissingRecords()

        #expect(try await environment.appStore.fetchAll().count == 1)
    }

    @Test
    func persistsIconReadFromDeviceForRecoveredInstalledApp() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )
        let scanner = FakeInstalledAppScanner(
            bundleIdentifier: bundleIdentifier,
            iconData: iconData
        )

        try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: scanner
        ).restoreMissingRecords()

        let recovered = try #require(try await environment.appStore.fetchAll().first)
        let iconPath = try #require(recovered.iconRelativePath)
        #expect(try await environment.fileStore.read(relativePath: iconPath) == iconData)
    }

    @Test
    func recoversInstalledSideloadedAppWhenProfileDetailsAreUnavailable() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )

        let summary = try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: FakeInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: iconData,
                profilesUnavailable: true
            )
        ).restoreMissingRecords()

        let recovered = try #require(try await environment.appStore.fetchAll().first)
        #expect(summary.recovered == 1)
        #expect(recovered.state == .installed)
        #expect(recovered.mappedBundleIdentifier == bundleIdentifier)
        #expect(recovered.name == "Demo")
        #expect(recovered.provisioningProfileExpirationDate == nil)
        #expect(recovered.needsIPAImport)
        let iconPath = try #require(recovered.iconRelativePath)
        #expect(try await environment.fileStore.read(relativePath: iconPath) == iconData)
    }

    @Test
    func doesNotRecoverUnmarkedDeviceAppFromMatchingProfile() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let summary = try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: FakeInstalledAppScanner(
                bundleIdentifier: "com.example.other.ABCDE12345",
                iconData: Data([0x01]),
                hasSealMarker: false
            )
        ).restoreMissingRecords()

        #expect(summary.recovered == 0)
        #expect(try await environment.appStore.fetchAll().isEmpty)
    }

    @Test
    func restoresLocalTeamMappedAppAndRenewalProfileMetadata() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "ABCDE12345",
            teamName: "Team",
            certificateSerialNumber: "ABC123",
            selectedCertificateSerialNumber: "ABC123",
            lastVerifiedAt: Date()
        )
        let summary = try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            accountsProvider: { [account] },
            deviceScanner: LocalProfileInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: iconData
            )
        ).restoreMissingRecords()

        let recovered = try #require(try await environment.appStore.fetchAll().first)
        #expect(summary.recovered == 1)
        #expect(recovered.name == "Demo")
        #expect(recovered.version == "2.5")
        #expect(recovered.iconRelativePath != nil)
        #expect(recovered.signingTeamID == account.teamID)
        #expect(recovered.certificateSerialNumber == nil)
        #expect(recovered.signingTargets.count == 1)
        #expect(recovered.signingTargets.first?.entitlements.isEmpty == false)
        #expect(recovered.isSealManagedRenewalCandidate)
        #expect(ProfileOnlyRenewalPolicy.evaluate(app: recovered)
                == .eligible(targetBundleIdentifiers: [bundleIdentifier]))
    }

    @Test
    func repairsLegacyInstalledRecordWhoseRecoveryFlagsWereNotSaved() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "ABCDE12345",
            teamName: "Team",
            certificateSerialNumber: "ABC123",
            selectedCertificateSerialNumber: "ABC123",
            lastVerifiedAt: Date()
        )
        let appID = UUID()
        try await environment.appStore.save(
            AppRecord(
                id: appID,
                originalBundleIdentifier: "com.example.demo",
                mappedBundleIdentifier: bundleIdentifier,
                name: bundleIdentifier,
                version: "2.5",
                buildNumber: "25",
                size: 0,
                state: .installed,
                signingTeamID: account.teamID,
                ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
                importedAt: Date()
            )
        )

        _ = await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            accountsProvider: { [account] },
            deviceScanner: LocalProfileInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: Data([0x01])
            )
        ).restoreInstalledApps()

        let recovered = try #require(try await environment.appStore.fetchAll().first)
        #expect(recovered.needsIPAImport)
        #expect(recovered.importWarnings.contains(AppRecord.deviceRecoveryWarning))
        #expect(recovered.certificateSerialNumber == nil)
        #expect(recovered.isSealManagedRenewalCandidate)
        #expect(ProfileOnlyRenewalPolicy.evaluate(app: recovered)
                == .eligible(targetBundleIdentifiers: [bundleIdentifier]))
    }

    @Test
    func localInventoryRecoveryCompletesWithoutProfileServiceOrDeviceTunnel() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "ABCDE12345",
            teamName: "Team",
            certificateSerialNumber: "ABC123",
            selectedCertificateSerialNumber: "ABC123",
            lastVerifiedAt: Date()
        )

        let summary = try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            accountsProvider: { [account] },
            deviceScanner: LocalOnlyInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: Data([0x01])
            )
        ).restoreMissingRecords(localInventoryOnly: true)

        let record = try #require(try await environment.appStore.fetchAll().first)
        #expect(summary.recovered == 1)
        #expect(record.state == .installed)
        #expect(record.signingTeamID == "ABCDE12345")
        #expect(record.needsIPAImport)
    }

    @Test
    func fillsMissingIconForExistingDeviceScannedRecordWithoutIPA() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let appID = UUID()
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )
        try await environment.appStore.save(
            AppRecord(
                id: appID,
                originalBundleIdentifier: "com.example.demo",
                mappedBundleIdentifier: bundleIdentifier,
                name: "Demo",
                version: "1.0",
                buildNumber: "1",
                size: 0,
                state: .installed,
                signingTeamID: "ABCDE12345",
                ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
                needsIPAImport: true,
                importedAt: Date()
            )
        )
        let scanner = FakeInstalledAppScanner(
            bundleIdentifier: bundleIdentifier,
            iconData: iconData
        )

        try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: scanner
        ).restoreMissingRecords()

        let records = try await environment.appStore.fetchAll()
        #expect(records.count == 1)
        let iconPath = try #require(records.first?.iconRelativePath)
        #expect(try await environment.fileStore.read(relativePath: iconPath) == iconData)
    }

    @Test
    func refreshesRecoveredAppNameVersionIdentityAndIconFromDeviceSources() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "org.example.folia"
        let appID = UUID()
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "ABCDE12345",
            teamName: "Team",
            certificateSerialNumber: "ABC123",
            selectedCertificateSerialNumber: "ABC123",
            lastVerifiedAt: Date()
        )
        try await environment.appStore.save(
            AppRecord(
                id: appID,
                originalBundleIdentifier: bundleIdentifier,
                mappedBundleIdentifier: bundleIdentifier,
                name: bundleIdentifier,
                version: "",
                buildNumber: "",
                size: 0,
                state: .installed,
                ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
                needsIPAImport: true,
                importedAt: Date(),
                importWarnings: [AppRecord.deviceRecoveryWarning]
            )
        )
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )

        _ = await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            accountsProvider: { [account] },
            deviceScanner: LocalProfileInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: iconData
            )
        ).restoreInstalledApps()

        let recovered = try #require(try await environment.appStore.fetchAll().first)
        #expect(recovered.name == "Demo")
        #expect(recovered.version == "2.5")
        #expect(recovered.buildNumber == "25")
        #expect(recovered.signingTeamID == "ABCDE12345")
        #expect(recovered.accountID == account.id)
        #expect(recovered.signingTargets.count == 1)
        let iconPath = try #require(recovered.iconRelativePath)
        #expect(try await environment.fileStore.read(relativePath: iconPath) == iconData)
    }

    @Test
    func repairsKnownRecordIconWhenProfileAndDeviceListScansAreUnavailable() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let bundleIdentifier = "com.example.demo.ABCDE12345"
        let appID = UUID()
        let iconData = try #require(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=")
        )
        try await environment.appStore.save(
            AppRecord(
                id: appID,
                originalBundleIdentifier: "com.example.demo",
                mappedBundleIdentifier: bundleIdentifier,
                name: "Demo",
                version: "1.0",
                buildNumber: "1",
                size: 0,
                state: .installed,
                signingTeamID: "ABCDE12345",
                lastInstalledAt: Date(),
                ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
                needsIPAImport: true,
                importedAt: Date()
            )
        )

        let summary = try await AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: OfflineIconInstalledAppScanner(
                bundleIdentifier: bundleIdentifier,
                iconData: iconData
            )
        ).restoreMissingRecords()

        let record = try #require(try await environment.appStore.fetchAll().first)
        let iconPath = try #require(record.iconRelativePath)
        #expect(summary.iconsUpdated == 1)
        #expect(try await environment.fileStore.read(relativePath: iconPath) == iconData)
    }

    @Test
    func reconnectsVerifiedCertificateInstallationToTheOriginalIPA() async throws {
        let environment = try makeEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.root) }
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let originalID = UUID()
        let staged = try await environment.fileStore.stage(sourceURL: source)
        let files = try await environment.fileStore.commit(staged: staged, appID: originalID, iconData: nil)
        let signedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let expiry = signedAt.addingTimeInterval(86_400)
        let profileUUID = UUID().uuidString
        let bundleIdentifier = "com.example.demo.🥹"
        let unrelatedID = UUID()
        let placeholderID = UUID()
        for (id, date) in [(originalID, signedAt), (unrelatedID, signedAt.addingTimeInterval(1))] {
            try await environment.appStore.save(AppRecord(
                id: id, originalBundleIdentifier: "com.example.demo",
                name: "Demo", version: "2.5", buildNumber: "25", size: 1,
                state: .imported, lastSignedAt: date,
                ipaRelativePath: id == originalID ? files.ipaRelativePath : "Apps/\(id.uuidString)/Original.ipa",
                signedArtifactStatus: .missing, isSeal: false, importedAt: date
            ))
        }
        try await environment.appStore.save(AppRecord(
            id: placeholderID, originalBundleIdentifier: bundleIdentifier,
            mappedBundleIdentifier: bundleIdentifier,
            name: "Recovered", version: "2.5", buildNumber: "25", size: 0,
            state: .installed, ipaRelativePath: "Apps/\(placeholderID.uuidString)/Original.ipa",
            installedAppMarkerVersion: SealInstalledAppMarker.version,
            needsIPAImport: true, isSeal: false, importedAt: Date(),
            importWarnings: [AppRecord.deviceRecoveryWarning]
        ))
        let recovery = AppRecordRecovery(
            appStore: environment.appStore,
            fileStore: environment.fileStore,
            deviceScanner: LocalOnlyInstalledAppScanner(
                bundleIdentifier: bundleIdentifier, iconData: Data(),
                signingEvidence: .init(
                    source: .importedCertificate, serial: "ABCD", signedAt: signedAt,
                    team: "ABCDE12345", installedProfile: .init(uuid: profileUUID, expirationDate: expiry)
                )
            )
        )
        _ = await recovery.restoreInstalledApps(localInventoryOnly: true)
        _ = await recovery.restoreInstalledApps(localInventoryOnly: true)

        let records = try await environment.appStore.fetchAll()
        #expect(Set(records.map(\.id)) == [originalID, unrelatedID])
        let installed = try #require(records.first { $0.id == originalID })
        #expect(installed.belongsInInstalledList)
        #expect(!installed.belongsInUnsignedList)
        #expect(!installed.needsIPAImport)
        #expect(installed.ipaRelativePath == files.ipaRelativePath)
        #expect(installed.usesImportedSigningCertificate)
        #expect(installed.mappedBundleIdentifier == bundleIdentifier)
        #expect(installed.provisioningProfileUUID == profileUUID)
        #expect(installed.expiryDate == expiry)
    }

    private func makeEnvironment() throws -> Environment {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealRecoveryTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        let cache = root.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        return Environment(
            root: root,
            fileStore: AppFileStore(documentsDirectory: documents, cacheDirectory: cache),
            appStore: try CoreDataAppStore(inMemory: true)
        )
    }
}

private extension AppRecordRecoveryTests {
    struct Environment {
        let root: URL
        let fileStore: AppFileStore
        let appStore: CoreDataAppStore
    }

    struct FakeInstalledAppScanner: InstalledAppScanning {
        let bundleIdentifier: String
        let iconData: Data
        var profilesUnavailable = false
        var hasSealMarker = true

        func scanProfileSummaries() async -> [DeviceProvisioningProfileSummary]? {
            guard profilesUnavailable == false else { return nil }
            return [DeviceProvisioningProfileSummary(
                bundleIdentifier: bundleIdentifier,
                teamIdentifier: "ABCDE12345",
                uuid: "PROFILE-ICON-1",
                name: "Profile",
                creationDate: nil,
                expirationDate: Date(timeIntervalSince1970: 2_100_000_000)
            )]
        }

        func scanUserApplications() async -> [DeviceInstalledApplicationSummary]? {
            [DeviceInstalledApplicationSummary(
                bundleIdentifier: bundleIdentifier,
                displayName: "Demo",
                shortVersion: "1.0",
                buildNumber: "1",
                profileValidated: true,
                sealManagedMarkerVersion: hasSealMarker ? SealInstalledAppMarker.version : nil
            )]
        }

        func scanIconData(for normalizedBundleIdentifiers: Set<String>) async -> [String: Data] {
            guard normalizedBundleIdentifiers.contains(bundleIdentifier.lowercased()) else { return [:] }
            return [bundleIdentifier.lowercased(): iconData]
        }

        func scanConfirmedInstalledBundleIdentifiers(
            candidates: [String],
            positiveControl: String?
        ) async -> Set<String>? {
            Set(candidates.map(InstalledRecordRecoveryPolicy.normalizedBundleIdentifier))
        }
    }

    struct OfflineIconInstalledAppScanner: InstalledAppScanning {
        let bundleIdentifier: String
        let iconData: Data

        func scanProfileSummaries() async -> [DeviceProvisioningProfileSummary]? { nil }

        func scanUserApplications() async -> [DeviceInstalledApplicationSummary]? { nil }

        func scanIconData(for normalizedBundleIdentifiers: Set<String>) async -> [String: Data] {
            normalizedBundleIdentifiers.contains(bundleIdentifier.lowercased())
                ? [bundleIdentifier.lowercased(): iconData]
                : [:]
        }

        func scanConfirmedInstalledBundleIdentifiers(
            candidates: [String],
            positiveControl: String?
        ) async -> Set<String>? { nil }
    }

    struct LocalOnlyInstalledAppScanner: InstalledAppScanning {
        let bundleIdentifier: String
        let iconData: Data
        var signingEvidence: SealInstalledAppMarker.Evidence? = nil

        func scanProfileSummaries() async -> [DeviceProvisioningProfileSummary]? {
            Issue.record("Local recovery must not probe the profile service")
            return nil
        }

        func scanUserApplications() async -> [DeviceInstalledApplicationSummary]? {
            Issue.record("Local recovery must not require an installation-proxy scan")
            return nil
        }

        func scanLocalApplications() async -> [DeviceInstalledApplicationSummary]? {
            [DeviceInstalledApplicationSummary(
                bundleIdentifier: bundleIdentifier,
                displayName: "Demo",
                shortVersion: "2.5",
                buildNumber: "25",
                profileValidated: nil,
                sealManagedMarkerVersion: SealInstalledAppMarker.version,
                signingEvidence: signingEvidence
            )]
        }

        func scanIconData(for normalizedBundleIdentifiers: Set<String>) async -> [String: Data] {
            normalizedBundleIdentifiers.contains(bundleIdentifier.lowercased())
                ? [bundleIdentifier.lowercased(): iconData]
                : [:]
        }

        func scanConfirmedInstalledBundleIdentifiers(
            candidates: [String],
            positiveControl: String?
        ) async -> Set<String>? { nil }
    }

    struct LocalProfileInstalledAppScanner: InstalledAppScanning {
        let bundleIdentifier: String
        let iconData: Data

        func scanProfileSummaries() async -> [DeviceProvisioningProfileSummary]? {
            let binding = ProvisioningProfileBinding(
                bundleIdentifier: bundleIdentifier,
                profileUUID: "PROFILE-LOCAL-1",
                profileName: "Demo",
                teamIdentifier: "ABCDE12345",
                creationDate: Date(timeIntervalSince1970: 1_700_000_000),
                expirationDate: Date(timeIntervalSince1970: 2_100_000_000),
                certificateSerialNumbers: ["ABC123"],
                deviceIdentifiers: ["DEVICE12345"],
                entitlements: [
                    "application-identifier": .string("ABCDE12345.\(bundleIdentifier)"),
                    "get-task-allow": .bool(true)
                ]
            )
            return [DeviceProvisioningProfileSummary(
                bundleIdentifier: bundleIdentifier,
                teamIdentifier: "ABCDE12345",
                uuid: binding.profileUUID,
                name: binding.profileName,
                creationDate: binding.creationDate,
                expirationDate: binding.expirationDate,
                binding: binding
            )]
        }

        func scanUserApplications() async -> [DeviceInstalledApplicationSummary]? { nil }

        func scanLocalApplications() async -> [DeviceInstalledApplicationSummary]? {
            [DeviceInstalledApplicationSummary(
                bundleIdentifier: bundleIdentifier,
                displayName: "Demo",
                shortVersion: "2.5",
                buildNumber: "25",
                profileValidated: nil,
                teamIdentifier: "ABCDE12345",
                sealManagedMarkerVersion: SealInstalledAppMarker.version
            )]
        }

        func scanIconData(for normalizedBundleIdentifiers: Set<String>) async -> [String: Data] {
            normalizedBundleIdentifiers.contains(bundleIdentifier.lowercased())
                ? [bundleIdentifier.lowercased(): iconData]
                : [:]
        }

        func scanConfirmedInstalledBundleIdentifiers(
            candidates: [String],
            positiveControl: String?
        ) async -> Set<String>? { nil }
    }
}
