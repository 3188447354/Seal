import Foundation

/// Builds Seal's signed keychain-access-groups without ever moving the group
/// that existing Seal credentials already use.
///
/// The first signed group is Seal's default credential group. Renewal must
/// therefore keep the running app's groups first and in their original order;
/// Box guest groups are only appended after them. A guest group is appended
/// only when the selected provisioning profile explicitly authorizes it (or
/// authorizes it through a wildcard rule). Appending unauthorized groups
/// would make the signer reject the whole list and could strand credentials.
enum SealKeychainAccessGroupPolicy {
    static let boxGroupCount = 128

    /// The 128 Box groups declared by the host entitlements: the bare group
    /// plus `.1` through `.127`. Container allocation uses 1...127; the bare
    /// group is retained for LiveContainer-compatible entitlement shape and is
    /// never assigned to a guest container.
    static func boxGroups(teamIdentifier: String) -> [String] {
        guard isValidTeamIdentifier(teamIdentifier) else { return [] }
        let bare = "\(teamIdentifier).com.mjorb.seal.box.shared"
        return [bare] + (1..<boxGroupCount).map { "\(bare).\($0)" }
    }

    /// The groups a guest container may actually be assigned: suffixes
    /// 1...127 only. The bare group is never assigned to a guest and is
    /// never added to an extension on a guest's behalf.
    static func guestGroups(teamIdentifier: String) -> [String] {
        Array(boxGroups(teamIdentifier: teamIdentifier).dropFirst())
    }

    /// Whether a provisioning-profile rule authorizes `group`. Rules are
    /// exact groups or wildcard templates such as `TEAMID.*`.
    static func isAuthorized(_ group: String, by rules: [String]) -> Bool {
        rules.contains { rule($0, authorizes: group) }
    }

    /// Returns running groups first, preserving their order, followed by the
    /// profile-authorized Box groups that are not already present.
    ///
    /// `runningGroups` should be the running Seal app's signed groups. When
    /// there is no running identity to preserve, callers pass Seal's own
    /// application identifier as the sole base group so a fresh install never
    /// defaults its credentials into a Box group. An empty base is still
    /// handled deterministically for completeness and testing.
    static func mergedGroups(
        runningGroups: [String],
        teamIdentifier: String,
        authorizedRules: [String]
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        for group in runningGroups where !group.isEmpty && seen.insert(group).inserted {
            result.append(group)
        }

        for group in boxGroups(teamIdentifier: teamIdentifier)
        where authorizedRules.contains(where: { rule($0, authorizes: group) }) {
            if seen.insert(group).inserted {
                result.append(group)
            }
        }

        return result
    }

    /// Authorization-checked merge for signing Seal itself.
    ///
    /// The first running group is where existing Seal credentials (the
    /// logged-in Apple ID included) already live. If the selected profile
    /// does not authorize that group, signing anyway would silently drop
    /// the whole list in the signer and strand those credentials, so this
    /// returns nil and the caller must fail closed with a clear error
    /// instead of producing an installable-looking package. Later running
    /// groups are kept only when authorized, preserving order; authorized
    /// Box groups are appended after them as in `mergedGroups`.
    ///
    /// An empty running list has no credential group to protect and merges
    /// exactly like `mergedGroups`.
    static func validatedMergedGroups(
        runningGroups: [String],
        teamIdentifier: String,
        authorizedRules: [String],
        defaultGroup: String? = nil
    ) -> [String]? {
        let running = runningGroups.filter { !$0.isEmpty }
        // The application-identifier group is iOS's implicit default: a
        // profile that does not list it still lands credentials there, so
        // it needs no explicit authorization to be safe.
        if let first = running.first, first != defaultGroup,
           !isAuthorized(first, by: authorizedRules) {
            return nil
        }
        let authorizedRunning = running.filter {
            $0 == defaultGroup || isAuthorized($0, by: authorizedRules)
        }
        return mergedGroups(
            runningGroups: authorizedRunning,
            teamIdentifier: teamIdentifier,
            authorizedRules: authorizedRules
        )
    }

    /// One-time migration predicate for installs signed before the
    /// BoxLiveProcess seed existed: profile-only renewal can never add
    /// entitlements, so a running extension that lacks the increased
    /// memory limit or any guest keychain group needs one full re-sign.
    /// `keychainGroups` is the extension's signed group list (nil when the
    /// entitlement is absent entirely).
    static func liveProcessCapabilitiesMissing(
        teamIdentifier: String,
        keychainGroups: [String]?,
        increasedMemoryLimit: Bool
    ) -> Bool {
        guard increasedMemoryLimit else { return true }
        let guests = guestGroups(teamIdentifier: teamIdentifier)
        guard !guests.isEmpty else { return true }
        return !Set(guests).isSubset(of: Set(keychainGroups ?? []))
    }

    private static func isValidTeamIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && !value.contains(".")
            && !value.contains("*")
            && value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private static func rule(_ rule: String, authorizes group: String) -> Bool {
        guard !rule.isEmpty, !group.contains("*") else { return false }
        guard rule.contains("*") else { return rule == group }

        // Provisioning profiles use templates such as `TEAMID.*`. Support a
        // wildcard anywhere in the rule without treating the rest as regex.
        let parts = rule.split(separator: "*", omittingEmptySubsequences: false)
        var remainder = Substring(group)

        for (index, part) in parts.enumerated() {
            if part.isEmpty { continue }
            let needle = String(part)
            if index == 0 {
                guard remainder.hasPrefix(needle) else { return false }
                remainder = remainder.dropFirst(needle.count)
            } else if index == parts.count - 1 {
                guard remainder.hasSuffix(needle) else { return false }
                remainder = remainder.dropLast(needle.count)
            } else {
                guard let range = remainder.range(of: needle) else { return false }
                remainder = remainder[range.upperBound...]
            }
        }
        return true
    }
}
