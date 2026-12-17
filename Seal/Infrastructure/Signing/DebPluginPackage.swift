import Foundation
import SealArchive
import CodeSignKit

/// Owns the inspected files so confirmation injects exactly what the preview showed.
final class DebPluginPackage: Sendable, Identifiable {
    let id = UUID()
    let filename: String
    let files: [URL]
    struct Filter: Sendable {
        let source: URL
        let basename: String
        let bundles: [String]
        let executables: [String]

        var hasTargets: Bool { !bundles.isEmpty || !executables.isEmpty }

        static func targets(_ value: Any?) throws -> [String] {
            guard let value else { return [] }
            let values: [String]
            if let single = value as? String { values = [single] }
            else if let list = value as? [String] { values = list }
            else { throw IPAPluginEdit.failure("无法读取插件声明的适用应用。") }
            let names = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard values.isEmpty || !names.isEmpty else {
                throw IPAPluginEdit.failure("插件声明的目标为空，请检查插件版本。")
            }
            return names
        }
    }

    let filters: [Filter]
    private let directory: URL
    private let expandedSize: Int64

    convenience init(source: URL) throws {
        try self.init(source: source, zipDepth: 0)
    }

    private init(source: URL, zipDepth: Int) throws {
        let isZIP = source.pathExtension.lowercased() == "zip"
        filename = source.lastPathComponent
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SealPlugin-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let payload = directory.appendingPathComponent("data.tar")
            let control = directory.appendingPathComponent("control.tar")
            if !isZIP {
                var foundVersion = false
                var foundControl = false
                var foundPayload = false
                try Self.read(source, tar: false) { archive, path, _, size in
                    if path == "debian-binary" {
                        let version = directory.appendingPathComponent("debian-binary")
                        guard !foundVersion, size == 4 else { throw Self.invalid }
                        try Self.copyEntry(archive, size: size, to: version)
                        guard try String(contentsOf: version, encoding: .utf8) == "2.0\n" else { throw Self.invalid }
                        foundVersion = true
                    }
                    if path == "control.tar" || path.hasPrefix("control.tar.") {
                        guard !foundControl, size > 0, size <= 1024 * 1024 else { throw Self.invalid }
                        foundControl = true
                        try Self.copyEntry(archive, size: size, to: control)
                    }
                    if path == "data.tar" || path.hasPrefix("data.tar.") {
                        guard !foundPayload, size > 0 else { throw Self.invalid }
                        foundPayload = true
                        try Self.copyEntry(archive, size: size, to: payload)
                    }
                }
                guard foundVersion, foundControl, foundPayload else { throw Self.invalid }
                // Control entries describe package installation. Seal only imports payload
                // components, so maintainer scripts are never copied or run.
                try Self.read(control, tar: true) { _, _, _, size in
                    guard size >= 0, size <= 1024 * 1024 else { throw Self.invalid }
                }
            }

            let contents = directory.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: false)
            var expanded: Int64 = 0
            var written = Set<String>()
            var topLevel = Set<String>()
            var extractedFilters: [Filter] = []
            var unreadablePlists = Set<String>()
            var frameworkBinaries: [String: [String]] = [:]
            var validatedFrameworks = Set<String>()
            try Self.read(isZIP ? source : payload, tar: true, zip: isZIP) { archive, rawPath, regular, size in
                var path = rawPath
                while path.hasPrefix("./") { path.removeFirst(2) }
                if path.isEmpty || path == "." { return }
                guard ArchivePathValidator.isSafe(path) else { throw Self.invalid }
                guard regular else { return }
                guard size >= 0, size <= Self.byteLimit - expanded else { throw Self.invalid }
                expanded += size
                if isZIP && (path.hasPrefix("__MACOSX/") || (path as NSString).lastPathComponent == ".DS_Store") { return }
                let parts = path.split(separator: "/").map(String.init)
                guard let filename = parts.last else { return }
                let suffix = (filename as NSString).pathExtension.lowercased()
                let location = parts.dropLast().joined(separator: "/").lowercased()
                let libraryFolder = location.isEmpty || [
                    "library/mobilesubstrate/dynamiclibraries", "usr/lib/tweakinject", "usr/lib"
                ].contains { location == $0 || location.hasSuffix("/" + $0) }
                if isZIP && (suffix == "deb" || suffix == "zip") {
                    guard suffix != "zip" || zipDepth < 1 else { throw Self.invalid }
                    let nestedURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
                    try Self.copyEntry(archive, size: size, to: nestedURL)
                    defer { try? FileManager.default.removeItem(at: nestedURL) }
                    let package = try DebPluginPackage(source: nestedURL, zipDepth: zipDepth + 1)
                    guard package.expandedSize <= Self.byteLimit - expanded else { throw Self.invalid }
                    expanded += package.expandedSize
                    for file in package.files {
                        guard !written.contains(where: {
                            $0 == file.lastPathComponent.lowercased()
                                || $0.hasPrefix(file.lastPathComponent.lowercased() + "/")
                        }), !topLevel.contains(where: { $0.caseInsensitiveCompare(file.lastPathComponent) == .orderedSame }) else {
                            throw IPAPluginEdit.failure("插件包内有同名组件：\(file.lastPathComponent)。")
                        }
                        try FileManager.default.copyItem(at: file, to: contents.appendingPathComponent(file.lastPathComponent))
                        topLevel.insert(file.lastPathComponent)
                        if file.pathExtension.lowercased() == "framework" {
                            validatedFrameworks.insert(file.lastPathComponent)
                        }
                        written.insert(file.lastPathComponent.lowercased())
                    }
                    for filter in package.filters {
                        let copy = directory.appendingPathComponent(UUID().uuidString + ".plist")
                        try FileManager.default.copyItem(at: filter.source, to: copy)
                        extractedFilters.append(Filter(source: copy, basename: filter.basename,
                                                       bundles: filter.bundles, executables: filter.executables))
                    }
                    return
                }
                let relativePath: String
                let framework = parts.firstIndex(where: { $0.lowercased().hasSuffix(".framework") })
                if let framework, framework < parts.count - 1 {
                    let contents = parts[framework...]
                    guard !contents.dropFirst().contains(where: {
                        ["app", "appex", "framework", "dylib"].contains(($0 as NSString).pathExtension.lowercased())
                    }) else {
                        throw IPAPluginEdit.failure("Framework 含独立嵌套代码，请将依赖作为单独的插件组件提供。")
                    }
                    relativePath = contents.joined(separator: "/")
                } else if let bundle = parts.firstIndex(where: { $0.lowercased().hasSuffix(".bundle") }), bundle < parts.count - 1 {
                    let resources = parts[bundle...]
                    guard !resources.contains(where: { ["app", "appex", "framework", "dylib"].contains(($0 as NSString).pathExtension.lowercased()) }) else {
                        throw IPAPluginEdit.failure("插件资源包内包含独立可执行组件。")
                    }
                    relativePath = resources.joined(separator: "/")
                } else if suffix == "plist", isZIP || libraryFolder || parts.contains(where: {
                    ["dynamiclibraries", "tweakinject"].contains($0.lowercased())
                }) {
                    guard size <= 1024 * 1024 else { throw Self.invalid }
                    let filter = directory.appendingPathComponent(UUID().uuidString + ".plist")
                    try Self.copyEntry(archive, size: size, to: filter)
                    let basename = (filename as NSString).deletingPathExtension
                    let bytes = try Data(contentsOf: filter)
                    guard let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
                        unreadablePlists.insert(basename.lowercased())
                        return
                    }
                    if let declaration = plist["Filter"] {
                        guard let raw = declaration as? [String: Any] else {
                            unreadablePlists.insert(basename.lowercased())
                            return
                        }
                        extractedFilters.append(Filter(
                            source: filter, basename: basename,
                            bundles: try Filter.targets(raw["Bundles"]),
                            executables: try Filter.targets(raw["Executables"])
                        ))
                    }
                    return
                } else if filename.lowercased().hasSuffix(".dylib") {
                    guard isZIP || libraryFolder else { return }
                    relativePath = filename
                } else {
                    return
                }
                let key = relativePath.lowercased()
                if let separator = key.firstIndex(of: "/"), written.contains(String(key[..<separator])) {
                    throw Self.invalid
                }
                guard written.insert(key).inserted else { throw Self.invalid }
                let output = contents.appendingPathComponent(relativePath)
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.copyEntry(archive, size: size, to: output)
                if relativePath.contains("/"), MachOParser.isMachOBinary(at: output) {
                    let components = relativePath.split(separator: "/")
                    guard framework != nil, components.count == 2 else {
                        throw IPAPluginEdit.failure("插件资源包内包含独立可执行组件。")
                    }
                    frameworkBinaries[String(components[0]), default: []].append(String(components[1]))
                }
                topLevel.insert(String(relativePath.split(separator: "/")[0]))
            }
            // Ignore unrelated metadata, but never treat a broken companion filter as unrestricted.
            for name in topLevel where name.lowercased().hasSuffix(".dylib") {
                if unreadablePlists.contains(name.lowercased()) ||
                    unreadablePlists.contains((name as NSString).deletingPathExtension.lowercased()) {
                    throw IPAPluginEdit.failure("无法读取「\(name)」的配置文件，请重新下载插件。")
                }
            }
            for name in topLevel where name.lowercased().hasSuffix(".framework") && !validatedFrameworks.contains(name) {
                let info = contents.appendingPathComponent(name).appendingPathComponent("Info.plist")
                let executable = try IPAPluginEdit.frameworkExecutable(at: info)
                guard frameworkBinaries[name] == [executable] else {
                    throw IPAPluginEdit.failure("Framework「\(name)」的可执行文件与 Info.plist 不匹配。")
                }
            }
            guard topLevel.contains(where: { ["dylib", "framework", "bundle"].contains(($0 as NSString).pathExtension.lowercased()) }) else {
                throw IPAPluginEdit.failure("这个插件包没有动态库、Framework 或资源 Bundle。")
            }
            if !isZIP { try FileManager.default.removeItem(at: payload) }
            self.directory = directory
            expandedSize = expanded
            files = topLevel.sorted().map { contents.appendingPathComponent($0) }
            filters = extractedFilters
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static let byteLimit: Int64 = 128 * 1024 * 1024
    private static var invalid: ImportFailure {
        IPAPluginEdit.failure("插件包格式不受支持、内容不完整或超过大小限制。")
    }

    private static func read(
        _ url: URL,
        tar: Bool,
        zip: Bool = false,
        entry: (OpaquePointer, String, Bool, Int64) throws -> Void
    ) throws {
        guard let archive = archive_read_new() else { throw invalid }
        defer { archive_read_free(archive) }
        archive_read_support_filter_all(archive)
        if zip { archive_read_support_format_zip(archive) }
        else if tar { archive_read_support_format_tar(archive) }
        else { archive_read_support_format_ar(archive) }
        guard archive_read_open_filename(archive, url.path, 64 * 1024) == 0 else { throw invalid }
        var count = 0
        var item: OpaquePointer?
        while true {
            try Task.checkCancellation()
            let result = archive_read_next_header(archive, &item)
            if result == 1 { break }
            guard result == 0, let item, let raw = archive_entry_pathname(item),
                  let path = String(validatingCString: raw), count < 8192 else { throw invalid }
            count += 1
            let type = archive_entry_filetype(item)
            let isIndependentFile = type == 0o100000 && archive_entry_hardlink(item) == nil
            try entry(archive, path, isIndependentFile, archive_entry_size(item))
            guard archive_read_data_skip(archive) == 0 else { throw invalid }
        }
    }

    private static func copyEntry(_ archive: OpaquePointer, size: Int64, to url: URL) throws {
        guard size >= 0, size <= byteLimit,
              FileManager.default.createFile(atPath: url.path, contents: nil) else { throw invalid }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var remaining = size
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while remaining > 0 {
            try Task.checkCancellation()
            let length = min(buffer.count, Int(remaining))
            let count = buffer.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, length) }
            guard count > 0, count <= length else { throw invalid }
            try output.write(contentsOf: Data(buffer.prefix(count)))
            remaining -= Int64(count)
        }
    }
}
