import Foundation
import CryptoKit
import SealLCMetadata
import ZIPFoundation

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
    case duplicateContainerName
    case tweakLoaderMissing
    case guestRunning

    var code: String {
        switch self {
        case .duplicate: "SEAL-BOX-517"
        case .invalidFile: "SEAL-BOX-518"
        case .damagedRecord: "SEAL-BOX-519"
        case .duplicateContainerName: "SEAL-BOX-520"
        case .tweakLoaderMissing: "SEAL-BOX-521"
        case .guestRunning: "SEAL-BOX-522"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .duplicate: message = "相同 IPA 已导入 Box。"
        case .invalidFile: message = "无法读取有效的 IPA 文件，或其 Bundle ID 无效。"
        case .damagedRecord: message = "Box 应用记录或原始 IPA 不完整。该应用已被隔离，可在列表中删除；其他应用不受影响。"
        case .duplicateContainerName: message = "已有同名容器，请换一个名称。"
        case .tweakLoaderMissing: message = "Seal 包内缺少 TweakLoader 组件，无法启动客应用。请重新签名安装 Seal 后再试。"
        case .guestRunning: message = "客应用正在运行。请先关闭客应用，再删除、切换或修改其容器。"
        }
        return message + "（" + code + "）"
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
/// dontInjectTweakLoader/segCountMismatch are conversion outputs; on reuse
/// they are cross-checked against the Guest's LCAppInfo.plist so a tampered
/// or half-written Guest is re-prepared instead of trusted.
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
    var executableName: String? = nil
    var architectures: [String]? = nil
}

enum BoxGuestPipeline {
    /// Bump when conversion/signing output changes so resident Guests are
    /// re-prepared instead of reused.
    static let patchRevision = 1
    static let preparedVersion = 2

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

/// One library scan: healthy apps, isolated damaged entries (deletable,
/// never launchable), and legacy pre-BoxV2 data directories that were
/// detected but neither migrated nor deleted automatically.
struct BoxLibraryListing: Sendable {
    var apps: [BoxImportedApp] = []
    var damagedAppIDs: [UUID] = []
    var legacyDirectoryNames: [String] = []
}

actor BoxImportLibrary {
    private let root: URL
    private let fileStore: AppFileStore?
    private let files = FileManager.default
    private let protector = CompleteFileProtector()
    /// Apps with a launch preparation in flight; destructive/container
    /// operations on them are refused instead of racing the publish step.
    private var prepareInFlight: Set<UUID> = []
    /// Staging/backup paths owned by in-flight operations on this actor;
    /// the orphan sweep must never touch them.
    private var activeStagingPaths: Set<String> = []
    /// Original.ipa digests already verified this session, keyed by app,
    /// so relaunching a multi-GB guest does not re-hash it every time.
    /// Any size/mtime change invalidates the entry.
    private var verifiedOriginals: [UUID: (size: Int64, modified: Date, sha256: String)] = [:]
    /// Short-lived container presentation cache; walking a multi-GB
    /// container on every Box page refresh stalls the library actor.
    private var presentationCache: [UUID: (at: Date, value: BoxContainerPresentation)] = [:]
    private var knownRecords: [UUID: BoxImportedApp] = [:]
    private var lastSweepAt: Date?

    init(root: URL, fileStore: AppFileStore? = nil) {
        self.root = root
        self.fileStore = fileStore
    }

    static func live() -> BoxImportLibrary {
        // App Group root (BoxStorage): the LiveProcess extension cannot
        // mmap guest code from host-private Application Support, so the
        // whole library lives in the shared container. Legacy
        // host-private data is migrated per-entry first; pre-BoxV2
        // directories are still only detected and reported.
        BoxStorage.migrateLegacyDataIfNeeded()
        return BoxImportLibrary(root: BoxStorage.rootURL
            .appendingPathComponent("Library", isDirectory: true))
    }

    func list() throws -> [BoxImportedApp] {
        try listing().apps
    }

    /// Scan the library isolating damage per app: one corrupt Record.json,
    /// missing container or invalid bundle ID marks that entry damaged
    /// (listed separately, deletable) instead of bricking the whole Box
    /// page. Healthy apps stay launchable and importable.
    func listing() throws -> BoxLibraryListing {
        try ensureRoot()
        if lastSweepAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true {
            lastSweepAt = Date()
            sweepOrphans()
        }
        var result = BoxLibraryListing()
        let directories = try files.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        for directory in directories {
            guard let id = UUID(uuidString: directory.lastPathComponent) else { continue }
            do {
                result.apps.append(try readRecord(directory: directory, id: id))
            } catch {
                result.damagedAppIDs.append(id)
                BoxLog.write("damaged Box entry isolated id=\(id): \(error.localizedDescription)")
            }
        }
        result.apps.sort { $0.createdAt > $1.createdAt }
        knownRecords = Dictionary(uniqueKeysWithValues: result.apps.map { ($0.id, $0) })
        result.damagedAppIDs.sort { $0.uuidString < $1.uuidString }
        result.legacyDirectoryNames = legacyDirectoryNames()
        return result
    }

    private func readRecord(directory: URL, id: UUID) throws -> BoxImportedApp {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw BoxImportError.damagedRecord
        }
        let metadata = directory.appendingPathComponent("Record.json")
        let ipa = directory.appendingPathComponent("Original.ipa")
        let metaValues = try metadata.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let ipaValues = try ipa.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard metaValues.isRegularFile == true, metaValues.isSymbolicLink == false,
              let metaSize = metaValues.fileSize, metaSize > 0, metaSize <= 8 * 1024 * 1024,
              ipaValues.isRegularFile == true, ipaValues.isSymbolicLink == false else {
            throw BoxImportError.damagedRecord
        }
        let record = try JSONDecoder().decode(
            BoxImportedApp.self, from: Data(contentsOf: metadata))
        guard record.id == id, let size = ipaValues.fileSize, Int64(size) == record.size,
              record.size > 0,
              BoxBundleIdentifier.isValid(record.bundleIdentifier),
              record.sha256.utf8.count == 64,
              record.sha256.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              !record.name.isEmpty, record.name.count <= 512,
              !record.version.isEmpty, record.version.count <= 128 else {
            throw BoxImportError.damagedRecord
        }
        _ = try BoxContainerStore(appDirectory: directory, record: record).load()
        return record
    }

    /// Pre-BoxV2 Box data sitting next to BoxV2 (Seal/Box, Seal/BoxV1,
    /// Seal/BoxLibrary). Reported to the user; migration is explicit and
    /// copy-only, the source is always retained.
    private func legacyDirectoryNames() -> [String] {
        // Pre-BoxV2 data only ever lived next to the legacy host-private
        // root; the App Group root has no such siblings.
        let sealDirectory = BoxStorage.legacyRootURL.deletingLastPathComponent()
        return ["Box", "BoxV1", "BoxLibrary"].filter { name in
            let candidate = sealDirectory.appendingPathComponent(name, isDirectory: true)
            guard let values = try? candidate.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let children = try? files.contentsOfDirectory(atPath: candidate.path)
            else { return false }
            return children.contains("Library")
                || children.contains { UUID(uuidString: $0) != nil }
        }
    }

    /// Copy same-format legacy apps (Library/<UUID>/Record.json +
    /// Original.ipa + Containers) into BoxV2. Existing IDs are skipped,
    /// unreadable entries are left in place, and the legacy tree is never
    /// modified or deleted. Returns how many apps were migrated.
    func migrateLegacyApps() throws -> Int {
        try ensureRoot()
        // Pre-BoxV2 data only ever lived next to the legacy host-private
        // root; the App Group root has no such siblings.
        let sealDirectory = BoxStorage.legacyRootURL.deletingLastPathComponent()
        var migrated = 0
        for name in legacyDirectoryNames() {
            let candidate = sealDirectory.appendingPathComponent(name, isDirectory: true)
            let library = candidate.appendingPathComponent("Library", isDirectory: true)
            let sourceRoot = files.fileExists(atPath: library.path) ? library : candidate
            guard let children = try? files.contentsOfDirectory(at: sourceRoot,
                                                                includingPropertiesForKeys: nil)
            else { continue }
            for child in children {
                guard let id = UUID(uuidString: child.lastPathComponent),
                      !files.fileExists(atPath: root.appendingPathComponent(id.uuidString).path),
                      (try? readRecord(directory: child, id: id)) != nil else { continue }
                let pending = root.appendingPathComponent(
                    ".import-" + UUID().uuidString, isDirectory: true)
                activeStagingPaths.insert(pending.path)
                defer { activeStagingPaths.remove(pending.path) }
                do {
                    try files.copyItem(at: child, to: pending)
                    try files.moveItem(
                        at: pending,
                        to: root.appendingPathComponent(id.uuidString, isDirectory: true))
                    migrated += 1
                } catch {
                    try? files.removeItem(at: pending)
                    BoxLog.write("legacy Box migration skipped id=\(id): \(error.localizedDescription)")
                }
            }
        }
        return migrated
    }

    /// Remove staging leftovers from a killed process (.import-/.guest-/
    /// .prepare-/.deleted-/.pending-) once they are clearly abandoned.
    /// User app directories, Original.ipa files and containers are never
    /// swept. A .guest-old- backup whose Guest never got republished is
    /// restored instead of deleted.
    private func sweepOrphans(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-600)
        func isAbandoned(_ url: URL) -> Bool {
            guard !activeStagingPaths.contains(url.path),
                  let values = try? url.resourceValues(
                    forKeys: [.isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink == false,
                  let modified = values.contentModificationDate else { return false }
            return modified < cutoff
        }
        func sweep(directory: URL, prefixes: [String]) {
            guard let children = try? files.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) else { return }
            for child in children
            where prefixes.contains(where: { child.lastPathComponent.hasPrefix($0) })
                && isAbandoned(child) {
                try? files.removeItem(at: child)
            }
        }
        sweep(directory: root, prefixes: [".import-", ".guest-", ".prepare-", ".deleted-"])
        guard let apps = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return }
        for app in apps where UUID(uuidString: app.lastPathComponent) != nil {
            // Restore an interrupted Guest publish before sweeping.
            let guest = app.appendingPathComponent("Guest", isDirectory: true)
            if !files.fileExists(atPath: guest.path),
               let children = try? files.contentsOfDirectory(at: app, includingPropertiesForKeys: nil),
               let backup = children.first(where: {
                   $0.lastPathComponent.hasPrefix(".guest-old-")
                       && !activeStagingPaths.contains($0.path)
               }) {
                try? files.moveItem(at: backup, to: guest)
            }
            sweep(directory: app, prefixes: [".guest-", ".guest-old-", ".prepare-"])
            sweep(directory: app.appendingPathComponent("Containers", isDirectory: true),
                  prefixes: [".pending-"])
        }
    }

    /// `runningContainerIDs` is required (no default) so every caller
    /// must state which containers are live: an in-place upgrade deletes
    /// the resident Guest and replaces Original.ipa, which must never
    /// happen under a running guest (SEAL-BOX-522), whoever calls this.
    func importIPA(_ source: URL, runningContainerIDs: Set<UUID>) async throws -> BoxImportedApp {
        let store: AppFileStore
        if let fileStore { store = fileStore } else { store = try AppFileStore.live() }
        let staged = try await store.stage(sourceURL: source)
        try ensureRoot()
        let pending = root.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        activeStagingPaths.insert(pending.path)
        defer { activeStagingPaths.remove(pending.path) }
        var stageCleaned = false
        do {
            try Task.checkCancellation()
            let parsed = try IPAParserService().parse(url: staged.url)
            guard BoxBundleIdentifier.isValid(parsed.bundleIdentifier),
                  parsed.fileSize > 0 else { throw BoxImportError.invalidFile }
            let hash = try await Self.digestOffActor(staged.url)
            let existing = try list()
            guard !existing.contains(where: { $0.sha256 == hash }) else {
                throw BoxImportError.duplicate
            }
            // Availability preflight at import time (encrypted / 32-bit /
            // simulator / minimum-OS), as a warning on the record: the
            // user's package is retained either way, never auto-recycled.
            let preflight = await Task.detached(priority: .utility) {
                Self.preflightWarnings(ipa: staged.url,
                                       bundleIdentifier: parsed.bundleIdentifier)
            }.value
            var warnings = parsed.importWarnings
            for warning in preflight where !warnings.contains(warning) {
                warnings.append(warning)
            }
            let icon = parsed.iconData.flatMap { $0.count <= 1024 * 1024 ? $0 : nil }
            let sameBundle = existing.first { $0.bundleIdentifier == parsed.bundleIdentifier }
            if let sameBundle,
               Self.isVersion(parsed.version, newerThan: sameBundle.version) {
                if containerIDsOnDisk(appID: sameBundle.id)
                    .contains(where: { runningContainerIDs.contains($0) }) {
                    throw BoxImportError.guestRunning
                }
                // Upgrade in place: same app/container identity, container
                // data retained, only the original package is replaced.
                warnings.append("已升级到 v\(parsed.version)，原容器数据已保留。")
                let upgraded = BoxImportedApp(
                    id: sameBundle.id, name: parsed.name, version: parsed.version,
                    bundleIdentifier: parsed.bundleIdentifier, size: parsed.fileSize,
                    iconData: icon, sha256: hash, createdAt: sameBundle.createdAt,
                    containerID: sameBundle.containerID, warnings: warnings)
                try Task.checkCancellation()
                guard try list().contains(where: {
                    $0.id == sameBundle.id && $0.sha256 == sameBundle.sha256
                }) else { throw BoxImportError.damagedRecord }
                // Copy out of the staged file before releasing it.
                try upgradeInPlace(record: upgraded, previous: sameBundle, stagedURL: staged.url)
                do { try await store.cancel(staged) } catch {
                    BoxLog.write("import stage cancel failed after upgrade: \(error.localizedDescription)")
                }
                stageCleaned = true
                presentationCache[sameBundle.id] = nil
                verifiedOriginals[sameBundle.id] = nil
                BoxLog.write("import upgraded app=\(upgraded.id) version=\(upgraded.version)")
                return upgraded
            }
            if sameBundle != nil {
                warnings.append("已有同 Bundle ID 的应用；本次作为独立应用导入，数据容器未合并。")
            }
            let record = BoxImportedApp(
                id: UUID(), name: String(parsed.name.prefix(512)),
                version: String(parsed.version.prefix(128)),
                bundleIdentifier: parsed.bundleIdentifier, size: parsed.fileSize,
                iconData: icon, sha256: hash, createdAt: Date(),
                containerID: UUID(), warnings: warnings)
            try files.createDirectory(at: pending, withIntermediateDirectories: false)
            try protector.protect(pending)
            let original = pending.appendingPathComponent("Original.ipa")
            try files.copyItem(at: staged.url, to: original)
            try protector.protect(original)
            let container = pending.appendingPathComponent(
                "Containers/" + record.containerID.uuidString, isDirectory: true)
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
            guard try !list().contains(where: { $0.sha256 == hash }) else {
                throw BoxImportError.duplicate
            }
            try files.moveItem(at: pending,
                               to: root.appendingPathComponent(record.id.uuidString, isDirectory: true))
            BoxLog.write("import ok app=\(record.id) bundle=\(record.bundleIdentifier) version=\(record.version)")
            return record
        } catch {
            // Preserve the original failure: cleanup errors are logged,
            // never substituted for the import error the user needs.
            do { try files.removeItem(at: pending) } catch {
                if files.fileExists(atPath: pending.path) {
                    BoxLog.write("import staging cleanup failed: \(error.localizedDescription)")
                }
            }
            if !stageCleaned {
                do { try await store.cancel(staged) } catch {
                    BoxLog.write("import stage cancel failed: \(error.localizedDescription)")
                }
            }
            throw error
        }
    }

    private static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        func parts(_ value: String) -> [Int] {
            value.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Replace Original.ipa + Record.json for an upgrade, keeping the app
    /// directory, containers and Tweaks. The derived Guest is removed so
    /// the next launch re-prepares from the new package. Any failure
    /// restores the previous package and record.
    private func upgradeInPlace(record: BoxImportedApp, previous: BoxImportedApp,
                                stagedURL: URL) throws {
        let appDirectory = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
        let original = appDirectory.appendingPathComponent("Original.ipa")
        let metadata = appDirectory.appendingPathComponent("Record.json")
        let incoming = appDirectory.appendingPathComponent(".upgrade-" + UUID().uuidString)
        let backup = appDirectory.appendingPathComponent(".upgrade-backup-" + UUID().uuidString)
        activeStagingPaths.insert(incoming.path)
        activeStagingPaths.insert(backup.path)
        defer {
            activeStagingPaths.remove(incoming.path)
            activeStagingPaths.remove(backup.path)
            try? files.removeItem(at: incoming)
        }
        guard files.fileExists(atPath: stagedURL.path) else {
            throw BoxImportError.invalidFile
        }
        try files.copyItem(at: stagedURL, to: incoming)
        try protector.protect(incoming)
        var backedUp = false
        do {
            try files.moveItem(at: original, to: backup)
            backedUp = true
            try files.moveItem(at: incoming, to: original)
            try JSONEncoder().encode(record).write(to: metadata, options: .atomic)
            try protector.protect(metadata)
            try protector.protect(original)
        } catch {
            if backedUp {
                try? files.removeItem(at: original)
                try? files.moveItem(at: backup, to: original)
                try? JSONEncoder().encode(previous).write(to: metadata, options: .atomic)
            }
            throw error
        }
        try? files.removeItem(at: backup)
        let guest = appDirectory.appendingPathComponent("Guest", isDirectory: true)
        if files.fileExists(atPath: guest.path) {
            try? files.removeItem(at: guest)
        }
    }

    /// Cheap availability preflight: extract only Info.plist + the main
    /// executable from the IPA and run the same structural inspection the
    /// launch path uses. Returns user-facing warnings, never throws.
    private nonisolated static func preflightWarnings(ipa: URL,
                                                      bundleIdentifier: String) -> [String] {
        do {
            let archive = try Archive(url: ipa, accessMode: .read)
            var infoEntry: Entry?
            var appComponent: String?
            for entry in archive {
                let parts = entry.path.split(separator: "/").map(String.init)
                if parts.count == 3, parts[0] == "Payload",
                   parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                    infoEntry = entry
                    appComponent = parts[1]
                    break
                }
            }
            guard let infoEntry, let appComponent else {
                return ["导入预检未找到主应用信息，启动时可能失败。"]
            }
            var infoData = Data()
            _ = try archive.extract(infoEntry) { chunk in
                guard infoData.count + chunk.count <= 1024 * 1024 else {
                    throw BoxImportError.invalidFile
                }
                infoData.append(chunk)
            }
            guard let info = try PropertyListSerialization.propertyList(
                    from: infoData, options: [], format: nil) as? [String: Any],
                  let executableName = info["CFBundleExecutable"] as? String,
                  !executableName.isEmpty, !executableName.contains("/"),
                  executableName != ".", executableName != ".." else {
                return ["导入预检未找到有效的主程序信息，启动时可能失败。"]
            }
            var warnings: [String] = []
            if let minimum = info["MinimumOSVersion"] as? String {
                let current = ProcessInfo.processInfo.operatingSystemVersion
                let currentText = "\(current.majorVersion).\(current.minorVersion).\(current.patchVersion)"
                if isVersion(minimum, newerThan: currentText) {
                    warnings.append("该应用需要 iOS \(minimum) 或更高版本，当前系统可能无法启动。")
                }
            }
            let executablePath = "Payload/\(appComponent)/\(executableName)"
            guard let executableEntry = archive[executablePath],
                  executableEntry.uncompressedSize > 0 else {
                warnings.append("导入预检未找到主程序文件，启动时可能失败。")
                return warnings
            }
            // Preflight extracts the whole main executable to tmp; an
            // oversized (or zip-bomb-inflated) entry must not fill the
            // disk at import time. Launch-time inspection still runs.
            guard executableEntry.uncompressedSize <= 2 * 1024 * 1024 * 1024 else {
                warnings.append("导入预检跳过过大的主程序，启动时将再次检查。")
                return warnings
            }
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("box-preflight-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            _ = try archive.extract(executableEntry, to: temporary)
            do {
                _ = try BoxGuestPrepare.inspectExecutable(at: temporary)
            } catch let error as BoxGuestPrepareError {
                warnings.append("导入预检：\(error.localizedDescription)")
            }
            return warnings
        } catch {
            return ["导入预检未能完成，启动时将再次检查。"]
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
        activeStagingPaths.insert(workspace.path)
        defer {
            activeStagingPaths.remove(workspace.path)
            try? files.removeItem(at: workspace)
        }
        try files.createDirectory(at: workspace, withIntermediateDirectories: false)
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

    /// Prepare the resident Guest for a launch and return the ticket the
    /// runtime hands to the multitask manager / BoxLaunchGuestApp. Reuses
    /// Guest/<bundleID>.app only when Prepared.json matches every identity
    /// input AND the Guest bundle still verifies (executable, signature,
    /// LCAppInfo flags); otherwise unpacks, converts, signs and
    /// republishes Guest/ with Prepared.json already inside the staging
    /// directory, so there is no window where a new Guest is live without
    /// its record. Original.ipa and containers are never altered, and a
    /// failed re-preparation keeps the previous Guest in place.
    func prepareGuestForLaunch(appID: UUID, hostBundle: URL, hostExecutable: URL,
                               report: BoxBootstrap.Report) async throws -> BoxLaunchTicket {
        guard !prepareInFlight.contains(appID) else { throw BoxBootstrapError.busy }
        prepareInFlight.insert(appID)
        defer { prepareInFlight.remove(appID) }
        await report(.preparingGuest)
        BoxLog.write("prepare guest start app=\(appID)")
        guard let record = try list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        guard BoxBundleIdentifier.isValid(record.bundleIdentifier) else {
            throw BoxImportError.invalidFile
        }
        let appDirectory = root.appendingPathComponent(appID.uuidString, isDirectory: true)
        let appValues = try appDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard appValues.isDirectory == true, appValues.isSymbolicLink == false else {
            throw BoxImportError.damagedRecord
        }
        let original = appDirectory.appendingPathComponent("Original.ipa")
        try await verifyOriginal(record: record, url: original)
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
        let storedPrepared = readPreparedRecord(guestDirectory: guestDirectory)
        if BoxGuestPipeline.isCurrent(storedPrepared,
                                      expected: expected,
                                      guestAppNames: guestAppNames(guestDirectory: guestDirectory)),
           let storedPrepared,
           guestIntegrityOK(guestDirectory: guestDirectory, prepared: storedPrepared,
                            host: host, hostBundleIdentifier: hostBundleIdentifier) {
            try ensureTweakLoaderLink(appDirectory: appDirectory)
            BoxLog.write("prepare guest reuse ok app=\(appID) container=\(index.activeID)")
            return BoxLaunchTicket(appID: appID, containerID: index.activeID)
        }
        if storedPrepared != nil {
            BoxLog.write("prepared guest failed reuse check app=\(appID), re-preparing")
        }

        await report(.signingGuest)
        let staging = appDirectory.appendingPathComponent(".guest-" + UUID().uuidString, isDirectory: true)
        activeStagingPaths.insert(staging.path)
        defer {
            activeStagingPaths.remove(staging.path)
            try? files.removeItem(at: staging)
        }
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        try protector.protect(staging)
        let expanded = staging.appendingPathComponent("Expanded", isDirectory: true)
        try files.createDirectory(at: expanded, withIntermediateDirectories: false)
        BoxLog.write("prepare guest unpack start app=\(appID)")
        let unpacked: BoxPreparedGuest
        do {
            unpacked = try BoxGuestPrepare().prepare(ipa: original, workspace: expanded,
                                                     expectedBundleID: record.bundleIdentifier)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            BoxLog.write("prepare guest failed stage=unpack app=\(appID) error=\(Self.describePrepareError(error))")
            throw error
        }
        BoxLog.write("prepare guest unpack ok app=\(appID) architectures=\(unpacked.architectures.joined(separator: ","))")
        let stagedGuest = staging.appendingPathComponent("Guest", isDirectory: true)
        try files.createDirectory(at: stagedGuest, withIntermediateDirectories: false)
        let bundleURL = stagedGuest.appendingPathComponent(record.bundleIdentifier + ".app", isDirectory: true)
        guard bundleURL.deletingLastPathComponent().standardizedFileURL.path
                == stagedGuest.standardizedFileURL.path else {
            throw BoxImportError.invalidFile
        }
        try files.moveItem(at: unpacked.bundleURL, to: bundleURL)
        let guest = BoxPreparedGuest(
            bundleURL: bundleURL,
            executableURL: bundleURL.appendingPathComponent(unpacked.executableURL.lastPathComponent),
            bundleIdentifier: unpacked.bundleIdentifier,
            architectures: unpacked.architectures)
        // LCAppInfo.plist is written inside signGuestBundle after conversion
        // (flags known) and before signing, so CodeResources seals it.
        BoxLog.write("prepare guest sign start app=\(appID)")
        let flags = try await signing.signGuestBundle(
            guest, host: host, hostBundleIdentifier: hostBundleIdentifier,
            vault: KeychainVault()
        ) { flags in
            try Self.writeLCAppInfo(bundleURL: bundleURL,
                                    bundleIdentifier: record.bundleIdentifier, flags: flags)
        }
        try Task.checkCancellation()
        // Actor reentrancy while signing must not publish over a record
        // that was deleted/replaced, or issue a ticket for a container
        // that is no longer active. (Delete/container actions on this app
        // are also refused while prepareInFlight holds it.)
        guard try list().contains(where: { $0.id == appID && $0.sha256 == record.sha256 }),
              try containerStore(record).load().activeID == index.activeID else {
            throw BoxBootstrapError.busy
        }

        // Prepared.json travels inside the staging Guest: publishing is a
        // single directory swap and a crash cannot leave a live Guest
        // without its record (or a record describing the old Guest).
        expected.dontInjectTweakLoader = flags & SealLCGuestConversionNoSpaceForTweakLoader != 0
        expected.segCountMismatch = flags & SealLCGuestConversionSegCountMismatch != 0
        expected.executableName = guest.executableURL.lastPathComponent
        expected.architectures = guest.architectures
        let preparedURL = stagedGuest.appendingPathComponent("Prepared.json")
        try JSONEncoder().encode(expected).write(to: preparedURL, options: .atomic)
        try protector.protect(preparedURL)

        var backup: URL?
        if files.fileExists(atPath: guestDirectory.path) {
            let values = try guestDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw BoxImportError.damagedRecord
            }
            let old = appDirectory.appendingPathComponent(".guest-old-" + UUID().uuidString, isDirectory: true)
            activeStagingPaths.insert(old.path)
            try files.moveItem(at: guestDirectory, to: old)
            backup = old
        }
        do {
            try files.moveItem(at: stagedGuest, to: guestDirectory)
        } catch {
            if let backup { try? files.moveItem(at: backup, to: guestDirectory) }
            if let backup { activeStagingPaths.remove(backup.path) }
            throw error
        }
        if let backup {
            // New Guest is live and verified by construction; the old one
            // is derived data. If removal fails the orphan sweep retries.
            try? files.removeItem(at: backup)
            activeStagingPaths.remove(backup.path)
        }
        try ensureTweakLoaderLink(appDirectory: appDirectory)
        BoxLog.write("prepare guest published app=\(appID) container=\(index.activeID) flags=\(flags)")
        return BoxLaunchTicket(appID: appID, containerID: index.activeID)
    }

    /// Reuse gate for a resident Guest: Info.plist identity, executable
    /// presence, LCAppInfo conversion flags and the signed identity must
    /// all still match the Prepared record. Any mismatch re-prepares from
    /// Original.ipa instead of dlopening a damaged bundle forever.
    private func guestIntegrityOK(guestDirectory: URL, prepared: BoxPreparedGuestRecord,
                                  host: BoxHostSigningIdentity,
                                  hostBundleIdentifier: String) -> Bool {
        let bundle = guestDirectory.appendingPathComponent(
            prepared.bundleIdentifier + ".app", isDirectory: true)
        guard let bundleValues = try? bundle.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              bundleValues.isDirectory == true, bundleValues.isSymbolicLink == false,
              let executableName = prepared.executableName,
              !executableName.isEmpty, !executableName.contains("/"),
              let architectures = prepared.architectures, !architectures.isEmpty
        else { return false }
        let infoURL = bundle.appendingPathComponent("Info.plist")
        guard let infoValues = try? infoURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              infoValues.isRegularFile == true, infoValues.isSymbolicLink == false,
              let infoSize = infoValues.fileSize, infoSize > 0, infoSize <= 1024 * 1024,
              let info = try? PropertyListSerialization.propertyList(
                from: Data(contentsOf: infoURL), options: [], format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == prepared.bundleIdentifier,
              info["CFBundleExecutable"] as? String == executableName
        else { return false }
        let executable = bundle.appendingPathComponent(executableName)
        guard let execValues = try? executable.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              execValues.isRegularFile == true, execValues.isSymbolicLink == false,
              (execValues.fileSize ?? 0) > 0,
              let images = try? BoxGuestImageInspector.inspect(
                executable, verifySystemSignature: true, convertedExecutable: true),
              Set(images.map(\.architecture)) == Set(architectures)
        else { return false }
        let lcInfoURL = bundle.appendingPathComponent("LCAppInfo.plist")
        guard let lcValues = try? lcInfoURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              lcValues.isRegularFile == true, lcValues.isSymbolicLink == false,
              let lcSize = lcValues.fileSize, lcSize > 0, lcSize <= 65_536,
              let lcInfo = try? PropertyListSerialization.propertyList(
                from: Data(contentsOf: lcInfoURL), options: [], format: nil) as? [String: Any],
              lcInfo["bundleIdentifier"] as? String == prepared.bundleIdentifier,
              lcInfo["dontInjectTweakLoader"] as? Bool == prepared.dontInjectTweakLoader,
              lcInfo["segCountMismatch"] as? Bool == prepared.segCountMismatch
        else { return false }
        return BoxSigning.verifyPreparedGuest(executableURL: executable, host: host,
                                              hostBundleIdentifier: hostBundleIdentifier)
    }

    /// Verify Original.ipa still matches the record, with a session cache
    /// so repeat launches do not re-hash a multi-GB package on the actor.
    private func verifyOriginal(record: BoxImportedApp, url: URL) async throws {
        let values = try url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                      .contentModificationDateKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, Int64(size) == record.size,
              let modified = values.contentModificationDate else {
            throw BoxImportError.damagedRecord
        }
        if let cached = verifiedOriginals[record.id],
           cached.size == record.size, cached.modified == modified,
           cached.sha256 == record.sha256 {
            return
        }
        let hash = try await Self.digestOffActor(url)
        guard hash == record.sha256 else { throw BoxImportError.damagedRecord }
        verifiedOriginals[record.id] = (record.size, modified, hash)
    }

    /// Container IDs present on disk for an app, from the Containers
    /// directory names. Works even when the record/index is damaged
    /// (the state where a running check matters most and load() fails).
    /// One log-safe line with the underlying reason: ImportFailure's
    /// localizedDescription is only its title, so title+reason+code
    /// are spelled out; other errors keep type + description.
    private static func describePrepareError(_ error: Error) -> String {
        if let failure = error as? ImportFailure {
            return "\(failure.title)：\(failure.reason)（\(failure.code)）"
        }
        return "\(type(of: error)): \(error.localizedDescription)"
    }

    private func containerIDsOnDisk(appID: UUID) -> Set<UUID> {
        let containers = root.appendingPathComponent(appID.uuidString, isDirectory: true)
            .appendingPathComponent("Containers", isDirectory: true)
        let names = (try? files.contentsOfDirectory(atPath: containers.path)) ?? []
        return Set(names.compactMap { UUID(uuidString: $0) })
    }

    /// Delete an imported app with its containers and resident Guest.
    /// Every container's keychain group is purged once the app is out of
    /// the catalog; a group whose items cannot be deleted is quarantined
    /// in the global registry so no future container inherits this
    /// guest's login state.
    ///
    /// `runningContainerIDs` is required (no default): the running check
    /// lives here, not only in the UI, so no caller can delete a live
    /// guest's directory and keychain group underneath it (SEAL-BOX-522).
    func deleteApp(_ id: UUID, runningContainerIDs: Set<UUID>) throws {
        guard !prepareInFlight.contains(id) else { throw BoxBootstrapError.busy }
        try ensureRoot()
        if containerIDsOnDisk(appID: id)
            .contains(where: { runningContainerIDs.contains($0) }) {
            throw BoxImportError.guestRunning
        }
        // Snapshot the entries to purge before the directory moves; the
        // purge itself runs after the rename-out commits, so a failed
        // delete never destroys the keychain login state of an app that
        // is still in the catalog.
        var entriesToPurge: [BoxContainerEntry] = []
        var purgeStore: BoxContainerStore?
        if let record = try list().first(where: { $0.id == id }) {
            let store = containerStore(record)
            if let index = try? store.load() {
                if index.entries.contains(where: { runningContainerIDs.contains($0.id) }) {
                    throw BoxImportError.guestRunning
                }
                entriesToPurge = index.entries
                purgeStore = store
            }
        }
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard directory.lastPathComponent == id.uuidString,
              files.fileExists(atPath: directory.path) else {
            throw BoxImportError.damagedRecord
        }
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true || values.isSymbolicLink == true else {
            throw BoxImportError.damagedRecord
        }
        // Two-phase: rename out of the catalog first (atomically
        // invisible to listing), then purge keychain groups, then
        // remove; if removal fails the orphan sweep retries instead of
        // leaving a half-deleted app in the list. Only ever on an
        // explicit user delete. Damaged entries are deletable too --
        // that is the recovery path for an isolated record.
        let trash = root.appendingPathComponent(
            ".deleted-" + id.uuidString + "-" + UUID().uuidString, isDirectory: true)
        try files.moveItem(at: directory, to: trash)
        if let purgeStore {
            for entry in entriesToPurge {
                purgeStore.purgeKeychainGroup(for: entry)
            }
        }
        presentationCache[id] = nil
        verifiedOriginals[id] = nil
        knownRecords[id] = nil
        BoxLog.write("delete app ok app=\(id) containers=\(entriesToPurge.count)")
        do {
            try files.removeItem(at: trash)
        } catch {
            BoxLog.write("deleted app cleanup deferred id=\(id): \(error.localizedDescription)")
            throw error
        }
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
        // Never publish a dangling link and call preparation successful:
        // without the host dylib the guest has no return button/hooks.
        let targetValues = try? target.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard targetValues?.isRegularFile == true else {
            throw BoxImportError.tweakLoaderMissing
        }
        let link = tweaks.appendingPathComponent("TweakLoader.dylib")
        if let destination = try? files.destinationOfSymbolicLink(atPath: link.path) {
            if destination == target.path
                || URL(fileURLWithPath: destination).standardizedFileURL == target.standardizedFileURL {
                return
            }
            try files.removeItem(at: link)
        } else if files.fileExists(atPath: link.path) {
            // A regular file here is not ours to silently delete; surface
            // it instead of destroying whatever the user placed there.
            throw BoxImportError.damagedRecord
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

    /// Rename / custom icon: rewrite Record.json atomically and
    /// refresh the known-record cache; nil icon restores original by
    /// re-parsing Original.ipa.
    func renameApp(appID: UUID, name: String) throws -> BoxImportedApp {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BoxImportError.invalidFile }
        guard let record = try knownRecords[appID] ?? list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        let updated = BoxImportedApp(
            id: record.id, name: String(trimmed.prefix(512)), version: record.version,
            bundleIdentifier: record.bundleIdentifier, size: record.size,
            iconData: record.iconData, sha256: record.sha256,
            createdAt: record.createdAt, containerID: record.containerID,
            warnings: record.warnings)
        try writeRecord(updated)
        BoxLog.write("app renamed app=\(appID)")
        return updated
    }

    func setAppIcon(appID: UUID, iconData: Data?) throws -> BoxImportedApp {
        guard let record = try knownRecords[appID] ?? list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        var icon = iconData
        if let iconData {
            guard iconData.count <= 1024 * 1024 else { throw BoxImportError.invalidFile }
        } else {
            let original = root.appendingPathComponent(appID.uuidString, isDirectory: true)
                .appendingPathComponent("Original.ipa")
            icon = (try? IPAParserService().parse(url: original))?.iconData
                .flatMap { $0.count <= 1024 * 1024 ? $0 : nil }
        }
        let updated = BoxImportedApp(
            id: record.id, name: record.name, version: record.version,
            bundleIdentifier: record.bundleIdentifier, size: record.size,
            iconData: icon, sha256: record.sha256,
            createdAt: record.createdAt, containerID: record.containerID,
            warnings: record.warnings)
        try writeRecord(updated)
        BoxLog.write("app icon updated app=\(appID) custom=\(iconData != nil)")
        return updated
    }

    private func writeRecord(_ record: BoxImportedApp) throws {
        let metadata = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
            .appendingPathComponent("Record.json")
        try JSONEncoder().encode(record).write(to: metadata, options: .atomic)
        try protector.protect(metadata)
        knownRecords[record.id] = record
    }

    /// Mirror diagnostics/crash-capture into every container plist of
    /// the app so the guest bootstrap reads the current values.
    func updateGuestRuntimeFlags(appID: UUID, diagnostics: Bool,
                                 crashCapture: Bool) throws {
        guard let record = try knownRecords[appID] ?? list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        let store = containerStore(record)
        let index = try store.load()
        for entry in index.entries {
            let directory = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
                .appendingPathComponent("Containers", isDirectory: true)
                .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            try BoxLCContainerMetadata.updateRuntimeFlags(
                directory: directory, diagnostics: diagnostics,
                crashCapture: crashCapture)
        }
        BoxLog.write("runtime flags mirrored app=\(appID) diagnostics=\(diagnostics) crash=\(crashCapture)")
    }

    // MARK: - Per-guest plugins (Tweaks folder, TweakLoader injected)

    private func tweaksDirectory(appID: UUID) -> URL {
        root.appendingPathComponent(appID.uuidString, isDirectory: true)
            .appendingPathComponent("Tweaks", isDirectory: true)
    }

    func plugins(appID: UUID) -> [BoxPlugin] {
        let directory = tweaksDirectory(appID: appID)
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> BoxPlugin? in
            if name == "TweakLoader.dylib" { return nil }
            if name.hasSuffix(".dylib") {
                return BoxPlugin(name: name, enabled: true)
            }
            if name.hasSuffix(".dylib.disabled") {
                return BoxPlugin(name: String(name.dropLast(".disabled".count)),
                                 enabled: false)
            }
            return nil
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func importPlugin(appID: UUID, from source: URL) throws -> [BoxPlugin] {
        let name = source.lastPathComponent
        guard name.hasSuffix(".dylib"), name != "TweakLoader.dylib",
              !name.contains("/") else { throw BoxImportError.invalidFile }
        let directory = tweaksDirectory(appID: appID)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(name)
        let disabled = directory.appendingPathComponent(name + ".disabled")
        for existing in [destination, disabled] where files.fileExists(atPath: existing.path) {
            try files.removeItem(at: existing)
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try files.copyItem(at: source, to: destination)
        BoxLog.write("plugin imported app=\(appID) name=\(name)")
        return plugins(appID: appID)
    }

    func setPlugin(appID: UUID, name: String, enabled: Bool) throws -> [BoxPlugin] {
        let directory = tweaksDirectory(appID: appID)
        let enabledURL = directory.appendingPathComponent(name)
        let disabledURL = directory.appendingPathComponent(name + ".disabled")
        if enabled, files.fileExists(atPath: disabledURL.path) {
            try files.moveItem(at: disabledURL, to: enabledURL)
        } else if !enabled, files.fileExists(atPath: enabledURL.path) {
            try files.moveItem(at: enabledURL, to: disabledURL)
        }
        BoxLog.write("plugin \(enabled ? "enabled" : "disabled") app=\(appID) name=\(name)")
        return plugins(appID: appID)
    }

    func deletePlugin(appID: UUID, name: String) throws -> [BoxPlugin] {
        let directory = tweaksDirectory(appID: appID)
        for candidate in [name, name + ".disabled"] {
            let url = directory.appendingPathComponent(candidate)
            if files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
        }
        BoxLog.write("plugin deleted app=\(appID) name=\(name)")
        return plugins(appID: appID)
    }

    private func containerStore(_ record: BoxImportedApp) -> BoxContainerStore {
        BoxContainerStore(appDirectory: root.appendingPathComponent(record.id.uuidString, isDirectory: true), record: record)
    }

    func containerPresentation(_ id: UUID,
                               runningContainerIDs: Set<UUID> = []) throws -> BoxContainerPresentation {
        guard let record = try knownRecords[id] ?? list().first(where: { $0.id == id }) else {
            throw BoxImportError.damagedRecord
        }
        let base: BoxContainerPresentation
        if let cached = presentationCache[id],
           Date().timeIntervalSince(cached.at) < 30 {
            base = cached.value
        } else {
            normalizeRuntimeTmpLinks(record: record, runningContainerIDs: runningContainerIDs)
            base = try containerStore(record).presentation()
            presentationCache[id] = (Date(), base)
        }
        return Self.overlayRunning(base, runningContainerIDs: runningContainerIDs)
    }

    private static func overlayRunning(_ presentation: BoxContainerPresentation,
                                       runningContainerIDs: Set<UUID>) -> BoxContainerPresentation {
        var copy = presentation
        copy.containers = presentation.containers.map { row in
            var row = row
            row.isRunning = runningContainerIDs.contains(row.id)
            return row
        }
        return copy
    }

    /// The runtime replaces <container>/tmp with a link to the host
    /// TMPDIR on every guest launch. That link makes the container
    /// store's safety walk reject delete/clone/export and size stats.
    /// For containers that are not running, restore tmp as a real empty
    /// directory (the runtime recreates the link on next launch; tmp
    /// contents live in the host TMPDIR and are ephemeral by definition).
    /// Removing a symlink never touches its target.
    private func normalizeRuntimeTmpLinks(record: BoxImportedApp,
                                          runningContainerIDs: Set<UUID>) {
        guard let index = try? containerStore(record).load() else { return }
        for entry in index.entries where !runningContainerIDs.contains(entry.id) {
            let tmp = root.appendingPathComponent(record.id.uuidString, isDirectory: true)
                .appendingPathComponent("Containers", isDirectory: true)
                .appendingPathComponent(entry.id.uuidString, isDirectory: true)
                .appendingPathComponent("tmp", isDirectory: true)
            guard (try? files.destinationOfSymbolicLink(atPath: tmp.path)) != nil else {
                continue
            }
            do {
                try files.removeItem(at: tmp)
                try files.createDirectory(at: tmp, withIntermediateDirectories: false)
                try protector.protect(tmp)
            } catch {
                BoxLog.write("tmp link normalization failed container=\(entry.id): "
                    + error.localizedDescription)
            }
        }
    }

    func performContainerAction(appID: UUID, action: BoxContainerAction, name: String? = nil,
                                backup: URL? = nil,
                                runningContainerIDs: Set<UUID> = []) throws -> BoxContainerOperationResult {
        guard !prepareInFlight.contains(appID) else { throw BoxBootstrapError.busy }
        guard let record = try knownRecords[appID] ?? list().first(where: { $0.id == appID }) else {
            throw BoxImportError.damagedRecord
        }
        let store = containerStore(record)
        let index = try store.load()
        // A running guest owns its container: no delete/switch/clone/
        // export/clear/rename/create (create switches the active
        // container) until the user closes it.
        if index.entries.contains(where: { runningContainerIDs.contains($0.id) }) {
            throw BoxImportError.guestRunning
        }
        if let name {
            let normalized = try BoxContainerStore.normalizedName(name)
            let renamedID: UUID? = if case .rename(let id) = action { id } else { nil }
            if index.entries.contains(where: {
                $0.id != renamedID
                    && $0.name.caseInsensitiveCompare(normalized) == .orderedSame
            }) {
                throw BoxImportError.duplicateContainerName
            }
        }
        normalizeRuntimeTmpLinks(record: record, runningContainerIDs: runningContainerIDs)
        presentationCache[appID] = nil
        let result = try store.perform(action, name: name, backup: backup)
        presentationCache[appID] = (Date(), result.presentation)
        return BoxContainerOperationResult(
            presentation: Self.overlayRunning(result.presentation,
                                              runningContainerIDs: runningContainerIDs),
            backupURL: result.backupURL, notice: result.notice)
    }

    private func ensureRoot() throws {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw BoxImportError.damagedRecord }
        try protector.protect(root)
    }

    /// Hash off the library actor so a multi-GB package does not block
    /// every other library operation behind it.
    private static func digestOffActor(_ url: URL) async throws -> String {
        try await Task.detached(priority: .utility) { try digest(url) }.value
    }

    private nonisolated static func digest(_ url: URL) throws -> String {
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
