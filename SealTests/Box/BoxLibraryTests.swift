import Foundation
import Testing
import ZIPFoundation
@testable import Seal

struct BoxLibraryTests {
    private let fixtureOS = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)
    @Test
    func updateAndRollbackKeepSelectedContainer() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: storeURL, supportedOS: fixtureOS)
        let first = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        try await box.addContainer(for: first.id, name: "工作", cloning: first.selectedContainerID)
        let withClone = try #require(try await box.guests().first)
        let clone = try #require(withClone.containers.first { $0.name == "工作" })
        let dataFile = storeURL.appending(path: "Library/\(first.id)/Containers/\(clone.id)/Documents/probe")
        try Data("独立数据".utf8).write(to: dataFile)
        try await box.selectContainer(clone.id, for: first.id)
        let update = try await box.importIPA(makeIPA(in: root, version: "2.0"), replacing: first.id)
        #expect(update.package.version == "2.0")
        #expect(update.selectedContainerID == clone.id)
        let updatedData = storeURL.appending(path: "Library/\(first.id)/ContainerVersions/\(update.package.id)/\(clone.id)/Documents/probe")
        #expect(try Data(contentsOf: updatedData) == Data("独立数据".utf8))
        try Data("新版数据".utf8).write(to: updatedData)
        try await box.renameContainer(clone.id, for: first.id, name: "新版工作")
        await #expect(throws: ImportFailure.self) { try await box.removeContainer(clone.id, for: first.id) }
        try await box.rollbackPackage(for: first.id)
        let reopened = BoxLibrary(root: storeURL, supportedOS: fixtureOS)
        let restored = try #require(try await reopened.guests().first)
        #expect(restored.package.sha256 == first.package.sha256)
        #expect(restored.selectedContainerID == clone.id)
        #expect(restored.containers.first(where: { $0.id == clone.id })?.name == "工作")
        #expect(try Data(contentsOf: dataFile) == Data("独立数据".utf8))
        try await reopened.rollbackPackage(for: first.id)
        let switchedBack = try #require(try await reopened.guests().first)
        #expect(switchedBack.package.id == update.package.id)
        #expect(switchedBack.containers.first(where: { $0.id == clone.id })?.name == "新版工作")
        #expect(try Data(contentsOf: updatedData) == Data("新版数据".utf8))
    }

    @Test
    func missingSnapshotDirectoryLeavesCurrentVersionActive() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: store, supportedOS: fixtureOS)
        let first = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let update = try await box.importIPA(makeIPA(in: root, version: "2.0"), replacing: first.id)
        let oldContainer = store.appending(path: "Library/\(first.id)/Containers/\(first.selectedContainerID)")
        try FileManager.default.removeItem(at: oldContainer)
        await #expect(throws: CocoaError.self) { try await box.rollbackPackage(for: first.id) }
        let current = try #require(try await box.guests().first)
        #expect(current.package.id == update.package.id)
        #expect(current.selectedContainerID == update.selectedContainerID)
    }

    @Test
    func legacyRecordCanSwitchPackagesWithoutDiscardingData() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: store, supportedOS: fixtureOS)
        let first = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let update = try await box.importIPA(makeIPA(in: root, version: "2.0"), replacing: first.id)
        let folder = store.appending(path: "Library/\(first.id)")
        let recordURL = folder.appending(path: "Record.json")
        var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
        record.removeValue(forKey: "containerStorageID")
        record.removeValue(forKey: "previousContainers")
        try JSONSerialization.data(withJSONObject: record).write(to: recordURL)
        let file = folder.appending(path: "Containers/\(first.selectedContainerID)/Documents/legacy")
        try Data([42]).write(to: file)
        try await box.rollbackPackage(for: first.id)
        #expect(try await box.guests().first?.package.id == first.package.id)
        try await box.rollbackPackage(for: first.id)
        #expect(try await box.guests().first?.package.id == update.package.id)
        #expect(try Data(contentsOf: file) == Data([42]))
    }

    @Test
    func invalidUpdateLeavesOriginalPackageIntact() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = BoxLibrary(root: root.appending(path: "Box", directoryHint: .isDirectory), supportedOS: fixtureOS)
        let good = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        for path in ["Payload/Demo.app/../outside", "Payload/demo.app/Other", "Payload/Demo.app/Info.plist"] {
            let invalid = try makeIPA(in: root, version: "2.0", invalidEntry: path)
            await #expect(throws: ImportFailure.self) { try await box.importIPA(invalid, replacing: good.id) }
        }
        let encrypted = try makeIPA(in: root, version: "2.0", encrypted: true)
        await #expect(throws: ImportFailure.self) { try await box.importIPA(encrypted, replacing: good.id) }
        let listed = try #require(try await box.guests().first)
        #expect(listed.package.sha256 == good.package.sha256)
        #expect(listed.previousPackage == nil)
        let original = try await box.originalIPA(for: good.id)
        #expect(try AppFileStore.streamingSHA256(url: original) == good.package.sha256)
    }

    @Test
    func verifiedBackupRestoresDataAndOmitsCaches() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: storeURL, supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let path = storeURL.appending(path: "Library/\(guest.id)/Containers/\(guest.selectedContainerID)")
        let document = path.appending(path: "Documents/probe")
        let cache = path.appending(path: "Library/Caches/probe")
        try Data("original".utf8).write(to: document)
        try Data("cache".utf8).write(to: cache)
        let backup = try await box.backupContainer(guest.selectedContainerID, for: guest.id)
        defer { try? FileManager.default.removeItem(at: backup.deletingLastPathComponent()) }
        try Data("changed".utf8).write(to: document)
        try await box.restoreContainer(guest.selectedContainerID, for: guest.id, from: backup)
        #expect(try Data(contentsOf: document) == Data("original".utf8))
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test
    func cacheCleanupLeavesDocumentsAndRejectsEscapingPaths() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: storeURL, supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let id = guest.selectedContainerID
        let container = storeURL.appending(path: "Library/\(guest.id)/Containers/\(id)")
        let document = container.appending(path: "Documents/keep")
        let cache = container.appending(path: "Library/Caches")
        try Data([1, 2]).write(to: document)
        try Data([3]).write(to: cache.appending(path: "discard"))
        try Data([4]).write(to: container.appending(path: "tmp/discard"))
        #expect(try await box.containerSizes(for: guest.id)[id] == 4)
        try await box.clearContainerCaches(id, for: guest.id)
        #expect(try await box.containerSizes(for: guest.id)[id] == 2)
        try FileManager.default.removeItem(at: cache)
        let documents = document.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: documents)
        await #expect(throws: CocoaError.self) { try await box.clearContainerCaches(id, for: guest.id) }
        #expect(try Data(contentsOf: document) == Data([1, 2]))
    }

    @Test
    func exportedIPAStaysAvailableWhenGuestIsRemoved() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = BoxLibrary(root: root.appending(path: "Box", directoryHint: .isDirectory), supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let export = try await box.exportIPA(for: guest.id)
        defer { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
        try await box.removeGuest(guest.id)
        #expect(try AppFileStore.streamingSHA256(url: export) == guest.package.sha256)
    }

    @Test
    func customIconPersistsAndCanBeRestoredWithoutEditingIPA() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: store, supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let image = root.appending(path: "Pixel.png")
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jftQAAAAASUVORK5CYII="))
        try png.write(to: image)
        try await box.setGuestIcon(guest.id, from: image)
        let reopened = BoxLibrary(root: store, supportedOS: fixtureOS)
        let record = try #require(try await reopened.guests().first)
        let iconID = try #require(record.customIconID)
        #expect(await reopened.icon(for: guest.id, packageID: record.package.id, customIconID: iconID) != nil)
        try await reopened.setGuestIcon(guest.id, from: nil)
        #expect(try await reopened.guests().first?.customIconID == nil)
        let original = try await reopened.originalIPA(for: guest.id)
        #expect(try AppFileStore.streamingSHA256(url: original) == guest.package.sha256)
    }

    @Test
    func runtimePreparationChecksIntegrityAndLeavesNoStagingArtifact() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "Box", directoryHint: .isDirectory)
        let box = BoxLibrary(root: store, supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let executable = try await box.validateRuntimePreparation(for: guest.id)
        #expect(executable.executable.architectures == ["arm64"])
        #expect(executable.embeddedLibraries.isEmpty)
        let staging = store.appending(path: "Staging", directoryHint: .isDirectory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        let original = try await box.originalIPA(for: guest.id)
        let handle = try FileHandle(forWritingTo: original)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        await #expect(throws: ImportFailure.self) { try await box.validateRuntimePreparation(for: guest.id) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test
    func changingExportDoesNotChangeOriginalIPA() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = BoxLibrary(root: root.appending(path: "Box", directoryHint: .isDirectory), supportedOS: fixtureOS)
        let guest = try await box.importIPA(makeIPA(in: root, version: "1.0"))
        let export = try await box.exportIPA(for: guest.id)
        defer { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
        let handle = try FileHandle(forWritingTo: export)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        let original = try await box.originalIPA(for: guest.id)
        #expect(try AppFileStore.streamingSHA256(url: original) == guest.package.sha256)
        #expect(try AppFileStore.streamingSHA256(url: export) != guest.package.sha256)
    }

    private func temporaryRoot() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: "BoxTests-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makeIPA(in root: URL, version: String, invalidEntry: String? = nil, encrypted: Bool = false) throws -> URL {
        let url = root.appending(path: "\(UUID()).ipa")
        let zip = try Archive(url: url, accessMode: .create)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "org.example.boxfixture",
            "CFBundleName": "Demo", "CFBundleExecutable": "Demo",
            "CFBundleShortVersionString": version, "CFBundleVersion": "1",
            "MinimumOSVersion": "17.4"
        ], format: .xml, options: 0)
        // Structural Mach-O fixture. Runtime UI requires a separately built Guest.
        var words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, 2, encrypted ? 2 : 1,
                               encrypted ? 48 : 24, 0, 0, 0x32, 24, 2, 0x00110400, 0, 0]
        if encrypted { words += [0x2c, 24, 0, 4, 1, 0] }
        let executable = words.reduce(into: Data()) { bytes, word in
            withUnsafeBytes(of: word.littleEndian) { bytes.append(contentsOf: $0) }
        }
        let prefix = "Payload/Demo.app/"
        var entries = [(prefix + "Info.plist", info), (prefix + "Demo", executable)]
        if let invalidEntry { entries.append((invalidEntry, Data("invalid".utf8))) }
        for (path, data) in entries {
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return url
    }
}


#if os(iOS)
struct BoxLiveProcessRequestTests {
    @Test
    func abandoningPendingMainIsScopedAndCannotCancelConsumedRequest() throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = try BoxRuntimeLease(root: root)
        defer { withExtendedLifetime(lease) {} }
        let first = UUID()
        let other = UUID()
        let hash = String(repeating: "a", count: 64)
        let launch = BoxLaunchDescriptor(guestID: UUID(), containerID: UUID(),
                                         bundleIdentifier: "org.seal.fixture", sha256: hash)
        let request = BoxLiveProcess.Request(id: first, createdAt: Date(), launch: launch,
                                            packageID: UUID(), storageID: nil,
                                            signedSHA256: hash, preparedMain: true)
        let artifact = BoxLiveProcess.signedArtifact(first, root: root)
        let otherArtifact = BoxLiveProcess.signedArtifact(other, root: root)
        try Data([1]).write(to: artifact)
        try Data([2]).write(to: otherArtifact)
        try BoxLiveProcess.publish(request, root: root)
        #expect(try !BoxLiveProcess.abandonPendingMain(root: root, id: other))
        #expect(FileManager.default.fileExists(atPath: artifact.path))
        #expect(try BoxLiveProcess.abandonPendingMain(root: root, id: first))
        #expect(BoxLiveProcess.status(root: root, id: first)?.stage == .failed)
        #expect(!FileManager.default.fileExists(atPath: artifact.path))
        #expect(FileManager.default.fileExists(atPath: otherArtifact.path))
        #expect(throws: (any Error).self) {
            try BoxLiveProcess.consume(root: root, preparedMain: true, expectedID: first)
        }
        try Data([1]).write(to: artifact)
        try BoxLiveProcess.publish(request, root: root)
        _ = try BoxLiveProcess.consume(root: root, preparedMain: true, expectedID: first)
        #expect(try !BoxLiveProcess.abandonPendingMain(root: root, id: first))
        #expect(FileManager.default.fileExists(atPath: artifact.path))
        #expect(BoxLiveProcess.status(root: root, id: first)?.stage == .preparing)
    }
}
#endif
