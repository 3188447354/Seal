import Darwin
import Foundation
import ImageIO
import ZIPFoundation

struct BoxGuest: Identifiable, Codable, Sendable {
    struct Package: Codable, Sendable {
        let id: UUID
        let name: String
        let version: String
        let build: String
        let size: Int64
        let sha256: String
        let executable: BoxArchiveInspection.Executable
    }

    struct Container: Identifiable, Codable, Sendable {
        let id: UUID
        var name: String
    }

    struct ContainerSnapshot: Codable, Sendable {
        let storageID: UUID?
        let containers: [Container]
        let selectedID: UUID
    }

    let schemaVersion: Int
    let id: UUID
    let bundleIdentifier: String
    let importedAt: Date
    var customName: String?
    var customIconID: UUID?
    var package: Package
    var previousPackage: Package?
    var containers: [Container]
    var selectedContainerID: UUID
    var containerStorageID: UUID?
    var previousContainers: ContainerSnapshot?

    var name: String { customName ?? package.name }

    var containerSnapshot: ContainerSnapshot {
        .init(storageID: containerStorageID, containers: containers, selectedID: selectedContainerID)
    }
}

actor BoxLibrary {
    #if BOX_RUNTIME_TEST
    static let shared = BoxLibrary(sharedRoot: BoxSandbox.root)
    #else
    static let shared = BoxLibrary()
    #endif
    private var root: URL
    private let privateRoot: URL
    private let sharedRoot: URL?
    private let supportedOS: OperatingSystemVersion
    private let files = FileManager.default

    init(
        root: URL = URL.applicationSupportDirectory.appending(path: "Box", directoryHint: .isDirectory),
        supportedOS: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        sharedRoot: URL? = nil
    ) {
        self.root = root
        self.privateRoot = root
        self.sharedRoot = sharedRoot
        self.supportedOS = supportedOS
    }

    #if BOX_RUNTIME_TEST
    private func sharedAccess(mutating: Bool = false) throws -> BoxRuntimeLease? {
        let marker = privateRoot.appendingPathComponent("SharedStoreMigrated")
        guard let sharedRoot else {
            if files.fileExists(atPath: marker.path) {
                throw BoxSandbox.failure("Box 共享组权限丢失，已停止访问旧数据副本以避免分叉。")
            }
            return nil
        }
        let lease = try BoxRuntimeLease(root: sharedRoot)
        let destination = BoxLiveProcess.store(sharedRoot)
        if !files.fileExists(atPath: destination.path) {
            guard !files.fileExists(atPath: marker.path) else {
                throw BoxSandbox.failure("Box 共享数据目录缺失，请恢复备份。")
            }
            let temporary = sharedRoot.appendingPathComponent("Migration-" + UUID().uuidString, isDirectory: true)
            defer { try? files.removeItem(at: temporary) }
            if files.fileExists(atPath: privateRoot.path) {
                try files.copyItem(at: privateRoot, to: temporary)
            } else {
                try files.createDirectory(at: temporary, withIntermediateDirectories: false)
            }
            try files.moveItem(at: temporary, to: destination)
        }
        _ = try BoxSandbox.directory(destination)
        if !files.fileExists(atPath: marker.path) {
            try files.createDirectory(at: privateRoot, withIntermediateDirectories: true)
            try Data("1".utf8).write(to: marker, options: .atomic)
        }
        root = destination
        // Native code shares the Box group, so never follow group-controlled
        // links when the more privileged Seal host accesses its store.
        for directory in [library, staging] {
            if !files.fileExists(atPath: directory.path) {
                try files.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            _ = try BoxSandbox.directory(directory)
        }
        if mutating { try BoxLiveProcess.cancel(root: sharedRoot) }
        return lease
    }

    func exportPreparedNativeMain(_ containerID: UUID, for id: UUID, expectedSHA256: String) throws -> URL {
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        let (guest, launch) = try exchangeLaunch(id, containerID: containerID, expectedSHA256: expectedSHA256)
        let source = try verifiedOriginal(for: guest)
        let folder = files.temporaryDirectory.appendingPathComponent("BoxNativePreparation-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let output = folder.appendingPathComponent("Box-Prepared-Main.zip")
        do {
            _ = try BoxJITLessSigning.resign(source, output: output, original: launch, prepareMain: true)
            return output
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// Early executable target only. The current ExtensionKit scene must never
    /// consume this request. Scene activation for this target is not wired yet.
    func prepareEarlyMainLaunch(_ containerID: UUID, for id: UUID, expectedSHA256: String) throws {
        guard let sharedRoot else { throw BoxSandbox.failure("当前签名未授权 Box 专属 App Group。") }
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        let (guest, launch) = try exchangeLaunch(id, containerID: containerID, expectedSHA256: expectedSHA256)
        guard try pluginStore(for: guest.id).enabledRuntimeFiles().isEmpty else {
            throw BoxSandbox.failure("普通 IPA 早期启动暂不支持插件，请先禁用。")
        }
        let source = try verifiedOriginal(for: guest)
        let requestID = UUID()
        let artifact = BoxLiveProcess.signedArtifact(requestID, root: sharedRoot)
        var published = false
        defer { if !published { try? files.removeItem(at: artifact) } }
        let hash = try BoxJITLessSigning.resign(source, output: artifact, original: launch, prepareMain: true)
        let request = BoxLiveProcess.Request(id: requestID, createdAt: Date(), launch: launch,
                                             packageID: guest.package.id, storageID: guest.containerStorageID,
                                             signedSHA256: hash, preparedMain: true)
        _ = try BoxLiveProcess.paths(for: request, root: sharedRoot)
        try BoxLiveProcess.publish(request, root: sharedRoot)
        published = true
    }

    @discardableResult
    func prepareSharedLaunch(_ containerID: UUID, for id: UUID, expectedSHA256: String, resign: Bool = false) throws -> UUID {
        guard let sharedRoot else { throw BoxSandbox.failure("当前签名未授权 Box 专属 App Group。") }
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        let (guest, launch) = try exchangeLaunch(id, containerID: containerID, expectedSHA256: expectedSHA256)
        let source = try verifiedOriginal(for: guest)
        let requestID = UUID()
        let artifact = BoxLiveProcess.signedArtifact(requestID, root: sharedRoot)
        var published = false
        defer { if !published { try? files.removeItem(at: artifact) } }
        let plugins = try pluginStore(for: guest.id).enabledRuntimeFiles()
        guard resign || plugins.isEmpty else {
            throw BoxSandbox.failure("已启用插件，请选择重签并运行，或先禁用插件。")
        }
        let signedHash = resign ? try BoxJITLessSigning.resign(source, output: artifact, original: launch,
                                                              plugins: plugins) : nil
        let request = BoxLiveProcess.Request(id: requestID, createdAt: Date(), launch: launch,
                                             packageID: guest.package.id, storageID: guest.containerStorageID,
                                             signedSHA256: signedHash,
                                             pluginIDs: plugins.map { $0.record.id })
        _ = try BoxLiveProcess.paths(for: request, root: sharedRoot)
        try BoxLiveProcess.publish(request, root: sharedRoot)
        published = true
        return requestID
    }
    #endif

    func guests() throws -> [BoxGuest] {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        return try guestsUnlocked()
    }

    private func guestsUnlocked() throws -> [BoxGuest] {
        try open()
        return try files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            let record = try read(id)
            try cleanUnreferencedFiles(in: url, record: record)
            return record
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func importIPA(_ source: URL, replacing id: UUID? = nil) throws -> BoxGuest {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guests = try guestsUnlocked()
        let old = try id.map(read)
        guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let transaction = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: transaction) }
        let copied = transaction.appending(path: "Original.ipa", directoryHint: .notDirectory)
        try copyToStaging(source, to: copied)
        let executable = try BoxArchiveInspection.inspect(copied, in: transaction, supportedOS: supportedOS)
        let parsed = try IPAParserService().parse(url: copied)
        let hash = try AppFileStore.streamingSHA256(url: copied)
        if let existing = guests.first(where: { $0.package.sha256 == hash || $0.previousPackage?.sha256 == hash }) {
            throw failure("「\(existing.name)」已保留这一份 IPA。", code: "SEAL-BOX-006")
        }
        if let old {
            guard old.bundleIdentifier == parsed.bundleIdentifier else {
                throw failure("更新包需要与原应用使用相同的 Bundle ID。", code: "SEAL-BOX-007")
            }
        } else if let existing = guests.first(where: { $0.bundleIdentifier == parsed.bundleIdentifier }) {
            throw failure("请从「\(existing.name)」的菜单选择更新 IPA。", code: "SEAL-BOX-007")
        }
        let package = BoxGuest.Package(id: UUID(), name: parsed.name, version: parsed.version,
                                       build: parsed.buildNumber, size: parsed.fileSize, sha256: hash,
                                       executable: executable)
        try Task.checkCancellation()
        if var guest = old {
            let folder = directory(guest.id)
            let destination = packageURL(package.id, in: folder)
            let icon = iconURL(package.id, in: folder)
            let nextContainers = containerRoot(package.id, in: folder)
            let stagedContainers = transaction.appending(path: "NextContainers", directoryHint: .isDirectory)
            try files.createDirectory(at: stagedContainers, withIntermediateDirectories: false)
            do {
                for container in guest.containers {
                    try Task.checkCancellation()
                    let source = try checkedContainer(container.id, in: guest)
                    try files.copyItem(at: source, to: stagedContainers.appending(path: container.id.uuidString))
                }
                try Task.checkCancellation()
                try files.createDirectory(at: nextContainers.deletingLastPathComponent(), withIntermediateDirectories: true)
                try files.moveItem(at: stagedContainers, to: nextContainers)
                try files.moveItem(at: copied, to: destination)
                try parsed.iconData?.write(to: icon, options: .atomic)
                guest.previousPackage = guest.package
                guest.previousContainers = guest.containerSnapshot
                guest.package = package
                guest.containerStorageID = package.id
                try save(guest, in: folder)
            } catch {
                try? files.removeItem(at: nextContainers)
                try? files.removeItem(at: destination)
                try? files.removeItem(at: icon)
                throw error
            }
            try? cleanUnreferencedFiles(in: folder, record: guest)
            return guest
        }
        let container = BoxGuest.Container(id: UUID(), name: "默认容器")
        let guest = BoxGuest(schemaVersion: 1, id: UUID(), bundleIdentifier: parsed.bundleIdentifier,
                             importedAt: Date(), package: package, containers: [container],
                             selectedContainerID: container.id)
        try files.moveItem(at: copied, to: packageURL(package.id, in: transaction))
        try createContainerDirectory(container.id, in: transaction)
        try parsed.iconData?.write(to: iconURL(package.id, in: transaction), options: .atomic)
        try save(guest, in: transaction)
        try files.moveItem(at: transaction, to: directory(guest.id))
        return guest
    }

    func icon(for id: UUID, packageID: UUID, customIconID: UUID?) -> Data? {
        #if BOX_RUNTIME_TEST
        let lease: BoxRuntimeLease?
        do { lease = try sharedAccess() } catch { return nil }
        defer { withExtendedLifetime(lease) {} }
        #endif
        let folder = directory(id)
        func load(_ url: URL) -> Data? {
            #if BOX_RUNTIME_TEST
            if sharedRoot != nil {
                guard (try? BoxSandbox.regular(url)) != nil else { return nil }
            }
            #endif
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, (1...8_388_608).contains(size) else { return nil }
            return try? Data(contentsOf: url)
        }
        if let customIconID, let data = load(iconURL(customIconID, in: folder)) { return data }
        return load(iconURL(packageID, in: folder))
    }

    func setGuestIcon(_ id: UUID, from source: URL?) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        let folder = directory(id)
        let previous = guest.customIconID
        var stagedIcon: URL?
        do {
            if let source {
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                let iconID = UUID()
                let destination = iconURL(iconID, in: folder)
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 25_000_000,
                      let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 256
                      ] as CFDictionary),
                      let output = CGImageDestinationCreateWithURL(destination as CFURL, "public.png" as CFString, 1, nil) else {
                    throw failure("请选择可读取且小于 25 MB 的图片。", code: "SEAL-BOX-012")
                }
                stagedIcon = destination
                CGImageDestinationAddImage(output, thumbnail, nil)
                guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
                guest.customIconID = iconID
            } else {
                guest.customIconID = nil
            }
            try save(guest, in: folder)
        } catch {
            if let stagedIcon { try? files.removeItem(at: stagedIcon) }
            throw error
        }
        if let previous { try? files.removeItem(at: iconURL(previous, in: folder)) }
    }

    func renameGuest(_ id: UUID, name: String) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guest.customName = trimmed.isEmpty ? nil : try validatedName(trimmed)
        try save(guest, in: directory(id))
    }

    func plugins(for id: UUID) throws -> [BoxPluginStorage.Record] {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        _ = try read(id)
        let store = pluginStore(for: id)
        try store.cleanUnreferencedFiles()
        return try store.records()
    }

    func importPlugin(_ source: URL, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        _ = try read(id)
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        try pluginStore(for: id).add(source)
    }

    func setPluginEnabled(_ enabled: Bool, pluginID: UUID, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        _ = try read(id)
        try pluginStore(for: id).setEnabled(enabled, id: pluginID)
    }

    func removePlugin(_ pluginID: UUID, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        _ = try read(id)
        try pluginStore(for: id).remove(pluginID)
    }

    private func pluginStore(for id: UUID) -> BoxPluginStorage {
        .init(root: directory(id).appendingPathComponent("Plugins", isDirectory: true),
              supportedOS: supportedOS, digest: AppFileStore.streamingSHA256(url:))
    }

    func originalIPA(for id: UUID) throws -> URL {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        return packageURL(guest.package.id, in: directory(id))
    }

    func exportIPA(for id: UUID, expectedSHA256: String? = nil) throws -> URL {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        if let expectedSHA256, guest.package.sha256 != expectedSHA256 {
            throw failure("所选 IPA 版本已变化，请重新打开运行入口。", code: "SEAL-BOX-008")
        }
        let source = try verifiedOriginal(for: guest)
        let export = files.temporaryDirectory.appending(path: "BoxExport-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: export, withIntermediateDirectories: false)
        let target = export.appending(path: "Original.ipa", directoryHint: .notDirectory)
        do {
            // A receiving app must not be able to mutate the retained IPA via a hard link.
            try files.copyItem(at: source, to: target)
            guard try AppFileStore.streamingSHA256(url: target) == guest.package.sha256 else {
                throw failure("导出的 IPA 校验失败。", code: "SEAL-BOX-008")
            }
            return target
        } catch {
            try? files.removeItem(at: export)
            throw error
        }
    }

    /// Runs the real, non-executing preparation stage and removes the transient app.
    /// No launch, JIT or entitlement claim is made by a successful preparation.
    func validateRuntimePreparation(for id: UUID) throws -> BoxArchiveInspection.PreparationReport {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        _ = try checkedContainer(guest.selectedContainerID, in: guest)
        let source = try verifiedOriginal(for: guest)
        let transaction = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: transaction) }
        let prepared = try BoxArchiveInspection.materialize(source, in: transaction, supportedOS: supportedOS)
        // Read the same original again after processing; detect modifications during preparation.
        _ = try verifiedOriginal(for: guest)
        return .init(executable: prepared.executable, embeddedLibraries: prepared.embeddedLibraries,
                     linkage: prepared.linkage)
    }

    private func verifiedOriginal(for guest: BoxGuest) throws -> URL {
        let source = packageURL(guest.package.id, in: directory(guest.id))
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map({ Int64($0) }) == guest.package.size,
              try AppFileStore.streamingSHA256(url: source) == guest.package.sha256 else {
            throw failure("原始 IPA 校验失败。请重新导入可信的 IPA。", code: "SEAL-BOX-008")
        }
        return source
    }

    func rollbackPackage(for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        guard let previous = guest.previousPackage else { throw CocoaError(.fileNoSuchFile) }
        let candidate = packageURL(previous.id, in: directory(id))
        guard try AppFileStore.streamingSHA256(url: candidate) == previous.sha256 else {
            throw failure("保留的 IPA 校验失败。", code: "SEAL-BOX-008")
        }
        if let snapshot = guest.previousContainers {
            var restored = guest
            restored.containerStorageID = snapshot.storageID
            restored.containers = snapshot.containers
            restored.selectedContainerID = snapshot.selectedID
            guard snapshot.containers.contains(where: { $0.id == snapshot.selectedID }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for container in snapshot.containers { _ = try checkedContainer(container.id, in: restored) }
            restored.previousContainers = guest.containerSnapshot
            guest = restored
        }
        try Task.checkCancellation()
        guest.previousPackage = guest.package
        guest.package = previous
        try save(guest, in: directory(id))
    }

    func addContainer(for id: UUID, name: String, cloning sourceID: UUID? = nil) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        let container = BoxGuest.Container(id: UUID(), name: try validatedName(name))
        let folder = directory(id)
        let destination = containerURL(container.id, in: folder, storageID: guest.containerStorageID)
        do {
            if let sourceID {
                try files.copyItem(at: checkedContainer(sourceID, in: guest), to: destination)
            } else {
                try createContainerDirectory(container.id, in: folder, storageID: guest.containerStorageID)
            }
            try Task.checkCancellation()
            guest.containers.append(container)
            try save(guest, in: folder)
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
    }

    func selectContainer(_ containerID: UUID, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        guard guest.containers.contains(where: { $0.id == containerID }) else { throw CocoaError(.fileNoSuchFile) }
        guest.selectedContainerID = containerID
        try save(guest, in: directory(id))
    }

    func renameContainer(_ containerID: UUID, for id: UUID, name: String) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        guard let index = guest.containers.firstIndex(where: { $0.id == containerID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        guest.containers[index].name = try validatedName(name)
        try save(guest, in: directory(id))
    }

    func removeContainer(_ containerID: UUID, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        var guest = try read(id)
        guard guest.selectedContainerID != containerID,
              guest.containers.contains(where: { $0.id == containerID }) else {
            throw failure("请先选择另一个数据容器。", code: "SEAL-BOX-009")
        }
        guest.containers.removeAll { $0.id == containerID }
        try save(guest, in: directory(id))
        try? files.removeItem(at: containerURL(containerID, in: directory(id), storageID: guest.containerStorageID))
    }

    func containerSizes(for id: UUID) throws -> [UUID: Int64] {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var sizes: [UUID: Int64] = [:]
        for container in guest.containers {
            let source = try checkedContainer(container.id, in: guest)
            var enumerationError: Error?
            guard let enumerator = files.enumerator(at: source, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                enumerationError = error
                return false
            }) else { throw CocoaError(.fileReadNoSuchFile) }
            var size: Int64 = 0
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                let values = try url.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true { enumerator.skipDescendants() }
                else if values.isRegularFile == true { size += Int64(values.fileSize ?? 0) }
            }
            if let enumerationError { throw enumerationError }
            sizes[container.id] = size
        }
        return sizes
    }

    func clearContainerCaches(_ containerID: UUID, for id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        let source = try checkedContainer(containerID, in: read(id)).resolvingSymlinksInPath()
        for path in ["Library/Caches", "tmp"] {
            let cache = source.appendingPathComponent(path, isDirectory: true)
            guard cache.resolvingSymlinksInPath().path == cache.path else { throw CocoaError(.fileReadCorruptFile) }
        }
        for path in ["Library/Caches", "tmp"] {
            let cache = source.appendingPathComponent(path, isDirectory: true)
            if files.fileExists(atPath: cache.path) { try files.removeItem(at: cache) }
            try files.createDirectory(at: cache, withIntermediateDirectories: true)
        }
    }

    private func exchangeLaunch(_ id: UUID, containerID: UUID, expectedSHA256: String) throws -> (BoxGuest, BoxLaunchDescriptor) {
        let guest = try read(id)
        guard guest.package.sha256 == expectedSHA256 else {
            throw BoxContainerExchange.failure("IPA 版本已变化，请重新打开运行入口。")
        }
        _ = try checkedContainer(containerID, in: guest)
        return (guest, BoxLaunchDescriptor(guestID: id, containerID: containerID,
                                           bundleIdentifier: guest.bundleIdentifier, sha256: expectedSHA256))
    }

    func exportContainerForRuntime(_ containerID: UUID, for id: UUID, expectedSHA256: String) throws -> URL {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let (guest, launch) = try exchangeLaunch(id, containerID: containerID, expectedSHA256: expectedSHA256)
        let folder = files.temporaryDirectory.appending(path: "BoxExchange-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let output = folder.appending(path: "Box-Container-In.zip")
        do {
            try BoxContainerExchange.write(checkedContainer(containerID, in: guest), to: output, launch: launch, base: nil)
            return output
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    func importContainerFromRuntime(_ containerID: UUID, for id: UUID, expectedSHA256: String, source: URL) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        let (guest, launch) = try exchangeLaunch(id, containerID: containerID, expectedSHA256: expectedSHA256)
        let target = try checkedContainer(containerID, in: guest)
        let transaction = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: transaction) }
        let local = transaction.appending(path: "Return.zip")
        try copyToStaging(source, to: local)
        let restored = transaction.appending(path: "Data", directoryHint: .isDirectory)
        let manifest = try BoxContainerExchange.extract(local, to: restored, launch: launch, returning: true)
        guard let base = manifest.base, try BoxContainerExchange.inventory(target) == base else {
            throw BoxContainerExchange.failure("宿主容器在运行期间已变化，已拒绝覆盖。原数据仍保留。")
        }
        try Task.checkCancellation()
        let status = target.withUnsafeFileSystemRepresentation { current in
            restored.withUnsafeFileSystemRepresentation { replacement in
                renamex_np(current, replacement, UInt32(RENAME_SWAP))
            }
        }
        guard status == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func backupContainer(_ containerID: UUID, for id: UUID) throws -> URL {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess()
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        let source = try checkedContainer(containerID, in: guest)
        let export = files.temporaryDirectory.appending(path: "BoxBackup-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: export, withIntermediateDirectories: false)
        let output = export.appending(path: "Box-Backup.zip", directoryHint: .notDirectory)
        do {
            let archive = try Archive(url: output, accessMode: .create)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            var enumerationError: Error?
            guard let enumerator = files.enumerator(at: source, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                enumerationError = error
                return false
            }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let sourcePrefix = source.resolvingSymlinksInPath().path + "/"
            var hashes: [String: String] = [:]
            var remaining = BoxArchiveInspection.maximumExpandedSize - ArchiveLimits().maximumMetadataSize
            for case let url as URL in enumerator {
                try Task.checkCancellation()
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { throw invalidBackup }
                let resolved = url.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(sourcePrefix) else { throw invalidBackup }
                let path = String(resolved.dropFirst(sourcePrefix.count))
                guard BackupManifest.includes(path) else {
                    enumerator.skipDescendants()
                    continue
                }
                if values.isDirectory == true { continue }
                guard values.isRegularFile == true, hashes.count < 49_999,
                      let size = values.fileSize, size >= 0, UInt64(size) <= remaining else { throw invalidBackup }
                remaining -= UInt64(size)
                hashes[path] = try AppFileStore.streamingSHA256(url: url)
                try archive.addEntry(with: "Data/" + path, fileURL: url)
            }
            if let enumerationError { throw enumerationError }
            let manifest = BackupManifest(schemaVersion: 1, guestID: id, bundleIdentifier: guest.bundleIdentifier,
                                          packageHash: guest.package.sha256, files: hashes)
            let encoded = try JSONEncoder().encode(manifest)
            guard UInt64(encoded.count) <= ArchiveLimits().maximumMetadataSize else { throw invalidBackup }
            try archive.addEntry(with: "Manifest.json", type: .file, uncompressedSize: Int64(encoded.count)) { offset, count in
                let start = Int(offset)
                return encoded.subdata(in: start..<(start + count))
            }
            _ = try BoxArchiveInspection.validateLayout(archive, encoding: .utf8)
            return output
        } catch {
            try? files.removeItem(at: export)
            throw error
        }
    }

    func restoreContainer(_ containerID: UUID, for id: UUID, from source: URL) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        let guest = try read(id)
        let target = try checkedContainer(containerID, in: guest)
        let transaction = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: transaction, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: transaction) }
        let localArchive = transaction.appending(path: "Backup.zip", directoryHint: .notDirectory)
        try copyToStaging(source, to: localArchive)
        let archive = try Archive(url: localArchive, accessMode: .read)
        let entries = try BoxArchiveInspection.validateLayout(archive, encoding: .utf8)
        guard let manifestEntry = entries["Manifest.json"],
              manifestEntry.uncompressedSize <= ArchiveLimits().maximumMetadataSize else { throw invalidBackup }
        let data = try BoxArchiveInspection.validatedData(manifestEntry, in: archive)
        guard let manifest = try? JSONDecoder().decode(BackupManifest.self, from: data),
              manifest.schemaVersion == 1, manifest.bundleIdentifier == guest.bundleIdentifier,
              manifest.packageHash == guest.package.sha256, entries.count == manifest.files.count + 1 else {
            throw invalidBackup
        }
        try createContainerDirectory(containerID, in: transaction)
        let restored = containerURL(containerID, in: transaction)
        for (path, hash) in manifest.files {
            try Task.checkCancellation()
            guard BackupManifest.includes(path), let entry = entries["Data/" + path] else { throw invalidBackup }
            let destination = restored.appending(path: path, directoryHint: .notDirectory)
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard files.createFile(atPath: destination.path, contents: nil) else { throw invalidBackup }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try BoxArchiveInspection.validate(entry, in: archive, writingTo: handle)
            guard try AppFileStore.streamingSHA256(url: destination) == hash else { throw invalidBackup }
        }
        try Task.checkCancellation()
        // Both directories are on the same volume. Exchange them atomically so a
        // crash leaves either the complete old container or the complete new one.
        let status = target.withUnsafeFileSystemRepresentation { current in
            restored.withUnsafeFileSystemRepresentation { replacement in
                renamex_np(current, replacement, UInt32(RENAME_SWAP))
            }
        }
        guard status == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private struct BackupManifest: Codable {
        let schemaVersion: Int
        let guestID: UUID
        let bundleIdentifier: String
        let packageHash: String
        let files: [String: String]

        static func includes(_ path: String) -> Bool {
            guard ArchivePathValidator.isSafe(path), !path.contains("//"), !path.hasSuffix("/") else { return false }
            return path == "Documents" || path.hasPrefix("Documents/") || path == "Library"
                || path == "Library/Preferences" || path.hasPrefix("Library/Preferences/")
                || path == "Library/Application Support" || path.hasPrefix("Library/Application Support/")
        }
    }

    private var invalidBackup: ImportFailure {
        failure("备份损坏、包含不安全内容，或与当前 IPA 版本不匹配。", code: "SEAL-BOX-011")
    }

    private func checkedContainer(_ containerID: UUID, in guest: BoxGuest) throws -> URL {
        guard guest.containers.contains(where: { $0.id == containerID }) else { throw CocoaError(.fileNoSuchFile) }
        let container = containerURL(containerID, in: directory(guest.id), storageID: guest.containerStorageID)
        let folder = directory(guest.id).resolvingSymlinksInPath()
        let expected = containerURL(containerID, in: folder, storageID: guest.containerStorageID)
        let values = try container.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true, container.resolvingSymlinksInPath().path == expected.path else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return container
    }

    func removeGuest(_ id: UUID) throws {
        #if BOX_RUNTIME_TEST
        let lease = try sharedAccess(mutating: true)
        defer { withExtendedLifetime(lease) {} }
        #endif
        _ = try read(id)
        let retired = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.moveItem(at: directory(id), to: retired)
        try? files.removeItem(at: retired)
    }

    private var library: URL { root.appending(path: "Library", directoryHint: .isDirectory) }
    private var staging: URL { root.appending(path: "Staging", directoryHint: .isDirectory) }

    private func copyToStaging(_ source: URL, to destination: URL) throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let available, available < Int64(size) {
            throw failure("储存空间不足，无法暂存 IPA。", code: "SEAL-BOX-005")
        }
        try files.copyItem(at: source, to: destination)
    }

    private func open() throws {
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        // All file mutations are synchronous within this actor, so no active transaction is visible here.
        for url in try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            where UUID(uuidString: url.lastPathComponent) != nil {
            try files.removeItem(at: url)
        }
    }

    private func cleanUnreferencedFiles(in folder: URL, record: BoxGuest) throws {
        let retainedPackages = Set([record.package.id, record.previousPackage?.id, record.customIconID].compactMap { $0 })
        for url in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where ["ipa", "icon"].contains(url.pathExtension) {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !retainedPackages.contains(id) else { continue }
            try? files.removeItem(at: url)
        }
        let containers = containerRoot(record.containerStorageID, in: folder)
        let retainedContainers = Set(record.containers.map(\.id))
        for url in try files.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: url.lastPathComponent),
                  !retainedContainers.contains(id) else { continue }
            try? files.removeItem(at: url)
        }
        let retired = folder.appending(path: "ContainerVersions", directoryHint: .isDirectory)
        if files.fileExists(atPath: retired.path) {
            let retained = [record.containerStorageID, record.previousContainers?.storageID].compactMap { $0 }
            for url in try files.contentsOfDirectory(at: retired, includingPropertiesForKeys: nil) {
                guard let id = UUID(uuidString: url.lastPathComponent), !retained.contains(id) else { continue }
                try? files.removeItem(at: url)
            }
        }
        if record.containerStorageID != nil,
           record.previousContainers.map({ $0.storageID != nil }) ?? true {
            try? files.removeItem(at: containerRoot(nil, in: folder))
        }
    }

    private func iconURL(_ packageID: UUID, in folder: URL) -> URL {
        folder.appending(path: packageID.uuidString + ".icon", directoryHint: .notDirectory)
    }

    private func directory(_ id: UUID) -> URL {
        library.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func packageURL(_ id: UUID, in folder: URL) -> URL {
        folder.appending(path: id.uuidString + ".ipa", directoryHint: .notDirectory)
    }

    private func containerRoot(_ storageID: UUID?, in folder: URL) -> URL {
        guard let storageID else { return folder.appending(path: "Containers", directoryHint: .isDirectory) }
        return folder.appending(path: "ContainerVersions", directoryHint: .isDirectory)
            .appending(path: storageID.uuidString, directoryHint: .isDirectory)
    }

    private func containerURL(_ id: UUID, in folder: URL, storageID: UUID? = nil) -> URL {
        containerRoot(storageID, in: folder).appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func createContainerDirectory(_ id: UUID, in folder: URL, storageID: UUID? = nil) throws {
        let container = containerURL(id, in: folder, storageID: storageID)
        for path in ["Documents", "Library/Preferences", "Library/Application Support", "Library/Caches", "tmp"] {
            try files.createDirectory(at: container.appendingPathComponent(path), withIntermediateDirectories: true)
        }
    }

    private func read(_ id: UUID) throws -> BoxGuest {
        let folder = directory(id)
        let recordURL = folder.appending(path: "Record.json")
        #if BOX_RUNTIME_TEST
        if sharedRoot != nil {
            _ = try BoxSandbox.directory(folder)
            _ = try BoxSandbox.regular(recordURL)
        }
        #endif
        let values = try recordURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (1...1_048_576).contains(size) else { throw CocoaError(.fileReadCorruptFile) }
        let record = try JSONDecoder().decode(BoxGuest.self, from: Data(contentsOf: recordURL))
        guard record.schemaVersion == 1, record.id == id,
              record.containers.contains(where: { $0.id == record.selectedContainerID }),
              files.fileExists(atPath: packageURL(record.package.id, in: folder).path) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        #if BOX_RUNTIME_TEST
        if sharedRoot != nil {
            _ = try BoxSandbox.regular(packageURL(record.package.id, in: folder))
            if let previous = record.previousPackage {
                _ = try BoxSandbox.regular(packageURL(previous.id, in: folder))
            }
            _ = try BoxSandbox.directory(containerRoot(record.containerStorageID, in: folder))
            if let snapshot = record.previousContainers {
                _ = try BoxSandbox.directory(containerRoot(snapshot.storageID, in: folder))
            }
            let versions = folder.appending(path: "ContainerVersions", directoryHint: .isDirectory)
            if files.fileExists(atPath: versions.path) { _ = try BoxSandbox.directory(versions) }
        }
        #endif
        return record
    }

    private func save(_ guest: BoxGuest, in folder: URL) throws {
        try JSONEncoder().encode(guest).write(to: folder.appending(path: "Record.json"), options: .atomic)
    }

    private func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else {
            throw failure("请输入 1 到 80 个字符的名称。", code: "SEAL-BOX-010")
        }
        return trimmed
    }

    private func failure(_ reason: String, code: String) -> ImportFailure {
        ImportFailure(title: "Box 操作未完成", reason: reason, recovery: "知道了", code: code)
    }
}
