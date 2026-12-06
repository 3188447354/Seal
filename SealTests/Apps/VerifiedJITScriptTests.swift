import Foundation
import XCTest
@testable import Seal

final class VerifiedJITScriptTests: XCTestCase {
    func testUnrecognizedPayloadDoesNotFallBackToNamedScript() {
        let payload = Data("unrecognized".utf8).base64EncodedString()
        XCTAssertEqual(VerifiedJITScript.selection(name: "legacy.js", payload: payload), .unsupported)
    }

    func testAbsentAndUnrecognizedNamesHaveDifferentMeaning() {
        XCTAssertEqual(VerifiedJITScript.selection(name: nil, payload: nil), .automatic)
        XCTAssertEqual(VerifiedJITScript.selection(name: "custom.js", payload: nil), .unsupported)
        XCTAssertEqual(VerifiedJITScript.selection(name: "legacy.js", payload: nil), .bundled("legacy"))
    }

    func testDefaultResourceUsesOriginalIdentifierWhenAppNameHasChanged() {
        XCTAssertEqual(
            VerifiedJITScript.defaultResource(for: "Renamed", bundleIdentifier: "com.utmapp.UTM.TEAM123456"),
            "legacy"
        )
        XCTAssertEqual(
            VerifiedJITScript.defaultResource(for: "Renamed", bundleIdentifier: "com.geode.launcher"),
            "Geode"
        )
        XCTAssertEqual(
            VerifiedJITScript.defaultResource(for: "Renamed", bundleIdentifier: "com.utmapp.UTM-SE"),
            "universal"
        )
    }
}
