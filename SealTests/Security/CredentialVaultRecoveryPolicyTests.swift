import Foundation
import Testing
@testable import Seal

/// 「凭据待恢复」判定（0.1.52 第 7 项）：待恢复 == needsVerification + localCredentialsMissing。
/// 钉住它是为了让库存同步的「跳过且不刷日志」有唯一判据，不再各处自创条件。
struct CredentialVaultRecoveryPolicyTests {
    private func account(
        status: AccountStatus,
        reason: AccountVerificationFailureReason?
    ) -> AppleAccountRecord {
        AppleAccountRecord(
            maskedEmail: "u***@example.com",
            accountIdentifier: "acct-1",
            teamID: "TEAM123456",
            teamName: "Personal Team",
            status: status,
            verificationFailureReason: reason,
            lastVerifiedAt: Date(timeIntervalSince1970: 0)
        )
    }

    @Test
    func awaitingRecoveryRequiresMissingCredentialReason() {
        #expect(CredentialRecoveryPolicy.isAwaitingRecovery(
            account(status: .needsVerification, reason: .localCredentialsMissing)
        ))
        #expect(CredentialRecoveryPolicy.isAwaitingRecovery(
            account(status: .needsVerification, reason: .sessionExpired)
        ) == false)
        #expect(CredentialRecoveryPolicy.isAwaitingRecovery(
            account(status: .needsVerification, reason: nil)
        ) == false)
        #expect(CredentialRecoveryPolicy.isAwaitingRecovery(
            account(status: .verified, reason: nil)
        ) == false)
        #expect(CredentialRecoveryPolicy.isAwaitingRecovery(
            account(status: .availableOffline, reason: nil)
        ) == false)
    }

    @Test
    func inventorySyncSkipsOnlyAwaitingRecovery() {
        #expect(CredentialRecoveryPolicy.shouldSkipInventorySync(
            account(status: .needsVerification, reason: .localCredentialsMissing)
        ))
        #expect(CredentialRecoveryPolicy.shouldSkipInventorySync(
            account(status: .verified, reason: nil)
        ) == false)
    }

    @Test
    func recoveryNoticeIsEmittedOncePerAccount() {
        let accountID = UUID()
        #expect(CredentialRecoveryPolicy.shouldEmitRecoveryNotice(
            accountID: accountID, alreadyNotifiedAccountIDs: []
        ))
        #expect(CredentialRecoveryPolicy.shouldEmitRecoveryNotice(
            accountID: accountID, alreadyNotifiedAccountIDs: [accountID]
        ) == false)
        #expect(CredentialRecoveryPolicy.shouldEmitRecoveryNotice(
            accountID: accountID, alreadyNotifiedAccountIDs: [UUID()]
        ))
    }

    @Test
    func missingMeansBothStoresMissed() {
        // `load` 的契约：主存 + 保险库任一命中都返回非 nil；nil 才是缺失。
        #expect(CredentialRecoveryPolicy.isCredentialMissing(secret: nil))
        let secret = AccountSecret(
            email: "user@example.com",
            accountIdentifier: "acct-1",
            dsid: "dsid-1",
            authToken: "token-1",
            password: nil
        )
        #expect(CredentialRecoveryPolicy.isCredentialMissing(secret: secret) == false)
    }

    @Test
    func recoveryFailurePointsAtReverification() {
        let failure = CredentialRecoveryPolicy.recoveryFailure(
            for: account(status: .needsVerification, reason: .localCredentialsMissing)
        )
        #expect(failure.code == "SEAL-KEYCHAIN-005")
        #expect(failure.action == .reauthenticateAccount)
        #expect(failure.route == .account)
    }
}

struct CredentialKeyVerificationTests {
    @Test(arguments: [FailureOperation.sign, .renew, .batchRenew, .validateAccount])
    func missingBackupKeyOffersOnlySteps(_ operation: FailureOperation) throws {
        let failure = FailureClassifier.classify(
            CredentialVaultFileStoreError.missingEncryptionKey, operation: operation, origin: .authentication
        )
        #expect(failure.code == "SEAL-KEYCHAIN-006")
        #expect(failure.condition == .accountVerificationRequired)
        #expect(failure.route == .account)
        #expect(failure.action == .reauthenticateAccount)
        #expect(failure.retryDisposition == .manual)
        #expect(failure.recovery == "去验证")
        #expect(failure.userMessage.hasPrefix("前往「我的」→「Apple ID」，选择原签名账号重新验证"))
        #expect(!failure.userMessage.contains("密钥"))
        #expect(!failure.userMessage.contains("错误"))
        #expect(!failure.userMessage.contains(failure.code))
        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == nil)
        let restored = try JSONDecoder().decode(ImportFailure.self, from: JSONEncoder().encode(failure))
        #expect(restored == failure)
    }

    @Test
    func otherReadFailuresAreNotMissingBackupKeys() {
        for error in [CredentialVaultFileStoreError.unreadableContent as Error, CocoaError(.fileReadNoPermission)] {
            let failure = FailureClassifier.classify(error, operation: .batchRenew, origin: .authentication)
            #expect(failure.code != CredentialRecoveryPolicy.unavailableKeyCode)
        }
    }

    @Test
    func batchWaitsForOtherAccountsAndOnlyUsesFailedRows() {
        var batch = BatchRefreshSession()
        let failure = CredentialRecoveryPolicy.unavailableKeyFailure(operation: .batchRenew)
        batch.items = (1...3).map { index in
            BatchRefreshSession.Item(
                id: UUID(), name: "应用 \(index)", isSeal: index == 3, state: .failed, failure: failure
            )
        }
        batch.status = .running
        #expect(!batch.needsCredentialVerification)
        batch.status = .completed(.init(total: 3, succeeded: 1, failed: 2, needsAction: 0, awaitingConfirmation: 0))
        batch.items[1].state = .completed
        #expect(batch.needsCredentialVerification)
        batch.items[0].failure = nil
        batch.items[2].failure = nil
        #expect(!batch.needsCredentialVerification)
        batch.status = .failed(failure)
        #expect(batch.needsCredentialVerification)
    }
}
