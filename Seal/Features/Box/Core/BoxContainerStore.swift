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
    /// User-visible note about a side effect the UI should surface
    /// (e.g. a clone does not copy keychain credentials).
    var notice: String? = nil
}

enum BoxContainerError: LocalizedError {
    case invalidIndex, invalidName, invalidOperation, unsafeData, invalidBackup, insufficientSpace
    case keychainGroupUnavailable
    case keychainTeamChanged

    var code: String? {
        switch self {
        case .keychainGroupUnavailable: "SEAL-BOX-511"
        default: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .keychainGroupUnavailable:
            "容器过多，已没有可用的钥匙串隔离组，无法启动。请删掉不用的容器后再试。（SEAL-BOX-511）"
        case .keychainTeamChanged:
            "Seal 的签名团队已变更，客应用的钥匙串登录态保存在旧团队的隔离组下，无法迁移到新团队。再次启动将以新团队的隔离组运行，客应用需要重新登录。"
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
    /// (missing, -1, 0, out of range, duplicated within this app, or
    /// reserved by another app's container / quarantine). Allocation is
    /// global: `reserved` carries every group owned outside `entries`,
    /// so two apps can never be handed the same group. The starting
    /// point is hashed from the container UUID, then probes forward.
    /// Deterministic: the same index always allocates the same groups,
    /// which keeps recovery and tests reproducible. Entries that cannot
    /// be assigned (range exhausted) keep nil; callers on the launch path
    /// must treat that as an error, never as the bare group.
    /// Returns whether any entry changed.
    @discardableResult
    static func assignKeychainGroups(to entries: inout [BoxContainerEntry],
                                     reserved: Set<Int> = [],
                                     priorityID: UUID? = nil) -> Bool {
        var used = reserved.intersection(Set(keychainGroupRange))
        var changed = false
        // The active container is considered first so a dormant container
        // never keeps the group the launch path needs.
        let order = entries.indices.sorted { lhs, rhs in
            (entries[lhs].id == priorityID ? 0 : 1) < (entries[rhs].id == priorityID ? 0 : 1)
        }
        // First pass: keep the first holder of each valid, unreserved group.
        var kept = Set<Int>()
        for index in order {
            guard let group = entries[index].keychainGroupId,
                  keychainGroupRange.contains(group), !used.contains(group) else { continue }
            used.insert(group)
            kept.insert(index)
        }
        for index in order {
            if kept.contains(index) { continue }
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

    private var registryStore: BoxKeychainGroupRegistryStore {
        BoxKeychainGroupRegistryStore(root: appDirectory.deletingLastPathComponent())
    }

    /// Reconcile the global group registry with every app's container
    /// index and return the groups reserved outside `entries` plus the
    /// registry to persist after allocation.
    ///
    /// Bootstrap: containers allocated before the registry existed are
    /// claimed from their indexes (deterministic directory order; a
    /// legacy cross-app collision keeps the first claimant and the other
    /// container is reassigned by the caller). Owners whose container no
    /// longer exists anywhere are quarantined until their items purge.
    /// An unreadable sibling index blocks pruning/purging (its containers
    /// may still be alive) but never blocks this app's own allocation
    /// beyond the groups already registered.
    private func reconcileRegistry(ownEntries: [BoxContainerEntry]) throws
        -> (reserved: Set<Int>, registry: BoxKeychainGroupRegistry) {
        let store = registryStore
        var registry = try store.load()
        let root = appDirectory.deletingLastPathComponent()
        var allContainerIDs = Set(ownEntries.map(\.id))
        var scanComplete = true
        let siblings = (try? fm.contentsOfDirectory(atPath: root.path))?.sorted() ?? []
        for name in siblings {
            guard let appID = UUID(uuidString: name), appID != record.id else { continue }
            let indexURL = root.appendingPathComponent(name)
                .appendingPathComponent("ContainerIndex.json")
            guard fm.fileExists(atPath: indexURL.path) else { continue }
            do {
                let values = try indexURL.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, size > 0, size <= 2 * 1024 * 1024 else {
                    scanComplete = false
                    continue
                }
                let sibling = try JSONDecoder().decode(
                    BoxContainerIndex.self, from: Data(contentsOf: indexURL))
                for entry in sibling.entries {
                    allContainerIDs.insert(entry.id)
                    guard let group = entry.keychainGroupId,
                          Self.keychainGroupRange.contains(group),
                          registry.owners[String(group)] == nil,
                          !registry.quarantinedGroups.contains(group) else { continue }
                    registry.owners[String(group)] = entry.id
                }
            } catch {
                scanComplete = false
            }
        }
        if scanComplete {
            // Owners that vanished without a purge (deleted by an older
            // build) keep their group quarantined, never reusable, until
            // the leftover items are confirmed deleted.
            for (key, owner) in registry.owners where !allContainerIDs.contains(owner) {
                if let group = Int(key), Self.keychainGroupRange.contains(group),
                   !registry.quarantinedGroups.contains(group) {
                    registry.quarantinedGroups.append(group)
                }
                registry.owners.removeValue(forKey: key)
            }
            if let team = BoxKeychainGroups.currentTeamIdentifier() {
                registry.quarantinedGroups.removeAll {
                    BoxKeychainGroups.purge(teamIdentifier: team, suffix: $0)
                }
            }
        }
        let ownIDs = Set(ownEntries.map(\.id))
        var reserved = Set(registry.quarantinedGroups.filter {
            Self.keychainGroupRange.contains($0)
        })
        for (key, owner) in registry.owners where !ownIDs.contains(owner) {
            if let group = Int(key), Self.keychainGroupRange.contains(group) {
                reserved.insert(group)
            }
        }
        return (reserved, registry)
    }

    /// Persist ownership for `entries` after allocation, releasing any
    /// group this app's containers no longer hold.
    private func recordOwnership(_ entries: [BoxContainerEntry],
                                 registry: inout BoxKeychainGroupRegistry) throws {
        let ownIDs = Set(entries.map(\.id))
        registry.owners = registry.owners.filter { !ownIDs.contains($0.value) }
        for entry in entries {
            guard let group = entry.keychainGroupId,
                  Self.keychainGroupRange.contains(group) else { continue }
            registry.owners[String(group)] = entry.id
        }
        try registryStore.save(registry)
    }

    /// Delete a container's keychain items before its group can be
    /// reused. Failure quarantines the group instead of freeing it, so a
    /// later container can never inherit the deleted guest's login state.
    /// A group registered to a different container (legacy collision) is
    /// never purged from here: its items may belong to that guest.
    func purgeKeychainGroup(for entry: BoxContainerEntry) {
        guard let group = entry.keychainGroupId,
              Self.keychainGroupRange.contains(group) else { return }
        guard var registry = try? registryStore.load() else { return }
        if let owner = registry.owners[String(group)], owner != entry.id { return }
        let purged = BoxKeychainGroups.currentTeamIdentifier().map {
            BoxKeychainGroups.purge(teamIdentifier: $0, suffix: group)
        } ?? false
        registry.owners.removeValue(forKey: String(group))
        if !purged, !registry.quarantinedGroups.contains(group) {
            registry.quarantinedGroups.append(group)
        }
        try? registryStore.save(registry)
    }

    /// Rebuild the LC metadata from authoritative records, including after
    /// interruption between an index commit and its derived metadata write.
    /// Missing/invalid keychain groups are allocated globally (1...127,
    /// never another container's group, never the bare group) and
    /// persisted first.
    ///
    /// Only the active container's metadata is authoritative for launch:
    /// a damaged non-active container never blocks a healthy one, and an
    /// unassigned container's plist is left untouched instead of being
    /// written the -1 sentinel the runtime used to read as the bare
    /// group. When `activeContainerID` is given (launch path), that
    /// container must end up with a group or this throws SEAL-BOX-511;
    /// a signing-team change since the groups were last used throws
    /// once with an explicit non-migration notice.
    func synchronizeLCMetadata(_ index: BoxContainerIndex,
                               activeContainerID: UUID? = nil) throws {
        let launchPath = activeContainerID != nil
        let reconciled = try reconcileRegistry(ownEntries: index.entries)
        let reserved = reconciled.reserved
        var registry = reconciled.registry
        if launchPath, let team = BoxKeychainGroups.currentTeamIdentifier() {
            if let last = registry.lastTeamIdentifier, last != team {
                registry.lastTeamIdentifier = team
                try registryStore.save(registry)
                throw BoxContainerError.keychainTeamChanged
            }
            if registry.lastTeamIdentifier == nil {
                registry.lastTeamIdentifier = team
            }
        }
        var updated = index
        if Self.assignKeychainGroups(to: &updated.entries, reserved: reserved,
                                     priorityID: updated.activeID) {
            try save(updated)
        }
        try recordOwnership(updated.entries, registry: &registry)
        for entry in updated.entries {
            let isActive = entry.id == updated.activeID
            guard let group = entry.keychainGroupId,
                  Self.keychainGroupRange.contains(group) else {
                if isActive, launchPath {
                    throw BoxContainerError.keychainGroupUnavailable
                }
                continue
            }
            if isActive {
                try BoxLCContainerMetadata.write(directory: path(entry.id), name: entry.name,
                                                 appIdentifier: record.bundleIdentifier,
                                                 keychainGroupId: group)
            } else {
                // Best-effort refresh; a damaged dormant container must
                // not block the active one. It is rewritten when it
                // becomes active, before any launch reads it.
                try? BoxLCContainerMetadata.write(directory: path(entry.id), name: entry.name,
                                                  appIdentifier: record.bundleIdentifier,
                                                  keychainGroupId: group)
            }
        }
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
            guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw BoxContainerError.unsafeData }
            let relative = String(url.standardizedFileURL.path.dropFirst(prefix.count))
            // Symbolic links are never followed, copied or exported. The
            // runtime's own <container>/tmp link (to the host temporary
            // directory) is expected and normalized away; a guest-created
            // link anywhere else is likewise excluded rather than
            // bricking delete/clone/export/size for the whole container.
            // Delete and clear-cache remove the link itself without
            // touching its target.
            if v.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard v.isDirectory == true || v.isRegularFile == true else {
                // FIFOs/sockets/devices a guest may create: excluded from
                // clone/export/size, never a reason to brick the container.
                enumerator.skipDescendants()
                continue
            }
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

    /// Incremental size cache: a full tree walk per container on every
    /// presentation is the refresh hot path. Sizes are cached per
    /// container for 30s and invalidated by any mutation through
    /// perform(); a guest writing while running can stale a size by at
    /// most that window, which the next refresh after close corrects.
    nonisolated(unsafe) private static var sizeCache: [UUID: (at: Date, size: Int64?, cacheSize: Int64?)] = [:]
    private static let sizeCacheLock = NSLock()

    static func invalidateSizeCache() {
        sizeCacheLock.lock(); defer { sizeCacheLock.unlock() }
        sizeCache.removeAll()
    }

    private func cachedSizes(_ id: UUID) -> (size: Int64?, cacheSize: Int64?) {
        Self.sizeCacheLock.lock()
        let hit = Self.sizeCache[id]
        Self.sizeCacheLock.unlock()
        if let hit, Date().timeIntervalSince(hit.at) < 30 {
            return (hit.size, hit.cacheSize)
        }
        let items = try? walk(path(id))
        var size: Int64?
        var cacheSize: Int64?
        if let items {
            // Single pass for total and cache sizes.
            var total: Int64 = 0
            var cache: Int64 = 0
            var overflow = false
            for item in items where !item.2 {
                let (sum, bad) = total.addingReportingOverflow(item.3)
                if bad || item.3 < 0 { overflow = true; break }
                total = sum
                if item.0.hasPrefix("Library/Caches/") { cache += item.3 }
            }
            if !overflow { size = total; cacheSize = cache }
        }
        Self.sizeCacheLock.lock()
        Self.sizeCache[id] = (Date(), size, cacheSize)
        Self.sizeCacheLock.unlock()
        return (size, cacheSize)
    }

    func presentation() throws -> BoxContainerPresentation {
        let index = try load()
        try synchronizeLCMetadata(index)
        return BoxContainerPresentation(containers: index.entries.map { entry in
            let sizes = cachedSizes(entry.id)
            return BoxContainerRowModel(id: entry.id, name: entry.name,
                relativePath: "BoxV2/Library/" + record.id.uuidString + "/Containers/" + entry.id.uuidString,
                size: sizes.size,
                cacheSize: sizes.cacheSize,
                createdAt: entry.createdAt, isRunning: false)
        }, activeContainerID: index.activeID)
    }

    private func add(_ index: inout BoxContainerIndex, name: String, populate: (URL) throws -> Void) throws {
        guard index.entries.count < 512 else { throw BoxContainerError.invalidOperation }
        var entry = BoxContainerEntry(id: UUID(), name: try Self.normalizedName(name), createdAt: Date())
        // Allocate the keychain group up front (new, cloned and restored
        // containers alike) so the metadata written below already carries
        // it and the persisted entry matches. Allocation is global: groups
        // owned by other apps' containers and quarantined groups are
        // reserved. No group left: fail clearly instead of ever using
        // Seal's bare group or sharing another guest's group.
        let reconciled = try reconcileRegistry(ownEntries: index.entries)
        let reserved = reconciled.reserved
        var registry = reconciled.registry
        var probe = index.entries + [entry]
        Self.assignKeychainGroups(to: &probe, reserved: reserved, priorityID: entry.id)
        guard let group = probe.last?.keychainGroupId else {
            throw BoxContainerError.keychainGroupUnavailable
        }
        entry.keychainGroupId = group
        // Persist any repair of existing entries the probe performed so
        // the index and registry never disagree about ownership. Write
        // the repaired index back now, not only in the final save: if
        // populate() below fails, the repair must not be lost and then
        // re-probed differently on the next attempt.
        let repaired = Array(probe.dropLast())
        if repaired != index.entries {
            var repairedIndex = index
            repairedIndex.entries = repaired
            try save(repairedIndex)
        }
        index.entries = repaired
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
        // The index is committed; ownership recording is rebuilt by
        // reconcile on the next allocation, so its failure must not
        // delete a container the index now points at.
        published = false
        try? recordOwnership(index.entries, registry: &registry)
    }

    func perform(_ action: BoxContainerAction, name: String? = nil, backup: URL? = nil) throws -> BoxContainerOperationResult {
        defer { Self.invalidateSizeCache() }
        var index = try load()
        let current = index.activeID
        func requireCurrent(_ id: UUID) throws {
            guard id == current else { throw BoxContainerError.invalidOperation }
        }
        var exported: URL?
        var notice: String?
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
                // Copy from the walk list, not copyItem on top-level
                // children: walk excludes symbolic links (the runtime
                // tmp link and any guest-created link) so no link target
                // outside the container is ever copied in.
                // LCContainerInfo.plist is copied so spoof/isolate
                // settings survive; add() rewrites name/app/group while
                // preserving those fields. Keychain items are not
                // copied: the clone gets its own group.
                for item in items {
                    try Task.checkCancellation()
                    let destination = target.appendingPathComponent(item.0)
                    if item.2 {
                        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                    } else {
                        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
                        try fm.copyItem(at: item.1, to: destination)
                    }
                }
                let tmp = target.appendingPathComponent("tmp", isDirectory: true)
                if !fm.fileExists(atPath: tmp.path) {
                    try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
                }
            }
            notice = "克隆完成。钥匙串登录态不随克隆复制，新容器需要重新登录。"
        case .rename(let id):
            try requireCurrent(id)
            guard let i = index.entries.firstIndex(where: { $0.id == id }), let name else { throw BoxContainerError.invalidName }
            index.entries[i].name = try Self.normalizedName(name)
            try save(index)
        case .delete(let id):
            try requireCurrent(id)
            guard index.entries.count > 1 else { throw BoxContainerError.invalidOperation }
            // No safety walk: a guest-created symlink or special file
            // must never make its own container undeletable. Removing
            // the tree removes links themselves, never their targets.
            let entryToPurge = index.entries.first(where: { $0.id == id })
            index.entries.removeAll { $0.id == id }
            guard let replacement = index.entries.first else { throw BoxContainerError.invalidIndex }
            index.activeID = replacement.id
            // Atomic from the catalog's point of view: rename the tree
            // out of the live namespace first, commit the index, then
            // delete the renamed tree. If the index commit fails the
            // tree is renamed back untouched; if deletion fails the
            // .deleted- orphan is retried by the library sweep and is
            // never referenced by the index.
            let trash = base.appendingPathComponent(".deleted-" + id.uuidString, isDirectory: true)
            try fm.moveItem(at: path(id), to: trash)
            do {
                try save(index)
            } catch {
                try? fm.moveItem(at: trash, to: path(id))
                throw error
            }
            // Purge only after the index commit: purging first meant a
            // failed commit restored the container with its keychain
            // login state already destroyed and its group quarantined.
            // A crash between commit and purge is covered by registry
            // reconciliation quarantining the vanished owner.
            if let entryToPurge {
                purgeKeychainGroup(for: entryToPurge)
            }
            try? fm.removeItem(at: trash)
        case .clearCache(let id):
            try requireCurrent(id)
            let library = path(id).appendingPathComponent("Library", isDirectory: true)
            guard fm.fileExists(atPath: library.path) else { break }
            try checkedDirectory(library)
            let cache = library.appendingPathComponent("Caches", isDirectory: true)
            guard fm.fileExists(atPath: cache.path) else { break }
            // No walk: removing children removes links themselves, and a
            // guest-created link must not brick cache clearing.
            for child in try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) {
                try fm.removeItem(at: child)
            }
        case .clearData(let id):
            try requireCurrent(id)
            // Clear the guest's data in place: every child goes
            // except the container metadata plist (rebuilt on next
            // launch anyway) and a fresh tmp. Removing children
            // removes links themselves, never their targets, so a
            // guest-created symlink cannot brick clearing. The
            // keychain group stays assigned to this container; its
            // items are purged so login state clears with the data.
            let container = path(id)
            try checkedDirectory(container)
            for child in try fm.contentsOfDirectory(at: container, includingPropertiesForKeys: nil) {
                if child.lastPathComponent == "LCContainerInfo.plist" { continue }
                try fm.removeItem(at: child)
            }
            try fm.createDirectory(
                at: container.appendingPathComponent("tmp", isDirectory: true),
                withIntermediateDirectories: true)
            if let entry = index.entries.first(where: { $0.id == id }),
               let group = entry.keychainGroupId,
               Self.keychainGroupRange.contains(group),
               let team = BoxKeychainGroups.currentTeamIdentifier() {
                _ = BoxKeychainGroups.purge(teamIdentifier: team, suffix: group)
            }
            notice = "数据已清除，应用保留，下次打开为全新状态。"
        case .exportBackup(let id):
            try requireCurrent(id)
            exported = try exportBackup(id)
        case .importBackup:
            guard let backup else { throw BoxContainerError.invalidBackup }
            try add(&index, name: name ?? "恢复的容器") { target in
                try importBackup(backup, into: target)
            }
        }
        return BoxContainerOperationResult(presentation: try presentation(), backupURL: exported, notice: notice)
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
            guard let raw = ArchivePathValidator.normalizedArchivePath(entry.path(using: .utf8)),
                  entry.type != .symlink else { throw BoxContainerError.invalidBackup }
            if raw.isEmpty { continue }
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
            // Lexical derivation from the standardized target root;
            // standardizing a not-yet-created child separately can
            // resolve symlinks asymmetrically and reject valid entries.
            let destination = URL(fileURLWithPath: target.standardizedFileURL.path, isDirectory: true)
                .appendingPathComponent(relative)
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
