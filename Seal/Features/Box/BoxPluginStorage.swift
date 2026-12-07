import Foundation

/// File-only plugin management. All calls are serialized by BoxLibrary.
/// Never loads a dynamic library, changes an IPA, or grants execution rights.
struct BoxPluginStorage {
    struct Record: Identifiable, Codable, Sendable {
        let id: UUID
        let name: String
        let sha256: String
        let size: Int64
        let architectures: [String]
        let minimumOS: String
        var enabled: Bool
    }

    let root: URL
    let supportedOS: OperatingSystemVersion
    let digest: (URL) throws -> String
    private let files = FileManager.default
    private static let maximumSize = 128 * 1024 * 1024
    private static let maximumCount = 64

    private var manifest: URL { root.appendingPathComponent("Plugins.json") }
    private func file(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".dylib") }

    func records() throws -> [Record] {
        guard files.fileExists(atPath: root.path) else { return [] }
        try checkRoot()
        guard files.fileExists(atPath: manifest.path) else { return [] }
        let values = try manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (1...1_048_576).contains(size) else { throw invalid() }
        let records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: manifest))
        guard records.count <= Self.maximumCount,
              Set(records.map(\.id)).count == records.count,
              Set(records.map(\.sha256)).count == records.count,
              records.allSatisfy({ (1...Int64(Self.maximumSize)).contains($0.size) && !$0.name.isEmpty && $0.name.count <= 255 }) else {
            throw invalid()
        }
        return records
    }

    @discardableResult
    func add(_ source: URL) throws -> Record {
        var records = try records()
        guard source.isFileURL, source.pathExtension.lowercased() == "dylib", records.count < Self.maximumCount,
              source.lastPathComponent.count <= 255 else { throw invalid() }
        let size = try checkedSize(source)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try checkRoot()
        let id = UUID()
        let target = file(id)
        let staged = root.appendingPathComponent(id.uuidString + ".tmp")
        defer { try? files.removeItem(at: staged) }
        try files.copyItem(at: source, to: staged)
        guard try checkedSize(staged) == size else { throw invalid() }
        let metadata = try BoxArchiveInspection.inspectPlugin(staged, supportedOS: supportedOS)
        let hash = try digest(staged)
        guard !records.contains(where: { $0.sha256 == hash }) else { throw invalid() }
        let record = Record(id: id, name: source.lastPathComponent, sha256: hash, size: size,
                            architectures: metadata.architectures, minimumOS: metadata.minimumOS, enabled: false)
        try Task.checkCancellation()
        try files.moveItem(at: staged, to: target)
        do {
            records.append(record)
            try save(records)
        } catch {
            try? files.removeItem(at: target)
            throw error
        }
        return record
    }

    /// Called under the host's exclusive Box lease, in manifest order.
    /// Revalidate enabled files; disabled plugins never enter a runtime copy.
    func enabledRuntimeFiles() throws -> [(record: Record, url: URL)] {
        try records().filter(\.enabled).map { record in
            let url = file(record.id)
            let parent = root.resolvingSymlinksInPath().path
            guard url.resolvingSymlinksInPath().path == parent + "/" + url.lastPathComponent,
                  try checkedSize(url) == record.size, try digest(url) == record.sha256 else { throw invalid() }
            _ = try BoxArchiveInspection.inspectPlugin(url, supportedOS: supportedOS)
            return (record, url)
        }
    }

    func setEnabled(_ enabled: Bool, id: UUID) throws {
        var records = try records()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw invalid() }
        if enabled {
            let record = records[index]
            let url = file(id)
            guard try checkedSize(url) == record.size, try digest(url) == record.sha256 else { throw invalid() }
            _ = try BoxArchiveInspection.inspectPlugin(url, supportedOS: supportedOS)
        }
        records[index].enabled = enabled
        try save(records)
    }

    func remove(_ id: UUID) throws {
        var records = try records()
        guard records.contains(where: { $0.id == id }) else { throw invalid() }
        records.removeAll { $0.id == id }
        // Commit metadata first. Failed cleanup can never re-enable deleted code.
        try save(records)
        try? files.removeItem(at: file(id))
    }

    func cleanUnreferencedFiles() throws {
        guard files.fileExists(atPath: root.path) else { return }
        let ids = Set(try records().map(\.id))
        for url in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  url.pathExtension == "tmp" || (url.pathExtension == "dylib" && !ids.contains(id)) else { continue }
            try files.removeItem(at: url)
        }
    }

    private func checkRoot() throws {
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw invalid() }
    }

    private func checkedSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (1...Self.maximumSize).contains(size) else { throw invalid() }
        return Int64(size)
    }

    private func save(_ records: [Record]) throws {
        try JSONEncoder().encode(records).write(to: manifest, options: .atomic)
    }

    private func invalid() -> ImportFailure {
        ImportFailure(title: "无法管理 Box 插件", reason: "插件文件无效、重复、已变更或超出管理限制。",
                      recovery: "选择可信的 dylib（单个不超过 128 MB，每应用最多 64 个）。", code: "SEAL-BOX-015")
    }
}
