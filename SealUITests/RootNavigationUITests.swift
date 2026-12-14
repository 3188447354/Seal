import XCTest

final class RootNavigationUITests: XCTestCase {
    @MainActor
    func testSwitchesBetweenTheTwoRootTabs() {
        let app = XCUIApplication()
        // 显式越过开屏协议门控：它把 `RootTabView` 整个挡在协议页后面，
        // 不越过的话下面第 10 行「Seal」标题就会超时（2026-10-08 CI 的真实报红）。
        app.launchArguments = ["--ui-testing-empty", "--ui-testing-agreement-accepted"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Seal"].waitForExistence(timeout: 10))
        let appsTab = tabButton(identifier: "root-tab-apps", title: "应用", in: app)
        let settingsTab = tabButton(identifier: "root-tab-settings", title: "我的", in: app)
        XCTAssertTrue(appsTab.waitForExistence(timeout: 10))
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))

        settingsTab.tap()
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 5))

        appsTab.tap()
        XCTAssertTrue(app.staticTexts["Seal"].waitForExistence(timeout: 5))

        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "Seal Root Navigation"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testBoxUsesNativeTabAndEmptyLibrary() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-empty", "--ui-testing-agreement-accepted"]
        app.launch()
        let box = tabButton(identifier: "root-tab-box", title: "Box", in: app)
        XCTAssertTrue(box.waitForExistence(timeout: 10))
        box.tap()
        XCTAssertTrue(app.textFields["box-app-search"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["容器应用"].exists)
        XCTAssertTrue(app.staticTexts["暂无容器应用"].exists)
        let importButton = app.buttons["box-import-toolbar-button"]
        XCTAssertTrue(importButton.exists)
        // Import is wired to the real document picker now (phase 1);
        // the old "not yet available" alert no longer appears.
        // The picker covers the screen; its cancel/close label varies by
        // OS version, so accept either that button or the import button
        // becoming non-hittable under the presented picker.
        let pickerCancel = app.buttons
            .matching(NSPredicate(format: "label IN %@", ["取消", "Cancel", "关闭", "Close"]))
            .firstMatch
        importButton.tap()
        let deadline = Date().addingTimeInterval(10)
        var pickerShown = false
        while Date() < deadline, !pickerShown {
            pickerShown = pickerCancel.exists || !importButton.isHittable
            if !pickerShown { Thread.sleep(forTimeInterval: 0.5) }
        }
        XCTAssertTrue(pickerShown)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Box UI - empty library"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func tabButton(identifier: String, title: String, in app: XCUIApplication) -> XCUIElement {
        let identified = app.buttons[identifier]
        if identified.waitForExistence(timeout: 2) {
            return identified
        }
        return app.tabBars.buttons[title]
    }
}
