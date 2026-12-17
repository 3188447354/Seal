import Combine
import CryptoKit
import Foundation
import Observation
import SealOfficialSource
import WebKit
import ZIPFoundation

enum SealOfficialSourceEndpoint {
    static let baseURL = URL(string: "https://apps.639745.xyz")!
    static let catalogURL = URL(string: "https://apps.639745.xyz/appstore")!
    static let sourceID = UUID(uuidString: "42BDF9B4-7790-49BD-9B50-A8FAA7E292C1")!
    static let redeemURL = baseURL.appending(path: "redeem")
    static let buyURL = baseURL.appending(path: "buy")

    static func matchesCatalog(_ url: URL?) -> Bool {
        url?.host?.lowercased() == catalogURL.host
            && url?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore"
    }
}

struct AppSourceDownloadProgress: Codable, Equatable, Sendable {
    let receivedBytes: Int64
    let expectedBytes: Int64

    var fractionCompleted: Double? {
        UpdateDownloadProgress.fraction(received: receivedBytes, total: expectedBytes)
    }

    var receivedText: String {
        ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
    }

    var expectedText: String? {
        guard expectedBytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: expectedBytes, countStyle: .file)
    }
}

enum AppSourceSigningAction: Equatable, Sendable {
    case configure
    case install
}

struct AppSourceListEntry: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceURL: String
    let name: String
    let iconURL: URL?
    let fallbackIconURL: URL?
    let applicationCount: Int

    init(_ source: AppSourceSubscription) {
        id = source.id
        sourceURL = source.sourceURL
        name = source.name
        iconURL = source.iconURL
        fallbackIconURL = source.apps.lazy.compactMap(\.iconURL).first
        applicationCount = source.apps.count
    }
}

struct AppSourceListCache: Codable, Sendable {
    struct Revision: Codable, Equatable, Sendable {
        let fileNumber: UInt64
        let bytes: UInt64
        let modifiedAt: Date

        init?(catalogURL: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: catalogURL.path),
                  let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let bytes = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modifiedAt = attributes[.modificationDate] as? Date else { return nil }
            self.fileNumber = fileNumber
            self.bytes = bytes
            self.modifiedAt = modifiedAt
        }
    }

    let revision: Revision
    let entries: [AppSourceListEntry]

    static func read(at url: URL, catalogURL: URL) -> [AppSourceListEntry]? {
        guard let current = Revision(catalogURL: catalogURL), let data = try? Data(contentsOf: url),
              data.count <= 1_048_576, let cache = try? JSONDecoder().decode(Self.self, from: data),
              cache.revision == current, Revision(catalogURL: catalogURL) == current else { return nil }
        return cache.entries
    }
}

private struct AppSourceHTTPValidator: Codable, Equatable, Sendable {
    var entityTag: String? = nil
    var lastModified: String? = nil
    var responseDigest: String? = nil
}

private struct AppSourceCatalogFetchResult {
    let document: AppSourceCatalogDocument?
    let notModified: Bool
    var officialRevision: String? = nil
    var isDeviceResponse: Bool = false
}

/// Redirect checks protect device IDs and source card codes from being forwarded
/// to another host or downgraded to HTTP. The stored origin is immutable; delegate
/// callbacks only read it, so the value is safe to share with URLSession.
private final class AppSourceOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let protectsDeviceData: Bool
    private let deviceCatalogPOST: URLRequest?
    private let blocksRedirects: Bool
    private let isGitHubAsset: Bool

    init(origin: URL, protectsDeviceData: Bool, deviceCatalogPOST: URLRequest?, blocksRedirects: Bool = false,
         isGitHubAsset: Bool = false) {
        host = origin.host?.lowercased() ?? ""
        port = origin.port ?? 443
        self.protectsDeviceData = protectsDeviceData
        self.deviceCatalogPOST = deviceCatalogPOST
        self.blocksRedirects = blocksRedirects
        self.isGitHubAsset = isGitHubAsset
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard !blocksRedirects, let destination = request.url else {
            completionHandler(nil)
            return
        }
        let scheme = destination.scheme?.lowercased()
        guard scheme == "https" || scheme == "http", destination.user == nil, destination.password == nil else {
            completionHandler(nil)
            return
        }
        if isGitHubAsset {
            guard let redirected = GitHubReleaseAppSource.redirectedAssetRequest(request) else {
                completionHandler(nil)
                return
            }
            completionHandler(redirected)
            return
        }
        if protectsDeviceData {
            guard scheme == "https", destination.host?.lowercased() == host,
                  (destination.port ?? 443) == port else {
                completionHandler(nil)
                return
            }
        }
        if !protectsDeviceData, request.httpMethod == "GET" {
            guard let target = AppSourceAddress.publicRedirect(from: response.url, to: destination) else {
                completionHandler(nil)
                return
            }
            var redirected = request
            redirected.url = target
            completionHandler(redirected)
            return
        }
        // Only an idempotent catalog lookup may keep its POST body across a
        // canonical trailing-slash redirect. Never replay a redemption form.
        if var catalog = deviceCatalogPOST, request.httpMethod != "POST",
           catalog.url != destination, AppSourcePublishedAccess.isSameHTTPSCatalog(catalog.url, destination) {
            catalog.url = destination
            completionHandler(catalog)
            return
        }
        // URLSession can preserve a POST body on 307/308. Only follow that
        // redirect for a read-only catalog lookup, never for a single-use card.
        if task.originalRequest?.httpMethod == "POST", deviceCatalogPOST == nil,
           request.httpMethod == "POST" {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

struct SourceDownloadRestore: Codable, Identifiable, Sendable {
    private static let io = DispatchQueue(label: "Seal.SourceDownloadRestore", qos: .utility)
    let url: URL
    let app: AppSourceApp
    let version: AppSourceVersion?
    let source: AppSourceSubscription
    var lastPhase: AppSourceDownloadStatus.Phase? = nil
    var lastError: String? = nil
    var localFileURL: URL? = nil
    var pausedProgress: AppSourceDownloadProgress? = nil
    var pluginKind: SourcePluginKind? = nil
    var websiteURL: URL? = nil
    var id: String { AppSourceDownloadStatus.key(app: app, source: source) }

    static func hasExpired(_ url: URL, now: Date) -> Bool {
        guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            return false
        }
        return now.timeIntervalSince(date) > 7 * 24 * 60 * 60
    }

    func verifiedLocalFile(restorableFile: URL?) -> URL? {
        let stored = localFileURL?.standardizedFileURL
        guard lastPhase == .ready, let stored, stored == restorableFile?.standardizedFileURL else { return nil }
        return stored
    }

    static var fileURL: URL {
        UpdateIPADownloader.Channel.source.directory.appending(path: "source-request.json")
    }

    static func fileURL(for id: String) -> URL {
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        return UpdateIPADownloader.Channel.source.directory.appending(path: "source-request-\(digest).json")
    }

    static func record(for id: String) -> SourceDownloadRestore? {
        io.sync {
            for url in [fileURL(for: id), fileURL] {
                if let data = try? Data(contentsOf: url),
                   let record = try? JSONDecoder().decode(Self.self, from: data), record.id == id {
                    return record
                }
            }
            return nil
        }
    }

    static func all() -> [SourceDownloadRestore] {
        io.sync { readRecords() }
    }

    private static func readRecords() -> [SourceDownloadRestore] {
        let directory = UpdateIPADownloader.Channel.source.directory
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let requestFiles = files.filter { $0.lastPathComponent.hasPrefix("source-request-") && $0.pathExtension == "json" }
        let records = (requestFiles + [fileURL]).compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
        }
        return Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { current, _ in current }).values.sorted { $0.id < $1.id }
    }

    func save() throws {
        try Self.io.sync { try write() }
    }

    func enqueueSave() {
        Self.io.async { try? write() }
    }

    private func write() throws {
        let url = Self.fileURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove() {
        Self.io.async { removeFiles() }
    }

    private func removeFiles() {
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        if let legacy = try? Data(contentsOf: Self.fileURL),
           let request = try? JSONDecoder().decode(Self.self, from: legacy), request.id == id {
            try? FileManager.default.removeItem(at: Self.fileURL)
        }
    }
}

struct AppSourceDownloadStatus: Equatable, Identifiable, Sendable {
    enum Phase: String, Codable, Equatable {
        case preparing, downloading, cancelling, paused, ready, needsAction, failed
    }

    let id: String
    let app: AppSourceApp
    let source: AppSourceSubscription
    let version: AppSourceVersion
    let downloadURL: URL
    var phase: Phase
    var progress: AppSourceDownloadProgress?
    var localURL: URL?
    var message: String?
    var pluginKind: SourcePluginKind? = nil
    var externalAction: AppSourceExternalAction? = nil

    /// A web handoff owns no download. A file already obtained from a website is still a real download.
    var isWebsiteOnly: Bool {
        Self.isWebsiteOnly(phase: phase, localURL: localURL, externalURL: externalAction?.url, version: version)
    }

    static func isWebsiteOnly(phase: Phase?, localURL: URL?, externalURL: URL?, version: AppSourceVersion?) -> Bool {
        guard localURL == nil, phase == .needsAction || phase == .failed else { return false }
        if let externalURL { return ["http", "https"].contains(externalURL.scheme?.lowercased() ?? "") }
        return version?.opensDownloadInBrowser == true
    }

    var locksVersion: Bool { phase != .failed && !isWebsiteOnly }

    /// Preserve the retry/refresh path for real failed downloads. Only a web
    /// handoff should be ignored entirely when switching to another release.
    func applicable(to selected: AppSourceVersion) -> Self? {
        isWebsiteOnly && version != selected ? nil : self
    }

    func matchesActionVersion(_ requested: AppSourceVersion) -> Bool {
        if isWebsiteOnly {
            // A feed can publish a web page and an IPA under the same version number.
            return version == requested
        }
        return version.matchesSelectedDownload(requested)
    }

    func displayed(for selected: AppSourceVersion?) -> Self? {
        guard !locksVersion, let selected else { return self }
        if !isWebsiteOnly, phase == .failed, case .website = selected.externalAction(relativeTo: source.url) {
            return nil
        }
        return matchesActionVersion(selected) ? self : nil
    }

    func localIPA(for requested: AppSourceVersion) -> URL? {
        guard phase == .ready, pluginKind == nil, let localURL, localURL.isFileURL,
              version.matchesSelectedDownload(requested) else { return nil }
        if let expected = requested.sha256, version.sha256?.caseInsensitiveCompare(expected) != .orderedSame {
            return nil
        }
        if requested.version == nil, requested.marketingVersion == nil, requested.buildVersion == nil,
           requested.sha256 == nil, requested.downloadURLString != version.downloadURLString {
            return nil
        }
        return localURL
    }

    static func key(app: AppSourceApp, source: AppSourceSubscription) -> String {
        let identity = app.bundleIdentifier?.lowercased() ?? app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(source.id.uuidString)|\(identity)|\(app.name.lowercased())"
    }

    func matches(app: AppSourceApp, source: AppSourceSubscription) -> Bool {
        id == Self.key(app: app, source: source)
    }
}

enum SourceCardRedemptionResult {
    case applied
    case appliedAwaitingRefresh
    case alreadyRedeemed
    case unchanged
}

enum AppSourceDownloadGroup: String, CaseIterable {
    case active = "正在下载"
    case paused = "已暂停"
    case ready = "已下载"
    case needsAction = "待继续"
    case failed = "下载失败"

    init(_ phase: AppSourceDownloadStatus.Phase) {
        switch phase {
        case .preparing, .downloading, .cancelling: self = .active
        case .paused: self = .paused
        case .ready: self = .ready
        case .needsAction: self = .needsAction
        case .failed: self = .failed
        }
    }
}


@MainActor
@Observable
private final class AppSourceDownloadRowState {
    var status: AppSourceDownloadStatus

    init(_ status: AppSourceDownloadStatus) {
        self.status = status
    }
}

@MainActor
@Observable
private final class AppSourceDownloads {
    private(set) var rows: [String: AppSourceDownloadRowState] = [:]
    private(set) var groups: [AppSourceDownloadGroup: [String]] = [:]
    var importingID: String?

    var snapshot: [String: AppSourceDownloadStatus] { rows.mapValues(\.status) }

    func set(_ status: AppSourceDownloadStatus) {
        if let row = rows[status.id] {
            let previous = row.status
            guard previous != status else { return }
            row.status = status
            guard AppSourceDownloadGroup(previous.phase) != AppSourceDownloadGroup(status.phase)
                    || previous.isWebsiteOnly != status.isWebsiteOnly
                    || previous.app.name != status.app.name else { return }
        } else {
            rows[status.id] = AppSourceDownloadRowState(status)
        }
        rebuildGroups()
    }

    func remove(_ id: String) {
        guard rows.removeValue(forKey: id) != nil else { return }
        rebuildGroups()
    }

    func restore(_ snapshot: [String: AppSourceDownloadStatus]) {
        // Preserve row identity for transfers that are still in progress.
        var updated = rows.filter { snapshot[$0.key] != nil }
        for (id, status) in snapshot {
            if let row = updated[id] {
                if row.status != status { row.status = status }
            } else {
                updated[id] = AppSourceDownloadRowState(status)
            }
        }
        if Set(rows.keys) != Set(updated.keys) { rows = updated }
        rebuildGroups()
    }

    private func rebuildGroups() {
        let sorted = rows.values.map(\.status).filter { !$0.isWebsiteOnly }.sorted {
            let order = $0.app.name.localizedStandardCompare($1.app.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        let updated = Dictionary(grouping: sorted) { AppSourceDownloadGroup($0.phase) }.mapValues { $0.map(\.id) }
        if groups != updated { groups = updated }
    }
}

@MainActor
final class AppSourcesViewModel: ObservableObject {
    @Published private(set) var sources: [AppSourceSubscription]
    @Published private(set) var sourceListEntries: [AppSourceListEntry] = []
    @Published private(set) var refreshingSourceIDs = Set<UUID>()
    private var sourceRefreshTasks: [UUID: (task: Task<Void, Error>, forceRefresh: Bool)] = [:]
    private struct DeviceCatalogLookup: Hashable {
        let url: URL
        let device: String
        let method: AppSourceFormat
    }
    private var alternateDeviceCatalogTasks: [DeviceCatalogLookup: Task<AppSourceCatalogFetchResult, Error>] = [:]
    // Keep high-frequency download updates scoped to the views that read them.
    private let downloads = AppSourceDownloads()
    private var sourceDownloadStatuses: [String: AppSourceDownloadStatus] { downloads.snapshot }
    var sourceDownloadCount: Int { downloads.groups.values.reduce(0) { $0 + $1.count } }
    var sourceDownloadGroups: [AppSourceDownloadGroup: [String]] { downloads.groups }

    func sourceDownloadStatus(id: String) -> AppSourceDownloadStatus? {
        downloads.rows[id]?.status
    }

    @Published private(set) var officialSource: AppSourceSubscription? {
        didSet {
            officialApplicationSnapshot = nil
            officialCatalogLookup = nil
            officialCatalogGeneration &+= 1
        }
    }
    private(set) var officialCatalogGeneration = 0
    private var officialCatalogLookup: [String: AppSourceApp]?
    private var officialApplicationSnapshot: [OfficialSourceApplication]?
    private var sourceWriteTask: Task<Void, Error>?
    private var sourceWriteID: UUID?
    private var validatorWriteTask: Task<Void, Never>?
    private var localCacheTask: Task<Void, Never>?
    private var loadedLocalCache = false
    private var officialPublicCacheTask: Task<Void, Never>?
    private var loadedOfficialPublicCache = false
    private var validatorLoadTask: Task<Void, Never>?
    private var loadedValidators = false
    private var sourceDownloadRestoreTask: Task<Void, Never>?
    private var sourceDownloadRestoreInvalidatedIDs = Set<String>()

    private var officialSourceDeviceIdentifier: String?
    private var hasLoadedOfficialSourceForDevice = false
    private var officialCatalogLocks: [Bool]?
    private var officialCatalogRevision: String?
    private var officialFetch: (id: UUID, device: String?, force: Bool, task: Task<[OfficialSourceApplication], Error>)?
    private var sourceHTTPValidators: [String: AppSourceHTTPValidator] = [:]
    private var canonicalCatalogRoutes: [URL: URL] = [:]

    private static let syncTimesKey = "seal.source.successful-confirmation-times.v1"
    @Published private var catalogSyncTimes = UserDefaults.standard.dictionary(
        forKey: AppSourcesViewModel.syncTimesKey
    ) as? [String: Date] ?? [:]

    func lastSuccessfulSync(for id: UUID, catalogDate: Date?) -> Date? {
        guard let confirmation = catalogSyncTimes[id.uuidString] else { return catalogDate }
        return catalogDate.map { max($0, confirmation) } ?? confirmation
    }

    private func recordUnchangedCatalogSync(for id: UUID) {
        catalogSyncTimes[id.uuidString] = Date()
        UserDefaults.standard.set(catalogSyncTimes, forKey: Self.syncTimesKey)
    }

    private var lastCatalogValidation: [UUID: (time: ContinuousClock.Instant, device: String?)] = [:]

    /// The cached directory is available immediately. Visits only request live data
    /// when the same device has not validated this source in the last minute.
    func refreshCatalogOnVisit(id: UUID) async throws {
        if id != SealOfficialSourceEndpoint.sourceID {
            await loadLocalCache()
            guard source(id: id) != nil else { return }
        }
        let device = await sourceIdentifier(official: id == SealOfficialSourceEndpoint.sourceID)
        if let last = lastCatalogValidation[id], last.device == device,
           last.time.duration(to: .now) < .seconds(60) { return }
        if id == SealOfficialSourceEndpoint.sourceID {
            _ = try await loadOfficialSource(deviceIdentifier: device)
        } else {
            try await refreshSource(id: id, forceRefresh: false)
        }
    }

    /// Restore the device-scoped cache before requesting the existing source catalog.
    func loadOfficialSource(
        deviceIdentifier: String?, forceRefresh: Bool = false, requiresNewRequest: Bool = false
    ) async throws -> [OfficialSourceApplication] {
        await restoreOfficialCatalogCache(deviceIdentifier: deviceIdentifier)
        while let inFlight = officialFetch {
            if !requiresNewRequest, inFlight.device == deviceIdentifier, inFlight.force || !forceRefresh {
                return try await inFlight.task.value
            }
            _ = try? await inFlight.task.value
            try Task.checkCancellation()
            if officialFetch?.id == inFlight.id { officialFetch = nil }
        }

        let id = UUID()
        let task = Task {
            try await fetchOfficialSource(deviceIdentifier: deviceIdentifier, forceRefresh: forceRefresh)
        }
        officialFetch = (id, deviceIdentifier, forceRefresh, task)
        defer { if officialFetch?.id == id { officialFetch = nil } }
        return try await task.value
    }

    private func fetchOfficialSource(deviceIdentifier: String?, forceRefresh: Bool) async throws -> [OfficialSourceApplication] {
        let url = SealOfficialSourceEndpoint.catalogURL
        let canReuseCurrentDeviceCatalog = !forceRefresh
            && hasLoadedOfficialSourceForDevice
            && officialSourceDeviceIdentifier == deviceIdentifier
        let fetch = try await fetchCatalog(
            from: url,
            format: .ningSi,
            deviceIdentifier: deviceIdentifier,
            conditional: canReuseCurrentDeviceCatalog,
            officialRevision: canReuseCurrentDeviceCatalog ? officialCatalogRevision : nil
        )
        guard var document = fetch.document else {
            guard fetch.notModified, canReuseCurrentDeviceCatalog else {
                throw AppSourceFailure.invalidCatalog
            }
            lastCatalogValidation[SealOfficialSourceEndpoint.sourceID] = (.now, deviceIdentifier)
            recordUnchangedCatalogSync(for: SealOfficialSourceEndpoint.sourceID)
            return cachedOfficialApplications
        }
        if let deviceIdentifier, !fetch.isDeviceResponse,
           officialSourceDeviceIdentifier == deviceIdentifier,
           officialSource?.deviceAuthorizationStatus != nil {
            throw AppSourceFailure.sourceUnavailable
        }
        let originalDocument = document
        let catalogEntries = await Task.detached(priority: .userInitiated) {
            originalDocument.resolvingIconURLs(relativeTo: url)
        }.value
        if let deviceIdentifier, !deviceIdentifier.isEmpty, fetch.isDeviceResponse {
            document.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: true)
        }
        let deviceDocument = document
        let apps = await Task.detached(priority: .userInitiated) {
            deviceDocument.resolvingIconURLs(relativeTo: url)
        }.value
        let source = AppSourceSubscription(
            id: SealOfficialSourceEndpoint.sourceID, sourceURL: url.absoluteString, name: document.name,
            subtitle: document.subtitle, sourceDescription: document.sourceDescription,
            iconURLString: document.resolvingSourceIconURL(relativeTo: url),
            purchaseURLString: (document.resolvingPurchaseURL(relativeTo: url) ?? SealOfficialSourceEndpoint.redeemURL.absoluteString),
            sourceFormat: .ningSi, supportsInAppCardRedemption: true, categoryOrder: document.categoryOrder,
            apps: apps, news: document.resolvedNews(relativeTo: url),
            updatedAt: Date(), publishedMembershipTerm: fetch.isDeviceResponse ? document.deviceMembershipTerm : nil,
            cardUnlockURLString: document.resolvingCardUnlockURL(relativeTo: url),
            cardRedemptionUsesQuery: document.cardRedemptionUsesQuery)
        officialCatalogLocks = catalogEntries.map(\.isLocked)
        officialCatalogRevision = fetch.officialRevision
        officialSourceDeviceIdentifier = deviceIdentifier
        hasLoadedOfficialSourceForDevice = true
        officialSource = source
        lastCatalogValidation[SealOfficialSourceEndpoint.sourceID] = (.now, deviceIdentifier)
        // 缓存源返回的原始收费标记，避免把旧的设备授权当作缓存权限。
        if let cacheURL = officialCatalogCacheURL {
            do {
                try await Task.detached(priority: .utility) {
                    var metadata = source
                    metadata.apps = catalogEntries.map { $0.publicOfficialMetadata(relativeTo: url) }
                    metadata.publishedMembershipTerm = nil
                    metadata.news = metadata.news?.filter { $0.identifier?.hasSuffix(".news.device") != true }
                    try Self.writeCatalogCache(metadata, to: cacheURL)
                }.value
            } catch {
                await diagnostic("官方源目录缓存保存失败：\((error as NSError).domain)/\((error as NSError).code)")
            }
        }
        // 另存一份带设备签名下载链接的授权目录：设备绑定 + 服务端短时效签名 URL，
        // 仅用于「获取」时免刷新直连；下载端点仍会校验签名与设备授权，过期即回落刷新。
        if let authorizedURL = officialAuthorizedCatalogURL, let deviceKey = Self.catalogDeviceKey(deviceIdentifier),
           fetch.isDeviceResponse {
            do {
                let snapshot = AuthorizedOfficialCatalog(deviceKey: deviceKey,
                    revision: fetch.officialRevision, savedAt: Date(),
                    locks: officialCatalogLocks ?? [], source: source)
                try await Task.detached(priority: .utility) {
                    try Self.writeCatalogCache(snapshot, to: authorizedURL)
                }.value
            } catch {
                await diagnostic("官方源授权目录缓存保存失败：\((error as NSError).domain)/\((error as NSError).code)")
            }
        }
        return cachedOfficialApplications
    }

    /// Reuse only a live response for this device and an unexpired server URL.
    /// The download endpoint still validates the signature and device grant.
    func readyOfficialDownload(matching previous: AppSourceApp, version requested: AppSourceVersion,
                               deviceIdentifier: String?, now: Date = Date())
        -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion)? {
        guard officialSourceDeviceIdentifier == deviceIdentifier,
              let source = officialSource else { return nil }
        return officialDownload(in: source, matching: previous, version: requested, now: now)
    }

    /// 从磁盘上「带设备签名链接」的授权目录缓存直接恢复下载地址（获取免刷新直连）。
    /// 校验设备一致、所选版本与链接时效。已有本设备的目录时优先尊重现有授权状态；
    /// 冷启动缓存未命中时返回 nil，
    /// 调用方回落到完整目录刷新。下载端点仍会校验签名与设备授权。
    func cachedAuthorizedOfficialDownload(matching previous: AppSourceApp, version requested: AppSourceVersion,
                                          deviceIdentifier: String?, now: Date = Date())
        async -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion)? {
        guard !hasLoadedOfficialSourceForDevice else { return nil }
        let catalog = await readAuthorizedOfficialCatalog()
        guard !hasLoadedOfficialSourceForDevice, officialFetch == nil, let catalog,
              catalog.matches(deviceIdentifier),
              catalog.source.url == SealOfficialSourceEndpoint.catalogURL,
              let hit = officialDownload(in: catalog.source, matching: previous, version: requested, now: now)
        else { return nil }
        applyAuthorizedOfficialCatalog(catalog, deviceIdentifier: deviceIdentifier)
        return hit
    }

    private func officialDownload(in source: AppSourceSubscription, matching previous: AppSourceApp,
                                  version requested: AppSourceVersion, now: Date)
        -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion)? {
        guard let match = try? source.resolveAcquisition(for: previous, version: requested, allowsExternalActions: false),
              match.version.matchesRelease(requested),
              requested.sha256 == nil || requested.sha256?.lowercased() == match.version.sha256?.lowercased(),
              AppSourcePackageTransport.allows(match.url),
              AppSourcePackageTransport.isUnexpired(match.url, now: now) else { return nil }
        return (source, match.app, match.version)
    }

    private var officialCatalogEntries: [(id: String, app: AppSourceApp)] {
        var occurrences: [String: Int] = [:]
        return (officialSource?.apps ?? []).map { app in
            let key = app.bundleIdentifier.flatMap { $0.isEmpty ? nil : "bundle:\($0)" } ?? "name:\(app.name)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            return ("\(key)#\(occurrence)", app)
        }
    }

    func officialCatalogApp(id: String) -> AppSourceApp? {
        if let officialCatalogLookup { return officialCatalogLookup[id] }
        let lookup = Dictionary(uniqueKeysWithValues: officialCatalogEntries.map { ($0.id, $0.app) })
        officialCatalogLookup = lookup
        return lookup[id]
    }

    var cachedOfficialApplications: [OfficialSourceApplication] {
        if let officialApplicationSnapshot { return officialApplicationSnapshot }
        let dateParser = SourceFeedDateParser()
        let applications = officialCatalogEntries.enumerated().map { index, entry in
            let app = entry.app
            let locked = hasLoadedOfficialSourceForDevice ? app.isLocked
                : (officialCatalogLocks.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? app.isLocked)
            let canFetchOnDemand = !hasLoadedOfficialSourceForDevice && !locked && app.selectedVersion != nil
            return OfficialSourceApplication(id: entry.id, name: app.name,
                version: app.selectedVersion?.version ?? "", detail: app.localizedDescription ?? "",
                iconURL: app.iconURL, locked: locked,
                downloadable: !locked && (canFetchOnDemand || app.hasSourceDownloadAccess),
                category: appSourceCategoryDisplayName(app.category, sourceFormat: .ningSi),
                updatedAt: app.selectedVersion?.date.flatMap(dateParser.date(from:)))
        }
        officialApplicationSnapshot = applications
        return applications
    }

    var cachedOfficialCategoryOrder: [String] {
        officialSource?.categoryOrder ?? []
    }

    var isRefreshing: Bool { refreshingSourceIDs.isEmpty == false }

    private let validatorURL: URL?
    private let fileManager = FileManager.default
    private let persistenceURL: URL?
    private let sourceListCacheURL: URL?
    private let officialCatalogCacheURL: URL?
    private let officialAuthorizedCatalogURL: URL?
    private let installChannel: (any InstallChannel)?
    private let diagnostic: @MainActor @Sendable (String) async -> Void
    private var activeDownloadIDs = Set<UUID>()
    private var sourceDownloadTasks: [String: Task<Void, Never>] = [:]
    private var sourceDownloadRunIDs: [String: UUID] = [:]
    private var sourceDownloadPreparationIDs: [String: UUID] = [:]
    private var signingSourceDownloadID: String?
    private var sourceSigningAction: AppSourceSigningAction?
    @Published private(set) var readySourceSigningDownloadID: String?
    private(set) var importingSourceDownloadID: String? {
        get { downloads.importingID }
        set { downloads.importingID = newValue }
    }

    init(installChannel: (any InstallChannel)? = nil, cacheDirectory: URL? = nil,
         diagnostic: @escaping @MainActor @Sendable (String) async -> Void = { _ in }) {
        self.installChannel = installChannel
        self.diagnostic = diagnostic
        let supportDirectory = cacheDirectory ?? fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?.appending(path: "Seal", directoryHint: .isDirectory)
        persistenceURL = supportDirectory?.appending(path: "AppSources.json")
        sourceListCacheURL = supportDirectory?.appending(path: "AppSourceList.json")
        officialCatalogCacheURL = supportDirectory?.appending(path: "OfficialSourceCatalog.json")
        officialAuthorizedCatalogURL = supportDirectory?.appending(path: "OfficialSourceCatalog-Authorized.json")
        validatorURL = supportDirectory?.appending(path: "SourceHTTPValidators.json")
        sources = []
    }

    /// The subscription list and cross-source search share the same local catalog.
    /// Restoring it never waits for pairing or official-source authorization.
    func loadLocalCache() async {
        guard !loadedLocalCache else { return }
        if let localCacheTask {
            await localCacheTask.value
            return
        }
        let persistenceURL = persistenceURL
        let listURL = sourceListCacheURL
        let task = Task {
            let preview = await Task.detached(priority: .userInitiated) {
                guard let persistenceURL, let listURL else { return nil as [AppSourceListEntry]? }
                return AppSourceListCache.read(at: listURL, catalogURL: persistenceURL)
            }.value
            if let preview { sourceListEntries = preview }

            let snapshot = await Task.detached(priority: .utility) { () -> (sources: [AppSourceSubscription], entries: [AppSourceListEntry]) in
                guard let persistenceURL else { return ([], []) }
                let revision = AppSourceListCache.Revision(catalogURL: persistenceURL)
                guard let data = try? Data(contentsOf: persistenceURL),
                      let catalogs = try? JSONDecoder().decode([AppSourceSubscription].self, from: data) else {
                    return ([], [])
                }
                let sources = catalogs.filter { !SealOfficialSourceEndpoint.matchesCatalog($0.url) }
                let entries = sources.map(AppSourceListEntry.init)
                if preview != entries, let listURL, let revision,
                   AppSourceListCache.Revision(catalogURL: persistenceURL) == revision {
                    try? Self.writeCatalogCache(AppSourceListCache(revision: revision, entries: entries), to: listURL)
                }
                return (sources: sources, entries: entries)
            }.value
            if !snapshot.sources.isEmpty { sources = snapshot.sources }
            if sourceListEntries != snapshot.entries { sourceListEntries = snapshot.entries }
            loadedLocalCache = true
            localCacheTask = nil
        }
        localCacheTask = task
        await task.value
    }

    func loadOfficialPublicCache() async {
        guard !loadedOfficialPublicCache else { return }
        if let officialPublicCacheTask {
            await officialPublicCacheTask.value
            return
        }
        let cacheURL = officialCatalogCacheURL
        let task = Task {
            let saved = await Task.detached(priority: .utility) { () -> AppSourceSubscription? in
                guard let cacheURL, let data = try? Data(contentsOf: cacheURL),
                      data.count <= 10 * 1_024 * 1_024,
                      var catalog = try? JSONDecoder().decode(AppSourceSubscription.self, from: data),
                      catalog.url == SealOfficialSourceEndpoint.catalogURL else { return nil }
                catalog.apps = catalog.apps.map { $0.publicOfficialMetadata(relativeTo: SealOfficialSourceEndpoint.catalogURL) }
                catalog.publishedMembershipTerm = nil
                let publicNews = catalog.news?.filter { $0.identifier?.hasSuffix(".news.device") != true }
                catalog.news = publicNews
                return catalog
            }.value
            if officialSource == nil, let saved { officialSource = saved }
            loadedOfficialPublicCache = true
            officialPublicCacheTask = nil
        }
        officialPublicCacheTask = task
        await task.value
    }

    func restoreOfficialCatalogCache(deviceIdentifier: String?) async {
        await loadOfficialPublicCache()
        guard let deviceIdentifier, !hasLoadedOfficialSourceForDevice, officialFetch == nil else { return }
        let saved = await readAuthorizedOfficialCatalog()
        guard !hasLoadedOfficialSourceForDevice, officialFetch == nil, let saved,
              saved.matches(deviceIdentifier), saved.source.url == SealOfficialSourceEndpoint.catalogURL,
              saved.source.cardMembershipTerm.map({ AppSourcePublishedAccess.membershipIsActive($0) }) == true
        else { return }
        applyAuthorizedOfficialCatalog(saved, deviceIdentifier: deviceIdentifier)
    }

    private func readAuthorizedOfficialCatalog() async -> AuthorizedOfficialCatalog? {
        guard let url = officialAuthorizedCatalogURL else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> AuthorizedOfficialCatalog? in
            guard let data = try? Data(contentsOf: url), data.count <= 10 * 1_024 * 1_024 else { return nil }
            return try? JSONDecoder().decode(AuthorizedOfficialCatalog.self, from: data)
        }.value
    }

    private func applyAuthorizedOfficialCatalog(_ catalog: AuthorizedOfficialCatalog, deviceIdentifier: String?) {
        officialCatalogLocks = catalog.locks
        officialCatalogRevision = catalog.revision
        officialSourceDeviceIdentifier = deviceIdentifier
        hasLoadedOfficialSourceForDevice = true
        officialSource = catalog.source
    }

    private func loadCatalogValidators() async {
        guard !loadedValidators else { return }
        if let validatorLoadTask {
            await validatorLoadTask.value
            return
        }
        let url = validatorURL
        let task = Task {
            sourceHTTPValidators = await Task.detached(priority: .utility) { () -> [String: AppSourceHTTPValidator] in
                guard let url, let data = try? Data(contentsOf: url), data.count <= 1_048_576 else { return [:] }
                return (try? JSONDecoder().decode([String: AppSourceHTTPValidator].self, from: data)) ?? [:]
            }.value
            loadedValidators = true
            validatorLoadTask = nil
        }
        validatorLoadTask = task
        await task.value
    }

    func source(id: UUID) -> AppSourceSubscription? {
        if id == SealOfficialSourceEndpoint.sourceID { return officialSource }
        return sources.first { $0.id == id }
    }

    func addSource(_ rawValue: String) async throws -> AppSourceSubscription {
        await loadLocalCache()
        guard let url = AppSourceAddress.subscription(rawValue) else {
            throw AppSourceFailure.invalidURL
        }
        let provider = AppSourceProvider(catalogURL: url)
        guard !hasSubscribed(to: rawValue) else {
            throw AppSourceFailure.duplicate
        }

        let deviceIdentifier = GitHubReleaseAppSource(url: url) == nil ? await pairedSourceUDID() : nil
        let preferredFormat = provider?.lookupFormat ?? Self.inferredSourceFormat(for: url)
        let (primary, effectiveFormat) = try await fetchSubscriptionCatalog(
            from: url, format: preferredFormat, deviceIdentifier: deviceIdentifier, conditional: false
        )
        guard var document = primary.document else { throw AppSourceFailure.invalidCatalog }
        if let format = Self.inferredSourceFormat(for: url) { document.sourceFormat = format }
        if !primary.isDeviceResponse || (provider == nil && !Self.requiresDeviceIdentifier(for: effectiveFormat)) {
            document = try await catalogApplyingDeviceUnlock(
                from: url, document: document, deviceIdentifier: deviceIdentifier,
                receivedDeviceQuery: primary.isDeviceResponse,
                postDoesNotIdentifyDevice: Self.requiresDeviceIdentifier(for: preferredFormat) && effectiveFormat == .altStore
            )
        }
        if primary.isDeviceResponse, effectiveFormat != preferredFormat {
            document.deviceLookupUsesQuery = effectiveFormat == .altStore
        }
        if deviceIdentifier.map(document.confirmsDevice) == true || document.receivedDeviceCatalog {
            document = try await reconcileDeviceCatalogAccess(document, url: url)
        }
        let source = AppSourceSubscription(
            id: UUID(),
            sourceURL: url.absoluteString,
            name: document.name.isEmpty ? (url.host ?? "我的应用源") : document.name,
            subtitle: document.subtitle,
            sourceDescription: document.sourceDescription,
            iconURLString: document.resolvingSourceIconURL(relativeTo: url),
            headerURLString: document.resolvingHeaderURL(relativeTo: url),
            websiteURLString: document.resolvingWebsiteURL(relativeTo: url),
            patreonURLString: document.resolvingPatreonURL(relativeTo: url),
            purchaseURLString: document.resolvingPurchaseURL(relativeTo: url),
            tintColor: document.tintColor,
            sourceFormat: document.sourceFormat,
            supportsInAppCardRedemption: document.supportsInAppCardRedemption,
            webRedemptionURLString: document.resolvingWebRedemptionURL(relativeTo: url),
            fediUsername: document.fediUsername,
            nsfw: document.nsfw,
            featuredAppIDs: document.featuredAppIDs,
            categoryOrder: document.categoryOrder,
            apps: document.resolvingIconURLs(relativeTo: url),
            news: document.resolvedNews(relativeTo: url),
            updatedAt: Date(),
            publishedMembershipTerm: document.publishedMembershipTerm,
            cardUnlockURLString: document.resolvingCardUnlockURL(relativeTo: url),
            cardRedemptionUsesQuery: document.cardRedemptionUsesQuery,
            deviceLookupUsesQuery: document.deviceLookupUsesQuery,
            hasDeviceCatalogGrants: document.deviceCatalogGrantCount > 0 ? true : nil,
            catalogDeviceKey: (primary.isDeviceResponse || document.receivedDeviceCatalog)
                ? Self.catalogDeviceKey(deviceIdentifier) : nil
        )

        try Task.checkCancellation()
        try await commitSources { sources in
            guard !sources.contains(where: {
                $0.sourceURL == source.sourceURL || AppSourcePublishedAccess.isSameHTTPSCatalog($0.url, url)
            }) else {
                throw AppSourceFailure.duplicate
            }
            sources.append(source)
            return true
        }
        lastCatalogValidation[source.id] = (.now, deviceIdentifier)
        return source
    }

    func hasSubscribed(to address: String) -> Bool {
        guard let url = AppSourceAddress.subscription(address) else { return false }
        return SealOfficialSourceEndpoint.matchesCatalog(url) || sources.contains {
            $0.sourceURL == url.absoluteString || AppSourcePublishedAccess.isSameHTTPSCatalog($0.url, url)
        }
    }

    // A standalone binding is never included in a third-party catalog request.
    func officialDeviceIdentifier() async -> String? {
        await SealDeviceIdentity.current(channel: installChannel)
    }

    func sourceIdentifier(official: Bool) async -> String? {
        if official { return await officialDeviceIdentifier() }
        return await pairedSourceUDID()
    }

    func pairedSourceUDID() async -> String? {
        await installChannel?.storedDeviceIdentifier()
    }

    func refreshSource(id: UUID, forceRefresh: Bool = true) async throws {
        if id != SealOfficialSourceEndpoint.sourceID { await loadLocalCache() }
        while let running = sourceRefreshTasks[id] {
            try await running.task.value
            try Task.checkCancellation()
            if !forceRefresh || running.forceRefresh { return }
        }
        guard refreshingSourceIDs.insert(id).inserted else { throw AppSourceFailure.sourceBusy }
        let task = Task {
            defer {
                sourceRefreshTasks[id] = nil
                refreshingSourceIDs.remove(id)
            }
            try await performCatalogRefresh(id: id, forceRefresh: forceRefresh)
        }
        sourceRefreshTasks[id] = (task, forceRefresh)
        try await task.value
        try Task.checkCancellation()
    }

    private func performCatalogRefresh(id: UUID, forceRefresh: Bool) async throws {
        if id == SealOfficialSourceEndpoint.sourceID {
            _ = try await loadOfficialSource(deviceIdentifier: await officialDeviceIdentifier(), forceRefresh: forceRefresh)
            return
        }
        guard let sourceIndex = sources.firstIndex(where: { $0.id == id }) else { return }
        guard let url = sources[sourceIndex].url else { throw AppSourceFailure.invalidURL }

        let previous = sources[sourceIndex]
        let provider = AppSourceProvider(catalogURL: url)
        let requestedFormat: AppSourceFormat? = previous.deviceLookupUsesQuery.map { $0 ? .altStore : .ningSi }
            ?? provider?.lookupFormat
            ?? (previous.isKukaSource ? .kuka : previous.sourceFormat)
        let deviceIdentifier = await pairedSourceUDID()
        let (response, effectiveFormat) = try await fetchSubscriptionCatalog(
            from: url, format: requestedFormat, deviceIdentifier: deviceIdentifier,
            conditional: !forceRefresh && requestedFormat != nil
                && lastCatalogValidation[id].map { $0.device == deviceIdentifier } == true,
            knownDeviceCatalog: previous.deviceLookupUsesQuery != nil || previous.hasDeviceCatalogGrants == true
        )
        var fetch = response
        var usedQueryFallback = Self.requiresDeviceIdentifier(for: requestedFormat) && effectiveFormat == .altStore
        var postDoesNotIdentifyDevice = usedQueryFallback
        if Self.requiresDeviceIdentifier(for: effectiveFormat),
           fetch.document?.explicitlyAnonymousDevice == true, let deviceIdentifier,
           let query = try? await fetchCatalog(from: url, format: .altStore, deviceIdentifier: deviceIdentifier),
           query.document?.confirmsDevice(deviceIdentifier) == true {
            fetch = query
            usedQueryFallback = true
            postDoesNotIdentifyDevice = true
        }
        try Task.checkCancellation()
        if deviceIdentifier?.isEmpty == false, !fetch.isDeviceResponse, !fetch.notModified,
           let publicCatalog = fetch.document {
            let updated = try await catalogApplyingDeviceUnlock(
                from: url, document: publicCatalog, deviceIdentifier: deviceIdentifier, receivedDeviceQuery: false
            )
            if (previous.hasDeviceCatalogGrants == true
                    || previous.cardMembershipTerm.map { AppSourcePublishedAccess.membershipIsActive($0) } == true),
               !updated.receivedDeviceCatalog {
                throw AppSourceFailure.sourceUnavailable
            }
            fetch = AppSourceCatalogFetchResult(document: updated, notModified: false,
                isDeviceResponse: updated.receivedDeviceCatalog)
        }
        guard var document = fetch.document else {
            guard fetch.notModified else { throw AppSourceFailure.invalidCatalog }
            lastCatalogValidation[id] = (.now, deviceIdentifier)
            recordUnchangedCatalogSync(for: id)
            await diagnostic("应用源目录未变化：host=\(url.host ?? "unknown")，跳过解析与本地写入")
            return
        }
        if usedQueryFallback, fetch.isDeviceResponse {
            document = try await catalogApplyingDeviceUnlock(
                from: url, document: document, deviceIdentifier: deviceIdentifier, receivedDeviceQuery: true,
                postDoesNotIdentifyDevice: postDoesNotIdentifyDevice
            )
            document.deviceLookupUsesQuery = true
        } else if fetch.isDeviceResponse, Self.requiresDeviceIdentifier(for: effectiveFormat),
                  !Self.requiresDeviceIdentifier(for: requestedFormat) {
            document.deviceLookupUsesQuery = false
        } else if fetch.isDeviceResponse, provider == nil, !Self.requiresDeviceIdentifier(for: effectiveFormat),
                  previous.deviceLookupUsesQuery != true {
            document = try await catalogApplyingDeviceUnlock(
                from: url, document: document, deviceIdentifier: deviceIdentifier,
                receivedDeviceQuery: fetch.isDeviceResponse
            )
        }
        if fetch.isDeviceResponse {
            document = try await reconcileDeviceCatalogAccess(document, url: url)
            let status = document.deviceMembershipTerm
            let state = if let status, AppSourcePublishedAccess.membershipIsActive(status) {
                "有效"
            } else if let value = AppSourcePublishedAccess.cardMembershipText(status) {
                value == "已到期" ? "已到期" : "未确认有效"
            } else if document.deviceCatalogGrantCount > 0 {
                "已解锁（设备目录确认）"
            } else {
                "未识别"
            }
            await diagnostic("应用源设备授权：host=\(url.host ?? "unknown")，会员状态=\(state)")
        }
        do {
            try await applyCatalog(document, to: id, url: url,
                                   catalogDeviceKey: (fetch.isDeviceResponse || document.receivedDeviceCatalog)
                                       ? Self.catalogDeviceKey(deviceIdentifier) : nil)
            lastCatalogValidation[id] = (.now, deviceIdentifier)
        } catch {
            for method in ["GET", "POST"] {
                sourceHTTPValidators.removeValue(forKey: Self.validatorKey(for: url, deviceIdentifier: deviceIdentifier,
                                                                         method: method))
            }
            sourceHTTPValidators.removeValue(forKey: Self.validatorKey(for: url, deviceIdentifier: nil, method: "GET"))
            persistHTTPValidators()
            throw error
        }
    }

    private func redeemOfficialSource(
        code: String, deviceIdentifier: String, application: AppSourceApp?
    ) async throws -> SourceCardRedemptionResult {
        let before: AppSourceSubscription?
        do {
            _ = try await loadOfficialSource(deviceIdentifier: deviceIdentifier, forceRefresh: true, requiresNewRequest: true)
            before = officialSourceDeviceIdentifier == deviceIdentifier ? officialSource : nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            before = nil
        }
        let response = try await submitCardForm(
            to: SealOfficialSourceEndpoint.redeemURL,
            fields: ["card_key": code, "device_id": deviceIdentifier]
        )
        guard let html = String(data: response.data, encoding: .utf8) else {
            throw AppSourceFailure.invalidUnlockResponse
        }

        let messages = AppSourcePublishedAccess.redemptionAlerts(in: html)
        let alreadyRedeemed = messages.contains { AppSourcePublishedAccess.reportsAlreadyRedeemed($0.text) }
        if !alreadyRedeemed, let error = messages.first(where: { $0.kind == "error" }) {
            throw AppSourceFailure.unlockRejected(error.text.isEmpty ? nil : error.text)
        }
        let acknowledged = messages.contains { $0.kind == "success" }
        do {
            _ = try await loadOfficialSource(deviceIdentifier: deviceIdentifier, forceRefresh: true, requiresNewRequest: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if alreadyRedeemed { return .alreadyRedeemed }
            if acknowledged { return .appliedAwaitingRefresh }
            throw error
        }
        let current = officialSourceDeviceIdentifier == deviceIdentifier ? officialSource : nil
        let unlocked = Self.didUnlockApps(in: current?.apps ?? [], previously: before?.apps ?? [], application: application)
        if unlocked { return .applied }
        if alreadyRedeemed { return .alreadyRedeemed }

        guard acknowledged else { throw AppSourceFailure.unlockNotApplied }
        if application != nil { return .appliedAwaitingRefresh }
        if let oldTerm = AppSourcePublishedAccess.membershipTerm(in: before?.announcement),
           let newTerm = AppSourcePublishedAccess.membershipTerm(in: current?.announcement) {
            if AppSourcePublishedAccess.membershipWasExtended(from: oldTerm, to: newTerm) { return .applied }
            if oldTerm == newTerm { return .unchanged }
        }
        return .appliedAwaitingRefresh
    }

    func redeemSourceCard(
        id: UUID, cardCode: String, application: AppSourceApp?
    ) async throws -> SourceCardRedemptionResult {
        guard let source = source(id: id), let url = source.url, url.scheme == "https" else {
            throw AppSourceFailure.invalidURL
        }
        let provider = AppSourceProvider(catalogURL: url)
        let endpoint = id == SealOfficialSourceEndpoint.sourceID
            ? SealOfficialSourceEndpoint.redeemURL : source.cardUnlockEndpoint(for: application)
        guard let endpoint else {
            throw AppSourceFailure.unsupportedUnlockProtocol
        }
        let code = cardCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.isEmpty == false, code.utf8.count <= 256 else {
            throw AppSourceFailure.invalidUnlockCode
        }
        guard let deviceIdentifier = await sourceIdentifier(official: id == SealOfficialSourceEndpoint.sourceID),
              deviceIdentifier.isEmpty == false else {
            throw AppSourceFailure.deviceNotPaired
        }

        guard refreshingSourceIDs.contains(id) == false else {
            throw AppSourceFailure.sourceBusy
        }
        refreshingSourceIDs.insert(id)
        defer { refreshingSourceIDs.remove(id) }

        if id == SealOfficialSourceEndpoint.sourceID {
            return try await redeemOfficialSource(code: code, deviceIdentifier: deviceIdentifier, application: application)
        }

        var redemptionUsesQuery = source.cardRedemptionUsesQuery ?? provider?.redemptionUsesQuery
        var deviceLookupUsesQuery = source.deviceLookupUsesQuery
        if redemptionUsesQuery == nil, AppSourcePublishedAccess.isSameHTTPSCatalog(endpoint, url),
           let query = try? await fetchCatalog(from: url, format: .altStore, deviceIdentifier: deviceIdentifier),
           let catalog = query.document, query.isDeviceResponse {
            let resolved = try await catalogApplyingDeviceUnlock(
                from: url, document: catalog, deviceIdentifier: deviceIdentifier, receivedDeviceQuery: true
            )
            redemptionUsesQuery = resolved.cardRedemptionUsesQuery
            deviceLookupUsesQuery = resolved.deviceLookupUsesQuery ?? deviceLookupUsesQuery
        }
        try Task.checkCancellation()
        let response = try await submitCardForm(
            to: canonicalCatalogRoutes[endpoint] ?? endpoint,
            fields: ["udid": deviceIdentifier, "code": code],
            usesQuery: redemptionUsesQuery ?? false
        )
        let payload = try? JSONDecoder().decode(AppSourceUnlockResponse.self, from: response.data)
        let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let alreadyRedeemed = AppSourcePublishedAccess.reportsAlreadyRedeemed(message)
        let explicitlyRejected = !alreadyRedeemed && (payload?.ok == false
            || ["卡密不存在", "解锁码不存在", "卡密无效", "解锁码无效", "卡密已过期", "解锁码已过期"]
                .contains(where: { message.contains($0) }))
        let normalizedMessage = message.lowercased()
        let successMessages = ["ok", "success", "解锁成功", "兑换成功", "续费成功", "授权成功"]
        let acknowledged = !explicitlyRejected && (payload?.ok == true
            || (payload?.code == 0 && successMessages.contains(where: { normalizedMessage.hasPrefix($0) })))

        // 有些源（如 Seal 官方源）把兑换和取源合并成同一次请求：兑换成功时直接
        // 返回目录而不是 ok 回执。这里先按设备重新取源，再以目录为准判断解锁是否
        // 真的落地，避免“提示卡密未通过、刷新后又已解锁”。
        let lookupFormat = deviceLookupUsesQuery.map { $0 ? .altStore : .ningSi }
            ?? provider?.lookupFormat
            ?? .ningSi
        let fetchedCatalog: AppSourceCatalogFetchResult
        do {
            do {
                fetchedCatalog = try await fetchCatalog(from: url, format: lookupFormat,
                                                         deviceIdentifier: deviceIdentifier)
            } catch let failure as AppSourceFailure where Self.requiresDeviceIdentifier(for: lookupFormat)
                && failure.rejectsCatalogMethod {
                fetchedCatalog = try await fetchCatalog(from: url, format: .altStore, deviceIdentifier: deviceIdentifier)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if alreadyRedeemed { return .alreadyRedeemed }
            if acknowledged { return .appliedAwaitingRefresh }
            if message.isEmpty, !explicitlyRejected { throw AppSourceFailure.invalidUnlockResponse }
            throw AppSourceFailure.unlockRejected(message.isEmpty ? nil : message)
        }
        guard fetchedCatalog.isDeviceResponse, var document = fetchedCatalog.document,
              let current = self.source(id: id) else {
            if alreadyRedeemed { return .alreadyRedeemed }
            if acknowledged { return .appliedAwaitingRefresh }
            throw AppSourceFailure.unlockRejected(message.isEmpty ? nil : message)
        }
        document = try await reconcileDeviceCatalogAccess(document, url: url)
        let revisedApps = document.resolvingIconURLs(relativeTo: url)
        let didUnlockCatalogEntry = Self.didUnlockApps(in: revisedApps, previously: current.apps, application: application)
        let didUnlockAnyEntry = didUnlockCatalogEntry || Self.didUnlockApps(in: revisedApps, previously: current.apps)
            || (current.hasDeviceCatalogGrants != true && document.deviceCatalogGrantCount > 0)
        let oldTerm = current.cardMembershipTerm
        let newTerm = document.deviceMembershipTerm
        let didExtendMembership = if let oldTerm, let newTerm {
            AppSourcePublishedAccess.membershipWasExtended(from: oldTerm, to: newTerm)
        } else {
            newTerm.map { AppSourcePublishedAccess.membershipIsActive($0) } ?? false
        }
        guard didUnlockAnyEntry || didExtendMembership || acknowledged || alreadyRedeemed else {
            throw AppSourceFailure.unlockRejected(message.isEmpty ? nil : message)
        }

        document.apps = revisedApps
        document.purchaseURLString = document.purchaseURLString ?? current.purchaseURLString
        document.webRedemptionURLString = document.webRedemptionURLString ?? current.webRedemptionURLString
        document.cardUnlockURLString = document.cardUnlockURLString ?? current.cardUnlockURLString
        document.cardRedemptionUsesQuery = document.cardRedemptionUsesQuery ?? redemptionUsesQuery
        document.deviceLookupUsesQuery = document.deviceLookupUsesQuery ?? deviceLookupUsesQuery
        do {
            try await applyCatalog(document, to: id, url: url,
                                   catalogDeviceKey: Self.catalogDeviceKey(deviceIdentifier))
        } catch {
            // The provider already accepted this card. A local write failure must
            // not prompt the user to submit a potentially single-use code again.
            return .appliedAwaitingRefresh
        }
        lastCatalogValidation[id] = (.now, deviceIdentifier)
        if didUnlockCatalogEntry || (application == nil && (didUnlockAnyEntry || didExtendMembership)) { return .applied }
        if explicitlyRejected { throw AppSourceFailure.unlockRejected(message.isEmpty ? nil : message) }
        if alreadyRedeemed { return .alreadyRedeemed }
        if application == nil, let oldTerm, let newTerm, oldTerm == newTerm { return .unchanged }
        return .appliedAwaitingRefresh
    }

    func removeSource(id: UUID) async throws {
        lastCatalogValidation.removeValue(forKey: id)
        try await commitSources { sources in
            guard let index = sources.firstIndex(where: { $0.id == id }) else { return false }
            sources.remove(at: index)
            return true
        }
        if catalogSyncTimes.removeValue(forKey: id.uuidString) != nil {
            UserDefaults.standard.set(catalogSyncTimes, forKey: Self.syncTimesKey)
        }
    }

    func moveSource(id: UUID, offset: Int) async throws {
        try await commitSources { sources in
            guard let index = sources.firstIndex(where: { $0.id == id }),
                  sources.indices.contains(index + offset) else { return false }
            sources.swapAt(index, index + offset)
            return true
        }
    }

    fileprivate nonisolated static func catalogDeviceKey(_ device: String?) -> String? {
        guard let device, !device.isEmpty else { return nil }
        return SHA256.hash(data: Data(device.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func applyCatalog(_ document: AppSourceCatalogDocument, to id: UUID, url: URL,
                              catalogDeviceKey: String?) async throws {
        try await commitSources { sources in
            guard let index = sources.firstIndex(where: { $0.id == id }) else { return false }
            var source = sources[index]
            source.name = document.name.isEmpty ? (url.host ?? source.name) : document.name
            source.subtitle = document.subtitle
            source.sourceDescription = document.sourceDescription
            let confirmedTerm = catalogDeviceKey == nil ? nil : document.deviceMembershipTerm
            let hasUnspecifiedMembership = AppSourcePublishedAccess.cardMembershipText(confirmedTerm) == nil
                || AppSourcePublishedAccess.isAnonymousMembershipStatus(confirmedTerm)
            let sameDevice = catalogDeviceKey != nil && source.catalogDeviceKey == catalogDeviceKey
            let preserveMembership = sameDevice && hasUnspecifiedMembership && source.deviceAuthorizationStatus != nil
            if !preserveMembership {
                source.publishedMembershipTerm = confirmedTerm ?? document.publishedMembershipTerm
            }
            source.catalogDeviceKey = catalogDeviceKey
            source.hasDeviceCatalogGrants = document.deviceCatalogGrantCount > 0
                || (preserveMembership && source.hasDeviceCatalogGrants == true) ? true : nil
            source.iconURLString = document.resolvingSourceIconURL(relativeTo: url)
            source.headerURLString = document.resolvingHeaderURL(relativeTo: url)
            source.websiteURLString = document.resolvingWebsiteURL(relativeTo: url)
            source.patreonURLString = document.resolvingPatreonURL(relativeTo: url)
            source.purchaseURLString = document.resolvingPurchaseURL(relativeTo: url)
            source.tintColor = document.tintColor
            source.sourceFormat = document.sourceFormat
            source.supportsInAppCardRedemption = document.supportsInAppCardRedemption
            source.webRedemptionURLString = document.resolvingWebRedemptionURL(relativeTo: url)
            source.cardUnlockURLString = document.resolvingCardUnlockURL(relativeTo: url)
            source.cardRedemptionUsesQuery = document.cardRedemptionUsesQuery ?? source.cardRedemptionUsesQuery
            source.deviceLookupUsesQuery = document.deviceLookupUsesQuery ?? source.deviceLookupUsesQuery
            source.fediUsername = document.fediUsername
            source.nsfw = document.nsfw
            source.featuredAppIDs = document.featuredAppIDs
            source.categoryOrder = document.categoryOrder
            let apps = document.resolvingIconURLs(relativeTo: url)
            if preserveMembership {
                let previouslyGranted = Dictionary(grouping: source.apps.filter { !$0.isLocked && $0.requiresDeviceDownload },
                                                   by: \.sourceAccessIdentity)
                source.apps = apps.map { entry in
                    guard let previous = entry.matchingSourceEntry(in: previouslyGranted[entry.sourceAccessIdentity] ?? []) else {
                        return entry
                    }
                    return entry.retainingDeviceGrant(from: previous)
                }
            } else {
                source.apps = apps
            }
            source.news = document.resolvedNews(relativeTo: url)
            source.updatedAt = Date()
            sources[index] = source
            return true
        }
    }

    // Serialize the complete read-modify-write with the UI publication. Taking the
    // snapshot before waiting would let concurrent edits overwrite one another.
    private func commitSources(
        _ update: @escaping @Sendable (inout [AppSourceSubscription]) throws -> Bool
    ) async throws {
        await loadLocalCache()
        try Task.checkCancellation()
        guard let persistenceURL else { throw AppSourceFailure.couldNotSave }
        let listURL = sourceListCacheURL
        let previous = sourceWriteTask
        let id = UUID()
        let task = Task {
            _ = try? await previous?.value
            let current = sources
            let updated = try await Task.detached(priority: .userInitiated) { () -> ([AppSourceSubscription], [AppSourceListEntry])? in
                var snapshot = current
                guard try update(&snapshot) else { return nil }
                do {
                    try Self.writeCatalogCache(snapshot, to: persistenceURL)
                } catch {
                    throw AppSourceFailure.couldNotSave
                }
                let entries = snapshot.map(AppSourceListEntry.init)
                if let listURL { Self.cacheSourceList(entries, at: listURL, catalogURL: persistenceURL) }
                return (snapshot, entries)
            }.value
            if let (snapshot, entries) = updated {
                sources = snapshot
                if sourceListEntries != entries { sourceListEntries = entries }
            }
        }
        sourceWriteTask = task
        sourceWriteID = id
        defer {
            if sourceWriteID == id {
                sourceWriteTask = nil
                sourceWriteID = nil
            }
        }
        try await task.value
    }

    func restoreSourceDownloadStatus() async {
        if let sourceDownloadRestoreTask {
            await sourceDownloadRestoreTask.value
            return
        }
        let activeIDs = Set(sourceDownloadTasks.keys).union(
            sourceDownloadStatuses.values.filter { $0.phase == .preparing || $0.phase == .cancelling }.map(\.id)
        )
        let task = Task {
            defer {
                sourceDownloadRestoreTask = nil
                sourceDownloadRestoreInvalidatedIDs.removeAll()
            }
            let downloader = UpdateIPADownloader(channel: .source)
            let activeURLs = await downloader.activeSourceDownloadURLs()
            let snapshot = await Task.detached(priority: .utility) {
                Self.readSourceDownloadSnapshot(excluding: activeIDs, activeURLs: activeURLs)
            }.value
            let protectedIDs = activeIDs.union(sourceDownloadRestoreInvalidatedIDs)
                .union(importingSourceDownloadID.map { [$0] } ?? [])
            // Old versions saved web pages as pending transfers. Remove only their JSON,
            // never discard a file or a live URLSession task with a shared URL.
            for request in snapshot.webPages where !protectedIDs.contains(request.id) {
                request.remove()
            }
            for request in snapshot.expired where !protectedIDs.contains(request.id) {
                let hasOtherOwner = snapshot.records.contains { $0.downloadURL == request.url }
                    || sourceDownloadStatuses.values.contains { $0.id != request.id && $0.downloadURL == request.url }
                if !hasOtherOwner { downloader.discardDownload(for: request.url) }
                request.remove()
            }
            var restored = sourceDownloadStatuses.filter { protectedIDs.contains($0.key) }
            for var status in snapshot.records where !protectedIDs.contains(status.id) {
                if status.phase == .paused, let previous = sourceDownloadStatus(id: status.id),
                   previous.downloadURL == status.downloadURL {
                    status.progress = previous.progress ?? status.progress
                }
                restored[status.id] = status
            }
            if restored != sourceDownloadStatuses { downloads.restore(restored) }
            for status in snapshot.records where !protectedIDs.contains(status.id) {
                if status.phase == .downloading {
                    startSourceDownload(status.version, app: status.app, from: status.source,
                                        restoredURL: status.downloadURL, reattaching: true)
                } else if status.phase == .paused, activeURLs.contains(status.downloadURL) {
                    downloader.pauseDownload(for: status.downloadURL)
                }
            }
        }
        sourceDownloadRestoreTask = task
        await task.value
    }

    private nonisolated static func readSourceDownloadSnapshot(excluding activeIDs: Set<String>, activeURLs: Set<URL>)
        -> (records: [AppSourceDownloadStatus], expired: [SourceDownloadRestore], webPages: [SourceDownloadRestore]) {
        let downloader = UpdateIPADownloader(channel: .source)
        let now = Date()
        var records: [AppSourceDownloadStatus] = []
        var expired: [SourceDownloadRestore] = []
        var webPages: [SourceDownloadRestore] = []
        for request in SourceDownloadRestore.all() where !activeIDs.contains(request.id) {
            let waitingForAction = request.lastPhase == .needsAction
            if AppSourceDownloadStatus.isWebsiteOnly(phase: request.lastPhase, localURL: request.localFileURL,
                                                    externalURL: request.websiteURL, version: request.version) {
                webPages.append(request)
                continue
            }
            let downloaded = waitingForAction ? nil : downloader.restorableFileURL(for: request.url)
            let active = !waitingForAction && activeURLs.contains(request.url)
            if request.lastPhase == .cancelling || request.version == nil
                || (!active && (SourceDownloadRestore.hasExpired(SourceDownloadRestore.fileURL(for: request.id), now: now)
                    || downloaded.map { SourceDownloadRestore.hasExpired($0, now: now) } == true)) {
                expired.append(request)
                continue
            }
            guard let version = request.version else { continue }
            let verifiedFile = request.verifiedLocalFile(restorableFile: downloaded)
            let phase: AppSourceDownloadStatus.Phase
            if verifiedFile != nil {
                phase = .ready
            } else if active && request.lastPhase == .paused {
                phase = .paused
            } else if active || (downloaded != nil && request.lastPhase != .failed) {
                // Reattach to the system task or validate its recovered file before offering Import.
                phase = .downloading
            } else if request.lastPhase == .needsAction, request.websiteURL != nil {
                phase = .needsAction
            } else if request.lastPhase == .paused {
                phase = .paused
            } else {
                phase = .failed
            }
            let bytes = verifiedFile.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }.map(Int64.init)
            records.append(AppSourceDownloadStatus(
                id: request.id, app: request.app, source: request.source, version: version,
                downloadURL: request.url, phase: phase,
                progress: bytes.map { .init(receivedBytes: $0, expectedBytes: $0) }
                    ?? (phase == .paused ? request.pausedProgress : nil),
                localURL: verifiedFile,
                message: phase == .failed ? (request.lastError ?? "下载中断，可重试") : nil,
                pluginKind: verifiedFile != nil ? request.pluginKind : nil,
                externalAction: (phase == .failed || phase == .needsAction)
                    ? request.websiteURL.flatMap {
                        AppSourceExternalAction.legacyBrowserDownload($0.absoluteString, relativeTo: nil)
                            ?? AppSourceExternalAction.resolve($0.absoluteString, website: true)
                    }
                    : nil
            ))
        }
        var owners: [URL: String] = [:]
        for record in records where record.phase == .ready || record.phase == .paused || record.phase == .downloading {
            if owners[record.downloadURL] == nil { owners[record.downloadURL] = record.id }
        }
        for index in records.indices {
            let record = records[index]
            if let owner = owners[record.downloadURL], owner != record.id,
               record.phase != .failed, record.phase != .needsAction {
                records[index].phase = .failed
                records[index].localURL = nil
                records[index].progress = nil
                records[index].message = "这个下载链接已在下载中心的另一项中使用。"
            }
        }
        return (records, expired, webPages)
    }

    var hasReadySourceDownloads: Bool {
        sourceDownloadStatuses.values.contains { $0.phase == .ready && $0.localURL != nil && $0.pluginKind == nil }
    }

    private struct ExternalDownloadReturn {
        let token: UUID
        let source: AppSourceSubscription
        let app: AppSourceApp
        let version: AppSourceVersion
        let deadline: ContinuousClock.Instant
        var leftSeal = false
    }

    private var externalDownloadReturn: ExternalDownloadReturn?

    func recordExternalDownloadOpened(
        app: AppSourceApp, version: AppSourceVersion, source: AppSourceSubscription
    ) -> UUID {
        let token = UUID()
        externalDownloadReturn = ExternalDownloadReturn(
            token: token, source: sourceMetadata(source), app: app.metadataWithoutDownloadLinks,
            version: version, deadline: .now + .seconds(600)
        )
        return token
    }

    func cancelExternalDownloadReturn(_ token: UUID) {
        if externalDownloadReturn?.token == token { externalDownloadReturn = nil }
    }

    func externalDownloadDidLeaveSeal() {
        externalDownloadReturn?.leftSeal = true
    }

    func resumeExternalDownloadOnReturn() async {
        guard let pending = externalDownloadReturn, pending.leftSeal else { return }
        externalDownloadReturn?.leftSeal = false
        defer { cancelExternalDownloadReturn(pending.token) }
        guard ContinuousClock.now < pending.deadline else { return }
        let id = AppSourceDownloadStatus.key(app: pending.app, source: pending.source)
        do {
            try await refreshSource(id: pending.source.id)
        } catch is CancellationError {
            return
        } catch {
            await diagnostic("应用源返回后未能刷新目录，保留原下载状态：host=\(pending.source.url?.host ?? "unknown")")
            return
        }
        guard externalDownloadReturn?.token == pending.token,
              let current = source(id: pending.source.id),
              let resolved = try? current.resolveDownload(for: pending.app, version: pending.version),
              sourceDownloadStatus(id: id).map({ $0.phase == .failed || $0.phase == .needsAction }) ?? true else { return }
        startSourceDownload(resolved.version, app: pending.app, from: current)
    }

    func sourceDownloadStatus(for app: AppSourceApp, from source: AppSourceSubscription) -> AppSourceDownloadStatus? {
        sourceDownloadStatus(id: AppSourceDownloadStatus.key(app: app, source: source))
    }

    func canRequestSourceDownload(for app: AppSourceApp, from source: AppSourceSubscription) -> Bool {
        if source.shouldResolveMemberDownload(for: app) { return true }
        guard !app.isLocked, app.selectedVersion != nil else { return false }
        return SealOfficialSourceEndpoint.matchesCatalog(source.url)
            || AppSourcePackageTransport.isIOSQMCatalog(source.url)
            || app.requiresDeviceDownload || source.hasDeviceCatalogGrants == true
            || source.deviceLookupUsesQuery != nil
    }

    private func needsCatalogDownload(for app: AppSourceApp, version: AppSourceVersion, from source: AppSourceSubscription) -> Bool {
        if canRequestSourceDownload(for: app, from: source) { return true }
        guard !app.isLocked, let origin = source.url, let url = version.packageURL(relativeTo: origin) else { return false }
        return AppSourcePackageTransport.isPublishedPlaceholderAddress(url)
            || !AppSourcePackageTransport.isUnexpired(url, now: .now)
    }

    /// The source list, app details and download center act on the same row.
    /// A row keeps its chosen release until it is imported or removed.
    func performSourceDownloadAction(
        app: AppSourceApp, version: AppSourceVersion, source: AppSourceSubscription,
        onAccessRequired: ((AppSourceDownloadStatus) -> Void)? = nil
    ) -> AppSourceDownloadStatus? {
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        let status = sourceDownloadStatus(id: id)?.applicable(to: version)
        switch status?.phase {
        case .preparing, .cancelling: break
        case .downloading: pauseSourceDownload(id: id)
        case .paused: resumeSourceDownload(id: id)
        case .ready: return status
        case .needsAction, .failed:
            if !app.isLocked, let action = version.externalAction(relativeTo: source.url) {
                showSourceDownloadAction(action, version: version, app: app, source: source, onAccessRequired: onAccessRequired)
            } else if let status, status.externalAction != nil,
                      status.matchesActionVersion(version), let onAccessRequired {
                onAccessRequired(status)
            } else {
                requestCatalogDownload(version, app: app, from: source, onAccessRequired: onAccessRequired)
            }
        case nil:
            if !app.isLocked, let action = version.externalAction(relativeTo: source.url) {
                showSourceDownloadAction(action, version: version, app: app, source: source, onAccessRequired: onAccessRequired)
            } else if needsCatalogDownload(for: app, version: version, from: source) {
                requestCatalogDownload(version, app: app, from: source, onAccessRequired: onAccessRequired)
            } else {
                startSourceDownload(version, app: app, from: source, onAccessRequired: onAccessRequired)
            }
        }
        return nil
    }

    func prepareSourceDownloadForSigning(
        app: AppSourceApp, version: AppSourceVersion, source: AppSourceSubscription, action: AppSourceSigningAction
    ) -> String? {
        guard !app.advertisesPlugin(version: version),
              version.externalAction(relativeTo: source.url) == nil,
              !app.isLocked || canRequestSourceDownload(for: app, from: source) else {
            return "这个版本无法直接在 Seal 内下载并签名。"
        }
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        guard signingSourceDownloadID == nil || signingSourceDownloadID == id else {
            return "正在准备另一项签名。"
        }
        let status = sourceDownloadStatus(id: id)?.applicable(to: version)
        if status?.phase == .needsAction { return "请先完成下载页操作，再继续签名。" }
        if let status, !status.version.matchesRelease(version)
            || (status.version.downloadURLString != nil && version.downloadURLString != nil
                && status.version.downloadURLString != version.downloadURLString) {
            return "下载中心已有这个应用的其他版本。"
        }
        guard status?.phase != .cancelling, status?.pluginKind == nil else {
            return "这个下载当前无法送去签名。"
        }
        signingSourceDownloadID = id
        sourceSigningAction = action
        switch status?.phase {
        case .ready: readySourceSigningDownloadID = id
        case .preparing, .downloading: break
        case .cancelling, .needsAction: break
        case .paused, .failed, nil:
            _ = performSourceDownloadAction(app: app, version: version, source: source)
        }
        return nil
    }

    func takeReadySourceSigningDownload() -> (String, AppSourceSigningAction)? {
        guard let id = readySourceSigningDownloadID, let action = sourceSigningAction,
              importingSourceDownloadID == nil else { return nil }
        readySourceSigningDownloadID = nil
        signingSourceDownloadID = nil
        sourceSigningAction = nil
        return (id, action)
    }

    private func updateSourceSigningDownload(_ status: AppSourceDownloadStatus) {
        guard signingSourceDownloadID == status.id else { return }
        if status.phase == .ready, status.pluginKind == nil {
            readySourceSigningDownloadID = status.id
        } else if status.phase == .failed || status.phase == .needsAction || status.phase == .cancelling || status.phase == .ready {
            signingSourceDownloadID = nil
            sourceSigningAction = nil
            readySourceSigningDownloadID = nil
        }
    }

    private func startSourceDownload(
        _ version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription,
        restoredURL: URL? = nil, reattaching: Bool = false, retriedAfterTransferFailure: Bool = false,
        onAccessRequired: ((AppSourceDownloadStatus) -> Void)? = nil
    ) {
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        guard let baseURL = source.url,
              let downloadURL = restoredURL ?? version.packageURL(relativeTo: baseURL) else {
            if let baseURL = source.url {
                setSourceDownloadStatus(.init(
                    id: id, app: app.metadataWithoutDownloadLinks, source: sourceMetadata(source), version: version,
                    downloadURL: baseURL, phase: .failed, progress: nil, localURL: nil,
                    message: AppSourceFailure.invalidDownloadURL.localizedDescription
                ))
            }
            return
        }
        if sourceDownloadTasks[id] != nil {
            if sourceDownloadStatus(id: id)?.phase == .paused { resumeSourceDownload(id: id) }
            return
        }
        if let status = sourceDownloadStatus(id: id), status.phase == .ready || status.phase == .cancelling
            || (status.phase == .downloading && !reattaching) {
            return
        }
        // The background session identifies an IPA by its request URL. Keep a single
        // owner so another row cannot replace its continuation or delete its file.
        if sourceDownloadStatuses.values.contains(where: {
            $0.id != id && $0.downloadURL == downloadURL && ![.failed, .preparing, .needsAction].contains($0.phase)
        }) {
            setSourceDownloadStatus(.init(
                id: id, app: app.metadataWithoutDownloadLinks, source: sourceMetadata(source), version: version,
                downloadURL: downloadURL, phase: .failed, progress: nil, localURL: nil,
                message: "这个下载链接已在下载中心的另一项中使用。"
            ))
            return
        }

        let previousProgress = sourceDownloadStatus(id: id).flatMap {
            $0.phase == .paused && $0.downloadURL == downloadURL ? $0.progress : nil
        }
        let status = AppSourceDownloadStatus(
            id: id, app: app.metadataWithoutDownloadLinks, source: sourceMetadata(source), version: version,
            downloadURL: downloadURL, phase: .downloading,
            progress: previousProgress ?? AppSourceDownloadProgress(receivedBytes: 0, expectedBytes: version.size ?? -1),
            localURL: nil, message: nil
        )
        setSourceDownloadStatus(status)
        let runID = UUID()
        sourceDownloadRunIDs[id] = runID
        let task = Task { [weak self] in
            guard let self, self.sourceDownloadRunIDs[id] == runID else { return }
            defer {
                if self.sourceDownloadRunIDs[id] == runID {
                    self.sourceDownloadRunIDs[id] = nil
                    self.sourceDownloadTasks[id] = nil
                }
            }
            do {
                let package = try await self.download(
                    version, at: downloadURL, from: source, app: app
                ) { [weak self] progress in
                    guard let self, self.sourceDownloadRunIDs[id] == runID,
                          self.sourceDownloadStatus(id: id)?.phase == .downloading else { return }
                    self.updateSourceDownloadStatus(id) { $0.progress = progress }
                }
                guard self.sourceDownloadRunIDs[id] == runID else { return }
                self.updateSourceDownloadStatus(id) {
                    $0.phase = .ready
                    $0.localURL = package.url
                    $0.pluginKind = package.pluginKind
                    $0.message = nil
                }
            } catch {
                guard self.sourceDownloadRunIDs[id] == runID,
                      self.sourceDownloadStatus(id: id)?.phase != .paused else { return }
                let failure = error as? AppSourceFailure
                let reason: String
                if let failure {
                    reason = failure.localizedDescription
                } else if let transfer = error as? UpdateDownloadError {
                    if case .transport(let cause) = transfer {
                        let transport = cause as NSError
                        reason = "\(transport.domain)/\(transport.code)"
                    } else {
                        reason = transfer.localizedDescription
                    }
                } else {
                    let fileError = error as NSError
                    reason = "\(fileError.domain)/\(fileError.code)"
                }
                await self.diagnostic(
                    "应用源下载失败：host=\(baseURL.host ?? "unknown")，文件主机=\(downloadURL.host ?? "unknown")，原因=\(reason)"
                )
                guard self.sourceDownloadRunIDs[id] == runID,
                      self.sourceDownloadStatus(id: id)?.phase == .downloading else { return }
                if !retriedAfterTransferFailure, !Task.isCancelled, failure?.shouldRefreshDownloadLink == true {
                    self.sourceDownloadRunIDs[id] = nil
                    self.sourceDownloadTasks[id] = nil
                    self.updateSourceDownloadStatus(id, retryingTransfer: true) { $0.phase = .failed }
                    self.requestCatalogDownload(version, app: app, from: source,
                                                rejectedPlaceholderURL: failure?.isPlaceholder == true ? downloadURL : nil,
                                                afterTransferFailure: true, onAccessRequired: onAccessRequired)
                    return
                }
                if let url = (error as? SourceDownloadWebResponse)?.externalURL {
                    self.showSourceDownloadAction(.website(url), version: version, app: app, source: source,
                                                  onAccessRequired: onAccessRequired)
                    return
                }
                if downloadURL.scheme == "https", Self.canTryPublishedHTTPAddress(after: error),
                   let action = AppSourceExternalAction.legacyBrowserDownload(version.downloadURLString, relativeTo: baseURL) {
                    self.showSourceDownloadAction(action, version: version, app: app, source: source,
                                                  onAccessRequired: onAccessRequired)
                    return
                }
                let message = error is CancellationError ? "下载中断，可重试" : error.localizedDescription
                self.updateSourceDownloadStatus(id) { status in
                    status.phase = .failed
                    status.message = message
                }
            }
        }
        sourceDownloadTasks[id] = task
    }

    private static func canTryPublishedHTTPAddress(after error: Error) -> Bool {
        let transportError: Error
        if case UpdateDownloadError.transport(let underlying) = error {
            transportError = underlying
        } else {
            transportError = error
        }
        guard let code = (transportError as? URLError)?.code else { return false }
        return [.secureConnectionFailed, .cannotConnectToHost, .appTransportSecurityRequiresSecureConnection].contains(code)
    }

    func pauseSourceDownload(id: String) {
        guard let status = sourceDownloadStatus(id: id), status.phase == .downloading else { return }
        updateSourceDownloadStatus(id) { $0.phase = .paused }
        if GitHubReleaseAppSource.isAPIOrigin(status.downloadURL) {
            sourceDownloadRunIDs[id] = nil
            sourceDownloadTasks.removeValue(forKey: id)?.cancel()
            return
        }
        UpdateIPADownloader(channel: .source).pauseDownload(for: status.downloadURL)
    }

    func resumeSourceDownload(id: String) {
        guard let status = sourceDownloadStatus(id: id), status.phase == .paused else { return }
        if sourceDownloadTasks[id] != nil {
            updateSourceDownloadStatus(id) { $0.phase = .downloading }
        } else {
            startSourceDownload(status.version, app: status.app, from: status.source, restoredURL: status.downloadURL)
        }
        if sourceDownloadStatus(id: id)?.phase == .downloading {
            UpdateIPADownloader(channel: .source).resumeDownload(for: status.downloadURL)
        }
    }

    func retrySourceDownload(id: String, onAccessRequired: ((AppSourceDownloadStatus) -> Void)? = nil) {
        guard let status = sourceDownloadStatus(id: id), status.phase == .failed else { return }
        _ = performSourceDownloadAction(app: status.app, version: status.version, source: status.source,
                                        onAccessRequired: onAccessRequired)
    }

    private func localSourceIPA(
        for version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription
    ) -> URL? {
        guard let status = sourceDownloadStatus(for: app, from: source) else { return nil }
        return localSourceIPA(for: version, app: app, status: status)
    }

    private func localSourceIPA(
        for version: AppSourceVersion, app: AppSourceApp, status: AppSourceDownloadStatus
    ) -> URL? {
        guard let file = status.localIPA(for: version) else { return nil }
        // Multiple assets can share version/build metadata in one catalog.
        let candidates = app.compatibleVersions.filter { $0.matchesSelectedDownload(version) }
        if candidates.count > 1, status.version.downloadURLString != version.downloadURLString,
           version.sha256 == nil { return nil }
        return file
    }

    private func findLocalSourceIPA(
        for version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription
    ) async throws -> URL? {
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        if let live = sourceDownloadStatus(id: id) {
            return localSourceIPA(for: version, app: app, status: live)
        }
        let saved = await Task.detached(priority: .userInitiated) { () -> AppSourceDownloadStatus? in
            let now = Date()
            guard let request = SourceDownloadRestore.record(for: id), request.lastPhase == .ready,
                  request.pluginKind == nil, let savedVersion = request.version,
                  !SourceDownloadRestore.hasExpired(SourceDownloadRestore.fileURL(for: id), now: now),
                  let verified = request.verifiedLocalFile(
                    restorableFile: UpdateIPADownloader(channel: .source).restorableFileURL(for: request.url)),
                  !SourceDownloadRestore.hasExpired(verified, now: now)
            else { return nil }
            return AppSourceDownloadStatus(id: id, app: request.app, source: request.source, version: savedVersion,
                downloadURL: request.url, phase: .ready, progress: nil, localURL: verified, message: nil)
        }.value
        try Task.checkCancellation()
        if let live = sourceDownloadStatus(id: id) {
            return localSourceIPA(for: version, app: app, status: live)
        }
        guard !sourceDownloadRestoreInvalidatedIDs.contains(id), let saved else { return nil }
        return localSourceIPA(for: version, app: app, status: saved)
    }

    /// Return a verified local IPA, or attach the export to the normal download row.
    /// A nil result means that the presenter should wait for the next phase.
    func prepareSourceIPAExport(
        _ version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription, start: Bool
    ) async throws -> URL? {
        guard source.url != nil, !app.advertisesPlugin(version: version) else { throw AppSourceFailure.invalidPackage }
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        if start { await sourceDownloadRestoreTask?.value }
        try Task.checkCancellation()
        if let file = try await findLocalSourceIPA(for: version, app: app, from: source) {
            if FileManager.default.fileExists(atPath: file.path) { return file }
            guard start, version.externalAction(relativeTo: source.url) == nil,
                  sourceDownloadStatus(id: id)?.externalAction == nil else {
                throw LiveContainerIPAExport.Failure.fileMissing
            }
            // The OS may evict a cached file while the download center is still open.
            downloads.remove(id)
        }
        let status = sourceDownloadStatus(id: id)?.applicable(to: version)
        guard status?.pluginKind == nil, version.externalAction(relativeTo: source.url) == nil,
              status?.externalAction == nil else { throw AppSourceFailure.invalidPackage }
        switch status?.phase {
        case .ready: throw AppSourceFailure.ambiguousDownloadVersion
        case .cancelling: throw CancellationError()
        case .needsAction: throw AppSourceFailure.downloadAuthorizationRequired
        case .downloading, .preparing: return nil
        case .paused, .failed, nil:
            guard start else { throw CancellationError() }
            _ = performSourceDownloadAction(app: app, version: version, source: source)
            guard sourceDownloadStatus(id: id) != nil else { throw AppSourceFailure.downloadFailed }
            return nil
        }
    }

    func openInLiveContainer(
        _ version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription
    ) async throws {
        if let file = try await findLocalSourceIPA(for: version, app: app, from: source) {
            do {
                try await LiveContainerIPAExport.open(file)
                return
            } catch LiveContainerIPAExport.Failure.fileMissing {
                // A removed cache file can still be acquired from its source.
            }
        }

        let url = try await liveContainerDownloadURL(for: version, app: app, from: source)
        try await LiveContainerIPAExport.openInstallURL(url)
    }

    func canImportIntoLiveContainer(
        _ version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription
    ) -> Bool {
        guard let baseURL = source.url, version.externalAction(relativeTo: baseURL) == nil,
              !app.advertisesPlugin(version: version) else { return false }
        if localSourceIPA(for: version, app: app, from: source) != nil { return true }
        let publishedURL = version.packageURL(relativeTo: baseURL)
        if let publishedURL, GitHubReleaseAppSource(url: baseURL)?.ownsAssetURL(publishedURL) == true {
            return false
        }
        if SealOfficialSourceEndpoint.matchesCatalog(baseURL) || canRequestSourceDownload(for: app, from: source) {
            return true
        }
        return !app.isLocked && publishedURL.map { Self.isLiveContainerPackageURL($0) } == true
    }

    private static func isLiveContainerPackageURL(_ url: URL) -> Bool {
        AppSourcePackageTransport.allows(url) && !AppSourcePackageTransport.isPublishedPlaceholderAddress(url)
    }

    private func liveContainerDownloadURL(
        for version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription
    ) async throws -> URL {
        guard version.externalAction(relativeTo: source.url) == nil, !app.advertisesPlugin(version: version) else {
            throw AppSourceFailure.invalidPackage
        }
        if app.isLocked, !SealOfficialSourceEndpoint.matchesCatalog(source.url),
           !canRequestSourceDownload(for: app, from: source) {
            throw AppSourceFailure.downloadAuthorizationRequired
        }

        let ready = try await resolveSourcePackage(app: app, version: version, from: source)
        try Task.checkCancellation()
        guard let baseURL = ready.source.url,
              ready.version.externalAction(relativeTo: baseURL) == nil,
              !ready.app.advertisesPlugin(version: ready.version),
              let url = ready.version.packageURL(relativeTo: baseURL),
              Self.isLiveContainerPackageURL(url) else {
            throw AppSourceFailure.invalidDownloadURL
        }
        if GitHubReleaseAppSource(url: baseURL)?.ownsAssetURL(url) == true {
            throw AppSourceFailure.githubExportRequiresDownload
        }
        return url
    }

    private func resolveOfficialDownload(
        app: AppSourceApp, version: AppSourceVersion, refreshLink: Bool = false
    ) async throws -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion) {
        let device = await officialDeviceIdentifier()
        if !refreshLink {
            if let ready = readyOfficialDownload(matching: app, version: version, deviceIdentifier: device) {
                return ready
            }
            if let cached = await cachedAuthorizedOfficialDownload(matching: app, version: version, deviceIdentifier: device) {
                return cached
            }
        }
        _ = try await loadOfficialSource(deviceIdentifier: device, forceRefresh: true)
        guard let ready = readyOfficialDownload(matching: app, version: version, deviceIdentifier: device) else {
            if let source = officialSource {
                let entry = app.matchingSourceEntry(in: source.apps)
                if entry?.isLocked == false || (entry?.explicitDeviceAccess != false && source.deviceAuthorizationStatus != nil) {
                    throw AppSourceFailure.memberDownloadLinkUnavailable
                }
            }
            throw AppSourceFailure.downloadAuthorizationRequired
        }
        return ready
    }

    private func requestCatalogDownload(
        _ version: AppSourceVersion, app: AppSourceApp, from source: AppSourceSubscription,
        rejectedPlaceholderURL: URL? = nil, afterTransferFailure: Bool = false,
        onAccessRequired: ((AppSourceDownloadStatus) -> Void)? = nil
    ) {
        let id = AppSourceDownloadStatus.key(app: app, source: source)
        guard let baseURL = source.url else { return }
        if let phase = sourceDownloadStatus(id: id)?.phase, phase != .failed, phase != .needsAction { return }

        let previousFailure = sourceDownloadStatus(id: id)
        let refreshLink = previousFailure?.phase == .failed
        let preparationID = UUID()
        sourceDownloadPreparationIDs[id] = preparationID
        setSourceDownloadStatus(.init(
            id: id, app: app.metadataWithoutDownloadLinks, source: sourceMetadata(source), version: version,
            downloadURL: baseURL, phase: .preparing, progress: nil, localURL: nil, message: nil
        ))
        Task {
            defer {
                if sourceDownloadPreparationIDs[id] == preparationID { sourceDownloadPreparationIDs[id] = nil }
            }
            do {
                let ready: (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion,
                            action: AppSourceExternalAction?)
                if SealOfficialSourceEndpoint.matchesCatalog(source.url) {
                    let official = try await resolveOfficialDownload(app: app, version: version, refreshLink: refreshLink)
                    ready = (official.source, official.app, official.version, nil)
                } else {
                    ready = try await resolveThirdPartyDownload(app: app, version: version, from: source,
                                                               rejectedPlaceholderURL: rejectedPlaceholderURL,
                                                               refreshLink: refreshLink || afterTransferFailure)
                }
                guard sourceDownloadPreparationIDs[id] == preparationID else { return }
                if let action = ready.action {
                    showSourceDownloadAction(action, version: ready.version, app: app, source: ready.source,
                                             onAccessRequired: onAccessRequired)
                    return
                }
                startSourceDownload(ready.version, app: app, from: ready.source,
                                    retriedAfterTransferFailure: afterTransferFailure, onAccessRequired: onAccessRequired)
            } catch {
                guard sourceDownloadPreparationIDs[id] == preparationID else { return }
                updateSourceDownloadStatus(id) {
                    $0.phase = .failed
                    $0.message = error.localizedDescription
                    $0.externalAction = previousFailure?.version.matchesSelectedDownload(version) == true
                        ? previousFailure?.externalAction : nil
                }
            }
        }
    }

    private func showSourceDownloadAction(
        _ action: AppSourceExternalAction, version: AppSourceVersion, app: AppSourceApp,
        source: AppSourceSubscription, onAccessRequired: ((AppSourceDownloadStatus) -> Void)?
    ) {
        guard let baseURL = source.url else { return }
        let status = AppSourceDownloadStatus(
            id: AppSourceDownloadStatus.key(app: app, source: source),
            app: app.metadataWithoutDownloadLinks, source: sourceMetadata(source), version: version,
            downloadURL: baseURL, phase: .needsAction, progress: nil, localURL: nil, message: nil, externalAction: action
        )
        // A published link is a navigation action, not a new transfer. Only a page
        // discovered during a download needs temporary state for the original caller.
        let previous = sourceDownloadStatus(id: status.id)?.phase
        if !status.isWebsiteOnly || previous == .preparing || previous == .downloading {
            setSourceDownloadStatus(status)
        }
        onAccessRequired?(status)
    }

    private func resolveThirdPartyDownload(
        app: AppSourceApp, version: AppSourceVersion, from source: AppSourceSubscription,
        rejectedPlaceholderURL: URL? = nil, refreshLink: Bool = false, allowsExternalActions: Bool = true
    ) async throws -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion,
                       action: AppSourceExternalAction?) {
        if !refreshLink {
            let deviceKey = Self.catalogDeviceKey(await pairedSourceUDID())
            if let latest = self.source(id: source.id),
               let ready = latest.reusableDownload(for: app, version: version, deviceKey: deviceKey,
                                                   allowsExternalActions: allowsExternalActions) {
                return (latest, ready.app, ready.version, ready.action)
            }
        }
        do {
            try await refreshSource(id: source.id)
        } catch let failure as AppSourceFailure where failure.permitsAlternateDownloadLookup {
            guard let retained = self.source(id: source.id),
                  let alternate = try await alternateAuthorizedDownload(
                      app: app, version: version, source: retained, excluding: rejectedPlaceholderURL,
                      allowsExternalActions: allowsExternalActions
                  ), self.source(id: source.id) != nil else { throw failure }
            try Task.checkCancellation()
            return (retained, alternate.app, alternate.version, alternate.action)
        }
        guard let current = self.source(id: source.id) else { throw AppSourceFailure.sourceUnavailable }
        do {
            let resolved = try current.resolveAcquisition(for: app, version: version, excluding: rejectedPlaceholderURL,
                                                          allowsExternalActions: allowsExternalActions)
            guard resolved.action != nil || AppSourcePackageTransport.isUnexpired(resolved.url, now: .now) else {
                throw AppSourceSubscription.DownloadResolutionError.versionUnavailable
            }
            let addressKind = resolved.action?.title ?? (AppSourcePackageTransport.hasFileExtension(resolved.url) ? "文件" : "接口")
            await diagnostic("应用源取包地址：源=\(current.url?.host ?? "unknown")，文件主机=\(resolved.url.host ?? "unknown")，地址类型=\(addressKind)")
            return (current, resolved.app, resolved.version, resolved.action)
        } catch let error as AppSourceSubscription.DownloadResolutionError {
            await diagnostic("应用源首选目录取包未完成：host=\(current.url?.host ?? "unknown")，结果=\(error)")
            switch error {
            case .placeholderAddress, .versionUnavailable, .authorizationRequired:
                if let alternate = try await alternateAuthorizedDownload(
                    app: app, version: version, source: current, excluding: rejectedPlaceholderURL,
                    allowsExternalActions: allowsExternalActions
                ) {
                    return (current, alternate.app, alternate.version, alternate.action)
                }
                if error == .authorizationRequired {
                    if current.shouldResolveMemberDownload(for: app) {
                        throw AppSourceFailure.memberDownloadLinkUnavailable
                    }
                    throw AppSourceFailure.downloadAuthorizationRequired
                }
                if current.deviceAuthorizationStatus != nil {
                    throw AppSourceFailure.memberDownloadLinkUnavailable
                }
                if error == .placeholderAddress || rejectedPlaceholderURL != nil {
                    throw AppSourceFailure.protectedPackagePlaceholder
                }
                throw AppSourceFailure.invalidDownloadURL
            case .invalidSource: throw AppSourceFailure.invalidDownloadURL
            case .applicationMissing: throw AppSourceFailure.downloadNotFound
            case .ambiguousVersion: throw AppSourceFailure.ambiguousDownloadVersion
            }
        }
    }

    /// Try the other published device-catalog request when a confirmed grant did not yield a file.
    private func alternateAuthorizedDownload(
        app: AppSourceApp, version: AppSourceVersion, source: AppSourceSubscription, excluding rejectedURL: URL?,
        allowsExternalActions: Bool
    ) async throws -> AppSourceSubscription.DownloadResolution? {
        guard let catalogURL = source.url,
              let device = await pairedSourceUDID(), !device.isEmpty else { return nil }
        let currentFormat = AppSourceProvider(catalogURL: catalogURL)?.lookupFormat
            ?? (source.isKukaSource ? .kuka : source.sourceFormat)
        let usesQuery = source.deviceLookupUsesQuery ?? !Self.requiresDeviceIdentifier(for: currentFormat)
        let method: AppSourceFormat = usesQuery ? .ningSi : .altStore
        do {
            let lookup = DeviceCatalogLookup(url: catalogURL, device: device, method: method)
            let fetch = try await fetchAlternateDeviceCatalog(lookup)
            guard fetch.isDeviceResponse, var document = fetch.document else {
                await diagnostic("应用源备用目录未确认设备：host=\(catalogURL.host ?? "unknown")")
                return nil
            }
            if let term = document.deviceMembershipTerm, AppSourcePublishedAccess.cardMembershipText(term) != nil {
                guard AppSourcePublishedAccess.membershipIsActive(term) else { return nil }
            } else {
                document = try await reconcileDeviceCatalogAccess(document, url: catalogURL)
                guard document.confirmsDevice(device) || document.deviceCatalogGrantCount > 0
                    || app.matchingSourceEntry(in: document.apps)?.explicitDeviceAccess == true else { return nil }
            }
            var alternate = source
            alternate.apps = document.apps
            do {
                let match = try alternate.resolveAcquisition(for: app, version: version, excluding: rejectedURL,
                                                             allowsExternalActions: allowsExternalActions)
                guard match.action != nil || AppSourcePackageTransport.isUnexpired(match.url, now: .now) else { return nil }
                await diagnostic("应用源备用设备目录找到同版本下载入口：host=\(catalogURL.host ?? "unknown")")
                return match
            } catch let error as AppSourceSubscription.DownloadResolutionError {
                await diagnostic("应用源备用设备目录取包未完成：host=\(catalogURL.host ?? "unknown")，结果=\(error)")
                return nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func fetchAlternateDeviceCatalog(_ lookup: DeviceCatalogLookup) async throws -> AppSourceCatalogFetchResult {
        if let task = alternateDeviceCatalogTasks[lookup] { return try await task.value }
        let task = Task {
            defer { alternateDeviceCatalogTasks[lookup] = nil }
            return try await fetchCatalog(from: lookup.url, format: lookup.method, deviceIdentifier: lookup.device)
        }
        alternateDeviceCatalogTasks[lookup] = task
        return try await task.value
    }

    func removeSourceDownload(id: String) {
        guard importingSourceDownloadID != id, let status = sourceDownloadStatus(id: id),
              status.phase != .cancelling else { return }
        if signingSourceDownloadID == id {
            signingSourceDownloadID = nil
            sourceSigningAction = nil
            readySourceSigningDownloadID = nil
        }
        if let pending = externalDownloadReturn,
           AppSourceDownloadStatus.key(app: pending.app, source: pending.source) == id {
            cancelExternalDownloadReturn(pending.token)
        }
        if sourceDownloadRestoreTask != nil { sourceDownloadRestoreInvalidatedIDs.insert(id) }
        sourceDownloadPreparationIDs[id] = nil
        let sharesURL = sourceDownloadStatuses.values.contains { $0.id != id && $0.downloadURL == status.downloadURL }
        let ownsTransfer = status.phase != .needsAction && (
            ![.failed, .preparing].contains(status.phase)
                || (!sharesURL && !SealOfficialSourceEndpoint.matchesCatalog(status.downloadURL))
        )
        let record = SourceDownloadRestore(url: status.downloadURL, app: status.app,
                                           version: status.version, source: status.source)
        guard ownsTransfer else {
            record.remove()
            downloads.remove(id)
            return
        }
        updateSourceDownloadStatus(id) { $0.phase = .cancelling }
        sourceDownloadRunIDs[id] = nil
        let task = sourceDownloadTasks.removeValue(forKey: id)
        let downloader = UpdateIPADownloader(channel: .source)
        downloader.discardDownload(for: status.downloadURL)
        task?.cancel()
        Task {
            await downloader.waitForSourceDownloadDiscard(for: status.downloadURL)
            await task?.value
            record.remove()
            if sourceDownloadRestoreTask != nil { sourceDownloadRestoreInvalidatedIDs.insert(id) }
            downloads.remove(id)
        }
    }

    func removeSourceDownloads(ids: Set<String>) {
        for id in ids { removeSourceDownload(id: id) }
    }

    func importSourceDownload(
        id: String, using transfer: (URL) async -> String?
    ) async -> String? {
        guard importingSourceDownloadID == nil else { return "正在导入另一份 IPA，请稍后重试。" }
        guard let status = sourceDownloadStatus(id: id), status.phase == .ready, let url = status.localURL else {
            return "下载文件已不可用，请重新下载。"
        }
        guard status.pluginKind == nil else { return "插件可导出到文件或分享。" }
        guard fileManager.fileExists(atPath: url.path) else {
            updateSourceDownloadStatus(id) {
                $0.phase = .failed; $0.localURL = nil; $0.message = "下载文件已不可用，请重新下载。"
            }
            return "下载文件已不可用，请重新下载。"
        }
        importingSourceDownloadID = id
        let error = await transfer(url)
        importingSourceDownloadID = nil
        if error == nil { removeSourceDownload(id: id) }
        return error
    }

    func acceptSourceBrowserPackage(
        at input: URL, filename: String, request: SourcePackageBrowserRequest
    ) async throws {
        let id = AppSourceDownloadStatus.key(app: request.app, source: request.source)
        guard sourceDownloadStatus(id: id).map({ [.failed, .needsAction].contains($0.phase) }) ?? true else {
            throw AppSourceFailure.downloadBusy
        }
        let expectedHash = request.version.sha256
        let expectsPlugin = request.app.advertisesPlugin(version: request.version)
        let worker = Task.detached(priority: .utility) {
            let kind = try Self.validatePackage(at: input, isDirect: false, acceptsPlugins: true, expectsPlugin: expectsPlugin)
            try Self.validateSourceChecksum(at: input, expected: expectedHash)
            let bytes = try input.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            return (kind, bytes)
        }
        let (kind, bytes) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard sourceDownloadStatus(id: id).map({ [.failed, .needsAction].contains($0.phase) }) ?? true else {
            throw AppSourceFailure.downloadBusy
        }
        let keyID = UUID().uuidString.lowercased()
        let ext = kind?.rawValue ?? "ipa"
        let suppliedName = (filename as NSString).lastPathComponent
        let stem = (suppliedName as NSString).deletingPathExtension
        let safeStem = stem.isEmpty || stem == "." || stem == ".." ? "下载文件" : stem
        // This lookup key contains no authenticated or temporary source URL.
        let key = URL(string: "seal-source-file://\(keyID)")!.appending(path: "\(safeStem).\(ext)")
        let directory = UpdateIPADownloader.Channel.source.directory
        let local = directory.appending(path: "source-web-\(keyID).\(ext)")
        let status = AppSourceDownloadStatus(
            id: id, app: request.app.metadataWithoutDownloadLinks, source: sourceMetadata(request.source),
            version: request.version, downloadURL: key, phase: .ready,
            progress: bytes.map { .init(receivedBytes: $0, expectedBytes: $0) },
            localURL: local, message: nil, pluginKind: kind, externalAction: .website(request.url)
        )
        do {
            try registerSourcePackage(at: input, to: local, key: key)
            try sourceDownloadRestoreRecord(for: status).save()
        } catch {
            UpdateIPADownloader(channel: .source).discardCompletedDownload(at: local)
            throw error
        }
        if sourceDownloadRestoreTask != nil { sourceDownloadRestoreInvalidatedIDs.insert(id) }
        downloads.set(status)
        updateSourceSigningDownload(status)
    }

    private func registerSourcePackage(at input: URL, to local: URL, key: URL) throws {
        let directory = local.deletingLastPathComponent()
        let downloader = UpdateIPADownloader(channel: .source)
        let previous = downloader.restorableFileURL(for: key)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.moveItem(at: input, to: local)
        try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                       ofItemAtPath: local.path)
        UpdateDownloadCompletedStore.save(
            .init(sourceURL: key.absoluteString, fileName: local.lastPathComponent, savedAt: .now),
            for: key, in: directory
        )
        guard downloader.restorableFileURL(for: key) == local.standardizedFileURL else {
            try? fileManager.removeItem(at: local)
            throw AppSourceFailure.couldNotSave
        }
        if let previous, previous != local.standardizedFileURL { try? fileManager.removeItem(at: previous) }
    }

    private nonisolated static func validateSourceChecksum(at url: URL, expected: String?) throws {
        guard let expected, !expected.isEmpty else { return }
        let actual = try AppFileStore.streamingSHA256(url: url)
        guard UpdateDownloadChecksumPolicy.classification(expectedChecksumText: expected, actualSHA256: actual) == .verified else {
            throw AppSourceFailure.checksumMismatch
        }
    }

    private func sourceMetadata(_ source: AppSourceSubscription) -> AppSourceSubscription {
        var copy = source
        copy.apps = []
        copy.news = []
        return copy
    }

    private func setSourceDownloadStatus(_ status: AppSourceDownloadStatus) {
        if sourceDownloadRestoreTask != nil { sourceDownloadRestoreInvalidatedIDs.insert(status.id) }
        downloads.set(status)
        updateSourceSigningDownload(status)
        persistSourceDownloadStatus(status)
    }

    private func updateSourceDownloadStatus(
        _ id: String, retryingTransfer: Bool = false, _ update: (inout AppSourceDownloadStatus) -> Void
    ) {
        guard var status = sourceDownloadStatus(id: id) else { return }
        let previousPhase = status.phase
        let previousURL = status.localURL
        let previousMessage = status.message
        let previousAction = status.externalAction
        update(&status)
        downloads.set(status)
        if previousPhase != status.phase, !retryingTransfer { updateSourceSigningDownload(status) }
        if previousPhase != status.phase || previousURL != status.localURL || previousMessage != status.message || previousAction != status.externalAction {
            if sourceDownloadRestoreTask != nil { sourceDownloadRestoreInvalidatedIDs.insert(id) }
            persistSourceDownloadStatus(status)
        }
    }

    private func persistSourceDownloadStatus(_ status: AppSourceDownloadStatus) {
        let record = sourceDownloadRestoreRecord(for: status)
        if status.isWebsiteOnly { record.remove() }
        else { record.enqueueSave() }
    }

    private func sourceDownloadRestoreRecord(for status: AppSourceDownloadStatus) -> SourceDownloadRestore {
        var request = SourceDownloadRestore(url: status.downloadURL, app: status.app.metadataWithoutDownloadLinks,
                                            version: status.version, source: sourceMetadata(status.source))
        request.lastPhase = status.phase
        request.lastError = status.message
        request.localFileURL = status.localURL
        request.pluginKind = status.pluginKind
        request.websiteURL = status.externalAction?.url
        request.pausedProgress = status.phase == .paused ? status.progress : nil
        return request
    }

    private func resolveSourcePackage(
        app: AppSourceApp, version: AppSourceVersion, from source: AppSourceSubscription
    ) async throws -> (source: AppSourceSubscription, app: AppSourceApp, version: AppSourceVersion) {
        if SealOfficialSourceEndpoint.matchesCatalog(source.url) {
            return try await resolveOfficialDownload(app: app, version: version)
        }
        if needsCatalogDownload(for: app, version: version, from: source) {
            let ready = try await resolveThirdPartyDownload(
                app: app, version: version, from: source, allowsExternalActions: false
            )
            return (ready.source, ready.app, ready.version)
        }
        return (source, app, version)
    }

    private func download(
        _ version: AppSourceVersion,
        at downloadURL: URL,
        from source: AppSourceSubscription,
        app: AppSourceApp? = nil,
        onProgress: (@MainActor @Sendable (AppSourceDownloadProgress) -> Void)? = nil
    ) async throws -> (url: URL, pluginKind: SourcePluginKind?) {
        guard let baseURL = source.url else { throw AppSourceFailure.invalidDownloadURL }
        return try await downloadPackage(at: downloadURL, refererURL: baseURL,
                                         expectedSize: SealOfficialSourceEndpoint.matchesCatalog(baseURL) ? nil : version.size,
                                         sha256: version.sha256,
                                         acceptsPlugins: app != nil,
                                         expectsPlugin: app?.advertisesPlugin(version: version) == true,
                                         onProgress: onProgress)
    }

    func downloadDirectPackage(
        from url: URL,
        onProgress: @escaping @MainActor @Sendable (AppSourceDownloadProgress) -> Void
    ) async throws -> URL {
        try await downloadPackage(at: url, refererURL: nil, expectedSize: nil, sha256: nil, onProgress: onProgress).url
    }

    private func downloadPackage(
        at downloadURL: URL, refererURL: URL?, expectedSize: Int64?, sha256: String?,
        acceptsPlugins: Bool = false, expectsPlugin: Bool = false,
        onProgress: (@MainActor @Sendable (AppSourceDownloadProgress) -> Void)? = nil
    ) async throws -> (url: URL, pluginKind: SourcePluginKind?) {
        guard AppSourcePackageTransport.allows(
            downloadURL, legacySource: AppSourceProvider(catalogURL: refererURL) == .qianxue
        ) else {
            throw AppSourceFailure.invalidDownloadURL
        }

        if AppSourcePackageTransport.isPublishedPlaceholderAddress(downloadURL) {
            throw AppSourceFailure.protectedPackagePlaceholder
        }

        var request = URLRequest(url: downloadURL, cachePolicy: .reloadIgnoringLocalCacheData)
        let accept = refererURL == nil ? "application/octet-stream" : "application/octet-stream, */*;q=0.8"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let repository = refererURL.flatMap(GitHubReleaseAppSource.init(url:)), repository.ownsAssetURL(downloadURL) {
            guard let token = try GitHubSourceCredential.load() else { throw AppSourceFailure.downloadAuthorizationRequired }
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue(await Self.runtimeSourceUserAgent(), forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 600
            return try await downloadGitHubAsset(request, url: downloadURL, expectedSize: expectedSize, sha256: sha256,
                                                 acceptsPlugins: acceptsPlugins, expectsPlugin: expectsPlugin)
        }
        request.setValue(await Self.runtimeSourceUserAgent(), forHTTPHeaderField: "User-Agent")
        try Task.checkCancellation()
        if let refererURL, let referer = Self.sourceReferer(for: refererURL) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        request.timeoutInterval = 600

        let downloadID = UUID()
        activeDownloadIDs.insert(downloadID)
        defer {
            activeDownloadIDs.remove(downloadID)
        }
        let channel: UpdateIPADownloader.Channel = refererURL == nil ? .link : .source
        let downloader = UpdateIPADownloader(channel: channel)
        let sourceTrace: (@Sendable (String) -> Void)?
        if channel == .source {
            sourceTrace = { [diagnostic] message in
                Task { @MainActor in await diagnostic(message) }
            }
        } else {
            sourceTrace = nil
        }
        let temporaryURL: URL
        do {
            temporaryURL = try await downloader.downloadPackage(
                request: request, expectedSize: expectedSize,
                expectedSHA256: sha256?.trimmingCharacters(in: .whitespacesAndNewlines),
                sourceTrace: sourceTrace,
                onProgress: { @MainActor [weak self] received, expected in
                    guard let self, self.activeDownloadIDs.contains(downloadID) else { return }
                    let progress = AppSourceDownloadProgress(receivedBytes: received, expectedBytes: expected ?? -1)
                    onProgress?(progress)
                }
            )
        } catch is SourceDownloadPlaceholderResponse {
            throw AppSourceFailure.protectedPackagePlaceholder
        } catch let failure as BackgroundDownloadHTTPFailure {
            switch failure.status {
            case 401, 403: throw AppSourceFailure.downloadAuthorizationRequired
            case 404, 410: throw AppSourceFailure.downloadNotFound
            case 429: throw AppSourceFailure.downloadRateLimited
            case 500...599: throw AppSourceFailure.sourceFileServiceUnavailable
            default: throw AppSourceFailure.downloadFailed
            }
        } catch let failure as ImportFailure where failure.code == UpdateDownloadChecksumPolicy.failureCode {
            throw AppSourceFailure.checksumMismatch
        }

        // Validate the recovered file the same way as a fresh delivery; no
        // dependency on a response object surviving process termination.
        let isDirect = channel == .link
        do {
            let pluginKind = try await Task.detached(priority: .utility) {
                try Self.validatePackage(
                    at: temporaryURL, isDirect: isDirect,
                    acceptsPlugins: acceptsPlugins, expectsPlugin: expectsPlugin
                )
            }.value
            return (temporaryURL, pluginKind)
        } catch {
            downloader.discardCompletedDownload(at: temporaryURL)
            throw error
        }
    }

    private func downloadGitHubAsset(
        _ request: URLRequest, url: URL, expectedSize: Int64?, sha256: String?,
        acceptsPlugins: Bool, expectsPlugin: Bool
    ) async throws -> (url: URL, pluginKind: SourcePluginKind?) {
        // Background URLSession follows redirects without calling its delegate.
        let delegate = AppSourceOriginRedirectDelegate(origin: url, protectsDeviceData: true,
                                                       deviceCatalogPOST: nil, isGitHubAsset: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 60 * 60
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (location, response) = try await session.download(for: request)
        defer { try? fileManager.removeItem(at: location) }
        guard let http = response as? HTTPURLResponse else { throw AppSourceFailure.downloadFailed }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw AppSourceFailure.downloadAuthorizationRequired
        case 404, 410: throw AppSourceFailure.downloadNotFound
        case 429: throw AppSourceFailure.downloadRateLimited
        case 500...599: throw AppSourceFailure.sourceFileServiceUnavailable
        default: throw AppSourceFailure.downloadFailed
        }
        let worker = Task.detached(priority: .utility) {
            let kind = try Self.validatePackage(at: location, isDirect: false,
                                                acceptsPlugins: acceptsPlugins, expectsPlugin: expectsPlugin)
            if let expectedSize, expectedSize > 0,
               let bytes = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               Int64(bytes) != expectedSize { throw AppSourceFailure.incompleteDownload }
            try Self.validateSourceChecksum(at: location, expected: sha256)
            return kind
        }
        let kind = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        let ext = kind?.rawValue ?? "ipa"
        let directory = UpdateIPADownloader.Channel.source.directory
        let local = directory.appending(path: "github-source-" + UUID().uuidString + "." + ext)
        try registerSourcePackage(at: location, to: local, key: url)
        return (local, kind)
    }

    private nonisolated static func validatePackage(
        at url: URL, isDirect: Bool, acceptsPlugins: Bool, expectsPlugin: Bool
    ) throws -> SourcePluginKind? {
        if isZipArchive(at: url) {
            guard let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil) else {
                throw isDirect ? AppSourceFailure.invalidDirectPackage : AppSourceFailure.invalidPackage
            }
            if try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive) { return nil }
            if acceptsPlugins || expectsPlugin {
                var hasPlugin = false
                for entry in archive {
                    let path = entry.path
                    guard ArchivePathValidator.isSafe(path) else {
                        throw isDirect ? AppSourceFailure.invalidDirectPackage : AppSourceFailure.invalidPackage
                    }
                    guard entry.type == .file, !IPAArchivePathPolicy.isPackagingMetadata(path) else { continue }
                    let lower = path.lowercased()
                    hasPlugin = hasPlugin || lower.hasSuffix(".dylib") || lower.hasSuffix(".deb")
                        || lower.hasSuffix(".framework/info.plist")
                }
                if hasPlugin { return .zip }
            }
            throw isDirect ? AppSourceFailure.invalidDirectPackage : AppSourceFailure.invalidPackage
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 16_384) ?? Data()
        if AppSourcePackageTransport.isProtectedPlaceholder(prefix) {
            throw AppSourceFailure.protectedPackagePlaceholder
        }
        if acceptsPlugins {
            if prefix.starts(with: "!<arch>\ndebian-binary".utf8),
               prefix.dropFirst(68).prefix(4).elementsEqual("2.0\n".utf8) { return .deb }
            if IPAPluginEdit.isDynamicLibrary(at: url) { return .dylib }
        }
        if let payload = try? JSONSerialization.jsonObject(with: prefix) as? [String: Any],
           let code = payload["code"] as? Int, code >= 400 {
            if code == 401 || code == 403 { throw AppSourceFailure.downloadAuthorizationRequired }
            throw AppSourceFailure.sourceFileServiceUnavailable
        }
        if isDirect {
            let content = String(decoding: prefix.prefix(512), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
                .lowercased()
            if content.hasPrefix("<!doctype html") || content.hasPrefix("<html") {
                throw AppSourceFailure.downloadWebPage
            }
            throw AppSourceFailure.invalidDirectPackage
        }
        throw AppSourceFailure.invalidPackage
    }

    private var sourceDownloadsDirectory: URL {
        fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Seal/SourceDownloads", directoryHint: .isDirectory)
    }

    func discardDownloadedPackage(at url: URL) {
        let candidate = url.standardizedFileURL
        for channel: UpdateIPADownloader.Channel in [.source, .link] {
            if candidate.deletingLastPathComponent() == channel.directory.standardizedFileURL {
                UpdateIPADownloader(channel: channel).discardCompletedDownload(at: candidate)
                if channel == .source { Task { await restoreSourceDownloadStatus() } }
                return
            }
        }
        guard candidate.deletingLastPathComponent() == sourceDownloadsDirectory.standardizedFileURL else { return }
        try? fileManager.removeItem(at: candidate)
    }

    /// Share the same read-only negotiation for adding a source and refreshing it.
    /// Never retry redemption, authentication failures or throttling as another method.
    private func fetchSubscriptionCatalog(
        from url: URL, format: AppSourceFormat?, deviceIdentifier: String?, conditional: Bool,
        knownDeviceCatalog: Bool = false
    ) async throws -> (AppSourceCatalogFetchResult, AppSourceFormat?) {
        let isStatic = AppSourceAddress.isStaticCatalog(url) && !knownDeviceCatalog
            && !Self.requiresDeviceIdentifier(for: format)
        let device = isStatic || url.scheme != "https" || GitHubReleaseAppSource(url: url) != nil
            ? nil : deviceIdentifier
        do {
            return (try await fetchCatalog(from: url, format: format, deviceIdentifier: device, conditional: conditional), format)
        } catch let failure as AppSourceFailure where device?.isEmpty == false && failure.rejectsCatalogMethod {
            let alternate: AppSourceFormat = Self.requiresDeviceIdentifier(for: format) ? .altStore : .ningSi
            do {
                return (try await fetchCatalog(from: url, format: alternate, deviceIdentifier: device), alternate)
            } catch let alternateFailure as AppSourceFailure where alternateFailure.rejectsCatalogMethod {
                return (try await fetchCatalog(from: url), nil)
            }
        }
    }

    private func fetchCatalog(
        from sourceURL: URL,
        format: AppSourceFormat? = nil,
        deviceIdentifier: String? = nil,
        conditional: Bool = false,
        officialRevision: String? = nil
    ) async throws -> AppSourceCatalogFetchResult {
        await loadCatalogValidators()
        try Task.checkCancellation()
        if let repository = GitHubReleaseAppSource(url: sourceURL) {
            return try await fetchGitHubReleaseCatalog(repository, conditional: conditional)
        }
        let provider = AppSourceProvider(catalogURL: sourceURL)
        let url = provider?.canonicalCatalogURL(sourceURL) ?? sourceURL
        let lookupFormat = format ?? provider?.lookupFormat
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // 不限定 JSON：部分源站按 Accept 直接返回 406 或网页，交给后续解析兜底。
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        // The built-in feed is small. Other aggregators may need more time on mobile networks.
        request.timeoutInterval = SealOfficialSourceEndpoint.matchesCatalog(url) ? 15 : 60
        if url.scheme == "https", Self.requiresDeviceIdentifier(for: lookupFormat),
           let deviceIdentifier,
           deviceIdentifier.isEmpty == false {
            request.httpMethod = "POST"
            request.httpBody = Self.formBody(["udid": deviceIdentifier])
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        } else if url.scheme == "https", let deviceIdentifier, !deviceIdentifier.isEmpty {
            // 某些目录通过查询参数返回已授权的设备状态。
            if var components = URLComponents(url: request.url ?? url, resolvingAgainstBaseURL: false) {
                var items = components.queryItems ?? []
                items.removeAll { $0.name.caseInsensitiveCompare("udid") == .orderedSame }
                items.append(URLQueryItem(name: "udid", value: deviceIdentifier))
                components.queryItems = items
                request.url = components.url
            }
        }
        if let officialRevision {
            request.setValue(officialRevision, forHTTPHeaderField: "X-Seal-If-Catalog-Revision")
        }
        let validatorKey = Self.validatorKey(for: sourceURL, deviceIdentifier: deviceIdentifier,
                                             method: request.httpMethod ?? "GET")
        let previousValidator = conditional ? sourceHTTPValidators[validatorKey] : nil
        if let entityTag = previousValidator?.entityTag, !entityTag.isEmpty {
            request.setValue(entityTag, forHTTPHeaderField: "If-None-Match")
        } else if let lastModified = previousValidator?.lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await sourceData(
                for: request, origin: url, isDeviceCatalogLookup: deviceIdentifier?.isEmpty == false
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .appTransportSecurityRequiresSecureConnection {
            // Upgrade an old public subscription without replaying any device data.
            guard let secure = AppSourceAddress.upgraded(url) else { throw AppSourceFailure.sourceUnavailable }
            return try await fetchCatalog(from: secure, format: format)
        } catch let error as URLError where error.code == .timedOut {
            throw SealOfficialSourceEndpoint.matchesCatalog(url)
                ? AppSourceFailure.officialCatalogTimedOut : AppSourceFailure.sourceTimedOut
        } catch {
            throw AppSourceFailure.sourceUnavailable
        }

        guard let http = response as? HTTPURLResponse,
              let responseScheme = http.url?.scheme?.lowercased(),
              responseScheme == "https" || responseScheme == "http" else {
            throw AppSourceFailure.sourceUnavailable
        }
        if (300..<400).contains(http.statusCode), http.statusCode != 304,
           request.httpMethod == "GET", deviceIdentifier != nil,
           var publicURL = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            publicURL.queryItems = publicURL.queryItems?.filter { $0.name.caseInsensitiveCompare("udid") != .orderedSame }
            if publicURL.queryItems?.isEmpty == true { publicURL.queryItems = nil }
            if let fallback = publicURL.url {
                return try await fetchCatalog(from: fallback, format: format)
            }
        }
        if conditional, previousValidator != nil || officialRevision != nil,
           http.statusCode == 304 || http.statusCode == 204 {
            var validator = previousValidator ?? AppSourceHTTPValidator()
            validator.entityTag = http.value(forHTTPHeaderField: "ETag") ?? validator.entityTag
            validator.lastModified = http.value(forHTTPHeaderField: "Last-Modified") ?? validator.lastModified
            updateHTTPValidator(validator, for: validatorKey)
            await diagnostic("应用源版本未变化：host=\(url.host ?? "unknown")，HTTP=\(http.statusCode)")
            return AppSourceCatalogFetchResult(document: nil, notModified: true)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AppSourceFailure.catalogHTTPStatus(http.statusCode)
        }
        let isSameCatalog = AppSourcePublishedAccess.isSameHTTPSCatalog(request.url, http.url)
        if isSameCatalog, let responseURL = http.url,
           responseURL.path != url.path || responseURL.absoluteString != request.url?.absoluteString,
           var canonical = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let route = URLComponents(url: responseURL, resolvingAgainstBaseURL: false) {
            if canonicalCatalogRoutes.count >= 128 { canonicalCatalogRoutes.removeAll(keepingCapacity: true) }
            canonical.percentEncodedPath = route.percentEncodedPath
            canonicalCatalogRoutes[sourceURL] = canonical.url
        }
        let isDeviceResponse = deviceIdentifier?.isEmpty == false && isSameCatalog
        let isOfficialCatalog = SealOfficialSourceEndpoint.matchesCatalog(url)
        func deviceAuthorized(_ document: AppSourceCatalogDocument) -> AppSourceCatalogDocument {
            guard isDeviceResponse && !isOfficialCatalog && !document.explicitlyAnonymousDevice else { return document }
            var result = document
            result.receivedDeviceCatalog = true
            if AppSourcePublishedAccess.cardMembershipText(document.deviceMembershipTerm) == nil,
               deviceIdentifier.map(document.confirmsDevice) != true {
                return result
            }
            result.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: Self.requiresDeviceIdentifier(for: document.sourceFormat)
                || provider != nil || Self.inferredSourceFormat(for: url) != nil)
            return result
        }
        guard data.count <= 128 * 1_024 * 1_024 else {
            throw AppSourceFailure.invalidCatalog
        }
        // A redirect can move every relative file without changing the JSON.
        let resourcePath = http.url?.absoluteURL.deletingLastPathComponent()
        let responseDigest = await Task.detached(priority: .userInitiated) {
            var hash = SHA256()
            if let resourcePath, var base = URLComponents(url: resourcePath, resolvingAgainstBaseURL: false) {
                base.query = nil
                base.fragment = nil
                hash.update(data: Data((base.string ?? "").utf8))
            }
            hash.update(data: data)
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
        if conditional, previousValidator?.responseDigest == responseDigest {
            var validator = previousValidator ?? AppSourceHTTPValidator()
            validator.entityTag = http.value(forHTTPHeaderField: "ETag") ?? validator.entityTag
            validator.lastModified = http.value(forHTTPHeaderField: "Last-Modified") ?? validator.lastModified
            validator.responseDigest = responseDigest
            updateHTTPValidator(validator, for: validatorKey)
            await diagnostic("应用源响应摘要未变化：host=\(url.host ?? "unknown")，跳过解析与本地写入")
            return AppSourceCatalogFetchResult(document: nil, notModified: true)
        }
        do {
            let catalog = try await decodeCatalog(data, responseURL: http.url)
            try Self.validateCatalogDevice(catalog, expected: isDeviceResponse ? deviceIdentifier : nil)
            await diagnostic("应用源目录解析成功：host=\(url.host ?? "unknown")，format=\(catalog.sourceFormat.rawValue)，apps=\(catalog.apps.count)")
            saveHTTPValidator(
                for: validatorKey,
                entityTag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                responseDigest: responseDigest
            )
            return AppSourceCatalogFetchResult(document: deviceAuthorized(catalog), notModified: false,
                officialRevision: http.value(forHTTPHeaderField: "X-Seal-Catalog-Revision"),
                isDeviceResponse: isDeviceResponse && !catalog.explicitlyAnonymousDevice)
        } catch {
            if let sourceFailure = error as? AppSourceFailure {
                switch sourceFailure {
                case .unsupportedLiveContainerSource, .catalogDeviceMismatch: throw error
                default: break
                }
            }
            let (legacy, encryptedV2) = try await Task.detached(priority: .userInitiated) {
                if AppSourceCatalogDocument.isPasswordPage(data) {
                    throw AppSourceFailure.catalogPasswordRequired
                }
                let wrapper = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                return (wrapper?["appstore"] as? String, wrapper?["appstore_v2"] is String)
            }.value
            if let encryptedCatalog = legacy,
               !encryptedCatalog.isEmpty {
                let catalogData = try await decryptLegacyEncryptedCatalog(encryptedCatalog)
                do {
                    let catalog = try await decodeCatalog(catalogData, responseURL: http.url)
                    try Self.validateCatalogDevice(catalog, expected: isDeviceResponse ? deviceIdentifier : nil)
                    await diagnostic("应用源加密目录解码成功：host=\(url.host ?? "unknown")，apps=\(catalog.apps.count)")
                    saveHTTPValidator(
                        for: validatorKey,
                        entityTag: http.value(forHTTPHeaderField: "ETag"),
                        lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                        responseDigest: responseDigest
                    )
                    return AppSourceCatalogFetchResult(document: deviceAuthorized(catalog), notModified: false,
                                                       isDeviceResponse: isDeviceResponse && !catalog.explicitlyAnonymousDevice)
                } catch {
                    if let failure = error as? AppSourceFailure, case .catalogDeviceMismatch = failure { throw error }
                    throw AppSourceFailure.invalidCatalog
                }
            }
            if encryptedV2 {
                throw AppSourceFailure.unsupportedEncryptedCatalog
            }
            throw AppSourceFailure.invalidCatalog
        }
    }

    private static func validateCatalogDevice(_ document: AppSourceCatalogDocument, expected: String?) throws {
        guard let expected, document.echoedDeviceIdentifier != nil,
              !document.confirmsDevice(expected) else { return }
        throw AppSourceFailure.catalogDeviceMismatch
    }

    private func saveHTTPValidator(
        for key: String,
        entityTag: String?,
        lastModified: String?,
        responseDigest: String
    ) {
        updateHTTPValidator(
            AppSourceHTTPValidator(entityTag: entityTag, lastModified: lastModified, responseDigest: responseDigest),
            for: key
        )
    }

    private func updateHTTPValidator(_ validator: AppSourceHTTPValidator, for key: String) {
        guard sourceHTTPValidators[key] != validator else { return }
        sourceHTTPValidators[key] = validator
        persistHTTPValidators()
    }

    private func persistHTTPValidators() {
        if sourceHTTPValidators.count > 128 {
            let retainedKeys = sourceHTTPValidators.keys.sorted().suffix(128)
            sourceHTTPValidators = Dictionary(uniqueKeysWithValues: retainedKeys.compactMap { key in
                sourceHTTPValidators[key].map { (key, $0) }
            })
        }
        guard let url = validatorURL else { return }
        let snapshot = sourceHTTPValidators
        let previous = validatorWriteTask
        validatorWriteTask = Task { [diagnostic] in
            await previous?.value
            do {
                try await Task.detached(priority: .utility) {
                    try Self.writeCatalogCache(snapshot, to: url)
                }.value
            } catch {
                await diagnostic("应用源版本缓存保存失败：\((error as NSError).domain)/\((error as NSError).code)")
            }
        }
    }

    private static func validatorKey(for url: URL, deviceIdentifier: String?, method: String) -> String {
        let deviceHash: String
        if let deviceIdentifier {
            let normalizedIdentifier = deviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            deviceHash = SHA256.hash(data: Data(normalizedIdentifier.utf8)).map { String(format: "%02x", $0) }.joined()
        } else {
            deviceHash = "public"
        }
        let material = "\(method)|\(url.absoluteString)|\(deviceHash)"
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func submitCardForm(
        to url: URL, fields: [String: String], usesQuery: Bool = false
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: url)
        if usesQuery {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw AppSourceFailure.invalidURL
            }
            let retained = (components.queryItems ?? []).filter { fields[$0.name.lowercased()] == nil }
            components.queryItems = retained + fields.keys.sorted().map { URLQueryItem(name: $0, value: fields[$0]) }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let destination = components.url else { throw AppSourceFailure.invalidURL }
            request.url = destination
        } else {
            request.httpMethod = "POST"
            request.httpBody = Self.formBody(fields)
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 60

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await sourceData(for: request, origin: url, isCardSubmission: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppSourceFailure.sourceUnavailable
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 419 {
            throw AppSourceFailure.redemptionSessionRequired
        }
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.url?.scheme == "https",
              (http.url?.port ?? 443) == (url.port ?? 443),
              http.url?.host?.caseInsensitiveCompare(url.host ?? "") == .orderedSame else {
            throw AppSourceFailure.sourceUnavailable
        }
        return (data, http)
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = fields.keys.sorted().map { key in
            URLQueryItem(name: key, value: fields[key] ?? "")
        }
        return Data((components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    }

    private func fetchGitHubReleaseCatalog(
        _ repository: GitHubReleaseAppSource, conditional: Bool
    ) async throws -> AppSourceCatalogFetchResult {
        let endpoint = repository.apiURL
        let token = try? GitHubSourceCredential.load()
        let key = endpoint.absoluteString + (token.map {
            "|authorized=" + SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
        } ?? "")
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if conditional, let etag = sourceHTTPValidators[key]?.entityTag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await sourceData(for: request, origin: endpoint)
        guard let http = response as? HTTPURLResponse, let effectiveURL = http.url,
              GitHubReleaseAppSource.isAPIOrigin(effectiveURL) else {
            throw AppSourceFailure.sourceUnavailable
        }
        if conditional, http.statusCode == 304, sourceHTTPValidators[key] != nil {
            return AppSourceCatalogFetchResult(document: nil, notModified: true)
        }
        if http.statusCode == 429
            || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            throw AppSourceFailure.githubSourceRateLimited
        }
        guard (200..<300).contains(http.statusCode) else { throw AppSourceFailure.catalogHTTPStatus(http.statusCode) }
        let authenticated: Bool
        if let token {
            authenticated = try await gitHubRepositoryNeedsAssetToken(repository, token: token)
        } else {
            authenticated = false
        }
        let worker = Task.detached(priority: .utility) { try repository.catalog(from: data, authenticated: authenticated) }
        let document = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        saveHTTPValidator(for: key, entityTag: http.value(forHTTPHeaderField: "ETag"),
                          lastModified: nil, responseDigest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        return AppSourceCatalogFetchResult(document: document, notModified: false)
    }

    private func gitHubRepositoryNeedsAssetToken(_ repository: GitHubReleaseAppSource, token: String) async throws -> Bool {
        let endpoint = repository.metadataURL
        var request = URLRequest(url: endpoint, timeoutInterval: 8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await sourceData(for: request, origin: endpoint, resourceTimeout: 10)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let effectiveURL = http.url, GitHubReleaseAppSource.isAPIOrigin(effectiveURL) else { return true }
            return try GitHubReleaseAppSource.repositoryIsPrivate(data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A failed metadata read does not establish that the asset is public.
            return true
        }
    }

    private func sourceData(
        for originalRequest: URLRequest, origin: URL, isDeviceCatalogLookup: Bool = false,
        isCardSubmission: Bool = false, resourceTimeout: TimeInterval? = nil
    ) async throws -> (Data, URLResponse) {
        var request = originalRequest
        request.setValue(await Self.runtimeSourceUserAgent(), forHTTPHeaderField: "User-Agent")
        try Task.checkCancellation()
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let protectsDeviceData = request.value(forHTTPHeaderField: "Authorization") != nil
            || request.httpMethod == "POST" || query.contains {
            $0.name.caseInsensitiveCompare("udid") == .orderedSame
        }
        let delegate = AppSourceOriginRedirectDelegate(
            origin: origin, protectsDeviceData: protectsDeviceData,
            deviceCatalogPOST: isDeviceCatalogLookup && request.httpMethod == "POST" ? request : nil,
            blocksRedirects: isCardSubmission && request.httpMethod != "POST"
        )
        let configuration = URLSessionConfiguration.default
        // 聚合大源在弱网下需要更长的总时限；等待网络恢复而不是直接失败。
        let isOfficialCatalog = SealOfficialSourceEndpoint.matchesCatalog(origin)
        configuration.timeoutIntervalForResource = resourceTimeout ?? (isOfficialCatalog ? 20 : 120)
        configuration.waitsForConnectivity = !isOfficialCatalog
        if isCardSubmission { configuration.urlCache = nil }
        configuration.httpCookieStorage = .shared
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let started = Date()
        let host = origin.host ?? "unknown"
        let method = request.httpMethod ?? "GET"
        do {
            let result: (Data, URLResponse)
            do {
                result = try await session.data(for: request)
            } catch let error as URLError where error.code == .networkConnectionLost && !isCardSubmission
                && !isOfficialCatalog && (method == "GET" || isDeviceCatalogLookup) {
                try Task.checkCancellation()
                await diagnostic("应用源连接中断，重试一次：host=\(host)，method=\(method)")
                result = try await session.data(for: request)
            }
            try Task.checkCancellation()
            let http = result.1 as? HTTPURLResponse
            let sameHost = http?.url?.host?.caseInsensitiveCompare(host) == .orderedSame
            await diagnostic("应用源请求：host=\(host)，method=\(method)，HTTP=\(http?.statusCode ?? 0)，同域=\(sameHost)，bytes=\(result.0.count)，耗时=\(Int(Date().timeIntervalSince(started) * 1000))ms")
            return result
        } catch {
            let nsError = error as NSError
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
                await diagnostic("应用源请求取消：host=\(host)，method=\(method)")
                throw CancellationError()
            }
            // 不记录请求正文、查询参数、UDID、卡密或包含凭据的错误描述。
            await diagnostic("应用源请求失败：host=\(host)，method=\(method)，domain=\(nsError.domain)，code=\(nsError.code)，耗时=\(Int(Date().timeIntervalSince(started) * 1000))ms")
            throw error
        }
    }

    /// Share a source-origin cookie/referrer with its own download endpoint without
    /// forwarding private query parameters to the file host.
    private static func sourceReferer(for sourceURL: URL) -> String? {
        guard var components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false else { return nil }
        components.user = nil
        components.password = nil
        if !SealOfficialSourceEndpoint.matchesCatalog(sourceURL) { components.path = "/" }
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString
    }

    /// 数万条应用的大源解码很重，放到后台线程，避免卡住主线程导致添加超时。
    private func decodeCatalog(_ data: Data, responseURL: URL?) async throws -> AppSourceCatalogDocument {
        try await Task.detached(priority: .userInitiated) {
            try AppSourceCatalogDocument.decodeFeed(data, responseURL: responseURL)
        }.value
    }

    private func decryptLegacyEncryptedCatalog(_ encryptedCatalog: String) async throws -> Data {
        guard encryptedCatalog.utf8.count <= 10 * 1_024 * 1_024,
              let endpoint = URL(string: "https://api.nuosike.com/api.php") else {
            throw AppSourceFailure.encryptedCatalogUnavailable
        }

        var formAllowedCharacters = CharacterSet.alphanumerics
        formAllowedCharacters.insert(charactersIn: "-._*")
        guard let encodedCatalog = encryptedCatalog.addingPercentEncoding(
            withAllowedCharacters: formAllowedCharacters
        ) else {
            throw AppSourceFailure.encryptedCatalogUnavailable
        }
        let formBody = Data("content=\(encodedCatalog)".utf8)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = formBody
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("text/plain, application/json, */*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 60

        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await sourceData(for: request, origin: endpoint, resourceTimeout: 180)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw AppSourceFailure.encryptedCatalogTimedOut
        } catch {
            throw AppSourceFailure.encryptedCatalogUnavailable
        }

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https",
              http.url?.host?.lowercased() == "api.nuosike.com",
              responseData.count <= 12 * 1_024 * 1_024 else {
            throw AppSourceFailure.encryptedCatalogUnavailable
        }
        let limit = 10 * 1_024 * 1_024
        let whitespace: Set<UInt8> = [9, 10, 13, 32]
        if let first = responseData.first(where: { !whitespace.contains($0) }),
           first == 123 || first == 91 {
            guard responseData.count <= limit else { throw AppSourceFailure.encryptedCatalogUnavailable }
            return responseData
        }
        let base64 = Data(responseData.lazy.filter { !whitespace.contains($0) })
        guard let catalog = Data(base64Encoded: base64),
              !catalog.isEmpty, catalog.count <= limit else {
            throw AppSourceFailure.encryptedCatalogUnavailable
        }
        return catalog
    }

    private nonisolated static func cacheSourceList(_ entries: [AppSourceListEntry], at url: URL, catalogURL: URL) {
        guard let revision = AppSourceListCache.Revision(catalogURL: catalogURL) else { return }
        try? writeCatalogCache(AppSourceListCache(revision: revision, entries: entries), to: url)
    }

    private nonisolated static func writeCatalogCache<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private static var sourceUserAgentTask: Task<String?, Never>?

    /// Use the installed WebKit's mobile identity. Concurrent source requests share the probe.
    /// A failed probe leaves the header to URLSession and can be retried on a later request.
    private static func runtimeSourceUserAgent() async -> String? {
        if let sourceUserAgentTask { return await sourceUserAgentTask.value }
        let task = Task { @MainActor in
            let userAgent = try? await HardTimeout.run(seconds: 1.5) { @MainActor () -> String? in
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = .nonPersistent()
                configuration.defaultWebpagePreferences.preferredContentMode = .mobile
                let webView = WKWebView(frame: .zero, configuration: configuration)
                let raw = try await webView.evaluateJavaScript("navigator.userAgent") as? String
                guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                    return nil
                }
                return value
            }
            if userAgent == nil { sourceUserAgentTask = nil }
            return userAgent
        }
        sourceUserAgentTask = task
        return await task.value
    }

    /// 接受 http / https；没写协议的按 https 补全，尽量不因为写法差异拒绝添加。
    private func reconcileDeviceCatalogAccess(_ catalog: AppSourceCatalogDocument, url: URL) async throws -> AppSourceCatalogDocument {
        guard !catalog.explicitlyAnonymousDevice,
              AppSourcePublishedAccess.cardMembershipText(catalog.deviceMembershipTerm) == nil,
              catalog.apps.contains(where: { app in app.isLocked && app.explicitDeviceAccess != false
                  && app.versions.contains(where: { $0.isPackageAddress || $0.externalAction(relativeTo: url) != nil }) })
              else { return catalog }
        do {
            let lookup = try await fetchCatalog(from: url)
            guard let publicCatalog = lookup.document, !lookup.isDeviceResponse else { return catalog }
            var result = catalog
            let count = result.applyDeviceOnlyLinks(relativeTo: url, publicCatalog: publicCatalog)
            await diagnostic("应用源设备授权：host=\(url.host ?? "unknown")，设备目录新增授权项目=\(count)")
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return catalog
        }
    }

    /// 目录里仍有锁标记时，带配对 UDID 再查一次，补回「已按 UDID 兑换解锁」的授权。
    ///
    /// 不少第三方源把授权放在 POST 里返回：不带 UDID 的 GET 目录永远显示「未解锁」。
    /// 用户明明已按 UDID 兑换过解锁码，Seal 里却仍然要求解锁，就是这一步缺失。
    /// 设备公告与入口可单独采纳。只有确认解锁了目录中的已锁应用，才用设备目录替换公共目录。
    private func catalogApplyingDeviceUnlock(
        from url: URL,
        document: AppSourceCatalogDocument,
        deviceIdentifier: String?,
        receivedDeviceQuery: Bool,
        postDoesNotIdentifyDevice: Bool = false
    ) async throws -> AppSourceCatalogDocument {
        guard url.scheme == "https", let deviceIdentifier, !deviceIdentifier.isEmpty,
              !AppSourceAddress.isStaticCatalog(url) || document.offersDeviceCatalog,
              document.offersDeviceCatalog || document.apps.contains(where: \.isLocked)
                || (receivedDeviceQuery && document.confirmsDevice(deviceIdentifier))
        else { return document }

        if receivedDeviceQuery, document.deviceLookupUsesQuery == true
            || (document.deviceLookupUsesQuery == nil && document.confirmsDevice(deviceIdentifier)) {
            var result = document
            result.deviceLookupUsesQuery = true
            result.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: true)
            if result.cardRedemptionUsesQuery == nil,
               let endpoint = result.resolvingCardUnlockURL(relativeTo: url).flatMap(URL.init(string:)),
               AppSourcePublishedAccess.isSameHTTPSCatalog(endpoint, url) {
                if postDoesNotIdentifyDevice {
                    result.cardRedemptionUsesQuery = true
                    return result
                }
                do {
                    let post = try await fetchCatalog(from: url, format: .ningSi, deviceIdentifier: deviceIdentifier)
                    if post.document?.explicitlyAnonymousDevice == true { result.cardRedemptionUsesQuery = true }
                } catch let failure as AppSourceFailure where failure.rejectsCatalogMethod {
                    result.cardRedemptionUsesQuery = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A temporary read failure does not prove which redemption method the source supports.
                }
            }
            return result
        }
        let useQuery = document.deviceLookupUsesQuery == true
        do {
            let fetch = try await fetchCatalog(from: url, format: useQuery ? .altStore : .ningSi,
                                               deviceIdentifier: deviceIdentifier)
            guard fetch.isDeviceResponse, var device = fetch.document else { return document }
            let postStatus = device.deviceMembershipTerm
            let queryStatus = document.deviceMembershipTerm
            let hasSpecificQueryStatus = !AppSourcePublishedAccess.isAnonymousMembershipStatus(queryStatus)
                && AppSourcePublishedAccess.cardMembershipText(queryStatus) != nil
            let postLosesQueryGrant = queryStatus.map { AppSourcePublishedAccess.membershipIsActive($0) } == true
                && postStatus.map { AppSourcePublishedAccess.membershipIsActive($0) } != true
            if !useQuery, receivedDeviceQuery, document.deviceLookupUsesQuery == nil,
               hasSpecificQueryStatus && (postLosesQueryGrant || AppSourcePublishedAccess.isAnonymousMembershipStatus(postStatus)) {
                var result = document
                result.deviceLookupUsesQuery = true
                if result.cardRedemptionUsesQuery == nil,
                   let endpoint = result.resolvingCardUnlockURL(relativeTo: url).flatMap(URL.init(string:)),
                   AppSourcePublishedAccess.isSameHTTPSCatalog(endpoint, url) {
                    result.cardRedemptionUsesQuery = true
                }
                result.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: true)
                return result
            }
            device.deviceLookupUsesQuery = useQuery
            device.apps = Self.mergingMissingCatalogEntries(device.apps, with: document.apps)
            return Self.mergingDeviceCatalog(device, with: document)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as AppSourceFailure where receivedDeviceQuery && failure.rejectsCatalogMethod {
            var result = document
            result.deviceLookupUsesQuery = true
            return result
        } catch {
            await diagnostic("应用源授权补查未完成，保留已读取目录：host=\(url.host ?? "unknown")")
            return document
        }
    }

    private static func mergingMissingCatalogEntries(_ received: [AppSourceApp], with previous: [AppSourceApp]) -> [AppSourceApp] {
        let identities = Set(received.lazy.map(\.sourceAccessIdentity))
        let ids = Set(received.lazy.map(\.id))
        return received + previous.filter { !identities.contains($0.sourceAccessIdentity) && !ids.contains($0.id) }
    }

    private static func mergingDeviceCatalog(
        _ device: AppSourceCatalogDocument, with catalog: AppSourceCatalogDocument
    ) -> AppSourceCatalogDocument {
        var result = device
        result.subtitle = device.subtitle ?? catalog.subtitle
        result.publishedMembershipTerm = device.publishedMembershipTerm ?? catalog.publishedMembershipTerm
        result.purchaseURLString = device.purchaseURLString ?? catalog.purchaseURLString
        result.webRedemptionURLString = device.webRedemptionURLString ?? catalog.webRedemptionURLString
        result.cardUnlockURLString = device.cardUnlockURLString ?? catalog.cardUnlockURLString
        result.cardRedemptionUsesQuery = device.cardRedemptionUsesQuery ?? catalog.cardRedemptionUsesQuery
        result.deviceLookupUsesQuery = device.deviceLookupUsesQuery ?? catalog.deviceLookupUsesQuery
        return result
    }

    private static func didUnlockApps(
        in updated: [AppSourceApp], previously old: [AppSourceApp], application: AppSourceApp? = nil
    ) -> Bool {
        if let application {
            return application.matchingSourceEntry(in: updated)?.hasSourceDownloadAccess == true
        }
        let locked = Set(old.lazy.filter(\.isLocked).map(\.sourceAccessIdentity))
        return updated.contains { app in
            app.hasSourceDownloadAccess && locked.contains(app.sourceAccessIdentity)
        }
    }

    private static func requiresDeviceIdentifier(for format: AppSourceFormat?) -> Bool {
        format == .ningSi || format == .kuka
    }

    /// 仅凭 URL 就能识别的设备感知源（例如库卡官方 appstore 入口）。
    private static func inferredSourceFormat(for url: URL) -> AppSourceFormat? {
        guard url.host?.lowercased() == "app.ioskuka.com",
              url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore" else {
            return nil
        }
        return .kuka
    }

    private static func isLiveContainerSource(_ source: AppSourceSubscription) -> Bool {
        isLiveContainerSourceURL(source.sourceURL)
            || [source.name, source.subtitle ?? ""].contains(where: containsLiveContainerIdentity)
    }

    private static func containsLiveContainerIdentity(_ value: String) -> Bool {
        let normalized = value.lowercased().replacingOccurrences(of: "-", with: "")
        return normalized.contains("livecontainer")
    }

    /// LiveContainer accepts AltStore-compatible JSON feeds, so their JSON shape
    /// alone cannot identify them. Reject its own URL/deep-link conventions and
    /// explicit LiveContainer feed URLs while leaving ordinary AltStore feeds valid.
    private static func isLiveContainerSourceURL(_ rawValue: String) -> Bool {
        var pending = [rawValue.trimmingCharacters(in: .whitespacesAndNewlines)]
        var visited = Set<String>()

        while let value = pending.popLast(), visited.insert(value).inserted, visited.count <= 8 {
            guard let components = URLComponents(string: value) else { continue }
            let scheme = components.scheme?.lowercased() ?? ""
            if scheme == "livecontainer" { return true }

            let host = components.host?.lowercased() ?? ""
            let path = components.path.lowercased().replacingOccurrences(of: "-", with: "")
            let pathSegments = components.path
                .split(separator: "/")
                .map { String($0).lowercased().replacingOccurrences(of: "-", with: "") }
            if host.contains("livecontainer") || pathSegments.contains(where: { $0.contains("livecontainer") }) {
                return true
            }

            if components.queryItems?.contains(where: { $0.name.caseInsensitiveCompare("live") == .orderedSame }) == true {
                return true
            }

            // The official stable and nightly AltStore feeds are hosted under
            // LiveContainer/LiveContainer/releases as apps.json / apps_nightly.json.
            if (host == "github.com" || host == "raw.githubusercontent.com"),
               path.contains("/livecontainer/livecontainer/"),
               (path.hasSuffix("apps.json") || path.hasSuffix("apps_nightly.json")) {
                return true
            }

            for item in components.queryItems ?? [] where ["url", "source", "sourceurl"].contains(item.name.lowercased()) {
                if let nested = item.value, nested.isEmpty == false {
                    pending.append(nested)
                }
            }
        }
        return false
    }

    private nonisolated static func isZipArchive(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4),
              header.count >= 4 else {
            return false
        }
        return header[header.startIndex] == 0x50
            && header[header.index(after: header.startIndex)] == 0x4B
    }

}

private enum AppSourceFailure: LocalizedError {
    case invalidURL
    case duplicate
    case unsupportedLiveContainerSource
    case sourceUnavailable
    case catalogHTTPStatus(Int)
    case sourceTimedOut
    case officialCatalogTimedOut
    case invalidCatalog
    case catalogPasswordRequired
    case githubSourceRateLimited
    case githubExportRequiresDownload
    case catalogDeviceMismatch
    case encryptedCatalogUnavailable
    case encryptedCatalogTimedOut
    case unsupportedEncryptedCatalog
    case couldNotSave
    case invalidDownloadURL
    case ambiguousDownloadVersion
    case downloadFailed
    case downloadBusy
    case sourceFileServiceUnavailable
    case downloadAuthorizationRequired
    case memberDownloadLinkUnavailable
    case downloadNotFound
    case downloadRateLimited
    case incompleteDownload
    case checksumMismatch
    case invalidPackage
    case protectedPackagePlaceholder
    case invalidDirectPackage
    case downloadWebPage
    case sourceBusy
    case unsupportedUnlockProtocol
    case invalidUnlockCode
    case deviceNotPaired
    case invalidUnlockResponse
    case unlockRejected(String?)
    case unlockNotApplied
    case redemptionSessionRequired

    var isPlaceholder: Bool {
        if case .protectedPackagePlaceholder = self { return true }
        return false
    }

    var permitsAlternateDownloadLookup: Bool {
        switch self {
        case .sourceUnavailable, .sourceTimedOut: true
        case .catalogHTTPStatus(let status): [404, 405, 419, 500, 502, 503, 504].contains(status)
        default: false
        }
    }

    var shouldRefreshDownloadLink: Bool {
        switch self {
        case .protectedPackagePlaceholder, .downloadAuthorizationRequired, .downloadNotFound: true
        default: false
        }
    }

    var rejectsCatalogMethod: Bool {
        guard case .catalogHTTPStatus(let status) = self else { return false }
        return [404, 405, 419, 501].contains(status)
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL: "请输入有效的应用源地址（支持 HTTP / HTTPS）。"
        case .duplicate: "这个应用源已经添加。"
        case .unsupportedLiveContainerSource: "这是 LiveContainer 专用源，不能添加到 Seal。"
        case .sourceUnavailable: "暂时无法读取应用源，请检查地址和网络后重试。"
        case .catalogHTTPStatus(let status):
            status == 401 || status == 403
                ? "源站拒绝访问（HTTP \(status)）。请在源站完成验证，或联系维护者。"
                : "源站返回 HTTP \(status)，无法刷新目录。"
        case .sourceTimedOut: "应用源响应较慢，列表已保留；请稍后点击右上角重试。"
        case .officialCatalogTimedOut: "官方源响应超时，请稍后重试。"
        case .invalidCatalog: "无法识别该应用源内容，请确认地址指向应用源 JSON。"
        case .catalogPasswordRequired: "此页面需要访问密码。请向源维护者获取订阅直链。"
        case .githubSourceRateLimited: "GitHub 请求达到频率上限，请稍后刷新。"
        case .githubExportRequiresDownload: "请先在 Seal 内下载，再从下载中心导出到 LiveContainer。"
        case .catalogDeviceMismatch: "源站返回的设备与本机配对记录不一致，请刷新后重试。"
        case .encryptedCatalogUnavailable: "暂时无法读取这个加密应用源，请检查网络后重试。"
        case .encryptedCatalogTimedOut: "加密应用源响应较慢，列表已保留；请稍后重试。"
        case .unsupportedEncryptedCatalog: "这个应用源使用了暂不支持的加密格式，请联系源维护者获取标准 JSON 地址。"
        case .couldNotSave: "应用源暂时无法保存，请稍后重试。"
        case .invalidDownloadURL: "这个应用暂时没有可用的下载地址。"
        case .ambiguousDownloadVersion: "源站为这个版本提供了多个文件，无法确定原来选择的安装包。请重新选择版本。"
        case .downloadFailed: "下载失败，请检查网络后重试。"
        case .sourceFileServiceUnavailable: "源文件服务暂时无法提供下载，请稍后重试或联系源维护者。"
        case .downloadBusy: "已有应用正在下载，请完成或取消后重试。"
        case .downloadAuthorizationRequired: "应用源未授权此次下载，请返回刷新应用源；仍不可用时，请检查源授权是否有效。"
        case .memberDownloadLinkUnavailable: "该版本暂不可下载。"
        case .downloadNotFound: "源文件已下架或下载地址已失效，请返回刷新应用源。"
        case .downloadRateLimited: "应用源请求过于频繁，请稍后重试。"
        case .incompleteDownload: "下载文件不完整，请重新获取。"
        case .checksumMismatch: "下载文件校验失败，请重新获取。"
        case .invalidPackage: "下载内容不是有效的 IPA 或插件文件，请联系应用源维护者。"
        case .protectedPackagePlaceholder: "源站返回了占位文件，无法下载实际 IPA。请联系源维护者。"
        case .invalidDirectPackage: "下载内容不是有效的 IPA 或 ZIP 包。"
        case .downloadWebPage: "这个链接打开的是网页或分享页，请复制 IPA 文件的实际下载地址。"
        case .sourceBusy: "应用源正在刷新，请稍后再试。"
        case .unsupportedUnlockProtocol: "这个应用源没有提供 Seal 可识别的卡密解锁方式。"
        case .invalidUnlockCode: "请输入有效的卡密。"
        case .deviceNotPaired: "请先在「我的」→「设备」确认设备信息，再试一次。"
        case .invalidUnlockResponse: "应用源没有返回有效的解锁结果，请稍后重试。"
        case .unlockRejected(let message): message ?? "卡密未通过验证，请检查后重试。"
        case .redemptionSessionRequired: "源站要求通过它的授权流程兑换卡密。请使用源方提供的兑换方式，完成后返回刷新。"
        case .unlockNotApplied: "卡密已通过，但应用源尚未开放应用。请确认卡密对应此设备后重试。"
        }
    }
}

/// 官方源设备授权快照。恢复时核对设备，并分别验证会员和下载地址的有效期。
private struct AuthorizedOfficialCatalog: Codable {
    var deviceKey: String?
    var deviceIdentifier: String? = nil // 旧版缓存兼容。新快照只写入摘要。
    var revision: String?
    var savedAt: Date
    var locks: [Bool]
    var source: AppSourceSubscription

    func matches(_ identifier: String?) -> Bool {
        guard let key = AppSourcesViewModel.catalogDeviceKey(identifier) else { return false }
        return (deviceKey ?? AppSourcesViewModel.catalogDeviceKey(deviceIdentifier)) == key
    }
}

private struct AppSourceUnlockResponse: Decodable {
    let code: Int?
    let ok: Bool?
    let message: String?

    private enum CodingKeys: String, CodingKey {
        case code, ok, msg, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = (try? container.decode(Int.self, forKey: .code))
            ?? (try? container.decode(String.self, forKey: .code)).flatMap(Int.init)
        ok = try? container.decode(Bool.self, forKey: .ok)
        message = (try? container.decode(String.self, forKey: .msg))
            ?? (try? container.decode(String.self, forKey: .message))
    }
}
