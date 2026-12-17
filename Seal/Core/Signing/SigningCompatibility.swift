import Foundation

/// Pure per-target policy. Only the signer resolves identity and explicitly managed capabilities.
enum SigningCompatibility {
    typealias Value = ProvisioningEntitlementValue
    typealias Plist = [String: any Sendable]
    typealias Snapshot = [String: Value]

    static let optionalFeatures = [
        "com.apple.developer.siri": "siri",
        "com.apple.developer.associated-domains": "associatedDomains",
        "com.apple.developer.networking.wifi-info": "accessWiFiInformation"
    ]

    static func requestedFeatures(_ original: Snapshot, paid: Bool,
                                  advertised: Set<String>, enabled: Set<String>) -> [String] {
        guard paid else { return [] }
        return optionalFeatures.compactMap { key, feature -> String? in
            guard advertised.contains(feature), !enabled.contains(feature) else { return nil }
            if key == "com.apple.developer.associated-domains" {
                guard case let .array(values) = original[key], values.contains(where: {
                    if case let .string(domain) = $0 { return !domain.isEmpty && domain != "*" }
                    return false
                }) else { return nil }
            } else if original[key] != .bool(true) { return nil }
            return feature
        }.sorted()
    }

    static let groups = "com.apple.security.application-groups"
    static let keychain = "keychain-access-groups"
    private static let managed: Set<String> = [
        "application-identifier", "com.apple.developer.team-identifier", "get-task-allow",
        groups, keychain, "com.apple.developer.kernel.increased-memory-limit",
        "com.apple.developer.kernel.increased-debugging-memory-limit",
        "com.apple.developer.kernel.extended-virtual-addressing"
    ]

    static func snapshot(_ values: Plist) -> Snapshot {
        values.compactMapValues { Value.make(from: $0) }
    }

    static func coverage(_ original: Snapshot, profile: Snapshot) -> Int {
        original.filter { key, value in
            !managed.contains(key) && value != .bool(false) && value != .array([])
                && profile[key]?.permits(value) == true
        }.count
    }

    static func invalidKeys(_ actual: Snapshot, profile: Snapshot) -> [String] {
        actual.keys.filter { key in
            guard let value = actual[key], let allowed = profile[key] else { return true }
            return !allowed.permits(value)
        }.sorted()
    }

    static func approvedGroups(_ groups: [String], profile: Snapshot) -> [String] {
        let rule = profile[Self.groups]
        return Array(Set(groups.filter {
            !$0.isEmpty && !$0.contains("*") && rule?.permits(.array([.string($0)])) == true
        })).sorted()
    }

    struct Plan {
        var values: Plist
        var omitted: Set<String>
    }

    static func plan(original: Plist, authorized: Plist, prepared: Plist,
                     requestedGroups: [String]?, keepPacketTunnel: Bool,
                     removedClip: Bool, importedKeychain: [String]? = nil,
                     additionalKeychain: [String] = [], preferredGroup: String? = nil) -> Plan {
        let profile = snapshot(authorized)
        var result = prepared.filter { managed.contains($0.key) }
        var omitted = Set<String>()
        var requests = original
        let network = "com.apple.developer.networking.networkextension"
        if keepPacketTunnel {
            if (authorized[network] as? [String])?.contains("packet-tunnel-provider") == true {
                requests[network] = ["packet-tunnel-provider"]
            } else {
                requests.removeValue(forKey: network)
                omitted.insert(network)
            }
        }
        for (key, raw) in requests where !managed.contains(key) {
            if removedClip && key == "com.apple.developer.associated-appclip-app-identifiers" { continue }
            guard let requested = Value.make(from: raw),
                  requested != .bool(false), requested != .array([]) else { continue }
            guard let allowed = profile[key] else { omitted.insert(key); continue }
            if let strings = raw as? [String] {
                let wanted = strings.filter {
                    !(removedClip && key == "com.apple.developer.associated-domains" && $0.hasPrefix("appclips:"))
                }
                let retained = wanted.filter { !$0.isEmpty && $0 != "*" && allowed.permits(.array([.string($0)])) }
                if !retained.isEmpty { result[key] = retained }
                if retained.count != wanted.count { omitted.insert(key) }
            } else if allowed.permits(requested), requested != .string("*") {
                result[key] = raw
            } else {
                omitted.insert(key)
            }
        }
        let wanted = requestedGroups ?? (original[groups] as? [String] ?? [])
        let approved = CertificateAppGroups.ordered(approvedGroups(wanted, profile: profile), first: preferredGroup)
        result[groups] = approved.isEmpty ? nil : approved
        if approved.count != Set(wanted).count { omitted.insert(groups) }

        // Never sign a wildcard authorization template. Preserve the existing default group order.
        if let importedKeychain {
            var candidates = importedKeychain
            if let identifier = prepared["application-identifier"] as? String,
               !candidates.contains(identifier) { candidates.append(identifier) }
            var seen = Set<String>()
            result[keychain] = (candidates + additionalKeychain).filter { seen.insert($0).inserted }
        }
        if let candidates = result[keychain] as? [String] {
            let retained = candidates.filter {
                !$0.isEmpty && !$0.contains("*") && profile[keychain]?.permits(.array([.string($0)])) == true
            }
            result[keychain] = retained.isEmpty ? nil : retained
            if candidates.contains(where: { $0 != prepared["application-identifier"] as? String && !retained.contains($0) }) {
                omitted.insert(keychain)
            }
        }
        // Ancillary memory limits are opt-in, never implicit profile defaults.
        for key in ["com.apple.developer.kernel.extended-virtual-addressing",
                    "com.apple.developer.kernel.increased-debugging-memory-limit"]
            where original[key] as? Bool != true && prepared["com.apple.developer.kernel.increased-memory-limit"] as? Bool != true {
            result.removeValue(forKey: key)
        }
        return Plan(values: result, omitted: omitted)
    }
}

/// One choice per executable. An omitted target always uses its own original permissions.
struct CertificateAppGroups: Equatable, Sendable {
    typealias Choices = [String: String]
    typealias Snapshot = SigningCompatibility.Snapshot

    let bundleID: String
    let original: [String]
    let retained: [String]
    let options: [String]

    static func identifiers(_ permissions: Snapshot) -> [String] {
        guard case let .array(values) = permissions[SigningCompatibility.groups] else { return [] }
        return Array(Set(values.compactMap { value -> String? in
            guard case let .string(id) = value, !id.isEmpty, !id.contains("*") else { return nil }
            return id
        })).sorted()
    }

    static func firstGroup(in permissions: Snapshot) -> String? {
        guard case let .array(values) = permissions[SigningCompatibility.groups],
              case let .string(first)? = values.first else { return nil }
        return first
    }

    static func hasSelectableGroup(_ profile: Snapshot) -> Bool {
        identifiers(profile).contains(where: isSelectable)
    }

    private static func isSelectable(_ id: String) -> Bool {
        id.hasPrefix("group.") && id.count > 6
    }

    init(bundleID: String, original: [String], profile: Snapshot, allowsSelection: Bool = true,
         alternativeProfiles: [Snapshot] = []) {
        self.bundleID = bundleID
        self.original = Array(Set(original)).sorted()
        retained = SigningCompatibility.approvedGroups(original, profile: profile)
        // A wildcard may preserve an original claim, but is never a selectable container.
        let grants = [profile] + alternativeProfiles
        options = allowsSelection ? Set(grants.flatMap(Self.identifiers)).filter(Self.isSelectable).sorted() : []
    }

    // Some apps read only the first group. Keep the explicit selection first at both boundaries.
    static func ordered(_ approved: [String], first: String?) -> [String] {
        guard let first, approved.contains(first) else { return approved }
        return [first] + approved.filter { $0 != first }
    }

    func planned(selecting choice: String?) -> [String]? {
        guard let choice else { return retained }
        guard options.contains(choice) else { return nil }
        return [choice] + retained.filter { $0 != choice }
    }

    static func matchesSignature(_ actual: [String]?, expected: [String], preferred: String? = nil) -> Bool {
        if let preferred, actual?.first != preferred { return false }
        return (actual ?? []).sorted() == expected.sorted()
    }

    // Only update documented group references. No substitutions inside executable code.
    func updateMetadata(_ info: inout [String: Any], selected: String) {
        guard let planned = planned(selecting: selected) else { return }
        info["ALTAppGroups"] = planned
        if var ext = info["NSExtension"] as? [String: Any],
           let old = ext["NSExtensionFileProviderDocumentGroup"] as? String,
           original.contains(old), !retained.contains(old) {
            ext["NSExtensionFileProviderDocumentGroup"] = selected
            info["NSExtension"] = ext
        }
    }
}

// A recommendation never grants access. Only a choice confirmed for this
// executable can enter the existing signing and readback path.
extension CertificateAppGroups {
    var needsReplacement: Bool {
        !original.isEmpty && retained.isEmpty
    }

    // A signed group may be reused only on the very same target. A main app's
    // choice never gives an extension access without confirmation.
    func restorable(_ confirmed: Choices) -> String? {
        guard needsReplacement, let id = confirmed[bundleID], options.contains(id) else { return nil }
        return id
    }

    static func permitsCachedSelection(_ selection: Choices?, saved: Choices) -> Bool {
        guard let selection else { return true }
        // An explicit reset to automatic must re-evaluate old zero-group artifacts.
        return !selection.isEmpty && selection == saved
    }

    struct Review: Equatable, Sendable {
        struct Item: Equatable, Sendable {
            let target: CertificateAppGroups
            let suggested: String?
        }

        let mainID: String
        let items: [Item]
        let occupied: Set<String>

        var suggestions: Choices {
            var result: Choices = [:]
            for item in items { result[item.target.bundleID] = item.suggested }
            return result
        }

        // Keep untouched extension suggestions in sync with the main app.
        // Explicit choices made in the editor never enter this review.
        func select(_ group: String?, for id: String, choices: inout Choices, edited: inout Set<String>) {
            guard let target = items.first(where: { $0.target.bundleID == id })?.target,
                  group.map(target.options.contains) ?? true else { return }
            edited.insert(id)
            choices[id] = group
            guard id == mainID, target.original.count == 1 else { return }
            for item in items where item.target.original == target.original && !edited.contains(item.target.bundleID) {
                choices[item.target.bundleID] = group.flatMap { item.target.options.contains($0) ? $0 : nil }
            }
        }

        func accepts(_ choices: Choices) -> Bool {
            choices.allSatisfy { id, group in
                items.contains { $0.target.bundleID == id && $0.target.options.contains(group) }
            }
        }
    }

    // Remap only one declared group at a time. A multi-group declaration
    // doesn't tell us which container to replace. Never merge unrelated groups.
    static func review(_ targets: [Self], mainID: String, explicit: Choices,
                       previous: Choices, occupied: Set<String>) -> Review? {
        let missing = targets.filter { $0.needsReplacement && explicit[$0.bundleID] == nil }
        guard missing.contains(where: { !$0.options.isEmpty }) else { return nil }
        var used = occupied
        var reserved = Set(targets.flatMap(\.retained))
        reserved.formUnion(explicit.values)
        reserved.formUnion(targets.flatMap(\.original))
        var replacements: [String: String] = [:]
        let grouped = Dictionary(grouping: targets.filter { $0.original.count == 1 && !$0.options.isEmpty }) {
            $0.original[0]
        }
        // Keep tie breaks stable regardless of extension or profile enumeration order.
        let requests = Set(missing.compactMap { $0.original.count == 1 ? $0.original.first : nil })
        var candidates: [(original: String, options: [String])] = []
        for original in requests.sorted() {
            let peers = grouped[original] ?? []
            var common = Set(peers.first?.options ?? [])
            for peer in peers { common.formIntersection(peer.options) }
            common.subtract(occupied)
            let manual = Set(peers.compactMap { explicit[$0.bundleID] })
            if !manual.isEmpty {
                if manual.count == 1, let group = manual.first, common.contains(group), used.insert(group).inserted {
                    replacements[original] = group
                }
                continue
            }
            let prior = Set(peers.compactMap { previous[$0.bundleID] }).intersection(common)
            if prior.count == 1, let group = prior.first, !reserved.contains(group), used.insert(group).inserted {
                replacements[original] = group
                continue
            }
            candidates.append((original, common.subtracting(reserved).sorted()))
        }
        // Maximum matching instead of first-fit. If a later target only has one
        // usable container, move an earlier suggestion to a free alternative.
        var assigned: [String: Int] = [:]
        func assign(_ index: Int, visited: inout Set<String>) -> Bool {
            for option in candidates[index].options where !used.contains(option) && visited.insert(option).inserted {
                if let other = assigned[option], !assign(other, visited: &visited) { continue }
                assigned[option] = index
                return true
            }
            return false
        }
        for index in candidates.indices {
            var visited = Set<String>()
            _ = assign(index, visited: &visited)
        }
        for (group, index) in assigned { replacements[candidates[index].original] = group }
        let items = missing.map { target -> Review.Item in
            let suggestion = target.original.count == 1 ? replacements[target.original[0]] : nil
            return .init(target: target, suggested: suggestion.flatMap { target.options.contains($0) ? $0 : nil })
        }
        return Review(mainID: mainID, items: items, occupied: occupied)
    }
}
