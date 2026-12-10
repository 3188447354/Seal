import Foundation
import XCTest
@testable import Seal

final class BoxContainerStoreTests: XCTestCase {
    func testPersistentSelectionCloneAndBackupRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = BoxImportedApp(id: UUID(), name: "Fixture", version: "1", bundleIdentifier: "com.example.fixture",
            size: 1, iconData: nil, sha256: "", createdAt: Date(), containerID: UUID(), warnings: [])
        let app = root.appendingPathComponent(record.id.uuidString)
        let base = app.appendingPathComponent("Containers")
        let original = base.appendingPathComponent(record.containerID.uuidString)
        try FileManager.default.createDirectory(at: original.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        let file = original.appendingPathComponent("Documents/keep")
        try Data([42]).write(to: file)
        let store = BoxContainerStore(appDirectory: app, record: record)
        XCTAssertEqual(try store.load().activeID, record.containerID)
        _ = try store.presentation()
        let originalMetadata = original.appendingPathComponent(BoxLCContainerMetadata.filename)
        let initial = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: originalMetadata), format: nil) as? [String: Any])
        XCTAssertEqual(initial["appIdentifier"] as? String, record.bundleIdentifier)
        XCTAssertEqual(initial["keychainGroupId"] as? Int, -1)
        XCTAssertThrowsError(try store.perform(.delete(record.containerID)))
        let cloned = try store.perform(.clone(record.containerID), name: "Copy").presentation
        let cloneID = try XCTUnwrap(cloned.activeContainerID)
        XCTAssertNotEqual(cloneID, record.containerID)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(cloneID.uuidString + "/Documents/keep")), Data([42]))
        _ = try store.perform(.rename(cloneID), name: "Renamed")
        XCTAssertEqual(try store.presentation().current?.name, "Renamed")
        let cloneMetadata = base.appendingPathComponent(cloneID.uuidString).appendingPathComponent(BoxLCContainerMetadata.filename)
        let renamed = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: cloneMetadata), format: nil) as? [String: Any])
        XCTAssertEqual(renamed["name"] as? String, "Renamed")
        XCTAssertEqual(renamed["keychainGroupId"] as? Int, -1)
        let exported = try XCTUnwrap(store.perform(.exportBackup(cloneID)).backupURL)
        defer { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        let restored = try store.perform(.importBackup, backup: exported).presentation
        let restoredID = try XCTUnwrap(restored.activeContainerID)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(restoredID.uuidString + "/Documents/keep")), Data([42]))
        let restoredMetadata = base.appendingPathComponent(restoredID.uuidString).appendingPathComponent(BoxLCContainerMetadata.filename)
        let restoredInfo = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: restoredMetadata), format: nil) as? [String: Any])
        XCTAssertEqual(restoredInfo["name"] as? String, "恢复的容器")
        XCTAssertEqual(restoredInfo["keychainGroupId"] as? Int, -1)
        _ = try store.perform(.select(record.containerID))
        _ = try store.perform(.delete(record.containerID))
        XCTAssertEqual(try store.load().entries.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
}
