import Foundation
import Testing
@testable import Seal

struct RefreshPlannerTests {
    @Test
    func cellularRetryPreservesSelectionEligibilityAndSealLast() {
        let account = UUID()
        let seal = app(name: "Seal", expiry: nil, accountID: account, isSeal: true, path: "")
        let retry = app(name: "Retry", expiry: nil, accountID: account)
        let finished = app(name: "Done", expiry: nil, accountID: account)
        let missing = app(name: "Missing", expiry: nil, accountID: account, path: "")
        let apps = [seal, finished, missing, retry]
        let selected = [seal.id, missing.id, retry.id, retry.id, UUID()]
        #expect(RefreshPlanner.cellularCandidates(apps, appIDs: selected).map(\.id) == [retry.id, seal.id])
        #expect(RefreshPlanner.cellularCandidates(apps, appIDs: []).isEmpty)
        #expect(RefreshPlanner.cellularCandidates(apps, appIDs: [UUID()]).isEmpty)
        #expect(RefreshPlanner.cellularCandidates(apps, appIDs: nil).map(\.id) == [finished.id, retry.id, seal.id])
    }

    @Test
    func onlyAnEligibleSoloSealChecksForForegroundCellularTakeover() {
        let account = UUID()
        let seal = app(name: "Seal", expiry: nil, accountID: account, isSeal: true, path: "")
        let other = app(name: "Other", expiry: nil, accountID: account)
        let apps = [seal, other]
        #expect(RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: [seal.id])?.id == seal.id)
        #expect(RefreshPlanner.soleSealForCellularRenewal([seal], appIDs: nil)?.id == seal.id)
        #expect(RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: nil) == nil)
        #expect(RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: [other.id]) == nil)
        #expect(RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: []) == nil)
        #expect(RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: [UUID()]) == nil)
    }

    @Test
    func excludesEnterpriseSignedSealWithoutExcludingOtherApps() {
        let accountID = UUID()
        let seal = app(name: "Seal", expiry: nil, accountID: accountID, isSeal: true)
        let other = app(name: "Other", expiry: nil, accountID: accountID)

        let queue = RefreshPlanner().makeQueue(apps: [seal, other], includeSeal: false)

        #expect(queue.map(\.appID) == [other.id])
        #expect(RefreshPlanner().makeQueue(apps: [seal], includeSeal: false).isEmpty)
    }

    @Test
    func placesSealAfterUrgentAndRegularApps() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let accountID = UUID()
        let regular = app(
            name: "Regular",
            expiry: now.addingTimeInterval(5 * 86_400),
            accountID: accountID
        )
        let urgent = app(
            name: "Urgent",
            expiry: now.addingTimeInterval(3_600),
            accountID: accountID
        )
        let seal = app(
            name: "Seal",
            expiry: now.addingTimeInterval(6 * 86_400),
            accountID: accountID,
            isSeal: true
        )

        let queue = RefreshPlanner().makeQueue(
            apps: [regular, urgent, seal],
            now: now
        )

        #expect(queue.map(\.appID) == [urgent.id, regular.id, seal.id])
    }

    @Test
    func placesSealLastEvenWhenSealExpiresFirst() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let accountID = UUID()
        let regular = app(
            name: "Regular",
            expiry: now.addingTimeInterval(5 * 86_400),
            accountID: accountID
        )
        let seal = app(
            name: "Seal",
            expiry: now.addingTimeInterval(60),
            accountID: accountID,
            isSeal: true
        )

        let queue = RefreshPlanner().makeQueue(
            apps: [seal, regular],
            now: now
        )

        #expect(queue.map(\.appID) == [regular.id, seal.id])
    }

    /// 缺账号**不能静默省略**。
    ///
    /// 旧实现在这里 `return nil`，于是「批量续签完成」看起来一切正常，实际有应用
    /// 根本没被处理，用户既看不到它、也不知道为什么。现在必须显式进队列并带上原因。
    @Test
    func managedAppsWithoutBoundAccountsBecomeExplicitRequiresAction() {
        let app = app(name: "Managed", expiry: nil, accountID: nil)

        let queue = RefreshPlanner().makeQueue(apps: [app])

        #expect(queue.map(\.appID) == [app.id])
        #expect(queue.first?.state == .requiresAction)
        #expect(queue.first?.accountID == nil)
        #expect(queue.first?.requiresActionReason?.isEmpty == false)
        // 记录有团队但未绑定账号，必须引导用户添加同一团队的 Apple ID。
        #expect(queue.first?.requiresActionReason?.contains("添加原签名团队的 Apple ID") == true)
    }

    @Test
    func accountGuidanceSeparatesMissingFromUnverifiedAccounts() {
        #expect(RefreshPlanner.reason(for: .noSelectableAccount, hasAddedAccounts: false).contains("添加 Apple ID"))
        #expect(RefreshPlanner.reason(for: .noSelectableAccount, hasAddedAccounts: true).contains("重新验证 Apple ID"))
        #expect(RefreshPlanner.reason(for: .recordedAccountMissing(recordedTeamID: "TEAM000001"),
                                      hasAddedAccounts: true).contains("原签名团队"))
    }

    @Test
    func unverifiedDeviceRecoveryIsExcludedFromInstalledListAndRenewal() {
        var app = app(name: "Recovered", expiry: nil, accountID: UUID())
        app.needsIPAImport = true
        app.certificateSerialNumber = nil
        app.signedDeviceIdentifier = nil

        let queue = RefreshPlanner().makeQueue(apps: [app])

        #expect(app.belongsInInstalledList == false)
        #expect(queue.isEmpty)
    }

    @Test
    func locallyRecoveredAppIsExcludedFromBatchWhileAwaitingIPAImport() {
        let accountID = UUID()
        let bundleIdentifier = "com.example.recovered.TEAM000001"
        var recovered = app(name: "Recovered", expiry: nil, accountID: accountID)
        recovered.mappedBundleIdentifier = bundleIdentifier
        recovered.needsIPAImport = true
        recovered.signedDeviceIdentifier = nil
        recovered.provisioningProfileExpirationDate = nil
        recovered.signingTargets = []
        recovered.importWarnings = [AppRecord.deviceRecoveryWarning]
        recovered.installedAppMarkerVersion = SealInstalledAppMarker.version
        let account = AppleAccountRecord(
            id: accountID,
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "TEAM000001",
            teamName: "Team",
            lastVerifiedAt: Date()
        )

        let queue = RefreshPlanner().makeQueue(apps: [recovered], accounts: [account])

        #expect(recovered.isSealManagedRenewalCandidate)
        #expect(ProfileOnlyRenewalPolicy.evaluate(app: recovered)
                == .eligible(targetBundleIdentifiers: [bundleIdentifier]))
        #expect(queue.isEmpty)
    }

    @Test
    func signedTargetCertificateEvidenceKeepsAppInRenewalQueue() {
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "TEAM000001",
            teamName: "Team",
            lastVerifiedAt: Date()
        )
        let bundleID = "com.example.targetserial"
        var signed = app(name: "TargetSerial", expiry: Date(timeIntervalSince1970: 2_100_000_000), accountID: account.id)
        signed.certificateSerialNumber = nil
        signed.signingTargets = [SigningTargetRecord(
            bundleIdentifier: bundleID,
            profileUUID: "PROFILE-TARGET",
            profileName: "Target",
            profileCreationDate: nil,
            profileExpirationDate: Date(timeIntervalSince1970: 2_100_000_000),
            teamIdentifier: account.teamID,
            certificateSerialNumbers: ["ABC123"],
            deviceIdentifiers: ["DEVICE-1"]
        )]

        let queue = RefreshPlanner().makeQueue(apps: [signed], accounts: [account])

        #expect(queue.map(\.appID) == [signed.id])
        #expect(queue.first?.state != .requiresAction)
    }

    @Test
    func previouslySealSignedAppWithoutAccountRemainsVisibleAsRequiresAction() {
        let app = app(name: "Managed", expiry: nil, accountID: nil)

        let queue = RefreshPlanner().makeQueue(apps: [app])

        #expect(queue.map(\.appID) == [app.id])
        #expect(queue.first?.state == .requiresAction)
    }

    @Test("单项可只续描述文件的待导入记录仍不参加批量续签")
    func recoveredAppWithCompleteProfileOnlyIdentityIsExcludedFromBatchUntilIPAImported() {
        let account = AppleAccountRecord(
            maskedEmail: "a***",
            accountIdentifier: "account",
            teamID: "TEAM000001",
            teamName: "Team",
            lastVerifiedAt: Date()
        )
        let bundleID = "com.example.recovered"
        let profileUUID = "PROFILE-0001"
        let expiration = Date(timeIntervalSince1970: 2_100_000_000)
        var recovered = app(name: "Recovered", expiry: expiration, accountID: account.id)
        recovered.needsIPAImport = true
        recovered.signingTeamID = account.teamID
        recovered.mappedBundleIdentifier = bundleID
        recovered.certificateSerialNumber = "ABC123"
        recovered.signedDeviceIdentifier = "DEVICE-1"
        recovered.provisioningProfileUUID = profileUUID
        recovered.signingTargets = [SigningTargetRecord(
            bundleIdentifier: bundleID,
            profileUUID: profileUUID,
            profileName: "Profile",
            profileCreationDate: nil,
            profileExpirationDate: expiration,
            teamIdentifier: account.teamID,
            certificateSerialNumbers: ["ABC123"],
            deviceIdentifiers: ["DEVICE-1"],
            entitlements: ["application-identifier": .string("\(account.teamID).\(bundleID)")]
        )]

        let decision = ProfileOnlyRenewalPolicy.evaluate(app: recovered)
        #expect(decision == .eligible(targetBundleIdentifiers: [bundleID]))
        #expect(ProfileOnlyRenewalPolicy.hasPersistedTargetsForRenewal(recovered))

        let queue = RefreshPlanner().makeQueue(apps: [recovered], accounts: [account])

        #expect(queue.isEmpty)

        // 导入补齐后恢复批量续签资格，账号及签名身份不需要重建。
        recovered.needsIPAImport = false
        let importedQueue = RefreshPlanner().makeQueue(apps: [recovered], accounts: [account])
        #expect(importedQueue.map(\.appID) == [recovered.id])
        #expect(importedQueue.first?.accountID == account.id)
    }

    @Test
    func awaitingImportDoesNotInflateBatchOrHideOtherApps() {
        let accountID = UUID()
        let ready = app(name: "Ready", expiry: nil, accountID: accountID)
        var waiting = app(name: "Waiting", expiry: nil, accountID: accountID)
        waiting.needsIPAImport = true
        #expect(waiting.belongsInInstalledList)
        let queue = RefreshPlanner().makeQueue(apps: [waiting, ready])
        #expect(queue.map(\.appID) == [ready.id])
        #expect(RefreshPlanner.needsAction(in: queue).allSatisfy { $0.appID != waiting.id })
        waiting.needsIPAImport = false
        let restored = RefreshPlanner().makeQueue(apps: [waiting, ready])
        #expect(Set(restored.map(\.appID)) == Set([waiting.id, ready.id]))
    }

    @Test
    func pendingImportsAreExcludedBeforeAccountAndBackgroundChecks() {
        var waiting = app(name: "Waiting", expiry: .distantPast, accountID: nil)
        waiting.needsIPAImport = true
        let emptyPath = app(name: "Legacy", expiry: .distantPast, accountID: nil, path: "")
        let seal = app(name: "Seal", expiry: .distantPast, accountID: nil, isSeal: true, path: "")
        #expect(!RefreshPlanner.isCandidate(waiting))
        #expect(!RefreshPlanner.isCandidate(emptyPath))
        let queue = RefreshPlanner().makeQueue(
            apps: [waiting, emptyPath, seal], predictiveWindow: PredictiveRenewalPolicy.baseWindow
        )
        #expect(queue.map(\.appID) == [seal.id])
        #expect(RefreshPlanner.needsAction(in: queue).map(\.appID) == [seal.id])
    }

    @Test
    func includesPreviouslyInstalledAppsDuringRenewal() {
        var app = app(
            name: "Interrupted",
            expiry: Date(timeIntervalSince1970: 2_000_000_000),
            accountID: UUID()
        )
        app.state = .signing
        app.lastInstalledAt = Date(timeIntervalSince1970: 1_999_000_000)
        app.signedArtifactStatus = .installFailed

        let queue = RefreshPlanner().makeQueue(apps: [app])

        #expect(queue.map(\.appID) == [app.id])
    }

    @Test
    func sealTeamMatchTakesPriorityOverUnrelatedDefaultAccount() {
        let correct = AppleAccountRecord(maskedEmail: "b***", accountIdentifier: "b", teamID: "TEAM-B", teamName: "B", lastVerifiedAt: Date())
        let unrelated = AppleAccountRecord(maskedEmail: "a***", accountIdentifier: "a", teamID: "TEAM-A", teamName: "A", lastVerifiedAt: Date())
        var seal = app(name: "Seal", expiry: nil, accountID: nil, isSeal: true)
        seal.signingTeamID = "team-b"
        let queue = RefreshPlanner().makeQueue(apps: [seal], fallbackAccountID: unrelated.id, accounts: [unrelated, correct])
        #expect(queue.first?.accountID == correct.id)
    }

    @Test
    func sealDoesNotSelectUnrelatedDefaultWhenTeamHasNoMatch() {
        let unrelated = AppleAccountRecord(maskedEmail: "a***", accountIdentifier: "a", teamID: "TEAM-A", teamName: "A", lastVerifiedAt: Date())
        var seal = app(name: "Seal", expiry: nil, accountID: nil, isSeal: true)
        seal.signingTeamID = "TEAM-B"
        let queue = RefreshPlanner().makeQueue(apps: [seal], fallbackAccountID: unrelated.id, accounts: [unrelated])
        // 不选无关账号是对的；但也不能静默丢掉这个应用 —— 必须显式挂起等用户处理。
        #expect(queue.count == 1)
        #expect(queue.first?.state == .requiresAction)
        #expect(queue.first?.accountID == nil)
    }

    /// `needsAction(in:)` 必须只挑出「本轮未执行」的项，不能把普通待办也算进去。
    @Test
    func needsActionSelectsOnlyRequiresActionItems() {
        let accountID = UUID()
        let runnable = RefreshQueueItem(appID: UUID(), accountID: accountID)
        let pending = RefreshQueueItem(appID: UUID(), accountID: nil, state: .requiresAction, requiresActionReason: "缺账号")
        let failed = RefreshQueueItem(appID: UUID(), accountID: accountID, state: .failed, lastErrorCode: "SEAL-NET-001")

        let selected = RefreshPlanner.needsAction(in: [runnable, pending, failed])

        #expect(selected.map(\.appID) == [pending.appID])
    }

    @Test(arguments: ["SEAL-AUTH-107", "SEAL-AUTH-105a", "SEAL-CERT-204b", "SEAL-SIGN-405", "SEAL-INSTALL-702", "SEAL-INSTALL-702l", "SEAL-INSTALL-730"])
    func deterministicAndAlreadyRetriedFailuresAreNotRetried(code: String) {
        let failure = ImportFailure(title: "失败", reason: "fixture", recovery: "人工处理", code: code)
        #expect(RenewalCoordinator.isRetryable(failure) == false)
    }

    @Test
    func transientNetworkFailureIsRetryableButCancellationIsNot() {
        let failure = ImportFailure(title: "网络失败", reason: "fixture", recovery: "重试", code: "SEAL-NET-001")
        #expect(RenewalCoordinator.isRetryable(failure))
        #expect(RenewalCoordinator.isRetryable(CancellationError()) == false)
    }

    private func app(
        name: String,
        expiry: Date?,
        accountID: UUID?,
        isSeal: Bool = false,
        path: String = "Apps/\(UUID().uuidString)/Original.ipa"
    ) -> AppRecord {
        AppRecord(
            originalBundleIdentifier: "com.example.\(name.lowercased())",
            mappedBundleIdentifier: "com.example.\(name.lowercased()).TEAM000001",
            name: name,
            version: "1",
            buildNumber: "1",
            size: 1,
            state: .installed,
            expiryDate: expiry,
            accountID: accountID,
            signingTeamID: "TEAM000001",
            certificateSerialNumber: "ABC123",
            signedDeviceIdentifier: "DEVICE-1",
            provisioningProfileExpirationDate: expiry ?? Date(timeIntervalSince1970: 2_100_000_000),
            ipaRelativePath: path,
            isSeal: isSeal,
            importedAt: Date()
        )
    }
}
