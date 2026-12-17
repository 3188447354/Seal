import CryptoKit
import Foundation
import ImageIO
import UIKit

@MainActor
final class SourceAppIconCache {
    static let shared = SourceAppIconCache()

    private let memoryCache = NSCache<NSURL, UIImage>()
    private let diskCache = SourceAppIconDiskCache()
    private var pendingImages: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        memoryCache.totalCostLimit = 32 * 1024 * 1024
    }

    /// 同步读内存缓存：跑马灯等滚动场景可直接出图，避免先闪一帧首字占位。
    func cachedImage(for url: URL) -> UIImage? {
        memoryCache.object(forKey: url as NSURL)
    }

    func image(for url: URL) async -> UIImage? {
        guard url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else {
            return nil
        }

        let key = url as NSURL
        if let cached = memoryCache.object(forKey: key) {
            return cached
        }

        if let pending = pendingImages[url] { return await pending.value }
        let pending = Task { await loadImage(for: url) }
        pendingImages[url] = pending
        defer { pendingImages.removeValue(forKey: url) }
        return await pending.value
    }

    private func loadImage(for url: URL) async -> UIImage? {
        let key = url as NSURL
        if let image = await diskCache.image(for: url) {
            memoryCache.setObject(image, forKey: key, cost: memoryCost(of: image))
            return image
        }

        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20)
        request.setValue("image/*", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let responseURL = response.url,
                  responseURL.scheme?.lowercased() == "https",
                  let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  response.mimeType?.lowercased().hasPrefix("image/") != false,
                  let image = await diskCache.store(data, for: url) else {
                return nil
            }

            memoryCache.setObject(image, forKey: key, cost: memoryCost(of: image))
            return image
        } catch {
            return nil
        }
    }

    private func memoryCost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }

}

private actor SourceAppIconDiskCache {
    private let maximumImageBytes = 8 * 1024 * 1024
    private let maximumImageDimension = 8_192
    private let maximumImagePixels = 24_000_000
    private let maximumThumbnailDimension = 256
    private let maximumDiskCacheBytes = 48 * 1024 * 1024
    private var bytesWrittenSincePrune: Int?

    func image(for url: URL) -> UIImage? {
        if let fileURL = cacheFileURL(for: url),
           let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) {
            return image.preparingForDisplay() ?? image
        }
        // Move legacy cache hits into Application Support without downloading again.
        guard let legacyURL = legacyCacheFileURL(for: url),
              let data = try? Data(contentsOf: legacyURL), let image = UIImage(data: data) else { return nil }
        if let fileURL = cacheFileURL(for: url) { persist(data, at: fileURL) }
        return image.preparingForDisplay() ?? image
    }

    func store(_ data: Data, for url: URL) -> UIImage? {
        guard data.count <= maximumImageBytes,
              let image = Self.downsample(data, maximumDimension: maximumThumbnailDimension,
                                          maximumDimensionLimit: maximumImageDimension,
                                          maximumPixelLimit: maximumImagePixels) else { return nil }
        if let fileURL = cacheFileURL(for: url), let thumbnailData = image.pngData() {
            persist(thumbnailData, at: fileURL)
        }
        return image
    }

    private func cacheFileURL(for url: URL) -> URL? {
        guard let supportRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = supportRoot
            .appendingPathComponent("Seal", isDirectory: true)
            .appendingPathComponent("AppSourceIcons", isDirectory: true)
        let digest = cacheDigest(for: url)
        return directory.appendingPathComponent("\(digest).png", isDirectory: false)
    }

    private func legacyCacheFileURL(for url: URL) -> URL? {
        guard let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = cacheRoot
            .appendingPathComponent("Seal", isDirectory: true)
            .appendingPathComponent("AppSourceIcons", isDirectory: true)
        return directory.appendingPathComponent("\(cacheDigest(for: url)).png", isDirectory: false)
    }

    private func cacheDigest(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func persist(_ data: Data, at fileURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var directoryURL = fileURL.deletingLastPathComponent()
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? directoryURL.setResourceValues(resourceValues)
            try data.write(to: fileURL, options: .atomic)
            bytesWrittenSincePrune = (bytesWrittenSincePrune ?? 1_048_576) + data.count
            if let bytesWrittenSincePrune, bytesWrittenSincePrune >= 1_048_576 {
                self.bytesWrittenSincePrune = 0
                pruneDiskCacheIfNeeded(in: fileURL.deletingLastPathComponent())
            }
        } catch {
            // A failed cache write does not prevent showing the downloaded icon.
        }
    }

    private func pruneDiskCacheIfNeeded(in directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let entries = files.compactMap { url -> (url: URL, size: Int, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  let size = values.fileSize else {
                return nil
            }
            return (url, size, values.contentModificationDate ?? .distantPast)
        }
        var totalBytes = entries.reduce(0) { $0 + $1.size }
        guard totalBytes > maximumDiskCacheBytes else { return }

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            try? fileManager.removeItem(at: entry.url)
            totalBytes -= entry.size
            if totalBytes <= maximumDiskCacheBytes * 3 / 4 { break }
        }
    }

    private static func downsample(
        _ data: Data,
        maximumDimension: Int,
        maximumDimensionLimit: Int,
        maximumPixelLimit: Int
    ) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,
              height > 0,
              width <= maximumDimensionLimit,
              height <= maximumDimensionLimit,
              width <= maximumPixelLimit / height else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: thumbnail)
    }
}
