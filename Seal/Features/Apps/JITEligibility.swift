import Foundation

/// InstallationProxy returns the entitlements of the installed executable.
/// The profile is an allowance, and a pending IPA may not be installed yet.
enum JITEligibility {
    static let key = "get-task-allow"

    static func permission(in entitlements: [String: Any]?) -> Bool? {
        guard let entitlements else { return nil }
        guard let flag = entitlements[key] as? NSNumber else { return false }
        return flag == 1
    }

    static func allows(_ value: ProvisioningEntitlementValue?) -> Bool {
        value == .bool(true) || value == .integer(1)
    }

    static func isTarget(_ id: String, runningID: String? = Bundle.main.bundleIdentifier) -> Bool {
        !id.isEmpty && !id.contains(where: \.isWhitespace) &&
            id.lowercased() != runningID?.lowercased()
    }

    /// A same-version reinstall may change permissions even if its app identifier is unchanged.
    struct Install: Hashable, Sendable {
        let recordID: UUID
        let bundleID: String
        let version: String
        let build: String
        let installedAt: Date?
        let signedAt: Date?
        let profileID: String?
        let team: String?
        let certificate: String?

        init(_ app: AppRecord) {
            recordID = app.id
            bundleID = (app.mappedBundleIdentifier ?? app.originalBundleIdentifier)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            version = app.version
            build = app.buildNumber
            installedAt = app.lastInstalledAt
            signedAt = app.lastSignedAt
            profileID = app.provisioningProfileUUID
            team = app.signingTeamID
            certificate = app.certificateSerialNumber
        }

        func matches(_ record: AppRecord, requestedID: String) -> Bool {
            recordID == record.id && bundleID == requestedID && self == Install(record)
        }
    }

    static func canOffer(_ app: AppRecord, devicePermission: Bool? = nil, now: Date = Date()) -> Bool {
        permission(for: app, devicePermission: devicePermission, now: now) == true
    }

    // Unknown evidence hides discovery affordances. Keep it distinct from an explicit
    // denial when an existing LiveContainer session requests the verified host.
    static func permission(for app: AppRecord, devicePermission: Bool? = nil, now: Date = Date()) -> Bool? {
        let id = Install(app).bundleID
        guard app.belongsInInstalledList, !app.isSeal, app.replacesInstalledAppID == nil,
              isTarget(id) else { return false }
        let main = app.signingTargets.first { $0.bundleIdentifier.caseInsensitiveCompare(id) == .orderedSame }
        if let expires = main?.profileExpirationDate ?? app.provisioningProfileExpirationDate ?? app.expiryDate,
           expires <= now { return false }
        if let policy = main?.entitlements[key], !allows(policy) { return false }
        if let devicePermission { return devicePermission }
        guard let main else { return nil }
        if let team = app.signingTeamID, team.caseInsensitiveCompare(main.teamIdentifier) != .orderedSame { return false }
        guard let actual = main.signedPermissions else { return nil }
        return allows(actual[key])
    }
}
