import Foundation
import Testing
@testable import Seal

struct SelfAppRegistrarTests {
    @Test
    func readsExtensionsFromTheRunningAppBundle() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "SealExtensionMetadata-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let extensionURL = root.appending(path: "PlugIns/SealLiveActivity.appex", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: extensionURL, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.mjorb.seal.LiveActivity",
            "CFBundleName": "SealLiveActivity",
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: extensionURL.appending(path: "Info.plist"))

        let records = try #require(
            SelfAppMetadata.readExtensionRecords(bundleURL: root, installedIdentity: nil)
        )

        #expect(records.count == 1)
        #expect(records[0].name == "SealLiveActivity")
        #expect(records[0].mappedBundleIdentifier == "com.mjorb.seal.LiveActivity")
        #expect(records[0].kind == .widget)
    }

    @Test
    func sameVersionRegistrationBackfillsRunningExtensions() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var seal = makeSealRecord(
            fixture,
            expiry: Date(timeIntervalSince1970: 1_700_000_000),
            profileUUID: "PROFILE",
            profileName: "Seal"
        )
        seal.state = .signed
        seal.mappedBundleIdentifier = "com.mjorb.seal"
        seal.signingTeamID = "TEAM000001"
        seal.certificateSerialNumber = "SERIAL"
        seal.hasPendingSelfUpdateSource = true
        try await fixture.appStore.save(seal)
        let extensionRecord = AppExtensionRecord(
            name: "SealLiveActivity",
            originalBundleIdentifier: "com.mjorb.seal.LiveActivity",
            mappedBundleIdentifier: "com.mjorb.seal.LiveActivity",
            kind: .widget
        )
        let metadata = SelfAppMetadata(
            bundleURL: fixture.currentBundle,
            bundleIdentifier: "com.mjorb.seal",
            originalBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            iconData: nil,
            expirationDate: nil,
            signingTeamIdentifier: nil,
            signingApplicationIdentifier: nil,
            extensionRecords: [extensionRecord]
        )

        try await makeRegistrar(fixture, metadata: metadata).ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.extensions.count == 1)
        #expect(updated.extensions.first?.mappedBundleIdentifier == "com.mjorb.seal.LiveActivity")
        #expect(updated.state == .installed)

        let runningIdentity = InstalledIdentity(
            bundleURL: fixture.currentBundle,
            version: "1.0",
            buildNumber: "1",
            targets: [
                SignedTargetIdentity(
                    kind: .mainApp,
                    bundleIdentifier: "com.mjorb.seal",
                    teamIdentifier: "TEAM000001",
                    applicationIdentifier: "TEAM000001.com.mjorb.seal",
                    profileUUID: "PROFILE",
                    profileExpirationDate: Date(timeIntervalSince1970: 1_700_000_000),
                    signerSerialNumber: "SERIAL",
                    signerCertificateSHA256: "CERTSHA",
                    status: .complete
                ),
                SignedTargetIdentity(
                    kind: .appExtension,
                    bundleIdentifier: "com.mjorb.seal.LiveActivity",
                    teamIdentifier: "TEAM000001",
                    applicationIdentifier: "TEAM000001.com.mjorb.seal.LiveActivity",
                    profileUUID: "EXT-PROFILE",
                    profileExpirationDate: Date(timeIntervalSince1970: 1_700_000_000),
                    signerSerialNumber: "SERIAL",
                    signerCertificateSHA256: "CERTSHA",
                    status: .complete
                )
            ],
            readErrors: []
        )
        let liveIdentity = ProfileOnlyRenewalPolicy.liveIdentity(
            installedIdentity: runningIdentity,
            runningVersion: "1.0",
            app: updated
        )
        #expect(
            ProfileOnlyRenewalPolicy.evaluate(app: updated, liveIdentity: liveIdentity)
                == .eligible(targetBundleIdentifiers: ["com.mjorb.seal", "com.mjorb.seal.LiveActivity"])
        )
    }

    @Test
    func preservesTheFirstOriginalBundleIdentifierAcrossSelfUpdates() {
        #expect(
            SelfAppBundleIdentity.originalBundleIdentifier(
                currentBundleIdentifier: "com.mjorb.seal.apps.renewed",
                declaredOriginalBundleIdentifier: "com.mjorb.seal",
                existingOriginalBundleIdentifier: "com.mjorb.seal"
            ) == "com.mjorb.seal"
        )
    }

    @Test
    func usesEmbeddedOriginalBundleIdentifierAfterTheAppContainerChanges() {
        #expect(
            SelfAppBundleIdentity.originalBundleIdentifier(
                currentBundleIdentifier: "com.mjorb.seal.apps.renewed",
                declaredOriginalBundleIdentifier: "com.mjorb.seal",
                existingOriginalBundleIdentifier: nil
            ) == "com.mjorb.seal"
        )
    }

    @Test
    func usesTheCurrentIdentifierOnlyForFirstRegistration() {
        #expect(
            SelfAppBundleIdentity.originalBundleIdentifier(
                currentBundleIdentifier: "com.mjorb.seal",
                declaredOriginalBundleIdentifier: nil,
                existingOriginalBundleIdentifier: nil
            ) == "com.mjorb.seal"
        )
    }

    @Test
    func matchesTheInstalledProfileTeamToTheStoredAccount() {
        let expectedID = UUID()
        let accounts = [
            AppleAccountRecord(
                maskedEmail: "other@icloud.com",
                accountIdentifier: "other",
                teamID: "OTHERTEAM",
                teamName: "Other",
                lastVerifiedAt: .distantPast
            ),
            AppleAccountRecord(
                id: expectedID,
                maskedEmail: "te***@example.com",
                accountIdentifier: "current",
                teamID: "TTEAM000001",
                teamName: "Current",
                lastVerifiedAt: .now
            )
        ]

        #expect(
            SelfAppAccountBinding.matchedAccountID(
                teamIdentifier: "tteam000001",
                accounts: accounts
            ) == expectedID
        )
    }

    @Test
    func profileTeamWithoutSavedMatchDoesNotReuseStaleAccount() {
        let staleAccountID = UUID()

        #expect(
            SelfAppAccountBinding.resolvedAccountID(
                teamIdentifier: "CURRENTTEAM",
                accounts: [],
                fallbackAccountID: staleAccountID
            ) == nil
        )
    }

    @Test
    func missingProfileTeamFallsBackToStoredAccount() {
        let storedAccountID = UUID()

        #expect(
            SelfAppAccountBinding.resolvedAccountID(
                teamIdentifier: nil,
                accounts: [],
                fallbackAccountID: storedAccountID
            ) == storedAccountID
        )
    }

    @Test
    func doesNotReuseAnUnrelatedLegacySealRecord() {
        let stale = AppRecord(
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.dmj",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: "Apps/stale.ipa",
            preferredBundleIdentifier: "com.mjorb.seal.dmj",
            isSeal: true,
            importedAt: .distantPast
        )

        #expect(
            SelfAppRecordSelection.preferredExistingSealRecord(
                in: [stale],
                currentBundleIdentifier: "com.mjorb.seal.tteam000001"
            ) == nil
        )
    }

    @Test
    func originalIdentifierDoesNotOverrideAStaleInstalledIdentifier() {
        let stale = AppRecord(
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.dmj",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: "Apps/stale.ipa",
            preferredBundleIdentifier: "com.mjorb.seal.dmj",
            isSeal: true,
            importedAt: .distantPast
        )

        #expect(
            SelfAppRecordSelection.preferredExistingSealRecord(
                in: [stale],
                currentBundleIdentifier: "com.mjorb.seal"
            ) == nil
        )
    }

    @Test
    func reusesTheRecordThatMatchesTheCurrentInstalledBundleIdentifier() {
        let matching = AppRecord(
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.tteam000001",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: "Apps/current.ipa",
            preferredBundleIdentifier: "com.mjorb.seal.tteam000001",
            isSeal: true,
            importedAt: .now
        )

        #expect(
            SelfAppRecordSelection.preferredExistingSealRecord(
                in: [matching],
                currentBundleIdentifier: "com.mjorb.seal.tteam000001"
            )?.id == matching.id
        )
    }

    @Test
    func prefersInstalledSealRecordOverNewerPendingSelfUpdate() {
        let installed = AppRecord(
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.tteam000001",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            ipaRelativePath: "Apps/installed/Original.ipa",
            preferredBundleIdentifier: "com.mjorb.seal.tteam000001",
            isSeal: true,
            importedAt: Date(timeIntervalSince1970: 100)
        )
        let pendingUpdate = AppRecord(
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.tteam000001",
            name: "Seal",
            version: "1.1",
            buildNumber: "2",
            size: 1,
            state: .imported,
            ipaRelativePath: "Apps/update/Original.ipa",
            preferredBundleIdentifier: "com.mjorb.seal.tteam000001",
            isSeal: true,
            isPinned: true,
            importedAt: Date(timeIntervalSince1970: 200),
            replacesInstalledAppID: installed.id
        )

        #expect(
            SelfAppRecordSelection.preferredExistingSealRecord(
                in: [pendingUpdate, installed],
                currentBundleIdentifier: "com.mjorb.seal.tteam000001"
            )?.id == installed.id
        )
    }

    @Test
    func settlesInstalledSelfUpdateWhenPreviousRecordWasAlreadyRemoved() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let previousRecordID = UUID()
        let updateID = UUID()
        let updatePath = "Apps/\(updateID.uuidString)/Original.ipa"
        let updateURL = fixture.root
            .appending(path: "Documents", directoryHint: .isDirectory)
            .appending(path: updatePath)
        try FileManager.default.createDirectory(
            at: updateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("installed-update".utf8).write(to: updateURL)
        var pendingUpdate = AppRecord(
            id: updateID,
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 100,
            state: .signed,
            accountID: UUID(),
            signingTeamID: "TEAM000001",
            ipaRelativePath: updatePath,
            hasPendingSelfUpdateSource: true,
            pendingUpdateSourceFingerprint: "confirmed-update",
            isSeal: true,
            isPinned: true,
            importedAt: .now,
            replacesInstalledAppID: previousRecordID
        )
        pendingUpdate.signedArtifactStatus = .available
        try await fixture.appStore.save(pendingUpdate)

        let expiry = Date(timeIntervalSince1970: 1_750_000_000)
        let runningIdentity = InstalledIdentity(
            bundleURL: fixture.currentBundle,
            version: "1.0",
            buildNumber: "1",
            targets: [
                SignedTargetIdentity(
                    kind: .mainApp,
                    bundleIdentifier: "com.mjorb.seal",
                    teamIdentifier: "TEAM000001",
                    applicationIdentifier: "TEAM000001.com.mjorb.seal",
                    profileUUID: "CONFIRMED-PROFILE",
                    profileExpirationDate: expiry,
                    signerSerialNumber: "SERIAL",
                    signerCertificateSHA256: "CERTSHA",
                    status: .complete
                )
            ],
            readErrors: []
        )
        let registrar = SelfAppRegistrar(
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: expiry,
                signingTeamIdentifier: "TEAM000001",
                signingApplicationIdentifier: nil,
                provisioningProfileUUID: "CONFIRMED-PROFILE",
                provisioningProfileName: "Seal",
                installedIdentity: runningIdentity
            ),
            appStore: fixture.appStore,
            accountRepository: EmptyAccountRepository(),
            fileStore: fixture.fileStore,
            selfReplacement: FakeSelfReplacing(
                reconcileAction: .settle,
                settled: SettledSelfReplacement(
                    transactionID: UUID(),
                    installedIdentity: runningIdentity,
                    mainBundleIdentifier: "com.mjorb.seal",
                    mainProfileUUID: "CONFIRMED-PROFILE",
                    transactionStartedAt: Date(timeIntervalSince1970: 100),
                    installedIdentityReadAt: Date()
                )
            )
        )

        try await registrar.ensureRegistered()

        let records = try await fixture.appStore.fetchAll()
        let installed = try #require(records.first)
        #expect(records.count == 1)
        #expect(installed.id == updateID)
        #expect(installed.state == .installed)
        #expect(installed.replacesInstalledAppID == nil)
        #expect(installed.provisioningProfileUUID == "CONFIRMED-PROFILE")
    }

    @Test
    func doesNotOverwriteAnImportedSealUpdateSourceDuringStartupSync() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "SealSelfRegistrar-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        let cache = root.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let appStore = try CoreDataAppStore(inMemory: true)
        let fileStore = AppFileStore(documentsDirectory: documents, cacheDirectory: cache)
        let sealID = UUID()
        let importedPath = "Apps/\(sealID.uuidString)/Original.ipa"
        let importedURL = documents.appending(path: importedPath)
        try FileManager.default.createDirectory(
            at: importedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("imported-seal-update".utf8).write(to: importedURL)
        let pendingUpdate = AppRecord(
            id: sealID,
            originalBundleIdentifier: "com.mjorb.seal",
            mappedBundleIdentifier: "com.mjorb.seal.TEAM000001",
            name: "Seal",
            version: "2.0",
            buildNumber: "82",
            size: 100,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: importedPath,
            preferredBundleIdentifier: "com.mjorb.seal.TEAM000001",
            hasPendingSelfUpdateSource: true,
            isSeal: true,
            isPinned: true,
            importedAt: .distantPast
        )
        try await appStore.save(pendingUpdate)
        let currentBundle = root.appending(path: "CurrentSeal.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: currentBundle, withIntermediateDirectories: true)
        let registrar = SelfAppRegistrar(
            metadata: SelfAppMetadata(
                bundleURL: currentBundle,
                bundleIdentifier: "com.mjorb.seal.TEAM000001",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: nil,
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil
            ),
            appStore: appStore,
            accountRepository: EmptyAccountRepository(),
            fileStore: fileStore
        )

        try await registrar.ensureRegistered()

        let records = try await appStore.fetchAll()
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.id == sealID)
        #expect(record.version == "2.0")
        #expect(record.hasPendingSelfUpdateSource)
        #expect(try Data(contentsOf: importedURL) == Data("imported-seal-update".utf8))
    }

    /// R07：同版本续签会换掉 profile（新 UUID、新有效期）但**版本号不变**。
    /// 只比版本号就会漏掉结算，数据库里的有效期会永远停在旧值。
    @Test
    func sameVersionRenewalSettlesProfileIdentityFromTheRunningBundle() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let oldExpiry = Date(timeIntervalSince1970: 1_700_000_000)
        let newExpiry = Date(timeIntervalSince1970: 1_750_000_000)
        let logStore = SealLogStore(
            fileURL: fixture.root.appending(path: "Logs.json"),
            fileProtector: MarkerFileProtector()
        )
        try await fixture.appStore.save(
            makeSealRecord(
                fixture,
                expiry: oldExpiry,
                profileUUID: "OLD-PROFILE",
                profileName: "Seal"
            )
        )

        let registrar = makeRegistrar(
            fixture,
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",            // ← 版本号与记录一致
                buildNumber: "1",
                iconData: nil,
                expirationDate: newExpiry,
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil,
                provisioningProfileUUID: "NEW-PROFILE",
                provisioningProfileName: "Seal Renewed",
                provisioningProfileCreationDate: nil
            )
        )

        try await registrar.ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.provisioningProfileUUID == "NEW-PROFILE")
        #expect(updated.provisioningProfileName == "Seal Renewed")
        #expect(updated.expiryDate == newExpiry)
        #expect(updated.provisioningProfileExpirationDate == newExpiry)
    }

    @Test
    func runningUpdatedSealClearsStaleReplacementLinkAtLaunch() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let predecessorID = UUID()
        var pendingUpdate = makeSealRecord(
            fixture,
            expiry: Date(timeIntervalSince1970: 1_750_000_000),
            profileUUID: "UPDATED-PROFILE",
            profileName: "Seal"
        )
        pendingUpdate.mappedBundleIdentifier = "com.mjorb.seal"
        pendingUpdate.state = .signed
        pendingUpdate.hasPendingSelfUpdateSource = true
        pendingUpdate.pendingUpdateSourceFingerprint = "installed-update"
        pendingUpdate.replacesInstalledAppID = predecessorID
        try await fixture.appStore.save(pendingUpdate)

        let registrar = makeRegistrar(
            fixture,
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: Date(timeIntervalSince1970: 1_750_000_000),
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil
            )
        )

        try await registrar.ensureRegistered()

        let records = try await fixture.appStore.fetchAll()
        let installed = try #require(records.first)
        #expect(records.count == 1)
        #expect(installed.belongsInInstalledList)
        #expect(installed.belongsInUnsignedList == false)
        #expect(installed.replacesInstalledAppID == nil)
        #expect(installed.pendingUpdateSourceFingerprint == nil)
        #expect(installed.installedFingerprint == "installed-update")
    }

    @Test
    func sameVersionLaunchDoesNotReplaceRenewedExtensionProfileWithEmbeddedOldProfile() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let renewedExpiry = Date(timeIntervalSince1970: 1_750_000_000)
        var record = makeSealRecord(
            fixture,
            expiry: renewedExpiry,
            profileUUID: "RENEWED-MAIN",
            profileName: "Seal Renewed"
        )
        record.extensions = [
            AppExtensionRecord(
                name: "SealLiveActivity",
                originalBundleIdentifier: "com.mjorb.seal.LiveActivity",
                mappedBundleIdentifier: "com.mjorb.seal.LiveActivity",
                provisioningProfileUUID: "RENEWED-EXTENSION",
                provisioningProfileName: "Seal Extension Renewed",
                provisioningProfileExpirationDate: renewedExpiry,
                certificateSerialNumber: "NEW-CERT"
            )
        ]
        try await fixture.appStore.save(record)

        let embeddedExtension = AppExtensionRecord(
            name: "SealLiveActivity",
            originalBundleIdentifier: "com.mjorb.seal.LiveActivity",
            mappedBundleIdentifier: "com.mjorb.seal.LiveActivity",
            provisioningProfileUUID: "EMBEDDED-OLD",
            provisioningProfileName: "Seal Extension Old",
            provisioningProfileExpirationDate: Date(timeIntervalSince1970: 1_700_000_000),
            certificateSerialNumber: "OLD-CERT"
        )
        let metadata = SelfAppMetadata(
            bundleURL: fixture.currentBundle,
            bundleIdentifier: "com.mjorb.seal",
            originalBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            iconData: nil,
            expirationDate: renewedExpiry,
            signingTeamIdentifier: nil,
            signingApplicationIdentifier: nil,
            extensionRecords: [embeddedExtension]
        )

        try await makeRegistrar(fixture, metadata: metadata).ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.extensions.first?.provisioningProfileUUID == "RENEWED-EXTENSION")
        #expect(updated.extensions.first?.provisioningProfileExpirationDate == renewedExpiry)
        #expect(updated.extensions.first?.certificateSerialNumber == "NEW-CERT")
    }

    /// R07 回归：自更新安装失败（或进程在安装中被系统杀掉）时，记录里那份
    /// 「安装前乐观写入」的新有效期必须被纠正回**运行中旧包**的真实有效期，
    /// 否则 UI 会显示设备上并不存在的到期日，用户直到应用被吊销都收不到提醒。
    @Test
    func failedSelfUpdateRollsBackToTheRunningBundleProfile() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let runningExpiry = Date(timeIntervalSince1970: 1_700_000_000)
        let optimisticallyWrittenExpiry = Date(timeIntervalSince1970: 1_750_000_000)
        // 记录里是「以为装上了」的新值……（旧模型在签名阶段就把顶层乐观推进成这个样子）
        var optimisticRecord = makeSealRecord(
            fixture,
            expiry: optimisticallyWrittenExpiry,
            profileUUID: "NEW-PROFILE",
            profileName: "Seal Renewed"
        )
        // ⚠️ 「自更新失败」的前提就是**导入过自更新源却没装成**。
        // 没有这个标记，启动对账无法把「候选根本没落盘」和「profile-only 续签」区分开 ——
        // 后者设备上**确实**有新 profile（只是运行包里还是旧的 embedded profile），
        // 回盖会把刚续的 profile 打回原地。所以判据必须是这个标记，不是「版本号变了没」。
        optimisticRecord.hasPendingSelfUpdateSource = true
        try await fixture.appStore.save(optimisticRecord)

        // ……但运行中的 Bundle 仍是旧包（profile 是旧的）。
        let registrar = makeRegistrar(
            fixture,
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: runningExpiry,
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil,
                provisioningProfileUUID: "OLD-PROFILE",
                provisioningProfileName: "Seal",
                provisioningProfileCreationDate: nil
            )
        )

        try await registrar.ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.provisioningProfileUUID == "OLD-PROFILE", "必须回滚到运行中包的真实 profile")
        #expect(updated.provisioningProfileName == "Seal")
        #expect(updated.expiryDate == runningExpiry)
        #expect(updated.provisioningProfileExpirationDate == runningExpiry)
    }

    /// R73③（2026-10-08）：`.closeAsNotInstalled` 刚确认「候选没落到设备上」，但草稿是
    /// **签名阶段**写下来的，还留在记录里。而**同版本**续签的自更新失败时，记录版本与
    /// 运行包版本**完全相同** —— 那条「有待安装源且版本不一致」的回滚判据恒为 false，
    /// 于是草稿会被 `commitPendingSnapshot()` 转正，记录从此显示一个设备上并不存在的
    /// 有效期/证书，用户直到被吊销都收不到提醒。
    ///
    /// ⇒ 判据必须由调用方**显式**告诉结算（`candidateConfirmedNotInstalled: true`），
    /// 不能让结算函数从版本号猜。本用例把它钉死。
    @Test
    func sameVersionFailedSelfReplacementDiscardsThePendingSnapshot() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let runningExpiry = Date(timeIntervalSince1970: 1_700_000_000)   // 设备上真正在跑的那份
        let candidateExpiry = Date(timeIntervalSince1970: 1_750_000_000) // 签名阶段乐观写下的那份

        // 顶层 = 设备现实（旧 profile）；草稿 = 签名阶段写下的候选身份（尚未确认落盘）。
        var seal = makeSealRecord(
            fixture,
            expiry: runningExpiry,
            profileUUID: "OLD-PROFILE",
            profileName: "Seal"
        )
        seal.hasPendingSelfUpdateSource = true
        seal.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: candidateExpiry,
            provisioningProfileUUID: "CANDIDATE-PROFILE",
            provisioningProfileName: "Seal Renewed",
            provisioningProfileCreationDate: nil,
            provisioningProfileExpirationDate: candidateExpiry,
            certificateSerialNumber: "CANDIDATE-CERT",
            signingTargets: [],
            extensionSnapshots: []
        )
        try await fixture.appStore.save(seal)

        // 运行包仍是旧包，而且**版本号与记录一致** —— 这正是同版本续签的形态。
        let registrar = SelfAppRegistrar(
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: runningExpiry,
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil,
                provisioningProfileUUID: "OLD-PROFILE",
                provisioningProfileName: "Seal",
                provisioningProfileCreationDate: nil
            ),
            appStore: fixture.appStore,
            accountRepository: EmptyAccountRepository(),
            fileStore: fixture.fileStore,
            selfReplacement: FakeSelfReplacing(
                reconcileAction: .closeAsNotInstalled,
                settled: SettledSelfReplacement(
                    transactionID: UUID(),
                    installedIdentity: InstalledIdentity(
                        bundleURL: fixture.currentBundle,
                        version: "1.0",
                        buildNumber: "1",
                        targets: [],
                        readErrors: []
                    ),
                    mainBundleIdentifier: "com.mjorb.seal",
                    mainProfileUUID: "OLD-PROFILE",
                    transactionStartedAt: Date(timeIntervalSince1970: 100),
                    installedIdentityReadAt: Date()
                )
            )
        )

        try await registrar.ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.pendingSignedSnapshot == nil, "候选已确认没落盘 ⇒ 草稿必须丢弃，绝不能转正")
        #expect(updated.provisioningProfileUUID == "OLD-PROFILE", "顶层必须是设备上真正在跑的那份 profile")
        #expect(updated.provisioningProfileName == "Seal")
        #expect(updated.expiryDate == runningExpiry)
        #expect(updated.provisioningProfileExpirationDate == runningExpiry)
        // 转正会把草稿里的候选证书序列号写到顶层 —— 这是「草稿真的没被转正」的第二个信号。
        #expect(updated.certificateSerialNumber != "CANDIDATE-CERT")
    }

    /// 运行包读不到 profile 身份时（解析失败）不得凭空改写已有值 —— 只保留 Team/账号回补。
    @Test
    func missingProfileIdentityLeavesStoredProfileFieldsAlone() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let storedExpiry = Date(timeIntervalSince1970: 1_700_000_000)
        try await fixture.appStore.save(
            makeSealRecord(
                fixture,
                expiry: storedExpiry,
                profileUUID: "KEEP-ME",
                profileName: "Seal"
            )
        )

        let registrar = makeRegistrar(
            fixture,
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: nil,
                signingTeamIdentifier: nil,
                signingApplicationIdentifier: nil
            )
        )

        try await registrar.ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        #expect(updated.provisioningProfileUUID == "KEEP-ME")
        #expect(updated.expiryDate == storedExpiry)
    }

    /// 2026-10-02：自替换结算成功后必须清除待安装源指纹（自愈）。
    ///
    /// 指纹是导入 Seal 自身 IPA 时写入的；不清掉的话，同版本导入的包会在**每次**
    /// 续签时都被 `hasPendingUpdateSource` 判成「有待安装更新」⇒ 每次续签都完整重装
    /// —— 1.3.17「续签全都要重装」的坑会回来。
    ///
    /// 注意 `hasPendingSelfUpdateSource` 在这里刻意不清：自替换走不到
    /// `SigningCoordinator` 的普通安装路径，那个标志的语义是「导入过自更新源」，
    /// 由启动时的待安装分支按版本/文件存在性解读。
    @Test
    func successfulSelfReplacementSettlementClearsPendingUpdateSourceFingerprint() async throws {
        let fixture = try makeSealFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let logStore = SealLogStore(
            fileURL: fixture.root.appending(path: "Logs.json"),
            fileProtector: MarkerFileProtector()
        )
        var seal = makeSealRecord(
            fixture,
            expiry: Date(timeIntervalSince1970: 1_700_000_000),
            profileUUID: "OLD-PROFILE",
            profileName: "Seal"
        )
        seal.state = .signed
        seal.hasPendingSelfUpdateSource = true
        seal.pendingUpdateSourceFingerprint = "sha256-of-imported-update"
        try await fixture.appStore.save(seal)

        let newExpiry = Date(timeIntervalSince1970: 1_750_000_000)
        let installedIdentity = InstalledIdentity(
            bundleURL: fixture.currentBundle,
            version: "1.0",
            buildNumber: "1",
            targets: [
                SignedTargetIdentity(
                    kind: .mainApp,
                    bundleIdentifier: "com.mjorb.seal",
                    teamIdentifier: "TEAM000001",
                    applicationIdentifier: "TEAM000001.com.mjorb.seal",
                    profileUUID: "NEW-PROFILE",
                    profileExpirationDate: newExpiry,
                    signerSerialNumber: "SERIAL",
                    signerCertificateSHA256: "CERTSHA",
                    status: .complete
                )
            ],
            readErrors: []
        )
        let registrar = SelfAppRegistrar(
            metadata: SelfAppMetadata(
                bundleURL: fixture.currentBundle,
                bundleIdentifier: "com.mjorb.seal",
                originalBundleIdentifier: "com.mjorb.seal",
                name: "Seal",
                version: "1.0",
                buildNumber: "1",
                iconData: nil,
                expirationDate: newExpiry,
                signingTeamIdentifier: "TEAM000001",
                signingApplicationIdentifier: nil,
                provisioningProfileUUID: "NEW-PROFILE",
                provisioningProfileName: "Seal Renewed",
                provisioningProfileCreationDate: nil
            ),
            appStore: fixture.appStore,
            accountRepository: EmptyAccountRepository(),
            fileStore: fixture.fileStore,
            selfReplacement: FakeSelfReplacing(
                reconcileAction: .settle,
                settled: SettledSelfReplacement(
                    transactionID: UUID(),
                    installedIdentity: installedIdentity,
                    mainBundleIdentifier: "com.mjorb.seal",
                    mainProfileUUID: "NEW-PROFILE",
                    transactionStartedAt: Date(timeIntervalSince1970: 100),
                    installedIdentityReadAt: Date()
                )
            ),
            logStore: logStore
        )

        try await registrar.ensureRegistered()

        let updated = try #require(try await fixture.appStore.fetchAll().first)
        // 指纹清掉 ⇒ 下一次续签准入不再把它当成待安装更新（自愈）。
        #expect(updated.pendingUpdateSourceFingerprint == nil)
        #expect(updated.state == .installed)
        // 结算确认的真实身份仍然写入。
        #expect(updated.provisioningProfileUUID == "NEW-PROFILE")
        #expect(updated.expiryDate == newExpiry)
        // `hasPendingSelfUpdateSource` 刻意保留（语义是「导入过自更新源」）。
        #expect(updated.hasPendingSelfUpdateSource)
        let updateLog = try #require(try await logStore.entries().first { $0.code == "SEAL-SELF-113" })
        #expect(updateLog.operationSummary?.operation == .singleUpdate)
        #expect(updateLog.operationSummary?.items.map { $0.appName } == ["Seal"])
    }

    // MARK: - 夹具

    private struct SealFixture {
        let root: URL
        let sealID: UUID
        let currentBundle: URL
        let appStore: CoreDataAppStore
        let fileStore: AppFileStore
    }

    private func makeSealFixture() throws -> SealFixture {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "SealSelfRegistrar-\(UUID().uuidString)", directoryHint: .isDirectory)
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        let cache = root.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let sealID = UUID()
        // 同版本分支要求原始 IPA 仍在（否则会走重打包路径）
        let ipaURL = documents.appending(path: "Apps/\(sealID.uuidString)/Original.ipa")
        try FileManager.default.createDirectory(
            at: ipaURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("seal".utf8).write(to: ipaURL)
        let currentBundle = root.appending(path: "CurrentSeal.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: currentBundle, withIntermediateDirectories: true)
        return SealFixture(
            root: root,
            sealID: sealID,
            currentBundle: currentBundle,
            appStore: try CoreDataAppStore(inMemory: true),
            fileStore: AppFileStore(documentsDirectory: documents, cacheDirectory: cache)
        )
    }

    private func makeSealRecord(
        _ fixture: SealFixture,
        expiry: Date,
        profileUUID: String,
        profileName: String
    ) -> AppRecord {
        AppRecord(
            id: fixture.sealID,
            originalBundleIdentifier: "com.mjorb.seal",
            name: "Seal",
            version: "1.0",
            buildNumber: "1",
            size: 100,
            state: .installed,
            expiryDate: expiry,
            provisioningProfileUUID: profileUUID,
            provisioningProfileName: profileName,
            provisioningProfileExpirationDate: expiry,
            ipaRelativePath: "Apps/\(fixture.sealID.uuidString)/Original.ipa",
            isSeal: true,
            importedAt: .distantPast
        )
    }

    private func makeRegistrar(
        _ fixture: SealFixture,
        metadata: SelfAppMetadata
    ) -> SelfAppRegistrar {
        SelfAppRegistrar(
            metadata: metadata,
            appStore: fixture.appStore,
            accountRepository: EmptyAccountRepository(),
            fileStore: fixture.fileStore
        )
    }
}

private actor EmptyAccountRepository: AccountRepository {
    func fetchAll() throws -> [AppleAccountRecord] { [] }
    func save(_ account: AppleAccountRecord) throws {}
    func delete(id: UUID) throws {}
}

/// 只为结算测试服务的假自替换协调器：`reconcileAtLaunch` 返回预设动作，
/// `settle` 返回预设的结算结果，其余方法测试里用不到。
private actor FakeSelfReplacing: SelfReplacing {
    let reconcileAction: SelfReplacementReconcileAction
    let settled: SettledSelfReplacement

    init(
        reconcileAction: SelfReplacementReconcileAction,
        settled: SettledSelfReplacement
    ) {
        self.reconcileAction = reconcileAction
        self.settled = settled
    }

    func prepare(
        app: AppRecord,
        accountID: UUID,
        signedIPARelativePath: String,
        preloadedData: Data? = nil
    ) async throws -> SelfReplacementTransaction {
        throw SelfReplacementFailure.bundleShapeChanged
    }

    func submitPrepared(
        transactionID: UUID,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws {}

    func dropPreparedData(transactionID: UUID) async {}

    func reconcileAtLaunch() async throws -> SelfReplacementReconcileAction {
        reconcileAction
    }

    func settle() async throws -> SettledSelfReplacement {
        settled
    }

    func closeAsNotInstalled() async throws {}

    func requireRecovery(reason: String) async throws {}

    func confirmInstalled(transactionID: UUID, cleanupRequestedAt: Date?) async throws {}
    func pendingProfileCleanup() async throws -> SelfReplacementTransaction? { nil }
    func recordProfileCleanup(transactionID: UUID, summary: String, retry: Bool) async throws {}
}

extension SelfAppRegistrarTests {
    @Test
    func externalSealIdentifiersSurviveRegistrationAndRenewal() throws {
        for current in ["TEAM123456.com.mjorb.seal", "com.mjorb.seal-123", "org.Custom.Installed", "com.mjorb.seal.TEAM123456"] {
            var record = AppRecord(originalBundleIdentifier: current, name: "Seal", version: "1",
                buildNumber: "1", size: 1, state: .installed, ipaRelativePath: "self.ipa",
                isSeal: true, importedAt: .now)
            #expect(try BundleIDPolicy.targetBundleIdentifier(for: record,
                requestedBundleIdentifier: "com.mjorb.seal", currentSealBundleIdentifier: current) == current)
            record.mappedBundleIdentifier = current.lowercased()
            record.preferredBundleIdentifier = "other.copy"
            #expect(try BundleIDPolicy.targetBundleIdentifier(for: record,
                currentSealBundleIdentifier: current) == current)
            #expect(SelfAppRecordSelection.preferredExistingSealRecord(in: [record],
                currentBundleIdentifier: "other.copy") == nil)
            let context = InstalledRecordRecoveryPolicy.context(records: [], accountTeamIdentifiers: [],
                dismissedBundleIdentifiers: [], sealCanonicalBundleIdentifier: "com.mjorb.seal",
                runningSealBundleIdentifier: current)
            #expect(context.knownBundleIdentifiers.contains(current.lowercased()))
            #expect(!context.knownBundleIdentifiers.contains("other.copy"))
        }
    }

    @Test
    func externalSealKeepsBoundAccountOnlyWithinVerifiedTeam() {
        let accounts = ["A", "A", "B"].map { team in
            AppleAccountRecord(maskedEmail: "a@example.com", accountIdentifier: UUID().uuidString,
                teamID: team, teamName: team, lastVerifiedAt: .now)
        }
        #expect(SelfAppAccountBinding.resolvedAccountID(teamIdentifier: "a", accounts: accounts,
            fallbackAccountID: accounts[1].id) == accounts[1].id)
        #expect(SelfAppAccountBinding.resolvedAccountID(teamIdentifier: "B", accounts: accounts,
            fallbackAccountID: accounts[1].id) == accounts[2].id)
    }
}
