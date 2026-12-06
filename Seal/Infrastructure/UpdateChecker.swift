import CryptoKit
import Foundation

/// 启动更新通知检查器
/// 只从自建 HTTPS 更新 API 读取版本清单。
struct UpdateChecker {
    static let shared = UpdateChecker()

    private static let manifestURLString = "https://zs.mjorb.eu.cc/uploads.php?action=latest"
    private static let cache = UpdateCheckCache()

    private struct UpdateManifest: Decodable {
        let schemaVersion: Int
        let available: Bool
        let version: String?
        let title: String?
        let message: String?
        let downloadURL: URL?
        let sha256URL: URL?
        let size: Int64?
        let sha256: String?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case available
            case version
            case title
            case message
            case downloadURL = "download_url"
            case sha256URL = "sha256_url"
            case size
            case sha256
        }
    }

    /// 自动检查复用本次进程的结果；手动检查始终重新请求服务器。
    func check(force: Bool = false) async -> UpdateCheckResult {
        return await Self.cache.result(force: force) {
            await Self.fetchLatest()
        }
    }

    private static func fetchLatest() async -> UpdateCheckResult {
        let policyURL = URL(string: "https://zs.mjorb.eu.cc/uploads.php?action=policy")!
        if let (data, response) = try? await fetch(policyURL, accept: "application/json"),
           response.statusCode == 200, response.url == policyURL,
           let verified = UpdateRemotePolicy.verify(data),
           await revisionStore.accept(revision: verified.policy.revision, digest: verified.digest),
           let releaseComparison = Version.compareIfValid(verified.policy.latestVersion, Version.current) {
            if releaseComparison != .orderedDescending { return .latest }
            let policy = verified.policy
            return .available(UpdateNotice(
                version: policy.latestVersion, title: "软件更新", message: policy.releaseNotes,
                downloadURL: policy.downloadURL, ipaDownloadURL: nil, sha256DownloadURL: nil,
                ipaDownloadSize: nil, minimumSupportedVersion: policy.minimumSupportedVersion,
                policyExpiration: policy.expiresAt, policyRevision: policy.revision
            ))
        }
        return await fetchLegacyRelease()
    }

    private static let revisionStore = UpdatePolicyRevisionStore()

    private static func fetchLegacyRelease() async -> UpdateCheckResult {
        guard let url = URL(string: manifestURLString) else {
            return .unavailable(.configuration)
        }
        do {
            let (data, response) = try await fetch(url, accept: "application/json")
            guard response.statusCode == 200 else {
                return .unavailable(failure(forHTTPStatus: response.statusCode))
            }
            guard response.url?.scheme?.lowercased() == "https",
                  response.url?.host?.lowercased() == "zs.mjorb.eu.cc",
                  let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: data) else {
                return .unavailable(.invalidRelease)
            }
            guard manifest.schemaVersion == 1 else {
                return .unavailable(.invalidRelease)
            }
            guard manifest.available else { return .latest }
            guard let version = manifest.version,
                  isAppleReleaseVersion(version),
                  let comparison = Version.compareIfValid(version, Version.current) else {
                return .unavailable(.invalidRelease)
            }
            guard comparison == .orderedDescending else { return .latest }

            guard let ipaURL = manifest.downloadURL,
                  let checksumURL = manifest.sha256URL,
                  let checksumText = manifest.sha256,
                  let expectedSHA256 = UpdateChecker.expectedSHA256(from: checksumText),
                  isTrustedUpdateAssetURL(ipaURL, fileExtension: "ipa"),
                  isTrustedUpdateAssetURL(checksumURL, fileExtension: "sha256") else {
                return .unavailable(.invalidRelease)
            }

            return .available(UpdateNotice(
                version: version,
                title: (manifest.title?.isEmpty == false ? manifest.title : nil) ?? "发现新版本",
                message: manifest.message ?? "",
                downloadURL: nil,
                ipaDownloadURL: ipaURL,
                sha256DownloadURL: checksumURL,
                ipaDownloadSize: manifest.size.flatMap { $0 > 0 ? $0 : nil },
                expectedSHA256: expectedSHA256
            ))
        } catch {
            return .unavailable(.network)
        }
    }

    private static func isTrustedUpdateAssetURL(_ url: URL, fileExtension: String) -> Bool {
        guard isTrustedDownloadURL(url),
              url.host?.lowercased() == "zs.mjorb.eu.cc",
              url.user == nil,
              url.password == nil,
              url.fragment == nil,
              url.path.hasPrefix("/data/packages/"),
              url.pathExtension.lowercased() == fileExtension else {
            return false
        }
        return true
    }

    private static func fetch(_ url: URL, accept: String = "text/html") async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("Seal", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    static func releaseEntries(
        from data: Data,
        repo: String
    ) -> [UpdateRelease]? {
        let delegate = UpdateReleaseFeedParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.sawFeed else { return nil }

        return delegate.entries.compactMap { entry in
            guard let pageURL = URL(string: entry.pageURL),
                  isTrustedReleasePage(pageURL, repo: repo),
                  let tag = pageURL.pathComponents.last,
                  isAppleReleaseVersion(tag) else {
                return nil
            }
            return UpdateRelease(
                tag: tag,
                title: entry.title.isEmpty ? "发现新版本" : entry.title,
                message: plainText(fromHTML: entry.content),
                pageURL: pageURL
            )
        }
    }

    private static func isAppleReleaseVersion(_ version: String) -> Bool {
        var normalized = version.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.hasPrefix("v") || normalized.hasPrefix("V") {
            normalized.removeFirst()
        }
        let components = normalized.split(separator: ".")
        guard components.count == 3,
              components.allSatisfy({ component in
                  component.utf8.allSatisfy { (48...57).contains($0) }
              }) else { return false }
        return true
    }

    private static func isTrustedReleasePage(_ url: URL, repo: String) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else { return false }
        let components = url.pathComponents
        return components.count == 6
            && components[1...4].joined(separator: "/") == "\(repo)/releases/tag"
    }

    private static func plainText(fromHTML html: String) -> String {
        let withBreaks = html.replacingOccurrences(
            of: "(?i)</(li|p|div)>|<br\\s*/?>",
            with: "\n",
            options: .regularExpression
        )
        let withoutTags = withBreaks.replacingOccurrences(
            of: "<[^>]+>",
            with: "",
            options: .regularExpression
        )
        return withoutTags
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func releaseAssets(fromGitHubAPI data: Data) -> [[String: Any]] {
        guard let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = release["assets"] as? [[String: Any]] else { return [] }
        return assets.compactMap { asset in
            guard let name = asset["name"] as? String,
                  let rawURL = asset["browser_download_url"] as? String,
                  let url = URL(string: rawURL),
                  isTrustedDownloadURL(url) else { return nil }
            var normalized: [String: Any] = [
                "name": name,
                "browser_download_url": url.absoluteString
            ]
            if let size = asset["size"] as? NSNumber, size.int64Value > 0 {
                normalized["size"] = size.int64Value
            }
            return normalized
        }
    }

    static func assetSize(for url: URL, in assets: [[String: Any]]) -> Int64? {
        let matches = assets.compactMap { asset -> Int64? in
            guard let rawURL = asset["browser_download_url"] as? String,
                  URL(string: rawURL)?.absoluteString == url.absoluteString,
                  let size = asset["size"] as? Int64,
                  size > 0 else { return nil }
            return size
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func releaseAssets(from html: String, relativeTo baseURL: URL) -> [[String: Any]] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*\bhref="([^"]+)"[^>]*>"#,
            options: [.caseInsensitive]
        ) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            guard let hrefRange = Range(match.range(at: 1), in: html) else { return nil }
            let href = String(html[hrefRange]).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                  isTrustedDownloadURL(url) else { return nil }
            return ["name": url.lastPathComponent, "browser_download_url": url.absoluteString]
        }
    }

    // MARK: - 更新资产的真实性

    /// Release 声称的版本（`tag_name`）与 IPA 内真实版本是否一致。
    ///
    /// 这是一次**跨源交叉验证**：版本标签来自 GitHub Releases 的 Atom 元数据，
    /// `CFBundleShortVersionString` 来自**下载到的二进制本身**。
    /// 只校验下载域名是不够的 —— 同一仓库、同一合法域名下的资产仍然可以被替换，
    /// 那种情况下域名校验完全看不出异常。两边对不上，说明这个包要么不属于这个
    /// Release、要么内容被换过，装下去就是远程代码执行。
    ///
    /// 用 `Version.compare` 而不是字符串相等：tag 可能是 `v1.0.13`，
    /// IPA 内是 `1.0.13`，而 `Version` 已经处理了 `v` 前缀与多段版本号。
    static func advertisedVersion(_ advertised: String, matchesIPAVersion ipaVersion: String) -> Bool {
        Version.compareIfValid(advertised, ipaVersion) == .orderedSame
    }

    /// Release / 更新 API 资产直链必须来自 HTTPS 白名单域名。
    ///
    /// 下载链接来自 GitHub 附件页。仓库名虽然是硬编码的，但响应内容本身
    /// 是不可信输入：一旦它指向攻击者的域名，「应用内更新」就会变成远程代码投递通道。
    /// 因此这里独立校验 scheme 与 host，不信任响应里说什么就是什么。
    static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com"
            || host == "objects.githubusercontent.com"
            || host.hasSuffix(".github.com")
            || host.hasSuffix(".githubusercontent.com")
            || host == "seal.mjorb.eu.cc"
            || host == "zs.mjorb.eu.cc"
    }

    /// 确定性地挑出 IPA 直链。
    ///
    /// 旧实现取**第一个**后缀为 `.ipa` 的附件：一次 Release 挂了多个 IPA 时
    /// （不同架构、测试包、或后补的附件）装哪个全看页面链接顺序 ——
    /// 既不确定，也让「往 Release 里多加一个附件」成为可行的投毒手法。
    /// 现在改为：**恰好一个**才给直链；没有或多个都不给，
    /// 回退到 Release 详情页由用户在浏览器里自己选。
    static func ipaDownloadURL(from assets: [[String: Any]]) -> URL? {
        let candidates = assets.compactMap { attachment -> URL? in
            guard let name = attachment["name"] as? String,
                  name.lowercased().hasSuffix(".ipa"),
                  let raw = attachment["browser_download_url"] as? String,
                  let url = URL(string: raw),
                  isTrustedDownloadURL(url) else {
                return nil
            }
            return url
        }
        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    /// 与 `ipaDownloadURL` 对称：从 Release 资产里挑出唯一一个 `.sha256` 直链（同样过域名白名单）。
    /// 内容由发布脚本 `shasum -a 256 "$ipa" > "$ipa.sha256"` 生成。
    static func sha256DownloadURL(from assets: [[String: Any]]) -> URL? {
        let candidates = assets.compactMap { attachment -> URL? in
            guard let name = attachment["name"] as? String,
                  name.lowercased().hasSuffix(".sha256"),
                  let raw = attachment["browser_download_url"] as? String,
                  let url = URL(string: raw),
                  isTrustedDownloadURL(url) else {
                return nil
            }
            return url
        }
        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    /// `shasum` 输出第一个空白分隔 token 是 64 位小写十六进制 hash。
    /// 长度 / 字符集不对（内容被截断或投毒）一律返回 nil，由调用方 fail closed。
    static func expectedSHA256(from content: String) -> String? {
        let token = content
            .split(whereSeparator: { $0.isWhitespace })
            .first
            .map(String.init)?
            .lowercased()
        guard let hash = token,
              hash.count == 64,
              hash.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return hash
    }

    /// 忽略大小写的 hash 比对（`shasum` 与 `FileHandle` 两端都可能混大小写）。
    static func hashMatches(expected: String, actual: String) -> Bool {
        expected.caseInsensitiveCompare(actual) == .orderedSame
    }

    static func failure(forHTTPStatus statusCode: Int) -> UpdateCheckFailure {
        switch statusCode {
        case 404: return .serviceUnavailable
        case 403, 429: return .rateLimited
        case 500...599: return .serviceUnavailable
        default: return .serviceUnavailable
        }
    }

    /// 404 from Releases/latest means this repository has no published latest release yet.
    /// 200 continues into version parsing; other statuses remain actionable failures.
    static func result(forHTTPStatus statusCode: Int) -> UpdateCheckResult? {
        switch statusCode {
        case 200: return nil
        case 404: return .latest
        default: return .unavailable(failure(forHTTPStatus: statusCode))
        }
    }
}

enum UpdateCheckResult: Sendable {
    case unavailable(UpdateCheckFailure)
    case latest
    case available(UpdateNotice)
}

enum UpdateCheckFailure: Equatable, Sendable {
    case configuration
    case rateLimited
    case serviceUnavailable
    case invalidRelease
    case network

    var statusText: String {
        switch self {
        case .rateLimited: return "更新服务暂时限制了请求"
        case .serviceUnavailable: return "更新服务暂时不可用"
        case .invalidRelease: return "更新版本信息无效"
        case .configuration, .network: return "未能获取版本信息"
        }
    }

    var detail: String {
        switch self {
        case .rateLimited: return "请稍后重试，或更换网络后再检查"
        case .serviceUnavailable: return "请检查网络后重试"
        case .invalidRelease: return "请等待开发者修正发布信息后再试"
        case .configuration, .network: return "请检查网络后重试"
        }
    }
}

struct UpdateRemotePolicy: Decodable, Sendable {
    static let defaultDownloadURL = URL(string: "https://seal.749863.xyz")!
    private static let signingKey = "03Cg7QoBq1xs4pEfW6xHEoe9Zv3bmnwgw8j8enI20Y8="

    let schemaVersion: Int
    let revision: Int
    let issuedAt: Date
    let expiresAt: Date
    let latestVersion: String
    let minimumSupportedVersion: String
    let downloadURL: URL
    let releaseNotes: String

    private struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    static func verify(
        _ data: Data,
        now: Date = Date(),
        publicKey: Data? = Data(base64Encoded: signingKey)
    ) -> (policy: Self, digest: Data)? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard data.count <= 96 * 1024,
              let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.payload.count <= 64 * 1024,
              let publicKey,
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              verifier.isValidSignature(envelope.signature, for: envelope.payload),
              let policy = try? decoder.decode(Self.self, from: envelope.payload),
              policy.schemaVersion == 1, policy.revision > 0,
              policy.issuedAt <= now.addingTimeInterval(300),
              policy.expiresAt > max(now, policy.issuedAt),
              policy.expiresAt.timeIntervalSince(policy.issuedAt) <= 7 * 24 * 60 * 60,
              let ordering = Version.compareIfValid(policy.minimumSupportedVersion, policy.latestVersion),
              ordering != .orderedDescending,
              policy.downloadURL.scheme?.lowercased() == "https",
              policy.downloadURL.host?.isEmpty == false,
              policy.downloadURL.user == nil, policy.downloadURL.password == nil else { return nil }
        return (policy, Data(SHA256.hash(data: envelope.payload)))
    }
}

private actor UpdatePolicyRevisionStore {
    private let key = "seal.update-policy.accepted-revision.v1"

    private struct Accepted: Codable {
        let revision: Int
        let digest: Data
    }

    func accept(revision: Int, digest: Data) -> Bool {
        let defaults = UserDefaults.standard
        if let saved = defaults.data(forKey: key),
           let accepted = try? JSONDecoder().decode(Accepted.self, from: saved) {
            if revision < accepted.revision { return false }
            if revision == accepted.revision { return digest == accepted.digest }
        }
        guard let data = try? JSONEncoder().encode(Accepted(revision: revision, digest: digest)) else {
            return false
        }
        defaults.set(data, forKey: key)
        return true
    }
}

struct UpdateNotice: Identifiable, Codable, Sendable {
    let id: UUID
    let version: String
    let title: String
    let message: String
    let downloadURL: URL?
    let ipaDownloadURL: URL?
    let sha256DownloadURL: URL?
    let ipaDownloadSize: Int64?
    let expectedSHA256: String?
    let minimumSupportedVersion: String?
    let policyExpiration: Date?
    let policyRevision: Int?

    var externalDownloadURL: URL {
        policyRevision == nil ? UpdateRemotePolicy.defaultDownloadURL : downloadURL ?? UpdateRemotePolicy.defaultDownloadURL
    }

    var isRequired: Bool {
        guard policyRevision != nil, let policyExpiration, Date() < policyExpiration,
              let minimumSupportedVersion else { return false }
        return Version.compareIfValid(Version.current, minimumSupportedVersion) == .orderedAscending
    }

    init(
        version: String,
        title: String,
        message: String,
        downloadURL: URL?,
        ipaDownloadURL: URL?,
        sha256DownloadURL: URL?,
        ipaDownloadSize: Int64?,
        expectedSHA256: String? = nil,
        minimumSupportedVersion: String? = nil,
        policyExpiration: Date? = nil,
        policyRevision: Int? = nil
    ) {
        self.id = UUID()
        self.version = version
        self.title = title
        self.message = message
        self.downloadURL = downloadURL
        self.ipaDownloadURL = ipaDownloadURL
        self.sha256DownloadURL = sha256DownloadURL
        self.ipaDownloadSize = ipaDownloadSize
        self.expectedSHA256 = expectedSHA256
        self.minimumSupportedVersion = minimumSupportedVersion
        self.policyExpiration = policyExpiration
        self.policyRevision = policyRevision
    }
}

enum UpdateNoticeContentPolicy {
    enum Block: Equatable {
        case heading(String)
        case item(String, String)
        case paragraph(String)
    }

    static func blocks(from message: String, version: String) -> [Block] {
        message.components(separatedBy: .newlines).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            if let marker = text.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                let title = String(text[marker.upperBound...])
                guard !["更新内容", normalizedVersion(version), "seal " + normalizedVersion(version)]
                    .contains(normalizedVersion(title)) else { return nil }
                return .heading(title)
            }
            if let marker = text.range(of: #"^(?:[-*+•·]|\d+[.)])\s+"#, options: .regularExpression) {
                let prefix = text[marker].trimmingCharacters(in: .whitespaces)
                let label = prefix.first?.isNumber == true ? prefix : "•"
                return .item(label, String(text[marker.upperBound...]))
            }
            return .paragraph(text)
        }
    }

    static func changeItems(from message: String, version: String) -> [String] {
        message.components(separatedBy: .newlines).compactMap { line in
            let isHeading = line.range(
                of: "^\\s*#{1,6}\\s+",
                options: .regularExpression
            ) != nil
            var text = line.trimmingCharacters(in: .whitespaces)
            text = text.replacingOccurrences(of: "^#{1,6}\\s+", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "^\\s*[-*•·]\\s+", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "^\\s*\\d+[.)]\\s+", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "\\*\\*(.+?)\\*\\*", with: "$1", options: .regularExpression)
            text = text.replacingOccurrences(of: "`(.+?)`", with: "$1", options: .regularExpression)
            text = text.replacingOccurrences(of: "\\[(.+?)\\]\\(.+?\\)", with: "$1", options: .regularExpression)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else { return nil }
            guard isHeading == false || normalizedVersion(trimmed) != normalizedVersion(version) else {
                return nil
            }
            return trimmed
        }
    }

    private static func normalizedVersion(_ value: String) -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("v") ? String(normalized.dropFirst()) : normalized
    }
}

struct UpdateRelease: Equatable, Sendable {
    let tag: String
    let title: String
    let message: String
    let pageURL: URL
}

private struct ParsedUpdateRelease {
    var pageURL = ""
    var title = ""
    var content = ""
}

private final class UpdateReleaseFeedParser: NSObject, XMLParserDelegate {
    private(set) var entries: [ParsedUpdateRelease] = []
    private(set) var sawFeed = false
    private var currentEntry: ParsedUpdateRelease?
    private var activeField: String?
    private var fieldText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let element = elementName.lowercased()
        if element == "feed" { sawFeed = true }
        if element == "entry" {
            currentEntry = ParsedUpdateRelease()
            return
        }
        guard currentEntry != nil else { return }
        if element == "link", attributeDict["rel"] == "alternate",
           let href = attributeDict["href"] {
            currentEntry?.pageURL = href
        } else if element == "title" || element == "content" {
            activeField = element
            fieldText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard activeField != nil else { return }
        fieldText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let element = elementName.lowercased()
        if element == activeField {
            if element == "title" { currentEntry?.title = fieldText }
            if element == "content" { currentEntry?.content = fieldText }
            activeField = nil
            fieldText = ""
        }
        if element == "entry", let currentEntry {
            entries.append(currentEntry)
            self.currentEntry = nil
        }
    }
}

actor UpdateCheckCache {
    private var cachedResult: UpdateCheckResult?
    private var inFlight: Task<UpdateCheckResult, Never>?

    func result(
        force: Bool,
        load: @escaping @Sendable () async -> UpdateCheckResult
    ) async -> UpdateCheckResult {
        if let cachedResult, force == false {
            return cachedResult
        }

        let result: UpdateCheckResult
        if let inFlight {
            result = await inFlight.value
        } else {
            let task = Task { await load() }
            inFlight = task
            result = await task.value
            cachedResult = result
            inFlight = nil
        }
        return result
    }
}

/// Public settings from the management site, separate from the IPA update manifest.
struct SealAppCollectionMaintenance: Decodable, Sendable {
    static let title = "服务器升级中"
    static let waitingTitle = "等待服务器升级"

    let enabled: Bool
    let expectedRecoveryAt: TimeInterval?

    var activeRecoveryTimestamp: TimeInterval? {
        guard enabled, let expectedRecoveryAt, expectedRecoveryAt.isFinite,
              expectedRecoveryAt > 0, expectedRecoveryAt <= 253_402_300_799 else { return nil }
        return expectedRecoveryAt
    }

    static func message(recoveryAt: Date, now: Date) -> String {
        let remaining = recoveryAt.timeIntervalSince(now)
        guard remaining > 0 else { return "升级仍在进行，请稍后再试。" }
        guard remaining >= 60 else { return "预计 1 分钟内恢复" }
        let minutes = Int((remaining / 60).rounded(.up))
        let days = minutes / 1_440
        let hours = minutes % 1_440 / 60
        let tailMinutes = minutes % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days) 天") }
        if hours > 0 { parts.append("\(hours) 小时") }
        if days == 0 && tailMinutes > 0 { parts.append("\(tailMinutes) 分钟") }
        return "预计 \(parts.joined(separator: " "))后恢复"
    }
}

struct SealClientConfiguration: Decodable, Sendable {
    struct Announcement: Decodable, Identifiable, Hashable, Sendable {
        let id: String
        let title: String
        let body: String
        let link: URL?

        var detailURL: URL? { SealClientConfiguration.publicLink(link) }

        var suppressionKey: String {
            let fields = [id, title, body, link?.absoluteString ?? ""]
            let fingerprint = fields.map { "\($0.utf8.count):\($0)" }.joined()
            return Data(SHA256.hash(data: Data(fingerprint.utf8))).base64EncodedString()
        }
    }

    struct Links: Decodable, Sendable {
        let shortcut: URL?
        let help: URL?
        let status: URL?
    }

    let schemaVersion: Int
    let showAppCollection: Bool?
    let appCollectionMaintenance: SealAppCollectionMaintenance?
    let announcements: [Announcement]
    let links: Links

    var shortcutURL: URL? {
        guard let url = Self.publicLink(links.shortcut),
              url.host?.lowercased() == "www.icloud.com",
              url.query == nil, url.fragment == nil,
              url.path.range(of: #"^/shortcuts/[a-fA-F0-9]{32}$"#, options: .regularExpression) != nil
        else { return nil }
        return url
    }

    var helpURL: URL? { Self.publicLink(links.help) }
    var statusURL: URL? { Self.publicLink(links.status) }

    private static func publicLink(_ candidate: URL?) -> URL? {
        guard let candidate, candidate.scheme?.lowercased() == "https",
              candidate.host?.isEmpty == false, candidate.user == nil,
              candidate.password == nil, candidate.port == nil else { return nil }
        return candidate
    }
}

actor SealClientConfigurationStore {
    static let shared = SealClientConfigurationStore()
    private static let endpoint = URL(string: "https://zs.mjorb.eu.cc/seal-admin.php?action=config")!
    private var lastGood: SealClientConfiguration?
    private var nextRefresh: Date?
    private var request: Task<SealClientConfiguration?, Never>?

    func configuration(force: Bool = false) async -> SealClientConfiguration? {
        if let request { return await request.value ?? lastGood }
        if !force, let nextRefresh, nextRefresh > Date() { return lastGood }

        let task = Task { await Self.fetch() }
        request = task
        let result = await task.value
        request = nil
        if let result { lastGood = result }
        nextRefresh = Date().addingTimeInterval(result == nil ? 45 : 300)
        return lastGood
    }

    private static func fetch() async -> SealClientConfiguration? {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == endpoint, data.count <= 65_536 else { return nil }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let config = try decoder.decode(SealClientConfiguration.self, from: data)
            guard config.schemaVersion == 1, config.announcements.count <= 8,
                  Set(config.announcements.map(\.id)).count == config.announcements.count
            else { return nil }
            return config
        } catch {
            return nil
        }
    }
}
