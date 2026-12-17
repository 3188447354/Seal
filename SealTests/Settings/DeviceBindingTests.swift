import Foundation
import Testing
@testable import Seal

struct DeviceBindingTests {
    private let bound = "00008120-1111111111111111"
    private let paired = "00008120-2222222222222222"

    @Test func acceptsOnlyVerifiedPairingOrBinding() {
        for status in [PairingValidationStatus.unverified, .validating, .credentialsRejected, .deviceMismatch, .fileUnreadable] {
            let record = PairingRecord(deviceIdentifier: paired, isRemotePairing: true, validationStatus: status,
                                       validatedDeviceIdentifier: paired)
            #expect(SealDeviceIdentity.resolve(pairing: record, bound: nil) == nil)
            #expect(SealDeviceIdentity.resolve(pairing: record, bound: bound) == bound)
        }
        let record = PairingRecord(deviceIdentifier: nil, isRemotePairing: false, validationStatus: .verified,
                                   validatedDeviceIdentifier: paired)
        #expect(SealDeviceIdentity.resolve(pairing: record, bound: nil) == paired)
        #expect(SealDeviceIdentity.resolve(pairing: record, bound: bound) == paired)
        #expect(SealDeviceIdentity.resolve(pairing: nil, bound: bound) == bound)
        #expect(SealDeviceIdentity.resolve(pairing: nil, bound: nil) == nil)
    }

    @Test func rejectsPlaceholdersAndInvalidIdentifiers() {
        for value in ["—", " ", "test", "00000000-0000000000000000", "00008101-abcdef1234567890?x", UUID().uuidString] {
            #expect(SealDeviceIdentity.udid(value) == nil)
        }
        #expect(SealDeviceIdentity.udid("000081201111111111111111") == bound)
        let legacy = String(repeating: "c", count: 40)
        #expect(SealDeviceIdentity.udid(legacy) == legacy)
    }
}
