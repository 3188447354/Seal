import XCTest

final class DrawerHeightTests: XCTestCase {
    @MainActor
    private func openAppearanceDrawer() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing-empty", "--ui-testing-agreement-accepted"]
        app.launch()
        let settings = app.buttons["root-tab-settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let appearance = app.staticTexts["外观与主题"].firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        for _ in 0..<3 where !appearance.isHittable { app.swipeUp() }
        appearance.tap()
        XCTAssertTrue(app.staticTexts["主题色"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    func testAppearanceModeTracksPressAndDrag() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("液态玻璃交互需要 iOS 26") }
        let app = openAppearanceDrawer()
        let picker = app.segmentedControls["appearance-mode-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let automatic = picker.buttons["自动"]
        let light = picker.buttons["浅色"]
        let dark = picker.buttons["深色"]
        XCTAssertTrue(automatic.isHittable && light.isHittable && dark.isHittable)

        automatic.tap()
        XCTAssertTrue(automatic.isSelected)
        automatic.press(forDuration: 0.4, thenDragTo: dark)
        XCTAssertTrue(dark.isSelected)
        dark.press(forDuration: 0.4, thenDragTo: light)
        XCTAssertTrue(light.isSelected)
        automatic.tap()
        XCTAssertTrue(automatic.isSelected)
    }

    @MainActor
    func testAppearanceDrawerCannotBeDraggedToFullScreen() {
        let app = openAppearanceDrawer()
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
