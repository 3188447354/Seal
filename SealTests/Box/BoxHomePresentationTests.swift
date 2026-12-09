import XCTest
@testable import Seal

final class BoxHomePresentationTests: XCTestCase {
    func testSearchByNameOrBundleID() {
        let app = BoxAppRowModel(id: UUID(), name: "轻小说文库", version: "0.5.6",
                                 bundleIdentifier: "org.mewx.wenku8Flutter")
        XCTAssertTrue(app.matches("  "))
        XCTAssertTrue(app.matches("轻小说"))
        XCTAssertTrue(app.matches("WENKU8"))
        XCTAssertFalse(app.matches("录音机"))
    }
}
