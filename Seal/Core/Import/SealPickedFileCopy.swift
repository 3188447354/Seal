import Foundation
import Darwin

/// Owns the temporary copy returned by the system document picker until the
/// importer has staged it in its own transaction.
enum SealPickedFileCopy {
    private static let prefix = "SealPicker-"

    static func stage(_ sources: [URL]) throws -> [URL] {
        try stage(sources, move: true)
    }

    static func stageCopies(_ sources: [URL]) throws -> [URL] {
        try stage(sources, move: false)
    }

    static func stageSharedArchive(_ url: URL) throws -> URL {
        guard let copy = try stage([url], move: false, requireArchive: true).first else {
            throw CocoaError(.fileReadUnknown)
        }
        return copy
    }

    /// A sender may unlink its temporary file as soon as the Open In callback
    /// returns. Only try an APFS clone here. Provider downloads and byte copies
    /// must stay off the main actor and use the coordinated path below.
    static func cloneTemporaryArchive(_ source: URL) -> URL? {
        guard source.isFileURL, ["ipa", "zip"].contains(source.pathExtension.lowercased()),
              source.pathComponents.contains("tmp") || source.path.hasPrefix(FileManager.default.temporaryDirectory.path)
                || source.deletingLastPathComponent().lastPathComponent.hasSuffix("-Inbox") else { return nil }
        var attributes = stat()
        guard lstat(source.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_size > 0 else { return nil }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: prefix + UUID().uuidString, directoryHint: .isDirectory)
        do { try files.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch { return nil }
        let copy = directory.appending(path: source.lastPathComponent, directoryHint: .notDirectory)
        var result = stat()
        guard clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0,
              lstat(copy.path, &result) == 0, result.st_mode & S_IFMT == S_IFREG,
              result.st_size == attributes.st_size else {
            try? files.removeItem(at: directory)
            return nil
        }
        return copy
    }

    private static func stage(_ sources: [URL], move: Bool, requireArchive: Bool = false) throws -> [URL] {
        let files = FileManager.default
        var directories: [URL] = []
        do {
            return try sources.map { source in
                try Task.checkCancellation()
                let directory = files.temporaryDirectory.appending(
                    path: prefix + UUID().uuidString, directoryHint: .isDirectory
                )
                try files.createDirectory(at: directory, withIntermediateDirectories: false)
                directories.append(directory)
                let destination = directory.appending(path: source.lastPathComponent)
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                if move {
                    try files.moveItem(at: source, to: destination)
                } else {
                    // File providers may need to materialize a cloud file/package.
                    // Read the coordinated URL while its security scope is active.
                    var coordinationError: NSError?
                    var copyResult: Result<Void, Error>?
                    NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                        copyResult = Result {
                            if !requireArchive {
                                try files.copyItem(at: readable, to: destination)
                                return
                            }
                            let before = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                            guard before.isRegularFile == true, before.isSymbolicLink != true,
                                  let size = before.fileSize, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
                            try files.copyItem(at: readable, to: destination)
                            guard try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
                                  try URL(fileURLWithPath: readable.path).resourceValues(forKeys: [.fileSizeKey]).fileSize == size
                            else { throw CocoaError(.fileReadCorruptFile) }
                        }
                    }
                    if let coordinationError { throw coordinationError }
                    guard let copyResult else { throw CocoaError(.fileReadUnknown) }
                    try copyResult.get()
                }
                try Task.checkCancellation()
                return destination
            }
        } catch {
            for directory in directories { try? files.removeItem(at: directory) }
            throw error
        }
    }

    static func owns(_ url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        let name = directory.lastPathComponent
        guard url.isFileURL, name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              directory.deletingLastPathComponent().resolvingSymlinksInPath()
                == FileManager.default.temporaryDirectory.resolvingSymlinksInPath(),
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
        return true
    }

    static func discard(at url: URL) {
        guard owns(url) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
