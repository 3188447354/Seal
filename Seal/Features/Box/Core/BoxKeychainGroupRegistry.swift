import Foundation
import Security

/// Cross-app registry for Box guest keychain groups.
///
/// Guest groups are a finite global resource (suffixes 1...127 shared by
/// every imported app's containers), so allocation cannot be decided
/// inside one app's container index: two apps hashing into the same group
/// would let their guests read and delete each other's credentials. This
/// registry, stored beside the app directories under the Box library
/// root, records which container owns each group, which groups are
/// quarantined (their previous owner's items could not be deleted yet,
/// so the group must not be handed to a new guest), and the signing team
/// the groups were last used under.
///
/// All mutations happen on the BoxImportLibrary actor, which serializes
/// every container operation; writes are atomic.
struct BoxKeychainGroupRegistry: Codable, Equatable, Sendable {
    /// Group suffix (as a string key for stable Codable output) to the
    /// owning container's ID.
    var owners: [String: UUID] = [:]
    /// Groups whose previous owner's keychain items are not confirmed
    /// deleted. Never allocated until a purge succeeds.
    var quarantinedGroups: [Int] = []
    /// Signing team the guest groups were last used under. Group names
    /// embed the team, so a team change strands guest credentials under
    /// the old prefix; that must be surfaced, not silent.
    var lastTeamIdentifier: String? = nil
}

enum BoxKeychainGroups {
    static func groupName(teamIdentifier: String, suffix: Int) -> String {
        "\(teamIdentifier).com.mjorb.seal.box.shared.\(suffix)"
    }

    /// Team prefix of the running Seal's signed application identifier.
    /// Nil outside a signed Seal bundle (tests, unsigned builds), where
    /// guest groups cannot be addressed at all.
    static func currentTeamIdentifier() -> String? {
        guard let executableURL = Bundle.main.executableURL,
              let identity = AppBundleSigningIdentityReader()
                .readSignedAccessIdentity(executableURL: executableURL),
              identity.applicationIdentifier.lowercased().contains("seal"),
              let separator = identity.applicationIdentifier.firstIndex(of: ".") else {
            return nil
        }
        let team = String(identity.applicationIdentifier[..<separator])
        guard !team.isEmpty, !team.contains("*"),
              team.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        return team
    }

    /// Delete every keychain item in one guest group. The group is owned
    /// by exactly one container (global allocation), so deleting by group
    /// cannot touch Seal's credentials or another guest's. Returns true
    /// only when every item class is confirmed empty afterwards.
    static func purge(teamIdentifier: String, suffix: Int) -> Bool {
        guard BoxContainerStore.keychainGroupRange.contains(suffix) else { return false }
        let group = groupName(teamIdentifier: teamIdentifier, suffix: suffix)
        let classes: [CFString] = [
            kSecClassGenericPassword,
            kSecClassInternetPassword,
            kSecClassCertificate,
            kSecClassKey,
            kSecClassIdentity
        ]
        for itemClass in classes {
            let query: [String: Any] = [
                kSecClass as String: itemClass,
                kSecAttrAccessGroup as String: group,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                return false
            }
        }
        return true
    }
}

struct BoxKeychainGroupRegistryStore {
    /// Box library root: the parent of every app directory.
    let root: URL
    private var url: URL { root.appendingPathComponent("KeychainGroupRegistry.json") }

    func load() throws -> BoxKeychainGroupRegistry {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return BoxKeychainGroupRegistry() }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= 256 * 1024 else {
            throw BoxContainerError.invalidIndex
        }
        return try JSONDecoder().decode(BoxKeychainGroupRegistry.self, from: Data(contentsOf: url))
    }

    func save(_ registry: BoxKeychainGroupRegistry) throws {
        try JSONEncoder().encode(registry).write(
            to: url,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}
