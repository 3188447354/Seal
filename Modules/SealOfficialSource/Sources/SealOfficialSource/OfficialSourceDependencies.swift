import Foundation

/// The host supplies a read-only device lookup. The feature has no access to
/// signing, installation, tunnel lifecycle, accounts, or pairing persistence.
public struct OfficialSourceDependencies: Sendable {
    public let initialCatalog: [OfficialSourceApplication]
    public let initialCategoryOrder: [String]
    public let restoreCachedCatalog: @MainActor @Sendable () async -> [OfficialSourceApplication]
    public let readDeviceIdentifier: @Sendable () async -> String?
    public let readCategoryOrder: @MainActor @Sendable () -> [String]
    public let service: (any OfficialSourceServing)?
    public let orderStore: (any OfficialSourceOrderStoring)?
    public let loadCatalog: @MainActor @Sendable (String?) async throws -> [OfficialSourceApplication]
    public let refreshCatalog: @MainActor @Sendable (String?) async throws -> [OfficialSourceApplication]
    public let scheduleExpiryReminder: @MainActor @Sendable (OfficialSourceEntitlement?) async -> Void
    public let readCachedEntitlement: @MainActor @Sendable (String) -> OfficialSourceEntitlement?
    public let saveCachedEntitlement: @MainActor @Sendable (String, OfficialSourceEntitlement?) -> Void

    public init(service: (any OfficialSourceServing)? = nil,
                orderStore: (any OfficialSourceOrderStoring)? = nil,
                initialCatalog: [OfficialSourceApplication] = [],
                initialCategoryOrder: [String] = [],
                restoreCachedCatalog: @escaping @MainActor @Sendable () async -> [OfficialSourceApplication] = { [] },
                loadCatalog: @escaping @MainActor @Sendable (String?) async throws -> [OfficialSourceApplication] = { _ in [] },
                refreshCatalog: (@MainActor @Sendable (String?) async throws -> [OfficialSourceApplication])? = nil,
                readCategoryOrder: @escaping @MainActor @Sendable () -> [String] = { [] },
                scheduleExpiryReminder: @escaping @MainActor @Sendable (OfficialSourceEntitlement?) async -> Void = { _ in },
                readCachedEntitlement: @escaping @MainActor @Sendable (String) -> OfficialSourceEntitlement? = { _ in nil },
                saveCachedEntitlement: @escaping @MainActor @Sendable (String, OfficialSourceEntitlement?) -> Void = { _, _ in },
                readDeviceIdentifier: @escaping @Sendable () async -> String?) {
        self.initialCatalog = initialCatalog
        self.initialCategoryOrder = initialCategoryOrder
        self.service = service
        self.orderStore = orderStore
        self.loadCatalog = loadCatalog
        self.refreshCatalog = refreshCatalog ?? loadCatalog
        self.restoreCachedCatalog = restoreCachedCatalog
        self.readCategoryOrder = readCategoryOrder
        self.scheduleExpiryReminder = scheduleExpiryReminder
        self.readCachedEntitlement = readCachedEntitlement
        self.saveCachedEntitlement = saveCachedEntitlement
        self.readDeviceIdentifier = readDeviceIdentifier
    }
}
