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

    func testGuestProfileMustAuthorizeBundleCertificateAndDevices() throws {
        let host = try BoxSigning.validate(target(), now: now)
        func profile(_ bundle: String, devices: [String], fingerprint: String = String(repeating: "a", count: 64),
                     team: String = "TEAM123456", expiry: TimeInterval = 3600) -> ProvisioningProfileReader.Details {
            .init(uuid: "fixture", name: nil, creationDate: now.addingTimeInterval(-3600),
                  expirationDate: now.addingTimeInterval(expiry), teamIdentifier: team,
                  applicationIdentifier: team + "." + bundle, bundleIdentifier: bundle,
                  deviceIdentifiers: devices, provisionsAllDevices: false,
                  developerCertificates: [.init(serialNumber: "1234", sha256Fingerprint: fingerprint)], entitlements: [:])
        }
        let installed = profile("com.example.seal", devices: ["A", "B"])
        let guest = "com.example.guest"
        for candidate in [profile(guest, devices: ["A", "B"]), profile("com.example.*", devices: ["A", "B", "C"])] {
            XCTAssertNotNil(BoxSigning.authorizedProfileRank(candidate, hostProfile: installed, host: host, guestBundleID: guest, now: now))
        }
        for candidate in [profile("com.example.seal", devices: ["A", "B"]),
                          profile(guest, devices: ["A"]),
                          profile(guest, devices: ["A", "B"], fingerprint: String(repeating: "b", count: 64)),
                          profile(guest, devices: ["A", "B"], team: "OTHER"),
                          profile(guest, devices: ["A", "B"], expiry: -1)] {
            XCTAssertNil(BoxSigning.authorizedProfileRank(candidate, hostProfile: installed, host: host, guestBundleID: guest, now: now))
        }
    }

    func testExactGuestApplicationIdentifierPreservesProfilePrefix() {
        let guest = "com.example.guest"
        func resolved(_ appID: String?, _ pattern: String?, _ bundle: String = "com.example.guest") -> String? {
            BoxSigning.exactGuestApplicationIdentifier(profileApplicationID: appID,
                profileBundleID: pattern, guestBundleID: bundle)
        }
        XCTAssertEqual(resolved("LEGACYPREFIX." + guest, guest), "LEGACYPREFIX." + guest)
        XCTAssertEqual(resolved("LEGACYPREFIX.com.example.*", "com.example.*"), "LEGACYPREFIX." + guest)
        XCTAssertNil(resolved("OTHER.EXTRA." + guest, guest))
        XCTAssertNil(resolved("." + guest, guest))
        XCTAssertNil(resolved("PREFIX.com.other.*", "com.other.*"))
        XCTAssertNil(resolved("PREFIX.com.*.guest", "com.*.guest"))
        XCTAssertNil(resolved("PREFIX.com.example.*", "com.example.*", "com.example."))
        XCTAssertNil(resolved("PREFIX.com.example.*", "com.example.*", "com.example.*"))
    }

    func testGuestCannotShareHostKeychainAccess() {
        let host: Set<String> = ["TEAM123456.com.example.seal", "TEAM123456.shared"]
        let guest = "TEAM123456.com.example.guest"
        XCTAssertTrue(BoxSigning.hasDisjointKeychainAccess(hostGroups: host,
            guestApplicationID: guest, guestGroups: nil))
        XCTAssertFalse(BoxSigning.hasDisjointKeychainAccess(hostGroups: host,
            guestApplicationID: guest, guestGroups: ["TEAM123456.shared"]))
        XCTAssertFalse(BoxSigning.hasDisjointKeychainAccess(hostGroups: host,
            guestApplicationID: "TEAM123456.com.example.seal", guestGroups: nil))
        XCTAssertFalse(BoxSigning.hasDisjointKeychainAccess(hostGroups: host,
            guestApplicationID: guest, guestGroups: ["TEAM123456.*"]))
        XCTAssertFalse(BoxSigning.hasDisjointKeychainAccess(hostGroups: [],
            guestApplicationID: guest, guestGroups: nil))
        XCTAssertFalse(BoxSigning.hasDisjointKeychainAccess(hostGroups: ["TEAM123456.*"],
            guestApplicationID: guest, guestGroups: nil))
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
