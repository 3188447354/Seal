import XCTest

/// Exercises the agreement gate without the launch argument that skips it.
final class AgreementGateUITests: XCTestCase {
    /// 「未同意」这个前提**不用**依赖模拟器里攒下来的 `UserDefaults` ——
    /// 那样本用例会随执行顺序 / 模拟器是否复用而时红时绿。
    /// 用启动参数把它钉进 `NSArgumentDomain`（优先级高于持久域、且不落盘）：
    /// `AgreementOnboardingView` 读的就是 `UserDefaults.standard`，所以这里一定能读到 0。
    private static let storageKey = "seal.agreedAgreementVersion"

    @MainActor
    func testConfirmationEnablesAfterCompletePhraseAndOpensHome() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-empty", "-\(Self.storageKey)", "0"]
        app.launch()

        XCTAssertTrue(app.staticTexts["欢迎使用"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["import-toolbar-button"].exists)
        app.buttons["同意并继续"].tap()

        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let confirm = alert.buttons["确认并进入"]
        XCTAssertFalse(confirm.isEnabled)
        alert.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["欢迎使用"].exists)

        app.buttons["同意并继续"].tap()
        let input = alert.textFields["agreement-confirmation-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("我已阅读")
        XCTAssertFalse(confirm.isEnabled)
        input.typeText("并同意")
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        XCTAssertTrue(app.buttons["import-toolbar-button"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testAgreementLinksOpenTheirInAppDocuments() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing-empty",
            "-\(Self.storageKey)", "0"
        ]
        app.launch()

        XCTAssertTrue(app.buttons["agreement-privacy-link"].waitForExistence(timeout: 10))
        app.buttons["agreement-privacy-link"].tap()
        XCTAssertTrue(app.navigationBars["隐私政策"].waitForExistence(timeout: 10))

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["同意并继续"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["agreement-terms-link"].waitForExistence(timeout: 10))
        app.buttons["agreement-terms-link"].tap()
        XCTAssertTrue(app.navigationBars["用户协议"].waitForExistence(timeout: 10))
    }

}
