import Foundation
import CryptoKit
import SealLCMetadata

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

/// A prepared Guest ready for the classic-mode launch request.
struct BoxLaunchTicket: Equatable, Sendable {
    let appID: UUID
    let containerID: UUID
}

/// Persisted description of the resident prepared Guest (Guest/Prepared.json).
/// dontInjectTweakLoader/segCountMismatch are conversion outputs recorded
/// for the runtime; they are not inputs to the invalidation check.
struct BoxPreparedGuestRecord: Codable, Equatable, Sendable {
    var version: Int
    var ipaSHA256: String
    var bundleIdentifier: String
    var certificateSHA256: String
    var certificateSerialNumber: String?
    var teamIdentifier: String
    var hostBundleIdentifier: String
    var patchRevision: Int
    var dontInjectTweakLoader: Bool
    var segCountMismatch: Bool
}

enum BoxGuestPipeline {
    /// Bump when conversion/signing output changes so resident Guests are
    /// re-prepared instead of reused.
    static let patchRevision = 1
    static let preparedVersion = 1

    /// Pure invalidation check: the resident Guest may be reused only when
    /// every identity input still matches and Guest/ holds exactly the one
    /// expected .app. Conversion output flags are not compared; they are
    /// determined by the IPA and patch revision already checked here.
    static func isCurrent(_ prepared: BoxPreparedGuestRecord?,
                          expected: BoxPreparedGuestRecord,
                          guestAppNames: [String]) -> Bool {
        guard let prepared else { return false }
        return prepared.version == expected.version
            && prepared.ipaSHA256 == expected.ipaSHA256
            && prepared.bundleIdentifier == expected.bundleIdentifier
            && prepared.certificateSHA256 == expected.certificateSHA256
            && prepared.certificateSerialNumber == expected.certificateSerialNumber
            && prepared.teamIdentifier == expected.teamIdentifier
            && prepared.hostBundleIdentifier == expected.hostBundleIdentifier
            && prepared.patchRevision == expected.patchRevision
            && guestAppNames == [expected.bundleIdentifier + ".app"]
    }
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

    /// Prepare the resident Guest for a classic-mode launch and return the
    /// ticket the runtime hands to BoxLaunchGuestApp. Reuses the existing
    /// Guest/<bundleID>.app when Prepared.json still matches every identity
    /// input; otherwise unpacks, converts, signs and atomically republishes
    /// Guest/. Original.ipa and containers are never altered, and a failed
    /// re-preparation keeps the previous Guest in place.
    func prepareGuestForLaunch(appID: UUID, hostBundle: URL, hostExecutable: URL,
                               report: BoxBootstrap.Report) async throws -> BoxLaunchTicket {
        await report(.preparingGuest)
        guard let record = try list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        let appDirectory = root.appendingPathComponent(appID.uuidString, isDirectory: true)
        let appValues = try appDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard appValues.isDirectory == true, appValues.isSymbolicLink == false else {
            throw BoxImportError.damagedRecord
        }
        let original = appDirectory.appendingPathComponent("Original.ipa")
        guard try Self.digest(original) == record.sha256 else { throw BoxImportError.damagedRecord }
        try Task.checkCancellation()

        await report(.inspectingHost)
        let signing = BoxSigning()
        let host = try signing.inspectInstalledHost(bundleURL: hostBundle, executableURL: hostExecutable)
        guard let hostBundleIdentifier = Bundle(url: hostBundle)?.bundleIdentifier,
              !hostBundleIdentifier.isEmpty else {
            throw BoxSigningError.hostIdentityUnavailable
        }
        try Task.checkCancellation()

        await report(.initializingContainer)
        let store = containerStore(record)
        let index = try store.load()
        // Allocates keychain groups (1...127) and writes LCContainerInfo;
        // throws SEAL-BOX-511 rather than ever using Seal's bare group.
        try store.synchronizeLCMetadata(index, activeContainerID: index.activeID)
        _ = try BoxLaunchEnvironment.initialize(appID: appID, containerID: index.activeID, libraryRoot: root)
        try Task.checkCancellation()

        let guestDirectory = appDirectory.appendingPathComponent("Guest", isDirectory: true)
        var expected = BoxPreparedGuestRecord(
            version: BoxGuestPipeline.preparedVersion,
            ipaSHA256: record.sha256,
            bundleIdentifier: record.bundleIdentifier,
            certificateSHA256: host.certificateSHA256.lowercased(),
            certificateSerialNumber: host.certificateSerialNumber.map(
                SigningCertificateSelectionPolicy.normalizedSerialNumber),
            teamIdentifier: host.teamIdentifier,
            hostBundleIdentifier: hostBundleIdentifier,
            patchRevision: BoxGuestPipeline.patchRevision,
            dontInjectTweakLoader: false, segCountMismatch: false)
        if BoxGuestPipeline.isCurrent(readPreparedRecord(guestDirectory: guestDirectory),
                                      expected: expected,
                                      guestAppNames: guestAppNames(guestDirectory: guestDirectory)) {
            try ensureTweakLoaderLink(appDirectory: appDirectory)
            return BoxLaunchTicket(appID: appID, containerID: index.activeID)
        }

        await report(.signingGuest)
        let staging = appDirectory.appendingPathComponent(".guest-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        try protector.protect(staging)
        let expanded = staging.appendingPathComponent("Expanded", isDirectory: true)
        try files.createDirectory(at: expanded, withIntermediateDirectories: false)
        let unpacked = try BoxGuestPrepare().prepare(ipa: original, workspace: expanded,
                                                      expectedBundleID: record.bundleIdentifier)
        let stagedGuest = staging.appendingPathComponent("Guest", isDirectory: true)
        try files.createDirectory(at: stagedGuest, withIntermediateDirectories: false)
        let bundleURL = stagedGuest.appendingPathComponent(record.bundleIdentifier + ".app", isDirectory: true)
        try files.moveItem(at: unpacked.bundleURL, to: bundleURL)
        let guest = BoxPreparedGuest(
            bundleURL: bundleURL,
            executableURL: bundleURL.appendingPathComponent(unpacked.executableURL.lastPathComponent),
            bundleIdentifier: unpacked.bundleIdentifier,
            architectures: unpacked.architectures)
        // LCAppInfo.plist is written inside signGuestBundle after conversion
        // (flags known) and before signing, so CodeResources seals it.
        let flags = try await signing.signGuestBundle(
            guest, host: host, hostBundleIdentifier: hostBundleIdentifier,
            vault: KeychainVault()
        ) { flags in
            try Self.writeLCAppInfo(bundleURL: bundleURL,
                                    bundleIdentifier: record.bundleIdentifier, flags: flags)
        }
        try Task.checkCancellation()
        // Actor reentrancy while signing must not publish over a record that
        // was deleted or replaced meanwhile.
        guard try list().contains(where: { $0.id == appID && $0.sha256 == record.sha256 }) else {
            throw BoxImportError.damagedRecord
        }

        // Publish by whole-directory replacement; keep the old Guest until
        // the new one is in place, and restore it if publishing fails.
        var backup: URL?
        if files.fileExists(atPath: guestDirectory.path) {
            let values = try guestDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw BoxImportError.damagedRecord
            }
            let old = appDirectory.appendingPathComponent(".guest-old-" + UUID().uuidString, isDirectory: true)
            try files.moveItem(at: guestDirectory, to: old)
            backup = old
        }
        do {
            try files.moveItem(at: stagedGuest, to: guestDirectory)
        } catch {
            if let backup { try? files.moveItem(at: backup, to: guestDirectory) }
            throw error
        }
        if let backup { try? files.removeItem(at: backup) }

        expected.dontInjectTweakLoader = flags & SealLCGuestConversionNoSpaceForTweakLoader != 0
        expected.segCountMismatch = flags & SealLCGuestConversionSegCountMismatch != 0
        let preparedURL = guestDirectory.appendingPathComponent("Prepared.json")
        try JSONEncoder().encode(expected).write(to: preparedURL, options: .atomic)
        try protector.protect(preparedURL)
        try ensureTweakLoaderLink(appDirectory: appDirectory)
        return BoxLaunchTicket(appID: appID, containerID: index.activeID)
    }

    /// Delete an imported app with its containers and resident Guest.
    func deleteApp(_ id: UUID) throws {
        guard try list().contains(where: { $0.id == id }) else {
            throw BoxImportError.damagedRecord
        }
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard directory.lastPathComponent == id.uuidString else {
            throw BoxImportError.damagedRecord
        }
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw BoxImportError.damagedRecord
        }
        try files.removeItem(at: directory)
    }

    private func readPreparedRecord(guestDirectory: URL) -> BoxPreparedGuestRecord? {
        let url = guestDirectory.appendingPathComponent("Prepared.json")
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= 65_536,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BoxPreparedGuestRecord.self, from: data)
    }

    private func guestAppNames(guestDirectory: URL) -> [String] {
        guard let values = try? guestDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              let children = try? files.contentsOfDirectory(
                at: guestDirectory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return [] }
        return children.filter { child in
            guard child.pathExtension.lowercased() == "app",
                  let childValues = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            else { return false }
            return childValues.isDirectory == true && childValues.isSymbolicLink == false
        }.map(\.lastPathComponent).sorted()
    }

    /// Tweaks/TweakLoader.dylib -> Seal.app/Frameworks/TweakLoader.dylib.
    /// The bootstrap validates and rebuilds this link too; creating it here
    /// keeps the layout complete even before the first launch.
    private func ensureTweakLoaderLink(appDirectory: URL) throws {
        let tweaks = appDirectory.appendingPathComponent("Tweaks", isDirectory: true)
        if files.fileExists(atPath: tweaks.path) {
            let values = try tweaks.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw BoxImportError.damagedRecord
            }
        } else {
            try files.createDirectory(at: tweaks, withIntermediateDirectories: false)
            try protector.protect(tweaks)
        }
        let target = Bundle.main.bundleURL.appendingPathComponent("Frameworks/TweakLoader.dylib")
        let link = tweaks.appendingPathComponent("TweakLoader.dylib")
        if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
            if destination == target.path
                || URL(fileURLWithPath: destination).standardizedFileURL == target.standardizedFileURL {
                return
            }
            try files.removeItem(at: link)
        } else if files.fileExists(atPath: link.path) {
            let values = try link.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false else {
                throw BoxImportError.damagedRecord
            }
            try files.removeItem(at: link)
        }
        try files.createSymbolicLink(at: link, withDestinationURL: target)
    }

    /// Runtime options read by the bootstrap from inside the Guest bundle.
    /// Written before signing (see signGuestBundle's prepareBundleContents)
    /// so the signature seals exactly these contents.
    private static func writeLCAppInfo(bundleURL: URL, bundleIdentifier: String, flags: Int32) throws {
        let info: [String: Any] = [
            "LCPatchRevision": BoxGuestPipeline.patchRevision,
            "dontInjectTweakLoader": flags & SealLCGuestConversionNoSpaceForTweakLoader != 0,
            "segCountMismatch": flags & SealLCGuestConversionSegCountMismatch != 0,
            "bundleIdentifier": bundleIdentifier
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: bundleURL.appendingPathComponent("LCAppInfo.plist"),
                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
        try store.synchronizeLCMetadata(index, activeContainerID: index.activeID)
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
