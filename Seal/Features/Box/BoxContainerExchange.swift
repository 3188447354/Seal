import CryptoKit
import Foundation
import ZIPFoundation

/// A scoped, round-trip exchange of persistent container files. No host
/// credentials, caches, temporary files, absolute paths or live entitlements.
enum BoxContainerExchange {
    struct Manifest: Codable, Sendable {
        let version: Int
        let launch: BoxLaunchDescriptor
        let files: [String: String]
        let base: [String: String]?
    }

    static let folders = ["Documents", "Library/Preferences", "Library/Application Support",
                          "Library/Caches", "tmp"]

    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "容器同步失败", reason: reason,
                      recovery: "重新导出所选容器并重试。", code: "SEAL-BOX-021")
    }

    static func includes(_ path: String) -> Bool {
        guard ArchivePathValidator.isSafe(path), !path.contains("//"), !path.hasSuffix("/") else { return false }
        return path == "Library" || ["Documents", "Library/Preferences", "Library/Application Support"].contains {
            path == $0 || path.hasPrefix($0 + "/")
        }
    }

    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func inventory(_ root: URL) throws -> [String: String] {
        let fm = FileManager.default
        let prefix = root.resolvingSymlinksInPath().path + "/"
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var enumerationError: Error?
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                              errorHandler: { _, error in enumerationError = error; return false }) else {
            throw failure("无法读取数据容器。")
        }
        var result: [String: String] = [:]
        var remaining = BoxArchiveInspection.maximumExpandedSize - ArchiveLimits().maximumMetadataSize
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = url.resolvingSymlinksInPath().path
            guard values.isSymbolicLink != true, path.hasPrefix(prefix) else {
                throw failure("容器包含不安全的路径。")
            }
            let relative = String(path.dropFirst(prefix.count))
            guard includes(relative) else { enumerator.skipDescendants(); continue }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, let size = values.fileSize, size >= 0,
                  UInt64(size) <= remaining, result.count < 49_999 else {
                throw failure("容器文件数量或大小超出限制。")
            }
            remaining -= UInt64(size)
            result[relative] = try digest(url)
        }
        if let enumerationError { throw enumerationError }
        return result
    }

    static func matches(_ a: BoxLaunchDescriptor, _ b: BoxLaunchDescriptor) -> Bool {
        a.version == b.version && a.guestID == b.guestID && a.containerID == b.containerID &&
        a.bundleIdentifier == b.bundleIdentifier && a.sha256 == b.sha256
    }

    static func write(_ root: URL, to output: URL, launch: BoxLaunchDescriptor,
                      base: [String: String]?) throws {
        let fm = FileManager.default
        let files = try inventory(root)
        let manifest = Manifest(version: 1, launch: launch, files: files, base: base)
        let encoded = try JSONEncoder().encode(manifest)
        guard UInt64(encoded.count) <= ArchiveLimits().maximumMetadataSize else {
            throw failure("同步清单过大。")
        }
        do {
            let archive = try Archive(url: output, accessMode: .create)
            for path in files.keys.sorted() {
                try Task.checkCancellation()
                try archive.addEntry(with: "Data/" + path, fileURL: root.appending(path: path))
            }
            try archive.addEntry(with: "Manifest.json", type: .file, uncompressedSize: Int64(encoded.count)) { offset, count in
                let start = Int(offset)
                return encoded.subdata(in: start..<(start + count))
            }
            _ = try BoxArchiveInspection.validateLayout(archive, encoding: .utf8)
            guard try inventory(root) == files else { throw failure("容器在导出时发生变化，请先停止写入。") }
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
    }

    /// Destination must be fresh, private staging. Every file is checked before
    /// the caller may publish it; no write occurs to an existing live container.
    static func extract(_ source: URL, to destination: URL, launch: BoxLaunchDescriptor,
                        returning: Bool) throws -> Manifest {
        let fm = FileManager.default
        let archive = try Archive(url: source, accessMode: .read)
        let entries = try BoxArchiveInspection.validateLayout(archive, encoding: .utf8)
        guard let entry = entries["Manifest.json"], entry.uncompressedSize <= ArchiveLimits().maximumMetadataSize,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: BoxArchiveInspection.validatedData(entry, in: archive)),
              manifest.version == 1, matches(manifest.launch, launch),
              (manifest.base != nil) == returning, entries.count == manifest.files.count + 1,
              !fm.fileExists(atPath: destination.path) else {
            throw failure("同步文件与当前应用、容器或 IPA 版本不匹配。")
        }
        for path in folders {
            try fm.createDirectory(at: destination.appending(path: path), withIntermediateDirectories: true)
        }
        for (path, hash) in manifest.files {
            try Task.checkCancellation()
            guard includes(path), let dataEntry = entries["Data/" + path], dataEntry.type == .file else {
                throw failure("同步包包含非法数据路径。")
            }
            let url = destination.appending(path: path, directoryHint: .notDirectory)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: url.path, contents: nil) else { throw failure("无法创建同步文件。") }
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try BoxArchiveInspection.validate(dataEntry, in: archive, writingTo: handle)
            }
            guard try digest(url) == hash else { throw failure("同步文件哈希不匹配。") }
        }
        guard try inventory(destination) == manifest.files else { throw failure("同步清单不完整。") }
        return manifest
    }
}
