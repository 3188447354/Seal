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
