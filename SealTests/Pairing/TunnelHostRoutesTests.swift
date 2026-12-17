import Darwin
import Testing
@testable import Seal

struct TunnelHostRoutesTests {
    @Test
    func recognizesCompleteUnscopedIPv4CoverageWithoutAddingProbeTargets() {
        let full = message(index: 7, flags: 1, ip: [0, 0, 0, 0], mask: [0, 0, 0, 0])
        let lower = message(index: 7, flags: 1, ip: [0, 0, 0, 0], mask: [128, 0, 0, 0])
        let upper = message(index: 7, flags: 1, ip: [128, 0, 0, 0], mask: [128, 0, 0, 0])
        let other = message(index: 8, flags: 1, ip: [128, 0, 0, 0], mask: [128, 0, 0, 0])
        func coverage(_ data: [UInt8]) -> Set<UInt32> {
            let routes = data.withUnsafeBytes { TunnelHostRoutes.snapshotRoutes($0, interfaceIndices: [7, 8]) }
            #expect(routes.hosts.isEmpty)
            return routes.defaults
        }
        #expect(coverage(full) == [7])
        #expect(coverage(lower + upper) == [7])
        #expect(coverage(lower + other).isEmpty)
        #expect(coverage(lower + lower).isEmpty)
        #expect(coverage(full + Array(upper.dropLast())).isEmpty)
        for flags: UInt32 in [0, 9, 0x01000001] {
            #expect(coverage(message(index: 7, flags: flags, ip: [0, 0, 0, 0], mask: [0, 0, 0, 0])).isEmpty)
        }
        var truncated = full
        truncated[truncated.count - 8] = 32
        #expect(coverage(truncated).isEmpty)
    }

    @Test
    func sharedPathRequiresTheSameTunnelAndVerifiedDeviceAfterPausing() {
        typealias Evidence = CellularTunnelEvidence
        let link = Evidence.Link(index: 7, name: "utun7", address: "198.18.0.1", mask: "255.255.255.252")
        let different = Evidence.Link(index: 8, name: "utun8", address: link.address, mask: link.mask)
        let host = "10.7.0.1"
        func sample(_ active: Evidence.Link?, routes: Set<String> = [], full: Bool = false) -> Evidence {
            Evidence(link: active, deviceRoutes: routes, carriesDefaultIPv4: full, legacyMatch: false)
        }
        let online = sample(link, full: true), offline = sample(link)
        #expect(online.classify(after: offline, verifiedHost: host) == .shared)
        #expect(offline.classify(after: online, verifiedHost: host) == .unknown)
        #expect(online.classify(after: offline, verifiedHost: nil) == .unknown)
        #expect(online.classify(after: offline, verifiedHost: link.address) == .unknown)
        #expect(online.classify(after: offline, verifiedHost: "fd00::1") == .unknown)
        #expect(online.classify(after: sample(nil), verifiedHost: host) == .unknown)
        #expect(online.classify(after: sample(different), verifiedHost: host) == .changed)
        #expect(online.classify(after: sample(link, routes: [host]), verifiedHost: host) == .dedicated)
        let custom = sample(link, routes: ["192.0.2.1"], full: true)
        #expect(custom.classify(after: offline, verifiedHost: "192.0.2.1") == .dedicated)
    }

    @Test
    func readsCustomHostRoutesOnlyOnSelectedTunnelInterfaces() {
        let host = message(index: 7, flags: 5, ip: [172, 22, 4, 99])
        let maskedHost = message(index: 7, flags: 1, ip: [10, 42, 7, 19], mask: [255, 255, 255, 255])
        let subnet = message(index: 7, flags: 1, ip: [172, 22, 4, 0], mask: [255, 255, 255, 0])
        let otherInterface = message(index: 8, flags: 5, ip: [192, 168, 1, 2])
        let rejected = message(index: 7, flags: 13, ip: [172, 22, 4, 100])
        let records = host + maskedHost + subnet + otherInterface + rejected + host
        let routes = records.withUnsafeBytes { TunnelHostRoutes.parse($0, interfaceIndices: [7]) }
        #expect(routes == [7: ["10.42.7.19", "172.22.4.99"]])
    }

    @Test
    func ignoresTruncatedMessagesAndUnsupportedVersions() {
        let valid = message(index: 7, flags: 5, ip: [10, 42, 7, 19])
        var unknownVersion = message(index: 7, flags: 5, ip: [172, 22, 4, 99])
        unknownVersion[2] = 99
        let records = unknownVersion + valid + Array(valid.dropLast())
        let routes = records.withUnsafeBytes { TunnelHostRoutes.parse($0, interfaceIndices: [7]) }
        #expect(routes == [7: ["10.42.7.19"]])
    }

    @Test
    func readsIPv6HostRoutesAndPreservesScopeWithoutSubnetScanning() {
        let global: [UInt8] = [0xfd, 0x12] + Array(repeating: 0, count: 13) + [0x99]
        let link: [UInt8] = [0xfe, 0x80] + Array(repeating: 0, count: 13) + [1]
        let raw = ipv6Message(index: 7, flags: 5, ip: global)
            + ipv6Message(index: 7, flags: 1, ip: link, mask: Array(repeating: 255, count: 16))
            + ipv6Message(index: 8, flags: 5, ip: global)
            + ipv6Message(index: 7, flags: 1, ip: global, mask: Array(repeating: 255, count: 8) + Array(repeating: 0, count: 8))
        let routes = raw.withUnsafeBytes { TunnelHostRoutes.parse($0, interfaceIndices: [7]) }
        #expect(routes == [7: ["fd12::99", "fe80::1%7"]])
    }

    @Test
    func readsEmbeddedAndExplicitIPv6ScopesAndMixedFamilies() {
        let embedded: [UInt8] = [0xfe, 0x80, 0, 7] + Array(repeating: 0, count: 11) + [1]
        let ordinary: [UInt8] = [0xfe, 0x80] + Array(repeating: 0, count: 13) + [2]
        let raw = ipv6Message(index: 7, flags: 5, ip: embedded)
            + ipv6Message(index: 7, flags: 5, ip: ordinary, scope: 9)
            + message(index: 7, flags: 5, ip: [10, 42, 7, 19])
        let routes = raw.withUnsafeBytes { TunnelHostRoutes.parse($0, interfaceIndices: [7]) }
        #expect(routes == [7: ["10.42.7.19", "fe80::1%7", "fe80::2%9"]])
    }

    private func ipv6Message(
        index: UInt16, flags: UInt32, ip: [UInt8], mask: [UInt8]? = nil, scope: UInt32 = 0
    ) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: 92)
        record[2] = 5
        record[3] = 0x14
        record.replaceSubrange(4..<6, with: withUnsafeBytes(of: index, Array.init))
        record.replaceSubrange(8..<12, with: withUnsafeBytes(of: flags, Array.init))
        record[12] = mask == nil ? 1 : 7
        record += [28, UInt8(AF_INET6), 0, 0, 0, 0, 0, 0] + ip + withUnsafeBytes(of: scope, Array.init)
        if let mask {
            record += [7, UInt8(AF_LINK), 0, 0, 0, 0, 0, 0]
                + [24, 0, 0, 0, 0, 0, 0, 0] + mask
        }
        record.replaceSubrange(0..<2, with: withUnsafeBytes(of: UInt16(record.count), Array.init))
        return record
    }

    private func message(index: UInt16, flags: UInt32, ip: [UInt8], mask: [UInt8]? = nil) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: 92)
        record[2] = 5
        record[3] = 0x14
        record.replaceSubrange(4..<6, with: withUnsafeBytes(of: index, Array.init))
        record.replaceSubrange(8..<12, with: withUnsafeBytes(of: flags, Array.init))
        record[12] = mask == nil ? 1 : 7
        record += [16, UInt8(AF_INET), 0, 0] + ip + [UInt8](repeating: 0, count: 8)
        if let mask {
            // Link gateway with padding, then a compact IPv4 netmask.
            record += [7, UInt8(AF_LINK), 0, 0, 0, 0, 0, 0] + [8, 0, 0, 0] + mask
        }
        record.replaceSubrange(0..<2, with: withUnsafeBytes(of: UInt16(record.count), Array.init))
        return record
    }
}
