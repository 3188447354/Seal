import Foundation
import Testing
@testable import Seal

struct FailureClassifierTests {
    @Test
    func appleTimeoutKeepsOneActionAcrossSigningFlows() {
        for operation in [FailureOperation.sign, .renew, .batchRenew] {
            let failure = FailureClassifier.classify(
                URLError(.timedOut),
                operation: operation,
                origin: .applePortal
            )

            #expect(failure.condition == .appleRequestTransportUnavailable)
            #expect(failure.action == .retry)
            #expect(failure.retryDisposition == .manual)
            #expect(failure.code == "SEAL-NET-102")
            #expect(failure.operation == operation)
            #expect(failure.origin == .applePortal)
        }
    }

    @Test
    func deviceConnectionFailureKeepsTheDeviceRouteAcrossRenewalFlows() {
        let disconnected = NSError(domain: DeviceChannelTransientPolicy.minimuxerErrorDomain, code: 1)
        for operation in [FailureOperation.sign, .renew, .batchRenew] {
            let failure = FailureClassifier.classify(disconnected, operation: operation, origin: .signing)
            #expect(failure.code == "SEAL-SIGN-504")
            #expect(failure.condition == .tunnelUnavailable)
            #expect(failure.origin == .deviceChannel)
            #expect(failure.operation == operation)
            #expect(failure.route == SealVPNRoutePolicy.tunnelUnavailableRoute)
        }
    }

    @Test
    func unrelatedErrorStillUsesUnknownRenewalFailure() {
        let unknown = NSError(domain: "SealTests.UnknownFailure", code: 1)
        let failure = FailureClassifier.classify(unknown, operation: .batchRenew, origin: .signing)
        #expect(failure.code == "SEAL-RENEW-500")
        #expect(failure.condition == .unexpected)
        #expect(failure.route == nil)
    }

    @Test
    func existingFailureKeepsItsConfirmedSemantics() {
        let source = ImportFailure.profileOnlyAppIDMissing(operation: .renew)
        let classified = FailureClassifier.classify(
            source,
            operation: .batchRenew,
            origin: .applePortal
        )

        #expect(classified == source)
        #expect(classified.action == .fullResign)
        #expect(classified.operation == .renew)
    }
}
