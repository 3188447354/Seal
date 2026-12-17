import Foundation
import CodeSignKit
import ZIPFoundation

/// 只映射主应用的固定路径，资源名、插件路径和原始 ZIP 字节保持原样。
struct IPAImportLayout: Equatable, Sendable {
    let payload: String
    let app: String
    let info: String
    let canonicalApp: String

    init?(infoPath: String) {
        guard infoPath.suffix(10).lowercased() == "info.plist" else { return nil }
        let parts = infoPath.split(separator: "/", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count), !parts[0].isEmpty,
              parts[parts.count - 3].lowercased() == "payload",
              parts.last?.lowercased() == "info.plist",
              ArchivePathValidator.isSafe(infoPath),
              !IPAArchivePathPolicy.isPackagingMetadata(infoPath) else { return nil }
        let name = parts[parts.count - 2]
        guard name.count > 4, name.lowercased().hasSuffix(".app") else { return nil }
        payload = parts.dropLast(2).joined(separator: "/")
        app = String(name)
        info = infoPath
        canonicalApp = String(name.dropLast(4)) + ".app"
    }

    var isStandard: Bool { info == "Payload/\(canonicalApp)/Info.plist" }

    func normalized(_ raw: String) -> String {
        if raw == info { return "Payload/\(canonicalApp)/Info.plist" }
        if raw == payload { return "Payload" }
        guard raw.hasPrefix(payload + "/") else { return raw }
        let relative = raw.dropFirst(payload.count + 1)
        if relative == app || relative.hasPrefix(app + "/") {
            return "Payload/" + canonicalApp + relative.dropFirst(app.count)
        }
        return "Payload/" + relative
    }

    // 不能将两个不同的源目录合并到同一个 Payload。重复普通资源仍交给原有签名解包策略。
    func hasConflictingRoot(_ raw: String) -> Bool {
        if raw == payload { return false }
        guard raw.hasPrefix(payload + "/") else {
            return raw.split(separator: "/", maxSplits: 1).first?.lowercased() == "payload"
        }
        let relative = raw.dropFirst(payload.count + 1)
        guard let directory = relative.split(separator: "/", maxSplits: 1).first else { return false }
        return directory != app && directory.lowercased() == canonicalApp.lowercased()
    }
}

struct IPAArchivePathEncoding: Equatable, Sendable {
    static let utf8 = Self(foundationEncoding: .utf8)
    static let archiveDefault = Self(foundationEncoding: nil)

    let foundationEncoding: String.Encoding?
    var layout: IPAImportLayout?

    func path(for entry: Entry) -> String {
        let raw = foundationEncoding.map { entry.path(using: $0) } ?? entry.path
        // Dot components (`Payload/.`, `./Payload/`) and doubled
        // separators are lexically harmless; normalize before layout
        // mapping so every consumer sees the real relative path.
        // Unsafe paths pass through raw for the caller's rejection.
        let normalized = ArchivePathValidator.normalizedArchivePath(raw) ?? raw
        return layout?.normalized(normalized) ?? normalized
    }
}

enum IPAArchivePathPolicy {
    static func isPackagingMetadata(_ path: String) -> Bool {
        (ArchivePathValidator.normalizedArchivePath(path) ?? path)
            .split(separator: "/").contains {
            $0 == "__MACOSX" || $0 == ".DS_Store" || $0.hasPrefix("._")
        }
    }

    static func isMainInfoPlist(_ path: String) -> Bool {
        guard let normalized = ArchivePathValidator.normalizedArchivePath(path) else {
            return false
        }
        let components = normalized.split(separator: "/")
        return components.count == 3 && components[0] == "Payload"
            && components[1].lowercased().hasSuffix(".app") && components[2] == "Info.plist"
            && !isPackagingMetadata(normalized)
    }

    static func containsPayload(_ path: String) -> Bool {
        let path = ArchivePathValidator.normalizedArchivePath(path) ?? path
        if path == "Payload" || path.hasPrefix("Payload/") { return true }
        let parts = path.split(separator: "/", maxSplits: 2)
        return parts.first?.lowercased() == "payload"
            || (parts.count >= 2 && parts[1].lowercased() == "payload"
                && !isPackagingMetadata(path))
    }

    static func canImportDownloadedIPA(in archive: Archive) throws -> Bool {
        var hasPayload = false
        var nestedCount = 0
        for (index, entry) in archive.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            // "" is a root dot entry (`.` / `./`): harmless, names no file.
            guard let path = ArchivePathValidator.normalizedArchivePath(entry.path) else {
                return false
            }
            if !hasPayload && containsPayload(path) { hasPayload = true }
            if entry.type == .file, !isPackagingMetadata(path), path.lowercased().hasSuffix(".ipa") {
                nestedCount += 1
            }
        }
        if !hasPayload { return nestedCount == 1 }
        try Task.checkCancellation()
        let limit = ArchiveLimits().maximumMetadataSize
        return inspect(archive, using: .utf8, limit: limit)?.hasExecutable == true
            || inspect(archive, using: .archiveDefault, limit: limit)?.hasExecutable == true
    }

    static func selectEncoding(
        utf8Archive: Archive?,
        defaultArchive: Archive,
        maximumMetadataSize: UInt64
    ) -> IPAArchivePathEncoding {
        let utf8 = utf8Archive.flatMap { inspect($0, using: .utf8, limit: maximumMetadataSize) }
        if let utf8, utf8.hasExecutable { return utf8.encoding }
        let fallback = inspect(defaultArchive, using: .archiveDefault, limit: maximumMetadataSize)
        if let fallback, fallback.hasExecutable { return fallback.encoding }
        // 让解析器对缺失可执行文件、超大或损坏的 plist 给出原有的具体诊断。
        return utf8?.encoding ?? fallback?.encoding ?? .archiveDefault
    }

    private static func inspect(
        _ archive: Archive, using encoding: IPAArchivePathEncoding, limit: UInt64
    ) -> (encoding: IPAArchivePathEncoding, hasExecutable: Bool)? {
        var match: (Entry, IPAImportLayout)?
        for entry in archive where entry.type == .file {
            guard let layout = IPAImportLayout(infoPath: encoding.path(for: entry)) else { continue }
            guard match == nil else { return nil }
            match = (entry, layout)
        }
        guard let (entry, layout) = match else { return nil }
        var resolved = encoding
        if !layout.isStandard {
            for item in archive {
                let raw = encoding.path(for: item)
                guard raw.isEmpty || ArchivePathValidator.isSafe(raw),
                      !layout.hasConflictingRoot(raw) else { return nil }
            }
            resolved.layout = layout
        }
        let valid = entry.uncompressedSize <= limit && hasDeclaredMainExecutable(
            in: archive, infoEntry: entry, encoding: resolved, maximumMetadataSize: limit
        )
        return (resolved, valid)
    }

    private static func hasDeclaredMainExecutable(
        in archive: Archive,
        infoEntry: Entry,
        encoding: IPAArchivePathEncoding,
        maximumMetadataSize: UInt64
    ) -> Bool {
        var infoData = Data()
        do {
            _ = try archive.extract(infoEntry) { chunk in
                let currentSize = UInt64(infoData.count)
                guard currentSize <= maximumMetadataSize,
                      UInt64(chunk.count) <= maximumMetadataSize - currentSize else {
                    throw CocoaError(.fileReadTooLarge)
                }
                infoData.append(chunk)
            }
        } catch {
            return false
        }
        guard let info = try? PropertyListSerialization.propertyList(
            from: infoData,
            options: [],
            format: nil
        ) as? [String: Any],
        let executable = info["CFBundleExecutable"] as? String,
        executable.isEmpty == false,
        executable.contains("/") == false,
        executable.contains("\\") == false,
        executable.contains("\0") == false else { return false }

        let appRoot = encoding.path(for: infoEntry).split(separator: "/").dropLast().joined(separator: "/")
        let executablePath = "\(appRoot)/\(executable)"
        for entry in archive {
            if encoding.path(for: entry) == executablePath,
               entry.type == .file,
               entry.uncompressedSize > 0 {
                return true
            }
        }
        return false
    }
}

/// Only opened on demand by the App Group editor. Do not unpack resources or execute the IPA.
enum IPAAppGroupPreview {
    struct Target: Sendable {
        let id: String
        let permissions: SigningCompatibility.Snapshot
    }

    static func read(_ url: URL, bundleID: String) throws -> [Target] {
        let archive = try Archive(url: url, accessMode: .read)
        let limit = ArchiveLimits().maximumMetadataSize
        let encoding = IPAArchivePathPolicy.selectEncoding(
            utf8Archive: archive, defaultArchive: archive, maximumMetadataSize: limit
        )
        var main: Entry?
        var extensions: [Entry] = []
        for entry in archive where entry.type == .file {
            try Task.checkCancellation()
            let path = encoding.path(for: entry)
            if IPAArchivePathPolicy.isMainInfoPlist(path) {
                guard main == nil else { throw CocoaError(.fileReadCorruptFile) }
                main = entry
            } else if path.hasSuffix(".appex/Info.plist"), !IPAArchivePathPolicy.isPackagingMetadata(path) {
                extensions.append(entry)
            }
        }
        guard let main else { throw CocoaError(.fileReadCorruptFile) }
        let root = String(encoding.path(for: main).dropLast("Info.plist".count))
        var paths: [String: String] = [:]
        var ids: [String] = []
        var originalMain = ""
        for entry in [main] + extensions {
            let path = encoding.path(for: entry)
            guard path.hasPrefix(root), !path.hasPrefix(root + "Watch/"), !path.hasPrefix(root + "AppClips/") else { continue }
            guard entry.uncompressedSize <= limit else { throw CocoaError(.fileReadTooLarge) }
            var data = Data()
            let crc = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard UInt64(data.count + chunk.count) <= limit else { throw CocoaError(.fileReadTooLarge) }
                data.append(chunk)
            }
            guard crc == entry.checksum, UInt64(data.count) == entry.uncompressedSize,
                  let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let original = info["CFBundleIdentifier"] as? String, !original.isEmpty,
                  let binary = info["CFBundleExecutable"] as? String, !binary.contains("/"),
                  ArchivePathValidator.isSafe(binary) else { throw CocoaError(.fileReadCorruptFile) }
            if let ext = info["NSExtension"] as? [String: Any],
               let point = ext["NSExtensionPointIdentifier"] as? String,
               ["com.apple.app-clip", "com.apple.watchkit", "com.apple.watchkit2-extension"].contains(point) { continue }
            if ids.isEmpty { originalMain = original }
            let id = ids.isEmpty ? bundleID : BundleIDMapper().extensionBundleID(
                original: original, originalMainBundleID: originalMain, mappedMainBundleID: bundleID
            )
            guard !ids.contains(id) else { throw CocoaError(.fileReadCorruptFile) }
            paths[String(path.dropLast("Info.plist".count)) + binary] = id
            ids.append(id)
        }
        var result: [String: Target] = [:]
        for entry in archive where entry.type == .file {
            try Task.checkCancellation()
            guard let id = paths[encoding.path(for: entry)] else { continue }
            guard result[id] == nil else { throw CocoaError(.fileReadCorruptFile) }
            result[id] = Target(id: id, permissions: try readExecutable(entry, archive: archive))
        }
        guard ids.first == bundleID, result.count == ids.count else { throw CocoaError(.fileReadCorruptFile) }
        return ids.compactMap { result[$0] }
    }

    private static func readExecutable(_ entry: Entry, archive: Archive) throws -> SigningCompatibility.Snapshot {
        let fm = FileManager.default
        let file = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let required = SealStorageBudget.adding(SealStorageBudget.reserve, entry.uncompressedSize)
        guard SealStorageBudget.permits(available: SealStorageBudget.available(at: fm.temporaryDirectory), required: required),
              fm.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteOutOfSpace) }
        defer { try? fm.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var remaining = entry.uncompressedSize
        let crc = try archive.extract(entry, bufferSize: 256 * 1024) { chunk in
            try Task.checkCancellation()
            guard UInt64(chunk.count) <= remaining else { throw CocoaError(.fileReadTooLarge) }
            remaining -= UInt64(chunk.count)
            try handle.write(contentsOf: chunk)
        }
        guard remaining == 0, crc == entry.checksum else { throw CocoaError(.fileReadCorruptFile) }
        let xml = try MachOParser.entitlements(at: file)
        if xml.isEmpty { return [:] }
        guard let plist = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        return plist.compactMapValues(ProvisioningEntitlementValue.make)
    }
}
