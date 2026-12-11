import Foundation
import SealLCMetadata

/// Read-only executable inspection in the isolated runtime process.
/// Does not modify code signatures, map executable pages or invoke entry points.
struct BoxGuestImageInfo: Codable, Equatable, Sendable {
    let architecture: String
    let minimumOS: UInt32
    let entryOffset: UInt64?
    let dependencies: [String]
    let weakDependencies: [String]
    let runpaths: [String]
}

enum BoxGuestImageInspector {
    private struct Range {
        let offset: UInt64
        let size: UInt64
    }

    static func inspect(_ url: URL, library: Bool = false,
                        verifySystemSignature: Bool = false, convertedExecutable: Bool = false) throws -> [BoxGuestImageInfo] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
                throw BoxLiveProcessError.archiveRejected
            }
            try file.seek(toOffset: offset)
            guard let bytes = try file.read(upToCount: count), bytes.count == count else {
                throw BoxLiveProcessError.archiveRejected
            }
            return bytes
        }

        let first = try read(0, 8)
        let magic = value(first, 0, 4, big: true)
        var ranges: [Range] = []
        if [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(magic) {
            let big = magic == 0xcafebabe || magic == 0xcafebabf
            let fat64 = magic == 0xcafebabf || magic == 0xbfbafeca
            let count = Int(value(first, 4, 4, big: big))
            let stride = fat64 ? 32 : 20
            guard (1...64).contains(count) else { throw BoxLiveProcessError.archiveRejected }
            let table = try read(8, count * stride)
            var occupied: [Range] = []
            for i in 0..<count {
                let base = i * stride
                let cpu = value(table, base, 4, big: big)
                let off = value(table, base + 8, fat64 ? 8 : 4, big: big)
                let length = value(table, base + (fat64 ? 16 : 12), fat64 ? 8 : 4, big: big)
                guard off >= UInt64(8 + count * stride), off <= size, length > 0, length <= size - off,
                      !occupied.contains(where: { off < $0.offset + $0.size && $0.offset < off + length }) else {
                    throw BoxLiveProcessError.archiveRejected
                }
                let range = Range(offset: off, size: length)
                occupied.append(range)
                if cpu == 0x0100000c { ranges.append(range) }
            }
        } else {
            ranges = [Range(offset: 0, size: size)]
        }
        var result: [BoxGuestImageInfo] = []
        for range in ranges {
            guard range.size >= 32 else { throw BoxLiveProcessError.archiveRejected }
            let header = try read(range.offset, 32)
            guard value(header, 0, 4) == 0xfeedfacf,
                  value(header, 4, 4) == 0x0100000c,
                  value(header, 12, 4) == (library || convertedExecutable ? 6 : 2) else { throw BoxLiveProcessError.archiveRejected }
            let subtype = value(header, 8, 4)
            let architecture: String
            switch subtype {
            case 0, 1: architecture = "arm64"
            case 0x80000002: architecture = "arm64e"
            default: throw BoxLiveProcessError.archiveRejected
            }
            let count = Int(value(header, 16, 4))
            let bytes = Int(value(header, 20, 4))
            guard count > 0, count <= 65_536, bytes >= count * 8, bytes <= 16 * 1024 * 1024,
                  UInt64(bytes) <= range.size - 32 else { throw BoxLiveProcessError.archiveRejected }
            let commands = try read(range.offset + 32, bytes)
            var pos = 0
            var entry: UInt64?
            var executableRanges: [Range] = []
            var dependencies: [String] = []
            var weakDependencies: [String] = []
            var strongDependencies = Set<String>()
            var installName: String?
            var runpaths: [String] = []
            var minimumOS: UInt32?
            var signature: Range?
            for _ in 0..<count {
                guard pos <= commands.count - 8 else { throw BoxLiveProcessError.archiveRejected }
                let type = value(commands, pos, 4)
                let length = Int(value(commands, pos + 4, 4))
                guard length >= 8, length % 8 == 0, length <= commands.count - pos else {
                    throw BoxLiveProcessError.archiveRejected
                }
                let command = commands.subdata(in: pos..<(pos + length))
                switch type {
                case 0x19: // LC_SEGMENT_64
                    guard length >= 72 else { throw BoxLiveProcessError.archiveRejected }
                    let off = value(command, 40, 8)
                    let length = value(command, 48, 8)
                    let protection = value(command, 60, 4)
                    guard off <= range.size, length <= range.size - off else { throw BoxLiveProcessError.archiveRejected }
                    if protection & 4 != 0, length > 0 {
                        executableRanges.append(.init(offset: off, size: length))
                    }
                case 0x80000028: // LC_MAIN
                    guard length >= 24, entry == nil else { throw BoxLiveProcessError.archiveRejected }
                    entry = value(command, 8, 8)
                case 0x32: // LC_BUILD_VERSION
                    guard length >= 24, value(command, 8, 4) == 2 else { throw BoxLiveProcessError.archiveRejected }
                    minimumOS = UInt32(value(command, 12, 4))
                case 0x25: // LC_VERSION_MIN_IPHONEOS
                    guard length >= 16 else { throw BoxLiveProcessError.archiveRejected }
                    minimumOS = UInt32(value(command, 8, 4))
                case 0x24, 0x2f, 0x30: // macOS, tvOS, watchOS
                    throw BoxLiveProcessError.archiveRejected
                case 0x1d: // LC_CODE_SIGNATURE
                    guard length >= 16, signature == nil else { throw BoxLiveProcessError.archiveRejected }
                    let offset = value(command, 8, 4)
                    let size = value(command, 12, 4)
                    guard offset >= UInt64(32 + bytes), offset <= range.size,
                          size > 0, size <= range.size - offset else { throw BoxLiveProcessError.archiveRejected }
                    signature = .init(offset: offset, size: size)
                case 0x21, 0x2c: // LC_ENCRYPTION_INFO[_64]
                    guard length >= 20, value(command, 16, 4) == 0 else { throw BoxLiveProcessError.archiveRejected }
                case 0xc, 0x80000018, 0x8000001f, 0x20, 0x80000023:
                    guard length >= 24 else { throw BoxLiveProcessError.archiveRejected }
                    let path = try string(command, minimum: 24)
                    dependencies.append(path)
                    if type == 0x80000018 { weakDependencies.append(path) }
                    else { strongDependencies.insert(path) }
                case 0xd: // LC_ID_DYLIB
                    guard (library || convertedExecutable), length >= 24, installName == nil else { throw BoxLiveProcessError.archiveRejected }
                    installName = try string(command, minimum: 24)
                case 0x8000001c:
                    guard length >= 12 else { throw BoxLiveProcessError.archiveRejected }
                    runpaths.append(try string(command, minimum: 12))
                default:
                    break
                }
                pos += length
            }
            guard pos == bytes, let minimumOS, !executableRanges.isEmpty,
                  dependencies.count <= 2048, runpaths.count <= 256 else {
                throw BoxLiveProcessError.archiveRejected
            }
            if library {
                guard installName != nil, entry == nil else { throw BoxLiveProcessError.archiveRejected }
            } else {
                guard !convertedExecutable || installName != nil,
                      let entry,
                      executableRanges.contains(where: { entry >= $0.offset && entry - $0.offset < $0.size }) else {
                    throw BoxLiveProcessError.archiveRejected
                }
            }
            if verifySystemSignature {
                guard let signature,
                      SealLCCheckCodeSignature(file.fileDescriptor, range.offset, range.size,
                                               signature.offset, signature.size) == 1 else {
                    throw BoxLiveProcessError.archiveRejected
                }
            }
            result.append(.init(architecture: architecture, minimumOS: minimumOS, entryOffset: entry,
                                dependencies: dependencies, weakDependencies: weakDependencies.filter { !strongDependencies.contains($0) }, runpaths: runpaths))
        }
        guard !result.isEmpty else { throw BoxLiveProcessError.archiveRejected }
        return result
    }

    private static func value(_ data: Data, _ offset: Int, _ width: Int, big: Bool = false) -> UInt64 {
        (0..<width).reduce(0) { n, i in
            n | UInt64(data[data.startIndex + offset + i]) << ((big ? width - i - 1 : i) * 8)
        }
    }

    private static func string(_ command: Data, minimum: Int) throws -> String {
        let offset = Int(value(command, 8, 4))
        guard (minimum..<command.count).contains(offset),
              let end = command[offset...].firstIndex(of: 0), end > offset,
              end - offset <= 4096,
              let name = String(data: command[offset..<end], encoding: .utf8) else {
            throw BoxLiveProcessError.archiveRejected
        }
        return name
    }
}
