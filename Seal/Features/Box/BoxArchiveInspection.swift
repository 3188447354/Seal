import Foundation
import ZIPFoundation

enum BoxArchiveInspection {
    struct Executable: Codable, Sendable {
        let minimumOS: String
        let architectures: [String]
        let libraries: [String]
        let hasSignature: Bool
    }

    struct EmbeddedLibrary: Sendable {
        let relativePath: String
        let architectures: [String]
        let minimumOS: String
        let hasSignature: Bool
    }

    /// Per-image, per-architecture load metadata. This is not a dyld resolution
    /// result: the OS still decides signing, symbols and actual runtime loading.
    struct ImageLinkage: Sendable {
        let relativePath: String
        let architecture: String
        let requiredLibraries: [String]
        let weakLibraries: [String]
        let runpaths: [String]
        let hasMainEntry: Bool
        let hasLegacyEntry: Bool
        let hasChainedFixups: Bool
        let hasLegacyDyldInfo: Bool
    }

    struct PreparationReport: Sendable {
        let executable: Executable
        let embeddedLibraries: [EmbeddedLibrary]
        let linkage: [ImageLinkage]
    }

    /// A fully extracted, unmodified app. This is a preparation artifact, not an
    /// executable launch authorization. The caller owns the temporary directory.
    struct PreparedBundle: Sendable {
        let directory: URL
        let appURL: URL
        let executableURL: URL
        let executable: Executable
        let embeddedLibraries: [EmbeddedLibrary]
        let linkage: [ImageLinkage]
        let preparedMain: BoxNativeMainImage.Entry?
    }

    static func inspect(_ source: URL, in staging: URL, supportedOS: OperatingSystemVersion) throws -> Executable {
        try process(source, in: staging, supportedOS: supportedOS, materialize: false, preparedMain: false).executable
    }

    /// Extracts only the validated main .app subtree into a fresh private directory.
    /// No code is loaded or modified, and an incomplete bundle is never returned.
    static func materialize(_ source: URL, in staging: URL, supportedOS: OperatingSystemVersion,
                            preparedMain: Bool = false) throws -> PreparedBundle {
        let directory = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            return try process(source, in: directory, supportedOS: supportedOS, materialize: true, preparedMain: preparedMain)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func process(
        _ source: URL, in staging: URL, supportedOS: OperatingSystemVersion, materialize: Bool, preparedMain: Bool
    ) throws -> PreparedBundle {
        let archive = try Archive(url: source, accessMode: .read)
        guard (1...50_000).contains(archive.entryCount) else { throw invalidArchive }
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: ArchiveLimits().maximumMetadataSize
        )
        let files = try validateLayout(archive, encoding: encoding)
        let manifests = files.keys.filter(IPAArchivePathPolicy.isMainInfoPlist)
        guard manifests.count == 1, let manifestPath = manifests.first, let manifest = files[manifestPath],
              manifest.uncompressedSize <= ArchiveLimits().maximumMetadataSize else { throw invalidArchive }
        let manifestData = try validatedData(manifest, in: archive)
        guard let info = try PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String,
              ArchivePathValidator.isSafe(name), !name.contains("/") else { throw invalidArchive }
        let appPrefix = String(manifestPath.dropLast("Info.plist".count))
        let executablePath = appPrefix + name
        guard let executable = files[executablePath] else { throw invalidArchive }
        guard let component = appPrefix.split(separator: "/").last else { throw invalidArchive }
        let appName = String(component)
        let appURL = staging.appending(path: appName, directoryHint: .isDirectory)
        let output = materialize
            ? appURL.appending(path: name, directoryHint: .notDirectory)
            : staging.appending(path: "Executable-\(UUID().uuidString)", directoryHint: .notDirectory)
        let required = materialize
            ? files.filter { $0.key.hasPrefix(appPrefix) }.values.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
            : executable.uncompressedSize
        #if os(Linux)
        let available = (try FileManager.default.attributesOfFileSystem(forPath: staging.path)[.systemFreeSize] as? NSNumber)?.uint64Value
        #else
        let available = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
        #endif
        if let available, available < required {
            throw failure("储存空间不足，无法准备 IPA 主程序。", code: "SEAL-BOX-005")
        }
        let manager = FileManager.default
        defer { if !materialize { try? manager.removeItem(at: output) } }
        if materialize {
            try manager.createDirectory(at: appURL, withIntermediateDirectories: false)
            // Layout was checked before creating anything. Preserve explicitly empty directories.
            for entry in archive where entry.type == .directory {
                try Task.checkCancellation()
                let path = encoding.path(for: entry)
                guard path.hasPrefix(appPrefix), path != appPrefix else { continue }
                let relative = String(path.dropFirst(appPrefix.count))
                try manager.createDirectory(at: appURL.appendingPathComponent(relative, isDirectory: true),
                                            withIntermediateDirectories: true)
            }
        }
        for (path, entry) in files {
            try Task.checkCancellation()
            let destination: URL?
            if materialize && path.hasPrefix(appPrefix) {
                destination = appURL.appendingPathComponent(String(path.dropFirst(appPrefix.count)), isDirectory: false)
            } else if !materialize && path == executablePath {
                destination = output
            } else {
                destination = nil
            }
            if let destination {
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard manager.createFile(atPath: destination.path, contents: nil) else { throw invalidArchive }
                let handle = try FileHandle(forWritingTo: destination)
                do {
                    try validate(entry, in: archive, writingTo: handle)
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
            } else {
                try validate(entry, in: archive, writingTo: nil)
            }
        }

        let slices = try IPAPluginMachO.read(output, ignoringLegacyArchitectures: true)
            .filter(IPAPluginMachO.isDeviceIOS)
        let arm64 = slices.filter { ["arm64", "arm64e"].contains(IPAPluginMachO.architectureName($0)) }
        guard !arm64.isEmpty else {
            throw failure("IPA 没有兼容的 iOS arm64 主程序。", code: "SEAL-BOX-002")
        }
        guard arm64.allSatisfy({ !hasEncryptedOrMalformedEncryptionInfo($0) }) else {
            throw failure("此 IPA 的主程序受加密保护或加密信息无效。", code: "SEAL-BOX-003")
        }
        let entry: BoxNativeMainImage.Entry?
        if preparedMain {
            guard materialize,
                  let metadata = info["SealBoxPreparedMain"] as? [String: Any],
                  let revision = metadata["revision"] as? Int,
                  let offset = metadata["entryOffset"] as? UInt64,
                  let stack = metadata["stackSize"] as? UInt64,
                  let architecture = metadata["architecture"] as? String,
                  info["SealBoxNativeGuestABI"] == nil else { throw invalidArchive }
            let value = BoxNativeMainImage.Entry(revision: revision, fileOffset: offset, stackSize: stack,
                                                 architecture: architecture)
            try BoxNativeMainImage.validatePrepared(output, entry: value)
            entry = value
        } else {
            guard info["SealBoxPreparedMain"] == nil else { throw invalidArchive }
            entry = nil
        }
        let executableSlices = try IPAPluginMachO.read(output, fileType: preparedMain ? 6 : 2, ignoringLegacyArchitectures: true)
            .filter(IPAPluginMachO.isDeviceIOS)
        guard !executableSlices.isEmpty else { throw invalidArchive }
        let packagedMinimum = info["MinimumOSVersion"] as? String
        let version = try minimumVersion(declared: packagedMinimum, slices: arm64, supportedOS: supportedOS)
        let libraries = executableSlices.flatMap { $0.commands.compactMap(IPAPluginMachO.libraryPath) }
        let metadata = Executable(
            minimumOS: version, architectures: Set(arm64.map(IPAPluginMachO.architectureName)).sorted(),
            libraries: Array(Set(libraries)).sorted(),
            hasSignature: arm64.allSatisfy { $0.commands.contains { word($0, at: 0) == 0x1d } }
        )
        let embedded = materialize ? try inspectEmbeddedLibraries(
            in: appURL, paths: files.keys.filter { $0.hasPrefix(appPrefix) }.map { String($0.dropFirst(appPrefix.count)) },
            main: arm64, supportedOS: supportedOS
        ) : (libraries: [], linkage: [])
        let linkage = materialize ? arm64.map { imageLinkage($0, path: name) } + embedded.linkage : []
        return PreparedBundle(directory: staging, appURL: appURL, executableURL: output,
                              executable: metadata, embeddedLibraries: embedded.libraries, linkage: linkage,
                              preparedMain: entry)
    }

    private static func imageLinkage(_ slice: IPAPluginMachO.Slice, path: String) -> ImageLinkage {
        let commands = slice.commands
        let kinds = Set(commands.map { word($0, at: 0) })
        return ImageLinkage(
            relativePath: path, architecture: IPAPluginMachO.architectureName(slice),
            requiredLibraries: commands.compactMap(IPAPluginMachO.requiredLibraryPath),
            weakLibraries: commands.filter { word($0, at: 0) == 0x80000018 }.compactMap(IPAPluginMachO.libraryPath),
            runpaths: commands.compactMap(IPAPluginMachO.rpathPath),
            hasMainEntry: kinds.contains(0x80000028),
            hasLegacyEntry: kinds.contains(0x5),
            hasChainedFixups: kinds.contains(0x80000034),
            hasLegacyDyldInfo: kinds.contains(0x22) || kinds.contains(0x80000022)
        )
    }

    private static func hasEncryptedOrMalformedEncryptionInfo(_ slice: IPAPluginMachO.Slice) -> Bool {
        slice.commands.contains { command in
            let kind = word(command, at: 0)
            guard kind == 0x21 || kind == 0x2c else { return false }
            return command.count < (kind == 0x2c ? 24 : 20) || word(command, at: 16) != 0
        }
    }

    /// Conservative read-only preflight, not signature or load authorization.
    /// Embedded extensions, Watch apps and App Clips are not Guest libraries.
    private static func inspectEmbeddedLibraries(
        in app: URL, paths: [String], main: [IPAPluginMachO.Slice], supportedOS: OperatingSystemVersion
    ) throws -> (libraries: [EmbeddedLibrary], linkage: [ImageLinkage]) {
        let paths = Set(paths.filter { path in
            !path.split(separator: "/").dropLast().contains {
                $0.hasSuffix(".appex") || $0.hasSuffix(".app")
            }
        })
        var candidates = Set(paths.filter { $0.hasSuffix(".dylib") })
        var frameworks = Set<String>()
        for path in paths {
            let components = path.split(separator: "/")
            for index in components.indices.dropLast() where components[index].hasSuffix(".framework") {
                frameworks.insert(components.prefix(through: index).joined(separator: "/"))
            }
        }
        for framework in frameworks.sorted() {
            try Task.checkCancellation()
            let folder = app.appendingPathComponent(framework, isDirectory: true)
            let manifest = framework + "/Info.plist"
            let name: String
            if paths.contains(manifest) {
                let url = folder.appendingPathComponent("Info.plist")
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0, UInt64(size) <= ArchiveLimits().maximumMetadataSize,
                      let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
                      let executable = plist["CFBundleExecutable"] as? String,
                      ArchivePathValidator.isSafe(executable), !executable.contains("/") else {
                    throw embeddedFailure(framework)
                }
                name = executable
            } else {
                name = folder.deletingPathExtension().lastPathComponent
            }
            let executable = framework + "/" + name
            guard paths.contains(executable) else { throw embeddedFailure(framework) }
            candidates.insert(executable)
        }
        var compatible = main
        var report: [EmbeddedLibrary] = []
        var linkage: [ImageLinkage] = []
        for relative in candidates.sorted() {
            try Task.checkCancellation()
            let url = app.appendingPathComponent(relative)
            let slices: [IPAPluginMachO.Slice]
            do {
                slices = try IPAPluginMachO.read(url, fileType: 6, ignoringLegacyArchitectures: true)
                    .filter(IPAPluginMachO.isDeviceIOS)
                    .filter { ["arm64", "arm64e"].contains(IPAPluginMachO.architectureName($0)) }
            } catch { throw embeddedFailure(relative) }
            guard !slices.isEmpty, slices.allSatisfy({ !hasEncryptedOrMalformedEncryptionInfo($0) }) else {
                throw embeddedFailure(relative)
            }
            linkage.append(contentsOf: slices.map { imageLinkage($0, path: relative) })
            compatible = compatible.filter { executable in
                slices.contains { IPAPluginMachO.matchesArchitecture($0, executable: executable) }
            }
            guard !compatible.isEmpty else { throw embeddedFailure(relative) }
            let relevant = slices.filter { library in
                compatible.contains { IPAPluginMachO.matchesArchitecture(library, executable: $0) }
            }
            let version = try minimumVersion(declared: nil, slices: relevant, supportedOS: supportedOS)
            report.append(EmbeddedLibrary(relativePath: relative,
                                          architectures: Set(relevant.map(IPAPluginMachO.architectureName)).sorted(),
                                          minimumOS: version,
                                          hasSignature: relevant.allSatisfy { $0.commands.contains { word($0, at: 0) == 0x1d } }))
        }
        return (report, linkage)
    }

    /// Validates an imported plugin without loading it. Architecture and OS checks
    /// do not establish code-signature validity or runtime compatibility.
    static func inspectPlugin(_ url: URL, supportedOS: OperatingSystemVersion) throws -> EmbeddedLibrary {
        let slices = try IPAPluginMachO.read(url, fileType: 6, ignoringLegacyArchitectures: true)
            .filter(IPAPluginMachO.isDeviceIOS)
            .filter { ["arm64", "arm64e"].contains(IPAPluginMachO.architectureName($0)) }
        guard !slices.isEmpty, slices.allSatisfy({ !hasEncryptedOrMalformedEncryptionInfo($0) }) else {
            throw embeddedFailure(url.lastPathComponent)
        }
        let minimum = try minimumVersion(declared: nil, slices: slices, supportedOS: supportedOS)
        return .init(relativePath: url.lastPathComponent,
                     architectures: Set(slices.map(IPAPluginMachO.architectureName)).sorted(),
                     minimumOS: minimum,
                     hasSignature: slices.allSatisfy { $0.commands.contains { word($0, at: 0) == 0x1d } })
    }

    private static func embeddedFailure(_ path: String) -> ImportFailure {
        ImportFailure(title: "Box 运行准备未通过", reason: "内置动态库不兼容、受加密保护或格式无效：\(path)",
                      recovery: "检查 IPA 中的 Frameworks 和动态库后重新导入。", code: "SEAL-BOX-014")
    }

    static let maximumExpandedSize: UInt64 = 8 * 1_024 * 1_024 * 1_024

    static func validateLayout(_ archive: Archive, encoding: IPAArchivePathEncoding) throws -> [String: Entry] {
        guard (1...50_000).contains(archive.entryCount) else { throw invalidArchive }
        var entries: [String: Entry] = [:]
        var declaredPaths = Set<String>()
        var directories: [String: String] = [:]
        var occupiedFiles = Set<String>()
        var expanded: UInt64 = 0
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            let path = encoding.path(for: entry)
            let pathWithoutTrailingSlash = entry.type == .directory && path.hasSuffix("/") ? String(path.dropLast()) : path
            guard index < 50_000, path.utf8.count <= 1_024, !path.contains("//"),
                  ArchivePathValidator.isSafe(pathWithoutTrailingSlash),
                  entry.type == .file || entry.type == .directory,
                  expanded <= maximumExpandedSize,
                  entry.uncompressedSize <= maximumExpandedSize - expanded,
                  entry.uncompressedSize / max(1, entry.compressedSize) <= 1_100 else { throw invalidArchive }
            let key = pathKey(pathWithoutTrailingSlash)
            guard declaredPaths.insert(key).inserted else { throw invalidArchive }
            let parts = pathWithoutTrailingSlash.split(separator: "/")
            let directoryCount = entry.type == .directory ? parts.count : parts.count - 1
            var ancestor = ""
            for component in parts.prefix(directoryCount) {
                ancestor = ancestor.isEmpty ? String(component) : ancestor + "/" + component
                let ancestorKey = pathKey(ancestor)
                guard !occupiedFiles.contains(ancestorKey),
                      directories[ancestorKey].map({ $0.utf8.elementsEqual(ancestor.utf8) }) ?? true else {
                    throw invalidArchive
                }
                directories[ancestorKey] = ancestor
            }
            if entry.type == .file {
                guard directories[key] == nil, occupiedFiles.insert(key).inserted else { throw invalidArchive }
                entries[path] = entry
            } else {
                guard entry.uncompressedSize == 0 else { throw invalidArchive }
            }
            expanded += entry.uncompressedSize
        }
        guard UInt64(declaredPaths.count) == archive.entryCount else { throw invalidArchive }
        return entries
    }

    private static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func validatedData(_ entry: Entry, in archive: Archive) throws -> Data {
        var data = Data()
        let crc = try archive.extract(entry) { chunk in
            guard UInt64(chunk.count) <= entry.uncompressedSize - UInt64(data.count) else { throw invalidArchive }
            data.append(chunk)
        }
        guard crc == entry.checksum, UInt64(data.count) == entry.uncompressedSize else { throw invalidArchive }
        return data
    }

    static func validate(_ entry: Entry, in archive: Archive, writingTo output: FileHandle?) throws {
        var remaining = entry.uncompressedSize
        let crc = try archive.extract(entry) { data in
            try Task.checkCancellation()
            guard UInt64(data.count) <= remaining else { throw invalidArchive }
            remaining -= UInt64(data.count)
            try output?.write(contentsOf: data)
        }
        guard crc == entry.checksum, remaining == 0 else { throw invalidArchive }
    }

    private static func minimumVersion(
        declared: String?, slices: [IPAPluginMachO.Slice], supportedOS: OperatingSystemVersion
    ) throws -> String {
        var versions: [[Int]] = []
        if let declared {
            let parts = declared.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { Int($0) }
            guard (1...3).contains(parts.count), numbers.count == parts.count,
                  numbers.allSatisfy({ $0 >= 0 }) else { throw invalidArchive }
            versions.append(numbers + Array(repeating: 0, count: 3 - numbers.count))
        }
        for command in slices.flatMap(\.commands) {
            let id = word(command, at: 0)
            let raw: UInt32
            switch id {
            case 0x32: raw = word(command, at: 12)
            case 0x25: raw = word(command, at: 8)
            default: continue
            }
            versions.append([Int(raw >> 16), Int((raw >> 8) & 255), Int(raw & 255)])
        }
        guard let minimum = versions.max(by: { $0.lexicographicallyPrecedes($1) }) else { throw invalidArchive }
        let current = [supportedOS.majorVersion, supportedOS.minorVersion, supportedOS.patchVersion]
        let label = minimum.map(String.init).joined(separator: ".")
        guard !current.lexicographicallyPrecedes(minimum) else {
            throw failure("此 IPA 至少需要 iOS \(label)。", code: "SEAL-BOX-004")
        }
        return label
    }

    private static func word(_ bytes: Data, at offset: Int) -> UInt32 {
        guard bytes.count >= offset + 4 else { return 0 }
        return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian
    }

    private static var invalidArchive: ImportFailure {
        failure("IPA 已损坏，或包含不安全、重复或超出限制的归档内容。", code: "SEAL-BOX-001")
    }

    private static func failure(_ reason: String, code: String) -> ImportFailure {
        ImportFailure(title: "无法导入 Box", reason: reason, recovery: "选择其他 IPA", code: code)
    }
}
