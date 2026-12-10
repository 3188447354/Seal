import Foundation
import XCTest
@testable import Seal

final class BoxLiveProcessTests: XCTestCase {
    func testReplyMustMatchRequestAndAuthenticatedIndependentPID() throws {
        let appID = UUID()
        let containerID = UUID()
        let preparation = BoxBootstrapResult(
            architectures: ["arm64"],
            hostIdentity: .init(teamIdentifier: "TEAM123456", certificateSHA256: String(repeating: "a", count: 64),
                expiresAt: .distantFuture, usesDistributionCertificate: false),
            environment: .init(appID: appID, containerID: containerID, root: URL(fileURLWithPath: "/private/fixture"))
        )
        let request = BoxLiveProcessRequest(preparation: preparation)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(BoxLiveProcessRequest.self, from: data), request)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("/private/fixture"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("TEAM123456"))

        let reply = BoxLiveProcessReply(version: 1, requestID: request.requestID, appID: appID,
            containerID: containerID, processID: 123, accepted: true, guestStarted: false)
        XCTAssertNoThrow(try BoxLiveProcess.validate(reply, for: request, expectedPID: 123, hostPID: 456))
        XCTAssertThrowsError(try BoxLiveProcess.validate(reply, for: request, expectedPID: 123, hostPID: 123))
        XCTAssertThrowsError(try BoxLiveProcess.validate(reply, for: request, expectedPID: 124, hostPID: 456))
        let stale = BoxLiveProcessReply(version: 1, requestID: UUID(), appID: appID,
            containerID: containerID, processID: 123, accepted: true, guestStarted: false)
        XCTAssertThrowsError(try BoxLiveProcess.validate(stale, for: request, expectedPID: 123, hostPID: 456))
    }
}
