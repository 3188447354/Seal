import XCTest
@testable import Seal

/// 协议版本与同意状态的最小测试。
final class AgreementVersionTests: XCTestCase {

    private func withDefaults(_ test: (UserDefaults) throws -> Void) rethrows {
        let suite = "SealAgreementTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try test(defaults)
    }

    func testNeedsOnboardingWhenNeverAgreed() {
        withDefaults { defaults in
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))
        }
    }

    func testCoverUpdateRequiresCurrentTermsSignatureAndPrivacyConfirmation() throws {
        try withDefaults { defaults in
            let signature = AgreementSignature(
                strokes: [[.zero, CGPoint(x: 0.5, y: 0.5)]], aspectRatio: 2.5
            )
            let ink = try XCTUnwrap(signature.data(version: AgreementVersion.current))
            defaults.set(AgreementVersion.current, forKey: AgreementVersion.storageKey)
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))

            defaults.set(AgreementVersion.current, forKey: AgreementVersion.privacyReadVersionKey)
            XCTAssertTrue(AgreementVersion.hasReadPrivacy(in: defaults))
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))

            defaults.set(Data([0]), forKey: AgreementPolicyDocument.terms.signatureKey)
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))
            defaults.set(ink, forKey: AgreementPolicyDocument.terms.signatureKey)
            XCTAssertFalse(needsAgreementOnboarding(arguments: [], defaults: defaults))

            defaults.removeObject(forKey: AgreementVersion.privacyReadVersionKey)
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))
            defaults.set(ink, forKey: AgreementPolicyDocument.privacy.signatureKey)
            XCTAssertFalse(needsAgreementOnboarding(arguments: [], defaults: defaults))
        }
    }

    func testNeedsOnboardingWhenVersionUpgraded() {
        withDefaults { defaults in
            defaults.set(AgreementVersion.current - 1, forKey: AgreementVersion.storageKey)
            XCTAssertTrue(needsAgreementOnboarding(arguments: [], defaults: defaults))
        }
    }

    /// 元数据不为空，且版本号只有一个源
    func testAgreementMetadataNotEmpty() {
        XCTAssertFalse(AgreementMetadata.Privacy.effectiveDate.isEmpty)
        XCTAssertFalse(AgreementMetadata.Terms.effectiveDate.isEmpty)
        XCTAssertGreaterThan(AgreementVersion.current, 0)
    }
}
