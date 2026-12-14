import Foundation
import ZIPFoundation

struct BoxContainerEntry: Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    let createdAt: Date
    /// Assigned keychain group suffix (1...127); nil in records written
    /// before allocation existed, filled in by synchronizeLCMetadata.
    var keychainGroupId: Int? = nil
}

struct BoxContainerIndex: Codable, Equatable, Sendable {
    var activeID: UUID
    var entries: [BoxContainerEntry]
}

struct BoxContainerOperationResult: Sendable {
    let presentation: BoxContainerPresentation
    var backupURL: URL? = nil
}

enum BoxContainerError: LocalizedError {
    case invalidIndex, invalidName, invalidOperation, unsafeData, invalidBackup, insufficientSpace
    case keychainGroupUnavailable

    var code: String? {
        switch self {
        case .keychainGroupUnavailable: "SEAL-BOX-511"
        default: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .keychainGroupUnavailable:
            return "容器过多，已没有可用的钥匙串隔离组，无法启动。请删掉不用的容器后再试。（SEAL-BOX-511）"
        case .invalidIndex: "容器记录不完整，已停止操作并保留数据。"
        case .invalidName: "请输入 1–64 个字符的有效容器名称。"
        case .invalidOperation: "容器不存在、不是当前容器，或不能删除最后一个容器。"
        case .unsafeData: "容器包含不支持的文件类型或不安全路径。"
        case .invalidBackup: "备份无效、已损坏或与当前应用不匹配。"
        case .insufficientSpace: "剩余存储空间不足。"
        }
    }
}

/// All operations are serialized by BoxImportLibrary. Index publication is atomic.
/// No Guest is running in the current V2 implementation.
struct BoxContainerStore {
    let appDirectory: URL
    let record: BoxImportedApp
    private let fm = FileManager.default
    private var indexURL: URL { appDirectory.appendingPathComponent("ContainerIndex.json") }
    private var base: URL { appDirectory.appendingPathComponent("Containers", isDirectory: true) }

    private func checkedDirectory(_ url: URL) throws {
        let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard v.isDirectory == true, v.isSymbolicLink == false else { throw BoxContainerError.unsafeData }
    }

    private func checkedFile(_ url: URL) throws {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard v.isRegularFile == true, v.isSymbolicLink == false else { throw BoxContainerError.unsafeData }
    }

    private func path(_ id: UUID) -> URL { base.appendingPathComponent(id.uuidString, isDirectory: true) }

    func load() throws -> BoxContainerIndex {
        try checkedDirectory(appDirectory)
        try checkedDirectory(base)
        let files = try fm.contentsOfDirectory(atPath: appDirectory.path)
        let index: BoxContainerIndex
        if files.contains(indexURL.lastPathComponent) {
            try checkedFile(indexURL)
            let size = try indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 2 * 1024 * 1024 else { throw BoxContainerError.invalidIndex }
            index = try JSONDecoder().decode(BoxContainerIndex.self, from: Data(contentsOf: indexURL))
        } else {
            index = BoxContainerIndex(activeID: record.containerID,
                entries: [.init(id: record.containerID, name: "默认容器", createdAt: record.createdAt)])
        }
        guard !index.entries.isEmpty, index.entries.count <= 512,
              Set(index.entries.map(\.id)).count == index.entries.count,
              index.entries.contains(where: { $0.id == index.activeID }) else { throw BoxContainerError.invalidIndex }
        for entry in index.entries {
            guard try Self.normalizedName(entry.name) == entry.name else { throw BoxContainerError.invalidIndex }
            try checkedDirectory(path(entry.id))
        }
        return index
    }

    private func save(_ index: BoxContainerIndex) throws {
        try JSONEncoder().encode(index).write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Keychain group suffixes the host entitlements declare for Guests:
    /// 1...127. Suffix 0 is not declared, and the bare group
    /// (com.mjorb.seal.box.shared, written as -1) is Seal's own credential
    /// group, so a Guest container must never be assigned 0 or -1.
    static let keychainGroupRange = 1...127

    /// Assign a group to every entry that lacks a valid, unique one
    /// (missing, -1, 0, out of range, or duplicated within this app).
    /// The starting point is hashed from the container UUID so different
    /// apps spread across the range instead of all landing on the same
    /// group, then probes forward avoiding groups used by this app.
    /// Deterministic: the same index always allocates the same groups,
    /// which keeps recovery and tests reproducible. Entries that cannot
    /// be assigned (range exhausted) keep nil; callers on the launch path
    /// must treat that as an error, never as the bare group.
    /// Returns whether any entry changed.
    @discardableResult
    static func assignKeychainGroups(to entries: inout [BoxContainerEntry]) -> Bool {
        var used = Set<Int>()
        var changed = false
        // First pass: keep the first holder of each valid group.
        for index in entries.indices {
            guard let group = entries[index].keychainGroupId,
                  keychainGroupRange.contains(group), !used.contains(group) else { continue }
            used.insert(group)
        }
        for index in entries.indices {
            if let group = entries[index].keychainGroupId,
               keychainGroupRange.contains(group),
               entries.firstIndex(where: { $0.keychainGroupId == group }) == index {
                continue
            }
            var assigned: Int?
            let start = keychainGroupRange.lowerBound
                + Int(Self.groupSeed(entries[index].id) % UInt64(keychainGroupRange.count))
            for offset in 0..<keychainGroupRange.count {
                let candidate = keychainGroupRange.lowerBound
                    + (start - keychainGroupRange.lowerBound + offset) % keychainGroupRange.count
                if !used.contains(candidate) { assigned = candidate; break }
            }
            if entries[index].keychainGroupId != assigned {
                entries[index].keychainGroupId = assigned
                changed = true
            }
            if let assigned { used.insert(assigned) }
        }
        return changed
    }

    private static func groupSeed(_ id: UUID) -> UInt64 {
        // FNV-1a over the UUID bytes; stable across launches and devices.
        let bytes = id.uuid
        let raw: [UInt8] = [bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7,
                            bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15]
        return raw.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }

    /// Rebuild the LC metadata from authoritative records, including after
    /// interruption between an index commit and its derived metadata write.
    /// Missing/invalid keychain groups are allocated and persisted first.
    /// When `activeContainerID` is given (launch path), that container must
    /// end up with a group in 1...127: if none is available this throws
    /// SEAL-BOX-511 and never writes -1/0 into the active container's
    /// plist, so a Guest can never fall back to Seal's own bare group.
    func synchronizeLCMetadata(_ index: BoxContainerIndex,
                               activeContainerID: UUID? = nil) throws {
        var updated = index
        if Self.assignKeychainGroups(to: &updated.entries) {
            try save(updated)
        }
        var activeUnassigned = false
        for entry in updated.entries {
            if let group = entry.keychainGroupId, Self.keychainGroupRange.contains(group) {
                try BoxLCContainerMetadata.write(directory: path(entry.id), name: entry.name,
                                                 appIdentifier: record.bundleIdentifier,
                                                 keychainGroupId: group)
            } else if entry.id == updated.activeID {
                // Never write -1/0 into the active container's plist, even
                // on non-launch paths; only the launch path throws for it.
                activeUnassigned = entry.id == activeContainerID
            } else {
                // Non-active containers may carry the -1 unassigned sentinel;
                // they are allocated before any launch that activates them.
                try BoxLCContainerMetadata.write(directory: path(entry.id), name: entry.name,
                                                 appIdentifier: record.bundleIdentifier,
                                                 keychainGroupId: -1)
            }
        }
        if activeUnassigned { throw BoxContainerError.keychainGroupUnavailable }
    }

    static func normalizedName(_ text: String) throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw BoxContainerError.invalidName
        }
        return name
    }

    private func walk(_ root: URL) throws -> [(String, URL, Bool, Int64)] {
        try checkedDirectory(root)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var traversalError: Error?
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
            options: [], errorHandler: { _, error in traversalError = error; return false }) else {
            throw BoxContainerError.unsafeData
        }
        var output: [(String, URL, Bool, Int64)] = []
        let prefix = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let v = try url.resourceValues(forKeys: Set(keys))
            guard v.isSymbolicLink == false, v.isDirectory == true || v.isRegularFile == true,
                  url.standardizedFileURL.path.hasPrefix(prefix) else { throw BoxContainerError.unsafeData }
            let relative = String(url.standardizedFileURL.path.dropFirst(prefix.count))
            guard ArchivePathValidator.isSafe(relative), output.count < 200_000 else { throw BoxContainerError.unsafeData }
            output.append((relative, url, v.isDirectory == true, Int64(v.fileSize ?? 0)))
        }
        if let traversalError { throw traversalError }
        return output
    }

    private func bytes(_ items: [(String, URL, Bool, Int64)]) throws -> Int64 {
        var result: Int64 = 0
        for item in items where !item.2 {
            let (sum, overflow) = result.addingReportingOverflow(item.3)
            guard !overflow, item.3 >= 0 else { throw BoxContainerError.unsafeData }
            result = sum
        }
        return result
    }

    private func space(_ bytes: UInt64, at url: URL) throws {
        let attributes = try fm.attributesOfFileSystem(forPath: url.path)
        guard let free = attributes[.systemFreeSize] as? NSNumber,
              free.uint64Value >= bytes else { throw BoxContainerError.insufficientSpace }
    }

    func presentation() throws -> BoxContainerPresentation {
        let index = try load()
        try synchronizeLCMetadata(index)
        return BoxContainerPresentation(containers: index.entries.map { entry in
            let items = try? walk(path(entry.id))
            return BoxContainerRowModel(id: entry.id, name: entry.name,
                relativePath: "BoxV2/Library/" + record.id.uuidString + "/Containers/" + entry.id.uuidString,
                size: items.flatMap { try? bytes($0) },
                cacheSize: items.flatMap { try? bytes($0.filter { $0.0.hasPrefix("Library/Caches/") }) },
                createdAt: entry.createdAt, isRunning: false)
        }, activeContainerID: index.activeID)
    }

    private func add(_ index: inout BoxContainerIndex, name: String, populate: (URL) throws -> Void) throws {
        guard index.entries.count < 512 else { throw BoxContainerError.invalidOperation }
        var entry = BoxContainerEntry(id: UUID(), name: try Self.normalizedName(name), createdAt: Date())
        // Allocate the keychain group up front (new, cloned and restored
        // containers alike) so the metadata written below already carries
        // it and the persisted entry matches. No group left: fail clearly
        // instead of ever using Seal's bare group.
        var probe = index.entries + [entry]
        Self.assignKeychainGroups(to: &probe)
        guard let group = probe.last?.keychainGroupId else {
            throw BoxContainerError.keychainGroupUnavailable
        }
        entry.keychainGroupId = group
        let pending = base.appendingPathComponent(".pending-" + entry.id.uuidString, isDirectory: true)
        let final = path(entry.id)
        try fm.createDirectory(at: pending, withIntermediateDirectories: false)
        var published = false
        defer {
            try? fm.removeItem(at: pending)
            if published { try? fm.removeItem(at: final) }
        }
        try CompleteFileProtector().protect(pending)
        try populate(pending)
        try BoxLCContainerMetadata.write(directory: pending, name: entry.name,
                                         appIdentifier: record.bundleIdentifier,
                                         keychainGroupId: group)
        try Task.checkCancellation()
        try fm.moveItem(at: pending, to: final)
        published = true
        index.entries.append(entry)
        index.activeID = entry.id
        try save(index)
        published = false
    }

    func perform(_ action: BoxContainerAction, name: String? = nil, backup: URL? = nil) throws -> BoxContainerOperationResult {
        var index = try load()
        let current = index.activeID
        func requireCurrent(_ id: UUID) throws {
            guard id == current else { throw BoxContainerError.invalidOperation }
        }
        var exported: URL?
        switch action {
        case .select(let id):
            guard index.entries.contains(where: { $0.id == id }) else { throw BoxContainerError.invalidOperation }
            index.activeID = id
            try save(index)
        case .createEmpty:
            try add(&index, name: name ?? "新容器") { _ in }
        case .clone(let id):
            try requireCurrent(id)
            let source = path(id)
            let items = try walk(source)
            try space(UInt64(try bytes(items)), at: base)
            try add(&index, name: name ?? "克隆容器") { target in
                for child in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                    try Task.checkCancellation()
                    if child.lastPathComponent == BoxLCContainerMetadata.filename { continue }
                    try fm.copyItem(at: child, to: target.appendingPathComponent(child.lastPathComponent))
                }
            }
        case .rename(let id):
            try requireCurrent(id)
            guard let i = index.entries.firstIndex(where: { $0.id == id }), let name else { throw BoxContainerError.invalidName }
            index.entries[i].name = try Self.normalizedName(name)
            try save(index)
        case .delete(let id):
            try requireCurrent(id)
            guard index.entries.count > 1 else { throw BoxContainerError.invalidOperation }
            _ = try walk(path(id))
            index.entries.removeAll { $0.id == id }
            guard let replacement = index.entries.first else { throw BoxContainerError.invalidIndex }
            index.activeID = replacement.id
            // Publish valid survivors first; a cleanup failure can leave an
            // unreferenced directory, never a catalog pointing to deleted data.
            try save(index)
            try fm.removeItem(at: path(id))
        case .clearCache(let id):
            try requireCurrent(id)
            let library = path(id).appendingPathComponent("Library", isDirectory: true)
            guard fm.fileExists(atPath: library.path) else { break }
            try checkedDirectory(library)
            let cache = library.appendingPathComponent("Caches", isDirectory: true)
            guard fm.fileExists(atPath: cache.path) else { break }
            _ = try walk(cache)
            for child in try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) {
                try fm.removeItem(at: child)
            }
        case .exportBackup(let id):
            try requireCurrent(id)
            exported = try exportBackup(id)
        case .importBackup:
            guard let backup else { throw BoxContainerError.invalidBackup }
            try add(&index, name: name ?? "恢复的容器") { target in
                try importBackup(backup, into: target)
            }
        }
        return BoxContainerOperationResult(presentation: try presentation(), backupURL: exported)
    }

    private struct BackupManifest: Codable {
        let version: Int
        let bundleIdentifier: String
    }

    /// Portable data only; no original IPA, signing materials or catalog.
    private func exportBackup(_ id: UUID) throws -> URL {
        let source = path(id)
        let items = try walk(source)
        let folder = fm.temporaryDirectory.appendingPathComponent("BoxBackup-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try CompleteFileProtector().protect(folder)
            try space(UInt64(try bytes(items)), at: folder)
            let output = folder.appendingPathComponent("Box-Container.zip")
            let archive = try Archive(url: output, accessMode: .create)
            let metadata = try JSONEncoder().encode(BackupManifest(version: 1, bundleIdentifier: record.bundleIdentifier))
            try archive.addEntry(with: "Manifest.json", type: .file, uncompressedSize: Int64(metadata.count), compressionMethod: .deflate) { position, size in
                let start = Int(position)
                return metadata.subdata(in: start..<(start + size))
            }
            for item in items {
                try Task.checkCancellation()
                if item.0 == BoxLCContainerMetadata.filename { continue }
                let entryPath = "Data/" + item.0 + (item.2 ? "/" : "")
                try archive.addEntry(with: entryPath, fileURL: item.1, compressionMethod: .deflate)
            }
            try CompleteFileProtector().protect(output)
            return output
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    private func importBackup(_ url: URL, into target: URL) throws {
        let archive = try Archive(url: url, accessMode: .read, pathEncoding: .utf8)
        var manifest: Entry?
        var entries: [(Entry, String)] = []
        var names = Set<String>()
        var expanded: UInt64 = 0
        for entry in archive {
            try Task.checkCancellation()
            let raw = entry.path(using: .utf8)
            guard ArchivePathValidator.isSafe(raw), entry.type != .symlink else { throw BoxContainerError.invalidBackup }
            if raw == "Manifest.json" {
                guard manifest == nil, entry.type == .file, entry.uncompressedSize <= 65_536 else { throw BoxContainerError.invalidBackup }
                manifest = entry
                continue
            }
            guard raw.hasPrefix("Data/"), entries.count < 200_000 else { throw BoxContainerError.invalidBackup }
            let relative = String(raw.dropFirst(5)).split(separator: "/").joined(separator: "/")
            guard ArchivePathValidator.isSafe(relative), names.insert(relative.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw BoxContainerError.invalidBackup
            }
            // Metadata from previous backups is not authoritative and must
            // not reintroduce an assigned keychain group or vendor identifier.
            let reserved = BoxLCContainerMetadata.filename.lowercased()
            let normalized = relative.lowercased()
            if normalized == reserved {
                guard entry.type == .file else { throw BoxContainerError.invalidBackup }
                continue
            }
            guard !normalized.hasPrefix(reserved + "/") else { throw BoxContainerError.invalidBackup }
            let (sum, overflow) = expanded.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow else { throw BoxContainerError.invalidBackup }
            expanded = sum
            entries.append((entry, relative))
        }
        guard let manifest else { throw BoxContainerError.invalidBackup }
        var data = Data()
        let crc = try archive.extract(manifest) { chunk in
            guard data.count <= 65_536, chunk.count <= 65_536 - data.count else { throw BoxContainerError.invalidBackup }
            data.append(chunk)
        }
        guard crc == manifest.checksum,
              let metadata = try? JSONDecoder().decode(BackupManifest.self, from: data),
              metadata.version == 1, metadata.bundleIdentifier == record.bundleIdentifier else {
            throw BoxContainerError.invalidBackup
        }
        try space(expanded, at: target)
        let prefix = target.standardizedFileURL.path + "/"
        // Create directory entries before files; all data is in a fresh staging tree.
        for (entry, relative) in entries.sorted(by: { a, b in
            if (a.0.type == .directory) != (b.0.type == .directory) { return a.0.type == .directory }
            return a.1.count < b.1.count
        }) {
            try Task.checkCancellation()
            let destination = target.appendingPathComponent(relative).standardizedFileURL
            guard destination.path.hasPrefix(prefix) else { throw BoxContainerError.invalidBackup }
            if entry.type == .directory && fm.fileExists(atPath: destination.path) {
                try checkedDirectory(destination)
                guard try archive.extract(entry, consumer: { _ in }) == entry.checksum else { throw BoxContainerError.invalidBackup }
            } else {
                guard !fm.fileExists(atPath: destination.path),
                      try archive.extract(entry, to: destination) == entry.checksum else { throw BoxContainerError.invalidBackup }
            }
        }
        _ = try walk(target)
    }
}
