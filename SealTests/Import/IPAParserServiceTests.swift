import Foundation
import Testing
import ZIPFoundation
@testable import Seal

struct IPAParserServiceTests {
    @Test
    func fillsMissingVersionsForOtherwiseValidIPA() throws {
        let url = try IPAArchiveFixture.make(apps: [
            .init(version: "", buildNumber: "")
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let result = try IPAParserService().parse(url: url)
        #expect(result.bundleIdentifier == "com.example.demo")
        #expect(result.version == "1.0")
        #expect(result.buildNumber == "1")
        #expect(result.importWarnings.contains(where: { $0.contains("版本信息") }))
    }

    @Test
    func parsesAppIconExtensionAndEntitlements() throws {
        let url = try IPAArchiveFixture.make(
            includeShareExtension: true,
            includeEntitlements: true
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let result = try IPAParserService().parse(url: url)

        #expect(result.name == "Demo")
        #expect(result.bundleIdentifier == "com.example.demo")
        #expect(result.version == "1.2.3")
        #expect(result.buildNumber == "45")
        #expect(result.fileSize > 0)
        #expect(result.iconData == Data("fixture-icon".utf8))
        #expect(result.extensions.count == 1)
        #expect(result.extensions.first?.kind == .share)
        #expect(result.entitlementKeys == [
            "aps-environment",
            "com.apple.security.application-groups"
        ])
    }

    @Test
    func preservesUTF8AppNamesAndArchivePaths() throws {
        let url = try IPAArchiveFixture.make(
            apps: [
                .init(
                    directoryName: "示例应用.app",
                    bundleIdentifier: "com.example.utf8",
                    name: "示例应用"
                )
            ]
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let result = try IPAParserService().parse(url: url)

        #expect(result.name == "示例应用")
        #expect(result.bundleIdentifier == "com.example.utf8")
    }

    @Test
    func importsUTF8ExecutablePathWhenZIPFlagIsMissing() throws {
        let url = try IPAArchiveFixture.make(apps: [
            .init(
                directoryName: "歌一刀.app",
                bundleIdentifier: "com.example.chinese",
                name: "歌一刀"
            )
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try IPAArchiveFixture.clearUTF8FilenameFlag(in: url)

        let result = try IPAParserService().parse(url: url)

        #expect(result.name == "歌一刀")
        #expect(result.bundleIdentifier == "com.example.chinese")
    }

    @Test
    func selectsArchiveDefaultWhenUTF8ArchiveIsUnavailable() throws {
        let url = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let defaultArchive = try Archive(url: url, accessMode: .read)

        #expect(IPAArchivePathPolicy.selectEncoding(
            utf8Archive: nil,
            defaultArchive: defaultArchive,
            maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        ) == .archiveDefault)
    }

    @Test
    func locatesMainExecutableFromInfoPlistInsteadOfAppFolderName() throws {
        let url = try IPAArchiveFixture.make(apps: [
            .init(directoryName: "ContainerName.app", name: "ActualExecutable")
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let result = try IPAParserService().parse(url: url)

        #expect(result.name == "ActualExecutable")
        #expect(result.importWarnings.contains("主二进制已加密（App Store 版本），需要砸壳后才能签名") == false)
    }

    @Test
    func warnsWhenIPAContainsAWatchTargetInsteadOfClaimingItWillBeRemoved() throws {
        let url = try IPAArchiveFixture.make(extraEntries: [
            ("Payload/Demo.app/Watch/WatchApp.app/Info.plist", Data())
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let result = try IPAParserService().parse(url: url)

        #expect(result.importWarnings.contains(
            "IPA 包含 Watch 或 App Clip 组件；加密 Watch 和免费账号不支持的 App Clip 可能从签名副本移除，其他不支持的组件会阻止签名"
        ))
    }

    @Test
    func rejectsArchiveWithoutAppInfo() throws {
        let url = try IPAArchiveFixture.make(includeInfo: false)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        assertFailure(code: "SEAL-IPA-101") {
            _ = try IPAParserService().parse(url: url)
        }
    }

    @Test
    func rejectsMalformedAppInfo() throws {
        let url = try IPAArchiveFixture.make(apps: [.init(malformedInfo: true)])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        assertFailure(code: "SEAL-IPA-102") {
            _ = try IPAParserService().parse(url: url)
        }
    }

    @Test
    func rejectsMultipleAppRoots() throws {
        let url = try IPAArchiveFixture.make(apps: [
            .init(),
            .init(directoryName: "Other.app", bundleIdentifier: "com.example.other")
        ])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        assertFailure(code: "SEAL-IPA-103") {
            _ = try IPAParserService().parse(url: url)
        }
    }

    @Test
    func rejectsUnsafeArchivePath() throws {
        let url = try IPAArchiveFixture.make(
            extraEntries: [("../outside", Data("unsafe".utf8))]
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        assertFailure(code: "SEAL-IPA-104") {
            _ = try IPAParserService().parse(url: url)
        }
    }

    @Test
    func rejectsNestedIPAWrapperBeforeReadingInnerArchive() throws {
        let url = try IPAArchiveFixture.make(
            apps: [], includeIcon: false,
            extraEntries: [("nested.ipa", Data("not-an-archive".utf8))]
        )
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        assertFailure(code: "SEAL-IPA-101b") {
            _ = try IPAParserService().parse(url: url)
        }
    }

    private func assertFailure(
        code: String,
        operation: () throws -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        do {
            try operation()
            Issue.record("Expected import to fail.", sourceLocation: sourceLocation)
        } catch let failure as ImportFailure {
            #expect(failure.code == code, sourceLocation: sourceLocation)
        } catch {
            Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation)
        }
    }
}

/// `isEncryptedMachOHeader` 的两条防呆判据：`cmdsize` 不前进会空转，
/// 非对齐的 `load(as:)` 会直接崩。两者都不报错、只在真机上表现为"导入卡死/闪退"，
/// 所以必须用纯函数字节级喂料钉住。
struct MachOEncryptionHeaderTests {
    /// 造一段 64 位 Mach-O 头部：`commands` 里每个元素是 (cmd, cmdsize, cryptid)。
    private func header(
        magic: UInt32 = 0xFEEDFACF,
        ncmds: UInt32,
        sizeofcmds: UInt32,
        commands: [(UInt32, UInt32, UInt32)] = []
    ) -> Data {
        var data = Data(capacity: 32 + commands.count * 24)
        func append(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        append(magic)          // magic
        append(0x0100000C)     // cputype (arm64)
        append(0)              // cpusubtype
        append(2)              // filetype = MH_EXECUTE
        append(ncmds)
        append(sizeofcmds)
        append(0)              // flags
        append(0)              // reserved
        for command in commands {
            append(command.0)      // cmd
            append(command.1)      // cmdsize
            append(0)              // cryptoff
            append(0)              // cryptsize
            append(command.2)      // cryptid
            append(0)              // pad
        }
        return data
    }

    @Test
    func shortHeaderIsNotEncrypted() {
        #expect(IPAParserService.isEncryptedMachOHeader(Data(repeating: 0, count: 8)) == false)
        #expect(IPAParserService.isEncryptedMachOHeader(Data()) == false)
    }

    @Test
    func detectsCryptidAndIgnoresZeroCryptid() {
        let encrypted = header(
            ncmds: 1,
            sizeofcmds: 24,
            commands: [(0x2C, 24, 1)]
        )
        #expect(IPAParserService.isEncryptedMachOHeader(encrypted), "cryptid=1 必须判为加密")

        let plain = header(
            ncmds: 1,
            sizeofcmds: 24,
            commands: [(0x2C, 24, 0)]
        )
        #expect(IPAParserService.isEncryptedMachOHeader(plain) == false)
    }

    /// `cmdsize == 0` ⇒ `offset` 永远不前进，而 `ncmds` 同样是包内自填值（这里给满 42 亿）。
    /// 修复前这里会空转到天荒地老；现在必须在第一条命令处直接放弃。
    @Test
    func zeroCmdsizeTerminatesInsteadOfSpinning() {
        let data = header(ncmds: .max, sizeofcmds: 4096, commands: [(0x2C, 0, 0)])
        let started = Date()
        let result = IPAParserService.isEncryptedMachOHeader(data)
        let elapsed = Date().timeIntervalSince(started)
        #expect(result == false)
        #expect(elapsed < 1, "cmdsize=0 时未立即退出，实际耗时 \(elapsed) 秒")
    }

    /// 非 4 对齐的 `cmdsize`（9）会让后续偏移变奇数 ⇒ `load(as:)` 当场崩。
    /// 这里同时验证它会**前进**并最终越界退出（不是空转）。
    @Test
    func misalignedCmdsizeNeitherCrashesNorSpins() {
        var commands: [(UInt32, UInt32, UInt32)] = []
        for _ in 0..<600 { commands.append((0x0B, 9, 0)) }
        let data = header(ncmds: .max, sizeofcmds: 4096, commands: commands)
        let started = Date()
        let result = IPAParserService.isEncryptedMachOHeader(data)
        #expect(result == false)
        #expect(Date().timeIntervalSince(started) < 1, "非对齐 cmdsize 未正常退出")
    }

    /// fat 包只读前 4KB 判不了各架构的 cryptid —— 目前明确**不下结论**（返回 false），
    /// 这条测试钉住现状，避免有人误以为 fat 也被检过。
    @Test
    func fatHeaderIsNotConcludedAsUnencryptedByContract() {
        let fat = header(magic: 0xCAFEBABE, ncmds: .max, sizeofcmds: 4096)
        #expect(IPAParserService.isEncryptedMachOHeader(fat) == false)
    }
}

struct IPAImportLayoutTests {
    private func makeArchive(_ paths: [String]) throws -> Archive {
        let archive = try Archive(data: Data(), accessMode: .create)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "Demo", "CFBundleIdentifier": "org.example.demo", "CFBundleName": "Example"],
            format: .binary, options: 0
        )
        for path in paths {
            let data = path.lowercased().hasSuffix("/info.plist") ? info : Data(repeating: 0, count: 32)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { offset, count in
                data.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        return archive
    }

    @Test(arguments: ["Payload/Demo.app/Info.plist", "payload/Demo.APP/info.PLIST",
                      "导出/Payload/Demo.app/Info.plist", "Folder/PAYLOAD/Demo.ApP/INFO.PLIST"])
    func downloadAndSigningReadTheSameLogicalPaths(manifest: String) throws {
        let root = manifest.split(separator: "/").dropLast().joined(separator: "/")
        let archive = try makeArchive([manifest, root + "/Demo", root + "/PlugIns/Share.appex/Info.plist",
                                       root + "/Assets/Image.PNG", root + "/Examples/demo.ipa",
                                       "__MACOSX/Payload/Ghost.app/Info.plist"])
        #expect(try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive))
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let paths = archive.map { encoding.path(for: $0) }
        #expect(paths.filter(IPAArchivePathPolicy.isMainInfoPlist) == ["Payload/Demo.app/Info.plist"])
        #expect(paths.contains("Payload/Demo.app/Demo"))
        #expect(paths.contains("Payload/Demo.app/PlugIns/Share.appex/Info.plist"))
        #expect(paths.contains("Payload/Demo.app/Assets/Image.PNG"))
        #expect(archive.first(where: { $0.path == manifest }) != nil)
    }

    @Test(arguments: ["Payload/Other.app/Info.plist", "Copy/Payload/Demo.app/Info.plist",
                      "../outside", "Payload/Demo.app/Demo", "Folder/payload/Demo.app/Demo"])
    func rejectsAmbiguityAndUnsafePaths(other: String) throws {
        let archive = try makeArchive(["Folder/payload/Demo.APP/Info.plist", "Folder/payload/Demo.APP/Demo", other])
        #expect(try !IPAArchivePathPolicy.canImportDownloadedIPA(in: archive))
    }

    @Test func parsesWrappedMixedCaseIPAWithoutRewritingSource() throws {
        let root = "Export/pAyLoAd/Demo.APP/"
        let archive = try makeArchive([root + "info.plist", root + "Demo", root + "PlugIns/Share.appex/Info.plist"])
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".ipa")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try #require(archive.data)
        try bytes.write(to: url)
        let parsed = try IPAParserService().parse(url: url)
        #expect(parsed.bundleIdentifier == "org.example.demo")
        #expect(parsed.extensions.count == 1)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func rejectsMixedStandardAndWrappedManifestsDuringLocalImport() throws {
        let archive = try makeArchive(["Payload/Demo.app/Info.plist", "Payload/Demo.app/Demo",
                                       "Export/Payload/Demo.app/info.plist", "Export/Payload/Demo.app/Demo"])
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".ipa")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try #require(archive.data)
        try bytes.write(to: url)
        do {
            _ = try IPAParserService().parse(url: url)
            Issue.record("Mixed main app roots must not be merged")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-IPA-103")
        }
    }

    @Test func doesNotGuessExecutableOrSearchArbitrarySubfolders() throws {
        let missing = try makeArchive(["folder/Payload/Demo.app/info.plist", "folder/Payload/Demo.app/demo"])
        #expect(try !IPAArchivePathPolicy.canImportDownloadedIPA(in: missing))
        let deep = try makeArchive(["a/b/Payload/Demo.app/Info.plist", "a/b/Payload/Demo.app/Demo"])
        #expect(try !IPAArchivePathPolicy.canImportDownloadedIPA(in: deep))
        let wrapper = try makeArchive(["__MACOSX/._copy.ipa", "download.ipa"])
        #expect(try IPAArchivePathPolicy.canImportDownloadedIPA(in: wrapper))
    }
}
