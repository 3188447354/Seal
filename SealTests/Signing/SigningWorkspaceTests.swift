import Foundation
import Testing
import ZIPFoundation
import AltSign
import SideSign
import CodeSignKit
@testable import Seal

struct SigningWorkspaceTests {
    @Test
    func pluginQueueKeepsSigningDraftsSeparate() {
        var app = AppRecord(originalBundleIdentifier: "org.test.demo", name: "Demo", version: "1",
                            buildNumber: "1", size: 1, state: .imported, ipaRelativePath: "Original.ipa",
                            certificateBundleIDDraft: "org.test.cert", importedAt: Date())
        #expect(app.pluginImportTarget == "org.test.cert")
        app.preferredBundleIdentifier = "org.test.apple"
        #expect(app.pluginImportTarget == nil)
        app.certificateBundleIDDraft = nil
        #expect(app.pluginImportTarget == "org.test.apple")
    }

    @Test
    func installedShareUsesCommittedCertificateIdentifierAndRequiresSource() throws {
        var app = AppRecord(
            originalBundleIdentifier: "test.original", mappedBundleIdentifier: "test.installed",
            name: "Example", version: "1", buildNumber: "1", size: 1, state: .installed,
            capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
            ipaRelativePath: "Apps/example/Original.ipa",
            preferredBundleIdentifier: "test.apple", certificateBundleIDDraft: "test.draft", importedAt: Date()
        )
        let certificate = try #require(IPAExportService.Request(app: app))
        #expect(certificate.exportBundleIdentifier == "test.installed")
        app.accountID = UUID()
        app.mappedBundleIdentifier = "test.apple.TEAM"
        let account = try #require(IPAExportService.Request(app: app))
        #expect(account.exportBundleIdentifier == "test.apple")
        app.needsIPAImport = true
        #expect(IPAExportService.Request(app: app) == nil)
    }

    @Test
    func pluginPickerCopiesKeepFilesAndPackageContents() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SealPickerTest-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let payload = Data([1, 2, 3])
        var sources: [URL] = []
        for name in ["Example.deb", "Example.dylib", "Example.zip"] {
            let url = root.appendingPathComponent(name)
            try payload.write(to: url)
            sources.append(url)
        }
        for name in ["Example.framework", "Example.bundle"] {
            let url = root.appendingPathComponent(name)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try payload.write(to: url.appendingPathComponent("payload"))
            sources.append(url)
        }
        let copies = try SealPickedFileCopy.stageCopies(sources)
        defer { copies.forEach { SealPickedFileCopy.discard(at: $0) } }
        #expect(copies.count == sources.count)
        for (source, copy) in zip(sources, copies) {
            #expect(fm.fileExists(atPath: source.path))
            #expect(SealPickedFileCopy.owns(copy))
            let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let data = try Data(contentsOf: isDirectory ? copy.appendingPathComponent("payload") : copy)
            #expect(data == payload)
        }
    }

    @Test
    func extractsOnePluginAsFileAndMultiplePluginsAsZip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Source.ipa")
        let first = directory.appendingPathComponent("First.dylib")
        let second = directory.appendingPathComponent("Second.deb")
        for url in [source, first, second] { try Data([1, 2, 3]).write(to: url) }

        let single = try IPAPluginEdit.exportSelection(paths: [], files: [first], from: source)
        #expect(single.url.lastPathComponent == first.lastPathComponent)
        #expect(try Data(contentsOf: single.url) == Data([1, 2, 3]))

        let batch = try IPAPluginEdit.exportSelection(paths: [], files: [first, second], from: source)
        #expect(batch.url.pathExtension == "zip")
        let archive = try Archive(url: batch.url, accessMode: .read)
        #expect(Set(archive.filter { $0.type == .file }.map(\.path)) == ["First.dylib", "Second.deb"])
        withExtendedLifetime(batch) {
            #expect(FileManager.default.fileExists(atPath: batch.url.path))
        }
    }

    @Test
    func appendedLoadsFindPluginWithoutInstallNameOrReferenceIPA() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = root.appendingPathComponent("Fixture.ipa")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func load(_ path: String) -> Data {
            let bytes = Data(path.utf8) + Data([0])
            let length = (24 + bytes.count + 3) & ~3
            return word(0xc) + word(UInt32(length)) + word(24) + Data(count: 12)
                + bytes + Data(count: length - 24 - bytes.count)
        }
        func machO(_ kind: UInt32, commands: [Data]) -> Data {
            let bytes = commands.reduce(into: Data()) { $0.append($1) }
            let header: [UInt32] = [0xfeedfacf, 0x0100000c, 0, kind, UInt32(commands.count), UInt32(bytes.count), 0, 0]
            return header.reduce(into: Data()) { $0.append(word($1)) } + bytes
        }
        let original = "Frameworks/Original.dylib"
        let plugin = "Extras/InjectedUI.dylib"
        let binary = machO(2, commands: [load("@executable_path/" + original),
                                          word(0x1d) + word(16) + Data(count: 8),
                                          load("@executable_path/" + plugin)])
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Fixture"],
                                                       format: .binary, options: 0)
        for (path, data) in [("Info.plist", plist), ("Fixture", binary),
                             (original, machO(6, commands: [])), (plugin, machO(6, commands: []))] {
            try archive.addEntry(with: "Payload/Fixture.app/" + path, type: .file, uncompressedSize: Int64(data.count)) {
                position, count in data.subdata(in: Int(position)..<(Int(position) + count))
            }
        }
        #expect(try IPAPluginEdit.injectedInventory(ipa: archiveURL).map(\.path) == [plugin])

        let app = root.appendingPathComponent("Fixture.app")
        let pluginURL = app.appendingPathComponent(plugin)
        try FileManager.default.createDirectory(at: pluginURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try plist.write(to: app.appendingPathComponent("Info.plist"))
        try machO(6, commands: []).write(to: pluginURL)
        let executable = app.appendingPathComponent("Fixture")
        let loadPlugin = load("@executable_path/" + plugin)
        let signature = word(0x1d) + word(16) + Data(count: 8)
        let dyldInfo = word(0x80000022) + word(48) + Data(count: 40)
        var boundInfo = dyldInfo
        let offset = 32 + dyldInfo.count + signature.count + loadPlugin.count
        boundInfo.replaceSubrange(16..<24, with: word(UInt32(offset)) + word(2))
        try (machO(2, commands: [boundInfo, signature, loadPlugin]) + Data([0x11, 0])).write(to: executable)
        do {
            try IPAPluginEdit.removeLibraries([plugin], from: app)
            Issue.record("不能移除仍被绑定的外部插件")
        } catch let failure as ImportFailure {
            #expect(failure.reason.contains("InjectedUI.dylib"))
        }
        #expect(FileManager.default.fileExists(atPath: pluginURL.path))
        // A later signing tool may move LC_CODE_SIGNATURE after the injected load.
        // An exported symbol's ordinal must also prevent unsafe removal.
        var reexportInfo = dyldInfo
        let trie = Data([3, 0x08, 1, 0, 0])
        reexportInfo.replaceSubrange(40..<48, with: word(UInt32(offset)) + word(UInt32(trie.count)))
        try (machO(2, commands: [reexportInfo, loadPlugin, signature]) + trie).write(to: executable)
        #expect(throws: ImportFailure.self) { try IPAPluginEdit.removeLibraries([plugin], from: app) }
        #expect(FileManager.default.fileExists(atPath: pluginURL.path))

        // A chained weak lookup can use another image. Only block if the removed
        // library can actually provide that symbol, or a numbered load would change.
        let symbol = Data("_fixtureWeak\0".utf8)
        let export = Data([0, 1]) + symbol + Data([16, 2, 4, 0, 0])
        let exportCommand = word(0x80000033) + word(16) + word(48) + word(UInt32(export.count))
        var weakProvider = machO(6, commands: [exportCommand]) + export
        weakProvider.replaceSubrange(24..<28, with: word(0x8000))
        try weakProvider.write(to: pluginURL)

        func chainedHost(ordinal: UInt32, symbol: Data) -> Data {
            let fixups = [0, 0, 28, 32, 1, 1, 0, ordinal].reduce(into: Data()) { $0.append(word($1)) } + symbol
            let command = word(0x80000034) + word(16) + word(UInt32(48 + loadPlugin.count))
                + word(UInt32(fixups.count))
            return machO(2, commands: [command, loadPlugin]) + fixups
        }
        try chainedHost(ordinal: 0xfd, symbol: symbol).write(to: executable)
        #expect(throws: ImportFailure.self) { try IPAPluginEdit.removeLibraries([plugin], from: app) }
        #expect(FileManager.default.fileExists(atPath: pluginURL.path))

        try chainedHost(ordinal: 0xfd, symbol: Data("_differentWeak\0".utf8)).write(to: executable)
        try IPAPluginEdit.removeLibraries([plugin], from: app)
        #expect(!FileManager.default.fileExists(atPath: pluginURL.path))
        #expect(try IPAPluginMachO.hostLoads(at: executable).isEmpty)

    }

    @Test
    func arm64ExecutableSupportsVersionedArm64ePluginOnPointerAuthenticationHardware() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        func slice(_ subtype: UInt32, fileType: UInt32) throws -> IPAPluginMachO.Slice {
            let header: [UInt32] = [0xfeedfacf, 0x0100000c, subtype, fileType, 0, 0, 0, 0]
            let binary = header.reduce(into: Data()) { bytes, word in
                withUnsafeBytes(of: word.littleEndian) { bytes.append(contentsOf: $0) }
            }
            try binary.write(to: file)
            return try #require(IPAPluginMachO.read(file, fileType: UInt64(fileType)).first)
        }

        for subtype: UInt32 in [0, 1] {
            let executable = try slice(subtype, fileType: 2)
            let plain = try slice(0, fileType: 6)
            let versioned = try slice(0x8000_0002, fileType: 6)
            #expect(IPAPluginMachO.matchesArchitecture(plain, executable: executable, supportsPointerAuthentication: false))
            #expect(IPAPluginMachO.matchesArchitecture(versioned, executable: executable, supportsPointerAuthentication: true))
            #expect(!IPAPluginMachO.matchesArchitecture(versioned, executable: executable, supportsPointerAuthentication: false))

            for unsupported: UInt32 in [2, 0xc000_0002] {
                let library = try slice(unsupported, fileType: 6)
                #expect(!IPAPluginMachO.matchesArchitecture(library, executable: executable, supportsPointerAuthentication: true))
            }
        }
    }

    @Test
    func preflightChecksFatHostWhenItsDeviceSliceIsBeyondTheArchivePrefix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        func words(_ values: [UInt32], bigEndian: Bool = false) -> Data {
            values.reduce(into: Data()) { data, value in
                var field = bigEndian ? value.bigEndian : value.littleEndian
                withUnsafeBytes(of: &field) { data.append(contentsOf: $0) }
            }
        }
        let offset = 1024 * 1024
        let header = words([0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0])
        let fatHeader = words([0xcafebabe, 1, 0x0100000c, 0, UInt32(offset), UInt32(header.count), 14], bigEndian: true)
        let host = fatHeader + Data(count: offset - fatHeader.count) + header
        let ipa = root.appendingPathComponent("FatHost.ipa")
        let archive = try Archive(url: ipa, accessMode: .create)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Host"], format: .binary, options: 0)
        for (path, bytes) in [("Info.plist", info), ("Host", host)] {
            try archive.addEntry(with: "Payload/Host.app/" + path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        let incompatible = root.appendingPathComponent("Plugin.dylib")
        try words([0xfeedfacf, 0x0100000c, 2, 6, 0, 0, 0, 0]).write(to: incompatible)
        #expect(throws: ImportFailure.self) { try IPAPluginEdit.preflightImports([incompatible], appIPA: ipa) }
    }

    @Test
    func dependencyOnlyNeedsToMatchThePluginSlicesThatReferenceIt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Fixture.app")
        let framework = app.appendingPathComponent("Frameworks/Renderer.framework")
        try fm.createDirectory(at: framework, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func binary(_ subtype: UInt32, _ type: UInt32, commands: [Data] = []) -> Data {
            let body = commands.reduce(into: Data()) { $0.append($1) }
            let fields: [UInt32] = [0xfeedfacf, 0x0100000c, subtype, type, UInt32(commands.count), UInt32(body.count), 0, 0]
            return fields.reduce(into: Data()) { data, value in
                withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
            } + body + Data(count: 256)
        }
        func info(_ executable: String, at directory: URL) throws {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": executable], format: .binary, options: 0)
                .write(to: directory.appendingPathComponent("Info.plist"))
        }
        try info("Fixture", at: app)
        try info("Renderer", at: framework)
        try binary(0, 2).write(to: app.appendingPathComponent("Fixture"))
        try binary(2, 6).write(to: framework.appendingPathComponent("Renderer"))
        let dependency = app.appendingPathComponent("Frameworks/LegacyDependency.dylib")
        try binary(2, 6).write(to: dependency)
        let regular = binary(0, 6)
        let legacy = binary(2, 6, commands: [IPAPluginMachO.loadCommand("@rpath/LegacyDependency.dylib")])
        let offsets = (first: 4096, second: 8192)
        let fields: [UInt32] = [0xcafebabe, 2,
            0x0100000c, 0, UInt32(offsets.first), UInt32(regular.count), 12,
            0x0100000c, 2, UInt32(offsets.second), UInt32(legacy.count), 12]
        var fat = fields.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        fat.append(Data(count: offsets.first - fat.count))
        fat.append(regular)
        fat.append(Data(count: offsets.second - fat.count))
        fat.append(legacy)

        let filters = try PropertyListSerialization.data(
            fromPropertyList: ["Filter": ["Executables": ["Fixture", "Renderer"]]], format: .binary, options: 0
        )
        let package = root.appendingPathComponent("Universal.zip")
        let zip = try Archive(url: package, accessMode: .create)
        for (path, bytes) in [("Effect.dylib", fat), ("Effect.plist", filters)] {
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, length in
                bytes.subdata(in: Int(offset)..<(Int(offset) + length))
            }
        }
        try IPAPluginEdit.applyAdditions([try IPAPluginEdit.importing(package)], to: app)
        let library = app.appendingPathComponent("Frameworks/SealPlugins/Universal.zip.sealplugin/Effect.dylib")
        let slices = try IPAPluginMachO.read(library)
        #expect(slices.first { $0.subtype == 0 }?.commands.compactMap(IPAPluginMachO.libraryPath).isEmpty == true)
        #expect(slices.first { $0.subtype == 2 }?.commands.compactMap(IPAPluginMachO.libraryPath)
            == ["@loader_path/../../LegacyDependency.dylib"])
    }

    @Test
    func pluginPreflightAndBatchUseActualHostAndDependencyArchitectures() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = directory.appendingPathComponent("Payload")
        let app = payload.appendingPathComponent("Demo.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }

        func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func load(_ path: String, kind: UInt32 = 0xc) -> Data {
            let bytes = Data(path.utf8) + Data([0])
            let length = (24 + bytes.count + 7) & ~7
            return word(kind) + word(UInt32(length)) + word(24) + Data(count: 12)
                + bytes + Data(count: length - 24 - bytes.count)
        }
        func binary(_ type: UInt32, subtype: UInt32 = 0, loads: [Data] = []) -> Data {
            let body = loads.reduce(into: Data()) { $0.append($1) }
            let header: [UInt32] = [0xfeedfacf, 0x0100000c, subtype, type, UInt32(loads.count), UInt32(body.count), 0, 0]
            return header.reduce(into: Data()) { $0.append(word($1)) } + body + Data(count: 4096)
        }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "Demo", "CFBundleIdentifier": "example.demo"],
            format: .binary, options: 0
        )
        try info.write(to: app.appendingPathComponent("Info.plist"))
        try binary(2).write(to: app.appendingPathComponent("Demo"))
        let source = directory.appendingPathComponent("App.ipa")
        try fm.zipItem(at: payload, to: source)

        let arm64e = directory.appendingPathComponent("Arm64e.dylib")
        try binary(6, subtype: 2).write(to: arm64e)
        do {
            try IPAPluginEdit.preflightImports([arm64e], appIPA: source)
            Issue.record("应在添加时识别只有旧版 arm64e ABI 的插件")
        } catch let failure as ImportFailure {
            #expect(failure.reason.contains("arm64e"))
            #expect(failure.reason.contains("Demo"))
        }

        let dependency = "libSealFixtureSupport.dylib"
        let plugin = directory.appendingPathComponent("外观.dylib")
        try binary(6, loads: [
            load("/usr/lib/" + dependency),
            load("/usr/lib/libSystem.B.dylib"),
            load("@rpath/libswiftCore.dylib"),
            load("@rpath/libSealOptionalFixture.dylib", kind: 0x80000018)
        ]).write(to: plugin)
        let provider = directory.appendingPathComponent("RenamedSupport.dylib")
        let providerID = load("/usr/lib/" + dependency, kind: 0xd)
        try binary(6, subtype: 2, loads: [providerID]).write(to: provider)
        #expect(throws: ImportFailure.self) {
            try IPAPluginEdit.applyAdditions([.add(plugin), .add(provider)], to: app)
        }
        try binary(6, loads: [providerID]).write(to: provider)
        try IPAPluginEdit.applyAdditions([.add(plugin), .add(provider)], to: app)
        let group = "Frameworks/SealPlugins/外观.dylib.sealplugin"
        let stored = try Data(contentsOf: app.appendingPathComponent(group).appendingPathComponent(plugin.lastPathComponent))
        #expect(stored.range(of: Data("@loader_path/../RenamedSupport.dylib.sealplugin/RenamedSupport.dylib".utf8)) != nil)
        #expect(stored.range(of: Data("@rpath/libSealOptionalFixture.dylib".utf8)) != nil)

        let dependencyIPA = directory.appendingPathComponent("WithDependencies.ipa")
        try fm.zipItem(at: payload, to: dependencyIPA)
        let exported = try IPAPluginEdit.exportSelection(paths: [group], files: [], from: dependencyIPA)
        let roundTrip = try DebPluginPackage(source: exported.url)
        #expect(Set(roundTrip.files.map(\.lastPathComponent)) == [plugin.lastPathComponent, provider.lastPathComponent])

        let runtime = "Frameworks/SealPluginRuntime/libellekit.dylib"
        let license = "Frameworks/SealPluginRuntime/ElleKit-LICENSE.txt"
        #expect(!fm.fileExists(atPath: app.appendingPathComponent(runtime).path))
        let firstConsumer = directory.appendingPathComponent("NeedsElleKit.dylib")
        let secondConsumer = directory.appendingPathComponent("NeedsSubstrate.dylib")
        try binary(6, loads: [load("/var/jb/usr/lib/libellekit.dylib")]).write(to: firstConsumer)
        try binary(6, loads: [load("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate")]).write(to: secondConsumer)
        try IPAPluginEdit.applyAdditions([.add(firstConsumer), .add(secondConsumer)], to: app)
        let runtimeInventory = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [])
        #expect(runtimeInventory.managedComponents.contains(runtime))
        #expect(runtimeInventory.managedComponents.contains(license))
        #expect(runtimeInventory.managedLoads.filter { $0.library == runtime }.count == 2)
        #expect(!runtimeInventory.plugins.contains(runtime))
        let firstGroup = "Frameworks/SealPlugins/NeedsElleKit.dylib.sealplugin"
        let secondGroup = "Frameworks/SealPlugins/NeedsSubstrate.dylib.sealplugin"
        try IPAPluginEdit.removeLibraries([firstGroup], from: app)
        #expect(fm.fileExists(atPath: app.appendingPathComponent(runtime).path))
        try IPAPluginEdit.removeLibraries([secondGroup], from: app)
        #expect(!fm.fileExists(atPath: app.appendingPathComponent(runtime).path))
        #expect(!fm.fileExists(atPath: app.appendingPathComponent(license).path))
    }

    @Test
    func bundledSwiftLibrariesAreNotPluginsButMissingRuntimeStopsSigning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "Demo"], format: .binary, options: 0
        )
        func word(_ value: UInt32, bigEndian: Bool = false) -> Data {
            withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) { Data($0) }
        }
        func executable(_ references: [String], armv7: Bool = false) -> Data {
            let commands = references.reduce(into: Data()) { commands, path in
                let bytes = Data(path.utf8) + Data([0])
                let size = (24 + bytes.count + 7) & ~7
                commands += word(0xc) + word(UInt32(size)) + word(24) + Data(count: 12)
                    + bytes + Data(count: size - 24 - bytes.count)
            }
            var header = Data()
            for field: UInt32 in [armv7 ? 0xfeedface : 0xfeedfacf, armv7 ? 12 : 0x0100000c,
                                  armv7 ? 9 : 0, 2, UInt32(references.count), UInt32(commands.count), 0] {
                header += word(field)
            }
            if !armv7 { header += word(0) }
            return header + commands
        }
        func archive(
            _ name: String, references: [String], libraries: [String], arm64Offset: Int? = nil
        ) throws -> URL {
            let url = root.appendingPathComponent(name + ".ipa")
            let archive = try Archive(url: url, accessMode: .create)
            var binary = executable(references)
            if let arm64Offset {
                let armv7 = executable(["@executable_path/LegacyOnly.dylib"], armv7: true)
                let armv7Offset = 4096
                let header: [UInt32] = [0xcafebabe, 2,
                    12, 9, UInt32(armv7Offset), UInt32(armv7.count), 12,
                    0x0100000c, 0, UInt32(arm64Offset), UInt32(binary.count), 12]
                let fatHeader = header.reduce(into: Data()) { $0 += word($1, bigEndian: true) }
                binary = fatHeader + Data(count: armv7Offset - fatHeader.count) + armv7
                    + Data(count: arm64Offset - armv7Offset - armv7.count) + binary
            }
            let files = [("Info.plist", info), ("Demo", binary)]
                + libraries.map { ($0, Data([0])) }
            for (path, bytes) in files {
                try archive.addEntry(with: "Payload/Demo.app/" + path, type: .file, uncompressedSize: Int64(bytes.count)) {
                    position, count in bytes.subdata(in: Int(position)..<(Int(position) + count))
                }
            }
            return url
        }
        let names = ["libswift_Concurrency.dylib", "libswiftCore.dylib"]
        let original = try archive("original", references: names.map { "@executable_path/" + $0 }
            + ["@executable_path/Effect.dylib"], libraries: names + ["Effect.dylib"])
        for arm64Offset in [8192, 1024 * 1024] {
            let fat = try archive("fat-\(arm64Offset)", references: ["@executable_path/Effect.dylib"],
                                  libraries: ["Effect.dylib", "LegacyOnly.dylib"], arm64Offset: arm64Offset)
            #expect(try IPAPluginEdit.list(in: fat) == ["Effect.dylib"])
        }

        let group = "Frameworks/SealPlugins/Effects.zip.sealplugin/"
        let first = group + "First.dylib"
        let second = group + "Second.dylib"
        let completeGroup = try archive("complete-group", references: ["@executable_path/" + first,
                                    "@executable_path/" + second], libraries: [first, second])
        let incompleteGroup = try archive("incomplete-group", references: ["@executable_path/" + first],
                                          libraries: [first])
        do {
            _ = try IPAPluginEdit.validateSignedArtifact(sourceIPA: completeGroup, signedIPA: incompleteGroup)
            Issue.record("应拦截丢失了单个组件的插件组")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-PLUGIN-003")
            #expect(failure.reason.contains("Second.dylib"))
        }

        let moved = try archive("moved", references: (names + ["Effect.dylib"]).map { "@rpath/" + $0 },
                                libraries: (names + ["Effect.dylib"]).map { "Frameworks/" + $0 })
        #expect(try IPAPluginEdit.list(in: original) == ["Effect.dylib"])
        #expect(try IPAPluginEdit.list(in: moved) == ["Frameworks/Effect.dylib"])

        let dropped = try archive("dropped", references: (names + ["Effect.dylib"]).map { "@rpath/" + $0 },
                                  libraries: ["Frameworks/libswiftCore.dylib", "Frameworks/Effect.dylib"])
        do {
            _ = try IPAPluginEdit.validateSignedArtifact(sourceIPA: original, signedIPA: dropped)
            Issue.record("应拦截缺失的 Swift 运行库")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-PLUGIN-003")
            #expect(failure.reason.contains("libswift_concurrency.dylib"))
        }

        // Retaining the file without retaining its load command is also a loss.
        let unreferenced = try archive("unreferenced", references: ["@rpath/libswiftCore.dylib", "@rpath/Effect.dylib"],
                                      libraries: (names + ["Effect.dylib"]).map { "Frameworks/" + $0 })
        do {
            _ = try IPAPluginEdit.validateSignedArtifact(sourceIPA: original, signedIPA: unreferenced)
            Issue.record("应拦截缺失的 Swift 运行库加载引用")
        } catch let failure as ImportFailure {
            #expect(failure.reason.contains("libswift_concurrency.dylib"))
        }
    }

    @Test
    func corruptPluginFilterCannotBecomeAnUnrestrictedLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func archive(_ name: String, _ filter: String) throws -> URL {
            let url = root.appendingPathComponent(name + ".zip")
            let zip = try Archive(url: url, accessMode: .create)
            for file in ["Demo.dylib", filter] {
                try zip.addEntry(with: file, type: .file, uncompressedSize: Int64(3)) { _, count in
                    Data(repeating: 0, count: count)
                }
            }
            return url
        }
        _ = try DebPluginPackage(source: archive("Unrelated", "Other.plist"))
        let damaged = try archive("Damaged", "demo.DYLIB.plist")
        #expect(throws: ImportFailure.self) { _ = try DebPluginPackage(source: damaged) }
        #expect(throws: ImportFailure.self) { _ = try DebPluginPackage.Filter.targets([42]) }
    }

    @Test(arguments: ["ALTBundleID", "ALTBundleIdentifier"])
    func pluginTargetsSurviveResigningAndExcludeUnrelatedLibraries(key: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = root.appendingPathComponent("Payload")
        let app = payload.appendingPathComponent("Demo.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
        func binary(_ kind: UInt32) -> Data {
            let words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, kind, 0, 0, 0, 0]
            return words.withUnsafeBytes { Data($0) } + Data(count: 4096)
        }
        let info = app.appendingPathComponent("Info.plist")
        try plist(["CFBundleExecutable": "Runner", "CFBundleIdentifier": "org.clone.demo",
                   key: "org.test.original"]).write(to: info)
        try binary(2).write(to: app.appendingPathComponent("Runner"))
        let ipa = root.appendingPathComponent("Demo.ipa")
        try fm.zipItem(at: payload, to: ipa)
        func package(_ name: String, matching: Bool) throws -> URL {
            let url = root.appendingPathComponent(name + ".zip")
            let archive = try Archive(url: url, accessMode: .create)
            var entries: [(String, Data)] = [
                ("Other.dylib", binary(6)),
                ("Other.plist", try plist(["Filter": ["Executables": ["OtherHost", "AnotherHost"]]])),
                ("Helper.dylib", binary(6))
            ]
            if matching {
                entries += [
                    ("Original.dylib", binary(6)),
                    ("Original.plist", try plist(["Filter": ["Bundles": " org.test.original "]])),
                    ("RunnerEffect.dylib", binary(6)),
                    ("RunnerEffect.dylib.plist", try plist(["Filter": ["Executables": [" Other ", " runner "]]]))
                ]
            }
            for (path, bytes) in entries {
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                    bytes.subdata(in: Int(offset)..<(Int(offset) + count))
                }
            }
            return url
        }
        let unrelated = try package("Wrong", matching: false)
        do {
            try IPAPluginEdit.preflightImports([unrelated], appIPA: ipa)
            Issue.record("无目标的辅助库不能代替插件匹配当前应用")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-PLUGIN-004")
            #expect(failure.reason.contains("OtherHost"))
            #expect(failure.reason.contains("AnotherHost"))
            #expect(failure.reason.contains("Runner"))
        }
        let mixed = try package("Mixed", matching: true)
        try IPAPluginEdit.preflightImports([mixed], appIPA: ipa, targetBundleIdentifier: "org.new.demo")
        try plist(["CFBundleExecutable": "Runner", "CFBundleIdentifier": "org.new.demo",
                   key: "org.test.original"]).write(to: info)
        try IPAPluginEdit.applyAdditions([try IPAPluginEdit.importing(mixed)], to: app,
                                        targetBundleIdentifier: "org.new.demo", originalBundleIdentifier: "org.clone.demo")
        let result = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [], expectedAdditions: ["Mixed.zip"])
        let names = Set(result.managedLoads.map { ($0.library as NSString).lastPathComponent })
        #expect(names == ["Original.dylib", "RunnerEffect.dylib", "Helper.dylib"])
        let path = "Frameworks/SealPlugins/Mixed.zip.sealplugin"
        let original = app.appendingPathComponent(path + "/Original.dylib")
        let before = try Data(contentsOf: original)
        let wrong = try IPAPluginEdit.importing(unrelated)
        #expect(throws: ImportFailure.self) {
            try IPAPluginEdit.replace(path, with: wrong).apply(to: app)
        }
        #expect(try Data(contentsOf: original) == before)
        try IPAPluginEdit.replace(path, with: try IPAPluginEdit.importing(mixed)).apply(to: app)
        let replaced = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [], expectedAdditions: ["Mixed.zip"])
        #expect(Set(replaced.managedLoads.map { ($0.library as NSString).lastPathComponent }) == names)
        let files = try fm.subpathsOfDirectory(atPath: app.path)
        #expect(!files.contains { $0.hasSuffix("/Other.dylib") || $0.hasSuffix("/Other.plist") })
    }

    @Test
    func routesEachPluginComponentAndVerifiesAndRemovesItsActualLoads() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = root.appendingPathComponent("Payload")
        let app = payload.appendingPathComponent("Demo.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func plist(_ values: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        }
        func binary(_ type: UInt32, subtype: UInt32 = 0) -> Data {
            let header: [UInt32] = [0xfeedfacf, 0x0100000c, subtype, type, 0, 0, 0, 0]
            return header.reduce(into: Data()) { result, value in
                var word = value.littleEndian
                result.append(withUnsafeBytes(of: &word) { Data($0) })
            } + Data(count: 4096)
        }
        let main = "Demo"
        let notification = "PlugIns/Notify.appex/Notify"
        let framework = "Renderer.framework/Renderer"
        for (path, identifier, kind, subtype): (String, String, UInt32, UInt32) in [
            (main, "example.demo", 2, 0),
            (notification, "example.demo.notify", 2, 2),
            (framework, "example.demo.renderer", 6, 0)
        ] {
            let url = app.appendingPathComponent(path)
            let folder = url.deletingLastPathComponent()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try plist(["CFBundleExecutable": url.lastPathComponent, "CFBundleIdentifier": identifier])
                .write(to: folder.appendingPathComponent("Info.plist"))
            try binary(kind, subtype: subtype).write(to: url)
        }

        let sourceIPA = root.appendingPathComponent("Original.ipa")
        try fm.zipItem(at: payload, to: sourceIPA)
        let packageURL = root.appendingPathComponent("Effects.zip")
        let archive = try Archive(url: packageURL, accessMode: .create)
        let files: [(String, Data)] = [
            ("MainEffect.dylib", binary(6)),
            ("NotifyEffect.dylib", binary(6, subtype: 2)),
            ("RendererEffect.dylib", binary(6)),
            ("MainEffect.plist", try plist(["Filter": ["Bundles": ["example.demo"]]])),
            ("NotifyEffect.plist", try plist(["Filter": ["Bundles": ["example.changed.notify"]]])),
            ("RendererEffect.plist", try plist(["Filter": ["Executables": ["Renderer"]]])),
            ("Effects.bundle/message.txt", Data("fixture".utf8))
        ]
        for (path, bytes) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        try IPAPluginEdit.preflightImports([packageURL], appIPA: sourceIPA, targetBundleIdentifier: "example.changed")
        let plugin = try IPAPluginEdit.importing(packageURL)
        try IPAPluginEdit.applyAdditions([plugin], to: app, targetBundleIdentifier: "example.changed")
        let group = "Frameworks/SealPlugins/Effects.zip.sealplugin"
        let inventory = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [], expectedAdditions: ["Effects.zip"])
        #expect(inventory.plugins == [group])
        #expect(inventory.managedLoads == [
            IPAPluginLoad(host: main, library: group + "/MainEffect.dylib"),
            IPAPluginLoad(host: notification, library: group + "/NotifyEffect.dylib"),
            IPAPluginLoad(host: framework, library: group + "/RendererEffect.dylib")
        ])
        #expect(inventory.managedComponents.contains(group + "/Effects.bundle/message.txt"))

        let editedIPA = root.appendingPathComponent("Edited.ipa")
        try fm.zipItem(at: payload, to: editedIPA)
        #expect(try IPAPluginEdit.list(in: editedIPA) == [group])
        #expect(try IPAPluginEdit.injectedInventory(ipa: editedIPA).map(\.path) == [group])
        let extracted = try IPAPluginEdit.exportSelection(paths: [group], files: [], from: editedIPA)
        let recovered = try DebPluginPackage(source: extracted.url)
        #expect(Set(recovered.filters.map(\.basename)) == ["MainEffect", "NotifyEffect", "RendererEffect"])
        #expect(recovered.files.contains { $0.lastPathComponent == "Effects.bundle" })

        // A filesystem-only check would miss the lost load command.
        try binary(2, subtype: 2).write(to: app.appendingPathComponent(notification))
        let alteredIPA = root.appendingPathComponent("LostLoad.ipa")
        try fm.zipItem(at: payload, to: alteredIPA)
        #expect(try IPAPluginEdit.list(in: alteredIPA).isEmpty)
        #expect(throws: ImportFailure.self) {
            try IPAPluginEdit.validateSignedArtifact(expected: inventory, signedIPA: alteredIPA)
        }

        let frameworkDestination = "Frameworks/" + framework
        try fm.moveItem(at: app.appendingPathComponent("Renderer.framework"),
                        to: app.appendingPathComponent("Frameworks/Renderer.framework"))
        try IPAPluginEdit.rebaseManagedLoads(in: app, movedItem: "Renderer.framework")
        // The extension load was removed in the negative check above. Confirm the moved framework's
        // load itself is discoverable, then remove the entire group and verify every host is clean.
        let frameworkBytes = try Data(contentsOf: app.appendingPathComponent(frameworkDestination))
        #expect(frameworkBytes.range(of: Data("@loader_path/../SealPlugins/".utf8)) != nil)
        try IPAPluginEdit.removeLibraries([group], from: app)
        #expect(!fm.fileExists(atPath: app.appendingPathComponent(group).path))
        let remaining = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [])
        #expect(remaining.managedLoads.isEmpty)
        #expect(remaining.plugins.isEmpty)
        for host in [main, notification, frameworkDestination] {
            let data = try Data(contentsOf: app.appendingPathComponent(host))
            #expect(data.range(of: Data("Effect.dylib".utf8)) == nil)
        }

        let removed = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [group])
        let stale = app.appendingPathComponent(main)
        let staleSlices = try IPAPluginMachO.read(stale)
        try IPAPluginMachO.rewrite(stale, slices: staleSlices) { slice in
            slice.commands + [IPAPluginMachO.loadCommand("@loader_path/" + group + "/MainEffect.dylib")]
        }
        let staleIPA = root.appendingPathComponent("StalePluginLoad.ipa")
        try fm.zipItem(at: payload, to: staleIPA)
        #expect(throws: ImportFailure.self) { try IPAPluginEdit.validateEditedArchive(expected: removed, at: staleIPA) }
        try binary(2).write(to: stale)

        let folder = root.appendingPathComponent("Standalone.bundle")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("asset".utf8).write(to: folder.appendingPathComponent("resource.txt"))
        let picked = try SealPickedFileCopy.stageCopies([folder])
        defer { for file in picked { SealPickedFileCopy.discard(at: file) } }
        let assets = try #require(try IPAPluginEdit.preparePickerImports(picked).first)
        try IPAPluginEdit.applyAdditions([try IPAPluginEdit.importing(assets)], to: app)
        let resourceGroup = "Frameworks/SealPlugins/Standalone.bundle.zip.sealplugin"
        let resourceOnly = try IPAPluginEdit.artifactInventory(at: app, removedPaths: [])
        #expect(resourceOnly.plugins == [resourceGroup])
        #expect(resourceOnly.managedLoads.isEmpty)
        try IPAPluginEdit.removeLibraries([resourceGroup], from: app)
        #expect(!fm.fileExists(atPath: app.appendingPathComponent(resourceGroup).path))
    }

    @Test
    func sharedIPAContainsEditsAndPreservesOriginalAndCompanions() throws {
        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
        let source = try IPAArchiveFixture.make(includeShareExtension: true, extraEntries: [
            ("Payload/Demo.app/zh-Hans.lproj/InfoPlist.strings", try plist(["CFBundleDisplayName": "旧名称"])),
            ("Payload/Demo.app/Watch/Watch.app/Info.plist", try plist([
                "CFBundleIdentifier": "com.example.demo.watch", "WKCompanionAppBundleIdentifier": "com.example.demo"
            ])),
            ("Payload/Demo.app/AppClips/Clip.app/Info.plist", try plist(["CFBundleIdentifier": "com.example.demo.clip"])),
            ("SwiftSupport/keep.txt", Data("keep".utf8))
        ])
        let root = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try AppFileStore.streamingSHA256(url: source)
        let icon = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
        let output = root.appendingPathComponent("改名.ipa")
        try SigningWorkspace().exportEditedIPA(
            ipaURL: source, workspaceRoot: root.appendingPathComponent("work"), outputURL: output,
            displayName: "改名", bundleIdentifier: "org.test.edited", iconData: icon
        )
        let parsed = try IPAParserService().parse(url: output)
        #expect(parsed.name == "改名")
        #expect(parsed.bundleIdentifier == "org.test.edited")
        #expect(parsed.iconData != nil)
        #expect(parsed.iconData != Data("fixture-icon".utf8))
        let unpacked = root.appendingPathComponent("export")
        try FileManager.default.unzipItem(at: output, to: unpacked)
        func load(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: unpacked.appendingPathComponent(path))
            return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        let main = try load("Payload/Demo.app/Info.plist")
        #expect(main["CFBundleIdentifier"] as? String == "org.test.edited")
        #expect(main["ALTBundleID"] as? String == "com.example.demo")
        #expect(main["CFBundleDisplayName"] as? String == "改名")
        #expect(main["ALTDevicePairingString"] == nil)
        let localized = try load("Payload/Demo.app/zh-Hans.lproj/InfoPlist.strings")
        #expect(localized["CFBundleDisplayName"] as? String == "改名")
        let share = try load("Payload/Demo.app/PlugIns/Share.appex/Info.plist")
        #expect(share["CFBundleIdentifier"] as? String == "org.test.edited.share")
        let watch = try load("Payload/Demo.app/Watch/Watch.app/Info.plist")
        #expect(watch["WKCompanionAppBundleIdentifier"] as? String == "org.test.edited")
        let clip = try load("Payload/Demo.app/AppClips/Clip.app/Info.plist")
        #expect(clip["CFBundleIdentifier"] as? String == "org.test.edited.clip")
        #expect(FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("Payload/Demo.app/SealCustomIcon60@3x.png").path))
        #expect(try Data(contentsOf: unpacked.appendingPathComponent("SwiftSupport/keep.txt")) == Data("keep".utf8))
        #expect(try AppFileStore.streamingSHA256(url: source) == original)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("work").path))
        // 再次修改后重新分享，不能复用上次的编辑结果。
        let second = root.appendingPathComponent("second.ipa")
        try SigningWorkspace().exportEditedIPA(
            ipaURL: source, workspaceRoot: root.appendingPathComponent("work"), outputURL: second,
            displayName: "第二次", bundleIdentifier: nil, iconData: nil
        )
        let secondRoot = root.appendingPathComponent("second")
        try FileManager.default.unzipItem(at: second, to: secondRoot)
        let secondData = try Data(contentsOf: secondRoot.appendingPathComponent("Payload/Demo.app/Info.plist"))
        let secondInfo = try #require(PropertyListSerialization.propertyList(from: secondData, format: nil) as? [String: Any])
        #expect(secondInfo["CFBundleDisplayName"] as? String == "第二次")
        #expect(secondInfo["CFBundleIdentifier"] as? String == "com.example.demo")
    }

    @Test
    func sharingUneditedIPAPreservesBytes() throws {
        let source = try IPAArchiveFixture.make()
        let root = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("copy.ipa")
        try SigningWorkspace().exportEditedIPA(
            ipaURL: source, workspaceRoot: root.appendingPathComponent("work"), outputURL: output,
            displayName: nil, bundleIdentifier: nil, iconData: nil
        )
        #expect(try AppFileStore.streamingSHA256(url: source) == AppFileStore.streamingSHA256(url: output))
    }

    @Test
    func extensionKitTargetIsDiscoveredAndWatchPlaceholderIsPreserved() throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.demo.capture",
            "CFBundleName": "Capture",
            "CFBundleExecutable": "Capture",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": "com.apple.securecapture"]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        let source = try IPAArchiveFixture.make(extraEntries: [
            (path: "Payload/Demo.app/Extensions/Capture.appex/Info.plist", data: data),
            (path: "Payload/Demo.app/Extensions/Capture.appex/Capture", data: Data(repeating: 0, count: 32)),
            (path: "Payload/Demo.app/com.apple.WatchPlaceholder/Watch.app/PlugIns/Placeholder.appex/Info.plist", data: data)
        ])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let parsed = try IPAParserService().parse(url: source)
        #expect(parsed.extensions.count == 1)
        #expect(parsed.extensions.first?.originalBundleIdentifier == "com.example.demo.capture")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealExtensionKit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try SigningWorkspace().prepare(
            ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID"
        )
        let mapped = try #require(prepared.bundleIDMappings["com.example.demo.capture"])
        #expect(prepared.bundleIDMappings.count == 2)
        let altApp = try #require(ALTApplication(fileURL: prepared.appURL))
        #expect(altApp.appExtensions.contains { $0.bundleIdentifier == mapped })
        let sideApp = try #require(AppBundle(fileURL: prepared.appURL))
        #expect(sideApp.appExtensions.contains { $0.bundleIdentifier == mapped })
        let placeholder = prepared.appURL.appendingPathComponent("com.apple.WatchPlaceholder")
        #expect(CodeSigner.isMetadataOnlyWatchPlaceholder(at: placeholder))
        #expect(FileManager.default.fileExists(atPath: placeholder.appendingPathComponent("Watch.app/PlugIns/Placeholder.appex/Info.plist").path))
        try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: placeholder.appendingPathComponent("unexpected-binary"))
        #expect(!CodeSigner.isMetadataOnlyWatchPlaceholder(at: placeholder))
    }

    @Test
    func metadataWatchPlaceholderReferencesFollowRenamedParent() throws {
        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
        let watch = "Payload/Demo.app/com.apple.WatchPlaceholder/Watch.app"
        let source = try IPAArchiveFixture.make(extraEntries: [
            (path: watch + "/Info.plist", data: try plist([
                "CFBundleIdentifier": "com.example.demo.watchkitapp",
                "WKCompanionAppBundleIdentifier": "com.example.demo",
                "Unrelated": "com.example.demo"
            ])),
            (path: watch + "/PlugIns/Watch.appex/Info.plist", data: try plist([
                "CFBundleIdentifier": "com.example.demo.watchkitapp.extension",
                "NSExtension": ["NSExtensionAttributes": ["WKAppBundleIdentifier": "com.example.demo.watchkitapp"]]
            ]))
        ])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealWatchMetadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try SigningWorkspace().prepare(ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID")
        let base = prepared.appURL.appendingPathComponent("com.apple.WatchPlaceholder/Watch.app")
        func load(_ url: URL) throws -> [String: Any] {
            try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        }
        let app = try load(base.appendingPathComponent("Info.plist"))
        #expect(app["WKCompanionAppBundleIdentifier"] as? String == prepared.mappedMainBundleID)
        #expect(app["CFBundleIdentifier"] as? String == prepared.mappedMainBundleID + ".watchkitapp")
        #expect(app["Unrelated"] as? String == "com.example.demo")
        let ext = try load(base.appendingPathComponent("PlugIns/Watch.appex/Info.plist"))
        let nested = try #require(ext["NSExtension"] as? [String: Any])
        let attrs = try #require(nested["NSExtensionAttributes"] as? [String: Any])
        #expect(attrs["WKAppBundleIdentifier"] as? String == prepared.mappedMainBundleID + ".watchkitapp")
        let archive = try Archive(url: source, accessMode: .read)
        #expect(archive[watch + "/Info.plist"] != nil)
    }

    @Test
    func emptyWatchDirectoryDoesNotBlockSigning() throws {
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        do {
            let archive = try Archive(url: source, accessMode: .update)
            try archive.addEntry(with: "Payload/Demo.app/Watch/", type: .directory, uncompressedSize: Int64(0)) { _, _ in Data() }
        }
        let parsed = try IPAParserService().parse(url: source)
        #expect(!parsed.importWarnings.contains { $0.contains("Watch") })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealEmptyWatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try SigningWorkspace().prepare(
            ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID"
        )
        #expect(FileManager.default.fileExists(atPath: prepared.appURL.appendingPathComponent("Watch").path))
    }

    @Test
    func encryptedWatchCompanionIsRemovedFromCopyOnly() throws {
        var binary = Data()
        for value: UInt32 in [0xfeedfacf, 0, 0, 0, 1, 24, 0, 0, 0x2c, 24, 0, 0, 1, 0] {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { binary.append(contentsOf: $0) }
        }
        let source = try IPAArchiveFixture.make(extraEntries: [
            (path: "Payload/Demo.app/Watch/Companion.app/PlugIns/WatchExtension.appex/WatchExtension", data: binary)
        ])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealEncryptedWatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try SigningWorkspace().prepare(ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID")
        #expect(!FileManager.default.fileExists(atPath: prepared.appURL.appendingPathComponent("Watch/Companion.app").path))
        let original = try Archive(url: source, accessMode: .read)
        #expect(original["Payload/Demo.app/Watch/Companion.app/PlugIns/WatchExtension.appex/WatchExtension"] != nil)
    }

    @Test
    func onlyFullSigningRemovesAppClipFromWorkingCopy() throws {
        let path = "Payload/Demo.app/AppClips/DemoClip.app/Info.plist"
        let source = try IPAArchiveFixture.make(extraEntries: [(path: path, data: Data("clip".utf8))])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealRemoveClip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SigningWorkspace()
        let result = try workspace.prepare(ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID")
        #expect(result.removedAppClip)
        #expect(!FileManager.default.fileExists(atPath: result.appURL.appendingPathComponent("AppClips").path))
        let original = try Archive(url: source, accessMode: .read)
        #expect(original[path] != nil)
        do {
            _ = try workspace.prepare(ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID", purpose: .layoutOnly)
            Issue.record("Profile-only renewal must not discard an installed target")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-SIGN-401")
        }
    }

    @Test
    func companionRemovalRejectsRetainedLinkIntoWatchBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("SealWatchDependencies-\(UUID().uuidString).app")
        defer { try? fm.removeItem(at: root) }
        let watch = root.appendingPathComponent("Watch/Companion.app")
        try fm.createDirectory(at: watch, withIntermediateDirectories: true)
        let resource = watch.appendingPathComponent("Shared.dat")
        try Data([1]).write(to: resource)
        let alias = root.appendingPathComponent("Shared.dat")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "Watch/Companion.app/Shared.dat")
        do {
            try IPAPluginEdit.validateComponentRemoval([watch], from: root)
            Issue.record("Component removal would leave a dangling link in the iPhone bundle")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-SIGN-401d")
        }
        #expect(fm.fileExists(atPath: resource.path))
        try fm.removeItem(at: alias)
        try IPAPluginEdit.validateComponentRemoval([watch], from: root)
    }

    @Test
    func fullSigningRemovesWatchAndAppClipWithoutChangingSource() throws {
        let watch = "Payload/Demo.app/Watch/Companion.app/Info.plist"
        let clip = "Payload/Demo.app/AppClips/Clip.app/Info.plist"
        let source = try IPAArchiveFixture.make(includeShareExtension: true, extraEntries: [
            (path: watch, data: Data("watch".utf8)),
            (path: clip, data: Data("clip".utf8))
        ])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let parsed = try IPAParserService().parse(url: source)
        #expect(parsed.importWarnings.contains { $0.contains("Watch") })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SealRealWatch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try SigningWorkspace().prepare(
            ipaURL: source, workspaceRoot: root, originalBundleID: "com.example.demo", teamID: "TEAMID"
        )
        #expect(prepared.removedAppClip)
        #expect(prepared.bundleIDMappings.count == 2)
        #expect(!FileManager.default.fileExists(atPath: prepared.appURL.appendingPathComponent("Watch").path))
        #expect(!FileManager.default.fileExists(atPath: prepared.appURL.appendingPathComponent("AppClips").path))
        let original = try Archive(url: source, accessMode: .read)
        #expect(original[watch] != nil)
        #expect(original[clip] != nil)
    }

    @Test
    func safelyRemapsMainAndExtensionThenPackagesIPA() throws {
        let source = try IPAArchiveFixture.make(includeShareExtension: true)
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealSigningTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SigningWorkspace()
        let prepared = try workspace.prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID"
        )
        let output = root.appending(path: "Signed.ipa")

        try workspace.package(prepared, outputURL: output)
        let parsed = try IPAParserService().parse(url: output)

        // 打包策略（2026-09-26 起**逐条目**选择压缩方法）：
        //  · **未压缩**类型（Info.plist / 可执行文件 / embedded.mobileprovision）⇒ 必须 deflate。
        //    原因：`FileManager.zipItem` 的**默认**是 .none（store 不压缩），
        //    而 iOS installd / CoreDevice 对 store-mode ZIP 兼容性差 ——
        //    大文件/非标准结构 IPA 会在定位/解压阶段失败并误报 MissingPackagePath。
        //    真机可用的 jas 与爱思/AltStore/SideStore 标准 IPA 都以 deflate 为主。
        //  · **已经压过**的类型（png / jpg / mp4 / `Assets.car`…）⇒ store，
        //    不再白压一遍（几乎压不动体积，却要付一整遍压缩的 CPU）。
        //    夹具里的 `AppIcon60x60@3x.png` 正好覆盖这一支 ✓。
        // ⚠️ ZIPFoundation 0.9.20 的 `Entry` 只公开 `isCompressed`（= 压缩方法非 .none），
        //    所以判据只能落在「哪些条目没有被压缩」上 ✓。
        let packaged = try Archive(url: output, accessMode: .read)
        let packagedFiles = packaged.filter { $0.type == .file }
        #expect(packagedFiles.isEmpty == false)

        let storedFiles = packagedFiles.filter { $0.isCompressed == false }
        #expect(storedFiles.contains { $0.path.hasSuffix(".png") },
                "已压缩类型（png）必须 store；实际被 store 的：\(storedFiles.map(\.path))")
        #expect(storedFiles.allSatisfy { $0.path.hasSuffix(".png") },
                "只有已压缩类型才允许 store；实际被 store 的：\(storedFiles.map(\.path))")
        #expect(packagedFiles.contains { $0.isCompressed && $0.path.hasSuffix("Info.plist") },
                "未压缩类型（Info.plist）必须 deflate")

        #expect(parsed.bundleIdentifier == prepared.mappedMainBundleID)
        #expect(parsed.extensions.first?.originalBundleIdentifier ==
            prepared.bundleIDMappings["com.example.demo.share"])
    }

    @Test
    func noExtensionIPAProvisionsOnlyMainAppID() throws {
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealNoExtensionTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let prepared = try SigningWorkspace().prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID"
        )

        #expect(prepared.bundleIDMappings == ["com.example.demo": prepared.mappedMainBundleID])
    }

    @Test
    func removesAppStoreDeviceThinningWhitelistFromEverySignedTarget() throws {
        let source = try IPAArchiveFixture.make(
            includeShareExtension: true,
            supportedDevices: ["iPad14,1", "iPad14,2"]
        )
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealDeviceThinningTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let prepared = try SigningWorkspace().prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID"
        )

        for bundleURL in [prepared.appURL, prepared.appURL.appending(path: "PlugIns/Share.appex")] {
            let data = try Data(contentsOf: bundleURL.appending(path: "Info.plist"))
            let info = try #require(try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any])
            #expect(info["UISupportedDevices"] == nil)
            #expect(info["UIDeviceFamily"] as? [Int] == [1, 2])
            #expect(info["MinimumOSVersion"] as? String == "14.0")
        }
    }

    @Test
    func recoversUTF8ExecutableNameWhenZIPFlagIsMissing() throws {
        let source = try IPAArchiveFixture.make(
            apps: [.init(directoryName: "歌一刀.app", bundleIdentifier: "com.example.song", name: "歌一刀")],
            includeMobileProvision: true
        )
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        try Self.clearUTF8FilenameFlags(in: source)

        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealUnicodeExecutableTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let prepared = try SigningWorkspace().prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.song",
            teamID: "TEAMID"
        )

        #expect(prepared.appURL.lastPathComponent == "歌一刀.app")
        #expect(FileManager.default.fileExists(atPath: prepared.appURL.appending(path: "歌一刀").path))
    }

    @Test
    func appliesCustomDisplayNameAndPrimaryIconToPackagedApp() throws {
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealCustomSigningTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let iconData = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGP4DwQACfsD/fteaysAAAAASUVORK5CYII="
        ))
        let workspace = SigningWorkspace()
        let prepared = try workspace.prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID",
            preferredDisplayName: "Demo Custom",
            preferredIconData: iconData
        )

        let infoData = try Data(contentsOf: prepared.appURL.appending(path: "Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(
            from: infoData,
            options: [],
            format: nil
        ) as? [String: Any])
        #expect(info["CFBundleDisplayName"] as? String == "Demo Custom")
        #expect(info["CFBundleName"] as? String == "Demo Custom")
        #expect(FileManager.default.fileExists(atPath: prepared.appURL.appending(path: "SealCustomIcon60@3x.png").path))

        let output = root.appending(path: "Signed.ipa")
        try workspace.package(prepared, outputURL: output)
        let parsed = try IPAParserService().parse(url: output)
        #expect(parsed.name == "Demo Custom")
    }

    @Test
    func removesThirdPartySigningResidueButKeepsOrdinaryFiles() throws {
        let source = try IPAArchiveFixture.make(extraEntries: [
            (path: "Payload/Demo.app/lzlukvca_inject.js", data: Data("inject".utf8)),
            (path: "Payload/Demo.app/SignedByEsign", data: Data("mark".utf8)),
            (path: "Payload/Demo.app/normal.json", data: Data("{}".utf8))
        ])
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealResidueTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let prepared = try SigningWorkspace().prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Work"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID"
        )

        // ESign 注入脚本与签名标记必须在重签前清除
        #expect(FileManager.default.fileExists(
            atPath: prepared.appURL.appending(path: "lzlukvca_inject.js").path) == false)
        #expect(FileManager.default.fileExists(
            atPath: prepared.appURL.appending(path: "SignedByEsign").path) == false)
        // 普通资源不得被误伤
        #expect(FileManager.default.fileExists(
            atPath: prepared.appURL.appending(path: "normal.json").path))
    }

    /// 🔴 打包压缩策略：**载荷已压过 ⇒ store，其余 ⇒ deflate**（2026-09-26）。
    ///
    /// 两条判据同样重要：
    ///  · 漏了 store ⇒ 白花一整遍压缩的 CPU（本项要修的病）；
    ///  · 漏了 deflate ⇒ IPA 体积被撑大，而体积直接决定上传与安装耗时，
    ///    并且 store-mode ZIP 在 iOS installd / CoreDevice 上兼容性差 ✗。
    @Test
    func compressionPolicyStoresOnlyAlreadyCompressedPayloads() {
        for path in [
            "Payload/Demo.app/AppIcon60x60@3x.png",
            "Payload/Demo.app/Assets.car",
            "Payload/Demo.app/intro.mp4",
            "Payload/Demo.app/song.m4a",
            "Payload/Demo.app/photo.HEIC",
            "Payload/Demo.app/backup.zip"
        ] {
            #expect(SigningWorkspace.compressionMethod(forRelativePath: path) == .none,
                    "\(path) 已压缩，应当 store")
        }

        for path in [
            "Payload/Demo.app/Info.plist",
            "Payload/Demo.app/Demo",
            "Payload/Demo.app/PlugIns/Share.appex/Share",
            "Payload/Demo.app/embedded.mobileprovision",
            "Payload/Demo.app/font.ttf",
            "Payload/Demo.app/data.json",
            "Payload/Demo.app/",
            ""
        ] {
            #expect(SigningWorkspace.compressionMethod(forRelativePath: path) == .deflate,
                    "\(path) 未压缩，必须 deflate")
        }
    }

    @Test
    func largeStreamingDeflateProducesReadableZipEntryWithValidContents() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealStreamingArchiveTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let payloadRoot = root.appending(path: "Payload", directoryHint: .isDirectory)
        let appURL = payloadRoot.appending(path: "Demo.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        // A sparse, mostly-zero file forces the >64 MiB streaming path without spending test
        // time generating a large fixture. The final marker proves the stream didn't truncate.
        let sourceFile = appURL.appending(path: "large.bin")
        #expect(FileManager.default.createFile(atPath: sourceFile.path, contents: nil))
        let sourceHandle = try FileHandle(forWritingTo: sourceFile)
        let expectedSize: UInt64 = 65 * 1_024 * 1_024 + 123
        try sourceHandle.truncate(atOffset: expectedSize)
        try sourceHandle.seek(toOffset: expectedSize - 1)
        try sourceHandle.write(contentsOf: Data([0x5A]))
        try sourceHandle.close()

        let output = root.appending(path: "Streaming.ipa")
        try SigningWorkspace.writeIPA(from: payloadRoot, to: output)

        let archive = try Archive(url: output, accessMode: .read)
        let entry = try #require(archive.first { $0.path == "Payload/Demo.app/large.bin" })
        #expect(entry.isCompressed)

        let extracted = root.appending(path: "large-extracted.bin")
        try archive.extract(entry, to: extracted)
        let attributes = try FileManager.default.attributesOfItem(atPath: extracted.path)
        #expect((attributes[.size] as? NSNumber)?.uint64Value == expectedSize)

        let extractedHandle = try FileHandle(forReadingFrom: extracted)
        let prefix = try extractedHandle.read(upToCount: 16) ?? Data()
        try extractedHandle.seek(toOffset: expectedSize - 1)
        let finalByte = try extractedHandle.read(upToCount: 1) ?? Data()
        try extractedHandle.close()
        #expect(prefix == Data(repeating: 0, count: 16))
        #expect(finalByte == Data([0x5A]))
    }

    /// 🔴 钉住 `PreparePurpose.layoutOnly` 的**唯一**承诺：
    /// 跳过「瘦身 arm64e」与「ESign 布局归一化」**不得改变**
    /// `provisioningProfiles` 看到的东西 —— 即主 Bundle ID 映射、扩展映射、扩展集合
    /// 与完整 `.signing` **完全一致** ✓。
    ///
    /// 为什么必须有这条：profile-only 续签用 `.layoutOnly` 推导目标集合，
    /// 而记录里的目标集合来自当初的**完整签名** —— 两者只要差一个目标，
    /// 就会抛 `SEAL-PROFILE-331a`（应用目标已变化）⇒ 每次都退化成完整重签 ✗✗，
    /// 而这**正是本项优化要避免的**（「省了 30 秒」却把快路径关掉，是净亏）。
    ///
    /// 同时钉住**判别力**：夹具里放一个根目录 `.framework`，
    /// `.signing` 必须把它挪进 `Frameworks/`，`.layoutOnly` 必须**原样不动** ——
    /// 少了后半条，`purpose` 开关就算恒等于 `.signing` 也测不出来 ✗。
    @Test
    func layoutOnlyKeepsMappingsAndExtensionSetIdenticalToSigning() throws {
        let source = try IPAArchiveFixture.make(
            includeShareExtension: true,
            extraEntries: [
                // 根目录的 .framework ⇒ 触发归一化那条「全树遍历」路径
                (path: "Payload/Demo.app/Root.framework/Root", data: Data("root-framework".utf8))
            ]
        )
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: "SealPreparePurposeTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = SigningWorkspace()
        let signingPrepared = try workspace.prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Signing"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID"
        )
        let layoutPrepared = try workspace.prepare(
            ipaURL: source,
            workspaceRoot: root.appending(path: "Layout"),
            originalBundleID: "com.example.demo",
            teamID: "TEAMID",
            purpose: .layoutOnly
        )

        // ① 两种用途下，provisioningProfiles 的输入必须逐项一致
        #expect(layoutPrepared.mappedMainBundleID == signingPrepared.mappedMainBundleID)
        #expect(layoutPrepared.bundleIDMappings == signingPrepared.bundleIDMappings)
        // ⚠️ 不用 `workspace.appExtensionURLs`（那是 `private`，`@testable` 也看不到）——
        // 直接读 `PlugIns/` 目录，判据与 `ALTApplication.loadExtensions()` 同源（只认 .appex）✓
        func extensionNames(in appURL: URL) -> [String] {
            let plugins = appURL.appending(path: "PlugIns", directoryHint: .isDirectory)
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: plugins.path)) ?? []
            return entries.filter { $0.lowercased().hasSuffix(".appex") }.sorted()
        }
        let signingExtensions = extensionNames(in: signingPrepared.appURL)
        #expect(extensionNames(in: layoutPrepared.appURL) == signingExtensions)
        #expect(signingExtensions.isEmpty == false)

        // ② 判别力：归一化在 `.signing` 里必须发生，在 `.layoutOnly` 里必须**不**发生
        #expect(FileManager.default.fileExists(
            atPath: signingPrepared.appURL.appending(path: "Frameworks/Root.framework").path))
        #expect(FileManager.default.fileExists(
            atPath: signingPrepared.appURL.appending(path: "Root.framework").path) == false)
        #expect(FileManager.default.fileExists(
            atPath: layoutPrepared.appURL.appending(path: "Root.framework").path))
        #expect(FileManager.default.fileExists(
            atPath: layoutPrepared.appURL.appending(path: "Frameworks/Root.framework").path) == false)
    }
}

private extension SigningWorkspaceTests {
    static func clearUTF8FilenameFlags(in url: URL) throws {
        var data = try Data(contentsOf: url)
        let centralHeader = [UInt8](arrayLiteral: 0x50, 0x4b, 0x01, 0x02)
        let endOfCentralDirectory = [UInt8](arrayLiteral: 0x50, 0x4b, 0x05, 0x06)

        func readUInt16(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }

        func readUInt32(_ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        func clearUTF8Flag(_ offset: Int) {
            let flags = readUInt16(offset)
            let updated = flags & ~(UInt16(1) << 11)
            data[offset] = UInt8(updated & 0xff)
            data[offset + 1] = UInt8(updated >> 8)
        }

        let lowerBound = max(0, data.count - 65_557)
        var endOffset: Int?
        if data.count >= 22 {
            for candidate in stride(from: data.count - 22, through: lowerBound, by: -1) {
                guard Array(data[candidate..<(candidate + 4)]) == endOfCentralDirectory else { continue }
                let commentLength = Int(readUInt16(candidate + 20))
                if candidate + 22 + commentLength == data.count {
                    endOffset = candidate
                    break
                }
            }
        }
        guard let endOffset else { throw CocoaError(.fileReadCorruptFile) }

        let entryCount = Int(readUInt16(endOffset + 10))
        var entryOffset = Int(readUInt32(endOffset + 16))
        for _ in 0..<entryCount {
            guard entryOffset + 46 <= data.count,
                  Array(data[entryOffset..<(entryOffset + 4)]) == centralHeader else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let nameLength = Int(readUInt16(entryOffset + 28))
            let extraLength = Int(readUInt16(entryOffset + 30))
            let commentLength = Int(readUInt16(entryOffset + 32))
            let localHeaderOffset = Int(readUInt32(entryOffset + 42))

            clearUTF8Flag(entryOffset + 8)
            clearUTF8Flag(localHeaderOffset + 6)
            entryOffset += 46 + nameLength + extraLength + commentLength
        }
        try data.write(to: url, options: .atomic)
    }
}
