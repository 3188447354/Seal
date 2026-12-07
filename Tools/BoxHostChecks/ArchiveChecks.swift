import Foundation
import ZIPFoundation

// Error boundary adapter only. Archive and Mach-O logic is production code.
struct ImportFailure: Error, Sendable {
    let title: String
    let reason: String
    let recovery: String
    let code: String
}
enum IPAPluginEdit {
    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "无法编辑插件", reason: reason, recovery: "知道了", code: "SEAL-PLUGIN-001")
    }
}

@main
struct ArchiveChecks {
    static let os = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)
    struct TestFailure: Error { let message: String }
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw TestFailure(message: message) }
    }
    static func fixture(_ root: URL, invalidPath: String? = nil, encrypted: Bool = false,
                        minimum: String = "17.4", duplicateManifest: Bool = false,
                        fileType: UInt32 = 2, extraEntries: [(String, Data)] = [],
                        extraCommands: [Data] = []) throws -> URL {
        let url = root.appendingPathComponent("\(UUID()).ipa")
        let zip = try Archive(url: url, accessMode: .create)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "org.seal.testing.archive", "CFBundleExecutable": "Demo",
            "CFBundleName": "Demo", "CFBundleShortVersionString": "1.0", "MinimumOSVersion": minimum
        ], format: .xml, options: 0)
        var words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, fileType, encrypted ? 2 : 1,
                               encrypted ? 48 : 24, 0, 0, 0x32, 24, 2, 0x00110400, 0, 0]
        if encrypted { words += [0x2c, 24, 0, 4, 1, 0] }
        words[4] += UInt32(extraCommands.count)
        words[5] += UInt32(extraCommands.reduce(0) { $0 + $1.count })
        var executable = words.reduce(into: Data()) { bytes, word in
            withUnsafeBytes(of: word.littleEndian) { bytes.append(contentsOf: $0) }
        }
        for command in extraCommands { executable.append(command) }
        var entries = [("Payload/Demo.app/Info.plist", info), ("Payload/Demo.app/Demo", executable),
                       ("Payload/Demo.app/Resources/example.txt", Data("真实资源".utf8)),
                       ("Outside.txt", Data([42]))]
        if let invalidPath { entries.append((invalidPath, Data([1]))) }
        if duplicateManifest { entries.append(("Payload/Other.app/Info.plist", info)) }
        entries += extraEntries
        for (path, data) in entries {
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { offset, count in
                data.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        try zip.addEntry(with: "Payload/Demo.app/Empty/", type: .directory, uncompressedSize: Int64(0)) { _, _ in Data() }
        return url
    }
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("BoxArchiveChecks-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        let good = try fixture(root)
        let original = try Data(contentsOf: good)
        let info = try BoxArchiveInspection.inspect(good, in: staging, supportedOS: os)
        try check(info.architectures == ["arm64"], "architecture")
        try check(info.minimumOS == "17.4.0", "minimum version")
        try check(try fm.contentsOfDirectory(atPath: staging.path).isEmpty, "inspect cleanup")
        print("PASS inspect + cleanup")
        let prepared = try BoxArchiveInspection.materialize(good, in: staging, supportedOS: os)
        try check(prepared.appURL.lastPathComponent == "Demo.app", "main app name")
        try check(fm.fileExists(atPath: prepared.executableURL.path), "main executable")
        try check(try Data(contentsOf: prepared.appURL.appendingPathComponent("Resources/example.txt")) == Data("真实资源".utf8), "nested resource bytes")
        var isDir: ObjCBool = false
        try check(fm.fileExists(atPath: prepared.appURL.appendingPathComponent("Empty").path, isDirectory: &isDir) && isDir.boolValue, "empty directory")
        try check(!fm.fileExists(atPath: prepared.directory.appendingPathComponent("Outside.txt").path), "outside file was extracted")
        try check(try Data(contentsOf: good) == original, "source changed")
        try fm.removeItem(at: prepared.directory)
        print("PASS materialize + resources + empty dirs + source unchanged")
        let rejected: [(String, URL)] = [
            ("traversal", try fixture(root, invalidPath: "Payload/Demo.app/../outside")),
            ("duplicate", try fixture(root, invalidPath: "Payload/Demo.app/Info.plist")),
            ("case collision", try fixture(root, invalidPath: "Payload/demo.app/Other")),
            ("file-directory collision", try fixture(root, invalidPath: "Payload/Demo.app/Resources")),
            ("multiple apps", try fixture(root, duplicateManifest: true)),
            ("encrypted", try fixture(root, encrypted: true)),
            ("newer OS", try fixture(root, minimum: "18.0")),
            ("wrong Mach-O type", try fixture(root, fileType: 6))
        ]
        for (name, ipa) in rejected {
            do {
                _ = try BoxArchiveInspection.materialize(ipa, in: staging, supportedOS: os)
                throw TestFailure(message: "accepted \(name)")
            } catch is ImportFailure {
                try check(try fm.contentsOfDirectory(atPath: staging.path).isEmpty, "partial staging: \(name)")
                print("PASS rejected \(name) and cleaned staging")
            }
        }
        // Corrupt a stored resource without changing its ZIP metadata; CRC must reject it.
        let corrupt = try fixture(root)
        var corruptedBytes = try Data(contentsOf: corrupt)
        let marker = Data("真实资源".utf8)
        guard let range = corruptedBytes.range(of: marker) else { throw TestFailure(message: "resource marker not found") }
        corruptedBytes[range.lowerBound] ^= 1
        try corruptedBytes.write(to: corrupt)
        do {
            _ = try BoxArchiveInspection.materialize(corrupt, in: staging, supportedOS: os)
            throw TestFailure(message: "accepted corrupted resource")
        } catch is ImportFailure {
            try check(try fm.contentsOfDirectory(atPath: staging.path).isEmpty, "CRC failure left staging")
            print("PASS rejected corrupt resource and cleaned staging")
        }
        func library(platform: UInt32 = 2, minimum: UInt32 = 0x00110400, encrypted: Bool = false) -> Data {
            var words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, 6, encrypted ? 2 : 1,
                                   encrypted ? 48 : 24, 0, 0, 0x32, 24, platform, minimum, 0, 0]
            if encrypted { words += [0x2c, 24, 0, 4, 1, 0] }
            return words.reduce(into: Data()) { bytes, word in
                withUnsafeBytes(of: word.littleEndian) { bytes.append(contentsOf: $0) }
            }
        }
        let prefix = "Payload/Demo.app/Frameworks/"
        let frameworkManifest = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Native"], format: .xml, options: 0)
        let dependencies = try fixture(root, extraEntries: [
            (prefix + "Demo.framework/Info.plist", frameworkManifest),
            (prefix + "Demo.framework/Native", library()),
            (prefix + "Other.dylib", library()),
            ("Payload/Demo.app/PlugIns/Widget.appex/Other.dylib", library(platform: 7))
        ])
        let native = try BoxArchiveInspection.materialize(dependencies, in: staging, supportedOS: os)
        try check(native.embeddedLibraries.count == 2, "embedded library inventory")
        try check(native.embeddedLibraries.allSatisfy { $0.architectures == ["arm64"] && !$0.hasSignature }, "library metadata")
        try fm.removeItem(at: native.directory)
        print("PASS embedded framework and dylib inventory; extension excluded")
        try check(native.linkage.count == 3, "per-image linkage inventory")
        let strong = IPAPluginMachO.loadCommand("@rpath/Demo.framework/Native")
        var weak = IPAPluginMachO.loadCommand("/usr/lib/libOptional.dylib")
        weak.replaceSubrange(0..<4, with: [0x18, 0, 0, 0x80])
        let rpath = IPAPluginMachO.rpathCommand("@executable_path/Frameworks")
        let linked = try fixture(root, extraCommands: [strong, weak, rpath])
        let linkedBundle = try BoxArchiveInspection.materialize(linked, in: staging, supportedOS: os)
        try check(linkedBundle.linkage.count == 1, "main slice inventory")
        let image = linkedBundle.linkage[0]
        try check(image.requiredLibraries == ["@rpath/Demo.framework/Native"], "strong load")
        try check(image.weakLibraries == ["/usr/lib/libOptional.dylib"], "weak load")
        try check(image.runpaths == ["@executable_path/Frameworks"], "runpath")
        try check(!image.hasMainEntry && !image.hasLegacyEntry, "no synthetic entry claim")
        try fm.removeItem(at: linkedBundle.directory)
        print("PASS strong/weak linkage inventory and runpaths; no runtime resolution")
        let invalidLibraries: [(String, [(String, Data)])] = [
            ("malformed dylib", [(prefix + "Bad.dylib", Data([1,2,3]))]),
            ("simulator dylib", [(prefix + "Bad.dylib", library(platform: 7))]),
            ("newer OS dylib", [(prefix + "Bad.dylib", library(minimum: 0x00120000))]),
            ("encrypted dylib", [(prefix + "Bad.dylib", library(encrypted: true))]),
            ("missing framework executable", [(prefix + "Demo.framework/Info.plist", frameworkManifest)])
        ]
        for (name, entries) in invalidLibraries {
            let ipa = try fixture(root, extraEntries: entries)
            do {
                _ = try BoxArchiveInspection.materialize(ipa, in: staging, supportedOS: os)
                throw TestFailure(message: "accepted \(name)")
            } catch is ImportFailure {
                try check(try fm.contentsOfDirectory(atPath: staging.path).isEmpty, "partial staging: \(name)")
                print("PASS rejected \(name) and cleaned staging")
            }
        }
        print("18 archive checks passed; no IPA was executed.")
        // Linux/macOS test adapter uses the system SHA-256 utility, not a fake digest.
        func digest(_ url: URL) throws -> String {
            let process = Process()
            #if os(Linux)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sha256sum")
            process.arguments = [url.path]
            #else
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
            process.arguments = ["-a", "256", url.path]
            #endif
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let hash = String(data: data, encoding: .utf8)?.split(separator: " ").first, hash.count == 64 else {
                throw TestFailure(message: "SHA-256 failed")
            }
            return String(hash)
        }
        let pluginRoot = root.appendingPathComponent("Plugins")
        let store = BoxPluginStorage(root: pluginRoot, supportedOS: os, digest: digest)
        let plugin = root.appendingPathComponent("Demo.dylib")
        try library().write(to: plugin)
        let added = try store.add(plugin)
        try check(!added.enabled && added.sha256 == digest(plugin), "default disabled and hash")
        try check(try store.records().count == 1, "persistent import")
        try check(try store.enabledRuntimeFiles().isEmpty, "disabled plugin must not enter runtime")
        print("PASS plugin import defaults to disabled")
        func reject(_ name: String, _ block: () throws -> Void) throws {
            do { try block(); throw TestFailure(message: "accepted \(name)") }
            catch is ImportFailure { print("PASS rejected \(name)") }
        }
        try reject("duplicate plugin") { _ = try store.add(plugin) }
        for (name, bytes) in [("bad", Data([1,2])), ("encrypted", library(encrypted: true)), ("simulator", library(platform: 7)), ("newer OS", library(minimum: 0x00120000))] {
            let candidate = root.appendingPathComponent(name + ".dylib")
            try bytes.write(to: candidate)
            try reject(name + " plugin") { _ = try store.add(candidate) }
        }
        try store.setEnabled(true, id: added.id)
        try check(try store.records().first?.enabled == true, "persist enabled")
        let enabled = try store.enabledRuntimeFiles()
        try check(enabled.map { $0.record.id } == [added.id], "enabled runtime selection")
        try check(try digest(enabled[0].url) == added.sha256, "runtime source fingerprint")
        let originalPluginBytes = try Data(contentsOf: enabled[0].url)
        var altered = originalPluginBytes
        altered[0] ^= 1
        try altered.write(to: enabled[0].url)
        try reject("plugin tampered after enabling") { _ = try store.enabledRuntimeFiles() }
        try originalPluginBytes.write(to: enabled[0].url)
        try check(try store.enabledRuntimeFiles().count == 1, "restored runtime selection")
        try store.setEnabled(false, id: added.id)
        try check(try store.records().first?.enabled == false, "persist disabled")
        try check(try store.enabledRuntimeFiles().isEmpty, "disabled plugin excluded again")
        print("PASS plugin selection persisted")
        let retained = pluginRoot.appendingPathComponent(added.id.uuidString + ".dylib")
        var tampered = try Data(contentsOf: retained)
        tampered[0] ^= 1
        try tampered.write(to: retained)
        try reject("tampered plugin enable") { try store.setEnabled(true, id: added.id) }
        try check(try store.records().first?.enabled == false, "failed enable changed preference")
        let orphan = pluginRoot.appendingPathComponent(UUID().uuidString + ".dylib")
        try Data([0]).write(to: orphan)
        try store.cleanUnreferencedFiles()
        try check(!fm.fileExists(atPath: orphan.path), "orphan cleanup")
        try store.remove(added.id)
        try check(try store.records().isEmpty && !fm.fileExists(atPath: retained.path), "plugin removal")
        print("PASS plugin deletion + orphan cleanup")
        print("Plugin storage and runtime selection checks passed; no plugin was executed.")
    }
}
