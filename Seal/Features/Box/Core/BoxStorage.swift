import Foundation

/// Box storage root. Guests live in the App Group container
/// (`group.com.mjorb.seal.widgets`, entitled on both Seal and the
/// BoxLiveProcess extension), mirroring LiveContainer's shared-app
/// layout. The extension sandbox refuses to mmap/execute guest code
/// from the host app's private `Library/Application Support` even
/// with a security-scoped bookmark (access granted, mmap still
/// blocked — 1.1.9 black screen), so host-private storage can never
/// work for multitask guests. Falls back to the legacy host-private
/// root only when no group container is available (e.g. a signing
/// profile without the group), keeping classic mode functional.
///
/// ObjC mirror: `BoxStorageRootPath()` in Runtime/LCSharedUtils.m.
/// Keep the two resolutions identical.
enum BoxStorage {
    static let appGroupID = "group.com.mjorb.seal.widgets"

    /// `<group container>/Seal/BoxV2`, or the legacy root as fallback.
    static var rootURL: URL {
        if let group = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return group.appendingPathComponent("Seal/BoxV2", isDirectory: true)
        }
        return legacyRootURL
    }

    /// Pre-1.1.11 host-private root: `~/Library/Application Support/Seal/BoxV2`.
    static var legacyRootURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/Seal/BoxV2",
                                    isDirectory: true)
    }

    static var isUsingAppGroup: Bool {
        rootURL.path != legacyRootURL.path
    }

    private static let migrationLock = NSLock()
    // Guarded by migrationLock on every access.
    nonisolated(unsafe) private static var migrationAttempted = false

    /// Move pre-1.1.11 Box data from the host-private root into the
    /// App Group root. Per-entry moves: an app directory already in
    /// the group root wins (never overwritten), a failed move leaves
    /// the legacy entry in place and is retried on the next launch,
    /// and the legacy tree is never deleted wholesale. Idempotent;
    /// runs at most once per process.
    static func migrateLegacyDataIfNeeded() {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !migrationAttempted else { return }
        migrationAttempted = true
        guard isUsingAppGroup else { return }
        let fm = FileManager.default
        let legacy = legacyRootURL
        let root = rootURL
        guard fm.fileExists(atPath: legacy.path) else { return }
        try? fm.createDirectory(at: root.appendingPathComponent("Library"),
                                withIntermediateDirectories: true)

        var moved = 0
        var failed = 0
        // Library/<appUUID> entries (guest bundle + containers + record).
        let legacyLibrary = legacy.appendingPathComponent("Library")
        let rootLibrary = root.appendingPathComponent("Library")
        if let entries = try? fm.contentsOfDirectory(atPath: legacyLibrary.path) {
            for entry in entries {
                let source = legacyLibrary.appendingPathComponent(entry)
                let destination = rootLibrary.appendingPathComponent(entry)
                guard !fm.fileExists(atPath: destination.path) else { continue }
                do {
                    try fm.moveItem(at: source, to: destination)
                    moved += 1
                } catch {
                    failed += 1
                    BoxLog.write("box storage migration failed entry=\(entry): "
                        + error.localizedDescription)
                }
            }
        }
        // Root-level files: box.log history and the symbol offset cache.
        for name in ["box.log", "symbolOffsetCache.plist"] {
            let source = legacy.appendingPathComponent(name)
            let destination = root.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path),
                  !fm.fileExists(atPath: destination.path) else { continue }
            if (try? fm.moveItem(at: source, to: destination)) != nil {
                moved += 1
            }
        }
        if moved > 0 || failed > 0 {
            BoxLog.write("box storage migrated to app group moved=\(moved) failed=\(failed)")
        }
    }
}
