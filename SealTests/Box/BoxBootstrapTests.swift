import Foundation
import XCTest
@testable import Seal

final class BoxBootstrapTests: XCTestCase {
    private func withContainer(_ body: (URL, UUID, UUID, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = UUID()
        let container = UUID()
        let directory = root.appendingPathComponent(app.uuidString)
            .appendingPathComponent("Containers").appendingPathComponent(container.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root, app, container, directory)
    }

    func testInitializesAndPreservesExistingDocuments() throws {
        try withContainer { root, app, container, directory in
            let result = try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root)
            XCTAssertEqual(result.containerID, container)
            let document = directory.appendingPathComponent("Documents/keep")
            try Data([42]).write(to: document)
            _ = try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root)
            XCTAssertEqual(try Data(contentsOf: document), Data([42]))
            for path in ["Documents", "Library/Preferences", "Library/Application Support", "Library/Caches", "tmp"] {
                var isDirectory = ObjCBool(false)
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path, isDirectory: &isDirectory))
                XCTAssertTrue(isDirectory.boolValue)
            }
        }
    }

    func testRejectsSymlinkedLibraryWithoutTouchingTarget() throws {
        try withContainer { root, app, container, directory in
            let outside = root.appendingPathComponent("Outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("Library"),
                                                       withDestinationURL: outside)
            XCTAssertThrowsError(try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }
    }
}
