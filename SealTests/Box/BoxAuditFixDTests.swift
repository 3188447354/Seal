import Foundation
import XCTest
@testable import Seal

/// Regression tests for the Core/UI/import audit fixes (items 8, 11,
/// 18-24, 47-58, 60-63, 66, 67, 92, 95-98). Multitask-manager concurrency
/// and on-device guest behaviour remain device-verification items.
final class BoxAuditFixDTests: XCTestCase {

    func testBundleIdentifierValidationRejectsPathEscape() {
        XCTAssertTrue(BoxBundleIdentifier.isValid("com.example.guest"))
        XCTAssertTrue(BoxBundleIdentifier.isValid("org.mewx.wenku8Flutter"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("../../x"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("com.example/../x"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("com..example"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("-com.example"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("com.example-"))
        XCTAssertFalse(BoxBundleIdentifier.isValid("com example.app"))
        XCTAssertFalse(BoxBundleIdentifier.isValid(""))
    }

    func testBoxLaunchURLParsing() {
        let appID = UUID()
        let containerID = UUID()
        let open = Data("https://example.com/a?b=c".utf8).base64EncodedString()
        let url = URL(string: "seal://box-launch?app-id=\(appID.uuidString)"
                      + "&container-id=\(containerID.uuidString)&open-url=\(open)")!
        let parsed = BoxLaunchURLRequest.parse(url)
        XCTAssertEqual(parsed?.appID, appID)
        XCTAssertEqual(parsed?.containerID, containerID)
        XCTAssertEqual(parsed?.openURL, "https://example.com/a?b=c")

        let ui = BoxLaunchURLRequest.parse(URL(string: "seal://box-launch?app-id=ui")!)
        XCTAssertNotNil(ui)
        XCTAssertNil(ui?.appID)

        XCTAssertNil(BoxLaunchURLRequest.parse(
            URL(string: "seal://box-launch?app-id=not-a-uuid")!))
        XCTAssertNil(BoxLaunchURLRequest.parse(
            URL(string: "seal://box-launch?app-id=\(appID.uuidString)&container-id=nope")!))
        XCTAssertNil(BoxLaunchURLRequest.parse(URL(string: "seal://renew")!))
        XCTAssertTrue(BoxLaunchURLRequest.isBoxLaunchURL(url))
        XCTAssertFalse(BoxLaunchURLRequest.isBoxLaunchURL(URL(string: "seal://renew")!))
    }

    @MainActor
    func testRuntimeLaunchFailureIsThrownNotReportedRunning() async {
        let runtime = BoxRuntime()
        let appID = UUID()
        do {
            try await runtime.attempt(appID: appID, prepare: {
                BoxLaunchTicket(appID: appID, containerID: UUID())
            }, launch: { _ in
                // Simulates multitask failure followed by a refused
                // classic relaunch: must surface, never report running.
                .failed
            })
            XCTFail("Expected launchRequestFailed")
        } catch {
            XCTAssertEqual(error as? BoxRuntimeError, .launchRequestFailed)
            if case .failed = runtime.phase {} else {
                XCTFail("Phase must be failed, got \(runtime.phase)")
            }
        }
    }

    @MainActor
    func testRuntimeLaunchCancellationDuringLaunch() async {
        let runtime = BoxRuntime()
        let appID = UUID()
        do {
            try await runtime.attempt(appID: appID, prepare: {
                BoxLaunchTicket(appID: appID, containerID: UUID())
            }, launch: { _ in throw CancellationError() })
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(runtime.phase, .cancelled(appID))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDamagedEntryIsIsolatedAndDeletable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        func makeApp(damaged: Bool) throws -> BoxImportedApp {
            let record = BoxImportedApp(
                id: UUID(), name: "Fixture", version: "1",
                bundleIdentifier: "com.example.fixture", size: 4, iconData: nil,
                sha256: String(repeating: "a", count: 64), createdAt: Date(),
                containerID: UUID(), warnings: [])
            let app = root.appendingPathComponent(record.id.uuidString)
            let container = app.appendingPathComponent("Containers")
                .appendingPathComponent(record.containerID.uuidString)
            try FileManager.default.createDirectory(
                at: container, withIntermediateDirectories: true)
            try Data([1, 2, 3, 4]).write(to: app.appendingPathComponent("Original.ipa"))
            if damaged {
                try Data("not json".utf8).write(
                    to: app.appendingPathComponent("Record.json"))
            } else {
                try JSONEncoder().encode(record).write(
                    to: app.appendingPathComponent("Record.json"))
            }
            return record
        }

        let healthy = try makeApp(damaged: false)
        let damaged = try makeApp(damaged: true)
        let library = BoxImportLibrary(root: root)
        let listing = try await library.listing()
        XCTAssertEqual(listing.apps.map(\.id), [healthy.id])
        XCTAssertEqual(listing.damagedAppIDs, [damaged.id])

        // The damaged entry can be deleted; the healthy one is untouched.
        try await library.deleteApp(damaged.id, runningContainerIDs: [])
        let after = try await library.listing()
        XCTAssertEqual(after.apps.map(\.id), [healthy.id])
        XCTAssertTrue(after.damagedAppIDs.isEmpty)
    }

    func testBootstrapRejectsSymlinkedLibraryButAllowsHostTmpLink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let appID = UUID()
        let containerID = UUID()
        let container = root.appendingPathComponent(appID.uuidString)
            .appendingPathComponent("Containers")
            .appendingPathComponent(containerID.uuidString)
        try FileManager.default.createDirectory(
            at: container, withIntermediateDirectories: true)

        // Runtime tmp link to the host temporary directory is legitimate.
        try FileManager.default.createSymbolicLink(
            at: container.appendingPathComponent("tmp"),
            withDestinationURL: FileManager.default.temporaryDirectory)
        _ = try BoxLaunchEnvironment.initialize(
            appID: appID, containerID: containerID, libraryRoot: root)

        // A guest-planted Library link is not.
        let outside = root.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(
            at: outside, withIntermediateDirectories: false)
        try FileManager.default.removeItem(
            at: container.appendingPathComponent("Library"))
        try FileManager.default.createSymbolicLink(
            at: container.appendingPathComponent("Library"),
            withDestinationURL: outside)
        XCTAssertThrowsError(try BoxLaunchEnvironment.initialize(
            appID: appID, containerID: containerID, libraryRoot: root))
    }

    func testBoxLogRedaction() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let line = BoxLog.redacted(
            "failed at \(home)/Library/Application Support/Seal/BoxV2/box.log "
            + "for user@example.com")
        XCTAssertFalse(line.contains(home))
        XCTAssertFalse(line.contains("user@example.com"))
        XCTAssertTrue(line.contains("box.log"))
    }

    func testContainerPermitsBlockedWhileRunning() {
        let runningID = UUID()
        let otherID = UUID()
        let presentation = BoxContainerPresentation(containers: [
            .init(id: runningID, name: "默认容器", relativePath: "a", isRunning: true),
            .init(id: otherID, name: "测试容器", relativePath: "b", isRunning: false)
        ], activeContainerID: runningID)
        XCTAssertFalse(presentation.permits(.delete(runningID)))
        XCTAssertFalse(presentation.permits(.select(otherID)))
        XCTAssertFalse(presentation.permits(.clearCache(runningID)))
        XCTAssertFalse(presentation.permits(.createEmpty))
        XCTAssertFalse(presentation.permits(.clone(runningID)))
        XCTAssertFalse(presentation.permits(.exportBackup(runningID)))
    }
}
