import Darwin
import Testing
@testable import Seal

struct TunnelHostRoutesTests {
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
