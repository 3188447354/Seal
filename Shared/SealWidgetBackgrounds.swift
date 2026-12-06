import Foundation
import CoreGraphics

enum SealWidgetPhotoFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case small
    case medium

    var id: Self { self }
    var title: String { self == .small ? "小号" : "中号" }
    var widgetKind: String { self == .small ? SealWidgetSnapshot.widgetKind : SealWidgetSnapshot.overviewKind }
    var aspectRatio: CGFloat { self == .small ? 1 : 338 / 158 }
}

struct SealWidgetAppearance: Codable, Equatable, Sendable {
    var photoID: UUID?
    var palette: SigningWidgetPalette = .automatic
    var brightness: Double = 0

    // Keep the stored value compatible with the previous brightness setting.
    var contrastLevel: Int {
        get { Int((-2 * min(1, max(-1, brightness))).rounded()) }
        set { brightness = -Double(min(2, max(-2, newValue))) / 2 }
    }

}

struct SealWidgetCrop: Codable, Sendable {
    var zoom: CGFloat = 1
    var offset: CGSize = .zero

    func imageRect(source: CGSize, viewport: CGSize) -> CGRect {
        guard source.width > 0, source.height > 0 else { return .zero }
        let scale = max(viewport.width / source.width, viewport.height / source.height) * zoom
        let width = source.width * scale
        let height = source.height * scale
        let horizontal = max(0, width - viewport.width) / 2
        let vertical = max(0, height - viewport.height) / 2
        return CGRect(x: horizontal * (clamp(offset.width) - 1),
                      y: vertical * (clamp(offset.height) - 1),
                      width: width, height: height)
    }

    func moved(by translation: CGSize, source: CGSize, viewport: CGSize) -> Self {
        let rect = imageRect(source: source, viewport: viewport)
        let horizontal = (rect.width - viewport.width) / 2
        let vertical = (rect.height - viewport.height) / 2
        return Self(zoom: zoom, offset: CGSize(
            width: horizontal > 0 ? clamp(offset.width + translation.width / horizontal) : offset.width,
            height: vertical > 0 ? clamp(offset.height + translation.height / vertical) : offset.height
        ))
    }

    private func clamp(_ value: CGFloat) -> CGFloat { max(-1, min(1, value)) }
}

struct SealWidgetPhoto: Codable, Identifiable, Sendable {
    let id: UUID
    let family: SealWidgetPhotoFamily
    let createdAt: Date
}

enum SealWidgetBackgrounds {
    enum StorageError: Error { case unavailable }

    static func photos(for family: SealWidgetPhotoFamily? = nil) -> [SealWidgetPhoto] {
        var result: [UUID: SealWidgetPhoto] = [:]
        for root in SealWidgetSnapshot.backgroundDirectories {
            let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                            options: [.skipsHiddenFiles])) ?? []
            for directory in directories {
                guard let id = UUID(uuidString: directory.lastPathComponent), result[id] == nil,
                      let data = try? Data(contentsOf: directory.appending(path: "photo.json")),
                      let photo = try? JSONDecoder().decode(SealWidgetPhoto.self, from: data),
                      photo.id == id,
                      family == nil || family == photo.family else { continue }
                result[id] = photo
            }
        }
        return result.values.sorted { $0.createdAt > $1.createdAt }
    }

    private struct Composition: Codable {
        let crop: SealWidgetCrop
        let jpeg: Data
    }

    private static let photoWriteOptions: Data.WritingOptions = [
        .atomic, .completeFileProtectionUntilFirstUserAuthentication
    ]

    private static func composition(in directory: URL) -> Composition? {
        guard let data = try? Data(contentsOf: directory.appending(path: "composition.plist")) else { return nil }
        return try? PropertyListDecoder().decode(Composition.self, from: data)
    }

    static func image(_ id: UUID) -> Data? {
        for root in SealWidgetSnapshot.backgroundDirectories {
            let directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
            if let composition = composition(in: directory) { return composition.jpeg }
            if let data = try? Data(contentsOf: directory.appending(path: "photo.jpg"), options: .mappedIfSafe) {
                return data
            }
        }
        return nil
    }

    static func editingImage(_ id: UUID) -> (data: Data, crop: SealWidgetCrop)? {
        for root in SealWidgetSnapshot.backgroundDirectories {
            let directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
            let original = (try? Data(contentsOf: directory.appending(path: "original.jpg"), options: .mappedIfSafe))
                ?? (try? Data(contentsOf: directory.appending(path: "photo.jpg"), options: .mappedIfSafe))
            if let original {
                return (original, composition(in: directory)?.crop ?? SealWidgetCrop())
            }
        }
        return nil
    }

    static func save(_ photo: SealWidgetPhoto, original: Data, jpeg: Data, crop: SealWidgetCrop) throws {
        let metadata = try JSONEncoder().encode(photo)
        let composition = try PropertyListEncoder().encode(Composition(crop: crop, jpeg: jpeg))
        let manager = FileManager.default
        var saved = false
        for root in SealWidgetSnapshot.backgroundDirectories {
            let staged = root.appending(path: "." + photo.id.uuidString, directoryHint: .isDirectory)
            do {
                try manager.createDirectory(at: staged, withIntermediateDirectories: true)
                try original.write(to: staged.appending(path: "original.jpg"), options: photoWriteOptions)
                try composition.write(to: staged.appending(path: "composition.plist"), options: photoWriteOptions)
                try metadata.write(to: staged.appending(path: "photo.json"), options: photoWriteOptions)
                try manager.moveItem(at: staged, to: root.appending(path: photo.id.uuidString, directoryHint: .isDirectory))
                saved = true
            } catch {
                try? manager.removeItem(at: staged)
            }
        }
        if !saved { throw StorageError.unavailable }
    }

    static func updateCrop(_ id: UUID, jpeg: Data, crop: SealWidgetCrop) throws {
        let composition = try PropertyListEncoder().encode(Composition(crop: crop, jpeg: jpeg))
        var saved = false
        for root in SealWidgetSnapshot.backgroundDirectories {
            let directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
            do {
                try composition.write(to: directory.appending(path: "composition.plist"), options: photoWriteOptions)
                saved = true
            } catch { continue }
        }
        if !saved { throw StorageError.unavailable }
    }

    static func remove(_ id: UUID) throws {
        var firstError: Error?
        for root in SealWidgetSnapshot.backgroundDirectories {
            let directory = root.appending(path: id.uuidString, directoryHint: .isDirectory)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }
}
