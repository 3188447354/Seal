import XCTest

final class DrawerHeightTests: XCTestCase {
    @MainActor
    func testAppearanceDrawerCannotBeDraggedToFullScreen() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-empty", "--ui-testing-agreement-accepted"]
        app.launch()
        // Native TabView exposes its localized tab title on recent iOS versions.
        let identifiedSettings = app.buttons["root-tab-settings"]
        let settings = identifiedSettings.waitForExistence(timeout: 2)
            ? identifiedSettings : app.tabBars.buttons["我的"]
        guard settings.waitForExistence(timeout: 15) else {
            XCTFail("无法找到我的 Tab")
            return
        }
        settings.tap()
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 5))
        let appearance = app.staticTexts["外观与主题"].firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        for _ in 0..<3 where !appearance.isHittable { app.swipeUp() }
        appearance.tap()
        XCTAssertTrue(app.staticTexts["主题色"].waitForExistence(timeout: 5))
        let title = app.staticTexts["外观与主题"].firstMatch
        let originalY = title.frame.minY
        XCTAssertGreaterThan(originalY, app.frame.height * 0.15)
        for _ in 0..<2 {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let handle = origin.withOffset(CGVector(dx: title.frame.midX, dy: title.frame.minY - 16))
            let destination = origin.withOffset(CGVector(dx: title.frame.midX, dy: 70))
            handle.press(forDuration: 0.1, thenDragTo: destination)
            XCTAssertEqual(title.frame.minY, originalY, accuracy: 20)
        }
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Fixed appearance drawer after upward drags"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
