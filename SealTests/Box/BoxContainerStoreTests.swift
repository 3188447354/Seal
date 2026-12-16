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

extension BoxContainerStoreTests {
    private func makeStore(root: URL, bundleID: String) throws -> (BoxContainerStore, BoxImportedApp, URL) {
        let record = BoxImportedApp(id: UUID(), name: "Fixture", version: "1", bundleIdentifier: bundleID,
            size: 1, iconData: nil, sha256: "", createdAt: Date(), containerID: UUID(), warnings: [])
        let app = root.appendingPathComponent(record.id.uuidString)
        let container = app.appendingPathComponent("Containers/" + record.containerID.uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        return (BoxContainerStore(appDirectory: app, record: record), record, container)
    }

    func testKeychainGroupsAreAllocatedGloballyAcrossApps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var groups = Set<Int>()
        // Many apps under one library root must never share a group, even
        // though each index only knows its own container.
        for index in 0..<20 {
            let (store, record, _) = try makeStore(root: root, bundleID: "com.example.app\(index)")
            let containerIndex = try store.load()
            try store.synchronizeLCMetadata(containerIndex, activeContainerID: record.containerID)
            let group = try XCTUnwrap(store.load().entries.first?.keychainGroupId)
            XCTAssertTrue((1...127).contains(group))
            XCTAssertTrue(groups.insert(group).inserted, "group \(group) handed to two apps")
        }
    }

    func testReservedGroupsAreNeverAssigned() {
        var entries = (0..<10).map { index in
            BoxContainerEntry(id: UUID(), name: "C\(index)", createdAt: Date(),
                              keychainGroupId: index + 1)
        }
        BoxContainerStore.assignKeychainGroups(to: &entries, reserved: Set(1...127))
        XCTAssertTrue(entries.allSatisfy { $0.keychainGroupId == nil })
    }

    func testClonePreservesMetadataSettingsAndReportsKeychainNotCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, record, container) = try makeStore(root: root, bundleID: "com.example.clone")
        _ = try store.presentation()
        let metadataURL = container.appendingPathComponent(BoxLCContainerMetadata.filename)
        var info = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: metadataURL), format: nil) as? [String: Any])
        info["isolateAppGroup"] = true
        info["spoofIdentifierForVendor"] = true
        info["spoofedIdentifierForVendor"] = "00000000-1111-2222-3333-444444444444"
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: metadataURL)

        let result = try store.perform(.clone(record.containerID), name: "Copy")
        XCTAssertNotNil(result.notice)
        let cloneID = try XCTUnwrap(result.presentation.activeContainerID)
        let cloneMetadata = root.appendingPathComponent(
            record.id.uuidString + "/Containers/" + cloneID.uuidString + "/"
                + BoxLCContainerMetadata.filename)
        let cloneInfo = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: cloneMetadata), format: nil) as? [String: Any])
        XCTAssertEqual(cloneInfo["isolateAppGroup"] as? Bool, true)
        XCTAssertEqual(cloneInfo["spoofIdentifierForVendor"] as? Bool, true)
        XCTAssertEqual(cloneInfo["spoofedIdentifierForVendor"] as? String,
                       "00000000-1111-2222-3333-444444444444")
        XCTAssertNotEqual(cloneInfo["keychainGroupId"] as? Int, info["keychainGroupId"] as? Int)
    }

    func testDamagedNonActiveContainerDoesNotBlockSynchronize() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, record, _) = try makeStore(root: root, bundleID: "com.example.damaged")
        let dormant = BoxContainerEntry(id: UUID(), name: "Dormant", createdAt: Date(),
                                        keychainGroupId: 9)
        let dormantDir = root.appendingPathComponent(
            record.id.uuidString + "/Containers/" + dormant.id.uuidString)
        // Metadata path occupied by a directory: rewriting it must fail,
        // but only for this dormant container.
        try FileManager.default.createDirectory(
            at: dormantDir.appendingPathComponent(BoxLCContainerMetadata.filename),
            withIntermediateDirectories: true)
        let active = BoxContainerEntry(id: record.containerID, name: "Active",
                                       createdAt: Date(), keychainGroupId: 8)
        let index = BoxContainerIndex(activeID: active.id, entries: [active, dormant])
        XCTAssertNoThrow(try store.synchronizeLCMetadata(index, activeContainerID: active.id))
    }

    func testDeleteReleasesOwnershipAndQuarantinesWhenPurgeCannotRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, record, _) = try makeStore(root: root, bundleID: "com.example.delete")
        _ = try store.presentation()
        let cloned = try store.perform(.clone(record.containerID), name: "Copy")
        let cloneID = try XCTUnwrap(cloned.presentation.activeContainerID)
        let cloneGroup = try XCTUnwrap(
            store.load().entries.first { $0.id == cloneID }?.keychainGroupId)
        _ = try store.perform(.delete(cloneID))
        let registry = try BoxKeychainGroupRegistryStore(root: root).load()
        XCTAssertNotEqual(registry.owners[String(cloneGroup)], cloneID)
        // Either the purge confirmed deletion (group free) or the group
        // is quarantined; it must never silently return to the pool.
        if BoxKeychainGroups.currentTeamIdentifier() == nil {
            XCTAssertTrue(registry.quarantinedGroups.contains(cloneGroup))
        }
    }
}
