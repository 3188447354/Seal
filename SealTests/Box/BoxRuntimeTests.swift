import Foundation
import XCTest
@testable import Seal

final class BoxRuntimeTests: XCTestCase {
    @MainActor
    func testPreparedGuestLaunchAcceptedIsRunning() async throws {
        let runtime = BoxRuntime()
        let appID = UUID()
        let ticket = BoxLaunchTicket(appID: appID, containerID: UUID())
        try await runtime.attempt(appID: appID, prepare: {
            XCTAssertEqual(runtime.phase, .preparing(appID, .preparingGuest))
            return ticket
        }, launch: { launched in
            XCTAssertEqual(launched, ticket)
            XCTAssertEqual(runtime.phase, .preparing(appID, .launchingGuest))
            return .running
        })
        XCTAssertEqual(runtime.phase, .running(appID))
    }

    @MainActor
    func testLaunchRefusedFailsWithLaunchRequestFailed() async {
        let runtime = BoxRuntime()
        let appID = UUID()
        do {
            try await runtime.attempt(appID: appID, prepare: {
                BoxLaunchTicket(appID: appID, containerID: UUID())
            }, launch: { _ in .failed })
            XCTFail("A refused launch request must not be reported as running")
        } catch {
            XCTAssertEqual(error as? BoxRuntimeError, .launchRequestFailed)
            XCTAssertEqual((error as? BoxRuntimeError)?.code, "SEAL-BOX-503")
            XCTAssertEqual(runtime.phase,
                           .failed(appID, BoxRuntimeError.launchRequestFailed.localizedDescription))
        }
    }

    @MainActor
    func testCancelledAttemptIsNotRunningAndCanRetry() async throws {
        let runtime = BoxRuntime()
        let appID = UUID()
        do {
            try await runtime.attempt(appID: appID, prepare: { throw CancellationError() },
                                      launch: { _ in .running })
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(runtime.phase, .cancelled(appID))
        } catch { XCTFail("Unexpected error: " + error.localizedDescription) }

        try await runtime.attempt(appID: appID, prepare: {
            BoxLaunchTicket(appID: appID, containerID: UUID())
        }, launch: { _ in .running })
        XCTAssertEqual(runtime.phase, .running(appID))
    }
}
