import CoreGraphics
import XCTest
@testable import Seal

final class AgreementOnboardingLayoutTests: XCTestCase {
    func testMatchesTheSealDrawerGeometry() {
        XCTAssertEqual(AgreementOnboardingLayout.iconSize, 92)
        XCTAssertEqual(AgreementOnboardingLayout.iconCornerRadius, 22)
        XCTAssertEqual(AgreementOnboardingLayout.drawerCornerRadius, 29)
        XCTAssertEqual(AgreementOnboardingLayout.horizontalInset, 22)
        XCTAssertEqual(AgreementOnboardingLayout.initialDrawerFraction, 0.35)
        XCTAssertEqual(AgreementOnboardingLayout.compactContentSpacing, 16)
        XCTAssertEqual(AgreementOnboardingLayout.brandNamePointSize, 46)
        XCTAssertEqual(AgreementOnboardingLayout.brandTaglinePointSize, 20)
        XCTAssertEqual(AgreementOnboardingLayout.brandTagline, "为你的应用保持可用")
        XCTAssertEqual(AgreementOnboardingLayout.consentTitle, "欢迎使用")
    }

    func testAcknowledgingDeclineRestoresTheConsentDrawerAfterTheAlertDismisses() {
        var state = AgreementOnboardingPresentationState()
        state.decline()
        XCTAssertFalse(state.isConsentSheetPresented)
        XCTAssertTrue(state.isAwaitingDeclineAcknowledgement)
        state.acknowledgeDecline()
        XCTAssertTrue(state.isConsentSheetPresented)
        XCTAssertFalse(state.isAwaitingDeclineAcknowledgement)
    }

    func testReadingPolicyKeepsTheWelcomeDrawerPresented() {
        var state = AgreementOnboardingPresentationState()
        state.openPolicy(.privacy)
        XCTAssertTrue(state.isConsentSheetPresented)
        XCTAssertEqual(state.presentedPolicy, .privacy)
        state.closePolicy()
        XCTAssertTrue(state.isConsentSheetPresented)
        XCTAssertNil(state.presentedPolicy)
    }

    func testPrivacyConfirmationAndTermsInkAreBothRequired() {
        var state = AgreementOnboardingPresentationState()
        let ink = AgreementSignature(strokes: [[CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.5, y: 0.2)]], aspectRatio: 2)

        state.confirmPrivacyRead()
        XCTAssertFalse(state.privacyRead)
        state.openPolicy(.privacy)
        state.signTerms(ink)
        XCTAssertNil(state.termsSignature)
        state.confirmPrivacyRead()
        state.closePolicy()
        XCTAssertTrue(state.privacyRead)
        XCTAssertFalse(state.canAgree)

        state.openPolicy(.terms)
        state.signTerms(AgreementSignature(strokes: [[.zero]], aspectRatio: 2))
        XCTAssertFalse(state.canAgree)
        state.signTerms(ink)
        state.closePolicy()
        XCTAssertTrue(state.canAgree)
        XCTAssertEqual(state.termsSignature, ink)
    }
}
