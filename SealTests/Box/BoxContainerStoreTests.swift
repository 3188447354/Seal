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
        let initialGroup = try XCTUnwrap(initial["keychainGroupId"] as? Int)
        XCTAssertTrue((1...127).contains(initialGroup))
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
        let cloneGroup = try XCTUnwrap(renamed["keychainGroupId"] as? Int)
        XCTAssertTrue((1...127).contains(cloneGroup))
        XCTAssertNotEqual(cloneGroup, initialGroup)
        let exported = try XCTUnwrap(store.perform(.exportBackup(cloneID)).backupURL)
        defer { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
        let restored = try store.perform(.importBackup, backup: exported).presentation
        let restoredID = try XCTUnwrap(restored.activeContainerID)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(restoredID.uuidString + "/Documents/keep")), Data([42]))
        let restoredMetadata = base.appendingPathComponent(restoredID.uuidString).appendingPathComponent(BoxLCContainerMetadata.filename)
        let restoredInfo = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: restoredMetadata), format: nil) as? [String: Any])
        XCTAssertEqual(restoredInfo["name"] as? String, "恢复的容器")
        let restoredGroup = try XCTUnwrap(restoredInfo["keychainGroupId"] as? Int)
        XCTAssertTrue((1...127).contains(restoredGroup))
        XCTAssertFalse([initialGroup, cloneGroup].contains(restoredGroup))
        _ = try store.perform(.select(record.containerID))
        _ = try store.perform(.delete(record.containerID))
        XCTAssertEqual(try store.load().entries.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }

    func testKeychainGroupAllocationStaysInRangeAndRepairsLegacyValues() {
        var entries = (0..<40).map { index in
            BoxContainerEntry(id: UUID(), name: "C\(index)", createdAt: Date(),
                              keychainGroupId: [nil, -1, 0, 128, 7][index % 5])
        }
        BoxContainerStore.assignKeychainGroups(to: &entries)
        let groups = entries.compactMap(\.keychainGroupId)
        XCTAssertEqual(groups.count, entries.count)
        XCTAssertTrue(groups.allSatisfy { (1...127).contains($0) })
        XCTAssertEqual(Set(groups).count, groups.count)
        // Allocation is stable: a second pass changes nothing.
        var again = entries
        XCTAssertFalse(BoxContainerStore.assignKeychainGroups(to: &again))
        XCTAssertEqual(again, entries)
    }

    func testExhaustedKeychainGroupsFailLaunchSynchronizeWith511() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = BoxImportedApp(id: UUID(), name: "Fixture", version: "1", bundleIdentifier: "com.example.fixture",
            size: 1, iconData: nil, sha256: "", createdAt: Date(), containerID: UUID(), warnings: [])
        let app = root.appendingPathComponent(record.id.uuidString)
        let base = app.appendingPathComponent("Containers")
        var entries = (1...127).map { group in
            BoxContainerEntry(id: UUID(), name: "C\(group)", createdAt: Date(), keychainGroupId: group)
        }
        let active = BoxContainerEntry(id: record.containerID, name: "Active", createdAt: Date(),
                                       keychainGroupId: -1)
        entries.append(active)
        for entry in entries {
            try FileManager.default.createDirectory(
                at: base.appendingPathComponent(entry.id.uuidString), withIntermediateDirectories: true)
        }
        let store = BoxContainerStore(appDirectory: app, record: record)
        let index = BoxContainerIndex(activeID: active.id, entries: entries)
        XCTAssertThrowsError(try store.synchronizeLCMetadata(index, activeContainerID: active.id)) {
            guard case BoxContainerError.keychainGroupUnavailable = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
            XCTAssertEqual(($0 as? BoxContainerError)?.code, "SEAL-BOX-511")
        }
        // The active container must never be left pointing at Seal's bare
        // group (-1) or the undeclared suffix 0.
        let activeMetadata = base.appendingPathComponent(active.id.uuidString)
            .appendingPathComponent(BoxLCContainerMetadata.filename)
        if FileManager.default.fileExists(atPath: activeMetadata.path) {
            let info = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: activeMetadata), format: nil) as? [String: Any])
            XCTAssertFalse([-1, 0].contains(info["keychainGroupId"] as? Int ?? -1))
        }
    }
}
