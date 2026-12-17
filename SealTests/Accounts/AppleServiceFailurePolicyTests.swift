import Foundation
import Testing
@testable import Seal

struct AppleServiceFailurePolicyTests {
    @Test(arguments: [
        (AccountStatus.verified, "verified", true),
        (AccountStatus.availableOffline, "availableOffline", true),
        (AccountStatus.needsVerification, "needsVerification", false)
    ])
    func accountStatusPersistenceValuesRemainStable(
        status: AccountStatus,
        rawValue: String,
        isSelectable: Bool
    ) {
        #expect(status.rawValue == rawValue)
        #expect(AccountStatus(rawValue: rawValue) == status)
        #expect(status.isSelectable == isSelectable)
    }

    @Test
    func networkFailureNeverRequiresAccountReverification() {
        let failure = AppleServiceFailurePolicy.networkFailure(
            underlying: URLError(.notConnectedToInternet)
        )
        #expect(failure.code.hasPrefix("SEAL-NET-"))
        #expect(failure.condition == .appleRequestTransportUnavailable)
        #expect(failure.action == .retry)
        #expect(failure.retryDisposition == .manual)
        #expect(failure.origin == .applePortal)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
        #expect(AppleServiceFailurePolicy.isNetworkError(URLError(.timedOut)))
        #expect(AppleServiceFailurePolicy.isNetworkError(URLError(.dnsLookupFailed)))
    }

    @Test
    func serviceUnavailableCarriesWaitThenRetryInsteadOfNetworkRouteGuess() {
        let failure = AppleServiceFailurePolicy.rateLimitedFailure(
            underlying: NSError(
                domain: "HTTP",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "Service temporarily unavailable"]
            )
        )

        #expect(failure.code == "SEAL-NET-503")
        #expect(failure.condition == .appleServiceUnavailable)
        #expect(failure.action == .waitThenRetry)
        #expect(failure.route == nil)
        #expect(failure.retryDisposition == .manual)
        #expect(failure.origin == .applePortal)
        #expect(failure.recovery.contains("海外") == false)
        #expect(failure.recovery.contains("节点") == false)
    }

    @Test
    func grandSlamHTML503IsClassifiedAsAppleServiceUnavailable() {
        // GSA can return a plain-text HTML 503. AltSign exposes that response
        // as an invalid server-format error, not as an HTTPError.
        let error = NSError(
            domain: "AltSign.ALTServerError",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Invalid server response: 503 Service Temporarily Unavailable"
            ]
        )

        #expect(AppleServiceFailurePolicy.isRateLimited(error))
    }

    @Test(arguments: [-22411, -21668, -20102])
    func grandSlamAuthenticationThrottlingIsNotRetriedAs503(code: Int) {
        let error = NSError(
            domain: "Apple.APIError",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "This action cannot be completed at this time (\(code))"]
        )

        #expect(AppleServiceFailurePolicy.isAuthenticationRateLimited(error))
        #expect(AppleServiceFailurePolicy.isRateLimited(error) == false)

        let failure = AppleAuthenticationFailure.make(stage: .signIn, error: error)
        #expect(failure.code == "SEAL-AUTH-RATE-LIMITED")
        #expect(failure.title == "登录验证暂时受限")
        #expect(failure.reason.contains(String(code)))
        #expect(failure.recovery == "立即重试")
        #expect(failure.condition == .appleRateLimited)
        #expect(failure.action == .retry)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

    @Test
    func temporaryAppleAuthenticationRejectionDoesNotImplyAccountRestriction() {
        let error = NSError(
            domain: "Apple.APIError",
            code: -80045,
            userInfo: [NSLocalizedDescriptionKey: "This action cannot be completed at this time."]
        )

        #expect(AppleServiceFailurePolicy.isTemporaryAuthenticationRejection(error))
        let failure = AppleServiceFailurePolicy.temporaryAuthenticationRejectionFailure(
            underlying: error
        )
        #expect(failure.code == "SEAL-AUTH-80045")
        #expect(failure.condition == .appleServiceUnavailable)
        #expect(failure.action == .waitThenRetry)
        #expect(failure.recovery.contains("不要连续重复登录"))
        #expect(failure.reason.contains("不能说明 Apple ID 被标记"))
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

    @Test
    func authenticationFallbackKeepsTemporaryAppleRejectionSemantics() {
        let error = NSError(
            domain: "Apple.APIError",
            code: -80045,
            userInfo: [NSLocalizedDescriptionKey: "This action cannot be completed at this time."]
        )

        // SettingsViewModel's final catch must keep the same classification as
        // the account client, rather than telling the user to check a valid password.
        let failure = AppleAuthenticationFailure.make(stage: .signIn, error: error)
        #expect(failure.code == "SEAL-AUTH-80045")
        #expect(failure.action == .waitThenRetry)
        #expect(failure.recovery.contains("核对 Apple ID 与密码") == false)
    }

    @Test
    func unrelatedAppleAPIErrorIsNotTemporaryAuthenticationRejection() {
        #expect(
            AppleServiceFailurePolicy.isTemporaryAuthenticationRejection(
                NSError(domain: "Apple.APIError", code: 1100)
            ) == false
        )
        #expect(
            AppleServiceFailurePolicy.isTemporaryAuthenticationRejection(
                NSError(domain: "Other", code: -80045)
            ) == false
        )
    }

    @Test
    func onlyExplicitAuthenticationFailuresRequireReverification() {
        let authenticationFailure = ImportFailure(
            title: "账号需要重新验证",
            reason: "认证状态失效",
            recovery: "重新验证 Apple ID",
            code: "SEAL-AUTH-105a"
        )
        let genericFailure = ImportFailure(
            title: "请求失败",
            reason: "未知错误",
            recovery: "重试",
            code: "SEAL-AUTH-107"
        )
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(authenticationFailure))
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(genericFailure) == false)
    }

    @Test
    func legacyMislabelWithLocalSecretBecomesOfflineAvailable() {
        let account = AppleAccountRecord(
            maskedEmail: "a***@icloud.com",
            accountIdentifier: "account",
            teamID: "TEAM",
            teamName: "Team",
            status: .needsVerification,
            lastVerifiedAt: Date()
        )
        #expect(
            AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: true)
                == .availableOffline
        )
        #expect(
            AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: false)
                == .needsVerification
        )
    }

    @Test
    func offlineAvailableAccountRemainsSelectable() {
        let account = AppleAccountRecord(
            maskedEmail: "a***@icloud.com",
            accountIdentifier: "account",
            teamID: "TEAM",
            teamName: "Team",
            status: .availableOffline,
            lastVerifiedAt: Date()
        )
        #expect(AccountAvailabilityPolicy.isSelectable(account))
    }
    @Test
    func recoveredLocalCredentialOnlyRepairsMissingStatus() {
        var account = AppleAccountRecord(maskedEmail: "a***@example.com", accountIdentifier: "account",
            teamID: "TEAM", teamName: "Team", status: .needsVerification,
            verificationFailureReason: .localCredentialsMissing, lastVerifiedAt: Date())
        #expect(AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: false) == .needsVerification)
        #expect(AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: true) == .availableOffline)
        for reason in [AccountVerificationFailureReason.sessionExpired, .credentialsRejected, .localCredentialsMismatch] {
            account.verificationFailureReason = reason
            #expect(AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: true) == .needsVerification)
        }
    }

    @Test
    func explicitAuthenticationFailureReasonPreventsLegacyAutoRepair() {
        let account = AppleAccountRecord(
            maskedEmail: "a***@icloud.com",
            accountIdentifier: "account",
            teamID: "TEAM",
            teamName: "Team",
            status: .needsVerification,
            verificationFailureReason: .credentialsRejected,
            lastVerifiedAt: Date()
        )
        #expect(
            AccountAvailabilityPolicy.repairedStatus(for: account, hasLocalSecret: true)
                == .needsVerification
        )
    }

    @Test(arguments: [
        ("SEAL-AUTH-102", AccountVerificationFailureReason.credentialsRejected),
        ("SEAL-AUTH-105a", AccountVerificationFailureReason.localCredentialsMissing),
        ("SEAL-AUTH-106", AccountVerificationFailureReason.localCredentialsMismatch)
    ])
    func explicitAuthenticationFailuresPersistTheirReason(
        code: String,
        expected: AccountVerificationFailureReason
    ) {
        let failure = ImportFailure(
            title: "账号需要重新验证",
            reason: "认证状态失效",
            recovery: "重新验证 Apple ID",
            code: code
        )
        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == expected)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure))
    }

    @Test
    func genericAuthentication105DoesNotInvalidateSavedAccount() {
        let failure = ImportFailure(
            title: "请求失败",
            reason: "Apple 服务返回了未细分的 105 错误。",
            recovery: "稍后重试",
            code: "SEAL-AUTH-105"
        )

        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == nil)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

    @Test
    func structuredCredentialRejectionDoesNotNeedCodePrefixInference() {
        let failure = ImportFailure(
            title: "Apple ID 需要重新验证",
            reason: "Apple 已明确拒绝当前登录凭据。",
            recovery: "重新验证 Apple ID",
            code: "SEAL-AUTH-102b",
            condition: .credentialsRejected,
            action: .reauthenticateAccount,
            route: .account,
            retryDisposition: .manual,
            operation: .validateAccount,
            origin: .authentication
        )

        #expect(failure.condition == .credentialsRejected)
        #expect(failure.operation == .validateAccount)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure))
    }

    @Test(arguments: [
        ("SEAL-AUTH-102d", AccountVerificationFailureReason.credentialsRejected),
        ("SEAL-AUTH-105a", AccountVerificationFailureReason.localCredentialsMissing),
        ("SEAL-AUTH-105e", AccountVerificationFailureReason.localCredentialsMissing)
    ])
    func suffixedAuthenticationFailuresKeepTheirReason(
        code: String,
        expected: AccountVerificationFailureReason
    ) {
        let failure = ImportFailure(
            title: "账号需要重新验证",
            reason: "认证状态失效",
            recovery: "重新验证 Apple ID",
            code: code
        )
        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == expected)
    }

    @Test(arguments: [
        "SEAL-AUTH-105f",
        "SEAL-AUTH-107",
        "SEAL-AUTH-107a",
        "SEAL-AUTH-107t"
    ])
    func teamLookupSessionAndTimeoutFailuresDoNotRequireReverification(code: String) {
        let failure = ImportFailure(
            title: "请求失败",
            reason: "会话或团队查询失败",
            recovery: "稍后重试",
            code: code
        )
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

    @Test(arguments: ["SEAL-AUTH-102c", "SEAL-AUTH-102e"])
    func ambiguousAuthAndHandshakeFailuresDoNotInvalidateSavedAccount(code: String) {
        let failure = ImportFailure(
            title: "登录握手未通过",
            reason: "Apple 登录握手或认证状态暂不可用。",
            recovery: "检查设备环境后重试。",
            code: code
        )

        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == nil)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

    @Test
    func structuredAuthenticationHandshakeFailureDoesNotInvalidateSavedAccount() {
        let failure = ImportFailure(
            title: "登录握手未通过",
            reason: "Apple 拒绝了设备环境握手。",
            recovery: "检查系统时间和 Anisette 环境后重试。",
            code: "SEAL-AUTH-102e",
            condition: .authenticationHandshakeRejected,
            action: .waitThenRetry,
            retryDisposition: .manual,
            operation: .sign,
            origin: .authentication
        )

        #expect(AppleServiceFailurePolicy.verificationFailureReason(for: failure) == nil)
        #expect(AppleServiceFailurePolicy.shouldRequireReverification(failure) == false)
    }

}
