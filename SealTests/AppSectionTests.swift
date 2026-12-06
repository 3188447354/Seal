import XCTest
@testable import Seal

final class AppSectionTests: XCTestCase {
    func testRootSectionsMatchTheTwoEntryPointNavigation() {
        #if DEBUG
        XCTAssertEqual(AppSection.allCases, [.apps, .sources, .container, .settings])
        #else
        XCTAssertEqual(AppSection.allCases, [.apps, .sources, .settings])
        #endif
    }

    func testRootSectionTitlesAreConciseChinese() {
        XCTAssertEqual(AppSection.apps.title, "应用")
        XCTAssertEqual(AppSection.settings.title, "我的")
    }

    func testRootSectionIconsAreStable() {
        XCTAssertEqual(AppSection.apps.systemImage, "square.grid.2x2")
        XCTAssertEqual(AppSection.settings.systemImage, "person.crop.circle")
    }

    func testMissingAccountSetupOpensAddAccountDirectly() {
        XCTAssertEqual(SettingsRoute(EnvironmentSetupStep.account), .addAccount)
        XCTAssertEqual(SettingsRoute(EnvironmentSetupStep.pairing), .pairing)
    }
}
