import CryptoKit
import Foundation
import Testing
@testable import Seal

struct SelfReplacementCoordinatorTests {
    enum InstallOutcome {
        case success
        case timeout
        case connectionLost
    }

    @Test(arguments: [InstallOutcome.success, .timeout, .connectionLost])
    func submitCallsInstallExactlyOnce(outcome: InstallOutcome) async throws {
        let channel = CountingInstallChannel(outcome: outcome)
        let fixture = try await CoordinatorFixture.make(channel: channel)

        _ = try? await fixture.coordinator.submitPrepared(
            transactionID: fixture.transaction.id,
            progress: { _ in }
        )

        #expect(await channel.installCallCount == 1)
        #expect(try await fixture.store.loadPending()?.submission != nil)
    }

    @Test
    func secondSubmitForSameTransactionIsRejectedBeforeChannelCall() async throws {
        let fixture = try await CoordinatorFixture.make(channel: CountingInstallChannel())
        _ = try? await fixture.coordinator.submitPrepared(
            transactionID: fixture.transaction.id,
            progress: { _ in }
        )
        await #expect(throws: SelfReplacementStoreError.alreadySubmitted) {
            try await fixture.coordinator.submitPrepared(
                transactionID: fixture.transaction.id,
                progress: { _ in }
            )
        }
        #expect(await fixture.channel.installCallCount == 1)
    }

    @Test
    func settleReturnsRunningIdentityAndMarksSettling() async throws {
        let running = InstalledIdentity.fixtureMain()
        let fixture = try await CoordinatorFixture.make(
            channel: CountingInstallChannel(),
            running: running,
            candidate: .matching(running, transactionID: UUID())
        )

        let settled = try await fixture.coordinator.settle()

        #expect(settled.transactionID == fixture.transaction.id)
        #expect(settled.mainBundleIdentifier == "com.example.seal")
        #expect(settled.mainProfileUUID == "PROFILE-UUID")
        #expect(settled.installedIdentity == running)
        #expect(try await fixture.store.loadPending()?.phase == .settling)
    }

    @Test
    func settleRejectsWhenRunningIdentityNoLongerMatchesCandidate() async throws {
        let running = InstalledIdentity.fixtureMain()
        let overwritten = InstalledIdentity.fixtureMain(signerSerialNumber: "OTHER-SERIAL")
        let fixture = try await CoordinatorFixture.make(
            channel: CountingInstallChannel(),
            running: overwritten,
            candidate: .matching(running, transactionID: UUID())
        )

        await #expect(throws: SelfReplacementFailure.candidateChanged) {
            try await fixture.coordinator.settle()
        }
        #expect(try await fixture.store.loadPending()?.phase == .prepared)
    }

    @Test
    func confirmationPrecedesCleanupAndRetainsAuditSummary() async throws {
        let running = InstalledIdentity.fixtureMain()
        let fixture = try await CoordinatorFixture.make(
            channel: CountingInstallChannel(),
            running: running,
            candidate: .matching(running, transactionID: UUID())
        )
        let settled = try await fixture.coordinator.settle()
        try await fixture.coordinator.confirmInstalled(
            transactionID: settled.transactionID, cleanupRequestedAt: settled.installedIdentityReadAt
        )
        #expect(try await fixture.store.loadPending() == nil)
        #expect(try await fixture.coordinator.pendingProfileCleanup()?.id == settled.transactionID)
        var summary = ProfileCleanupSummary()
        summary.scanned = 3
        summary.matched = 2
        summary.removed = 1
        try await fixture.coordinator.recordProfileCleanup(
            transactionID: settled.transactionID, summary: summary.logMessage, retry: false
        )
        #expect(try await fixture.coordinator.pendingProfileCleanup() == nil)

        #expect(try await fixture.store.loadPending() == nil)
        let persisted = try #require(try await fixture.store.loadAny())
        #expect(persisted.phase == .confirmed)
        #expect(persisted.settledAt != nil)
        #expect(persisted.cleanupSummary == summary.logMessage)
    }

    @Test
    func lateCleanupCannotChangeANewerTransaction() async throws {
        let running = InstalledIdentity.fixtureMain()
        let fixture = try await CoordinatorFixture.make(
            channel: CountingInstallChannel(), running: running, candidate: .matching(running, transactionID: UUID())
        )
        let first = fixture.transaction
        _ = try await fixture.coordinator.settle()
        try await fixture.coordinator.confirmInstalled(transactionID: first.id, cleanupRequestedAt: Date())
        let next = SelfReplacementTransaction.make(
            id: UUID(), accountID: nil, preparedProcessID: UUID(), installedBefore: first.installedBefore,
            candidate: first.candidate, signedIPARelativePath: "Apps/Seal/Next.ipa"
        )
        _ = try await fixture.store.create(next)
        try await fixture.coordinator.recordProfileCleanup(transactionID: first.id, summary: "late", retry: false)
        #expect(try await fixture.store.loadPending() == next)
    }

    @Test
    func closeAsNotInstalledClosesTransactionWithoutTouchingChannel() async throws {
        let channel = CountingInstallChannel()
        let fixture = try await CoordinatorFixture.make(channel: channel)

        try await fixture.coordinator.closeAsNotInstalled()

        #expect(try await fixture.store.loadPending() == nil)
        let persisted = try #require(try await fixture.store.loadAny())
        #expect(persisted.phase == .installedOldIdentity)
        #expect(await channel.installCallCount == 0)
    }

    @Test
    func requireRecoveryKeepsTransactionPendingForNextLaunchEvaluation() async throws {
        let fixture = try await CoordinatorFixture.make(channel: CountingInstallChannel())

        try await fixture.coordinator.requireRecovery(reason: "当前 Seal 与安装前身份、候选身份都不一致")

        let pending = try #require(try await fixture.store.loadPending())
        #expect(pending.phase == .recoveryRequired)
        #expect(pending.failureCode == "当前 Seal 与安装前身份、候选身份都不一致")
    }

    @Test
    func installThatNeverReturnedUsesClaimTimeForBoundedRecovery() {
        let now = Date()
        var transaction = SelfReplacementTransaction.fixture(
            ipaSHA256: "0"
        )
        transaction.submission = .init(
            id: UUID(),
            claimedAt: now.addingTimeInterval(-10),
            returnedAt: nil,
            transportResult: nil
        )

        #expect(SelfReplacementCoordinator.isWithinReplacementGrace(transaction, now: now))
        #expect(SelfReplacementCoordinator.isWithinReplacementGrace(
            transaction,
            now: now.addingTimeInterval(SelfReplacementCoordinator.replacementGraceSeconds + 1)
        ) == false)
    }
}

private actor CountingInstallChannel: InstallChannel {
    private(set) var installCallCount = 0
    private let outcome: SelfReplacementCoordinatorTests.InstallOutcome

    init(outcome: SelfReplacementCoordinatorTests.InstallOutcome = .success) {
        self.outcome = outcome
    }

    func start() async throws -> String { "DEVICE-1" }
    func diagnose() async -> InstallChannelDiagnostics { .empty }
    func isReady() async -> Bool { true }
    func pushIpa(ipaData: Data, bundleID: String) async throws {}
    func installPushedIpa(bundleID: String, isSelfReplacement: Bool) async throws {}
    func install(ipaData: Data, bundleID: String, isSelfReplacement: Bool) async throws {
        installCallCount += 1
        switch outcome {
        case .success: break
        case .timeout: throw CancellationError()
        case .connectionLost: throw ImportFailure(title: "连接丢失", reason: "fixture", recovery: "重试", code: "SEAL-INSTALL-001")
        }
    }
    func verifyInstalled(bundleID: String) async throws {}
}

private struct CoordinatorFixture {
    let coordinator: SelfReplacementCoordinator
    let store: SelfReplacementTransactionStore
    let transaction: SelfReplacementTransaction
    let channel: CountingInstallChannel

    static func make(
        channel: CountingInstallChannel,
        running: InstalledIdentity? = nil,
        candidate: CandidateIdentity? = nil
    ) async throws -> CoordinatorFixture {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "SealCoordinatorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let documents = root.appending(path: "Documents", directoryHint: .isDirectory)
        let cache = root.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

        let store = SelfReplacementTransactionStore(
            fileURL: root.appending(path: "SelfSigningHandoff.json")
        )
        let fileStore = AppFileStore(documentsDirectory: documents, cacheDirectory: cache)
        // submitPrepared 会读取候选 IPA 并校验 SHA-256，必须与事务记录一致。
        let signedData = Data("signed-ipa".utf8)
        let signedURL = documents.appending(path: "Apps/Seal/Signed.ipa")
        try FileManager.default.createDirectory(
            at: signedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try signedData.write(to: signedURL)
        let signedSHA = SHA256.hash(data: signedData).map { String(format: "%02X", $0) }.joined()
        let transaction = SelfReplacementTransaction.fixture(
            candidate: candidate,
            ipaSHA256: signedSHA
        )
        _ = try await store.create(transaction)

        let coordinator = SelfReplacementCoordinator(
            store: store,
            readRunningIdentity: { running ?? .unknown(bundleIdentifier: "com.example.seal") },
            ipaIdentityReader: SignedIPAIdentityReader(
                bundleReader: AppBundleSigningIdentityReader { _ in
                    .init(serialNumber: "ABC123", cmsValid: true, codeDirectoryValid: true)
                }
            ),
            installChannel: channel,
            fileStore: fileStore,
            keychain: KeychainVault(),
            processID: SelfReplacementProcess.currentID
        )
        return CoordinatorFixture(
            coordinator: coordinator,
            store: store,
            transaction: transaction,
            channel: channel
        )
    }
}

private extension SelfReplacementTransaction {
    static func fixture(
        candidate: CandidateIdentity? = nil,
        ipaSHA256: String
    ) -> SelfReplacementTransaction {
        let id = UUID()
        let resolvedCandidate = candidate ?? CandidateIdentity(
            transactionID: id,
            ipaSHA256: ipaSHA256,
            version: "",
            buildNumber: "",
            targets: [SignedTargetIdentity(
                kind: .mainApp,
                bundleIdentifier: "com.example.seal",
                teamIdentifier: "TEAM",
                applicationIdentifier: "",
                profileUUID: "PROFILE-UUID",
                profileExpirationDate: .distantPast,
                signerSerialNumber: "ABC123",
                signerCertificateSHA256: "",
                status: .unreadable
            )]
        )
        return SelfReplacementTransaction.make(
            id: id,
            accountID: UUID(),
            preparedProcessID: UUID(),
            installedBefore: .unknown(bundleIdentifier: "com.example.seal"),
            candidate: resolvedCandidate,
            signedIPARelativePath: "Apps/Seal/Signed.ipa"
        )
    }
}

extension InstalledIdentity {
    static func fixtureMain(
        bundleIdentifier: String = "com.example.seal",
        version: String = "1.0",
        buildNumber: String = "1",
        teamIdentifier: String = "TEAM",
        profileUUID: String = "PROFILE-UUID",
        signerSerialNumber: String = "ABC123"
    ) -> InstalledIdentity {
        InstalledIdentity(
            bundleURL: URL(fileURLWithPath: "/Running/Seal.app"),
            version: version,
            buildNumber: buildNumber,
            targets: [SignedTargetIdentity(
                kind: .mainApp,
                bundleIdentifier: bundleIdentifier,
                teamIdentifier: teamIdentifier,
                applicationIdentifier: "\(teamIdentifier).\(bundleIdentifier)",
                profileUUID: profileUUID,
                profileExpirationDate: Date(timeIntervalSince1970: 1_800_000_000),
                signerSerialNumber: signerSerialNumber,
                signerCertificateSHA256: "SHA256",
                status: .complete
            )],
            readErrors: []
        )
    }
}

extension CandidateIdentity {
    static func matching(_ running: InstalledIdentity, transactionID: UUID) -> CandidateIdentity {
        CandidateIdentity(
            transactionID: transactionID,
            ipaSHA256: "IPA-SHA",
            version: running.version,
            buildNumber: running.buildNumber,
            targets: running.targets
        )
    }
}

struct SelfUpdateAccessTests {
    private let appID = "TEAM000001.com.example.seal"
    private let shared = "TEAM000001.shared"

    private func target(
        _ groups: [String]?, status: IdentityReadStatus = .complete,
        team: String = "TEAM000001", hasAccess: Bool = true, prefix: String = "TEAM000001"
    ) -> SignedTargetIdentity {
        SignedTargetIdentity(
            kind: .mainApp, bundleIdentifier: "com.example.seal", teamIdentifier: team,
            applicationIdentifier: appID, profileUUID: UUID().uuidString, profileExpirationDate: .distantFuture,
            signerSerialNumber: "01", signerCertificateSHA256: "abc", status: status,
            signedAccessIdentity: hasAccess ? SignedAppAccessIdentity(
                applicationIdentifier: "\(prefix).com.example.seal", keychainAccessGroups: groups
            ) : nil
        )
    }

    private func preserves(_ current: SignedTargetIdentity, _ next: SignedTargetIdentity) -> Bool {
        let running = InstalledIdentity(
            bundleURL: URL(fileURLWithPath: "/Example.app"), version: "1.0", buildNumber: "1",
            targets: [current], readErrors: []
        )
        let candidate = CandidateIdentity(
            transactionID: UUID(), ipaSHA256: "abc", version: "1.1", buildNumber: "1", targets: [next]
        )
        return candidate.preservesMainAppAccess(from: running)
    }

    @Test
    func preflightChecksActualPrefixAndEveryOriginalGroupWithoutReordering() {
        let bundle = "com.example.seal"
        let team = "TEAM000002"
        func binding(_ permitted: [String], identifier: String) -> ProvisioningProfileBinding {
            ProvisioningProfileBinding(
                bundleIdentifier: bundle, profileUUID: nil, profileName: nil, teamIdentifier: team,
                creationDate: nil, expirationDate: .distantFuture, certificateSerialNumbers: [], deviceIdentifiers: [],
                entitlements: ["application-identifier": .string(identifier),
                               "keychain-access-groups": .array(permitted.map { .string($0) })]
            )
        }
        let access = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: [shared, appID])
        let permitted = binding(["TEAM000001.*"], identifier: appID)
        #expect(access.profileMismatch(permitted, team: team, bundle: bundle) == nil)
        #expect(access.orderedGroups == [shared, appID])
        let duplicate = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: [appID, appID])
        #expect(duplicate.profileMismatch(binding([], identifier: appID), team: team, bundle: bundle) == nil)
        let template = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: ["TEAM000001.*"])
        #expect(template.profileMismatch(permitted, team: team, bundle: bundle) == .unauthorizedDefault)
        #expect(template.desktopTemplateReplacement?.orderedGroups == [appID])
        #expect(template.desktopTemplateReplacement?.profileMismatch(permitted, team: team, bundle: bundle) == nil)
        let extra = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: ["TEAM000001.*", shared])
        #expect(extra.desktopTemplateReplacement?.orderedGroups == [appID, shared])
        let foreign = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: ["TEAM000002.*"])
        #expect(foreign.desktopTemplateReplacement == nil)
        #expect(access.desktopTemplateReplacement == nil)
        #expect(template.accessSummary(for: permitted).contains("通配模板"))
        #expect(!template.accessSummary(for: permitted).contains("TEAM000001"))
        #expect(access.profileMismatch(permitted, team: "TEAM000003", bundle: bundle) == .team)
        #expect(access.profileMismatch(permitted, team: team, bundle: "com.example.other") == .bundle)
        let other = binding(["TEAM000001.*"], identifier: "TEAM000002.com.example.seal")
        #expect(access.profileMismatch(other, team: team, bundle: bundle) == .identifier)
        let noDefault = binding([appID], identifier: appID)
        #expect(access.profileMismatch(noDefault, team: team, bundle: bundle) == .unauthorizedDefault)
        let noShared = binding([shared], identifier: appID)
        #expect(access.profileMismatch(noShared, team: team, bundle: bundle) == .unauthorizedGroup)
        let swapped = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: [appID, shared])
        #expect(swapped.mismatch(from: access) == .defaultGroup)
        let missing = SignedAppAccessIdentity(applicationIdentifier: appID, keychainAccessGroups: [shared])
        #expect(missing.mismatch(from: access) == .missingGroup)
    }

    @Test(arguments: [IdentityReadStatus.complete, .signerIdentified])
    func bothRunningStatesRequireTheOriginalDefaultAndAllGroups(_ status: IdentityReadStatus) {
        let current = target([appID, shared], status: status)
        #expect(preserves(current, target([appID, shared, "TEAM000001.widgets"])))
        #expect(!preserves(current, target([shared, appID])))
        #expect(!preserves(current, target([appID])))
        #expect(!preserves(current, target([appID, shared], team: "TEAM000002")))
        #expect(!preserves(current, target([appID, shared], prefix: "TEAM000002")))
        #expect(!preserves(current, target(nil, hasAccess: false)))
    }

    @Test
    func desktopTemplateRequiresProofBeforeReplacement() {
        let running = InstalledIdentity(bundleURL: URL(fileURLWithPath: "/Example.app"),
            version: "1", buildNumber: "1", targets: [target(["TEAM000001.*", shared])], readErrors: [])
        func package(_ groups: [String]) -> CandidateIdentity {
            CandidateIdentity(transactionID: UUID(), ipaSHA256: "abc", version: "2", buildNumber: "1",
                              targets: [target(groups)])
        }
        let candidate = package([appID, shared])
        #expect(candidate.mainAppAccessMismatch(from: running) == .defaultGroup)
        #expect(candidate.mainAppAccessMismatch(from: running, verifyTemplate: { _ in throw SelfAccessMismatch.running }) == .running)
        let failedRead = SelfAccessMismatch.keychain(.read, -50)
        #expect(candidate.mainAppAccessMismatch(from: running, verifyTemplate: { _ in throw failedRead }) == failedRead)
        #expect(failedRead.failure.code == "SEAL-SELF-132")
        #expect(!failedRead.failure.reason.contains("OSStatus"))
        #expect(failedRead.diagnostic.contains("OSStatus=-50"))
        #expect(SelfAccessMismatch.defaultGroup.failure.code == "SEAL-SELF-131")
        #expect(candidate.mainAppAccessMismatch(from: running, verifyTemplate: { $0.desktopTemplateReplacement! }) == nil)
        #expect(package([appID]).mainAppAccessMismatch(from: running, verifyTemplate: { $0.desktopTemplateReplacement! }) == .missingGroup)
    }

    @Test
    func implicitDefaultGroupAndUnreadableIdentityAreDifferent() {
        #expect(preserves(target(nil), target([appID])))
        #expect(preserves(target([appID]), target(nil)))
        #expect(!preserves(target(nil, hasAccess: false), target(nil)))
        #expect(!preserves(target(nil), target([shared])))
    }
}
