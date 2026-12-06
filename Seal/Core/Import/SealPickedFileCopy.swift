import Foundation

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

    private static func stage(_ sources: [URL], move: Bool) throws -> [URL] {
        let files = FileManager.default
        var directories: [URL] = []
        do {
            return try sources.map { source in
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
                    try files.copyItem(at: source, to: destination)
                }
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
