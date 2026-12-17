import CryptoKit
import Darwin
import Foundation
import Testing
@testable import Seal

struct EMProxyServiceTests {
    private final class Worker: EMProxyWorker {
        let isRunning: Bool
        init(running: Bool = true) { isRunning = running }
        func stop() {}
    }

    private func availablePeer() throws -> EMProxyPeer {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw EMProxyFailure.socketError(errno) }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, length) == 0 else { return Int32(-1) }
                return getsockname(fd, $0, &length)
            }
        }
        guard result == 0 else { throw EMProxyFailure.socketError(errno) }
        return try EMProxyPeer.provision(port: UInt16(bigEndian: addr.sin_port)).peer
    }

    @Test func configurationIsScopedToOneDeviceAndUsesIndependentKeys() throws {
        let (peer, data) = try EMProxyPeer.provision()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("AllowedIPs = 10.7.0.1/32"))
        #expect(text.contains("Address = 10.7.0.10/32"))
        #expect(text.contains("Endpoint = 127.0.0.1:51820"))
        #expect(!text.contains("DNS ="))
        let encoded = try #require(text.split(separator: "\n").first { $0.hasPrefix("PrivateKey = ") })
        let keyData = try #require(Data(base64Encoded: String(encoded.dropFirst("PrivateKey = ".count))))
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyData)
        #expect(key.publicKey.rawRepresentation == peer.clientKey.rawRepresentation)
        #expect(key.publicKey.rawRepresentation != peer.serverKey.publicKey.rawRepresentation)
        #expect(text.contains("PublicKey = " + peer.serverKey.publicKey.rawRepresentation.base64EncodedString()))
        #expect(throws: EMProxyFailure.invalidPort) { try EMProxyPeer.provision(port: 0) }
    }

    @Test func concurrentProbesShareOneLocalSocketAndStopReleasesIt() async throws {
        let peer = try availablePeer()
        let launch: EMProxyService.Launch = { fd, peer in
            var address = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }
            #expect(result == 0)
            #expect(address.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian)
            #expect(address.sin_port == peer.port.bigEndian)
            return Worker()
        }
        let first = EMProxyService(peer: peer, launch: launch)
        let second = EMProxyService(peer: peer, launch: launch)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { try await first.prepare(clientPresent: true) } }
            try await group.waitForAll()
        }
        await #expect(throws: EMProxyFailure.portOccupied) { try await second.prepare(clientPresent: true) }
        try await first.prepare(clientPresent: false)
        try await second.prepare(clientPresent: true)
        await second.stop()
        await second.stop()
        try await first.prepare(clientPresent: true)
        await first.stop()
    }

    @Test func cancelledAndDisconnectedProbesDoNotStartAWorker() async throws {
        let peer = try availablePeer()
        let service = EMProxyService(peer: peer) { _, _ in
            Issue.record("Unexpected worker launch")
            return Worker()
        }
        try await service.prepare(clientPresent: false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.prepare(clientPresent: true)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func failedStartupReleasesSocketAndNeverReportsReady() async throws {
        let peer = try availablePeer()
        let failed = EMProxyService(peer: peer) { _, _ in Worker(running: false) }
        for _ in 0..<2 {
            await #expect(throws: EMProxyFailure.engineStopped) { try await failed.prepare(clientPresent: true) }
        }
        let other = EMProxyService(peer: peer) { _, _ in Worker() }
        try await other.prepare(clientPresent: true)
        await other.stop()
    }
}
