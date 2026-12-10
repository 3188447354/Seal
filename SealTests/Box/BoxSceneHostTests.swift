import Foundation
import XCTest
@testable import Seal

final class BoxSceneHostTests: XCTestCase {
    func testSceneRequiresVerifiedGuestAndMatchingPID() throws {
        let prep = BoxBootstrapResult(
            architectures: ["arm64"],
            hostIdentity: .init(teamIdentifier: "TEAM123456", certificateSHA256: String(repeating: "a", count: 64),
                expiresAt: .distantFuture, usesDistributionCertificate: false),
            environment: .init(appID: UUID(), containerID: UUID(), root: URL(fileURLWithPath: "/fixture"))
        )
        let request = BoxLiveProcessRequest(preparation: prep)
        func reply(started: Bool) -> BoxLiveProcessReply {
            .init(version: 1, requestID: request.requestID, appID: request.appID,
                  containerID: request.containerID, processID: 123, accepted: true, guestStarted: started)
        }
        XCTAssertThrowsError(try BoxSceneSession(request: request, reply: reply(started: false),
                                                 expectedPID: 123, hostPID: 456)) {
            XCTAssertEqual($0 as? BoxSceneError, .guestNotStarted)
        }
        let session = try BoxSceneSession(request: request, reply: reply(started: true), expectedPID: 123, hostPID: 456)
        XCTAssertEqual(session.requestID, request.requestID)
        XCTAssertNoThrow(try session.validateSceneProcess(123))
        XCTAssertThrowsError(try session.validateSceneProcess(456))
        XCTAssertThrowsError(try BoxSceneSession(request: request, reply: reply(started: true),
                                                 expectedPID: 123, hostPID: 123))
    }
}
