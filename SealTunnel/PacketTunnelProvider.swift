import Darwin
import Foundation
@preconcurrency import NetworkExtension
import os

final class SealPacketTunnelProvider: NEPacketTunnelProvider {
    private static let logger = Logger(subsystem: "com.mjorb.seal", category: "SealTunnel")
    private let lifecycleLock = NSLock()
    private var runGeneration: UInt64 = 0

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let configuration = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              configuration["seal.route-mode"] as? String == "device-loopback-v1",
              configuration["seal.fake-device-address"] as? String == "10.7.0.1",
              configuration["seal.interface-address"] as? String == "10.7.0.2" else {
            completionHandler(TunnelError.invalidConfiguration)
            return
        }

        let generation = advanceRunGeneration()
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
        settings.mtu = 1500

        // Match LocalDevVPN's point-to-point interface subnet. The included
        // route below remains a single /32 host route, so no other traffic is
        // captured by SealTunnel.
        let ipv4 = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.0"])
        // Route only the fake developer-service peer through SealTunnel. No
        // default route, DNS changes, or unrelated device traffic is captured.
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")
        ]
        settings.ipv4Settings = ipv4

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self, self.isCurrentRun(generation) else {
                completionHandler(TunnelError.providerStopped)
                return
            }
            if let error {
                Self.logger.error("Applying tunnel routes failed: \(error.localizedDescription, privacy: .public)")
                completionHandler(error)
                return
            }
            self.readPackets(generation: generation)
            completionHandler(nil)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        _ = advanceRunGeneration()
        completionHandler()
    }

    private func readPackets(generation: UInt64) {
        guard isCurrentRun(generation) else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.isCurrentRun(generation) else { return }
            var reflectedPackets: [Data] = []
            var reflectedProtocols: [NSNumber] = []
            reflectedPackets.reserveCapacity(packets.count)
            reflectedProtocols.reserveCapacity(protocols.count)

            for (packet, proto) in zip(packets, protocols) {
                guard proto.int32Value == AF_INET,
                      let reflected = Self.reflectIPv4PacketToLoopback(packet) else { continue }
                reflectedPackets.append(reflected)
                reflectedProtocols.append(proto)
            }

            if !reflectedPackets.isEmpty, self.isCurrentRun(generation) {
                self.packetFlow.writePackets(reflectedPackets, withProtocols: reflectedProtocols)
            }
            self.readPackets(generation: generation)
        }
    }

    private func advanceRunGeneration() -> UInt64 {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        runGeneration &+= 1
        return runGeneration
    }

    private func isCurrentRun(_ generation: UInt64) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return runGeneration == generation
    }

    /// Hairpins only IPv4 packets whose destination is the configured fake
    /// device. The source/destination address pair is swapped and written back
    /// into the local stack, where the originating TCP socket receives it.
    /// Swapping the two IPv4 addresses preserves both the IPv4 header checksum
    /// and TCP/UDP pseudo-header checksum sums.
    private static func reflectIPv4PacketToLoopback(_ packet: Data) -> Data? {
        var result = packet
        let valid = result.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                  rawBuffer.count >= 20,
                  bytes[0] >> 4 == 4 else { return false }

            let headerLength = Int(bytes[0] & 0x0f) * 4
            let totalLength = Int(bytes[2]) << 8 | Int(bytes[3])
            guard headerLength >= 20,
                  headerLength <= totalLength,
                  totalLength <= rawBuffer.count,
                  bytes[16] == 10,
                  bytes[17] == 7,
                  bytes[18] == 0,
                  bytes[19] == 1 else { return false }

            for offset in 0..<4 {
                let source = bytes[12 + offset]
                bytes[12 + offset] = bytes[16 + offset]
                bytes[16 + offset] = source
            }
            return true
        }
        return valid ? result : nil
    }

    private enum TunnelError: LocalizedError {
        case invalidConfiguration
        case providerStopped

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                "SealTunnel 配置无效。"
            case .providerStopped:
                "SealTunnel 已停止。"
            }
        }
    }
}
