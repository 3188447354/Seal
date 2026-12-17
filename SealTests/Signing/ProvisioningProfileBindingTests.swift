import Foundation
import Testing
@testable import Seal

struct ProvisioningProfileBindingTests {
    @Test
    func acceptsExactTeamBundleCertificateAndDeviceBinding() throws {
        let binding = makeBinding()
        let result = try binding.validated(
            expectedTeamID: "TEAM123",
            expectedBundleID: "com.example.app",
            expectedCertificateSerialNumber: "A1B2C3",
            expectedDeviceIdentifier: "UDID-123",
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(result == binding)
    }

    @Test
    func rejectsCertificateMismatchWithoutSilentReplacement() {
        let binding = makeBinding()
        #expect(throws: ImportFailure.self) {
            _ = try binding.validated(
                expectedTeamID: "TEAM123",
                expectedBundleID: "com.example.app",
                expectedCertificateSerialNumber: "DIFFERENT",
                expectedDeviceIdentifier: "UDID-123",
                now: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
    }

    @Test
    func renewalAcceptsSameSecondButRejectsPreviousUncommittedRound() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        let start = issued.addingTimeInterval(0.95)
        try binding.validateFreshness(
            now: start, requestedAfter: ProvisioningProfileBinding.renewalRequestBoundary(start)
        )
        for seconds in [1.0, 60.0, 599.0] {
            let next = issued.addingTimeInterval(seconds)
            #expect(throws: ImportFailure.self) {
                try binding.validateFreshness(
                    now: next, requestedAfter: ProvisioningProfileBinding.renewalRequestBoundary(next)
                )
            }
        }
    }

    @Test
    func portalClockCorrectsSkewThroughFinalBindingValidation() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        let previous = ProvisioningProfileBinding.PreviousProfile(
            uuid: "PREVIOUS", creationDate: issued.addingTimeInterval(-60),
            expirationDate: binding.expirationDate.addingTimeInterval(-60)
        )
        for skew in [-23.0, 0.0, 22.0, 23.0] {
            let start = issued.addingTimeInterval(skew - 0.75)
            let receipt = issued.addingTimeInterval(skew)
            try binding.validateRenewalResponse(
                requestStartedAt: start, portalDate: issued, previous: [previous], now: receipt
            )
            _ = try binding.validated(
                expectedTeamID: "TEAM123", expectedBundleID: "com.example.app",
                expectedCertificateSerialNumber: "A1B2C3", expectedDeviceIdentifier: "UDID-123",
                now: receipt, requestedAfter: ProvisioningProfileBinding.downloadBoundary(start)
            )
            try binding.validateAdvance(over: previous, requiresExpirationExtension: true)
        }
    }

    @Test
    func phoneOneSecondAheadAcceptsNewProfileAcrossSecondBoundary() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        try binding.validateRenewalResponse(
            requestStartedAt: issued.addingTimeInterval(1.1), portalDate: issued.addingTimeInterval(1),
            previous: [], now: issued.addingTimeInterval(2.5)
        )
    }

    @Test
    func networkLatencyDoesNotBackdateTheEntireRenewalWindow() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        for (start, end, stamp) in [(24.1, 24.9, 1.0), (25.25, 29.25, 2.0), (25.0, 55.0, 2.0)] {
            do {
                try binding.validateRenewalResponse(
                    requestStartedAt: issued.addingTimeInterval(start), portalDate: issued.addingTimeInterval(stamp),
                    previous: [], now: issued.addingTimeInterval(end)
                )
                Issue.record("The previous uncommitted profile passed the renewal check")
            } catch let failure as ImportFailure {
                #expect(failure.code == "SEAL-PROFILE-315a")
                #expect(!failure.recovery.contains("证书"))
                #expect(failure.recovery.contains("日期与时间"))
            }
        }
    }

    @Test
    func observedUncommittedProfileCannotBeReusedAcrossAttempts() throws {
        let binding = makeBinding()
        let instant = ContinuousClock.now
        var responses = ProvisioningProfileBinding.RecentResponses()
        try responses.record(binding, at: instant)
        #expect(throws: ImportFailure.self) {
            try responses.record(binding, at: instant.advanced(by: .milliseconds(800)))
        }
        #expect(throws: ImportFailure.self) {
            try responses.record(binding, at: instant.advanced(by: .seconds(599)))
        }
        // Eviction does not remove request-time or installed-profile checks.
        try responses.record(binding, at: instant.advanced(by: .seconds(601)))
        let issued = try #require(binding.creationDate)
        #expect(throws: ImportFailure.self) {
            try binding.validateRenewalResponse(
                requestStartedAt: issued.addingTimeInterval(601), portalDate: issued.addingTimeInterval(601),
                previous: [], now: issued.addingTimeInterval(602)
            )
        }
    }

    @Test
    func onlyExhaustedProfileRejectionsEndBatchPrefetch() throws {
        for code in ["SEAL-PROFILE-315", "SEAL-PROFILE-315a", "SEAL-PROFILE-316"] {
            let first = ImportFailure(title: "Test", reason: "Test", recovery: "Retry", code: code)
            #expect(ProvisioningProfileBinding.canReapply(after: first))
            #expect(!ProvisioningProfileBinding.hasExhaustedRenewalRetry(first))
            let final = ProvisioningProfileBinding.exhaustedRenewalFailure(first)
            #expect(ProvisioningProfileBinding.hasExhaustedRenewalRetry(final))
            #expect(final.diagnosticID == first.diagnosticID)
            #expect(final.action == .retry)
            #expect(final.code == code)
        }
        for code in ["SEAL-PROFILE-313", "SEAL-PROFILE-335", "SEAL-ENTITLEMENT-401", "SEAL-NET-101"] {
            let other = ImportFailure(title: "Test", reason: "Test", recovery: "Retry", code: code)
            #expect(!ProvisioningProfileBinding.canReapply(after: other))
            #expect(!ProvisioningProfileBinding.hasExhaustedRenewalRetry(other))
        }
    }

    @Test
    func serverAheadStillRejectsAnOlderUninstalledProfile() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        #expect(throws: ImportFailure.self) {
            try binding.validateRenewalResponse(
                requestStartedAt: issued.addingTimeInterval(-20), portalDate: issued.addingTimeInterval(4),
                previous: [], now: issued.addingTimeInterval(-19)
            )
        }
    }

    @Test
    func missingOrImplausiblePortalTimeCannotBackdateRenewal() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        let start = issued.addingTimeInterval(22)
        for date in [nil, issued.addingTimeInterval(-601), issued.addingTimeInterval(10)] {
            #expect(throws: ImportFailure.self) {
                try binding.validateRenewalResponse(
                    requestStartedAt: start, portalDate: date, previous: [], now: start.addingTimeInterval(1)
                )
            }
        }
        #expect(throws: ImportFailure.self) {
            try binding.validateRenewalResponse(
                requestStartedAt: start, portalDate: issued, previous: [], now: start.addingTimeInterval(31)
            )
        }
    }

    @Test
    func renewalChecksEveryPreviousTargetEvenWithClockSkew() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        let start = issued.addingTimeInterval(22)
        typealias Previous = ProvisioningProfileBinding.PreviousProfile
        let main = Previous(uuid: "OTHER", creationDate: issued.addingTimeInterval(-1),
                            expirationDate: binding.expirationDate.addingTimeInterval(-1))
        for old in [
            Previous(uuid: "profile-uuid", creationDate: nil, expirationDate: nil),
            Previous(uuid: "OTHER", creationDate: issued, expirationDate: nil),
            Previous(uuid: "OTHER", creationDate: issued.addingTimeInterval(1), expirationDate: nil),
            Previous(uuid: "OTHER", creationDate: nil, expirationDate: binding.expirationDate),
            Previous(uuid: "OTHER", creationDate: nil, expirationDate: binding.expirationDate.addingTimeInterval(1))
        ] {
            do {
                try binding.validateRenewalResponse(
                    requestStartedAt: start, portalDate: issued, previous: [main, old], now: start.addingTimeInterval(1)
                )
                Issue.record("A shared profile did not advance one installed target")
            } catch let failure as ImportFailure {
                #expect(failure.code == "SEAL-PROFILE-315a")
            }
        }
    }

    @Test
    func retryCannotUseFirstAttemptsResponseTime() throws {
        let binding = makeBinding()
        let issued = try #require(binding.creationDate)
        let retryStart = issued.addingTimeInterval(26)
        #expect(throws: ImportFailure.self) {
            try binding.validateRenewalResponse(
                requestStartedAt: retryStart, portalDate: issued.addingTimeInterval(4),
                previous: [], now: retryStart.addingTimeInterval(1)
            )
        }
    }

    @Test
    func rejectsProfileThatPredatesTheCurrentRequest() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let binding = ProvisioningProfileBinding(
            bundleIdentifier: "com.example.app", profileUUID: "OLD", profileName: "Old",
            teamIdentifier: "TEAM123", creationDate: now.addingTimeInterval(-3600),
            expirationDate: now.addingTimeInterval(8 * 24 * 3600),
            certificateSerialNumbers: ["A1B2C3"], deviceIdentifiers: ["UDID-123"], entitlements: [:]
        )
        #expect(throws: ImportFailure.self) {
            _ = try binding.validated(
                expectedTeamID: "TEAM123", expectedBundleID: "com.example.app",
                expectedCertificateSerialNumber: "A1B2C3", expectedDeviceIdentifier: "UDID-123",
                now: now, requestedAfter: now.addingTimeInterval(-60), minimumRemainingLifetime: 7 * 24 * 3600 - 600
            )
        }
    }

    @Test
    func allowsFreshShorterProfileUnlessCallerExplicitlySetsMinimumLifetime() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let binding = ProvisioningProfileBinding(
            bundleIdentifier: "com.example.app", profileUUID: "SHORT", profileName: "Short",
            teamIdentifier: "TEAM123", creationDate: now.addingTimeInterval(-10),
            expirationDate: now.addingTimeInterval(6 * 24 * 3600),
            certificateSerialNumbers: ["A1B2C3"], deviceIdentifiers: ["UDID-123"], entitlements: [:]
        )
        let validated = try binding.validated(
            expectedTeamID: "TEAM123", expectedBundleID: "com.example.app",
            expectedCertificateSerialNumber: "A1B2C3", expectedDeviceIdentifier: "UDID-123",
            now: now, requestedAfter: now.addingTimeInterval(-60)
        )
        #expect(validated.expirationDate == binding.expirationDate)
        #expect(throws: ImportFailure.self) {
            _ = try binding.validated(
                expectedTeamID: "TEAM123", expectedBundleID: "com.example.app",
                expectedCertificateSerialNumber: "A1B2C3", expectedDeviceIdentifier: "UDID-123",
                now: now, requestedAfter: now.addingTimeInterval(-60), minimumRemainingLifetime: 7 * 24 * 3600 - 600
            )
        }
    }

    @Test
    func rejectsUnsupportedEntitlementInsteadOfSilentlyDroppingIt() {
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(
                requestedKeys: ["aps-environment", "com.apple.developer.associated-domains"],
                profileKeys: ["aps-environment"],
                bundleIdentifier: "com.example.app"
            )
        }
    }

    @Test
    func appGroupsMustBeAuthorizedByProfile() {
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(
                requestedKeys: ["com.apple.security.application-groups"],
                profileKeys: [],
                bundleIdentifier: "com.example.app"
            )
        }
    }

    @Test
    func emptyAppGroupsDoNotRequireAnAbsentProfileEntitlement() throws {
        try ProvisioningProfileBinding.validateEntitlements(
            requested: ["com.apple.security.application-groups": .array([])],
            profile: [:],
            bundleIdentifier: "com.example.app"
        )
    }

    @Test
    func nonemptyAppGroupsStillRequireMatchingAuthorization() throws {
        let key = "com.apple.security.application-groups"
        let group: ProvisioningEntitlementValue = .array([.string("group.example.shared")])
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(requested: [key: group], profile: [:], bundleIdentifier: "com.example.app")
        }
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(requested: [key: group], profile: [key: .array([.string("group.example.other")])], bundleIdentifier: "com.example.app")
        }
        try ProvisioningProfileBinding.validateEntitlements(requested: [key: group], profile: [key: group], bundleIdentifier: "com.example.app")
    }

    @Test
    func emptyUnrelatedEntitlementStillRequiresAuthorization() {
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(requested: ["example.other": .array([])], profile: [:], bundleIdentifier: "com.example.app")
        }
    }


    @Test
    func rejectsEntitlementValueMismatch() {
        #expect(throws: ImportFailure.self) {
            try ProvisioningProfileBinding.validateEntitlements(
                requested: ["aps-environment": .string("production")],
                profile: ["aps-environment": .string("development")],
                bundleIdentifier: "com.example.app"
            )
        }
    }

    @Test
    func acceptsProfileWildcardAndArraySubset() throws {
        try ProvisioningProfileBinding.validateEntitlements(
            requested: [
                "com.apple.developer.associated-domains": .array([
                    .string("applinks:example.com")
                ]),
                "custom.identifier": .string("TEAM123.com.example.app")
            ],
            profile: [
                "com.apple.developer.associated-domains": .array([
                    .string("applinks:example.com"),
                    .string("webcredentials:example.com")
                ]),
                "custom.identifier": .string("TEAM123.*")
            ],
            bundleIdentifier: "com.example.app"
        )
    }

    private func makeBinding() -> ProvisioningProfileBinding {
        ProvisioningProfileBinding(
            bundleIdentifier: "com.example.app",
            profileUUID: "PROFILE-UUID",
            profileName: "Profile",
            teamIdentifier: "TEAM123",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            certificateSerialNumbers: ["A1B2C3"],
            deviceIdentifiers: ["UDID-123"],
            entitlements: [
                "application-identifier": .string("TEAM123.com.example.app"),
                "aps-environment": .string("development")
            ]
        )
    }
}
