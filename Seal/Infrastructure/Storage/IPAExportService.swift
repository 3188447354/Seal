import CryptoKit
import Foundation

/// 准备 IPA 或插件分享所需的文件。调用方决定何时呈现分享面板。
enum IPAExportService {
    struct Request: Sendable {
        let app: AppRecord
        let originalURL: URL

        // Use the committed certificate ID, never an unsaved draft or an Apple ID team suffix.
        var exportBundleIdentifier: String? {
            guard !app.isSeal else { return nil }
            guard app.belongsInInstalledList && app.usesImportedSigningCertificate else {
                return app.preferredBundleIdentifier
            }
            guard let installed = app.mappedBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !installed.isEmpty, installed != app.originalBundleIdentifier else { return nil }
            return installed
        }

        init?(app: AppRecord) {
            guard !app.needsIPAImport, !app.ipaRelativePath.isEmpty else { return nil }
            let documents = URL.documentsDirectory
            let url = documents.appending(path: app.ipaRelativePath).standardizedFileURL
            guard url.path.hasPrefix(documents.appending(path: "Apps").path + "/"),
                  url.lastPathComponent == "Original.ipa" else { return nil }
            self.app = app
            self.originalURL = url
        }
    }

    static func prepareIPA(_ request: Request) async throws -> URL {
        let extractionProgress = Progress(totalUnitCount: 0)
        let task = Task.detached(priority: .userInitiated) {
            try Self.prepareFile(for: request, extractionProgress: extractionProgress)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            extractionProgress.cancel()
            task.cancel()
        }
    }

    static func preparePlugins(
        relativePath: String,
        paths: [String],
        additions: [IPAPluginPlan.Addition],
        staged: [UUID: URL],
        fileStore: AppFileStore
    ) async throws -> IPAPluginEdit.Export {
        let ipa = try await fileStore.fileURL(relativePath: relativePath)
        let worker = Task.detached(priority: .userInitiated) {
            let directory = try IPAPluginPlan.directory(for: ipa)
            let files = additions.map { addition in
                staged[addition.id] ?? directory.appendingPathComponent(addition.id.uuidString)
                    .appendingPathComponent(addition.name)
            }
            return try IPAPluginEdit.exportSelection(paths: paths, files: files, from: ipa)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func discardPreparedIPAs(_ urls: [URL]) {
        let fileManager = FileManager.default
        let exportsRoot = exportsDirectory(using: fileManager).standardizedFileURL
        for url in urls {
            let file = url.standardizedFileURL
            guard file.path.hasPrefix(exportsRoot.path + "/"),
                  file.pathExtension.lowercased() == "ipa" else { continue }
            try? fileManager.removeItem(at: file.deletingLastPathComponent())
        }
    }

    private static func exportsDirectory(using fileManager: FileManager) -> URL {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Seal/Exports", directoryHint: .isDirectory)
    }

    private static func prepareFile(for item: Request, extractionProgress: Progress) throws -> URL {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appsRoot = documents.appendingPathComponent("Apps").resolvingSymlinksInPath().standardizedFileURL
        let source = item.originalURL.resolvingSymlinksInPath().standardizedFileURL
        guard source.path.hasPrefix(appsRoot.path + "/"), source.lastPathComponent == "Original.ipa",
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw CocoaError(.fileReadNoPermission)
        }

        // The common case has no edited metadata or plugin draft. Avoid unpacking and
        // recompressing the entire IPA just to share an identical copy.
        let exportBundleIdentifier = item.exportBundleIdentifier
        let pluginPlan = try IPAPluginPlan.read(for: source)
        let needsEditedExport = item.app.preferredDisplayName != nil
            || exportBundleIdentifier != nil
            || item.app.preferredIconRelativePath != nil
            || !pluginPlan.isEmpty
        let root = exportsDirectory(using: fileManager)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\?%*|\"<>"))
        let name = item.app.displayName.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let output = root.appendingPathComponent((name.isEmpty ? "应用" : String(name.prefix(50))) + ".ipa")
        do {
            if !needsEditedExport {
                do { try fileManager.linkItem(at: source, to: output) }
                catch { try fileManager.copyItem(at: source, to: output) }
                return output
            }
            let icon: Data?
            if let path = item.app.preferredIconRelativePath {
                let url = documents.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
                guard url.path.hasPrefix(appsRoot.path + "/") else { throw CocoaError(.fileReadNoPermission) }
                icon = try Data(contentsOf: url)
            } else { icon = nil }
            let cacheRoot = exportsDirectory(using: fileManager).deletingLastPathComponent()
                .appendingPathComponent("EditedShareCache", isDirectory: true)
            let key = try editedCacheKey(source: source, app: item.app, identifier: exportBundleIdentifier,
                                         icon: icon, plan: pluginPlan)
            let cached = cacheRoot.appendingPathComponent(key + ".ipa")
            if ((try? cached.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0,
               (try? fileManager.linkItem(at: cached, to: output)) != nil {
                return output
            }
            try SigningWorkspace().exportEditedIPA(
                ipaURL: source,
                workspaceRoot: root.appendingPathComponent("Workspace", isDirectory: true),
                outputURL: output,
                displayName: item.app.preferredDisplayName,
                bundleIdentifier: exportBundleIdentifier,
                iconData: icon,
                extractionProgress: extractionProgress,
                savedPluginPlan: pluginPlan
            )
            try Task.checkCancellation()
            retainEditedExport(output, as: cached, in: cacheRoot)
            return output
        } catch {
            try? fileManager.removeItem(at: root)
            throw error
        }
    }

    private static func editedCacheKey(
        source: URL, app: AppRecord, identifier: String?, icon: Data?, plan: IPAPluginPlan
    ) throws -> String {
        let pluginDirectory = try IPAPluginPlan.directory(for: source)
        let pluginInputs = try plan.additions.flatMap { addition in
            guard ArchivePathValidator.isSafe(addition.name), !addition.name.contains("/") else {
                throw IPAPluginEdit.failure("插件文件名无效。")
            }
            let file = pluginDirectory.appendingPathComponent(addition.id.uuidString).appendingPathComponent(addition.name)
            return [addition.id.uuidString, addition.name, try AppFileStore.streamingSHA256(url: file)]
        }
        let fields: [[String]] = [
            ["v2", pluginDirectory.path],
            [app.preferredDisplayName ?? "", identifier ?? ""],
            icon.map { [SHA256.hash(data: $0).description] } ?? [],
            plan.removals.sorted(),
            pluginInputs
        ]
        let data = try JSONEncoder().encode(fields)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func retainEditedExport(_ output: URL, as cached: URL, in cacheRoot: URL) {
        let files = FileManager.default
        do {
            try files.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
            for item in try files.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
                where item != cached && item.pathExtension == "ipa" {
                try? files.removeItem(at: item)
            }
            let attributes = try files.attributesOfFileSystem(forPath: cacheRoot.path)
            guard ((attributes[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0) > 1_073_741_824 else { return }
            try files.linkItem(at: output, to: cached)
        } catch {
            // Sharing already owns the completed IPA. Caching is optional.
        }
    }
}
