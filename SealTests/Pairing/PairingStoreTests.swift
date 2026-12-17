import Foundation
import Darwin
import Network
import Testing
@testable import Seal

struct PairingStoreTests {
    @Test
    func passiveDeviceAccessRequiresWiFiAndTheSameRoute() {
        let allowed = DeviceNetworkPathPolicy.permitsPassiveCheck
        #expect(!allowed(false, "loopback", "loopback"))
        #expect(!allowed(false, "offline", "wifi"))
        #expect(!allowed(true, "wifi", "changed"))
        #expect(allowed(true, "wifi", "wifi"))
    }

    @Test
    func networkAvailabilityUsesEitherUsablePathAndWaitsForBothNegatives() {
        let supports = DeviceNetworkPathPolicy.supportsInterface
        #expect(supports(.satisfied, true, false))
        #expect(supports(.satisfied, false, true))
        #expect(!supports(.satisfied, false, false))
        #expect(!supports(.unsatisfied, true, true))

        let availability = DeviceNetworkPathPolicy.availability
        #expect(availability(true, false) == true)
        #expect(availability(false, true) == true)
        #expect(availability(false, nil) == nil)
        #expect(availability(nil, false) == nil)
        #expect(availability(false, false) == false)
    }

    @Test
    func serviceAddressParserKeepsAllFamiliesAndTheirOwnPort() {
        var first = sockaddr_in()
        first.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        first.sin_family = sa_family_t(AF_INET)
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &first.sin_addr) }
        var second = sockaddr_in6()
        second.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        second.sin6_family = sa_family_t(AF_INET6)
        _ = "::1".withCString { inet_pton(AF_INET6, $0, &second.sin6_addr) }
        let data = [withUnsafeBytes(of: first) { Data($0) }, withUnsafeBytes(of: second) { Data($0) }]
        let endpoints = RemotePairingPortDiscovery.endpoints(from: data + [data[0]],
            servicePort: 50123, interfaceIndex: nil, requireLoopback: true)
        #expect(endpoints == [.init(host: "127.0.0.1", port: 50123), .init(host: "::1", port: 50123)])
        #expect(RemotePairingPortDiscovery.endpoints(from: [Data([16, 2])], servicePort: 50123,
            interfaceIndex: nil, requireLoopback: false).isEmpty)
    }

    @Test
    func localFallbackRequiresReachabilityAndKeepsAdvertisedEndpointsFirst() {
        let discovered = RemotePairingServiceEndpoint(host: "127.0.0.1", port: 50123)
        let remote = RemotePairingServiceEndpoint(host: "192.168.1.99", port: 49152)
        let fallback = RemotePairingServiceEndpoint(host: "127.0.0.1", port: 49152)
        #expect(RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: [], knownPort: 49152, loopbackIsReachable: false).isEmpty)
        #expect(RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: [remote, discovered, discovered], knownPort: 49152, loopbackIsReachable: true) == [discovered, fallback])
        #expect(RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: [fallback], knownPort: 49152, loopbackIsReachable: true) == [fallback])
        #expect(RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: [], knownPort: 0, loopbackIsReachable: true).isEmpty)
    }

    @Test
    func ipv6LoopbackIsPreservedButRemoteIPv6IsNotLocalFallback() {
        let ipv6 = RemotePairingServiceEndpoint(host: "::1", port: 49152)
        let remote = RemotePairingServiceEndpoint(host: "fe80::1234%en0", port: 49152)
        #expect(RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: [remote], knownPort: 49152, loopbackIsReachable: false,
            ipv6LoopbackIsReachable: true) == [ipv6])
        #expect(ipv6.diagnosticAddress == "[::1]:49152")
        #expect(RemotePairingServiceEndpoint.isLoopbackHost("::1%lo0"))
        #expect(!RemotePairingServiceEndpoint.isLoopbackHost("127.999.0.1"))
    }

    @Test
    func firstPairingVerificationRequiresWiFiAndExistingLoopback() {
        for wifi in [false, true] {
            for loopback in [false, true] {
                #expect(PairingValidationStartPolicy.shouldStartAutomatically(
                    wifiAvailable: wifi, loopbackAvailable: loopback
                ) == (wifi && loopback))
            }
        }
    }

    @Test
    func wifiPairingRetryAdvancesPastTheLastProbedEndpoint() {
        let first = RemotePairingServiceEndpoint(host: "192.168.1.20", port: 49152)
        let nextPort = RemotePairingServiceEndpoint(host: "192.168.1.20", port: 49153)
        let other = RemotePairingServiceEndpoint(host: "192.168.1.21", port: 49152)
        let endpoints = [first, nextPort, other]

        #expect(RemotePairingServiceEndpoint.orderedForRetry(endpoints, after: nil) == endpoints)
        #expect(RemotePairingServiceEndpoint.orderedForRetry(endpoints, after: first) == [nextPort, other, first])
        #expect(RemotePairingServiceEndpoint.orderedForRetry(endpoints, after: other) == endpoints)
        #expect(RemotePairingServiceEndpoint.orderedForRetry([first], after: other) == [first])
        #expect(RemotePairingServiceEndpoint.orderedForRetry([first, nextPort], after: other) == [first, nextPort])
    }

    @Test @MainActor
    func pendingCredentialsDoNotReserveDeviceServicesForInventory() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-123"), format: .binary, options: 0
        ).write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))
        _ = try await store.importFile(at: source)
        let coordinator = OperationCoordinator()
        let scanner = DeviceInstalledAppScanner(operationCoordinator: coordinator, pairingStore: store)
        #expect(await scanner.scanProfileSummaries() == nil)
        #expect(await scanner.scanUserApplications() == nil)
        #expect(!coordinator.hasActiveDeviceWork)
        let lease = try #require(coordinator.begin(.resettingPairing))
        defer { coordinator.end(lease) }
        #expect(await scanner.scanProfileSummaries() == nil)
        #expect(try await store.current()?.validationStatus == .unverified)
    }

    @Test
    func importsValidatesProtectsAndRemovesStandardPairingFile() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-123"),
            format: .binary,
            options: 0
        )
        try data.write(to: source)
        let store = PairingStore(
            fileURL: destination,
            fileProtector: MarkerFileProtector()
        )

        let imported = try await store.importFile(at: source)
        #expect(imported.deviceIdentifier == "device-123")
        #expect(imported.isRemotePairing == false)
        #expect(imported.validationStatus == .unverified)

        let validated = try await store.markValidated(deviceIdentifier: "device-123")
        #expect(validated.isVerifiedForCurrentDevice)
        #expect(validated.validatedDeviceIdentifier == "device-123")
        #expect(try await store.current() == validated)
        #expect(try await store.contents().contains("device-123"))
        #expect(FileManager.default.fileExists(
            atPath: destination.appendingPathExtension("protected").path
        ))

        try await store.remove()
        #expect(try await store.current() == nil)
    }

    @Test
    func exportsOnlyTheCanonicalValidatedPairingFile() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        let expected = standardPairingDictionary(udid: "device-123")
        try PropertyListSerialization.data(
            fromPropertyList: expected,
            format: .binary,
            options: 0
        ).write(to: source)
        let store = PairingStore(fileURL: destination)

        _ = try await store.importFile(at: source)
        let exported = try await store.exportData()
        let exportedDictionary = try #require(
            PropertyListSerialization.propertyList(from: exported, options: [], format: nil) as? [String: Any]
        )

        #expect(PairingStore.isCompleteLockdownPairing(exportedDictionary))
        #expect(exportedDictionary["UDID"] as? String == "device-123")
    }

    @Test
    func refusesToExportWhenNoPairingFileIsStored() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        await #expect(throws: ImportFailure.self) {
            try await store.exportData()
        }
    }

    @Test
    func verifiedPairingSurvivesTransientRuntimeStatusChanges() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-123"),
            format: .xml,
            options: 0
        ).write(to: source)

        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: source)
        let validated = try await store.markValidated(deviceIdentifier: "device-123")

        let validating = try await store.markValidating()
        #expect(validating == validated)

        let pending = try await store.markPendingValidation()
        #expect(pending == validated)
        #expect(try await store.current() == validated)

        let contents = try await store.contents()
        try await store.recordExplicitRejection(for: "old pairing contents")
        #expect(try await store.current() == validated)
        try await store.recordExplicitRejection(for: contents)
        let rejected = try await store.markPendingValidation()
        #expect(rejected.validationStatus == .credentialsRejected)
        #expect(rejected.isPaired == false)
        #expect(rejected.effectiveDeviceIdentifier == "device-123")
        try await store.restoreVerificationIfRejected(for: contents, deviceIdentifier: "device-123")
        #expect(try await store.current()?.isPaired == true)
    }

    @Test
    func validatingRejectedReplacementClosesTheOldPairingBackup() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))
        for device in ["device-A", "device-B"] {
            try PropertyListSerialization.data(
                fromPropertyList: standardPairingDictionary(udid: device), format: .xml, options: 0
            ).write(to: source)
            _ = try await store.importFile(at: source)
            if device == "device-A" { _ = try await store.markValidated(deviceIdentifier: device) }
        }
        let credentials = try await store.contents()
        try await store.recordExplicitRejection(for: credentials)
        #expect(try await store.current()?.validationStatus == .credentialsRejected)
        try await store.restoreVerificationIfRejected(for: credentials, deviceIdentifier: "device-B")
        #expect(try await store.restoreBackupIfPresent() == nil)
        #expect(try await store.current()?.effectiveDeviceIdentifier == "device-B")
    }

    @Test
    func verifiedPairingRejectsDifferentRuntimeDeviceWithoutLosingBinding() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-A"),
            format: .xml,
            options: 0
        ).write(to: source)

        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: source)
        _ = try await store.markValidated(deviceIdentifier: "device-A")

        await #expect(throws: ImportFailure.self) {
            try await store.markValidated(deviceIdentifier: "device-B")
        }

        let current = try await store.current()
        #expect(current?.validationStatus == .verified)
        #expect(current?.effectiveDeviceIdentifier == "device-A")
    }

    @Test
    func reimportOfIdenticalCredentialsKeepsVerification() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored.plist")
        let record = standardPairingDictionary(udid: "device-A")
        try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0).write(to: source)
        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: source)
        let verified = try await store.markValidated(deviceIdentifier: "device-A")

        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0).write(to: source)
        #expect(try await store.importFile(at: source) == verified)
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathExtension("backup").path))

        let credentials = try await store.contents()
        try await store.recordExplicitRejection(for: credentials)
        #expect(try await store.importFile(at: source).validationStatus == .unverified)
    }

    @Test
    func reimportResetsPreviouslyVerifiedPairingMetadata() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let sourceA = root.appending(path: "Source-A.plist")
        let sourceB = root.appending(path: "Source-B.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")

        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-A"),
            format: .xml,
            options: 0
        ).write(to: sourceA)
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-B"),
            format: .xml,
            options: 0
        ).write(to: sourceB)

        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: sourceA)
        _ = try await store.markValidated(deviceIdentifier: "device-A")
        #expect(try await store.current()?.validationStatus == .verified)

        let replacement = try await store.importFile(at: sourceB)
        #expect(replacement.deviceIdentifier == "device-B")
        #expect(replacement.validationStatus == .unverified)
        #expect(replacement.validatedDeviceIdentifier == nil)
        #expect(replacement.validatedAt == nil)

        let current = try await store.current()
        #expect(current?.deviceIdentifier == "device-B")
        #expect(current?.validationStatus == .unverified)
        #expect(current?.validatedDeviceIdentifier == nil)
        #expect(current?.validatedAt == nil)
    }

    @Test
    func rejectsIncompleteRemotePairingWithoutReplacingSavedCredentials() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Remote.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["private_key": Data([1, 2, 3])],
            format: .xml,
            options: 0
        )
        try data.write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        let oldSource = root.appending(path: "Existing.plist")
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-A"), format: .xml, options: 0
        ).write(to: oldSource)
        _ = try await store.importFile(at: oldSource)
        let previous = try await store.markValidated(deviceIdentifier: "device-A")

        await #expect(throws: ImportFailure.self) {
            try await store.importFile(at: source)
        }
        #expect(try await store.current() == previous)
    }

    @Test
    func rejectsIncompleteLockdownPairingBeforeRuntimeValidation() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "UDIDOnly.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["UDID": "device-123", "HostID": "host"],
            format: .xml,
            options: 0
        )
        try data.write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        await #expect(throws: ImportFailure.self) {
            try await store.importFile(at: source)
        }
    }

    @Test
    func importsBinaryLockdownRecordNamedAfterItsDevice() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let udid = "00008110-001E0C290CC1401E"
        let source = root.appending(path: udid + ".plist")
        var pairing = standardPairingDictionary(udid: udid)
        pairing.removeValue(forKey: "UDID")
        try PropertyListSerialization.data(fromPropertyList: pairing, format: .binary, options: 0).write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Stored.plist"))

        let imported = try await store.importFile(at: source)
        #expect(imported.deviceIdentifier == udid)
        #expect(!imported.isRemotePairing)
        #expect(imported.validationStatus == .unverified)
        await #expect(throws: ImportFailure.self) {
            try await store.markValidated(deviceIdentifier: "00008110-001E0C290CC1401F")
        }
    }

    @Test
    func unwrapsUSBMuxPairRecordAndRejectsConflictingDeviceIDs() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let udid = String(repeating: "a", count: 40)
        let otherUDID = String(repeating: "b", count: 40)
        let source = root.appending(path: "Lockdown.plist")
        var pairing = standardPairingDictionary(udid: otherUDID)
        pairing.removeValue(forKey: "UDID")
        let store = PairingStore(fileURL: root.appending(path: "Stored.plist"))
        func writePairRecord(_ pairing: [String: Any]) throws {
            let contents = try PropertyListSerialization.data(fromPropertyList: pairing, format: .binary, options: 0)
            try PropertyListSerialization.data(
                fromPropertyList: ["PairRecordID": udid, "PairRecordData": contents], format: .xml, options: 0
            ).write(to: source)
        }

        try writePairRecord(pairing)
        #expect(try await store.importFile(at: source).deviceIdentifier == udid)

        pairing["UDID"] = otherUDID
        try writePairRecord(pairing)
        await #expect(throws: ImportFailure.self) { try await store.importFile(at: source) }
        #expect(try await store.current()?.deviceIdentifier == udid)
    }

    @Test
    func lockdownSchemaRequiresAllPairVerifyMaterials() {
        let complete = standardPairingDictionary(udid: "device-123")
        #expect(PairingStore.isCompleteLockdownPairing(complete))

        for key in [
            "UDID", "HostID", "SystemBUID", "HostCertificate", "HostPrivateKey",
            "RootCertificate", "RootPrivateKey"
        ] {
            var incomplete = complete
            incomplete.removeValue(forKey: key)
            // ⚠️ 第二参数必须是 `Comment?`：**字符串字面量（含插值）可以，`String` 变量不行** ✗
            // （2026-09-21 CI 实报 `cannot convert value of type 'String' to expected argument type 'Comment?'`）。
            #expect(
                PairingStore.isCompleteLockdownPairing(incomplete) == false,
                "缺少 \(key) 时不应判定为完整的 Lockdown 配对文件"
            )
        }
    }

    @Test
    func rejectsPairingFileForAnotherConnectedDevice() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Pairing.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-A"),
            format: .xml,
            options: 0
        )
        try data.write(to: source)
        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: source)

        await #expect(throws: ImportFailure.self) {
            try await store.markValidated(deviceIdentifier: "device-B")
        }
        let current = try await store.current()
        #expect(current?.validationStatus == .deviceMismatch)
        #expect(current?.validatedDeviceIdentifier == nil)
        #expect(current?.effectiveDeviceIdentifier == "device-A")
        #expect(try await store.markPendingValidation().validationStatus == .deviceMismatch)
    }

    @Test
    func rejectsPairingFileWithoutUDIDOrPrivateKey() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Invalid.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["HostID": "host"],
            format: .xml,
            options: 0
        )
        try data.write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        await #expect(throws: ImportFailure.self) {
            try await store.importFile(at: source)
        }
    }

    @Test
    func rejectsOversizedPairingFile() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Oversized.plist")
        try Data(repeating: 0, count: 5 * 1_024 * 1_024 + 1).write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        await #expect(throws: ImportFailure.self) {
            try await store.importFile(at: source)
        }
    }

    @Test
    func normalizesNestedBase64RemotePairingIntoCanonicalKeys() throws {
        let publicKey = Data((0..<32).map(UInt8.init))
        let privateKey = Data(repeating: 0xAB, count: 32)
        // 模拟 SideStore/Feather 一类来源：驼峰键名、嵌套、base64 字符串。
        let raw: [String: Any] = [
            "wrapping": [
                "publicKey": publicKey.base64EncodedString(),
                "privateKey": privateKey.base64EncodedString()
            ],
            "Identifier": "host-uuid-xyz"
        ]

        let normalized = try #require(
            PairingStore.normalizedRemotePairingDictionary(raw)
        )
        #expect(Set(normalized.keys) == ["public_key", "private_key", "identifier"])
        #expect(normalized["public_key"] as? Data == publicKey)
        #expect(normalized["private_key"] as? Data == privateKey)
        #expect(normalized["identifier"] as? String == "host-uuid-xyz")
    }

    @Test
    func coercesHexKeysAndRejectsMalformedOrIncompleteRemotePairing() {
        let privateKey = Data(repeating: 0xCD, count: 32)
        let hex = privateKey.map { String(format: "%02x", $0) }.joined()
        #expect(PairingStore.coerceKeyData(hex) == privateKey)
        // 20 字节的 base64 不满足 32 字节契约，应判为无效。
        let shortBase64 = Data(repeating: 1, count: 20).base64EncodedString()
        #expect(PairingStore.coerceKeyData(shortBase64) == nil)
        // 缺 identifier 不构成完整远程配对。
        let incomplete: [String: Any] = [
            "public_key": Data(repeating: 2, count: 32),
            "private_key": Data(repeating: 3, count: 32)
        ]
        #expect(PairingStore.normalizedRemotePairingDictionary(incomplete) == nil)
    }

    @Test
    func importedJsonRemotePairingIsStoredAsCanonicalTopLevelData() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Remote.json")
        let publicKey = Data((10..<42).map(UInt8.init))
        let privateKey = Data(repeating: 0x7F, count: 32)
        let json = try JSONSerialization.data(withJSONObject: [
            "public_key": publicKey.base64EncodedString(),
            "private_key": privateKey.base64EncodedString(),
            "identifier": "json-host-id"
        ])
        try json.write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Pairing.plist"))

        let imported = try await store.importFile(at: source)
        #expect(imported.isRemotePairing == true)

        let storedText = try await store.contents()
        let plist = try PropertyListSerialization.propertyList(
            from: Data(storedText.utf8),
            options: [],
            format: nil
        ) as? [String: Any]
        #expect(plist?["public_key"] as? Data == publicKey)
        #expect((plist?["private_key"] as? Data)?.count == 32)
        #expect(plist?["identifier"] as? String == "json-host-id")

        let exported = try await store.exportData()
        let exportedPlist = try #require(
            PropertyListSerialization.propertyList(from: exported, options: [], format: nil) as? [String: Any]
        )
        #expect(Set(exportedPlist.keys) == ["public_key", "private_key", "identifier"])
        #expect(exportedPlist["public_key"] as? Data == publicKey)
        #expect(exportedPlist["private_key"] as? Data == privateKey)
        #expect(try await store.lockdownFallbackContents() == nil)
    }

    @Test
    func combinedDesktopExportPreservesBothPairingProtocols() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "iLoader.plist")
        var record = standardPairingDictionary(udid: "device-A")
        record["DeviceCertificate"] = Data([1])
        record["WiFiMACAddress"] = "00:00:00:00:00:00"
        record["public_key"] = Data(repeating: 0x13, count: 32)
        record["private_key"] = Data(repeating: 0x55, count: 32)
        record["identifier"] = "remote-host"
        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0).write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Stored.plist"), fileProtector: MarkerFileProtector())

        let imported = try await store.importFile(at: source)
        #expect(imported.isRemotePairing)
        let fallbackText = try await store.lockdownFallbackContents()
        let fallback = try #require(fallbackText)
        let lockdown = try #require(
            PropertyListSerialization.propertyList(from: Data(fallback.utf8), options: [], format: nil) as? [String: Any]
        )
        #expect(PairingStore.isCompleteLockdownPairing(lockdown))
        #expect(lockdown["UDID"] as? String == "device-A")
        #expect(lockdown["private_key"] == nil)
        let savedText = try await store.contents()
        #expect(savedText.contains("private_key"))
        await #expect(throws: ImportFailure.self) {
            try await store.markValidated(deviceIdentifier: "device-B", matchingCredentials: savedText)
        }
        _ = try await store.importFile(at: source)
        let currentCredentials = try await store.contents()
        #expect(try await store.installationLockdownFallback(matchingCredentials: currentCredentials)?.preferred == false)
        try await store.rememberInstallationTransport(usedLockdownFallback: true, matchingCredentials: currentCredentials)
        _ = try await store.markValidated(deviceIdentifier: "device-A", matchingCredentials: currentCredentials)
        let reopened = PairingStore(fileURL: root.appending(path: "Stored.plist"), fileProtector: MarkerFileProtector())
        #expect(try await reopened.installationLockdownFallback(matchingCredentials: currentCredentials)?.preferred == true)
        try await reopened.rememberInstallationTransport(usedLockdownFallback: false, matchingCredentials: "older credentials")
        #expect(try await reopened.installationLockdownFallback(matchingCredentials: currentCredentials)?.preferred == true)
        try await reopened.rememberInstallationTransport(usedLockdownFallback: false, matchingCredentials: currentCredentials)
        #expect(try await reopened.installationLockdownFallback(matchingCredentials: currentCredentials)?.preferred == false)

        record["private_key"] = Data(repeating: 0x56, count: 32)
        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0).write(to: source)
        _ = try await reopened.importFile(at: source)
        try await reopened.rememberInstallationTransport(usedLockdownFallback: true, matchingCredentials: currentCredentials)
        let replacement = try await reopened.contents()
        #expect(try await reopened.installationLockdownFallback(matchingCredentials: replacement)?.preferred == false)
    }

    @Test
    func coordinatedRemoteImportPreservesDeviceBindingAndDiscoveryKey() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Pairing.mobiledevicepairing")
        let key = Data(repeating: 0x42, count: 16)
        try JSONSerialization.data(withJSONObject: [
            "publicKey": Data(repeating: 0x13, count: 32).base64EncodedString(),
            "privateKey": Data(repeating: 0x55, count: 32).base64EncodedString(),
            "identifier": "host-id",
            "UniqueDeviceID": "device-A",
            "altIRK": key.base64EncodedString()
        ]).write(to: source)
        let store = PairingStore(fileURL: root.appending(path: "Stored.plist"))

        _ = try await store.importPickedFile(PairingStore.readPickedFile(at: source))
        #expect(try await store.current()?.deviceIdentifier == "device-A")
        let exported = try await store.exportData()
        let plist = try #require(
            PropertyListSerialization.propertyList(from: exported, options: [], format: nil) as? [String: Any]
        )
        #expect(plist["alt_irk"] as? Data == key)
        #expect(plist["UDID"] as? String == "device-A")
        await #expect(throws: ImportFailure.self) {
            try await store.markValidated(deviceIdentifier: "device-B")
        }
    }

    @Test
    func coordinatedFilesImportMatchesLocalImportForCombinedPairing() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "pairingFile.plist")
        var record = standardPairingDictionary(udid: "device-A")
        record["DeviceCertificate"] = Data([1])
        record["WiFiMACAddress"] = "00:00:00:00:00:00"
        record["public_key"] = Data(repeating: 0x13, count: 32)
        record["private_key"] = Data(repeating: 0x55, count: 32)
        record["identifier"] = "remote-host"
        let data = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        try data.write(to: source)
        let assistant = PairingStore(fileURL: root.appending(path: "Assistant.plist"))
        let manual = PairingStore(fileURL: root.appending(path: "Manual.plist"))

        let expected = try await assistant.importFile(at: source)
        let picked = try PairingStore.readPickedFile(at: source)
        #expect(try Data(contentsOf: source) == data)
        try FileManager.default.removeItem(at: source)
        #expect(try await manual.importPickedFile(picked) == expected)
        #expect(try await manual.lockdownFallbackContents() != nil)
        let expectedBytes = try await assistant.exportData()
        #expect(try await manual.exportData() == expectedBytes)
    }

    @Test
    func replacementBytesCannotInheritVerificationEvenForTheSameDevice() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        var record = standardPairingDictionary(udid: "device-A")
        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
            .write(to: source)
        let store = PairingStore(fileURL: destination)
        _ = try await store.importFile(at: source)
        let oldCredentials = try await store.contents()
        _ = try await store.markValidated(deviceIdentifier: "device-A")

        // Simulate termination between replacing the credential and saving its new status.
        record["HostPrivateKey"] = Data([21, 22, 23])
        try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
            .write(to: destination, options: .atomic)
        let reopened = try await PairingStore(fileURL: destination).current()
        #expect(reopened?.deviceIdentifier == "device-A")
        #expect(reopened?.validationStatus == .unverified)
        #expect(reopened?.validatedDeviceIdentifier == nil)

        await #expect(throws: CancellationError.self) {
            try await store.markValidated(deviceIdentifier: "device-A", matchingCredentials: oldCredentials)
        }
        #expect(try await store.current()?.validationStatus == .unverified)
    }

    @Test
    func repeatedUnsuccessfulImportsKeepTheLastVerifiedCredential() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Source.plist")
        let destination = root.appending(path: "Stored/Pairing.plist")
        let store = PairingStore(fileURL: destination)

        for device in ["device-A", "device-B", "device-C"] {
            try PropertyListSerialization.data(
                fromPropertyList: standardPairingDictionary(udid: device), format: .xml, options: 0
            ).write(to: source)
            _ = try await store.importFile(at: source)
            if device == "device-A" {
                _ = try await store.markValidated(deviceIdentifier: device)
            }
        }
        let restored = try await store.restoreBackupIfPresent()
        #expect(restored?.deviceIdentifier == "device-A")
        #expect(restored?.isPaired == true)
        #expect(try await store.current() == restored)
    }

    @Test
    func legacyVerifiedMetadataIsMigratedForAnUnchangedCredential() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appending(path: "Pairing.plist")
        try PropertyListSerialization.data(
            fromPropertyList: standardPairingDictionary(udid: "device-A"), format: .xml, options: 0
        ).write(to: destination)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: destination.path
        )
        let metadata = destination.appendingPathExtension("validation.json")
        try JSONSerialization.data(withJSONObject: [
            "status": "verified", "validatedDeviceIdentifier": "device-A"
        ]).write(to: metadata)

        let reopened = try await PairingStore(fileURL: destination).current()
        #expect(reopened?.isPaired == true)
        let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any]
        #expect(persisted?["credentialDigest"] != nil)
    }

    private func standardPairingDictionary(udid: String) -> [String: Any] {
        [
            "UDID": udid,
            "HostID": "host-id",
            "SystemBUID": "system-buid",
            "HostCertificate": Data([1, 2, 3]),
            "HostPrivateKey": Data([4, 5, 6]),
            "RootCertificate": Data([7, 8, 9]),
            "RootPrivateKey": Data([10, 11, 12])
        ]
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "SealPairingTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
    }
}
