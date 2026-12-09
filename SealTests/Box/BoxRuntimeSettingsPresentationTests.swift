import XCTest
@testable import Seal

final class BoxRuntimeSettingsPresentationTests: XCTestCase {
    func testUnknownCapabilitiesDoNotInventDefaultsOrAllowEdits() {
        let snapshot = BoxRuntimeSettingsPresentation()
        XCTAssertNil(snapshot.choices[.mode])
        XCTAssertNil(snapshot.toggles[.jit])
        XCTAssertNil(snapshot.permissionsTitle)
        XCTAssertFalse(snapshot.permits(.toggle(.jit, true)))
    }

    func testOnlyServiceSupportedOptionsCanBeRequested() {
        let snapshot = BoxRuntimeSettingsPresentation(
            choices: [.mode: .init(currentID: "auto", options: [
                .init(id: "auto", title: "自动"),
                .init(id: "native", title: "独立进程")
            ])],
            toggles: [.jit: false], editableChoices: [.mode],
            editableToggles: [.jit], isRunning: false
        )
        XCTAssertEqual(snapshot.choices[.mode]?.currentTitle, "自动")
        XCTAssertTrue(snapshot.permits(.choose(.mode, "native")))
        XCTAssertFalse(snapshot.permits(.choose(.mode, "unsupported")))
        XCTAssertTrue(snapshot.permits(.toggle(.jit, true)))
        XCTAssertFalse(snapshot.permits(.toggle(.background, true)))
    }

    func testRunningOrUnknownProcessStateDisallowsChanges() {
        var snapshot = BoxRuntimeSettingsPresentation(
            toggles: [.jit: false], editableToggles: [.jit], isRunning: true
        )
        XCTAssertFalse(snapshot.permits(.toggle(.jit, true)))
        snapshot.isRunning = nil
        XCTAssertFalse(snapshot.permits(.toggle(.jit, true)))
    }
}
