import Foundation
import XCTest
@testable import Seal

final class BoxGuestPrepareTests: XCTestCase {
    func testRejectsNonExecutableAndPreservesOriginal() throws {
        let ipa = try IPAArchiveFixture.make()
        let root = ipa.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("Guest")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let original = try Data(contentsOf: ipa)
        XCTAssertThrowsError(try BoxGuestPrepare().prepare(ipa: ipa, workspace: workspace,
                                                           expectedBundleID: "com.example.demo"))
        XCTAssertEqual(try Data(contentsOf: ipa), original)
    }

    func testRejectsNonemptyWorkspace() throws {
        let ipa = try IPAArchiveFixture.make()
        let root = ipa.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("Guest")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let marker = workspace.appendingPathComponent("Keep")
        try Data([42]).write(to: marker)
        XCTAssertThrowsError(try BoxGuestPrepare().prepare(ipa: ipa, workspace: workspace,
                                                           expectedBundleID: "com.example.demo"))
        XCTAssertEqual(try Data(contentsOf: marker), Data([42]))
    }
}
