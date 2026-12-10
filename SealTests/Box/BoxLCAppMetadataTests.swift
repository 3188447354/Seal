import XCTest
@testable import Seal

final class BoxLCAppMetadataTests: XCTestCase {
    func testOriginalFallbacksAndURLSchemeOrder() throws {
        let result = try BoxLCAppMetadata.read([
            "CFBundleIdentifier": "com.example.demo",
            "CFBundleExecutable": "Demo",
            "CFBundleName": "Fallback",
            "CFBundleVersion": "12",
            "CFBundleURLTypes": [
                ["CFBundleURLSchemes": ["demo", "demo2"]],
                ["CFBundleURLSchemes": ["demo3"]]
            ]
        ])
        XCTAssertEqual(result.displayName, "Fallback")
        XCTAssertEqual(result.version, "12")
        XCTAssertEqual(result.urlSchemes, ["demo", "demo2", "demo3"])
    }

    func testRejectsUnsafeExecutableAndIgnoresImportedLCIdentity() throws {
        XCTAssertThrowsError(try BoxLCAppMetadata.read([
            "CFBundleIdentifier": "com.example.demo", "CFBundleExecutable": "../Outside"
        ]))
        let result = try BoxLCAppMetadata.read([
            "CFBundleIdentifier": "com.example.demo", "CFBundleExecutable": "Demo",
            "LCOrignalBundleIdentifier": "com.example.spoofed", "doUseLCBundleId": true
        ])
        XCTAssertEqual(result.bundleIdentifier, "com.example.demo")
        XCTAssertEqual(result.displayName, "Demo")
        XCTAssertEqual(result.version, "Unknown")
    }
}
