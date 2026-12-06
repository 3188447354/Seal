//
//  MachOSigner.swift
//  CodeSignKit
//
//  Created by Magesh K on 28/08/26.
//  Copyright © 2026 CodeSignKit. All rights reserved.
//


import Foundation

/// 就地签名用的定长读：`FileHandle` 没有「从偏移读 N 字节」的原生接口。
///
/// ⚠️ `read(upToCount:)` **可能只返回一部分**（大块读、页缓存压力下都会发生），
/// 只调一次会让后续页哈希基于不完整数据 —— 这里循环读满，读不满返回实际长度，
/// 由调用方判定后回退旧路径。
private extension FileHandle {
    func readExactly(fromOffset offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try seek(toOffset: offset)
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try read(upToCount: count - result.count), chunk.isEmpty == false else { break }
            result.append(chunk)
        }
        return result
    }

    /// 读满 count 字节；越过文件末尾的部分按 0 补齐（与旧路径的 `append(Data(repeating: 0))` 一致）。
    func readExactlyOrZeroPadding(fromOffset offset: UInt64, count: Int, fileSize: Int) throws -> Data {
        guard count > 0 else { return Data() }
        let available = max(0, min(count, fileSize - Int(offset)))
        var result = try readExactly(fromOffset: offset, count: available)
        if result.count < count {
            result.append(Data(count: count - result.count))
        }
        return result
    }
}

public final class MachOSigner {

    private let binaryData: Data
    private let bundleIdentifier: String
    private let teamIdentifier: String?
    private let entitlementsXML: String?
    private let infoPlistData: Data?
    private let codeResourcesData: Data?
    private let cmsSigner: CMSSigner?
    private let options: CodeSigningOptions

    public init(
        binaryData: Data,
        bundleIdentifier: String,
        teamIdentifier: String?,
        entitlementsXML: String?,
        infoPlistData: Data?,
        codeResourcesData: Data?,
        cmsSigner: CMSSigner?,
        options: CodeSigningOptions = []
    ) {
        self.binaryData = binaryData
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.entitlementsXML = entitlementsXML
        self.infoPlistData = infoPlistData
        self.codeResourcesData = codeResourcesData
        self.cmsSigner = cmsSigner
        self.options = options
    }


    public func sign() throws -> Data {
        guard binaryData.count >= 4 else {
            throw CodeSignerError.invalidMachO("Binary too short")
        }

        let magic = binaryData.readUInt32(at: 0)

        // Check if FAT binary
        if magic == CodeSigningConstants.FAT_MAGIC || magic == CodeSigningConstants.FAT_CIGAM ||
           magic == CodeSigningConstants.FAT_MAGIC_64 || magic == CodeSigningConstants.FAT_CIGAM_64 {
            return try signFatBinary()
        } else if magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64 ||
                  magic == CodeSigningConstants.MH_MAGIC || magic == CodeSigningConstants.MH_CIGAM {
            return try signThinBinary(sliceData: binaryData)
        } else {
            throw CodeSignerError.invalidMachO("Unrecognized Mach-O magic: \(String(format: "0x%08X", magic))")
        }
    }

    /// Signs each architecture on disk, then rebuilds the FAT table around the resulting files.
    func signFatFile(at url: URL) throws -> Bool {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let prefix = try input.readExactly(fromOffset: 0, count: 8)
        guard prefix.count == 8 else { return false }
        let magic = prefix.readUInt32(at: 0)
        let swap = magic == CodeSigningConstants.FAT_CIGAM || magic == CodeSigningConstants.FAT_CIGAM_64
        let is64 = magic == CodeSigningConstants.FAT_MAGIC_64 || magic == CodeSigningConstants.FAT_CIGAM_64
        guard swap || is64 || magic == CodeSigningConstants.FAT_MAGIC else { return false }

        let countWord = prefix.readUInt32(at: 4)
        let count = Int(swap ? countWord.byteSwapped : countWord)
        let stride = is64 ? 32 : 20
        let fileSize = try input.seekToEnd()
        let tableEnd = UInt64(8 + count * stride)
        guard count > 0, tableEnd <= fileSize, count <= 1024 else {
            throw CodeSignerError.invalidMachO("Invalid universal binary table")
        }
        var table = try input.readExactly(fromOffset: 8, count: count * stride)
        guard table.count == count * stride else { throw CocoaError(.fileReadCorruptFile) }

        struct Slice {
            let offset: UInt64
            let size: UInt64
            let alignment: UInt64
        }
        var slices = [Slice]()
        for index in 0..<count {
            let entry = index * stride
            func field64(_ offset: Int) -> UInt64 {
                let value = table.readUInt64(at: entry + offset)
                return swap ? value.byteSwapped : value
            }
            func field32(_ offset: Int) -> UInt32 {
                let value = table.readUInt32(at: entry + offset)
                return swap ? value.byteSwapped : value
            }
            let offset = is64 ? field64(8) : UInt64(field32(8))
            let size = is64 ? field64(16) : UInt64(field32(12))
            let power = field32(is64 ? 24 : 16)
            guard power < 63, offset >= tableEnd, offset <= fileSize, size >= 4,
                  size <= fileSize - offset, offset % (UInt64(1) << power) == 0 else {
                throw CodeSignerError.invalidMachO("Invalid universal binary architecture")
            }
            slices.append(Slice(offset: offset, size: size, alignment: UInt64(1) << power))
        }
        let ordered = slices.sorted { $0.offset < $1.offset }
        guard zip(ordered, ordered.dropFirst()).allSatisfy({ $0.offset + $0.size <= $1.offset }) else {
            throw CodeSignerError.invalidMachO("Overlapping universal binary architectures")
        }

        let files = FileManager.default
        let scratch = url.deletingLastPathComponent().appendingPathComponent(".seal-fat-" + UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let outputURL = scratch.appendingPathComponent("signed")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        try output.seek(toOffset: tableEnd)
        for (index, slice) in slices.enumerated() {
            try Task.checkCancellation()
            let sliceURL = scratch.appendingPathComponent("slice")
            try Data().write(to: sliceURL)
            let writer = try FileHandle(forWritingTo: sliceURL)
            do {
                defer { try? writer.close() }
                try input.seek(toOffset: slice.offset)
                try Self.copyBytes(slice.size, from: input, to: writer)
            }
            if try !signInPlace(at: sliceURL) {
                // The legacy signer handles layouts that do not support an in-place update.
                // Bound its input per architecture so it cannot copy a giant slice.
                guard slice.size < UInt64(CodeSigner.inPlaceSigningThresholdBytes) else {
                    throw CodeSignerError.invalidMachO(inPlaceRejectionReason ?? "Cannot sign large architecture")
                }
                let signed = try signThinBinary(sliceData: Data(contentsOf: sliceURL))
                try signed.write(to: sliceURL, options: .atomic)
            }
            let reader = try FileHandle(forReadingFrom: sliceURL)
            let signedSize = try reader.seekToEnd()
            let end = try output.offset()
            let padding = (slice.alignment - end % slice.alignment) % slice.alignment
            guard padding <= UInt64(Int64.max) - end,
                  signedSize <= UInt64(Int64.max) - end - padding else {
                try? reader.close()
                throw CodeSignerError.invalidMachO("Universal binary offset overflow")
            }
            let offset = end + padding
            do {
                defer { try? reader.close() }
                try output.seek(toOffset: offset)
                try reader.seek(toOffset: 0)
                try Self.copyBytes(signedSize, from: reader, to: output)
            }
            let entry = index * stride
            if is64 {
                table.writeUInt64(swap ? offset.byteSwapped : offset, at: entry + 8)
                table.writeUInt64(swap ? signedSize.byteSwapped : signedSize, at: entry + 16)
            } else {
                guard let offset = UInt32(exactly: offset), let size = UInt32(exactly: signedSize) else {
                    throw CodeSignerError.invalidMachO("Universal binary exceeds FAT32 offsets")
                }
                table.writeUInt32(swap ? offset.byteSwapped : offset, at: entry + 8)
                table.writeUInt32(swap ? size.byteSwapped : size, at: entry + 12)
            }
            try files.removeItem(at: sliceURL)
        }
        try output.seek(toOffset: 0)
        try output.write(contentsOf: prefix)
        try output.write(contentsOf: table)
        try output.synchronize()
        _ = try files.replaceItemAt(url, withItemAt: outputURL)
        return true
    }

    private static func copyBytes(_ count: UInt64, from input: FileHandle, to output: FileHandle) throws {
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            let bytes = try input.read(upToCount: Int(min(remaining, 4 << 20))) ?? Data()
            guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try output.write(contentsOf: bytes)
            remaining -= UInt64(bytes.count)
        }
    }

    private func signFatBinary() throws -> Data {
        let magic = binaryData.readUInt32(at: 0)
        let swap = (magic == CodeSigningConstants.FAT_CIGAM || magic == CodeSigningConstants.FAT_CIGAM_64)
        let is64 = (magic == CodeSigningConstants.FAT_MAGIC_64 || magic == CodeSigningConstants.FAT_CIGAM_64)

        guard binaryData.count >= 8 else { throw CodeSignerError.invalidMachO("FAT binary header too short") }
        let numArchs = swap ? binaryData.readUInt32(at: 4).byteSwapped : binaryData.readUInt32(at: 4)
        let archHeaderSize = is64 ? 32 : 20

        var signedSlices: [(headerData: Data, sliceData: Data, align: Int)] = []
        var runningOffset = 8 + (Int(numArchs) * archHeaderSize)

        for i in 0..<Int(numArchs) {
            let offset = 8 + (i * archHeaderSize)
            guard offset + archHeaderSize <= binaryData.count else {
                throw CodeSignerError.invalidMachO("FAT slice header out of bounds")
            }

            let sliceHeader = binaryData.subdata(in: offset..<offset + archHeaderSize)
            let sliceOffset = is64 ?
                (swap ? binaryData.readUInt64(at: offset + 8).byteSwapped : binaryData.readUInt64(at: offset + 8)) :
                UInt64(swap ? binaryData.readUInt32(at: offset + 8).byteSwapped : binaryData.readUInt32(at: offset + 8))
            let sliceSize = is64 ?
                (swap ? binaryData.readUInt64(at: offset + 16).byteSwapped : binaryData.readUInt64(at: offset + 16)) :
                UInt64(swap ? binaryData.readUInt32(at: offset + 12).byteSwapped : binaryData.readUInt32(at: offset + 12))
            let alignPower = is64 ?
                (swap ? binaryData.readUInt32(at: offset + 24).byteSwapped : binaryData.readUInt32(at: offset + 24)) :
                (swap ? binaryData.readUInt32(at: offset + 16).byteSwapped : binaryData.readUInt32(at: offset + 16))

            let alignment = 1 << Int(alignPower)

            guard Int(sliceOffset + sliceSize) <= binaryData.count else {
                throw CodeSignerError.invalidMachO("FAT slice bounds exceed file size")
            }

            let rawSlice = binaryData.subdata(in: Int(sliceOffset)..<Int(sliceOffset + sliceSize))
            let signedSlice = try signThinBinary(sliceData: rawSlice)

            // Align running offset
            let rem = runningOffset % alignment
            if rem != 0 {
                runningOffset += (alignment - rem)
            }

            var updatedHeader = sliceHeader
            if is64 {
                updatedHeader.writeUInt64(swap ? UInt64(runningOffset).byteSwapped : UInt64(runningOffset), at: 8)
                updatedHeader.writeUInt64(swap ? UInt64(signedSlice.count).byteSwapped : UInt64(signedSlice.count), at: 16)
            } else {
                updatedHeader.writeUInt32(swap ? UInt32(runningOffset).byteSwapped : UInt32(runningOffset), at: 8)
                updatedHeader.writeUInt32(swap ? UInt32(signedSlice.count).byteSwapped : UInt32(signedSlice.count), at: 12)
            }

            signedSlices.append((headerData: updatedHeader, sliceData: signedSlice, align: alignment))
            runningOffset += signedSlice.count
        }

        // Reconstruct FAT binary
        var result = Data(capacity: runningOffset)
        // Write FAT header
        result.append(binaryData.subdata(in: 0..<8))
        // Write slice headers
        for slice in signedSlices {
            result.append(slice.headerData)
        }

        for slice in signedSlices {
            let rem = result.count % slice.align
            if rem != 0 {
                result.append(Data(repeating: 0, count: slice.align - rem))
            }
            result.append(slice.sliceData)
        }

        return result
    }

    private func signThinBinary(sliceData: Data) throws -> Data {
        guard sliceData.count >= 28 else {
            throw CodeSignerError.invalidMachO("Thin binary too small")
        }

        let workingData = sliceData
        let magic = workingData.readUInt32(at: 0)
        let swap = (magic == CodeSigningConstants.MH_CIGAM || magic == CodeSigningConstants.MH_CIGAM_64)
        let is64 = (magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64)

        let headerSize = is64 ? 32 : 28
        let ncmds = swap ? workingData.readUInt32(at: 16).byteSwapped : workingData.readUInt32(at: 16)
        let sizeofcmds = swap ? workingData.readUInt32(at: 20).byteSwapped : workingData.readUInt32(at: 20)

        let cputype = swap ? workingData.readUInt32(at: 4).byteSwapped : workingData.readUInt32(at: 4)
        let filetype = swap ? workingData.readUInt32(at: 12).byteSwapped : workingData.readUInt32(at: 12)
        let isExecutable = (filetype == CodeSigningConstants.MH_EXECUTE)
        let pageSizeShift: UInt8 = (cputype == 0x0100000c || cputype == 12) ? 14 : 12

        var linkeditCmdOffset: Int? = nil
        var linkeditFileOff: UInt64 = 0
        var linkeditFileSize: UInt64 = 0

        var textFileOff: UInt64 = 0
        var textFileSize: UInt64 = 0

        var codeSigCmdOffset: Int? = nil
        var codeSigDataOff: UInt32 = 0
        var codeSigDataSize: UInt32 = 0

        var cursor = headerSize
        for _ in 0..<Int(ncmds) {
            guard cursor + 8 <= workingData.count else { break }
            let cmd = swap ? workingData.readUInt32(at: cursor).byteSwapped : workingData.readUInt32(at: cursor)
            let cmdsize = swap ? workingData.readUInt32(at: cursor + 4).byteSwapped : workingData.readUInt32(at: cursor + 4)

            if cmd == CodeSigningConstants.LC_SEGMENT_64 {
                let segNameData = workingData.subdata(in: cursor + 8..<cursor + 24)
                let segName = String(data: segNameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""

                if segName == "__TEXT" {
                    textFileOff = swap ? workingData.readUInt64(at: cursor + 40).byteSwapped : workingData.readUInt64(at: cursor + 40)
                    textFileSize = swap ? workingData.readUInt64(at: cursor + 48).byteSwapped : workingData.readUInt64(at: cursor + 48)
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOffset = cursor
                    linkeditFileOff = swap ? workingData.readUInt64(at: cursor + 40).byteSwapped : workingData.readUInt64(at: cursor + 40)
                    linkeditFileSize = swap ? workingData.readUInt64(at: cursor + 48).byteSwapped : workingData.readUInt64(at: cursor + 48)
                }
            } else if cmd == CodeSigningConstants.LC_SEGMENT {
                let segNameData = workingData.subdata(in: cursor + 8..<cursor + 24)
                let segName = String(data: segNameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""

                if segName == "__TEXT" {
                    textFileOff = UInt64(swap ? workingData.readUInt32(at: cursor + 32).byteSwapped : workingData.readUInt32(at: cursor + 32))
                    textFileSize = UInt64(swap ? workingData.readUInt32(at: cursor + 36).byteSwapped : workingData.readUInt32(at: cursor + 36))
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOffset = cursor
                    linkeditFileOff = UInt64(swap ? workingData.readUInt32(at: cursor + 32).byteSwapped : workingData.readUInt32(at: cursor + 32))
                    linkeditFileSize = UInt64(swap ? workingData.readUInt32(at: cursor + 36).byteSwapped : workingData.readUInt32(at: cursor + 36))
                }
            } else if cmd == CodeSigningConstants.LC_CODE_SIGNATURE {
                codeSigCmdOffset = cursor
                codeSigDataOff = swap ? workingData.readUInt32(at: cursor + 8).byteSwapped : workingData.readUInt32(at: cursor + 8)
                codeSigDataSize = swap ? workingData.readUInt32(at: cursor + 12).byteSwapped : workingData.readUInt32(at: cursor + 12)
            }




            cursor += Int(cmdsize)
        }

        // Calculate Code Limit (where signature payload starts)
        var codeLimit = workingData.count
        if let _ = codeSigCmdOffset, codeSigDataOff > 0 {
            codeLimit = Int(codeSigDataOff)
        } else if let _ = linkeditCmdOffset {
            codeLimit = Int(linkeditFileOff + linkeditFileSize)
        }

        // 16-byte align codeLimit
        let alignRem = codeLimit % 16
        if alignRem != 0 {
            codeLimit += (16 - alignRem)
        }


        // Slot 2: Requirements
        // Compile Designated Requirements
        let reqBlob = RequirementsCompiler.compileDesignatedRequirement(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier
        )


        // Slot 5: XML Entitlements
        var xmlBlob: Data? = nil
        if let entitlementsXML, let xmlData = entitlementsXML.data(using: .utf8), !xmlData.isEmpty {
            let totalEntSize = 8 + xmlData.count
            var blob = Data(count: totalEntSize)
            blob.writeUInt32BigEndian(CodeSigningConstants.CSMAGIC_ENTITLEMENTS, at: 0)
            blob.writeUInt32BigEndian(UInt32(totalEntSize), at: 4)
            blob.replaceSubrange(8..<totalEntSize, with: xmlData)
            xmlBlob = blob
        }

        // Slot 7: DER Entitlements
        var derBlob: Data? = nil
        if let entitlementsXML, let derData = DEREncoder.encodePlistXML(entitlementsXML), !derData.isEmpty {
            let totalDerSize = 8 + derData.count
            var blob = Data(count: totalDerSize)
            blob.writeUInt32BigEndian(CodeSigningConstants.CSMAGIC_DER_ENTITLEMENTS, at: 0)
            blob.writeUInt32BigEndian(UInt32(totalDerSize), at: 4)
            blob.replaceSubrange(8..<totalDerSize, with: derData)
            derBlob = blob
        }

        var cdFlags = options.rawValue
        if cmsSigner == nil {
            cdFlags |= CodeSigningConstants.CS_ADHOC
        }

        // Pass 1: Precalculate exact SuperBlob size & update Mach-O headers
        //
        // 🔴 **Pass 1 只需要「长度」**（2026-09-26）：
        //  - 这里原先传的是 `Data(count: codeLimit)` —— 一份 **`codeLimit` 字节的全零缓冲**，
        //    而 `build()` 会把那一大堆零字节**逐页 SHA-256 一遍** ✗；
        //  - 那份哈希结果**没有任何地方用到**（`preSuperBlob` 只取长度、
        //    CMS 的输出长度只取决于 ASN.1 结构与 cdHash 的**固定 32 字节**长度）✗。
        // ⇒ 页哈希总量 **2 遍 → 1 遍**，且不再分配 `codeLimit` 字节（780 MB 包直接省 780 MB）✓。
        // 对齐 Apple `cdbuilder.cpp` 的 `Builder::size(version)`
        //（注释原文 `// Calculate the size we'll need for the CodeDirectory as described so far`）。
        //
        // ⚠️ **`binaryData` 传空**（`build()` 不再被调用，只有 `size()`）——
        // `size()` 是纯算术，不碰 `binaryData` ✓。
        // ⚠️ **dummy CMS 签名必须保留** —— Apple 自己也要预签一次来估 CMS 长度 ✓。
        // ⚠️ 尺寸与 `build()` **同源**（共用 `layout()`），否则 `LC_CODE_SIGNATURE` 的
        //    偏移/长度会错 ⇒ iOS 拒绝启动 ✓。
        let dummyCD = CodeDirectoryBuilder(
            binaryData: Data(),
            codeLimit: codeLimit,
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier,
            flags: cdFlags,
            hashType: CodeSigningConstants.CS_HASHTYPE_SHA256,
            pageSizeShift: pageSizeShift,
            execSegBase: textFileOff,
            execSegLimit: textFileSize,
            execSegFlags: isExecutable ? (CodeSigningConstants.CS_EXECSEG_MAIN_BINARY | CodeSigningConstants.CS_EXECSEG_ALLOW_UNSIGNED) : 0
        )

        if let infoPlistData { dummyCD.setSpecialSlot(CodeSigningConstants.CSSLOT_INFOSLOT, data: infoPlistData) }
        dummyCD.setSpecialSlot(CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let codeResourcesData { dummyCD.setSpecialSlot(CodeSigningConstants.CSSLOT_RESOURCEDIR, data: codeResourcesData) }
        if let xmlBlob { dummyCD.setSpecialSlot(CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { dummyCD.setSpecialSlot(CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }
        // 只算长度；内容填零（**内容不参与任何长度计算**，见上面的推导）。
        let dummyCDData = Data(count: dummyCD.size())


        let dummySignature = try cmsSigner?.sign(codeDirectoryData: dummyCDData)

        let preSuperBlob = SuperBlobBuilder()
        preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_CODEDIRECTORY, data: dummyCDData)
        preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let xmlBlob { preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }

        if let dummySignature {
            preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_SIGNATURESLOT, data: dummySignature)
        }

        let preSuperBlobData = preSuperBlob.build()
        let superBlobPad = (16 - (preSuperBlobData.count % 16)) % 16
        let finalSuperBlobSize = UInt32(preSuperBlobData.count + superBlobPad)

        // Sliced binary
        var finalBinary = workingData.subdata(in: 0..<min(codeLimit, workingData.count))
        if finalBinary.count < codeLimit {
            finalBinary.append(Data(repeating: 0, count: codeLimit - finalBinary.count))
        }

        let newSignatureOff = UInt32(codeLimit)
        let newSignatureSize = finalSuperBlobSize

        // Update __LINKEDIT in finalBinary (Page 0)
        if let linkeditOff = linkeditCmdOffset {
            let newLinkeditFileSize = (UInt64(codeLimit) - linkeditFileOff) + UInt64(newSignatureSize)
            let newLinkeditVmSize = ((newLinkeditFileSize + 4095) / 4096) * 4096

            if is64 {
                finalBinary.writeUInt64(swap ? newLinkeditVmSize.byteSwapped : newLinkeditVmSize, at: linkeditOff + 32)
                finalBinary.writeUInt64(swap ? newLinkeditFileSize.byteSwapped : newLinkeditFileSize, at: linkeditOff + 48)
            } else {
                finalBinary.writeUInt32(swap ? UInt32(newLinkeditVmSize).byteSwapped : UInt32(newLinkeditVmSize), at: linkeditOff + 28)
                finalBinary.writeUInt32(swap ? UInt32(newLinkeditFileSize).byteSwapped : UInt32(newLinkeditFileSize), at: linkeditOff + 36)
            }
        }

        // Update or Insert LC_CODE_SIGNATURE command in finalBinary (Page 0)
        if let sigCmdOff = codeSigCmdOffset {
            finalBinary.writeUInt32(swap ? newSignatureOff.byteSwapped : newSignatureOff, at: sigCmdOff + 8)
            finalBinary.writeUInt32(swap ? newSignatureSize.byteSwapped : newSignatureSize, at: sigCmdOff + 12)
        } else {
            let newCmdSize: UInt32 = 16
            var newCmdData = Data(count: 16)
            newCmdData.writeUInt32(swap ? CodeSigningConstants.LC_CODE_SIGNATURE.byteSwapped : CodeSigningConstants.LC_CODE_SIGNATURE, at: 0)
            newCmdData.writeUInt32(swap ? newCmdSize.byteSwapped : newCmdSize, at: 4)
            newCmdData.writeUInt32(swap ? newSignatureOff.byteSwapped : newSignatureOff, at: 8)
            newCmdData.writeUInt32(swap ? newSignatureSize.byteSwapped : newSignatureSize, at: 12)

            let insertPos = headerSize + Int(sizeofcmds)
            if insertPos + 16 <= finalBinary.count {
                finalBinary.replaceSubrange(insertPos..<insertPos + 16, with: newCmdData)
                let newNcmds = ncmds + 1
                let newSizeofcmds = sizeofcmds + newCmdSize
                finalBinary.writeUInt32(swap ? newNcmds.byteSwapped : newNcmds, at: 16)
                finalBinary.writeUInt32(swap ? newSizeofcmds.byteSwapped : newSizeofcmds, at: 20)
            }
        }

        //Pass 2: Hash the updated finalBinary (with exact Page 0 load commands!)
        let realCD = CodeDirectoryBuilder(
            binaryData: finalBinary,
            codeLimit: codeLimit,
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier,
            flags: cdFlags,
            hashType: CodeSigningConstants.CS_HASHTYPE_SHA256,
            pageSizeShift: pageSizeShift,
            execSegBase: textFileOff,
            execSegLimit: textFileSize,
            execSegFlags: isExecutable ? (CodeSigningConstants.CS_EXECSEG_MAIN_BINARY | CodeSigningConstants.CS_EXECSEG_ALLOW_UNSIGNED) : 0
        )

        if let infoPlistData { realCD.setSpecialSlot(CodeSigningConstants.CSSLOT_INFOSLOT, data: infoPlistData) }
        realCD.setSpecialSlot(CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let codeResourcesData { realCD.setSpecialSlot(CodeSigningConstants.CSSLOT_RESOURCEDIR, data: codeResourcesData) }
        if let xmlBlob { realCD.setSpecialSlot(CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { realCD.setSpecialSlot(CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }
        let realCDData = realCD.build()


        let realSuperBlob = SuperBlobBuilder()
        realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_CODEDIRECTORY, data: realCDData)
        realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let xmlBlob { realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }


        if let cmsSigner {
            let realSignature = try cmsSigner.sign(codeDirectoryData: realCDData)
            realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_SIGNATURESLOT, data: realSignature)
        }

        var realSuperBlobData = realSuperBlob.build()
        let pad = (16 - (realSuperBlobData.count % 16)) % 16
        if pad > 0 {
            realSuperBlobData.append(Data(repeating: 0, count: pad))
        }

        // 🔴 **预留容量**（2026-09-26）：`finalBinary` 此时 `count == codeLimit`，
        // 直接 `append` 会触发一次「分配新缓冲 + 整份复制」；不预留时 `Data` 的几何增长
        // 还可能在超大二进制上多来一次 ✗。这里一次性按最终大小预留 ⇒ **一次分配** ✓。
        // ⚠️ 上面 `workingData.subdata(...)` 那份复制**必须保留**（后面要原地改写
        //    `finalBinary` 的 load command），**不要**去「优化」掉它 ✓。
        finalBinary.reserveCapacity(codeLimit + realSuperBlobData.count)
        finalBinary.append(realSuperBlobData)
        return finalBinary
    }

    /// **大文件就地签名**：不把整个二进制读进内存，直接改文件。
    ///
    /// 背景：原路径是「整块 `Data` 进 → `subdata` 复制 → 拼签名再复制 → 整份写回」，
    /// 1 GB 以上的主程序/游戏框架会同时驻留 2–3 份，被 iOS jetsam 杀掉。
    ///
    /// 这里只碰三处：
    /// 1. 第 0 页的 load command（`LC_CODE_SIGNATURE` 偏移/长度、`__LINKEDIT` 大小）；
    /// 2. 文件尾部：truncate 到 `codeLimit` 后追加签名 blob；
    /// 3. 其余页原样不动，页哈希按块从文件流式读取计算。
    ///
    /// False means the input was not modified and needs a different signing path.
    /// 就地签名被拒绝的原因（诊断用：返回 false 时由调用方记录到日志）。
    public private(set) var inPlaceRejectionReason: String?

    @discardableResult
    public func signInPlace(at url: URL) throws -> Bool {
        func reject(_ reason: String) -> Bool {
            inPlaceRejectionReason = reason
            return false
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize >= 4096 else { return reject("文件过小（\(fileSize) 字节）") }
        let probeSize = min(fileSize, 1 << 20)
        guard let reader = try? FileHandle(forReadingFrom: url) else { return reject("无法打开文件") }
        defer { try? reader.close() }
        let probe = try reader.readExactly(fromOffset: 0, count: probeSize)
        guard probe.count >= 28 else {
            return reject("无法读取文件头")
        }

        let magic = probe.readUInt32(at: 0)
        // FAT 需要重排各 slice 的偏移，不在就地签名范围内。
        guard magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64
                || magic == CodeSigningConstants.MH_MAGIC || magic == CodeSigningConstants.MH_CIGAM else {
            return reject(String(format: "不是 thin Mach-O（magic 0x%08X）", magic))
        }
        let swap = (magic == CodeSigningConstants.MH_CIGAM || magic == CodeSigningConstants.MH_CIGAM_64)
        let is64 = (magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64)
        let headerSize = is64 ? 32 : 28
        let ncmds = swap ? probe.readUInt32(at: 16).byteSwapped : probe.readUInt32(at: 16)
        let sizeofcmds = swap ? probe.readUInt32(at: 20).byteSwapped : probe.readUInt32(at: 20)
        let cputype = swap ? probe.readUInt32(at: 4).byteSwapped : probe.readUInt32(at: 4)
        let filetype = swap ? probe.readUInt32(at: 12).byteSwapped : probe.readUInt32(at: 12)
        let isExecutable = (filetype == CodeSigningConstants.MH_EXECUTE)
        let pageSizeShift: UInt8 = (cputype == 0x0100000c || cputype == 12) ? 14 : 12
        let pageSize = 1 << Int(pageSizeShift)

        // load command 必须完整落在探测窗口里，否则后面的 patch 会越界。
        let loadCommandsEnd = headerSize + Int(sizeofcmds)
        guard loadCommandsEnd <= probe.count else {
            return reject("load command 超出探测窗口")
        }

        var linkeditCmdOffset: Int? = nil
        var linkeditFileOff: UInt64 = 0
        var linkeditFileSize: UInt64 = 0
        var textFileOff: UInt64 = 0
        var textFileSize: UInt64 = 0
        var codeSigCmdOffset: Int? = nil
        var codeSigDataOff: UInt32 = 0

        var cursor = headerSize
        for _ in 0..<Int(ncmds) {
            guard cursor + 8 <= loadCommandsEnd else { return reject("load command 越界") }
            let cmd = swap ? probe.readUInt32(at: cursor).byteSwapped : probe.readUInt32(at: cursor)
            let cmdsize = Int(swap ? probe.readUInt32(at: cursor + 4).byteSwapped : probe.readUInt32(at: cursor + 4))
            guard cmdsize >= 8, cursor + cmdsize <= loadCommandsEnd else { return reject("load command 长度非法") }

            if cmd == CodeSigningConstants.LC_SEGMENT_64 {
                guard cmdsize >= 72 else { return reject("LC_SEGMENT_64 过短") }
                let segName = String(data: probe.subdata(in: cursor + 8..<cursor + 24).prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                if segName == "__TEXT" {
                    textFileOff = swap ? probe.readUInt64(at: cursor + 40).byteSwapped : probe.readUInt64(at: cursor + 40)
                    textFileSize = swap ? probe.readUInt64(at: cursor + 48).byteSwapped : probe.readUInt64(at: cursor + 48)
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOffset = cursor
                    linkeditFileOff = swap ? probe.readUInt64(at: cursor + 40).byteSwapped : probe.readUInt64(at: cursor + 40)
                    linkeditFileSize = swap ? probe.readUInt64(at: cursor + 48).byteSwapped : probe.readUInt64(at: cursor + 48)
                }
            } else if cmd == CodeSigningConstants.LC_SEGMENT {
                guard cmdsize >= 56 else { return reject("LC_SEGMENT 过短") }
                let segName = String(data: probe.subdata(in: cursor + 8..<cursor + 24).prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                if segName == "__TEXT" {
                    textFileOff = UInt64(swap ? probe.readUInt32(at: cursor + 32).byteSwapped : probe.readUInt32(at: cursor + 32))
                    textFileSize = UInt64(swap ? probe.readUInt32(at: cursor + 36).byteSwapped : probe.readUInt32(at: cursor + 36))
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOffset = cursor
                    linkeditFileOff = UInt64(swap ? probe.readUInt32(at: cursor + 32).byteSwapped : probe.readUInt32(at: cursor + 32))
                    linkeditFileSize = UInt64(swap ? probe.readUInt32(at: cursor + 36).byteSwapped : probe.readUInt32(at: cursor + 36))
                }
            } else if cmd == CodeSigningConstants.LC_CODE_SIGNATURE {
                guard cmdsize >= 16 else { return reject("LC_CODE_SIGNATURE 过短") }
                codeSigCmdOffset = cursor
                codeSigDataOff = swap ? probe.readUInt32(at: cursor + 8).byteSwapped : probe.readUInt32(at: cursor + 8)
            }
            cursor += cmdsize
        }

        var codeLimit = fileSize
        if codeSigCmdOffset != nil, codeSigDataOff > 0, Int(codeSigDataOff) <= fileSize {
            codeLimit = Int(codeSigDataOff)
        } else if linkeditCmdOffset != nil {
            guard linkeditFileOff <= UInt64(fileSize), linkeditFileSize <= UInt64(fileSize) - linkeditFileOff else {
                return reject("__LINKEDIT 超出文件范围")
            }
            codeLimit = Int(linkeditFileOff + linkeditFileSize)
        }
        let alignRem = codeLimit % 16
        if alignRem != 0 { codeLimit += (16 - alignRem) }
        // ⚠️ `codeLimit` 允许比文件本身略大：`__LINKEDIT` 末尾按 16 字节对齐后可能
        // 超出文件长度，旧路径是用 0 补齐的（`subdata` 后 `append(Data(repeating: 0))`）。
        // 超出超过一页说明文件结构异常，直接放弃。
        guard codeLimit >= loadCommandsEnd, codeLimit <= fileSize + pageSize,
              UInt32(exactly: codeLimit) != nil,
              linkeditCmdOffset == nil || linkeditFileOff <= UInt64(codeLimit) else {
            return reject("codeLimit 非法（\(codeLimit)，文件 \(fileSize)）")
        }

        // 需要就地改写的头部窗口（至少覆盖第一个整页）。
        let headerWindow = min(codeLimit, max(probe.count, pageSize))

        var cdFlags = options.rawValue
        if cmsSigner == nil { cdFlags |= CodeSigningConstants.CS_ADHOC }

        var xmlBlob: Data? = nil
        if let entitlementsXML, let xmlData = entitlementsXML.data(using: .utf8), !xmlData.isEmpty {
            let total = 8 + xmlData.count
            var blob = Data(count: total)
            blob.writeUInt32BigEndian(CodeSigningConstants.CSMAGIC_ENTITLEMENTS, at: 0)
            blob.writeUInt32BigEndian(UInt32(total), at: 4)
            blob.replaceSubrange(8..<total, with: xmlData)
            xmlBlob = blob
        }
        var derBlob: Data? = nil
        if let entitlementsXML, let derData = DEREncoder.encodePlistXML(entitlementsXML), !derData.isEmpty {
            let total = 8 + derData.count
            var blob = Data(count: total)
            blob.writeUInt32BigEndian(CodeSigningConstants.CSMAGIC_DER_ENTITLEMENTS, at: 0)
            blob.writeUInt32BigEndian(UInt32(total), at: 4)
            blob.replaceSubrange(8..<total, with: derData)
            derBlob = blob
        }
        let reqBlob = RequirementsCompiler.compileDesignatedRequirement(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier
        )
        let execSegFlags = isExecutable
            ? (CodeSigningConstants.CS_EXECSEG_MAIN_BINARY | CodeSigningConstants.CS_EXECSEG_ALLOW_UNSIGNED)
            : 0

        func makeCD(_ data: Data, hashes: Data?) -> CodeDirectoryBuilder {
            let cd = CodeDirectoryBuilder(
                binaryData: data,
                codeLimit: codeLimit,
                bundleIdentifier: bundleIdentifier,
                teamIdentifier: teamIdentifier,
                flags: cdFlags,
                hashType: CodeSigningConstants.CS_HASHTYPE_SHA256,
                pageSizeShift: pageSizeShift,
                execSegBase: textFileOff,
                execSegLimit: textFileSize,
                execSegFlags: execSegFlags,
                precomputedPageHashes: hashes
            )
            if let infoPlistData { cd.setSpecialSlot(CodeSigningConstants.CSSLOT_INFOSLOT, data: infoPlistData) }
            cd.setSpecialSlot(CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
            if let codeResourcesData { cd.setSpecialSlot(CodeSigningConstants.CSSLOT_RESOURCEDIR, data: codeResourcesData) }
            if let xmlBlob { cd.setSpecialSlot(CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
            if let derBlob { cd.setSpecialSlot(CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }
            return cd
        }

        // Pass 1：只用长度估算 SuperBlob 尺寸（不碰文件内容）。
        let dummyCDData = Data(count: makeCD(Data(), hashes: nil).size())
        let dummySignature = try cmsSigner?.sign(codeDirectoryData: dummyCDData)
        let preSuperBlob = SuperBlobBuilder()
        preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_CODEDIRECTORY, data: dummyCDData)
        preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let xmlBlob { preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }
        if let dummySignature { preSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_SIGNATURESLOT, data: dummySignature) }
        let preData = preSuperBlob.build()
        let finalSuperBlobSize = UInt32(preData.count + ((16 - (preData.count % 16)) % 16))

        // 第 0 页副本：只有这一小段需要改写后再参与哈希。
        var headerBytes = try reader.readExactly(fromOffset: 0, count: headerWindow)
        guard headerBytes.count >= headerSize + Int(sizeofcmds) else { return reject("头部读取不完整") }

        let newSignatureOff = UInt32(codeLimit)
        if let linkeditOff = linkeditCmdOffset {
            let newLinkeditFileSize = (UInt64(codeLimit) - linkeditFileOff) + UInt64(finalSuperBlobSize)
            let newLinkeditVmSize = ((newLinkeditFileSize + 4095) / 4096) * 4096
            if is64 {
                headerBytes.writeUInt64(swap ? newLinkeditVmSize.byteSwapped : newLinkeditVmSize, at: linkeditOff + 32)
                headerBytes.writeUInt64(swap ? newLinkeditFileSize.byteSwapped : newLinkeditFileSize, at: linkeditOff + 48)
            } else {
                headerBytes.writeUInt32(swap ? UInt32(newLinkeditVmSize).byteSwapped : UInt32(newLinkeditVmSize), at: linkeditOff + 28)
                headerBytes.writeUInt32(swap ? UInt32(newLinkeditFileSize).byteSwapped : UInt32(newLinkeditFileSize), at: linkeditOff + 36)
            }
        }
        if let sigCmdOff = codeSigCmdOffset {
            headerBytes.writeUInt32(swap ? newSignatureOff.byteSwapped : newSignatureOff, at: sigCmdOff + 8)
            headerBytes.writeUInt32(swap ? finalSuperBlobSize.byteSwapped : finalSuperBlobSize, at: sigCmdOff + 12)
        } else {
            let insertPos = headerSize + Int(sizeofcmds)
            guard insertPos + 16 <= headerBytes.count else { return reject("没有空间插入 LC_CODE_SIGNATURE") }
            var cmd = Data(count: 16)
            cmd.writeUInt32(swap ? CodeSigningConstants.LC_CODE_SIGNATURE.byteSwapped : CodeSigningConstants.LC_CODE_SIGNATURE, at: 0)
            cmd.writeUInt32(swap ? UInt32(16).byteSwapped : 16, at: 4)
            cmd.writeUInt32(swap ? newSignatureOff.byteSwapped : newSignatureOff, at: 8)
            cmd.writeUInt32(swap ? finalSuperBlobSize.byteSwapped : finalSuperBlobSize, at: 12)
            headerBytes.replaceSubrange(insertPos..<insertPos + 16, with: cmd)
            headerBytes.writeUInt32(swap ? (ncmds + 1).byteSwapped : (ncmds + 1), at: 16)
            headerBytes.writeUInt32(swap ? (sizeofcmds + 16).byteSwapped : (sizeofcmds + 16), at: 20)
        }

        // Pass 2：分块算页哈希。头部窗口内用改写后的字节，其余按块从文件读。
        // 每次最多读 4 MiB：既不把大二进制整块读进来，也不至于 16 KB 一页一次 syscall。
        let numPages = (codeLimit + pageSize - 1) / pageSize
        var pageHashes = Data()
        pageHashes.reserveCapacity(numPages * 32)
        let pagesPerChunk = max(1, (4 << 20) / pageSize)
        var pageIndex = 0
        while pageIndex < numPages {
            try Task.checkCancellation()
            let chunkEndPage = min(pageIndex + pagesPerChunk, numPages)
            let start = pageIndex * pageSize
            let end = min(chunkEndPage * pageSize, codeLimit)
            let bytes: Data
            if end <= headerBytes.count {
                bytes = headerBytes.subdata(in: start..<end)
            } else if start < headerBytes.count {
                var combined = headerBytes.subdata(in: start..<headerBytes.count)
                combined.append(try reader.readExactlyOrZeroPadding(
                    fromOffset: UInt64(headerBytes.count),
                    count: end - headerBytes.count,
                    fileSize: fileSize
                ))
                bytes = combined
            } else {
                bytes = try reader.readExactlyOrZeroPadding(
                    fromOffset: UInt64(start),
                    count: end - start,
                    fileSize: fileSize
                )
            }
            guard bytes.count == end - start else { return reject("分块读取不完整（\(bytes.count)/\(end - start)）") }
            bytes.withUnsafeBytes { raw in
                for page in pageIndex..<chunkEndPage {
                    let low = page * pageSize - start
                    let high = min((page + 1) * pageSize, codeLimit) - start
                    pageHashes.append(contentsOf: FastSHA256.hashPage(UnsafeRawBufferPointer(rebasing: raw[low..<high])))
                }
            }
            pageIndex = chunkEndPage
        }

        // ⚠️ 数量必须严格等于页数：`CodeDirectoryBuilder` 在数量不匹配时会**静默回退**
        // 去遍历 `binaryData`（就地路径里它是空 Data）⇒ 产出全零页哈希的坏签名。
        // 这里先判死，宁可回退旧路径也不能写出一个装得上、启动即崩的包。
        guard pageHashes.count == numPages * 32 else {
            return reject("页哈希数量不匹配（\(pageHashes.count)/\(numPages * 32)）")
        }

        let realCDData = makeCD(Data(), hashes: pageHashes).build()
        let realSuperBlob = SuperBlobBuilder()
        realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_CODEDIRECTORY, data: realCDData)
        realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_REQUIREMENTS, data: reqBlob)
        if let xmlBlob { realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_ENTITLEMENTS, data: xmlBlob) }
        if let derBlob { realSuperBlob.addBlob(type: CodeSigningConstants.CSSLOT_DER_ENTITLEMENTS, data: derBlob) }
        if let cmsSigner {
            realSuperBlob.addBlob(
                type: CodeSigningConstants.CSSLOT_SIGNATURESLOT,
                data: try cmsSigner.sign(codeDirectoryData: realCDData)
            )
        }
        var blob = realSuperBlob.build()
        let pad = (16 - (blob.count % 16)) % 16
        if pad > 0 { blob.append(Data(repeating: 0, count: pad)) }
        guard blob.count == Int(finalSuperBlobSize) else {
            return reject("签名长度与预估不一致（\(blob.count)/\(finalSuperBlobSize)）")
        }

        // 落盘：改头部 → 截断到 codeLimit → 追加签名。
        guard let writer = try? FileHandle(forWritingTo: url) else { return reject("无法写入文件") }
        defer { try? writer.close() }
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: headerBytes)
        try writer.truncate(atOffset: UInt64(codeLimit))
        try writer.seekToEnd()
        try writer.write(contentsOf: blob)
        try writer.synchronize()

        // 落盘自检：文件长度必须恰好是 codeLimit + blob，且尾部 16 字节与写入内容一致。
        // 写一半被系统打断时能立刻发现，而不是把半个签名包交给 installd。
        let verifyHandle = try FileHandle(forReadingFrom: url)
        defer { try? verifyHandle.close() }
        let finalSize = (try? verifyHandle.seekToEnd()) ?? 0
        guard finalSize == UInt64(codeLimit + blob.count) else {
            throw CodeSignerError.invalidMachO("落盘长度异常（\(finalSize)/\(codeLimit + blob.count)）")
        }
        if blob.count >= 16 {
            let tail = try verifyHandle.readExactly(fromOffset: finalSize - 16, count: 16)
            guard tail == blob.suffix(16) else { throw CodeSignerError.invalidMachO("尾部签名校验失败") }
        }
        return true
    }

    public static func removeSignature(binaryData: Data) throws -> Data {
        guard binaryData.count >= 4 else {
            throw CodeSignerError.invalidMachO("Binary too short")
        }

        let magic = binaryData.readUInt32(at: 0)

        // Check if FAT binary
        if magic == CodeSigningConstants.FAT_MAGIC || magic == CodeSigningConstants.FAT_CIGAM ||
           magic == CodeSigningConstants.FAT_MAGIC_64 || magic == CodeSigningConstants.FAT_CIGAM_64 {
            return try removeSignatureFatBinary(binaryData: binaryData)
        } else if magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64 ||
                  magic == CodeSigningConstants.MH_MAGIC || magic == CodeSigningConstants.MH_CIGAM {
            return try removeSignatureThinBinary(sliceData: binaryData)
        } else {
            throw CodeSignerError.invalidMachO("Unrecognized Mach-O magic: \(String(format: "0x%08X", magic))")
        }
    }

    private static func removeSignatureThinBinary(sliceData: Data) throws -> Data {
        guard sliceData.count >= 32 else {
            throw CodeSignerError.invalidMachO("Thin binary slice too short")
        }

        let magic = sliceData.readUInt32(at: 0)
        let swap = (magic == CodeSigningConstants.MH_CIGAM || magic == CodeSigningConstants.MH_CIGAM_64)
        let is64 = (magic == CodeSigningConstants.MH_MAGIC_64 || magic == CodeSigningConstants.MH_CIGAM_64)

        let headerSize = is64 ? 32 : 28
        guard sliceData.count >= headerSize else {
            throw CodeSignerError.invalidMachO("Header too small")
        }

        var ncmds = swap ? sliceData.readUInt32(at: 16).byteSwapped : sliceData.readUInt32(at: 16)
        var sizeofcmds = swap ? sliceData.readUInt32(at: 20).byteSwapped : sliceData.readUInt32(at: 20)

        var offset = headerSize
        var sigCmdOffset: Int? = nil
        var sigCmdSize: Int = 0
        var sigDataOffset: Int = sliceData.count

        for _ in 0..<Int(ncmds) {
            guard offset + 8 <= sliceData.count else { break }
            let cmd = swap ? sliceData.readUInt32(at: offset).byteSwapped : sliceData.readUInt32(at: offset)
            let cmdsize = Int(swap ? sliceData.readUInt32(at: offset + 4).byteSwapped : sliceData.readUInt32(at: offset + 4))

            guard cmdsize > 0 && offset + cmdsize <= sliceData.count else { break }

            if cmd == CodeSigningConstants.LC_CODE_SIGNATURE {
                sigCmdOffset = offset
                sigCmdSize = cmdsize
                if offset + 16 <= sliceData.count {
                    let dataoff = Int(swap ? sliceData.readUInt32(at: offset + 8).byteSwapped : sliceData.readUInt32(at: offset + 8))
                    sigDataOffset = dataoff
                }
                break
            }

            offset += cmdsize
        }

        guard let cmdOffset = sigCmdOffset else {
            // No signature found, return original slice
            return sliceData
        }

        var modifiedSlice = sliceData

        // 1. Truncate binary data to sigDataOffset if signature is at end of binary
        if sigDataOffset < modifiedSlice.count {
            modifiedSlice = modifiedSlice.prefix(sigDataOffset)
        }

        // 2. Remove the LC_CODE_SIGNATURE command from load commands
        let loadCommandsEnd = headerSize + Int(sizeofcmds)
        let subsequentCmdsOffset = cmdOffset + sigCmdSize
        if subsequentCmdsOffset < loadCommandsEnd {
            let trailingCmds = modifiedSlice.subdata(in: subsequentCmdsOffset..<loadCommandsEnd)
            modifiedSlice.replaceSubrange(cmdOffset..<cmdOffset + trailingCmds.count, with: trailingCmds)
        }
        // Zero out the removed cmd space at end of load commands table
        let zeroPadding = Data(repeating: 0, count: sigCmdSize)
        modifiedSlice.replaceSubrange((loadCommandsEnd - sigCmdSize)..<loadCommandsEnd, with: zeroPadding)

        // 3. Update header ncmds and sizeofcmds
        ncmds -= 1
        sizeofcmds -= UInt32(sigCmdSize)
        let finalNcmds = swap ? ncmds.byteSwapped : ncmds
        let finalSizeofcmds = swap ? sizeofcmds.byteSwapped : sizeofcmds
        modifiedSlice.writeUInt32(finalNcmds, at: 16)
        modifiedSlice.writeUInt32(finalSizeofcmds, at: 20)

        return modifiedSlice
    }

    private static func removeSignatureFatBinary(binaryData: Data) throws -> Data {
        let is64 = (binaryData.readUInt32(at: 0) == CodeSigningConstants.FAT_MAGIC_64 ||
                    binaryData.readUInt32(at: 0) == CodeSigningConstants.FAT_CIGAM_64)
        let swap = (binaryData.readUInt32(at: 0) == CodeSigningConstants.FAT_CIGAM ||
                    binaryData.readUInt32(at: 0) == CodeSigningConstants.FAT_CIGAM_64)

        let nfatArch = Int(swap ? binaryData.readUInt32(at: 4).byteSwapped : binaryData.readUInt32(at: 4))
        let archHeaderSize = is64 ? 32 : 20
        var headerOffset = 8

        struct ArchInfo {
            var cputype: UInt32
            var cpusubtype: UInt32
            var alignPower: UInt32
            var unsignedData: Data
        }

        var archs: [ArchInfo] = []

        for _ in 0..<nfatArch {
            guard headerOffset + archHeaderSize <= binaryData.count else {
                throw CodeSignerError.invalidMachO("Truncated FAT header")
            }

            let cputype = swap ? binaryData.readUInt32(at: headerOffset).byteSwapped : binaryData.readUInt32(at: headerOffset)
            let cpusubtype = swap ? binaryData.readUInt32(at: headerOffset + 4).byteSwapped : binaryData.readUInt32(at: headerOffset + 4)
            let offset = Int(swap ? binaryData.readUInt32(at: headerOffset + 8).byteSwapped : binaryData.readUInt32(at: headerOffset + 8))
            let size = Int(swap ? binaryData.readUInt32(at: headerOffset + 12).byteSwapped : binaryData.readUInt32(at: headerOffset + 12))
            let align = swap ? binaryData.readUInt32(at: headerOffset + 16).byteSwapped : binaryData.readUInt32(at: headerOffset + 16)

            guard offset + size <= binaryData.count else {
                throw CodeSignerError.invalidMachO("Invalid slice offset in FAT binary")
            }

            let sliceData = binaryData.subdata(in: offset..<offset + size)
            let unsignedSlice = try removeSignatureThinBinary(sliceData: sliceData)

            archs.append(ArchInfo(
                cputype: cputype,
                cpusubtype: cpusubtype,
                alignPower: align,
                unsignedData: unsignedSlice
            ))

            headerOffset += archHeaderSize
        }

        var finalBinary = Data(count: 8 + nfatArch * archHeaderSize)
        finalBinary.writeUInt32BigEndian(is64 ? CodeSigningConstants.FAT_MAGIC_64 : CodeSigningConstants.FAT_MAGIC, at: 0)
        finalBinary.writeUInt32BigEndian(UInt32(nfatArch), at: 4)

        var currentOffset = finalBinary.count
        var archHeaderWriteOffset = 8

        for arch in archs {
            let alignment = 1 << Int(arch.alignPower)
            let remainder = currentOffset % alignment
            if remainder != 0 {
                let pad = alignment - remainder
                finalBinary.append(Data(repeating: 0, count: pad))
                currentOffset += pad
            }

            let sliceOffset = currentOffset
            let sliceSize = arch.unsignedData.count

            finalBinary.writeUInt32BigEndian(arch.cputype, at: archHeaderWriteOffset)
            finalBinary.writeUInt32BigEndian(arch.cpusubtype, at: archHeaderWriteOffset + 4)
            finalBinary.writeUInt32BigEndian(UInt32(sliceOffset), at: archHeaderWriteOffset + 8)
            finalBinary.writeUInt32BigEndian(UInt32(sliceSize), at: archHeaderWriteOffset + 12)
            finalBinary.writeUInt32BigEndian(arch.alignPower, at: archHeaderWriteOffset + 16)

            archHeaderWriteOffset += archHeaderSize
            finalBinary.append(arch.unsignedData)
            currentOffset += sliceSize
        }

        return finalBinary
    }
}
