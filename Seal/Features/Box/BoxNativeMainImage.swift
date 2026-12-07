import Foundation

/// First stage of the LiveContainer-style native main image pipeline.
/// Operates only on a disposable, validated copy. No execution, dyld
/// policy modification, or signing authorization is implemented here.
/// Keep segment/dependency ordinals stable and preserve the original entry
/// offset separately, since LC_MAIN belongs to an executable, not a dylib.
enum BoxNativeMainImage {
    struct Entry: Codable, Sendable {
        let revision: Int
        let fileOffset: UInt64
        let stackSize: UInt64
        let architecture: String
    }

    private static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "原生主程序准备失败", reason: reason,
                      recovery: "请使用已解密、兼容的自有 arm64 IPA。", code: "SEAL-BOX-024")
    }

    private static func number(_ data: Data, _ offset: Int, _ count: Int = 4) -> UInt64 {
        (0..<count).reduce(0) { value, index in
            value | (UInt64(data[data.startIndex + offset + index]) << (index * 8))
        }
    }

    private static func bytes(_ value: UInt64, _ count: Int = 4) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    private static func name(_ data: Data, _ offset: Int) -> String {
        String(decoding: data.dropFirst(offset).prefix(16).prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    /// Validate the entry again after re-signing; load commands may have
    /// been rewritten by the signer. A signed manifest is not itself proof
    /// that an offset points to executable instructions.
    static func validatePrepared(_ url: URL, entry: Entry, requireSignature: Bool = true) throws {
        let slices = try IPAPluginMachO.read(url, fileType: 6)
        guard entry.revision == 1, entry.architecture == "arm64",
              entry.fileOffset % 4 == 0, slices.count == 1,
              let slice = slices.first, slice.offset == 0,
              slice.cpu == 0x0100000c, slice.subtype <= 1,
              IPAPluginMachO.isDeviceIOS(slice),
              slice.commands.compactMap(IPAPluginMachO.libraryInstallName) == ["@rpath/BoxGuestMain"],
              !slice.commands.contains(where: { [0x80000028, 0xe, 0x4, 0x5, 0x27].contains(number($0, 0)) }),
              !requireSignature || slice.commands.contains(where: {
                  $0.count == 16 && number($0, 0) == 0x1d &&
                  number($0, 8) <= slice.size &&
                  number($0, 12) > 0 && number($0, 12) <= slice.size - number($0, 8)
              }) else { throw failure("已准备主程序格式、入口或签名条目无效。") }
        var executableRanges: [Range<UInt64>] = []
        for command in slice.commands where number(command, 0) == 0x19 {
            guard command.count >= 72 else { throw failure("Segment 格式无效。") }
            let fileoff = number(command, 40, 8), filesize = number(command, 48, 8)
            guard fileoff <= slice.size, filesize <= slice.size - fileoff else { throw failure("Segment 范围无效。") }
            guard name(command, 8) == "__TEXT", fileoff == 0,
                  number(command, 60) & 4 != 0 else { continue }
            for index in 0..<Int(number(command, 64)) {
                let section = 72 + 80 * index
                guard section + 80 <= command.count else { throw failure("Section 格式无效。") }
                let offset = number(command, section + 48), size = number(command, section + 40, 8)
                if number(command, section + 64) & 0x80000400 != 0,
                   offset >= slice.firstSection, offset <= filesize, size <= filesize - offset {
                    executableRanges.append(offset..<(offset + size))
                }
            }
        }
        guard executableRanges.contains(where: {
            $0.contains(entry.fileOffset) && $0.upperBound - entry.fileOffset >= 4
        }) else { throw failure("已准备入口不在可执行代码节中。") }
    }

    static func prepare(_ url: URL) throws -> Entry {
        let slices = try IPAPluginMachO.read(url, fileType: 2)
        guard slices.count == 1, let slice = slices.first, slice.offset == 0,
              slice.cpu == 0x0100000c, slice.subtype <= 1,
              IPAPluginMachO.isDeviceIOS(slice) else {
            throw failure("当前准备器仅支持单架构标准 arm64 iOS 主程序。")
        }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        try file.seek(toOffset: 0)
        guard let header = try file.read(upToCount: 32), header.count == 32,
              number(header, 0) == 0xfeedfacf, number(header, 12) == 2,
              number(header, 24) & 0x200000 != 0 else {
            throw failure("需要标准 PIE MH_EXECUTE 主程序。")
        }

        var entry: Entry?
        var pageIndex: Int?
        var textAddress: UInt64?
        var textSize: UInt64?
        var textCodeRanges: [Range<UInt64>] = []
        var commands: [Data] = []
        var linkerCount = 0
        var dependencyNames = Set<String>()
        for command in slice.commands {
            try Task.checkCancellation()
            let kind = number(command, 0)
            switch kind {
            case 0x80000028: // LC_MAIN
                guard command.count == 24, entry == nil else { throw failure("LC_MAIN 格式无效。") }
                entry = Entry(revision: 1, fileOffset: number(command, 8, 8),
                              stackSize: number(command, 16, 8), architecture: "arm64")
                continue
            case 0xe: // LC_LOAD_DYLINKER
                linkerCount += 1
                continue
            case 0xd, 0x4, 0x5, 0x27:
                throw failure("主程序含不支持的加载命令或自定义线程入口。")
            case 0x19: // LC_SEGMENT_64
                guard command.count >= 72 else { throw failure("Segment 格式无效。") }
                let segment = name(command, 8)
                let vmaddr = number(command, 24, 8)
                let vmsize = number(command, 32, 8)
                let fileoff = number(command, 40, 8)
                let filesize = number(command, 48, 8)
                guard vmaddr <= UInt64.max - vmsize, fileoff <= slice.size,
                      filesize <= slice.size - fileoff else { throw failure("Segment 范围无效。") }
                if segment == "__PAGEZERO" {
                    guard pageIndex == nil, commands.isEmpty, vmaddr == 0, vmsize >= 0x4000,
                          fileoff == 0, filesize == 0, number(command, 56) == 0,
                          number(command, 60) == 0, number(command, 64) == 0 else {
                        throw failure("__PAGEZERO 布局不兼容。")
                    }
                    pageIndex = commands.count
                } else if segment == "__TEXT" {
                    guard textAddress == nil, fileoff == 0, number(command, 60) & 4 != 0 else {
                        throw failure("__TEXT 布局不兼容。")
                    }
                    textAddress = vmaddr
                    textSize = filesize
                    for index in 0..<Int(number(command, 64)) {
                        let section = 72 + 80 * index
                        guard section + 80 <= command.count else { throw failure("Section 格式无效。") }
                        let start = number(command, section + 48)
                        let size = number(command, section + 40, 8)
                        let flags = number(command, section + 64)
                        if flags & 0x80000400 != 0, start >= slice.firstSection,
                           start <= filesize, size <= filesize - start {
                            textCodeRanges.append(start..<(start + size))
                        }
                    }
                }
            default:
                break
            }
            if let dependency = IPAPluginMachO.libraryPath(command) {
                guard dependencyNames.insert(dependency).inserted else { throw failure("重复的依赖库加载项。") }
                if dependency.hasPrefix("@executable_path/") {
                    guard dependency.hasPrefix("@executable_path/Frameworks/") else {
                        throw failure("依赖使用暂不支持的可执行文件相对路径。")
                    }
                    commands.append(IPAPluginMachO.retarget(command, to: "@loader_path/" +
                        String(dependency.dropFirst("@executable_path/".count))))
                    continue
                }
            }
            if let runpath = IPAPluginMachO.rpathPath(command), runpath.hasPrefix("@executable_path") {
                guard runpath == "@executable_path/Frameworks" else {
                    throw failure("主程序包含暂不支持的 RPATH。")
                }
                commands.append(IPAPluginMachO.rpathCommand("@loader_path/Frameworks"))
                continue
            }
            commands.append(command)
        }
        guard let entry, let pageIndex, let textAddress, let textSize,
              linkerCount == 1, textAddress >= 0x4000,
              number(commands[pageIndex], 32, 8) == textAddress,
              entry.fileOffset < textSize, entry.fileOffset % 4 == 0,
              textCodeRanges.contains(where: { $0.contains(entry.fileOffset) }) else {
            throw failure("缺少兼容的 LC_MAIN、可执行代码段或 PAGEZERO 布局。")
        }

        // As in LiveContainer, retain PAGEZERO's ordinal but remove the
        // enormous reserved range before the image. Do not shift any file
        // data, sections, relocations, chained-fixup or dependency ordinals.
        commands[pageIndex].replaceSubrange(24..<32, with: bytes(textAddress - 0x4000, 8))
        commands[pageIndex].replaceSubrange(32..<40, with: bytes(0x4000, 8))
        var id = IPAPluginMachO.loadCommand("@rpath/BoxGuestMain")
        id.replaceSubrange(0..<4, with: bytes(0xd))
        commands.append(id)

        let finalCommands = commands
        try IPAPluginMachO.rewrite(url, slices: [slice]) { _ in finalCommands }
        try file.seek(toOffset: 12)
        try file.write(contentsOf: bytes(6)) // MH_DYLIB
        try file.seek(toOffset: 24)
        try file.write(contentsOf: bytes((number(header, 24) | 0x100000) & ~UInt64(0x200000)))
        try file.synchronize()
        let result = try IPAPluginMachO.read(url, fileType: 6)
        guard result.count == 1,
              result[0].commands.filter({ number($0, 0) == 0xd }).count == 1,
              !result[0].commands.contains(where: { number($0, 0) == 0x80000028 || number($0, 0) == 0xe }) else {
            throw failure("转换后的 Mach-O 回读校验失败。")
        }
        try validatePrepared(url, entry: entry, requireSignature: false)
        return entry
    }
}
