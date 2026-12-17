import Foundation

/// Box storage root. Guests live in the App Group container entitled on
/// both Seal and the BoxLiveProcess extension, mirroring LiveContainer's
/// shared-app layout. The extension sandbox refuses to mmap/execute guest
/// code from the host app's private `Library/Application Support` even
/// with a security-scoped bookmark (access granted, mmap still blocked),
/// so host-private storage can never work for multitask guests. Falls
/// back to the legacy host-private root only when no group container is
/// available (e.g. a signing profile without the group), keeping classic
/// mode functional.
///
/// The registered group name is NOT always the declared base name:
/// free-account signing cannot register `group.com.mjorb.seal.widgets`
/// as-is, so Seal's signer maps it to `group.com.mjorb.seal.widgets.
/// <TeamID>` (AppGroupIdentifierPolicy.mappedIdentifiers) and the signed
/// entitlements of host and extension carry only the suffixed name
/// (device log 2026-12-17: group.com.mjorb.seal.widgets.TEAM000001,
/// bundle ID likewise com.mjorb.seal.TEAM000001). Looking up the base
/// name therefore returned nil, storage silently fell back to the
/// host-private root, the 1.1.11 migration never ran on device, and
/// every multitask guest died on the sandbox mmap block before falling
/// back to a classic relaunch (home screen, then manual Seal entry
/// landed in the guest). Resolution must probe the actual names, in
/// the same order as the ObjC mirror `BoxStorageRootPath()` in
/// Runtime/LCSharedUtils.m — keep the two identical:
///
/// 1. Own signed entitlements (`BoxEntitledAppGroups`), filtered to
///    the widget-group shape — the exact registered names.
/// 2. `ALTAppGroups` from the own bundle's Info.plist. Signing rewrites
///    this key to the profile's actual groups (free-account path) /
///    the shared group (certificate path).
/// 3. Base name + "." + team suffix derived from the own bundle ID
///    (`com.mjorb.seal.<TeamID>` after free-account resigning; the
///    extension's `...<TeamID>.BoxLiveProcess` likewise).
/// 4. The declared base name (certificate/enterprise signing where the
///    base group itself is registered).
///
/// When none resolves, multitask does not silently degrade: the launch
/// preflight stages the guest into the extension's own container via
/// the hotd0g escape (`prepareEscapeStaging`), and only a classified
/// escape failure falls back to classic mode, with the reason logged
/// and shown in the Box UI.
///
/// `containerURL(forSecurityApplicationGroupIdentifier:)` returns nil
/// for a group the process is not entitled to (device-proven by the
/// base-name miss above), so probing candidates in order is safe: the
/// first non-nil container is one this process may actually use.
enum BoxStorage {
    static let appGroupID = "group.com.mjorb.seal.widgets"

    private struct Resolution {
        let rootURL: URL
        /// Winning group name, or nil when the legacy fallback was taken.
        let groupID: String?
        /// Candidate names probed, in order (for the resolution log).
        let candidates: [String]
    }

    private static let resolution: Resolution = resolve()

    /// `<group container>/Seal/BoxV2`, or the legacy root as fallback.
    static var rootURL: URL { resolution.rootURL }

    /// Pre-1.1.11 host-private root: `~/Library/Application Support/Seal/BoxV2`.
    static var legacyRootURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/Seal/BoxV2",
                                    isDirectory: true)
    }

    static var isUsingAppGroup: Bool {
        resolution.groupID != nil
    }

    /// Winning group name, nil on the legacy fallback. The multitask
    /// preflight compares it against the extension's declared groups:
    /// a group only the host is entitled to cannot host guest code.
    static var groupID: String? { resolution.groupID }

    private static func isWidgetGroup(_ value: String) -> Bool {
        if value == appGroupID { return true }
        // Registered forms are base or base.<single label> (team ID);
        // multi-label/wildcard suffixes are not containers this
        // install can own (mirrors BoxIsWidgetGroup in LCSharedUtils).
        guard value.hasPrefix(appGroupID + ".") else { return false }
        let suffix = value.dropFirst(appGroupID.count + 1)
        return !suffix.isEmpty && !suffix.contains(".") && !suffix.contains("*")
    }

    /// Whether the embedded BoxLiveProcess extension declares the
    /// host's resolved group in its signing-rewritten ALTAppGroups.
    /// `.unknown` when the appex or its ALTAppGroups is absent (older
    /// packages): the ready gate still protects that launch.
    enum ExtensionGroupMatch { case matches, mismatches, unknown }
    private static let cachedExtensionGroupMatch: ExtensionGroupMatch =
        computeExtensionGroupMatch()
    static func extensionGroupMatch() -> ExtensionGroupMatch {
        cachedExtensionGroupMatch
    }
    private static func computeExtensionGroupMatch() -> ExtensionGroupMatch {
        guard let groupID else { return .mismatches }
        let appex = Bundle.main.bundleURL
            .appendingPathComponent("PlugIns/BoxLiveProcess.appex")
        guard let info = NSDictionary(
            contentsOf: appex.appendingPathComponent("Info.plist")),
            let declared = info["ALTAppGroups"] as? [String] else {
            return .unknown
        }
        let widgetGroups = declared.filter(isWidgetGroup)
        if widgetGroups.isEmpty { return .unknown }
        return widgetGroups.contains(groupID) ? .matches : .mismatches
    }

    /// Escape staging for installs with no group usable by both host
    /// and extension: stage the guest bundle into the extension's own
    /// container via hotd0g (BoxPrepareEscapeStaging). Returns the
    /// staging root to launch from, or the classified failure reason.
    /// Blocking (may copy the guest bundle); call off the main actor.
    static func prepareEscapeStaging(appID: UUID, containerID: UUID)
        -> (root: URL?, failure: String?) {
        var failure: NSString?
        let root = BoxPrepareEscapeStaging(
            appID.uuidString, containerID.uuidString, rootURL.path, &failure)
        return (root.map { URL(fileURLWithPath: $0, isDirectory: true) },
                failure as String?)
    }

    /// Pre-spawn identity recheck: the app/container folders about to
    /// be handed to the extension must be exactly the ones requested
    /// (normalized folder names match the UUIDs, exactly one guest
    /// bundle, container present), and in escape mode the staged copy
    /// must correspond to the source (same bundle name, Containers
    /// and box.log symlinks pointing back at the source root). Any
    /// mismatch fails the launch before spawn instead of running the
    /// wrong guest/container. Returns the failure reason, nil if OK.
    static func verifyLaunchIdentity(appID: UUID, containerID: UUID,
                                     launchRoot: URL) -> String? {
        let fm = FileManager.default
        func canonical(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        let sourceApp = rootURL.appendingPathComponent(
            "Library/\(appID.uuidString)", isDirectory: true)
        guard sourceApp.lastPathComponent.caseInsensitiveCompare(
                appID.uuidString) == .orderedSame,
              fm.fileExists(atPath: sourceApp.path) else {
            return "app folder missing or mismatched"
        }
        let sourceContainer = sourceApp.appendingPathComponent(
            "Containers/\(containerID.uuidString)", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceContainer.path, isDirectory: &isDir),
              isDir.boolValue else {
            return "container folder missing or mismatched"
        }
        func guestBundleName(in appDir: URL) -> String? {
            let guest = appDir.appendingPathComponent("Guest", isDirectory: true)
            let apps = (try? fm.contentsOfDirectory(atPath: guest.path))?
                .filter { $0.hasSuffix(".app") } ?? []
            return apps.count == 1 ? apps.first : nil
        }
        guard let sourceBundle = guestBundleName(in: sourceApp) else {
            return "guest bundle missing or ambiguous"
        }
        if canonical(launchRoot) != canonical(rootURL) {
            // Escape staging root: staged identity must correspond.
            let stagedApp = launchRoot.appendingPathComponent(
                "Library/\(appID.uuidString)", isDirectory: true)
            guard guestBundleName(in: stagedApp) == sourceBundle else {
                return "staged guest bundle does not match source"
            }
            let stagedContainers = stagedApp.appendingPathComponent("Containers")
            guard canonical(stagedContainers)
                    == canonical(sourceApp.appendingPathComponent("Containers"))
            else {
                return "staged Containers link does not point at source"
            }
            let stagedLog = launchRoot.appendingPathComponent("box.log")
            guard canonical(stagedLog)
                    == canonical(rootURL.appendingPathComponent("box.log"))
            else {
                return "staged box.log link does not point at source"
            }
        }
        return nil
    }

    private static func candidateGroupIDs() -> [String] {
        var candidates: [String] = []
        func append(_ value: String?) {
            guard let value, isWidgetGroup(value),
                  !candidates.contains(value) else { return }
            candidates.append(value)
        }
        // Suffixed (actually registered) names before the bare base name:
        // a stale base entry must not shadow the registered container.
        // 1. Own signed entitlements (exact registered names; the same
        //    first source as the ObjC mirror).
        for value in BoxEntitledAppGroups() where value != appGroupID {
            append(value)
        }
        // 2. Signing-rewritten ALTAppGroups of the own bundle.
        let declared = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups")
            as? [String] ?? []
        for value in declared where value != appGroupID { append(value) }
        // 3. Team suffix carried by the own bundle ID.
        if let bundleID = Bundle.main.bundleIdentifier {
            let parts = bundleID.split(separator: ".").map(String.init)
            // com.mjorb.seal.<TeamID>[.BoxLiveProcess]
            if parts.count >= 4,
               Array(parts.prefix(3)) == ["com", "mjorb", "seal"] {
                let suffix = parts[3]
                if suffix.count == 10,
                   suffix.allSatisfy({ $0.isLetter || $0.isNumber }) {
                    append(appGroupID + "." + suffix)
                }
            }
        }
        // 4. Declared base name.
        append(appGroupID)
        return candidates
    }

    private static func resolve() -> Resolution {
        let candidates = candidateGroupIDs()
        for candidate in candidates {
            if let group = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: candidate) {
                return Resolution(
                    rootURL: group.appendingPathComponent("Seal/BoxV2",
                                                          isDirectory: true),
                    groupID: candidate,
                    candidates: candidates)
            }
        }
        return Resolution(rootURL: legacyRootURL, groupID: nil,
                          candidates: candidates)
    }

    private static let migrationLock = NSLock()
    // Guarded by migrationLock on every access.
    nonisolated(unsafe) private static var migrationAttempted = false
    nonisolated(unsafe) private static var resolutionLogged = false

    /// One resolution line per process in box.log, so a fallback to the
    /// host-private root (multitask guests then cannot mmap) is visible
    /// with its reason instead of inferred from a guest path. Group
    /// names are logged by suffix shape only; the team suffix itself is
    /// not written out.
    static func logResolutionIfNeeded() {
        migrationLock.lock()
        let shouldLog = !resolutionLogged
        resolutionLogged = true
        migrationLock.unlock()
        guard shouldLog else { return }
        func shape(_ groupID: String) -> String {
            groupID == appGroupID ? "base" : "base+team-suffix"
        }
        let probed = resolution.candidates.map(shape).joined(separator: ",")
        if let groupID = resolution.groupID {
            BoxLog.write("box storage resolved app-group=\(shape(groupID)) "
                + "candidates=[\(probed)]")
        } else {
            BoxLog.write("box storage fallback legacy-private-root "
                + "candidates=[\(probed)] all container lookups nil; "
                + "multitask guest mmap will be sandbox-blocked")
        }
    }

    /// Move pre-1.1.11 Box data from the host-private root into the
    /// App Group root. Per-entry moves: an app directory already in
    /// the group root wins (never overwritten), a failed move leaves
    /// the legacy entry in place and is retried on the next launch,
    /// and the legacy tree is never deleted wholesale. Idempotent;
    /// runs at most once per process.
    static func migrateLegacyDataIfNeeded() {
        logResolutionIfNeeded()
        migrationLock.lock()
        defer { migrationLock.unlock() }
        guard !migrationAttempted else { return }
        guard isUsingAppGroup else {
            migrationAttempted = true
            return
        }
        let fm = FileManager.default
        let legacy = legacyRootURL
        let root = rootURL
        guard fm.fileExists(atPath: legacy.path) else {
            migrationAttempted = true
            return
        }
        try? fm.createDirectory(at: root.appendingPathComponent("Library"),
                                withIntermediateDirectories: true)

        var moved = 0
        var failed = 0
        var skippedExisting = 0
        // Library/<appUUID> entries (guest bundle + containers + record).
        let legacyLibrary = legacy.appendingPathComponent("Library")
        let rootLibrary = root.appendingPathComponent("Library")
        if let entries = try? fm.contentsOfDirectory(atPath: legacyLibrary.path) {
            for entry in entries {
                let source = legacyLibrary.appendingPathComponent(entry)
                let destination = rootLibrary.appendingPathComponent(entry)
                guard !fm.fileExists(atPath: destination.path) else {
                    // Group copy wins; the legacy copy is stranded, not
                    // merged — say so instead of silently diverging.
                    skippedExisting += 1
                    continue
                }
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
        if moved > 0 || failed > 0 || skippedExisting > 0 {
            BoxLog.write("box storage migrated to app group moved=\(moved) "
                + "failed=\(failed) skippedExisting=\(skippedExisting)")
        }
        // Only a clean pass is final: failed moves retry on the next
        // launch in this process instead of waiting for a relaunch.
        migrationAttempted = failed == 0
    }
}
