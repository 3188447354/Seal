import Foundation
import XCTest
@testable import Seal

final class BoxSigningTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func target(profile: String = "TEAM123456.com.example.seal",
                        signed: String = "TEAM123456.com.example.seal",
                        status: IdentityReadStatus = .complete,
                        profileOffset: TimeInterval = 3600,
                        certOffset: TimeInterval = 7200,
                        distribution: Bool = false) -> SignedTargetIdentity {
        SignedTargetIdentity(kind: .mainApp, bundleIdentifier: "com.example.seal",
                             teamIdentifier: "TEAM123456", applicationIdentifier: profile,
                             profileUUID: "fixture", profileExpirationDate: now.addingTimeInterval(profileOffset),
                             signerSerialNumber: "1234", signerCertificateSHA256: String(repeating: "a", count: 64),
                             status: status, signedAccessIdentity: .init(applicationIdentifier: signed, keychainAccessGroups: nil),
                             signerUsesDistributionCertificate: distribution,
                             signerCertificateExpirationDate: now.addingTimeInterval(certOffset))
    }

    func testDevelopmentAndDistributionUseSameIdentityPolicy() throws {
        for distribution in [false, true] {
            let result = try BoxSigning.validate(target(distribution: distribution), now: now)
            XCTAssertEqual(result.usesDistributionCertificate, distribution)
            XCTAssertEqual(result.expiresAt, now.addingTimeInterval(3600))
            XCTAssertEqual(result.certificateSerialNumber, "1234")
            XCTAssertNil(result.matchingLocalCertificate)
            XCTAssertEqual(result.protectedKeychainGroups, ["TEAM123456.com.example.seal"])
        }
    }

    func testInvalidCertificateMaterialNeverMatchesHost() throws {
        let host = try BoxSigning.validate(target(), now: now)
        XCTAssertFalse(BoxSigning.matchesCertificate(Data(), host: host, now: now))
        XCTAssertFalse(BoxSigning.matchesCertificate(Data([0x30, 0x00]), host: host, now: now))
    }

    func testExpiredOrIncompleteHostRejected() {
        XCTAssertThrowsError(try BoxSigning.validate(target(profileOffset: -1), now: now)) {
            XCTAssertEqual($0 as? BoxSigningError, .hostProfileExpired)
        }
        XCTAssertThrowsError(try BoxSigning.validate(target(certOffset: -1), now: now)) {
            XCTAssertEqual($0 as? BoxSigningError, .hostCertificateExpired)
        }
        XCTAssertThrowsError(try BoxSigning.validate(target(status: .signerIdentified), now: now))
    }

    func testActualSignedApplicationIdentifierMustMatch() throws {
        XCTAssertNoThrow(try BoxSigning.validate(target(profile: "TEAM123456.com.example.*"), now: now))
        XCTAssertThrowsError(try BoxSigning.validate(target(signed: "OTHER12345.com.example.seal"), now: now))
        XCTAssertThrowsError(try BoxSigning.validate(target(profile: "TEAM123456.*.seal"), now: now))
        XCTAssertThrowsError(try BoxSigning.validate(target(signed: "TEAM123456.com.example.other"), now: now))
    }
}
