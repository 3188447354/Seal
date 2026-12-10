import Foundation
import CryptoKit

/// Box imports are independent of the signing library and of credential type.
/// This store retains original IPA bytes only; it does not authorize execution.
struct BoxImportedApp: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let version: String
    let bundleIdentifier: String
    let size: Int64
    let iconData: Data?
    let sha256: String
    let createdAt: Date
    let containerID: UUID
    let warnings: [String]
}

enum BoxImportError: LocalizedError {
    case duplicate
    case invalidFile
    case damagedRecord

    var errorDescription: String? {
        switch self {
        case .duplicate: "相同 IPA 已导入 Box。"
        case .invalidFile: "无法读取有效的 IPA 文件。"
        case .damagedRecord: "Box 应用记录或原始 IPA 不完整，请保留数据并联系开发者。"
        }
    }
}

struct BoxGuestArchiveSource: Sendable {
    let url: URL
    let bundleIdentifier: String
    let byteCount: UInt64
    let sha256: String
}

struct BoxAuthorizedGuestArchive: Sendable {
    let source: BoxGuestArchiveSource
    let workspace: URL
}

actor BoxImportLibrary {
    private let root: URL
    private let fileStore: AppFileStore?
    private let files = FileManager.default
    private let protector = CompleteFileProtector()

    init(root: URL, fileStore: AppFileStore? = nil) {
        self.root = root
        self.fileStore = fileStore
    }

    static func live() -> BoxImportLibrary {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // New versioned root: never interpret or migrate old Box directories.
        return BoxImportLibrary(root: support.appendingPathComponent("Seal/BoxV2/Library", isDirectory: true))
    }

    func list() throws -> [BoxImportedApp] {
        try ensureRoot()
        let directories = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return try directories.compactMap { directory -> BoxImportedApp? in
            guard let id = UUID(uuidString: directory.lastPathComponent) else { return nil }
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw BoxImportError.damagedRecord }
            let metadata = directory.appendingPathComponent("Record.json")
            let ipa = directory.appendingPathComponent("Original.ipa")
            let metaValues = try metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            let ipaValues = try ipa.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard metaValues.isRegularFile == true, metaValues.isSymbolicLink == false,
                  ipaValues.isRegularFile == true, ipaValues.isSymbolicLink == false else {
                throw BoxImportError.damagedRecord
            }
            let record = try JSONDecoder().decode(BoxImportedApp.self, from: Data(contentsOf: metadata))
            guard record.id == id, let size = ipaValues.fileSize, Int64(size) == record.size else {
                throw BoxImportError.damagedRecord
            }
            _ = try BoxContainerStore(appDirectory: directory, record: record).load()
            return record
        }.sorted { $0.createdAt > $1.createdAt }
    }

    func importIPA(_ source: URL) async throws -> BoxImportedApp {
        let store: AppFileStore
        if let fileStore { store = fileStore } else { store = try AppFileStore.live() }
        let staged = try await store.stage(sourceURL: source)
        let pending = root.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        var stageCleaned = false
        do {
            try Task.checkCancellation()
            let parsed = try IPAParserService().parse(url: staged.url)
            let hash = try Self.digest(staged.url)
            let existing = try list()
            guard !existing.contains(where: { $0.sha256 == hash }) else { throw BoxImportError.duplicate }
            let record = BoxImportedApp(id: UUID(), name: parsed.name, version: parsed.version,
                                       bundleIdentifier: parsed.bundleIdentifier, size: parsed.fileSize,
                                       iconData: parsed.iconData, sha256: hash, createdAt: Date(),
                                       containerID: UUID(), warnings: parsed.importWarnings)
            guard record.size > 0 else { throw BoxImportError.invalidFile }
            try files.createDirectory(at: pending, withIntermediateDirectories: false)
            try protector.protect(pending)
            let original = pending.appendingPathComponent("Original.ipa")
            try files.copyItem(at: staged.url, to: original)
            try protector.protect(original)
            let container = pending.appendingPathComponent("Containers/" + record.containerID.uuidString, isDirectory: true)
            try files.createDirectory(at: container, withIntermediateDirectories: true)
            try protector.protect(container)
            let metadata = pending.appendingPathComponent("Record.json")
            try JSONEncoder().encode(record).write(to: metadata, options: .atomic)
            try protector.protect(metadata)
            try await store.cancel(staged)
            stageCleaned = true
            try Task.checkCancellation()
            // The actor may have reentered while cleaning the shared staging
            // transaction. Check again before publishing the directory.
            guard try !list().contains(where: { $0.sha256 == hash }) else { throw BoxImportError.duplicate }
            try files.moveItem(at: pending, to: root.appendingPathComponent(record.id.uuidString, isDirectory: true))
            return record
        } catch {
            try? files.removeItem(at: pending)
            if !stageCleaned { try await store.cancel(staged) }
            throw error
        }
    }

    /// Run the preparation pipeline without authorizing execution or retaining a
    /// temporary copy. Future signing must consume a fresh prepared workspace.
    func preflightGuest(_ id: UUID) throws -> [String] {
        guard let record = try list().first(where: { $0.id == id }) else {
            throw BoxImportError.damagedRecord
        }
        let appDirectory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let original = appDirectory.appendingPathComponent("Original.ipa")
        guard try Self.digest(original) == record.sha256 else { throw BoxImportError.damagedRecord }
        let workspace = appDirectory.appendingPathComponent(".prepare-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: workspace) }
        try protector.protect(workspace)
        return try BoxGuestPrepare().prepare(ipa: original, workspace: workspace,
                                             expectedBundleID: record.bundleIdentifier).architectures
    }

    /// A source descriptor for a verified catalog record. Only a read-only
    /// file handle and a bounded manifest leave the host process.
    func archiveSource(_ id: UUID, containerID: UUID) throws -> BoxGuestArchiveSource {
        guard let record = try list().first(where: { $0.id == id }),
              try containerStore(record).load().activeID == containerID,
              record.size > 0 else { throw BoxImportError.damagedRecord }
        let original = root.appendingPathComponent(id.uuidString).appendingPathComponent("Original.ipa")
        return BoxGuestArchiveSource(url: original, bundleIdentifier: record.bundleIdentifier,
                                     byteCount: UInt64(record.size), sha256: record.sha256)
    }

    /// Produce a verified, separately signed archive only when an existing
    /// provisioning profile authorizes the original Guest Bundle ID.
    /// Caller owns workspace cleanup. Original.ipa and data are never altered.
    func prepareAuthorizedGuestArchive(_ request: BoxLiveProcessRequest,
                                       hostBundle: URL, hostExecutable: URL) async throws -> BoxAuthorizedGuestArchive {
        let source = try archiveSource(request.appID, containerID: request.containerID)
        guard try Self.digest(source.url) == source.sha256 else { throw BoxImportError.damagedRecord }
        let appDirectory = root.appendingPathComponent(request.appID.uuidString, isDirectory: true)
        let workspace = appDirectory.appendingPathComponent(".signed-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: workspace, withIntermediateDirectories: false)
        do {
            try protector.protect(workspace)
            let expanded = workspace.appendingPathComponent("Expanded", isDirectory: true)
            try files.createDirectory(at: expanded, withIntermediateDirectories: false)
            let guest = try BoxGuestPrepare().prepare(ipa: source.url, workspace: expanded,
                                                     expectedBundleID: source.bundleIdentifier)
            guard Set(guest.architectures) == Set(request.architectures) else { throw BoxImportError.damagedRecord }
            let signing = BoxSigning()
            let host = try signing.inspectInstalledHost(bundleURL: hostBundle, executableURL: hostExecutable)
            let profile = try Data(contentsOf: hostBundle.appendingPathComponent("embedded.mobileprovision"))
            try await signing.signAuthorizedGuest(guest, host: host, hostProfileData: profile, vault: KeychainVault())
            try Task.checkCancellation()
            // Actor reentrancy while the signer was active must not switch
            // the requested data container or change the source identity.
            guard try archiveSource(request.appID, containerID: request.containerID).sha256 == source.sha256 else {
                throw BoxImportError.damagedRecord
            }
            let output = workspace.appendingPathComponent("Guest.ipa")
            try SigningWorkspace.writeIPA(from: expanded.appendingPathComponent("Payload"), to: output)
            try protector.protect(output)
            let values = try output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                  UInt64(size) <= BoxGuestArchiveManifest.maximumBytes else { throw BoxImportError.invalidFile }
            let hash = try Self.digest(output)
            try files.removeItem(at: expanded)
            return BoxAuthorizedGuestArchive(source: .init(url: output, bundleIdentifier: source.bundleIdentifier,
                                               byteCount: UInt64(size), sha256: hash), workspace: workspace)
        } catch {
            try? files.removeItem(at: workspace)
            throw error
        }
    }

    func discardAuthorizedGuestArchive(_ archive: BoxAuthorizedGuestArchive) {
        // Only delete the uniquely named temporary workspace under this library.
        guard archive.workspace.lastPathComponent.hasPrefix(".signed-"),
              archive.workspace.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        try? files.removeItem(at: archive.workspace)
    }

    /// Host signing metadata is checked on the library actor, not the UI thread.
    /// No private material is transferred to the imported application.
    func inspectHostSigning(bundleURL: URL, executableURL: URL) async throws -> BoxHostSigningIdentity {
        let signing = BoxSigning()
        var identity = try signing.inspectInstalledHost(bundleURL: bundleURL, executableURL: executableURL)
        identity.matchingLocalCertificate = try await signing.checkLocalMaterial(identity, vault: KeychainVault())
        return identity
    }

    /// Prepare only the selected record's own data directories, without
    /// redirecting system APIs or moving existing container data.
    func initializeLaunchEnvironment(_ appID: UUID) throws -> BoxLaunchEnvironment {
        guard let record = try list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        let store = containerStore(record)
        let index = try store.load()
        try store.synchronizeLCMetadata(index)
        return try BoxLaunchEnvironment.initialize(appID: appID, containerID: index.activeID, libraryRoot: root)
    }

    private func containerStore(_ record: BoxImportedApp) -> BoxContainerStore {
        BoxContainerStore(appDirectory: root.appendingPathComponent(record.id.uuidString, isDirectory: true), record: record)
    }

    func containerPresentation(_ id: UUID) throws -> BoxContainerPresentation {
        guard let record = try list().first(where: { $0.id == id }) else { throw BoxImportError.damagedRecord }
        return try containerStore(record).presentation()
    }

    func performContainerAction(appID: UUID, action: BoxContainerAction, name: String? = nil,
                                backup: URL? = nil) throws -> BoxContainerOperationResult {
        guard let record = try list().first(where: { $0.id == appID }) else { throw BoxImportError.damagedRecord }
        return try containerStore(record).perform(action, name: name, backup: backup)
    }

    private func ensureRoot() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw BoxImportError.damagedRecord }
        try protector.protect(root)
    }

    private static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
