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
            for path in ["Documents", "Library/Preferences", "Library/Application Support",
                         "Library/Caches", "Library/Cookies", "SystemData", "tmp"] {
                var isDirectory = ObjCBool(false)
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path, isDirectory: &isDirectory))
                XCTAssertTrue(isDirectory.boolValue)
            }
        }
    }

    func testPreservesCookiesAndSystemDataOnRepeatedInitialization() throws {
        try withContainer { root, app, container, directory in
            _ = try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root)
            for path in ["Library/Cookies/keep", "SystemData/keep"] {
                try Data([42]).write(to: directory.appendingPathComponent(path))
            }
            _ = try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root)
            for path in ["Library/Cookies/keep", "SystemData/keep"] {
                XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(path)), Data([42]))
            }
        }
    }

    func testRejectsSymlinkedSystemDataWithoutTouchingTarget() throws {
        try withContainer { root, app, container, directory in
            let outside = root.appendingPathComponent("Outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("SystemData"),
                                                       withDestinationURL: outside)
            XCTAssertThrowsError(try BoxLaunchEnvironment.initialize(appID: app, containerID: container, libraryRoot: root))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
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
