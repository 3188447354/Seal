import Foundation

/// Projects official public GitHub Releases onto Seal's existing catalog and download model.
struct GitHubReleaseAppSource: Sendable {
    let owner: String
    let repository: String

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host?.lowercased() == "github.com",
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil else { return nil }
        let parts = components.path.split(separator: "/")
        let releases = parts.count >= 3 && parts[2].lowercased() == "releases"
        guard parts.count == 2 || (releases && (parts.count == 3 || (parts.count == 4 && parts[3] == "latest"))),
              parts.prefix(2).allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
                      && $0.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90)
                          || ($0 >= 97 && $0 <= 122) || [45, 46, 95].contains($0) }
              }) else { return nil }
        let repository = String(parts[1])
        self.owner = String(parts[0])
        self.repository = repository.hasSuffix(".git") ? String(repository.dropLast(4)) : repository
        guard !self.repository.isEmpty, self.repository != ".", self.repository != ".." else { return nil }
    }

    private func url(host: String, path: String, query: [URLQueryItem]? = nil) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query
        // Host, path components and query names are fixed or validated above.
        return components.url!
    }

    var catalogURL: URL { url(host: "github.com", path: "/\(owner.lowercased())/\(repository.lowercased())/releases") }

    var apiURL: URL {
        url(host: "api.github.com", path: "/repos/\(owner)/\(repository)/releases",
            query: [URLQueryItem(name: "per_page", value: "50")])
    }

    var metadataURL: URL { url(host: "api.github.com", path: "/repos/\(owner)/\(repository)") }

    static func repositoryIsPrivate(_ data: Data) throws -> Bool {
        struct Metadata: Decodable {
            let isPrivate: Bool
            enum CodingKeys: String, CodingKey { case isPrivate = "private" }
        }
        return try JSONDecoder().decode(Metadata.self, from: data).isPrivate
    }

    private var assetPath: String { "/repos/\(owner)/\(repository)/releases/assets/" }

    func ownsAssetURL(_ url: URL) -> Bool {
        guard Self.isAPIOrigin(url), url.query == nil, url.fragment == nil,
              url.path.lowercased().hasPrefix(assetPath.lowercased()) else { return false }
        let suffix = url.path.dropFirst(assetPath.count)
        return !suffix.isEmpty && suffix.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func isAPIOrigin(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "api.github.com"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }

    static func redirectedAssetRequest(_ request: URLRequest) -> URLRequest? {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(),
              isAPIOrigin(url) || host.hasSuffix(".githubusercontent.com") else { return nil }
        var redirected = request
        if !isAPIOrigin(url) { redirected.setValue(nil, forHTTPHeaderField: "Authorization") }
        return redirected
    }

    func catalog(from data: Data, authenticated: Bool = false) throws -> AppSourceCatalogDocument {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases = try decoder.decode([Release].self, from: data)
        var byProduct: [String: Product] = [:]
        for release in releases.filter({ !$0.draft }).sorted(by: {
            ($0.publishedAt ?? "") > ($1.publishedAt ?? "")
        }) {
            try Task.checkCancellation()
            let tag = release.tagName
            let displayVersion = tag.lowercased().hasPrefix("v") && tag.dropFirst().first?.isNumber == true
                ? String(tag.dropFirst()) : tag
            for asset in release.assets {
                guard asset.state == "uploaded", let packageURL = asset.packageURL else { continue }
                let ext = packageURL.pathExtension.lowercased()
                let isPlugin = ext == "deb" || ext == "dylib"
                let name = asset.productName(tag: release.tagName)
                let key = "\(isPlugin ? "plugin" : "app")|\(name.lowercased())"
                var product = byProduct[key] ?? Product(name: name, isPlugin: isPlugin, versions: [])
                let authenticatedURL = authenticated ? asset.id.map {
                    url(host: "api.github.com", path: assetPath + String($0))
                } : nil
                let downloadURL = authenticatedURL ?? packageURL
                product.versions.append(AppSourceVersion(
                    version: displayVersion, marketingVersion: nil, buildVersion: nil,
                    date: release.publishedAt, localizedDescription: release.body,
                    downloadURLString: downloadURL.absoluteString, size: asset.size,
                    minOSVersion: nil, maxOSVersion: nil, sha256: asset.sha256
                ))
                byProduct[key] = product
            }
        }
        let apps = byProduct.keys.sorted().compactMap { byProduct[$0] }.map { product in
            AppSourceApp(
                name: product.name, bundleIdentifier: nil, developerName: owner,
                localizedDescription: product.versions.first?.localizedDescription,
                category: product.isPlugin ? "插件" : "应用", iconURLString: nil, versions: product.versions
            )
        }
        let manifest = Manifest(name: "\(owner)/\(repository)", website: catalogURL, apps: apps)
        return try JSONDecoder().decode(AppSourceCatalogDocument.self, from: JSONEncoder().encode(manifest))
    }

    private struct Manifest: Encodable {
        let name: String
        let website: URL
        let apps: [AppSourceApp]
    }

    private struct Product {
        let name: String
        let isPlugin: Bool
        var versions: [AppSourceVersion]
    }

    private struct Release: Decodable {
        let tagName: String
        let draft: Bool
        let publishedAt: String?
        let body: String?
        let assets: [Asset]
    }

    private struct Asset: Decodable {
        let id: Int64?
        let name: String
        let size: Int64
        let state: String
        let browserDownloadUrl: URL
        let digest: String?

        var packageURL: URL? {
            let url = browserDownloadUrl
            guard url.scheme == "https", url.host?.lowercased() == "github.com",
                  url.user == nil, url.password == nil, url.fragment == nil,
                  url.port == nil || url.port == 443,
                  ["ipa", "tipa", "deb", "dylib"].contains(url.pathExtension.lowercased()) else { return nil }
            return url
        }

        var sha256: String? {
            guard let digest, digest.hasPrefix("sha256:") else { return nil }
            let hash = digest.dropFirst(7)
            guard hash.utf8.count == 64, hash.utf8.allSatisfy({
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
            }) else { return nil }
            return hash.lowercased()
        }

        func productName(tag: String) -> String {
            let stem = (name as NSString).deletingPathExtension
            let tagWithoutPrefix = tag.lowercased().hasPrefix("v") ? String(tag.dropFirst()) : tag
            for version in [tag, tagWithoutPrefix] where !version.isEmpty {
                for separator in ["-", "_", " "] {
                    if let range = stem.range(of: separator + version, options: [.caseInsensitive, .anchored, .backwards]),
                       range.lowerBound != stem.startIndex {
                        return String(stem[..<range.lowerBound])
                    }
                }
            }
            return stem.isEmpty ? name : stem
        }
    }
}
