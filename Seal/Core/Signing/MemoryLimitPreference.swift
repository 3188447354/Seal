import Foundation

/// Automatic uses the IPA's declared permissions. A change of mode requires a complete re-sign.
enum MemoryLimitPreference {
    enum Mode: Int, CaseIterable {
        case automatic, enabled, disabled

        var title: String {
            switch self {
            case .automatic: "自动"
            case .enabled: "开启"
            case .disabled: "关闭"
            }
        }
    }

    static let entitlement = "com.apple.developer.kernel.increased-memory-limit"
    static func key(_ identifier: String) -> String { "seal.signing.memory-limit." + identifier }
    static func mode(_ identifier: String) -> Int {
        let value = UserDefaults.standard.integer(forKey: key(identifier))
        return (0...2).contains(value) ? value : 0
    }

    /// Full signing is needed only when the requested main-app entitlement state differs
    /// from the state committed after the last successful install. Merely having a saved
    /// explicit choice must not turn every later renewal into a reinstall.
    static func requiresFullResign(for app: AppRecord) -> Bool {
        let requestedMode = mode(app.originalBundleIdentifier)
        guard let appliedMode = app.appliedMemoryLimitMode else {
            // Old records have no applied-state marker. Preserve profile-only renewals for
            // automatic mode; make one full signing pass for an explicit legacy override.
            return requestedMode != 0
        }
        return requestedMode != appliedMode
    }

    /// A successfully signed but not yet installed artifact has its own staged setting.
    /// It is safe to reuse only while that staged setting still matches the user's choice.
    static func cachedArtifactMatchesPreference(for app: AppRecord) -> Bool {
        let requestedMode = mode(app.originalBundleIdentifier)
        let stagedMode = app.pendingSignedSnapshot?.appliedMemoryLimitMode
            ?? app.appliedMemoryLimitMode
        guard let stagedMode else { return requestedMode == 0 }
        return requestedMode == stagedMode
    }

    static func appliedMode(for override: Bool?) -> Int {
        guard let override else { return 0 }
        return override ? 1 : 2
    }

    static func override(_ identifier: String) -> Bool? {
        switch mode(identifier) { case 1: true; case 2: false; default: nil }
    }

    /// Add only this permission, and only when it lets at least one retained extension share
    /// the main profile. The extension must explicitly request a boolean true entitlement.
    static func shouldEnableForSharing(
        manualOverride: Bool?,
        mainBundleID: String,
        entitlementsByBundleID: [String: Set<String>],
        entitlementValuesByBundleID: [String: [String: ProvisioningEntitlementValue]],
        expectedBundleIdentifiers: [String]
    ) -> Bool {
        guard manualOverride == nil,
              entitlementValuesByBundleID[mainBundleID]?[entitlement] != .bool(true),
              expectedBundleIdentifiers.contains(where: {
                  $0 != mainBundleID && entitlementValuesByBundleID[$0]?[entitlement] == .bool(true)
              }) else { return false }
        return AppExtensionProfileStrategy.sharedProfileBlockers(
            mainBundleID: mainBundleID,
            entitlementsByBundleID: entitlementsByBundleID,
            entitlementValuesByBundleID: entitlementValuesByBundleID,
            expectedBundleIdentifiers: expectedBundleIdentifiers
        ).contains {
            $0.entitlements == [entitlement]
                && entitlementValuesByBundleID[$0.extensionBundleID]?[entitlement] == .bool(true)
        }
    }
}
