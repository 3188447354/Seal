import XCTest
@testable import Seal

final class BoxContainerPresentationTests: XCTestCase {
    func testMissingMetadataDoesNotInventContainerOrSize() {
        let item = BoxContainerRowModel(id: UUID(), name: "Default", relativePath: "Box/Containers/Default")
        XCTAssertEqual(item.metadataTitle, "— · —")
        XCTAssertEqual(item.cacheTitle, "—")
        let snapshot = BoxContainerPresentation(containers: [item], activeContainerID: UUID())
        XCTAssertNil(snapshot.current)
        XCTAssertFalse(snapshot.permits(.clearCache(item.id)))
    }

    func testActionsAreScopedToCurrentIdleContainer() {
        let first = BoxContainerRowModel(id: UUID(), name: "Default", relativePath: "Default", isRunning: false)
        let second = BoxContainerRowModel(id: UUID(), name: "Test", relativePath: "Test", isRunning: false)
        let snapshot = BoxContainerPresentation(containers: [first, second], activeContainerID: first.id)
        XCTAssertEqual(snapshot.current, first)
        XCTAssertTrue(snapshot.permits(.select(second.id)))
        XCTAssertTrue(snapshot.permits(.clone(first.id)))
        XCTAssertTrue(snapshot.permits(.delete(first.id)))
        XCTAssertFalse(snapshot.permits(.delete(second.id)))
        XCTAssertFalse(snapshot.permits(.exportBackup(UUID())))
        XCTAssertTrue(snapshot.permits(.createEmpty))
        XCTAssertTrue(snapshot.permits(.importBackup))
    }

    func testLastContainerAndRunningContainerAreProtected() {
        var first = BoxContainerRowModel(id: UUID(), name: "Default", relativePath: "Default", isRunning: false)
        let second = BoxContainerRowModel(id: UUID(), name: "Test", relativePath: "Test", isRunning: false)
        XCTAssertFalse(BoxContainerPresentation(containers: [first], activeContainerID: first.id).permits(.delete(first.id)))
        first.isRunning = true
        let running = BoxContainerPresentation(containers: [first, second], activeContainerID: first.id)
        XCTAssertFalse(running.permits(.clearCache(first.id)))
        XCTAssertFalse(running.permits(.clone(first.id)))
        XCTAssertFalse(running.permits(.select(second.id)))
        first.isRunning = nil
        XCTAssertFalse(BoxContainerPresentation(containers: [first, second], activeContainerID: first.id).permits(.delete(first.id)))
    }
}
