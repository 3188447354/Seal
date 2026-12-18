import XCTest
@testable import Seal

final class BoxRuntimeSettingsPresentationTests: XCTestCase {
    func testUnknownCapabilitiesDoNotInventDefaultsOrAllowEdits() {
        let snapshot = BoxRuntimeSettingsPresentation()
        XCTAssertNil(snapshot.choices[.mode])
        XCTAssertNil(snapshot.toggles[.diagnostics])
        XCTAssertNil(snapshot.permissionsTitle)
        XCTAssertFalse(snapshot.permits(.toggle(.diagnostics, true)))
    }

    func testOnlyServiceSupportedOptionsCanBeRequested() {
        let snapshot = BoxRuntimeSettingsPresentation(
            choices: [.mode: .init(currentID: "auto", options: [
                .init(id: "auto", title: "自动"),
                .init(id: "native", title: "独立进程")
            ])],
            toggles: [.diagnostics: false], editableChoices: [.mode],
            editableToggles: [.diagnostics], isRunning: false
        )
        XCTAssertEqual(snapshot.choices[.mode]?.currentTitle, "自动")
        XCTAssertTrue(snapshot.permits(.choose(.mode, "native")))
        XCTAssertFalse(snapshot.permits(.choose(.mode, "unsupported")))
        XCTAssertTrue(snapshot.permits(.toggle(.diagnostics, true)))
        XCTAssertFalse(snapshot.permits(.toggle(.background, true)))
    }

    func testRunningOrUnknownProcessStateDisallowsChanges() {
        var snapshot = BoxRuntimeSettingsPresentation(
            toggles: [.diagnostics: false], editableToggles: [.diagnostics], isRunning: true
        )
        XCTAssertFalse(snapshot.permits(.toggle(.diagnostics, true)))
        snapshot.isRunning = nil
        XCTAssertFalse(snapshot.permits(.toggle(.diagnostics, true)))
    }
}
