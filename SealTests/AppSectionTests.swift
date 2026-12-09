import XCTest
@testable import Seal

final class AppSectionTests: XCTestCase {
    func testRootSectionsMatchTheTwoEntryPointNavigation() {
        XCTAssertEqual(AppSection.allCases, [.sources, .apps, .box, .settings])
    }

    func testRootSectionTitlesAreConciseChinese() {
        XCTAssertEqual(AppSection.apps.title, "应用")
        XCTAssertEqual(AppSection.settings.title, "我的")
        XCTAssertEqual(AppSection.box.title, "Box")
    }

    func testRootSectionIconsAreStable() {
        XCTAssertEqual(AppSection.apps.systemImage, "square.grid.2x2")
        XCTAssertEqual(AppSection.settings.systemImage, "person.crop.circle")
        XCTAssertEqual(AppSection.box.systemImage, "shippingbox.fill")
    }

    func testMissingAccountSetupOpensAddAccountDirectly() {
        XCTAssertEqual(SettingsRoute(EnvironmentSetupStep.account), .addAccount)
        XCTAssertEqual(SettingsRoute(EnvironmentSetupStep.pairing), .pairing)
    }
}
