import Foundation
import XCTest
@testable import Seal

final class BoxRuntimeTests: XCTestCase {
    @MainActor
    func testPreparedGuestIsBlockedNotRunning() async {
        let runtime = BoxRuntime()
        let appID = UUID()
        let result = BoxBootstrapResult(
            architectures: ["arm64"],
            hostIdentity: BoxHostSigningIdentity(teamIdentifier: "TEAM123456",
                certificateSHA256: String(repeating: "a", count: 64),
                expiresAt: Date.distantFuture, usesDistributionCertificate: false),
            environment: BoxLaunchEnvironment(appID: appID, containerID: UUID(),
                                              root: URL(fileURLWithPath: "/fixture"))
        )
        do {
            try await runtime.attempt(appID: appID) { report in
                report(.initializingContainer)
                XCTAssertEqual(runtime.phase, .preparing(appID, .initializingContainer))
                return result
            }
            XCTFail("A successful preflight must not be reported as a launch")
        } catch {
            XCTAssertEqual(error as? BoxRuntimeError, .engineUnavailable(result.statusMessage))
            XCTAssertEqual(runtime.phase, .blocked(appID, result.statusMessage))
        }
    }

    @MainActor
    func testCancelledAttemptIsNotRunningAndCanRetry() async {
        let runtime = BoxRuntime()
        let appID = UUID()
        do {
            try await runtime.attempt(appID: appID) { _ in throw CancellationError() }
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(runtime.phase, .cancelled(appID))
        } catch { XCTFail("Unexpected error: " + error.localizedDescription) }

        do {
            try await runtime.attempt(appID: appID) { _ in throw BoxBootstrapError.unsafeContainer }
            XCTFail("Expected invalid container")
        } catch {
            XCTAssertEqual(runtime.phase, .failed(appID, BoxBootstrapError.unsafeContainer.localizedDescription))
        }
    }
}
