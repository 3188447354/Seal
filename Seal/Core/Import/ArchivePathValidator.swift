import Foundation

enum ArchivePathValidator {
    /// Normalize a ZIP entry path for extraction and lookup.
    ///
    /// Some packers emit dot components (`Payload/.`, `./Payload/`,
    /// `Payload/Demo.app/./Info.plist`), doubled separators
    /// (`Payload//Demo.app/`) and trailing-slash directory entries.
    /// Those are lexically harmless: dropping empty and `.` components
    /// yields the real relative path. Returns `""` for an entry that
    /// names the archive root itself (`.` / `./`), which callers skip.
    /// Returns `nil` for anything that can escape the destination:
    /// absolute paths, `..` components, backslashes, control
    /// characters and drive prefixes.
    static func normalizedArchivePath(_ path: String) -> String? {
        guard path.isEmpty == false,
              path.hasPrefix("/") == false,
              path.contains("\\") == false,
              path.unicodeScalars.allSatisfy({ $0.value >= 32 }) else {
            return nil
        }

        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.contains("..") == false else {
            return nil
        }

        let normalized = components.filter { $0 != "." }
        if let first = normalized.first,
           first.count >= 2,
           first[first.index(after: first.startIndex)] == ":" {
            return nil
        }

        return normalized.joined(separator: "/")
    }

    /// A usable relative path: normalizable and naming something
    /// below the root (`.` alone is not a file or directory name).
    static func isSafe(_ path: String) -> Bool {
        guard let normalized = normalizedArchivePath(path) else {
            return false
        }
        return normalized.isEmpty == false
    }
}
