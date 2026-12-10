import Foundation
import CryptoKit
import ZIPFoundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Owns the extension-private copy of exactly one guest archive. It does not
/// grant executable permissions or load the copied Mach-O.
final class BoxStagedArchive {
    let root: URL
    let bundleURL: URL
    let executableURL: URL

    private init(root: URL, bundleURL: URL, executableURL: URL) {
        self.root = root
        self.bundleURL = bundleURL
        self.executableURL = executableURL
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func receive(_ source: FileHandle, manifest: BoxGuestArchiveManifest,
                        parent: URL = FileManager.default.temporaryDirectory,
                        cancelled: () -> Bool = { false }) throws -> BoxStagedArchive {
        try manifest.validate()
        let fd = source.fileDescriptor
        var info = stat()
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, flags & O_ACCMODE == O_RDONLY,
              fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size >= 0, UInt64(info.st_size) == manifest.byteCount else {
            throw BoxLiveProcessError.archiveRejected
        }
        let fm = FileManager.default
        let root = parent.appendingPathComponent("BoxGuest-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        do {
            let ipa = root.appendingPathComponent("Original.ipa")
            try copyVerified(source, to: ipa, manifest: manifest, cancelled: cancelled)
            let expanded = root.appendingPathComponent("Expanded", isDirectory: true)
            try fm.createDirectory(at: expanded, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            let prepared = try extract(ipa, to: expanded, bundleIdentifier: manifest.bundleIdentifier, cancelled: cancelled)
            try fm.removeItem(at: ipa)
            return BoxStagedArchive(root: root, bundleURL: prepared.0, executableURL: prepared.1)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    private static func copyVerified(_ source: FileHandle, to url: URL,
                                     manifest: BoxGuestArchiveManifest, cancelled: () -> Bool) throws {
        let fm = FileManager.default
        let free = try fm.attributesOfFileSystem(forPath: url.deletingLastPathComponent().path)[.systemFreeSize] as? NSNumber
        guard (free?.uint64Value ?? 0) >= manifest.byteCount,
              fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw BoxLiveProcessError.archiveRejected
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try source.seek(toOffset: 0)
        var remaining = manifest.byteCount
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let length = Int(min(remaining, 1024 * 1024))
            guard let chunk = try source.read(upToCount: length), !chunk.isEmpty,
                  chunk.count <= length else { throw BoxLiveProcessError.archiveRejected }
            try output.write(contentsOf: chunk)
            hash.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
        guard (try source.read(upToCount: 1))?.isEmpty != false,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == manifest.sha256 else {
            throw BoxLiveProcessError.archiveRejected
        }
        try output.synchronize()
    }

    private static func extract(_ ipa: URL, to root: URL, bundleIdentifier: String, cancelled: () -> Bool) throws -> (URL, URL) {
        let archive = try Archive(url: ipa, accessMode: .read, pathEncoding: .utf8)
        let fm = FileManager.default
        let maximumExpanded: UInt64 = 8 * 1024 * 1024 * 1024
        var entries: [(Entry, String)] = []
        var names = Set<String>()
        var apps = Set<String>()
        var total: UInt64 = 0
        var entryCount = 0
        for entry in archive {
            entryCount += 1
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let raw = entry.path(using: .utf8)
            guard ArchivePathValidator.isSafe(raw), entry.type != .symlink,
                  raw.utf8.count <= 4096, entryCount <= 200_000 else {
                throw BoxLiveProcessError.archiveRejected
            }
            let components = raw.split(separator: "/")
            let normalized = components.joined(separator: "/")
            guard names.insert(normalized.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw BoxLiveProcessError.archiveRejected
            }
            let (sum, overflow) = total.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, sum <= maximumExpanded else { throw BoxLiveProcessError.archiveRejected }
            total = sum
            // Only Payload is extracted; external packaging metadata is ignored.
            guard components.first == "Payload", components.count >= 2 else { continue }
            guard components[1].lowercased().hasSuffix(".app") else { continue }
            apps.insert(String(components[1]))
            entries.append((entry, normalized))
        }
        guard apps.count == 1, let name = apps.first,
              let free = try fm.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber,
              free.uint64Value >= total else { throw BoxLiveProcessError.archiveRejected }
        let prefix = root.standardizedFileURL.path + "/"
        for (entry, relative) in entries.sorted(by: { a, b in
            if (a.0.type == .directory) != (b.0.type == .directory) { return a.0.type == .directory }
            return a.1.count < b.1.count
        }) {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let destination = root.appendingPathComponent(relative).standardizedFileURL
            guard destination.path.hasPrefix(prefix) else { throw BoxLiveProcessError.archiveRejected }
            if entry.type == .directory {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                guard try archive.extract(entry, consumer: { _ in }) == entry.checksum else {
                    throw BoxLiveProcessError.archiveRejected
                }
                continue
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: destination.path),
                  fm.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  !destination.hasDirectoryPath else { throw BoxLiveProcessError.archiveRejected }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var written: UInt64 = 0
            let crc = try archive.extract(entry) { chunk in
                if cancelled() { throw CancellationError() }
                guard UInt64(chunk.count) <= entry.uncompressedSize - written else {
                    throw BoxLiveProcessError.archiveRejected
                }
                try output.write(contentsOf: chunk)
                written += UInt64(chunk.count)
            }
            guard crc == entry.checksum, written == entry.uncompressedSize else {
                throw BoxLiveProcessError.archiveRejected
            }
        }
        let bundle = root.appendingPathComponent("Payload").appendingPathComponent(name, isDirectory: true)
        let plist = bundle.appendingPathComponent("Info.plist")
        let size = try plist.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let length = size.fileSize, (1...2_097_152).contains(length),
              let metadata = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
              metadata["CFBundleIdentifier"] as? String == bundleIdentifier,
              let executable = metadata["CFBundleExecutable"] as? String,
              ArchivePathValidator.isSafe(executable), !executable.contains("/") else {
            throw BoxLiveProcessError.archiveRejected
        }
        let binary = bundle.appendingPathComponent(executable)
        let values = try binary.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) >= 32 else {
            throw BoxLiveProcessError.archiveRejected
        }
        return (bundle, binary)
    }
}
