import Foundation
import CodeSignKit
import Security

enum SealSignedCapabilities {
    static let networkExtensionKey = "com.apple.developer.networking.networkextension"
    static let packetTunnelValue = "packet-tunnel-provider"
    static let packetTunnelBundleName = "SealTunnel.appex"

    static func entitlements(in bundleURL: URL) -> [String: Any]? {
        guard let bundle = Bundle(url: bundleURL), let executable = bundle.executableURL,
              let xml = try? MachOParser.entitlements(at: executable), !xml.isEmpty,
              let properties = try? PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil)
        else { return nil }
        return properties as? [String: Any]
    }

    static func packetTunnelAvailability(in host: URL) -> Bool? {
        let tunnel = host.appending(path: "PlugIns").appending(path: packetTunnelBundleName)
        guard let bundle = Bundle(url: tunnel), let executable = bundle.executableURL,
              FileManager.default.fileExists(atPath: executable.path) else { return false }
        let grants = [host, tunnel].map { url in
            entitlements(in: url).map { values in
                (values[networkExtensionKey] as? [String])?.contains(packetTunnelValue) == true
            }
        }
        if grants.contains(false) { return false }
        return grants.contains(nil) ? nil : true
    }
}

enum SigningExpiryCountdownUnit: String, Equatable, Sendable {
    case days = "天"
    case hours = "小时"
}

struct SigningExpiryCountdown: Equatable, Sendable {
    let value: Int
    let unit: SigningExpiryCountdownUnit

    private static let hour: TimeInterval = 3_600
    private static let day = 24 * hour

    var text: String { "\(value)\(unit.rawValue)" }

    static func remaining(until expiryDate: Date, now: Date) -> Self? {
        let interval = expiryDate.timeIntervalSince(now)
        guard interval > 0 else { return nil }
        if interval < day {
            return Self(value: max(1, Int(interval / hour)), unit: .hours)
        }
        return Self(value: max(1, Int((interval / day).rounded())), unit: .days)
    }

    static func nextDisplayChange(until expiryDate: Date, after date: Date) -> Date? {
        guard let current = remaining(until: expiryDate, now: date) else { return nil }
        if current.unit == .hours && current.value == 1 { return expiryDate }

        let boundary: TimeInterval
        if current.unit == .days {
            boundary = max(1, Double(current.value) - 0.5) * day
        } else {
            boundary = Double(current.value) * hour
        }
        // The value at the exact boundary still belongs to the previous display.
        return expiryDate.addingTimeInterval(1 - boundary)
    }
}

struct SealWidgetSigningRecord: Codable, Hashable, Sendable {
    let id: String
    let name: String
    let startsAt: Date?
    let expiresAt: Date

    func elapsed(at date: Date) -> Double? {
        guard let startsAt, startsAt < expiresAt else { return nil }
        return min(1, max(0, date.timeIntervalSince(startsAt) / expiresAt.timeIntervalSince(startsAt)))
    }

    func remaining(at date: Date) -> (value: Int, unit: String)? {
        guard let remaining = SigningExpiryCountdown.remaining(until: expiresAt, now: date) else { return nil }
        return (remaining.value, remaining.unit.rawValue)
    }
}

struct SealWidgetHostProfile: Codable, Sendable {
    static let fileName = "SealWidgetHostProfile.json"
    let record: SealWidgetSigningRecord
    let widgetBundleID: String
    let widgetProfileUUID: String

    func usable(in bundle: Bundle) -> Bool {
        guard bundle.bundleIdentifier?.caseInsensitiveCompare(widgetBundleID) == .orderedSame,
              let profile = SealEmbeddedProfile.read(in: bundle.bundleURL),
              let uuid = profile["UUID"] as? String else { return false }
        return uuid.caseInsensitiveCompare(widgetProfileUUID) == .orderedSame
    }
}

struct SealWidgetSnapshot: Codable, Equatable, Sendable {
    static let group = "group.com.mjorb.seal.widgets"
    static let extensionBundleName = "SealLiveActivity.appex"
    static let routeHost = "signing-widget"
    static let widgetKind = "com.mjorb.seal.signing-expiry"
    static let overviewKind = "com.mjorb.seal.signing-overview"

    var seal: SealWidgetSigningRecord?
    var apps: [SealWidgetSigningRecord]

    static let empty = Self(seal: nil, apps: [])

    var overviewCandidates: [SealWidgetSigningRecord] {
        let sortedApps = apps.filter { $0.id != seal?.id }
            .sorted { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) }
        return (seal.map { [$0] } ?? []) + sortedApps
    }

    func selected(_ ids: [String]) -> [SealWidgetSigningRecord] {
        let available = overviewCandidates
        guard !ids.isEmpty else { return Array(available.prefix(3)) }
        var seen = Set<String>()
        let matched = ids.compactMap { id in
            seen.insert(id).inserted ? available.first { $0.id == id } : nil
        }
        // A re-sign can change the Bundle ID carried by saved widget choices.
        // Show the current records when none of those choices still exists.
        return Array((matched.isEmpty ? available : matched).prefix(3))
    }

    static func readForDisplay() -> Self {
        var snapshot = read()
        // A certificate-signed replacement can keep the same storage and Bundle ID.
        // Its signed profile hint identifies the current package's own expiry.
        snapshot.seal = signedWidgetHostProfile() ?? snapshot.seal ?? installedSealProfile()
        return snapshot
    }

    static func sealForDisplay() -> SealWidgetSigningRecord? {
        signedWidgetHostProfile() ?? read().seal ?? installedSealProfile()
    }

    static func isWidgetGroup(_ value: String) -> Bool {
        value == group || (value.hasPrefix(group + ".") && !value.contains("*"))
    }

    /// Resolve concrete names that both provisioning profiles authorize. A wildcard can
    /// authorize a known name, but cannot stand in for a registered container.
    static func commonAppGroups(host: [String], widget: [String], requested: [String]) -> [String] {
        func permits(_ group: String, in rules: [String]) -> Bool {
            rules.contains { rule in
                if rule.hasSuffix("*") { return group.hasPrefix(rule.dropLast()) }
                return group == rule
            }
        }

        let explicitCommon = Set(host).intersection(widget)
        return Set(host + widget + requested).filter { identifier in
            !identifier.isEmpty && !identifier.contains("*")
                && permits(identifier, in: host) && permits(identifier, in: widget)
        }.sorted { lhs, rhs in
            if explicitCommon.contains(lhs) != explicitCommon.contains(rhs) {
                return explicitCommon.contains(lhs)
            }
            if isWidgetGroup(lhs) != isWidgetGroup(rhs) { return isWidgetGroup(lhs) }
            return lhs < rhs
        }
    }

    private static let hostBundleURL: URL = {
        let url = Bundle.main.bundleURL
        return url.pathExtension == "appex"
            ? url.deletingLastPathComponent().deletingLastPathComponent() : url
    }()

    private static let widgetBundleURL = hostBundleURL.appending(path: "PlugIns").appending(path: extensionBundleName)
    private static let hostBundleID = Bundle(url: hostBundleURL)?.bundleIdentifier?.lowercased()
        ?? Bundle.main.bundleIdentifier?.lowercased().replacingOccurrences(of: ".liveactivity", with: "")
        ?? "com.mjorb.seal"

    static var hasWidgetExtension: Bool {
        Bundle(url: widgetBundleURL)?.executableURL.map { FileManager.default.fileExists(atPath: $0.path) } == true
    }

    static func sharingGroupCandidates(
        host: [String]?, widget: [String]?, hostDeclared: [String], widgetDeclared: [String]
    ) -> [String] {
        let sharedDeclared = Set(hostDeclared).intersection(widgetDeclared).filter { !$0.contains("*") }
        if let host, let widget {
            return commonAppGroups(host: host, widget: widget, requested: Array(sharedDeclared) + [group])
        }
        // Some export tools omit the extension profile. Keep groups from the
        // signature or profile we could read, and let iOS authorize each process.
        let known = host ?? widget
        let rules = known ?? Array(sharedDeclared) + [group]
        return commonAppGroups(host: rules, widget: rules, requested: Array(sharedDeclared) + [group])
    }

    private static let appGroupIDs: [String] = {
        guard hasWidgetExtension else { return [] }
        func profileGroups(in url: URL) -> [String]? {
            guard let profile = SealEmbeddedProfile.read(in: url) else { return nil }
            let entitlements = profile["Entitlements"] as? [String: Any]
            return entitlements?["com.apple.security.application-groups"] as? [String] ?? []
        }
        func effectiveGroups(in url: URL) -> [String]? {
            if let signed = SealSignedCapabilities.entitlements(in: url) {
                return signed["com.apple.security.application-groups"] as? [String] ?? []
            }
            return profileGroups(in: url)
        }
        func declaredGroups(in url: URL) -> [String] {
            Bundle(url: url)?.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] ?? []
        }
        return sharingGroupCandidates(
            host: effectiveGroups(in: hostBundleURL), widget: effectiveGroups(in: widgetBundleURL),
            hostDeclared: declaredGroups(in: hostBundleURL), widgetDeclared: declaredGroups(in: widgetBundleURL)
        )
    }()

    private static var snapshotURLs: [URL] {
        // Keep stable entitlement candidates, but ask iOS for the container again on each access.
        appGroupIDs.compactMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)?
                .appending(path: "seal-signing-widget-v2-\(hostBundleID).json")
        }
    }

    static var backgroundDirectories: [URL] {
        snapshotURLs.map { $0.deletingPathExtension().appendingPathExtension("backgrounds") }
    }

    static var canShare: Bool { !snapshotURLs.isEmpty }
    static var canShareSigningData: Bool { canShare || !keychainSnapshots.isEmpty }

    static func read() -> Self {
        var snapshots = snapshotURLs.compactMap { url -> (Self, Date)? in
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            return (snapshot, modified)
        }
        for keychain in keychainSnapshots {
            if let entry = keychain.read(),
               let snapshot = try? JSONDecoder().decode(Self.self, from: entry.data) {
                snapshots.append((snapshot, entry.modified))
            }
        }
        return snapshots.max { $0.1 < $1.1 }?.0 ?? .empty
    }

    static func installedSealProfile() -> SealWidgetSigningRecord? {
        if let profile = SealEmbeddedProfile.read(in: hostBundleURL), let expires = profile["ExpirationDate"] as? Date {
            return SealWidgetSigningRecord(id: hostBundleID, name: "Seal",
                                           startsAt: profile["CreationDate"] as? Date, expiresAt: expires)
        }
        return signedWidgetHostProfile()
    }

    private static func signedWidgetHostProfile() -> SealWidgetSigningRecord? {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "appex",
              let data = try? Data(contentsOf: bundle.bundleURL.appending(path: SealWidgetHostProfile.fileName)),
              let hint = try? JSONDecoder().decode(SealWidgetHostProfile.self, from: data),
              hint.usable(in: bundle) else { return nil }
        return hint.record
    }

    enum WriteOutcome: Equatable {
        case stored, unchanged, unavailable, failed

        func shouldReload(after previous: Self?) -> Bool {
            if self == .stored || previous == nil { return true }
            return self == .unchanged && (previous == .failed || previous == .unavailable)
        }
    }

    func write() -> WriteOutcome {
        let urls = Self.snapshotURLs
        let keychains = Self.keychainSnapshots
        guard !urls.isEmpty || !keychains.isEmpty else { return .unavailable }
        guard let data = try? JSONEncoder().encode(self) else { return .failed }
        var stored = false
        var unchanged = false
        for url in urls {
            if let oldData = try? Data(contentsOf: url),
               (try? JSONDecoder().decode(Self.self, from: oldData)) == self {
                unchanged = true
                continue
            }
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                stored = true
            } catch { continue }
        }
        for keychain in keychains {
            if let saved = keychain.read(), (try? JSONDecoder().decode(Self.self, from: saved.data)) == self {
                unchanged = true
            } else if keychain.write(data) {
                stored = true
            }
        }
        if stored { return .stored }
        return unchanged ? .unchanged : .failed
    }

    static let widgetKeychainEntitlementKey = "keychain-access-groups"
    static let widgetKeychainSuffix = ".seal-widget-snapshot"

    static func widgetKeychainGroup(
        hostApplicationID: String, hostRules: [String], widgetRules: [String]
    ) -> String? {
        guard !hostApplicationID.isEmpty, !hostApplicationID.contains("*") else { return nil }
        let group = hostApplicationID + widgetKeychainSuffix
        return permitsWidgetKeychainGroup(group, in: hostRules) && permitsWidgetKeychainGroup(group, in: widgetRules)
            ? group : nil
    }

    static func permitsWidgetKeychainGroup(_ group: String, in rules: [String]) -> Bool {
        !group.contains("*") && rules.contains {
            $0 == group || ($0.hasSuffix(".*") && group.hasPrefix($0.dropLast()))
        }
    }

    static func sharedKeychainAccessGroups(
        hostApplicationID: String?, widgetApplicationID: String?,
        hostGroups: [String]?, widgetGroups: [String]?,
        appGroups: [String], hostBundleID: String
    ) -> [String] {
        let bundleSuffix = "." + hostBundleID.lowercased() + widgetKeychainSuffix
        // A fixed profile can keep its App ID while the bundle retains its original ID.
        let signedGroup = hostApplicationID.map { $0 + widgetKeychainSuffix }
        let dedicated = (hostGroups ?? widgetGroups ?? []).filter {
            !$0.contains("*") && ($0 == signedGroup || $0.lowercased().hasSuffix(bundleSuffix))
                && (widgetGroups?.contains($0) ?? true)
        }
        var groups = dedicated + appGroups.filter { $0.hasPrefix("group.") && !$0.contains("*") }
        // A fixed profile may grant both targets the host's implicit access group.
        // Security still checks each process at read/write time.
        if let hostApplicationID, let widgetApplicationID, !hostApplicationID.contains("*"),
           hostApplicationID == widgetApplicationID || widgetGroups?.contains(hostApplicationID) == true {
            groups.append(hostApplicationID)
        }
        var seen = Set<String>()
        return groups.filter { seen.insert($0).inserted }
    }

    private static let keychainSnapshots: [SealWidgetKeychainSnapshot] = {
        guard hasWidgetExtension else { return [] }
        let host = SealSignedCapabilities.entitlements(in: hostBundleURL)
        let widget = SealSignedCapabilities.entitlements(in: widgetBundleURL)
        return sharedKeychainAccessGroups(
            hostApplicationID: host?["application-identifier"] as? String,
            widgetApplicationID: widget?["application-identifier"] as? String,
            hostGroups: host.map { $0[widgetKeychainEntitlementKey] as? [String] ?? [] },
            widgetGroups: widget.map { $0[widgetKeychainEntitlementKey] as? [String] ?? [] },
            appGroups: appGroupIDs, hostBundleID: hostBundleID
        ).map { SealWidgetKeychainSnapshot(group: $0, hostBundleID: hostBundleID) }
    }()

    private struct BackgroundBrightnessPreference: Codable {
        let value: Double
        let updatedAt: Date
    }

    private struct BackgroundAppearancePreference: Codable {
        let appearance: SealWidgetAppearance
        let updatedAt: Date
    }

    static func backgroundAppearance(for family: SealWidgetPhotoFamily) -> SealWidgetAppearance {
        let service = "com.mjorb.seal.widget-appearance." + family.rawValue
        let files = snapshotURLs.compactMap { try? Data(contentsOf: $0.appendingPathExtension(service)) }
        let keychain = keychainSnapshots.compactMap { $0.read(service: service)?.data }
        let saved = (files + keychain)
            .compactMap { try? JSONDecoder().decode(BackgroundAppearancePreference.self, from: $0) }
            .max { $0.updatedAt < $1.updatedAt }
        return saved?.appearance ?? SealWidgetAppearance(brightness: backgroundBrightness(for: family) ?? 0)
    }

    static func saveBackgroundAppearance(_ appearance: SealWidgetAppearance, for family: SealWidgetPhotoFamily) -> Bool {
        guard appearance.brightness.isFinite, (-1...1).contains(appearance.brightness),
              let data = try? JSONEncoder().encode(BackgroundAppearancePreference(appearance: appearance, updatedAt: .now))
        else { return false }
        let service = "com.mjorb.seal.widget-appearance." + family.rawValue
        var saved = false
        for url in snapshotURLs {
            do {
                try data.write(to: url.appendingPathExtension(service),
                               options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                saved = true
            } catch { continue }
        }
        for keychain in keychainSnapshots {
            if keychain.write(data, service: service) { saved = true }
        }
        return saved
    }

    private static func backgroundBrightness(for family: SealWidgetPhotoFamily) -> Double? {
        let service = "com.mjorb.seal.widget-brightness." + family.rawValue
        let files = snapshotURLs.compactMap { try? Data(contentsOf: $0.appendingPathExtension(service)) }
        let keychain = keychainSnapshots.compactMap { $0.read(service: service)?.data }
        return (files + keychain)
            .compactMap { try? JSONDecoder().decode(BackgroundBrightnessPreference.self, from: $0) }
            .max { $0.updatedAt < $1.updatedAt }?.value
    }

    struct TimelineReadReceipt: Codable, Equatable, Sendable {
        let at: Date
        let kind: String
        let version: String
        let hasSealRecord: Bool
        let appCount: Int
    }

    static let widgetVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    private static let timelineReceiptService = "com.mjorb.seal.widget-timeline-receipt"

    static func readForTimeline(kind: String) -> Self {
        let snapshot = readForDisplay()
        let receipt = TimelineReadReceipt(at: .now, kind: kind, version: widgetVersion,
                                          hasSealRecord: snapshot.seal != nil, appCount: snapshot.apps.count)
        if let data = try? JSONEncoder().encode(receipt) {
            let service = timelineReceiptService + "." + kind
            for url in snapshotURLs {
                try? data.write(to: url.appendingPathExtension(kind + ".timeline"),
                                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            for keychain in keychainSnapshots {
                _ = keychain.write(data, service: service)
            }
        }
        return snapshot
    }

    static func timelineReadReceipts() -> [TimelineReadReceipt] {
        let urls = snapshotURLs
        return [widgetKind, overviewKind].compactMap { kind in
            let fileData = urls.compactMap { try? Data(contentsOf: $0.appendingPathExtension(kind + ".timeline")) }
            let keychainData = keychainSnapshots.compactMap { $0.read(service: timelineReceiptService + "." + kind)?.data }
            return (fileData + keychainData)
                .compactMap { try? JSONDecoder().decode(TimelineReadReceipt.self, from: $0) }
                .filter { $0.kind == kind && $0.version == widgetVersion }
                .max { $0.at < $1.at }
        }
    }

    static func shouldRetryTimeline(ready: Bool, lastRequest: Date?, now: Date = .now) -> Bool {
        guard !ready, let lastRequest else { return false }
        return now.timeIntervalSince(lastRequest) >= 30
    }

    static func route(for id: String? = nil) -> URL {
        let root = URL(string: "seal://\(routeHost)")!
        return id.map { root.appending(path: $0) } ?? root
    }
}

private struct SealWidgetKeychainSnapshot: Sendable {
    let group: String
    let hostBundleID: String

    private func query(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: service,
            kSecAttrAccount as String: hostBundleID
        ]
    }

    func read(service: String = "com.mjorb.seal.widget-snapshot") -> (data: Data, modified: Date)? {
        var lookup = query(service: service)
        lookup[kSecReturnData as String] = true
        lookup[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let item = result as? [String: Any], let data = item[kSecValueData as String] as? Data else { return nil }
        return (data, item[kSecAttrModificationDate as String] as? Date ?? .distantPast)
    }

    func write(_ data: Data, service: String = "com.mjorb.seal.widget-snapshot") -> Bool {
        let lookup = query(service: service)
        let status = SecItemUpdate(lookup as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = lookup
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

enum SealEmbeddedProfile {
    static func read(in bundleURL: URL) -> [String: Any]? {
        let url = bundleURL.appending(path: "embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? propertyList(from: data)
    }

    static func propertyList(from data: Data) throws -> [String: Any]? {
        if data.starts(with: Data("bplist00".utf8)),
           let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            return dictionary
        }
        let xmlStart = data.range(of: Data("<?xml".utf8))?.lowerBound
            ?? data.range(of: Data("<plist".utf8))?.lowerBound
        let endMarker = Data("</plist>".utf8)

        if let xmlStart,
           let endRange = data.range(of: endMarker, in: xmlStart..<data.endIndex) {
            let plistData = data[xmlStart..<endRange.upperBound]
            let value = try PropertyListSerialization.propertyList(
                from: Data(plistData),
                options: [],
                format: nil
            )
            guard let dictionary = value as? [String: Any] else {
                return nil
            }
            return dictionary
        }

        if let binaryStart = data.range(of: Data("bplist00".utf8))?.lowerBound {
            let plistData = data[binaryStart..<data.endIndex]
            if let value = try? PropertyListSerialization.propertyList(
                from: Data(plistData),
                options: [],
                format: nil
            ), let dictionary = value as? [String: Any] {
                return dictionary
            }
        }

        return nil
    }
}
