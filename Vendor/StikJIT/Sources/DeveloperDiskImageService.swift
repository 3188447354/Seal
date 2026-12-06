import Darwin
import Foundation

public struct DDIPaths: Sendable {

    public var imagePath: String

    public var trustcachePath: String

    public var manifestPath: String

    public var cryptexInfoPath: String

    public var rootHashPath: String

    public init(imagePath: String,
                trustcachePath: String,
                manifestPath: String,
                cryptexInfoPath: String? = nil,
                rootHashPath: String? = nil) {
        self.imagePath = imagePath
        self.trustcachePath = trustcachePath
        self.manifestPath = manifestPath
        self.cryptexInfoPath = cryptexInfoPath ?? "\(imagePath).cryptex_info"
        self.rootHashPath = rootHashPath ?? "\(imagePath).root_hash"
    }

    public static func `default`(in directory: URL) -> DDIPaths {
        DDIPaths(
            imagePath: directory.appendingPathComponent("DDI/Image.dmg").path,
            trustcachePath: directory.appendingPathComponent("DDI/Image.dmg.trustcache").path,
            manifestPath: directory.appendingPathComponent("DDI/BuildManifest.plist").path)
    }

    var allFilesUsable: Bool {
        let fileManager = FileManager.default
        let requiredPaths = DDIMountMethod.current == .cryptex ? allPaths : personalizedPaths
        let requiredFilesUsable = requiredPaths.allSatisfy { path in
            guard fileManager.isReadableFile(atPath: path),
                  let attributes = try? fileManager.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber else {
                return false
            }
            return size.int64Value > 0 && DDIDownloadCatalog.isPayload(at: URL(fileURLWithPath: path))
        }
        if DDIMountMethod.current == .personalized {
            return requiredFilesUsable && cryptexOnlyPaths.allSatisfy { !fileManager.fileExists(atPath: $0) }
        }
        return requiredFilesUsable
    }

    var allPaths: [String] {
        personalizedPaths + cryptexOnlyPaths
    }

    var personalizedPaths: [String] {
        [imagePath, trustcachePath, manifestPath]
    }

    var cryptexOnlyPaths: [String] {
        [cryptexInfoPath, rootHashPath]
    }

    func removeCachedFiles() throws {
        let fileManager = FileManager.default
        for path in Set(allPaths) where fileManager.fileExists(atPath: path) {
            try fileManager.removeItem(atPath: path)
        }
    }

    func removeCryptexOnlyFiles() throws {
        let fileManager = FileManager.default
        for path in Set(cryptexOnlyPaths) where fileManager.fileExists(atPath: path) {
            try fileManager.removeItem(atPath: path)
        }
    }
}

enum DDIMountMethod: String {
    case cryptex
    case personalized

    static var current: DDIMountMethod {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4)
            ? .cryptex
            : .personalized
    }
}

struct DDIDownloadItem {
    let name: String
    let destinationPath: String
    let urls: [URL]

    func failure(at url: URL, error: Error) -> String {
        let detail = error as NSError
        let description = (error as? StikJITError)?.localizedDescription ?? detail.localizedDescription
        return "\(name) @ \(url.host ?? "unknown"): \(detail.domain) (\(detail.code)) \(description)"
    }

    func install(_ temporary: URL, response: URLResponse?, from url: URL) throws {
        guard let response = response as? HTTPURLResponse else {
            throw StikJITError.ddiDownload("invalid response")
        }
        let host = response.url?.host ?? url.host ?? "unknown"
        guard response.statusCode == 200 else {
            throw StikJITError.ddiDownload("HTTP \(response.statusCode) (\(host))")
        }
        guard DDIDownloadCatalog.isPayload(at: temporary) else {
            throw StikJITError.ddiDownload("empty file, HTML response or Git LFS pointer (\(host))")
        }
        if name == "BuildManifest.plist" {
            let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 16 * 1024 * 1024,
                  let data = try? Data(contentsOf: temporary),
                  let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  manifest["BuildIdentities"] is [[String: Any]] else {
                throw StikJITError.ddiDownload("invalid BuildManifest.plist (\(host))")
            }
        }
        let destination = URL(fileURLWithPath: destinationPath)
        let directory = destination.deletingLastPathComponent()
        let staging = directory.appendingPathComponent(".ddi-download-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.moveItem(at: temporary, to: staging)
        guard Darwin.rename(staging.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}

enum DDIDownloadCatalog {
    static func items(for paths: DDIPaths) -> [DDIDownloadItem] {
#if os(tvOS)
        let platform = "tvOS"
#else
        let platform = "iOS"
#endif
        let directory = DDIMountMethod.current == .cryptex ? "Xcode_\(platform)_DDI_Cryptex" : "Xcode_\(platform)_DDI_Personalized"
        let repository = "doronz88/DeveloperDiskImage"
        let folder = "PersonalizedImages/" + directory
        let raw = URL(string: "https://raw.githubusercontent.com/\(repository)/main/\(folder)")!
        let github = URL(string: "https://github.com/\(repository)/raw/refs/heads/main/\(folder)")!
        func item(_ name: String, _ destination: String) -> DDIDownloadItem {
            let bases = [raw, github]
            return DDIDownloadItem(name: name, destinationPath: destination, urls: bases.map { $0.appendingPathComponent(name) })
        }
        var items = [
            item("BuildManifest.plist", paths.manifestPath),
            item("Image.dmg", paths.imagePath),
            item("Image.dmg.trustcache", paths.trustcachePath)
        ]
        if DDIMountMethod.current == .cryptex {
            items.append(item("Image.dmg.cryptex_info", paths.cryptexInfoPath))
            items.append(item("Image.dmg.root_hash", paths.rootHashPath))
        }
        return items
    }

    static func isPayload(at url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let prefix = try? file.read(upToCount: 256), !prefix.isEmpty else { return false }
        let text = String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !text.hasPrefix("version https://git-lfs.github.com/spec/v1")
            && !text.hasPrefix("<!doctype html") && !text.hasPrefix("<html")
    }

}

@available(iOS 17.4, tvOS 17.4, *)
public actor DeveloperDiskImageService {

    private static let sharedInstance = DeveloperDiskImageService()

    public static var shared: DeveloperDiskImageService { sharedInstance }

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func downloadIfNeeded(to paths: DDIPaths, progress: @escaping (Double, String) -> Void = { _, _ in }) async throws {
        guard !paths.allFilesUsable else { return }
        try await download(to: paths, progress: progress)
    }

    public func download(to paths: DDIPaths, progress: @escaping (Double, String) -> Void = { _, _ in }) async throws {
        let items = DDIDownloadCatalog.items(for: paths)

        let total = Double(items.count)
        for (index, item) in items.enumerated() {
            progress(Double(index) / total, "Downloading \(item.name)...")
            try await downloadFile(item)
            progress(Double(index + 1) / total, "\(item.name) ready")
        }
        if DDIMountMethod.current == .personalized {
            try paths.removeCryptexOnlyFiles()
        }
    }

    private func downloadFile(_ item: DDIDownloadItem) async throws {
        var failures: [String] = []
        for url in item.urls {
            try Task.checkCancellation()
            do {
                let (temporary, response) = try await session.download(from: url)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                try item.install(temporary, response: response, from: url)
                return
            } catch {
                try Task.checkCancellation()
                failures.append(item.failure(at: url, error: error))
                if !(error is URLError) && !(error is StikJITError) { break }
            }
        }
        throw StikJITError.ddiDownload(failures.joined(separator: " | "))
    }
}
