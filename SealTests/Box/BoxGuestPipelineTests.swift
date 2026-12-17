import Foundation
import XCTest
@testable import Seal

final class BoxGuestPipelineTests: XCTestCase {
    private func record() -> BoxPreparedGuestRecord {
        BoxPreparedGuestRecord(version: BoxGuestPipeline.preparedVersion,
                               ipaSHA256: "abc", bundleIdentifier: "com.example.guest",
                               certificateSHA256: String(repeating: "a", count: 64),
                               certificateSerialNumber: "1234", teamIdentifier: "TEAM123456",
                               hostBundleIdentifier: "com.example.seal",
                               patchRevision: BoxGuestPipeline.patchRevision,
                               dontInjectTweakLoader: true, segCountMismatch: true)
    }

    func testPreparedGuestReuseRequiresEveryIdentityInput() {
        let expected = record()
        let names = ["com.example.guest.app"]
        // Conversion output flags are not identity inputs.
        var stored = record()
        stored.dontInjectTweakLoader = false
        stored.segCountMismatch = false
        XCTAssertTrue(BoxGuestPipeline.isCurrent(stored, expected: expected, guestAppNames: names))
        XCTAssertFalse(BoxGuestPipeline.isCurrent(nil, expected: expected, guestAppNames: names))
        XCTAssertFalse(BoxGuestPipeline.isCurrent(stored, expected: expected, guestAppNames: []))
        XCTAssertFalse(BoxGuestPipeline.isCurrent(stored, expected: expected,
                                                  guestAppNames: ["com.example.guest.app", "other.app"]))
        XCTAssertFalse(BoxGuestPipeline.isCurrent(stored, expected: expected,
                                                  guestAppNames: ["renamed.app"]))

        let mutations: [(inout BoxPreparedGuestRecord) -> Void] = [
            { $0.version += 1 },
            { $0.ipaSHA256 = "def" },
            { $0.bundleIdentifier = "com.example.other" },
            { $0.certificateSHA256 = String(repeating: "b", count: 64) },
            { $0.certificateSerialNumber = "9999" },
            { $0.certificateSerialNumber = nil },
            { $0.teamIdentifier = "OTHER12345" },
            { $0.hostBundleIdentifier = "com.example.renamed" },
            { $0.patchRevision += 1 }
        ]
        for mutate in mutations {
            var changed = stored
            mutate(&changed)
            XCTAssertFalse(BoxGuestPipeline.isCurrent(changed, expected: expected, guestAppNames: names))
        }
    }

    func testDeleteAppRemovesWholeAppDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = BoxImportedApp(id: UUID(), name: "Fixture", version: "1",
                                    bundleIdentifier: "com.example.fixture", size: 4,
                                    iconData: nil, sha256: "abc", createdAt: Date(),
                                    containerID: UUID(), warnings: [])
        let app = root.appendingPathComponent(record.id.uuidString)
        let container = app.appendingPathComponent("Containers")
            .appendingPathComponent(record.containerID.uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: app.appendingPathComponent("Original.ipa"))
        try JSONEncoder().encode(record).write(to: app.appendingPathComponent("Record.json"))
        let guest = app.appendingPathComponent("Guest/com.example.fixture.app")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)

        let library = BoxImportLibrary(root: root)
        let listed = try await library.list()
        XCTAssertEqual(listed.map(\.id), [record.id])
        try await library.deleteApp(record.id, runningContainerIDs: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
        let afterDelete = try await library.list()
        XCTAssertTrue(afterDelete.isEmpty)
        // Deleting again is a damaged-record error, not a silent success.
        do {
            try await library.deleteApp(record.id, runningContainerIDs: [])
            XCTFail("Expected damaged record")
        } catch BoxImportError.damagedRecord {
            // Expected.
        }
    }

    func testDeleteAppRefusesRunningContainer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = BoxImportedApp(id: UUID(), name: "Fixture", version: "1",
                                    bundleIdentifier: "com.example.fixture", size: 4,
                                    iconData: nil, sha256: "abc", createdAt: Date(),
                                    containerID: UUID(), warnings: [])
        let app = root.appendingPathComponent(record.id.uuidString)
        let container = app.appendingPathComponent("Containers")
            .appendingPathComponent(record.containerID.uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: app.appendingPathComponent("Original.ipa"))
        try JSONEncoder().encode(record).write(to: app.appendingPathComponent("Record.json"))

        let library = BoxImportLibrary(root: root)
        do {
            try await library.deleteApp(record.id,
                                        runningContainerIDs: [record.containerID])
            XCTFail("Expected guestRunning")
        } catch let error as BoxImportError {
            XCTAssertEqual(error.code, "SEAL-BOX-522")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        // An unrelated running container does not block the delete.
        try await library.deleteApp(record.id, runningContainerIDs: [UUID()])
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
    }
}
