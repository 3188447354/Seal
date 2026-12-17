import Foundation

enum AppSourceFormat: String, Codable, Sendable {
    case altStore
    case ningSi
    case kuka
}

enum AppSourceProvider: String {
    case chaozan = "app.202597.xyz"
    case sign91 = "apt.91ios.fun"
    case global = "app.52913131.xyz"
    case qianxue = "yuan.sjzwwe.com"

    init?(catalogURL: URL?) {
        guard let catalogURL, catalogURL.scheme == "https", (catalogURL.port ?? 443) == 443,
              catalogURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore",
              let host = catalogURL.host?.lowercased() else { return nil }
        self.init(rawValue: host)
    }

    var lookupFormat: AppSourceFormat { self == .chaozan ? .ningSi : .altStore }
    var redemptionUsesQuery: Bool { self != .chaozan }

    func canonicalCatalogURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.path = self == .chaozan ? "/appstore/" : "/appstore"
        return components.url ?? url
    }
}

enum AppSourceAddress {
    static func subscription(_ input: String) -> URL? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let link = URLComponents(string: value), let scheme = link.scheme?.lowercased(),
           ["altstore", "sidestore", "esign"].contains(scheme) {
            guard ["source", "addsource"].contains(link.host?.lowercased() ?? ""),
                  link.user == nil, link.password == nil, link.port == nil,
                  let address = link.queryItems?.first(where: { $0.name.lowercased() == "url" })?.value,
                  address.lowercased().hasPrefix("https://") || address.lowercased().hasPrefix("http://")
            else { return nil }
            value = address
        }
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("//") { value = "https:" + value }
        if !value.contains("://") { value = "https://" + value }
        guard var parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.fragment = nil
        if parts.path.isEmpty { parts.path = "/" }
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.port == nil, host == "raw.githubusercontent.com" || host.hasSuffix(".github.io") {
            parts.scheme = "https"
        }
        if host == "github.com", parts.port == nil {
            parts.scheme = "https"
            let path = parts.percentEncodedPath.split(separator: "/")
            if path.count >= 5, path[2] == "blob" || path[2] == "raw", let file = path.last?.lowercased(),
               file.hasSuffix(".json") || file.hasSuffix(".json5") {
                // A browser URL serves HTML. Keep the ref and path encoded exactly once.
                parts.host = "raw.githubusercontent.com"
                parts.percentEncodedPath = "/" + (Array(path.prefix(2)) + path.dropFirst(3)).joined(separator: "/")
            }
        }
        guard let url = parts.url else { return nil }
        return GitHubReleaseAppSource(url: url)?.catalogURL
            ?? AppSourceProvider(catalogURL: url)?.canonicalCatalogURL(url) ?? url
    }

    static func upgraded(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http", url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = "https"
        if parts.port == 80 { parts.port = nil }
        return parts.url
    }

    /// A public directory may publish an HTTP Location even when served over
    /// HTTPS. Keep TLS on the next hop and stop if it would request the same URL.
    static func publicRedirect(from current: URL?, to destination: URL) -> URL? {
        guard destination.user == nil, destination.password == nil, destination.host?.isEmpty == false,
              let scheme = destination.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        if scheme == "http", current?.scheme?.lowercased() == "https" {
            guard let secure = upgraded(destination), secure != current else { return nil }
            return secure
        }
        return destination
    }

    static func isStaticCatalog(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return ["json", "json5"].contains(url.pathExtension.lowercased())
            || host == "raw.githubusercontent.com" || host.hasSuffix(".github.io")
    }
}

enum AppSourcePackageTransport {
    enum FileResponseKind: String {
        case archive, placeholder, page, other
    }

    static func classifyFileResponse(_ prefix: Data, mimeType: String?) -> FileResponseKind {
        if prefix.starts(with: [0x50, 0x4B]) { return .archive }
        if isProtectedPlaceholder(prefix) { return .placeholder }
        let markup = String(decoding: prefix.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased()
        if markup.hasPrefix("<!doctype html") || markup.hasPrefix("<html")
            || (mimeType == "text/html" && markup.hasPrefix("<")) { return .page }
        return .other
    }

    static func isProtectedPlaceholder(_ prefix: Data) -> Bool {
        let text = String(decoding: prefix.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        return text.lowercased().hasPrefix("protected package placeholder.")
    }

    static func isIOSQMCatalog(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == "https" && url.host?.lowercased() == "app.iosqm.top"
            && (url.port ?? 443) == 443
            && url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore"
    }

    static func isPublishedPlaceholderAddress(_ url: URL) -> Bool {
        // iOSQM labels its publicly published replacement files /decoy/*.ipa.
        url.host?.lowercased() == "app.iosqm.top" && (url.port ?? 443) == 443
            && url.pathComponents.count == 3 && url.pathComponents[1] == "decoy"
            && url.pathExtension.lowercased() == "ipa"
    }

    static func isUnexpired(_ url: URL, now: Date) -> Bool {
        let expiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "expires" }?.value
        guard let expiry, let seconds = TimeInterval(expiry), seconds.isFinite else { return true }
        return seconds > now.timeIntervalSince1970
    }

    static func hasFileExtension(_ url: URL) -> Bool {
        ["ipa", "tipa", "zip", "deb", "dylib"].contains(url.pathExtension.lowercased())
    }

    static func isQianxueLegacyFile(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && url.host == "103.236.52.42" && url.port == 5244
            && url.user == nil && url.password == nil && url.fragment == nil && hasFileExtension(url)
    }

    static func allows(_ url: URL, legacySource: Bool = false) -> Bool {
        guard url.host?.isEmpty == false, url.user == nil, url.password == nil, url.fragment == nil else {
            return false
        }
        return url.scheme?.lowercased() == "https" || (legacySource && isQianxueLegacyFile(url))
    }
}

enum AppSourceExternalAction: Equatable, Sendable {
    case website(URL)
    case miniProgram(URL)

    static func legacyBrowserDownload(_ value: String?, relativeTo baseURL: URL?) -> Self? {
        guard let value, let url = URL(string: value, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "http", url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return .website(url)
    }

    var url: URL {
        switch self {
        case .website(let url), .miniProgram(let url): url
        }
    }

    var title: String {
        switch self {
        case .website: "打开链接"
        case .miniProgram: "打开微信"
        }
    }

    /// Only rewrite the scheme. Signed queries, fragments and percent escapes must survive the handoff.
    var browserDestinations: [URL] {
        guard case .website(let url) = self,
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return [] }
        guard scheme == "https",
              let safari = URL(string: "x-safari-https" + url.absoluteString.dropFirst(scheme.count)) else { return [url] }
        return [safari, url]
    }

    static func resolve(_ value: String?, relativeTo baseURL: URL? = nil, website: Bool = false) -> Self? {
        guard let value, let components = URLComponents(string: value),
              components.user == nil, components.password == nil else { return nil }
        if components.scheme == "weixin", components.host == "dl", components.port == nil,
           components.fragment == nil,
           components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "business",
           components.queryItems?.isEmpty == false {
            return components.url.map(Self.miniProgram)
        }
        if components.scheme == "nsk-sign", components.host == "web",
           components.port == nil, components.fragment == nil {
            // Legacy feeds may leave the nested URL query unescaped.
            let prefix = "nsk-sign://web?url="
            guard value.hasPrefix(prefix) else { return nil }
            let target = String(value.dropFirst(prefix.count))
            let unwrapped = target.hasPrefix("https://") ? target : (target.removingPercentEncoding ?? target)
            guard unwrapped.hasPrefix("https://") else { return nil }
            return secureSourceImageURL(unwrapped).map(Self.website)
        }
        guard website else { return nil }
        return secureSourceImageURL(value, relativeTo: baseURL).map(Self.website)
    }
}

struct AppSourceSubscription: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceURL: String
    var name: String
    var subtitle: String?
    var sourceDescription: String? = nil
    var iconURLString: String? = nil
    var headerURLString: String? = nil
    var websiteURLString: String? = nil
    var patreonURLString: String? = nil
    var purchaseURLString: String? = nil
    var tintColor: String? = nil
    var sourceFormat: AppSourceFormat? = nil
    var supportsInAppCardRedemption: Bool? = nil
    var webRedemptionURLString: String? = nil
    /// 源作者的 Mastodon 账号，AltStore 源格式的 `fediUsername`，形如 `user@instance`。
    var fediUsername: String? = nil
    /// AltStore 源的 `nsfw` 标记；官方源不使用，仅原样保留。
    var nsfw: Bool? = nil
    /// 源端勾选的「精选应用」标识，按源给出的顺序保留。
    var featuredAppIDs: [String]? = nil
    /// Server-owned group order, retained with the feed cache for stable UI ordering.
    var categoryOrder: [String]? = nil
    var apps: [AppSourceApp]
    var news: [AppSourceNewsItem]? = nil
    var updatedAt: Date
    var publishedMembershipTerm: String? = nil
    var cardUnlockURLString: String? = nil
    var cardRedemptionUsesQuery: Bool? = nil
    var deviceLookupUsesQuery: Bool? = nil
    var hasDeviceCatalogGrants: Bool? = nil
    var catalogDeviceKey: String? = nil

    enum DownloadResolutionError: Error {
        case invalidSource, applicationMissing, authorizationRequired, versionUnavailable, placeholderAddress, ambiguousVersion
    }

    struct DownloadResolution {
        let app: AppSourceApp
        let version: AppSourceVersion
        let url: URL
        let action: AppSourceExternalAction?
    }

    func resolveDownload(for app: AppSourceApp, version: AppSourceVersion, excluding rejectedURL: URL? = nil) throws -> (
        app: AppSourceApp, version: AppSourceVersion, url: URL
    ) {
        let result = try resolveAcquisition(for: app, version: version, excluding: rejectedURL, allowsExternalActions: false)
        return (result.app, result.version, result.url)
    }

    func resolveAcquisition(
        for app: AppSourceApp, version: AppSourceVersion, excluding rejectedURL: URL? = nil,
        allowsExternalActions: Bool = true
    ) throws -> DownloadResolution {
        guard let catalogURL = url else { throw DownloadResolutionError.invalidSource }
        guard let entry = app.matchingSourceEntry(in: apps) else { throw DownloadResolutionError.applicationMissing }
        guard !entry.isLocked else { throw DownloadResolutionError.authorizationRequired }

        let published = entry.compatibleVersions.compactMap { release -> DownloadResolution? in
            guard release.matchesSelectedDownload(version),
                  version.sha256 == nil || release.sha256 != nil else { return nil }
            let action = allowsExternalActions ? release.externalAction(relativeTo: catalogURL) : nil
            guard let link = action?.url ?? release.packageURL(relativeTo: catalogURL) else { return nil }
            return DownloadResolution(app: entry, version: release, url: link, action: action)
        }
        let usable = published.filter { $0.url != rejectedURL && !AppSourcePackageTransport.isPublishedPlaceholderAddress($0.url) }
        let exact = usable.filter { $0.version.matchesRelease(version) }
        let matches = exact.isEmpty ? usable : exact
        guard let first = matches.first else {
            throw published.isEmpty ? DownloadResolutionError.versionUnavailable : DownloadResolutionError.placeholderAddress
        }
        if matches.allSatisfy({ $0.url == first.url && $0.action == first.action && $0.version.sha256 == first.version.sha256 }) {
            return first
        }
        if let unchanged = matches.first(where: { $0.version == version }) {
            return unchanged
        }
        if let expectedHash = version.sha256?.lowercased(), !expectedHash.isEmpty {
            let sameContent = matches.filter { $0.version.sha256?.lowercased() == expectedHash }
            if sameContent.count == 1, let matching = sameContent.first {
                return matching
            }
        }
        throw DownloadResolutionError.ambiguousVersion
    }

    var cardMembershipTerm: String? {
        if let publishedMembershipTerm { return publishedMembershipTerm }
        let notices = [subtitle, sourceDescription].compactMap { $0 }
        if let term = AppSourcePublishedAccess.cardMembershipText(
            AppSourcePublishedAccess.membershipTerm(in: notices.joined(separator: "\n"))
        ) { return term }
        let deviceNotices = (news ?? []).filter {
            $0.identifier?.hasSuffix(".news.device") == true
                || ["设备信息", "设备授权信息", "会员信息"].contains($0.title)
        }
        let terms = Set(deviceNotices.compactMap {
            AppSourcePublishedAccess.cardMembershipText(AppSourcePublishedAccess.membershipTerm(in: $0.caption))
        })
        return terms.count == 1 ? terms.first : nil
    }

    var deviceAuthorizationStatus: String? {
        if let term = cardMembershipTerm {
            return AppSourcePublishedAccess.membershipIsActive(term) ? "已解锁" : nil
        }
        return hasDeviceCatalogGrants == true ? "已解锁" : nil
    }

    func shouldResolveMemberDownload(for app: AppSourceApp) -> Bool {
        guard deviceLookupUsesQuery != nil || hasDeviceCatalogGrants == true,
              app.isLocked, app.explicitDeviceAccess != false, app.patreonRequirement == nil,
              let term = cardMembershipTerm, app.selectedVersion != nil else { return false }
        return AppSourcePublishedAccess.membershipIsActive(term)
    }

    func reusableDownload(
        for app: AppSourceApp, version: AppSourceVersion, deviceKey: String?,
        allowsExternalActions: Bool, now: Date = .now
    ) -> DownloadResolution? {
        guard let result = try? resolveAcquisition(for: app, version: version,
                                                    allowsExternalActions: allowsExternalActions),
              version.sha256 == nil || version.sha256?.lowercased() == result.version.sha256?.lowercased()
        else { return nil }
        if result.app.requiresDeviceDownload || hasDeviceCatalogGrants == true
            || deviceLookupUsesQuery != nil || (cardMembershipTerm != nil && catalogDeviceKey != nil) {
            guard let catalogDeviceKey, catalogDeviceKey == deviceKey else { return nil }
            if let term = cardMembershipTerm, !AppSourcePublishedAccess.membershipIsActive(term) { return nil }
        }
        guard result.action != nil || AppSourcePackageTransport.isUnexpired(result.url, now: now) else { return nil }
        return result
    }

    var announcement: String? {
        guard let subtitle, !subtitle.isEmpty else {
            return sourceDescription.map { removingDuplicateSourceNoticeLines($0) }
        }
        guard let sourceDescription, !sourceDescription.isEmpty, !subtitle.contains(sourceDescription) else {
            return removingDuplicateSourceNoticeLines(subtitle)
        }
        return removingDuplicateSourceNoticeLines(subtitle + "\n" + sourceDescription)
    }
    var url: URL? { URL(string: sourceURL) }
    var iconURL: URL? {
        secureSourceImageURL(iconURLString)
    }
    var headerURL: URL? { secureSourceImageURL(headerURLString) }
    var websiteURL: URL? { secureSourceImageURL(websiteURLString) }
    var patreonURL: URL? { secureSourceImageURL(patreonURLString) }
    var purchaseURL: URL? { AppSourceExternalAction.resolve(purchaseURLString, relativeTo: url, website: true)?.url }
    var webRedemptionURL: URL? { redemptionPage(for: nil) }

    func purchasePage(for app: AppSourceApp?) -> URL? {
        let text = accessAnnouncement(for: app)
        let announced = secureSourceImageURL(AppSourcePublishedAccess.announcedPurchase(in: text), relativeTo: url)
        let candidates = [app?.purchaseURL, purchaseURL, announced]
        if let match = candidates.compactMap({ $0 }).first(where: Self.isPurchasePage) { return match }
        if isKukaSource { return URL(string: "https://fk.ioskuka.com/") }
        guard app == nil else { return nil }
        let appPages = Set(apps.lazy.compactMap(\.purchaseURL).filter(Self.isPurchasePage))
        return appPages.count == 1 ? appPages.first : nil
    }

    func redemptionPage(for app: AppSourceApp?) -> URL? {
        if isKukaSource { return URL(string: "https://ioskuka.com/activate/") }
        let text = accessAnnouncement(for: app)
        let knownAppLink = app?.purchaseURL.flatMap {
            AppSourcePublishedAccess.looksLikeRedemption($0.absoluteString) ? $0 : nil
        }
        let candidates = [app?.redemptionURLString, knownAppLink?.absoluteString, webRedemptionURLString,
                          cardUnlockURLString, AppSourcePublishedAccess.announcedRedemption(in: text)]
        return candidates.compactMap { secureSourceImageURL($0, relativeTo: url) }
            .first { !Self.isCatalogUnlockEndpoint($0) && $0 != url && $0 != cardUnlockEndpoint(for: app) }
    }

    func cardUnlockEndpoint(for app: AppSourceApp?) -> URL? {
        guard let url, url.scheme == "https" else { return nil }
        let candidates = [cardUnlockURLString, webRedemptionURLString, app?.redemptionURLString]
        if let explicit = candidates.compactMap({ secureSourceImageURL($0, relativeTo: url) })
            .first(where: { Self.isCatalogUnlockEndpoint($0) || cardRedemptionUsesQuery != nil }) {
            if let provider = AppSourceProvider(catalogURL: explicit) {
                return provider.canonicalCatalogURL(explicit)
            }
            return explicit
        }
        if let provider = AppSourceProvider(catalogURL: url) {
            return provider.canonicalCatalogURL(url)
        }
        return supportsInAppCardRedemption == true || cardRedemptionUsesQuery != nil || isKukaSource ? url : nil
    }

    private static func isCatalogUnlockEndpoint(_ url: URL) -> Bool {
        url.deletingPathExtension().lastPathComponent.lowercased() == "appstore"
    }

    var sourceSite: URL? {
        if let websiteURL { return websiteURL }
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.scheme?.lowercased() == "https" else { return nil }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func accessAnnouncement(for app: AppSourceApp?) -> String {
        [app?.subtitle, app?.localizedDescription, announcement].compactMap { $0 }.joined(separator: "\n")
    }

    private static func isPurchasePage(_ url: URL) -> Bool {
        let route = url.deletingPathExtension().lastPathComponent.lowercased()
        return route != "appstore" && !AppSourcePublishedAccess.looksLikeRedemption(url.absoluteString)
    }

    /// `user@instance` 或直接给完整地址两种写法都接受。
    var fediURL: URL? {
        guard let raw = fediUsername?.trimmingCharacters(in: .whitespacesAndNewlines), raw.isEmpty == false else {
            return nil
        }
        if raw.lowercased().hasPrefix("https://"), let url = URL(string: raw) {
            return url
        }
        let parts = raw.split(separator: "@", omittingEmptySubsequences: true)
        guard parts.count == 2, parts[1].contains(".") else { return nil }
        return URL(string: "https://\(parts[1])/@\(parts[0])")
    }

    var isKukaSource: Bool {
        guard let url else { return sourceFormat == .kuka }
        return sourceFormat == .kuka
            || (url.host?.lowercased() == "app.ioskuka.com" && url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore")
    }

    func accessURL(for app: AppSourceApp) -> URL? {
        if isKukaSource, app.isLocked {
            return URL(string: "https://ioskuka.com/activate/")
        }
        return secureSourceImageURL(app.redemptionURLString, relativeTo: url)
            ?? app.purchaseURL
            ?? app.patreonRequirement?.accessURL
            ?? (app.isLocked ? patreonURL : nil)
            ?? purchaseURL
            ?? secureSourceImageURL(webRedemptionURLString, relativeTo: url)
            ?? sourceSite
    }

}

enum SourcePluginKind: String, Codable, Sendable {
    case deb, dylib, zip
}

/// A single malformed item must not invalidate its siblings. Preserve an explicit
/// empty list, but distinguish it from a nonempty list of unreadable entries.
private struct SourceItems<Element: Decodable>: Decodable {
    private struct Item: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }

    let entries: [Element]
    let wasEmpty: Bool

    init(from decoder: Decoder) throws {
        if var list = try? decoder.unkeyedContainer() {
            var values: [Element] = []
            wasEmpty = list.isAtEnd
            while !list.isAtEnd {
                if let value = try list.decode(Item.self).value { values.append(value) }
            }
            entries = values
        } else {
            let map = try decoder.container(keyedBy: DynamicCodingKey.self)
            wasEmpty = map.allKeys.isEmpty
            entries = map.allKeys.sorted { $0.stringValue < $1.stringValue }
                .compactMap { try? map.decode(Element.self, forKey: $0) }
        }
    }
}

struct AppSourceApp: Codable, Equatable, Hashable, Identifiable, Sendable {
    let name: String
    let bundleIdentifier: String?
    let developerName: String?
    let subtitle: String?
    let localizedDescription: String?
    let category: String?
    let tintColor: String?
    let marketplaceID: String?
    let iconURLString: String?
    let purchaseURLString: String?
    let redemptionURLString: String?
    let screenshots: [AppSourceScreenshot]
    private(set) var versions: [AppSourceVersion]
    let appPermissions: AppSourcePermissionDisclosure?
    let permissions: [AppSourcePermissionItem]
    let patreonRequirement: AppSourcePatreonRequirement?
    private(set) var isLocked: Bool
    private(set) var explicitDeviceAccess: Bool?

    let requiresDeviceDownload: Bool

    var sourceAccessIdentity: String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty { return "bundle:" + bundleIdentifier.lowercased() }
        let iconPath = iconURLString.flatMap { URL(string: $0)?.path } ?? ""
        return "name:\(name.lowercased())|\(iconPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
    }

    func publicOfficialMetadata(relativeTo baseURL: URL) -> Self {
        var app = metadataWithoutDownloadLinks
        let hasSignedDeviceLink = versions.contains { version in
            guard let link = version.packageURL(relativeTo: baseURL), link.host == baseURL.host else { return false }
            return URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?
                .contains { $0.name == "grant" && $0.value?.isEmpty == false } == true
        }
        if requiresDeviceDownload || hasSignedDeviceLink {
            app.isLocked = true
            app.explicitDeviceAccess = nil
        }
        return app
    }

    var hasSourceDownloadAccess: Bool {
        !isLocked && compatibleVersions.contains { version in
            version.isPackageAddress || version.externalAction() != nil
        }
    }

    func retainingDeviceGrant(from previous: Self) -> Self {
        guard isLocked, explicitDeviceAccess == nil, !previous.isLocked,
              previous.requiresDeviceDownload, patreonRequirement == nil,
              versions.contains(where: { version in previous.versions.contains { $0.matchesRelease(version) } })
        else { return self }
        var app = metadataWithoutDownloadLinks
        app.isLocked = false
        app.versions = app.versions.map { release in
            let matches = previous.versions.filter {
                $0.matchesRelease(release) && $0.sha256?.lowercased() == release.sha256?.lowercased()
            }
            return matches.count == 1 ? matches[0] : release
        }
        return app
    }

    func applyingDeviceDownloadAccess(
        relativeTo sourceURL: URL, allowsExternalActions: Bool, accessPageURLs: [URL] = [],
        eligibleRelease: (AppSourceVersion) -> Bool = { _ in true }
    ) -> Self {
        guard isLocked, explicitDeviceAccess != false, versions.contains(where: { version in
            guard eligibleRelease(version) else { return false }
            if let url = version.packageURL(relativeTo: sourceURL),
               AppSourcePackageTransport.isPublishedPlaceholderAddress(url) { return false }
            if allowsExternalActions, let action = version.externalAction(relativeTo: sourceURL) {
                let excluded = [sourceURL] + accessPageURLs
                    + [purchaseURLString, redemptionURLString].compactMap { secureSourceImageURL($0, relativeTo: sourceURL) }
                return !excluded.contains { candidate in
                    action.url.host?.lowercased() == candidate.host?.lowercased()
                        && action.url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            == candidate.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                }
            }
            guard let url = version.packageURL(relativeTo: sourceURL),
                  url.path != "/", !url.path.isEmpty else { return false }
            if var link = URLComponents(url: url, resolvingAgainstBaseURL: false),
               var catalog = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false) {
                link.query = nil
                catalog.query = nil
                if AppSourcePublishedAccess.isSameHTTPSCatalog(link.url, catalog.url) { return false }
            }
            return url != sourceURL
        }) else { return self }
        var app = self
        app.isLocked = false
        return app
    }

    func matchingSourceEntry(in entries: [Self]) -> Self? {
        let identity = sourceAccessIdentity
        let matches = entries.filter { $0.sourceAccessIdentity == identity }
        if matches.count == 1 { return matches.first }
        let entryID = id
        if let exact = matches.first(where: { $0.id == entryID }) { return exact }
        guard !versions.isEmpty else { return nil }
        // Paid entries can gain or rotate URLs while the release itself stays the same.
        let releases = matches.filter { entry in
            entry.name == name && entry.versions.count == versions.count
                && zip(entry.versions, versions).allSatisfy { $0.matchesRelease($1) }
        }
        return releases.count == 1 ? releases.first : nil
    }

    var id: String {
        let versionKey = versions.map {
            "\($0.version ?? "")|\($0.buildVersion ?? "")|\($0.downloadURLString ?? "")"
        }.joined(separator: ";")
        return "\(bundleIdentifier?.lowercased() ?? "")|\(name)|\(iconURLString ?? "")|\(versionKey)"
    }

    var iconURL: URL? {
        secureSourceImageURL(iconURLString)
    }

    var purchaseURL: URL? {
        AppSourceExternalAction.resolve(purchaseURLString, website: true)?.url
    }

    func advertisesPlugin(version: AppSourceVersion?) -> Bool {
        let category = category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = version?.downloadURL?.pathExtension.lowercased()
        if ext == "ipa" { return false }
        return ext == "deb" || ext == "dylib"
            || ["插件", "tweak", "tweaks", "plugin", "plugins"].contains(category ?? "")
    }

    var compatibleVersions: [AppSourceVersion] {
        // AltStore/SideStore use the first compatible version as latest.
        versions.filter(\.supportsCurrentOS)
    }

    var selectedVersion: AppSourceVersion? { versions.first(where: \.supportsCurrentOS) }

    /// Whether the source marks this entry as not requiring an unlock.
    /// Download availability is displayed separately by the existing action.
    var doesNotRequireUnlock: Bool { isLocked == false }

    init(
        name: String,
        bundleIdentifier: String?,
        developerName: String?,
        subtitle: String? = nil,
        localizedDescription: String?,
        category: String? = nil,
        tintColor: String? = nil,
        marketplaceID: String? = nil,
        iconURLString: String?,
        purchaseURLString: String? = nil,
        redemptionURLString: String? = nil,
        screenshots: [AppSourceScreenshot] = [],
        versions: [AppSourceVersion],
        appPermissions: AppSourcePermissionDisclosure? = nil,
        permissions: [AppSourcePermissionItem] = [],
        patreonRequirement: AppSourcePatreonRequirement? = nil,
        isLocked: Bool? = nil,
        explicitDeviceAccess: Bool? = nil,
        requiresDeviceDownload: Bool = false
    ) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.developerName = developerName
        self.subtitle = subtitle
        self.localizedDescription = localizedDescription
        self.category = category
        self.tintColor = tintColor
        self.marketplaceID = marketplaceID
        self.iconURLString = iconURLString
        self.purchaseURLString = purchaseURLString
        self.redemptionURLString = redemptionURLString
        self.screenshots = screenshots
        self.versions = versions
        self.appPermissions = appPermissions
        self.permissions = permissions
        self.patreonRequirement = patreonRequirement
        self.isLocked = isLocked ?? (patreonRequirement != nil)
        self.explicitDeviceAccess = explicitDeviceAccess
        self.requiresDeviceDownload = requiresDeviceDownload
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = nonEmptyString(from: container, forKeys: [
            .bundleIdentifier, .bundleID, .bundleId, .bundle_id, .identifier
        ])
        let title = nonEmptyString(from: container, forKeys: [.name, .appName, .title])
            ?? (try? container.decode(Int.self, forKey: .name)).map(String.init)
        name = title ?? bundleIdentifier ?? "未命名应用"
        developerName = nonEmptyString(from: container, forKeys: [.developerName])
        subtitle = nonEmptyString(from: container, forKeys: [.subtitle])
        localizedDescription = nonEmptyString(from: container, forKeys: [.localizedDescription, .description, .versionDescription])
        category = decodeSourceCategory(from: container, categoryKey: .category, typeKey: .type)
        tintColor = nonEmptyString(from: container, forKeys: [.tintColor])
        marketplaceID = nonEmptyString(from: container, forKeys: [.marketplaceID])
        iconURLString = nonEmptyString(from: container, forKeys: [.iconURL, .iconURLString, .iconUrl, .icon_url, .icon])
        purchaseURLString = nonEmptyString(from: container, forKeys: [
            .payURL, .payUrl, .checkoutURL, .purchaseURL, .purchaseLink,
            .membershipURL, .subscriptionURL, .subscribeURL
        ])
        redemptionURLString = nonEmptyString(from: container, forKeys: [.redeemURL, .redemptionURL, .activationURL, .unlockURL])
        if let groups = try? container.decode(AppSourceScreenshotGroups.self, forKey: .screenshots),
           !groups.all.isEmpty {
            screenshots = groups.all
        } else {
            let objects = (try? container.decode(SourceItems<AppSourceScreenshot>.self, forKey: .screenshots))?.entries ?? []
            screenshots = objects.isEmpty
                ? (try? container.decode(SourceItems<AppSourceScreenshot>.self, forKey: .screenshotURLs))?.entries ?? []
                : objects
        }
        appPermissions = try? container.decode(AppSourcePermissionDisclosure.self, forKey: .appPermissions)
        permissions = (try? container.decode([AppSourcePermissionItem].self, forKey: .permissions)) ?? []
        patreonRequirement = try? container.decode(AppSourcePatreonRequirement.self, forKey: .patreon)
        let paid = decodeExplicitBoolean(from: container, forKeys: [
            .lock, .paid, .isPaid, .purchaseRequired, .requiresPurchase,
            .requiresSubscription, .isPatreonOnly, .patreonOnly
        ])
        let deviceLock = decodeExplicitBoolean(from: container, forKeys: [.locked, .isLocked])
        explicitDeviceAccess = decodeExplicitBoolean(from: container, forKeys: [.unlocked, .isUnlocked], positiveMeansUnlocked: true)
            ?? deviceLock.map { !$0 }
        isLocked = explicitDeviceAccess.map { !$0 } ?? paid
            ?? (decodeBoolean(from: container, forKey: .patreon) || patreonRequirement != nil)

        requiresDeviceDownload = decodeBoolean(from: container, forKey: .requiresDeviceDownload)
            || paid == true || explicitDeviceAccess == true || patreonRequirement != nil

        // Prefer a valid versions list. Some feeds also publish a legacy release
        // at the app level when versions is null, empty, or not yet populated.
        let releases = (try? container.decode(SourceItems<AppSourceVersion>.self, forKey: .versions))?
            .entries.filter(\.hasCatalogData) ?? []
        if releases.isEmpty, let single = try? container.decode(AppSourceVersion.self, forKey: .versions),
           single.hasCatalogData {
            versions = [single]
        } else if releases.isEmpty {
            let direct = try AppSourceVersion(from: decoder)
            versions = direct.hasCatalogData ? [direct] : []
        } else {
            versions = releases
        }
        guard title != nil || bundleIdentifier != nil || versions.contains(where: { $0.downloadURLString != nil }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing app metadata"))
        }

        // NingSi marks publicly actionable link entries with lock=2.
        let linkMarker = (try? container.decode(Int.self, forKey: .lock)) == 2
            || (try? container.decode(String.self, forKey: .lock)) == "2"
        if linkMarker, explicitDeviceAccess != false,
           !versions.isEmpty, versions.allSatisfy({ $0.externalAction() != nil && $0.downloadURL?.scheme != "http" }) {
            isLocked = false
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encodeIfPresent(developerName, forKey: .developerName)
        try container.encodeIfPresent(subtitle, forKey: .subtitle)
        try container.encodeIfPresent(localizedDescription, forKey: .localizedDescription)
        try container.encodeIfPresent(category, forKey: .category)
        try container.encodeIfPresent(tintColor, forKey: .tintColor)
        try container.encodeIfPresent(marketplaceID, forKey: .marketplaceID)
        try container.encodeIfPresent(iconURLString, forKey: .iconURL)
        try container.encodeIfPresent(purchaseURLString, forKey: .purchaseURL)
        try container.encodeIfPresent(redemptionURLString, forKey: .redemptionURL)
        try container.encode(screenshots, forKey: .screenshots)
        try container.encode(versions, forKey: .versions)
        try container.encodeIfPresent(appPermissions, forKey: .appPermissions)
        try container.encode(permissions, forKey: .permissions)
        try container.encodeIfPresent(patreonRequirement, forKey: .patreon)
        try container.encode(isLocked, forKey: .lock)
        if requiresDeviceDownload { try container.encode(true, forKey: .requiresDeviceDownload) }
        try container.encodeIfPresent(explicitDeviceAccess, forKey: .isUnlocked)
    }

    private enum CodingKeys: String, CodingKey {
        case name, appName, title
        case bundleIdentifier, bundleID, bundleId, bundle_id
        case iconUrl, icon_url, icon
        case identifier
        case developerName
        case subtitle
        case localizedDescription
        case description
        case versionDescription
        case category
        case type
        case tintColor
        case marketplaceID
        case iconURL
        case iconURLString
        case purchaseURL
        case purchaseLink
        case redeemURL
        case redemptionURL
        case activationURL
        case payURL
        case payUrl
        case checkoutURL
        case unlockURL
        case membershipURL
        case subscriptionURL
        case subscribeURL
        case screenshots
        case screenshotURLs
        case versions
        case appPermissions
        case permissions
        case requiresDeviceDownload
        case lock
        case locked
        case isLocked
        case unlocked
        case isUnlocked
        case paid
        case isPaid
        case purchaseRequired
        case requiresPurchase
        case requiresSubscription
        case isPatreonOnly
        case patreonOnly
        case patreon
    }

    func resolvingCategory(_ value: String?) -> AppSourceApp {
        AppSourceApp(
            name: name,
            bundleIdentifier: bundleIdentifier,
            developerName: developerName,
            subtitle: subtitle,
            localizedDescription: localizedDescription,
            category: value,
            tintColor: tintColor,
            marketplaceID: marketplaceID,
            iconURLString: iconURLString,
            purchaseURLString: purchaseURLString,
            redemptionURLString: redemptionURLString,
            screenshots: screenshots,
            versions: versions,
            appPermissions: appPermissions,
            permissions: permissions,
            patreonRequirement: patreonRequirement,
            isLocked: isLocked,
            explicitDeviceAccess: explicitDeviceAccess,
            requiresDeviceDownload: requiresDeviceDownload
        )
    }
}

struct AppSourcePatreonRequirement: Codable, Equatable, Hashable, Sendable {
    let pledge: Double?
    let currency: String?
    let benefit: String?
    let tiers: [String]?
    let accessURLString: String?

    var accessURL: URL? { secureSourceImageURL(accessURLString) }

    private enum CodingKeys: String, CodingKey {
        case pledge
        case currency
        case benefit
        case tiers
        case url
        case urlString
        case payURL
        case payUrl
        case checkoutURL
        case purchaseURL
        case unlockURL
        case accessURLString
    }

    init(
        pledge: Double? = nil,
        currency: String? = nil,
        benefit: String? = nil,
        tiers: [String]? = nil,
        accessURLString: String? = nil
    ) {
        self.pledge = pledge
        self.currency = currency
        self.benefit = benefit
        self.tiers = tiers
        self.accessURLString = accessURLString
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pledge = try? container.decode(Double.self, forKey: .pledge)
        currency = nonEmptyString(from: container, forKeys: [.currency])
        benefit = nonEmptyString(from: container, forKeys: [.benefit])
        tiers = try? container.decode([String].self, forKey: .tiers)
        accessURLString = nonEmptyString(from: container, forKeys: [
            .url, .urlString, .payURL, .payUrl, .checkoutURL,
            .purchaseURL, .unlockURL, .accessURLString
        ])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(pledge, forKey: .pledge)
        try container.encodeIfPresent(currency, forKey: .currency)
        try container.encodeIfPresent(benefit, forKey: .benefit)
        try container.encodeIfPresent(tiers, forKey: .tiers)
        try container.encodeIfPresent(accessURLString, forKey: .accessURLString)
    }

    func resolvingURLs(relativeTo sourceURL: URL) -> AppSourcePatreonRequirement {
        AppSourcePatreonRequirement(
            pledge: pledge,
            currency: currency,
            benefit: benefit,
            tiers: tiers,
            accessURLString: secureSourceImageURL(accessURLString, relativeTo: sourceURL)?.absoluteString
        )
    }
}

struct AppSourceVersion: Codable, Equatable, Hashable, Sendable {
    let version: String?
    let marketingVersion: String?
    let buildVersion: String?
    let date: String?
    let localizedDescription: String?
    let downloadURLString: String?
    let size: Int64?
    let minOSVersion: String?
    let maxOSVersion: String?
    let sha256: String?
    /// AltStore PAL 的 ADP 资源地址；Seal 只保留字段，不参与下载。
    let assetURLs: [String]?
    let opensDownloadInBrowser: Bool

    func externalAction(relativeTo baseURL: URL? = nil) -> AppSourceExternalAction? {
        if opensDownloadInBrowser,
           let legacy = AppSourceExternalAction.legacyBrowserDownload(downloadURLString, relativeTo: baseURL) {
            return legacy
        }
        if !opensDownloadInBrowser, let downloadURL, AppSourcePackageTransport.hasFileExtension(downloadURL) {
            return nil
        }
        return AppSourceExternalAction.resolve(downloadURLString, relativeTo: baseURL, website: opensDownloadInBrowser)
            ?? AppSourceExternalAction.legacyBrowserDownload(downloadURLString, relativeTo: baseURL)
    }

    var isPackageAddress: Bool {
        guard !opensDownloadInBrowser, let downloadURL else { return false }
        switch downloadURL.scheme?.lowercased() {
        case nil, "https": return true
        case "http": return AppSourcePackageTransport.hasFileExtension(downloadURL)
        default: return false
        }
    }

    func packageURL(relativeTo baseURL: URL) -> URL? {
        guard isPackageAddress, let downloadURLString,
              let url = URL(string: downloadURLString, relativeTo: baseURL)?.absoluteURL else { return nil }
        if AppSourcePackageTransport.allows(url) { return url }
        if AppSourceProvider(catalogURL: baseURL) == .qianxue,
           AppSourcePackageTransport.isQianxueLegacyFile(url) { return url }
        guard url.scheme?.lowercased() == "http", AppSourcePackageTransport.hasFileExtension(url),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url.flatMap { AppSourcePackageTransport.allows($0) ? $0 : nil }
    }

    /// Official download URLs rotate; match releases by catalog metadata, not signed query strings.
    func matchesRelease(_ other: Self) -> Bool {
        version == other.version && marketingVersion == other.marketingVersion
            && buildVersion == other.buildVersion && date == other.date
    }

    func matchesSelectedDownload(_ other: Self) -> Bool {
        if let sha256, let otherHash = other.sha256, sha256.caseInsensitiveCompare(otherHash) != .orderedSame {
            return false
        }
        return matchesRelease(other) || matchesDownloadBuild(other)
    }

    /// Device feeds can update publication dates while retaining the same build.
    fileprivate func matchesDownloadBuild(_ other: Self) -> Bool {
        guard let buildVersion, buildVersion == other.buildVersion,
              let release = marketingVersion ?? version,
              release == (other.marketingVersion ?? other.version) else { return false }
        if let sha256, let expectedHash = other.sha256 {
            return sha256.caseInsensitiveCompare(expectedHash) == .orderedSame
        }
        return true
    }

    var downloadURL: URL? {
        guard let downloadURLString else { return nil }
        return URL(string: downloadURLString)
    }

    func hasAcquisition(relativeTo base: URL?) -> Bool {
        if externalAction(relativeTo: base) != nil { return true }
        let target: URL?
        if let base {
            target = packageURL(relativeTo: base)
        } else {
            target = downloadURL.flatMap { isPackageAddress && AppSourcePackageTransport.allows($0) ? $0 : nil }
        }
        guard let target else { return false }
        return !AppSourcePackageTransport.isPublishedPlaceholderAddress(target)
    }

    var pickerTitle: String {
        guard let number = marketingVersion ?? version ?? buildVersion else { return "版本未知" }
        return number.lowercased().hasPrefix("v") ? number : "v" + number
    }

    fileprivate func resolvingRelativeLink(against base: URL) -> Self {
        guard let link = downloadURLString, downloadURL?.scheme == nil,
              let resolved = URL(string: link, relativeTo: base)?.absoluteURL,
              resolved.user == nil, resolved.password == nil else { return self }
        return Self(version: version, marketingVersion: marketingVersion, buildVersion: buildVersion,
                    date: date, localizedDescription: localizedDescription, downloadURLString: resolved.absoluteString,
                    size: size, minOSVersion: minOSVersion, maxOSVersion: maxOSVersion, sha256: sha256,
                    assetURLs: assetURLs, opensDownloadInBrowser: opensDownloadInBrowser)
    }

    /// AltStore displays marketingVersion when present; otherwise it combines
    /// the bundle version and build number for a useful version label.
    var displayVersion: String? {
        if let marketingVersion { return marketingVersion }
        guard let version else { return buildVersion.map { "(\($0))" } }
        guard let buildVersion, buildVersion.isEmpty == false else { return version }
        return "\(version) (\(buildVersion))"
    }

    private static let currentOSParts: [Int] = {
        let current = ProcessInfo.processInfo.operatingSystemVersion
        return [current.majorVersion, current.minorVersion, current.patchVersion]
    }()

    var supportsCurrentOS: Bool {
        if let minOSVersion, compareVersion(Self.currentOSParts, with: minOSVersion) == .orderedAscending {
            return false
        }
        if let maxOSVersion, compareVersion(Self.currentOSParts, with: maxOSVersion) == .orderedDescending {
            return false
        }
        return true
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func scalar(_ keys: [CodingKeys]) -> String? {
            for key in keys where container.contains(key) {
                if let value = nonEmptyString(from: container, forKeys: [key]) { return value }
                if let number = try? container.decode(Decimal.self, forKey: key) {
                    return NSDecimalNumber(decimal: number).stringValue
                }
            }
            return nil
        }
        version = scalar([.version, .versionName, .version_name])
        marketingVersion = scalar([.marketingVersion])
        buildVersion = scalar([.buildVersion, .versionCode, .version_code])
        date = nonEmptyString(from: container, forKeys: [.date, .versionDate, .version_date, .updatedAt])
        localizedDescription = nonEmptyString(from: container, forKeys: [.localizedDescription, .versionDescription])
        let action = (try? container.decode(PublishedAction.self, forKey: .getAction))
            ?? (try? container.decode(PublishedAction.self, forKey: .downloadAction))
        let webAction = action.flatMap { action in
            ["web", "website", "browser", "advertisement", "ad", "cloud", "miniprogram", "wechat"].contains(action.type.lowercased())
                ? action.url : nil
        }
        let packageAction = action.flatMap { action in
            ["download", "direct", "file", "package", "ipa"].contains(action.type.lowercased()) ? action.url : nil
        }
        let fileAddress = packageAction ?? nonEmptyString(from: container, forKeys: [.packageURL, .fileURL, .fileUrl])
        let publishedURL = nonEmptyString(from: container, forKeys: [
            .downloadURL, .downloadURLString, .downloadUrl, .download_url, .ipaURL, .ipaUrl, .ipa_url
        ])
        // A generic url often points to a product page. Only accept a file path here.
        let file = nonEmptyString(from: container, forKeys: [.url]).flatMap { value in
            URL(string: value).map(AppSourcePackageTransport.hasFileExtension) == true ? value : nil
        }
        let candidate = webAction ?? fileAddress ?? publishedURL ?? file
        downloadURLString = candidate.flatMap { value in
            ["", "null", "undefined", "#"].contains(value.lowercased()) ? nil : value
        }
        size = decodeInt64(from: container, forKey: .size)
        minOSVersion = scalar([.minOSVersion, .minOsVersion, .minimumOSVersion])
        maxOSVersion = scalar([.maxOSVersion, .maxOsVersion, .maximumOSVersion])
        let hash = nonEmptyString(from: container, forKeys: [.sha256, .sha256sum])
        sha256 = hash.map { value in
            let suffix = value.dropFirst(7)
            return value.lowercased().hasPrefix("sha256:") && suffix.count == 64 && suffix.allSatisfy(\.isHexDigit)
                ? String(suffix) : value
        }
        assetURLs = try? container.decode([String].self, forKey: .assetURLs)
        let hasDirectFile = downloadURLString.flatMap { URL(string: $0) }
            .map(AppSourcePackageTransport.hasFileExtension) ?? false
        opensDownloadInBrowser = webAction != nil
            || (fileAddress == nil && !hasDirectFile && decodeBoolean(from: container, forKey: .isLanZouCloud))
    }

    init(
        version: String?,
        marketingVersion: String? = nil,
        buildVersion: String?,
        date: String?,
        localizedDescription: String? = nil,
        downloadURLString: String?,
        size: Int64?,
        minOSVersion: String?,
        maxOSVersion: String?,
        sha256: String?,
        assetURLs: [String]? = nil,
        opensDownloadInBrowser: Bool = false
    ) {
        self.version = version
        self.marketingVersion = marketingVersion
        self.buildVersion = buildVersion
        self.date = date
        self.localizedDescription = localizedDescription
        self.downloadURLString = downloadURLString
        self.size = size
        self.minOSVersion = minOSVersion
        self.maxOSVersion = maxOSVersion
        self.sha256 = sha256
        self.assetURLs = assetURLs
        self.opensDownloadInBrowser = opensDownloadInBrowser
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(marketingVersion, forKey: .marketingVersion)
        try container.encodeIfPresent(buildVersion, forKey: .buildVersion)
        try container.encodeIfPresent(date, forKey: .date)
        try container.encodeIfPresent(localizedDescription, forKey: .localizedDescription)
        try container.encodeIfPresent(downloadURLString, forKey: .downloadURL)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(minOSVersion, forKey: .minOSVersion)
        try container.encodeIfPresent(maxOSVersion, forKey: .maxOSVersion)
        try container.encodeIfPresent(sha256, forKey: .sha256)
        try container.encodeIfPresent(assetURLs, forKey: .assetURLs)
        if opensDownloadInBrowser, let downloadURLString {
            try container.encode(PublishedAction(type: "web", url: downloadURLString), forKey: .downloadAction)
        }
    }

    private struct PublishedAction: Codable {
        let type: String
        let url: String
    }

    private enum CodingKeys: String, CodingKey {
        case versionName, version_name, versionCode, version_code, version_date, updatedAt
        case fileUrl, downloadUrl, download_url, ipaURL, ipaUrl, ipa_url, url
        case minOsVersion, minimumOSVersion, maxOsVersion, maximumOSVersion, sha256sum
        case getAction
        case downloadAction
        case version
        case marketingVersion
        case buildVersion
        case date
        case versionDate
        case localizedDescription
        case versionDescription
        case downloadURL
        case downloadURLString
        case packageURL
        case fileURL
        case size
        case minOSVersion
        case maxOSVersion
        case sha256
        case assetURLs
        case isLanZouCloud
    }

    var hasCatalogData: Bool {
        version != nil || marketingVersion != nil || buildVersion != nil || downloadURLString != nil || date != nil
    }
}

struct AppSourceScreenshot: Codable, Equatable, Hashable, Identifiable, Sendable {
    let urlString: String
    let width: Double?
    let height: Double?
    let device: String?

    var id: String { "\(device ?? "")|\(urlString)" }
    var url: URL? { secureSourceImageURL(urlString) }

    init(urlString: String, width: Double? = nil, height: Double? = nil, device: String? = nil) {
        self.urlString = urlString
        self.width = width
        self.height = height
        self.device = device
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let string = try? single.decode(String.self) {
            urlString = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlString.isEmpty else {
                throw DecodingError.dataCorruptedError(in: single, debugDescription: "Missing screenshot URL")
            }
            width = nil
            height = nil
            device = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let address = nonEmptyString(from: container, forKeys: [.imageURL, .url, .screenshotURL, .urlString]) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing screenshot URL"))
        }
        urlString = address
        width = try? container.decode(Double.self, forKey: .width)
        height = try? container.decode(Double.self, forKey: .height)
        device = nonEmptyString(from: container, forKeys: [.device])
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(urlString, forKey: .urlString)
        try container.encodeIfPresent(width, forKey: .width)
        try container.encodeIfPresent(height, forKey: .height)
        try container.encodeIfPresent(device, forKey: .device)
    }

    private enum CodingKeys: String, CodingKey {
        case urlString
        case imageURL
        case url
        case screenshotURL
        case width
        case height
        case device
    }
}

private struct AppSourceScreenshotGroups: Decodable {
    let iphone: [AppSourceScreenshot]
    let ipad: [AppSourceScreenshot]

    var all: [AppSourceScreenshot] {
        iphone.map { AppSourceScreenshot(urlString: $0.urlString, width: $0.width, height: $0.height, device: "iPhone") }
            + ipad.map { AppSourceScreenshot(urlString: $0.urlString, width: $0.width, height: $0.height, device: "iPad") }
    }

    private enum CodingKeys: String, CodingKey { case iphone; case ipad }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        iphone = (try? container.decode(SourceItems<AppSourceScreenshot>.self, forKey: .iphone))?.entries ?? []
        ipad = (try? container.decode(SourceItems<AppSourceScreenshot>.self, forKey: .ipad))?.entries ?? []
    }
}

/// Preserve the first occurrence and the original line separators. Empty and
/// whitespace-only lines are layout, so they never participate in deduplication.
/// 分割线行（`---` / `———` 等）同样不参与去重：公告常用同一条分割线分多段，
/// 按整行去重会把第二处以后的线整条删掉（正文看起来「分割线不显示」）。
func removingDuplicateSourceNoticeLines(_ text: String, alreadyShown: String? = nil) -> String {
    var seen = Set<Data>()
    if let alreadyShown, !alreadyShown.contains(where: \.isNewline) {
        seen.insert(Data(alreadyShown.utf8))
    }
    var result = ""
    var start = text.startIndex
    func appendLine(endingAt end: String.Index, separatorEnd: String.Index) {
        let line = text[start..<end]
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSeparator = AppSourcePublishedAccess.isAnnouncementSeparatorLine(trimmed)
        if line.allSatisfy(\.isWhitespace) || isSeparator || seen.insert(Data(line.utf8)).inserted {
            result += text[start..<separatorEnd]
        }
    }
    for end in text.indices where text[end].isNewline {
        let next = text.index(after: end)
        appendLine(endingAt: end, separatorEnd: next)
        start = next
    }
    appendLine(endingAt: text.endIndex, separatorEnd: text.endIndex)
    return result
}

/// Feeds can publish distinct notice text under multiple supported aliases.
private func sourceAnnouncementText<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>, keys: [Key]
) -> String? {
    let values = keys.flatMap { key -> [String] in
        if let value = try? container.decode(String.self, forKey: key) { return [value] }
        return (try? container.decode([String].self, forKey: key)) ?? []
    }
    return values.isEmpty ? nil : values.joined(separator: "\n")
}

struct AppSourceNewsItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    let title: String
    let identifier: String?
    let caption: String?
    let date: String?
    let imageURLString: String?
    let urlString: String?
    let appID: String?
    let tintColor: String?
    let notify: Bool?

    var id: String { identifier ?? "\(title)|\(date ?? "")" }
    var imageURL: URL? { secureSourceImageURL(imageURLString) }
    var url: URL? { secureSourceImageURL(urlString) }

    init(title: String, identifier: String? = nil, caption: String? = nil, date: String? = nil,
         imageURLString: String? = nil, urlString: String? = nil, appID: String? = nil,
         tintColor: String? = nil, notify: Bool? = nil) {
        self.title = title
        self.identifier = identifier
        self.caption = caption
        self.date = date
        self.imageURLString = imageURLString
        self.urlString = urlString
        self.appID = appID
        self.tintColor = tintColor
        self.notify = notify
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? container.decode(String.self, forKey: .title))
            ?? (try? container.decode(String.self, forKey: .name)) ?? "更新公告"
        identifier = nonEmptyString(from: container, forKeys: [.identifier])
        caption = sourceAnnouncementText(from: container, keys: [.caption, .body, .content, .description])
        date = nonEmptyString(from: container, forKeys: [.date, .publishedAt])
        imageURLString = nonEmptyString(from: container, forKeys: [.imageURL, .imageURLString])
        urlString = nonEmptyString(from: container, forKeys: [.url, .urlString, .link])
        appID = nonEmptyString(from: container, forKeys: [.appID])
        tintColor = nonEmptyString(from: container, forKeys: [.tintColor])
        notify = try? container.decode(Bool.self, forKey: .notify)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(identifier, forKey: .identifier)
        try container.encodeIfPresent(caption, forKey: .caption)
        try container.encodeIfPresent(date, forKey: .date)
        try container.encodeIfPresent(imageURLString, forKey: .imageURLString)
        try container.encodeIfPresent(urlString, forKey: .urlString)
        try container.encodeIfPresent(appID, forKey: .appID)
        try container.encodeIfPresent(tintColor, forKey: .tintColor)
        try container.encodeIfPresent(notify, forKey: .notify)
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case name
        case identifier
        case caption
        case body
        case content
        case description
        case date
        case publishedAt
        case imageURL
        case imageURLString
        case url
        case urlString
        case link
        case appID
        case tintColor
        case notify
    }
}

struct AppSourceCatalogDocument: Decodable, Sendable {
    let name: String
    var subtitle: String?
    var publishedMembershipTerm: String?
    private(set) var deviceCatalogGrantCount = 0
    var receivedDeviceCatalog = false
    private var resourceBaseURL: URL?
    let sourceDescription: String?
    let iconURLString: String?
    let headerURLString: String?
    let websiteURLString: String?
    let patreonURLString: String?
    var purchaseURLString: String?
    var webRedemptionURLString: String?
    var cardUnlockURLString: String?
    var cardRedemptionUsesQuery: Bool?
    var deviceLookupUsesQuery: Bool?
    let echoedDeviceIdentifier: String?
    let explicitlyAnonymousDevice: Bool
    let supportsInAppCardRedemption: Bool
    let tintColor: String?
    let fediUsername: String?
    let nsfw: Bool?
    let featuredAppIDs: [String]
    var sourceFormat: AppSourceFormat
    let isLiveContainerSource: Bool
    let categoryOrder: [String]
    var apps: [AppSourceApp]
    let news: [AppSourceNewsItem]

    var offersDeviceCatalog: Bool {
        deviceLookupUsesQuery != nil || sourceFormat != .altStore || supportsInAppCardRedemption
            || cardUnlockURLString != nil || cardRedemptionUsesQuery != nil || publishedMembershipTerm != nil
    }

    func confirmsDevice(_ identifier: String) -> Bool {
        echoedDeviceIdentifier?.caseInsensitiveCompare(identifier) == .orderedSame
    }

    var deviceMembershipTerm: String? {
        publishedMembershipTerm
            ?? AppSourcePublishedAccess.membershipTerm(in: subtitle ?? sourceDescription)
            ?? news.lazy.compactMap { item in
                guard item.identifier?.hasSuffix(".news.device") == true
                        || ["设备信息", "设备授权信息", "会员信息"].contains(item.title) else { return nil }
                return AppSourcePublishedAccess.membershipTerm(in: item.caption)
            }.first
    }

    mutating func applyGrantedDownloads(relativeTo sourceURL: URL, knownDeviceCatalog: Bool) {
        let term = deviceMembershipTerm
        let isActive = term.map { AppSourcePublishedAccess.membershipIsActive($0) } == true
        if AppSourcePublishedAccess.cardMembershipText(term) != nil {
            guard isActive else { return }
        } else {
            guard knownDeviceCatalog || sourceFormat == .ningSi || sourceFormat == .kuka else { return }
        }
        apps = apps.map { $0.applyingDeviceDownloadAccess(relativeTo: sourceURL, allowsExternalActions: isActive) }
    }

    @discardableResult
    mutating func applyDeviceOnlyLinks(relativeTo sourceURL: URL, publicCatalog: Self) -> Int {
        guard AppSourcePublishedAccess.cardMembershipText(deviceMembershipTerm) == nil else { return 0 }
        let publicEntries = Dictionary(grouping: publicCatalog.apps.filter(\.isLocked), by: \.sourceAccessIdentity)
        let accessPages = [resolvingPurchaseURL(relativeTo: sourceURL), resolvingCardUnlockURL(relativeTo: sourceURL),
                           resolvingWebRedemptionURL(relativeTo: sourceURL)]
            .compactMap { $0.flatMap(URL.init(string:)) }
        var granted = 0
        apps = apps.map { app in
            guard app.isLocked, let entries = publicEntries[app.sourceAccessIdentity],
                  let publicApp = app.matchingSourceEntry(in: entries) else { return app }
            let updated = app.applyingDeviceDownloadAccess(
                relativeTo: sourceURL, allowsExternalActions: true, accessPageURLs: accessPages
            ) { release in
                publicApp.versions.contains { candidate in
                    guard candidate.matchesRelease(release) else { return false }
                    return candidate.downloadURLString == nil || candidate.packageURL(relativeTo: sourceURL)
                        .map(AppSourcePackageTransport.isPublishedPlaceholderAddress) == true
                }
            }
            if !updated.isLocked { granted += 1 }
            return updated
        }
        deviceCatalogGrantCount = granted
        return granted
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case identifier
        case sourceURL
        case success
        case sourceType
        case source_type
        case sourceFormat
        case source_format
        case format
        case subtitle
        case message
        case notice
        case announcement
        case description
        case iconURL
        case iconURLString
        case sourceIcon
        case sourceIconURL
        case sourceicon
        case headerURL
        case website
        case websiteURL
        case homepage
        case homepageURL
        case patreonURL
        case payURL
        case payUrl
        case checkoutURL
        case purchaseURL
        case purchaseLink
        case unlockURL
        case redeemURL
        case redemptionURL
        case activationURL
        case membershipURL
        case subscriptionURL
        case subscribeURL
        case tintColor
        case fediUsername
        case nsfw
        case featuredApps
        case apps, applications, items, list
        case tweaks
        case plugins
        case news
        case categoryOrder
        case categories
        case categoryMap
        case category_map
        case categoryLabels
        case categoryNames
        case categoryList
        case category_list
        case category_labels
        case category_names
        case types
        case typeLabels
        case typeNames
        case typeMap
        case type_map
        case typeList
        case type_list
        case type_labels
        case type_names
        case groups
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard decodeExplicitBoolean(from: container, forKeys: [.success]) != false else {
            throw DecodingError.dataCorruptedError(forKey: .success, in: container,
                                                   debugDescription: "Catalog request failed")
        }
        name = (try? container.decode(String.self, forKey: .name)) ?? "应用源"
        let identifier = nonEmptyString(from: container, forKeys: [.identifier])?.lowercased()
        let description = try? container.decode(String.self, forKey: .description)
        let published = try AppSourcePublishedAccess(from: decoder, description: description)
        subtitle = published.notice
        publishedMembershipTerm = published.membership
        sourceDescription = description
        let declaredFormat = nonEmptyString(from: container, forKeys: [
            .sourceType, .source_type, .sourceFormat, .source_format, .format
        ])?.lowercased() ?? ""
        let declaredSourceURL = nonEmptyString(from: container, forKeys: [.sourceURL])
        let sourceIdentity = [identifier, name, subtitle, declaredFormat, declaredSourceURL]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        isLiveContainerSource = sourceIdentity.contains("livecontainer")
            || sourceIdentity.contains("live-container")
            || sourceIdentity.contains("live container")
        iconURLString = nonEmptyString(from: container, forKeys: [.iconURL, .iconURLString, .sourceIcon, .sourceIconURL, .sourceicon])
        headerURLString = nonEmptyString(from: container, forKeys: [.headerURL])
        websiteURLString = nonEmptyString(from: container, forKeys: [.website, .websiteURL, .homepage, .homepageURL])
        patreonURLString = nonEmptyString(from: container, forKeys: [.patreonURL])
        purchaseURLString = published.purchase
        webRedemptionURLString = published.redemption
        cardUnlockURLString = published.unlock
        cardRedemptionUsesQuery = published.redemptionUsesQuery
        deviceLookupUsesQuery = published.deviceLookupUsesQuery
        echoedDeviceIdentifier = published.echoedDeviceIdentifier
        explicitlyAnonymousDevice = published.explicitlyAnonymousDevice
        tintColor = nonEmptyString(from: container, forKeys: [.tintColor])
        fediUsername = nonEmptyString(from: container, forKeys: [.fediUsername])
        nsfw = try? container.decode(Bool.self, forKey: .nsfw)
        featuredAppIDs = ((try? container.decode([String].self, forKey: .featuredApps)) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let appKey = [CodingKeys.apps, .applications, .items, .list].first {
            container.contains($0) && (try? container.decodeNil(forKey: $0)) != true
        }
        let sourceAppMarkers = appKey.flatMap {
            try? container.decode(SourceItems<AppSourceFeedAppMarker>.self, forKey: $0).entries
        } ?? []
        let isKukaSource = declaredSourceURL.flatMap(URL.init(string:)).map { sourceURL in
            sourceURL.host?.lowercased() == "app.ioskuka.com"
                && sourceURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore"
        } ?? false
        let detectedSourceFormat: AppSourceFormat = isKukaSource || declaredFormat == "kuka"
            ? .kuka
            : (["ningsi", "ning.si", "niingsi"].contains(declaredFormat)
                || identifier == "com.niing.si.source" || identifier == "com.seal.source"
                || (container.contains(.sourceURL)
                    && container.contains(.message)
                    && sourceAppMarkers.contains(where: \.isNingSiApp))
                ? .ningSi
                : .altStore)
        sourceFormat = detectedSourceFormat
        supportsInAppCardRedemption = detectedSourceFormat == .ningSi
        categoryOrder = ((try? container.decode([String].self, forKey: .categoryOrder)) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // Keep source order and duplicate display names. Some feeds publish
        // separate builds of the same app without bundle identifiers.
        var categoryLabels = [
            CodingKeys.categories, .categoryMap, .category_map, .categoryLabels, .categoryNames,
            .categoryList, .category_list, .category_labels, .category_names,
            .types, .typeMap, .type_map, .typeList, .type_list, .typeLabels, .typeNames,
            .type_labels, .type_names, .groups
        ].compactMap { try? container.decode(AppSourceCategoryLabels.self, forKey: $0) }
            .reduce(into: [String: String]()) { result, entry in
                // Different feeds put category definitions in different fields.
                // An empty or partial field must not hide later source labels.
                result.merge(entry.labels) { existing, _ in existing }
            }
        // /appstore 型静态聚合源（库卡、小清等）JSON 里不发分类名，只用数字 type 编码，
        // 且顶层带 unlockURL。这类源的编号含义一致，缺失时按同一套标签补全；
        // 源自带的分类名仍然优先。
        if detectedSourceFormat == .kuka || (container.contains(.unlockURL)
            && declaredSourceURL.flatMap(URL.init(string:))?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "appstore") {
            let providerLabels = [
                "0": "微信", "1": "应用", "2": "游戏", "3": "影音", "4": "工具", "5": "插件"
            ]
            categoryLabels.merge(providerLabels) { existing, _ in existing }
        }
        var hasEmptyCollection = false
        var hasUnreadableCollection = false
        func collection(_ key: CodingKeys) -> [AppSourceApp] {
            guard container.contains(key), (try? container.decodeNil(forKey: key)) != true else { return [] }
            guard let list = try? container.decode(SourceItems<AppSourceApp>.self, forKey: key) else {
                hasUnreadableCollection = true
                return []
            }
            if list.wasEmpty { hasEmptyCollection = true }
            else if list.entries.isEmpty { hasUnreadableCollection = true }
            return list.entries
        }
        let primaryApps = appKey.map(collection) ?? []
        let plugins = [CodingKeys.tweaks, .plugins].flatMap { key in
            collection(key).map { $0.resolvingCategory("插件") }
        }
        guard !primaryApps.isEmpty || !plugins.isEmpty || (hasEmptyCollection && !hasUnreadableCollection) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing source applications"))
        }
        let decodedApps = primaryApps.map { app in
            app.resolvingCategory(sourceCategoryDisplayName(app.category, categoryLabels: categoryLabels))
        } + plugins
        var seenIDs = Set<String>()
        apps = decodedApps.filter { seenIDs.insert($0.id).inserted }
        news = (try? container.decode(SourceItems<AppSourceNewsItem>.self, forKey: .news))?.entries ?? []
    }

    /// Some source landing pages return HTTP 200 with a password form instead of a feed.
    static func isPasswordPage(_ data: Data) -> Bool {
        let page = String(decoding: data.prefix(32 * 1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard page.hasPrefix("<") else { return false }
        return page.range(
            of: #"<input\b[^>]*\stype\s*=\s*(?:"password"|'password'|password(?=[\s/>]))"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    /// The parser and the fallback both run off the main actor. Never replace
    /// a broken, nonempty catalog with an apparently successful empty list.
    static func decodeFeed(_ data: Data, responseURL: URL? = nil) throws -> Self {
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        var document: Self
        do {
            document = try decoder.decode(Self.self, from: data)
        } catch {
            let raw = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
            let object: [String: Any]
            if let list = raw as? [Any] {
                object = ["apps": list]
            } else if var wrapper = raw as? [String: Any],
                      wrapper["appstore"] == nil, wrapper["appstore_v2"] == nil,
                      wrapper["success"] as? Bool != false,
                      let payload = wrapper["data"] ?? wrapper["result"] {
                if let list = payload as? [Any] {
                    wrapper["apps"] = list
                } else if let nested = payload as? [String: Any] {
                    guard nested["success"] as? Bool != false else { throw error }
                    wrapper.merge(nested) { outer, inner in outer is NSNull ? inner : outer }
                } else { throw error }
                object = wrapper
            } else { throw error }
            document = try decoder.decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
        }
        // The subscription remains the stable refresh address. Relative resources
        // belong to the final document, without query credentials from the request.
        if let responseURL, var parts = URLComponents(url: responseURL, resolvingAgainstBaseURL: false),
           ["https", "http"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false,
           parts.user == nil, parts.password == nil {
            parts.query = nil
            parts.fragment = nil
            document.resourceBaseURL = parts.url
        }
        return document
    }

    func resolvingIconURLs(relativeTo sourceURL: URL) -> [AppSourceApp] {
        let sourceIconURL = resolvingSourceIconURL(relativeTo: resourceBaseURL ?? sourceURL)
        return apps.map { app in
            let iconURLString = secureSourceImageURL(app.iconURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
                ?? sourceIconURL
            let screenshots = app.screenshots.compactMap { screenshot -> AppSourceScreenshot? in
                guard let resolvedURL = secureSourceImageURL(screenshot.urlString, relativeTo: resourceBaseURL ?? sourceURL) else { return nil }
                return AppSourceScreenshot(urlString: resolvedURL.absoluteString, width: screenshot.width,
                                           height: screenshot.height, device: screenshot.device)
            }
            return AppSourceApp(
                name: app.name,
                bundleIdentifier: app.bundleIdentifier,
                developerName: app.developerName,
                subtitle: app.subtitle,
                localizedDescription: app.localizedDescription,
                category: app.category,
                tintColor: app.tintColor,
                marketplaceID: app.marketplaceID,
                iconURLString: iconURLString,
                purchaseURLString: AppSourceExternalAction.resolve(app.purchaseURLString, relativeTo: resourceBaseURL ?? sourceURL, website: true)?.url.absoluteString,
                redemptionURLString: secureSourceImageURL(app.redemptionURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString,
                screenshots: screenshots,
                versions: resourceBaseURL.map { base in
                    app.versions.map { $0.resolvingRelativeLink(against: base) }
                } ?? app.versions,
                appPermissions: app.appPermissions,
                permissions: app.permissions,
                patreonRequirement: app.patreonRequirement?.resolvingURLs(relativeTo: resourceBaseURL ?? sourceURL),
                isLocked: app.isLocked,
                explicitDeviceAccess: app.explicitDeviceAccess,
                requiresDeviceDownload: app.requiresDeviceDownload
            )
        }
    }

    func resolvingSourceIconURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(iconURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvingHeaderURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(headerURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvingWebsiteURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(websiteURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvingPatreonURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(patreonURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvingPurchaseURL(relativeTo sourceURL: URL) -> String? {
        AppSourceExternalAction.resolve(purchaseURLString, relativeTo: resourceBaseURL ?? sourceURL, website: true)?.url.absoluteString
    }

    func resolvingWebRedemptionURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(webRedemptionURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvingCardUnlockURL(relativeTo sourceURL: URL) -> String? {
        secureSourceImageURL(cardUnlockURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString
    }

    func resolvedNews(relativeTo sourceURL: URL) -> [AppSourceNewsItem] {
        news.map { item in
            AppSourceNewsItem(
                title: item.title,
                identifier: item.identifier,
                caption: item.caption,
                date: item.date,
                imageURLString: secureSourceImageURL(item.imageURLString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString,
                urlString: secureSourceImageURL(item.urlString, relativeTo: resourceBaseURL ?? sourceURL)?.absoluteString,
                appID: item.appID,
                tintColor: item.tintColor,
                notify: item.notify
            )
        }
    }
}

private struct AppSourceCategoryLabels: Decodable {
    let labels: [String: String]

    init(from decoder: Decoder) throws {
        if let dictionary = try? [String: String](from: decoder) {
            labels = dictionary
            return
        }
        if let definitions = try? [AppSourceCategoryDefinition](from: decoder) {
            labels = Dictionary(definitions.compactMap { definition in
                guard let identifier = definition.identifier, let name = definition.name else { return nil }
                return (identifier, name)
            }, uniquingKeysWith: { _, latest in latest })
            return
        }
        if let names = try? [String](from: decoder) {
            labels = Dictionary(uniqueKeysWithValues: names.enumerated().compactMap { index, name in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : (String(index), trimmed)
            })
            return
        }
        if let container = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            var result: [String: String] = [:]
            for key in container.allKeys {
                if let label = try? container.decode(String.self, forKey: key),
                   label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    result[key.stringValue] = label
                } else if let definition = try? container.decode(AppSourceCategoryDefinition.self, forKey: key),
                          let label = definition.name {
                    result[definition.identifier ?? key.stringValue] = label
                }
            }
            labels = result
            return
        }
        labels = [:]
    }
}

private struct AppSourceCategoryDefinition: Decodable {
    let identifier: String?
    let name: String?

    private enum CodingKeys: String, CodingKey {
        case id, value, key, type, categoryID, categoryId
        case name, label, title, category
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identifier = nonEmptyString(from: container, forKeys: [.id, .value, .key, .type, .categoryID, .categoryId])
            ?? ([CodingKeys.id, .value, .key, .type, .categoryID, .categoryId].compactMap { key in
                (try? container.decode(Int.self, forKey: key)).map(String.init)
            }.first)
        name = nonEmptyString(from: container, forKeys: [.name, .label, .title, .category])
    }
}

private struct AppSourceFeedAppMarker: Decodable {
    let isNingSiApp: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        let hasLock = container.contains(DynamicCodingKey("lock"))
            || container.contains(DynamicCodingKey("locked"))
        let hasDirectDownload = container.contains(DynamicCodingKey("downloadURL"))
        // 设备感知的 ningSi 源用 `versions` 数组；普通 AltStore / 聚合源则是
        // 应用级别的扁平字段（同样带 lock + downloadURL）。缺这条判据会把
        // 静态聚合源误判成 ningSi，随后对它 POST udid（静态站点回 404）导致加不进来。
        let hasVersionList = container.contains(DynamicCodingKey("versions"))
        isNingSiApp = hasLock && hasDirectDownload && hasVersionList
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(_ string: String) {
        stringValue = string
        intValue = nil
    }

    init?(stringValue: String) {
        self.init(stringValue)
    }

    init?(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}

private func secureSourceImageURL(_ value: String?, relativeTo baseURL: URL? = nil) -> URL? {
    guard let value,
          let unresolvedURL = URL(string: value, relativeTo: baseURL)?.absoluteURL,
          var components = URLComponents(url: unresolvedURL, resolvingAgainstBaseURL: true),
          components.host?.isEmpty == false,
          components.user == nil,
          components.password == nil else {
        return nil
    }

    switch components.scheme?.lowercased() {
    case "https": break
    case "http": components.scheme = "https"
    default: return nil
    }
    return components.url
}

private func nonEmptyString<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    forKeys keys: [Key]
) -> String? {
    for key in keys {
        guard let value = try? container.decode(String.self, forKey: key) else { continue }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty == false { return trimmed }
    }
    return nil
}

private func decodeInt64<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    forKey key: Key
) -> Int64? {
    if let value = try? container.decode(Int64.self, forKey: key), value >= 0 { return value }
    if let value = try? container.decode(String.self, forKey: key) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let integer = Int64(trimmed), integer >= 0 { return integer }
        if let decimal = Double(trimmed), decimal.isFinite, decimal >= 0,
           decimal < Double(Int64.max) {
            return Int64(decimal.rounded())
        }
    }
    if let value = try? container.decode(Double.self, forKey: key),
       value.isFinite, value >= 0, value < Double(Int64.max) {
        return Int64(value.rounded())
    }
    return nil
}

private func decodeSourceCategory<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    categoryKey: Key,
    typeKey: Key
) -> String? {
    if let definition = try? container.decode(AppSourceCategoryDefinition.self, forKey: categoryKey),
       let value = definition.name ?? definition.identifier,
       let category = rawSourceCategoryValue(value) {
        return category
    }
    if let value = try? container.decode(String.self, forKey: categoryKey),
       let category = rawSourceCategoryValue(value) {
        return category
    }

    if let value = try? container.decode(Int.self, forKey: categoryKey),
       let category = rawSourceCategoryValue(String(value)) {
        return category
    }

    // Keep the source's category/type value verbatim. Seal must not invent
    // labels or translate a source-owned identifier into a guessed category.
    if let value = try? container.decode(String.self, forKey: typeKey),
       let category = rawSourceCategoryValue(value) {
        return category
    }

    if let value = try? container.decode(Int.self, forKey: typeKey),
       let category = rawSourceCategoryValue(String(value)) {
        return category
    }

    if let definition = try? container.decode(AppSourceCategoryDefinition.self, forKey: typeKey),
       let value = definition.name ?? definition.identifier,
       let category = rawSourceCategoryValue(value) {
        return category
    }

    return nil
}

func appSourceCategoryDisplayName(_ rawValue: String?) -> String? {
    guard let rawValue else { return nil }
    return sourceCategoryDisplayName(rawValue, categoryLabels: [:])
}

func appSourceCategoryDisplayName(_ rawValue: String?, sourceFormat _: AppSourceFormat?) -> String? {
    sourceCategoryDisplayName(rawValue, categoryLabels: [:])
}

private func sourceCategoryDisplayName(
    _ rawValue: String?,
    categoryLabels: [String: String]
) -> String? {
    guard let value = rawSourceCategoryValue(rawValue ?? "") else { return nil }
    guard value.allSatisfy(\.isNumber) else { return value }
    if let sourceLabel = categoryLabels[value]?.trimmingCharacters(in: .whitespacesAndNewlines),
       sourceLabel.isEmpty == false {
        return sourceLabel
    }
    // Numeric values are internal IDs, not display names. If a feed does not
    // publish their names, leave the category out of the UI.
    return nil
}

private func rawSourceCategoryValue(_ rawValue: String) -> String? {
    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}

private func decodeBoolean<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    forKey key: Key
) -> Bool {
    if let value = try? container.decode(Bool.self, forKey: key) { return value }
    if let value = try? container.decode(Int.self, forKey: key) { return value != 0 }
    if let value = try? container.decode(String.self, forKey: key) {
        let normalizedValue = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["1", "true", "yes", "locked", "paid", "premium", "patreon"].contains(normalizedValue)
    }
    return false
}

private func decodeExplicitBoolean<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    forKeys keys: [Key],
    positiveMeansUnlocked: Bool = false
) -> Bool? {
    for key in keys where container.contains(key) {
        if let value = try? container.decode(Bool.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return value != 0 }
        if let value = try? container.decode(String.self, forKey: key) {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "unlocked", "已解锁": return positiveMeansUnlocked
            case "locked", "已锁定", "未解锁": return !positiveMeansUnlocked
            case "1", "true", "yes", "paid", "premium", "patreon", "是", "付费":
                return true
            case "0", "false", "no", "free", "开放", "免费", "否":
                return false
            default:
                continue
            }
        }
    }
    return nil
}

private func decodeBoolean<Key: CodingKey>(
    from container: KeyedDecodingContainer<Key>,
    forKeys keys: [Key]
) -> Bool {
    keys.contains { decodeBoolean(from: container, forKey: $0) }
}

struct AppSourcePermissionItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    let type: String
    let usageDescription: String
    var id: String { "\(type)|\(usageDescription)" }

    private enum CodingKeys: String, CodingKey { case type; case usageDescription }
}

struct AppSourcePermissionDisclosure: Codable, Equatable, Hashable, Sendable {
    let entitlements: [String]
    let privacy: [String: String]

    private enum CodingKeys: String, CodingKey { case entitlements; case privacy }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entitlements = (try? container.decode([String].self, forKey: .entitlements)) ?? []
        // 官方格式是 {权限键: 用途说明}；部分源仍输出字符串数组，两种都接受。
        if let dictionary = try? container.decode([String: String].self, forKey: .privacy) {
            privacy = dictionary
        } else if let list = try? container.decode([String].self, forKey: .privacy) {
            privacy = Dictionary(list.map { ($0, "") }, uniquingKeysWith: { first, _ in first })
        } else {
            privacy = [:]
        }
    }
}

private func compareVersion(_ current: [Int], with declaredVersion: String) -> ComparisonResult {
    let declared = declaredVersion
        .split(whereSeparator: { $0 == "." || $0 == "-" })
        .map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    let count = max(current.count, declared.count)
    for index in 0..<count {
        let currentPart = index < current.count ? current[index] : 0
        let declaredPart = index < declared.count ? declared[index] : 0
        if currentPart < declaredPart { return .orderedAscending }
        if currentPart > declaredPart { return .orderedDescending }
    }
    return .orderedSame
}

// 官方目录缓存只用于先展示元数据；不持久化带设备授权的下载地址。
extension AppSourceApp {
    var metadataWithoutDownloadLinks: Self {
        Self(name: name, bundleIdentifier: bundleIdentifier, developerName: developerName,
             subtitle: subtitle, localizedDescription: localizedDescription, category: category,
             tintColor: tintColor, marketplaceID: marketplaceID, iconURLString: iconURLString,
             purchaseURLString: purchaseURLString, redemptionURLString: redemptionURLString, screenshots: screenshots,
             versions: versions.map { version in
                 AppSourceVersion(version: version.version, marketingVersion: version.marketingVersion,
                     buildVersion: version.buildVersion, date: version.date,
                     localizedDescription: version.localizedDescription, downloadURLString: nil,
                     size: version.size, minOSVersion: version.minOSVersion,
                     maxOSVersion: version.maxOSVersion, sha256: version.sha256)
             }, appPermissions: appPermissions, permissions: permissions,
             patreonRequirement: patreonRequirement, isLocked: isLocked,
             explicitDeviceAccess: explicitDeviceAccess, requiresDeviceDownload: requiresDeviceDownload)
    }
}
