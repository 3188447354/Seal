import Foundation
import ZIPFoundation

enum IPAArchivePathEncoding: Equatable, Sendable {
    case utf8
    case archiveDefault

    var foundationEncoding: String.Encoding? {
        self == .utf8 ? .utf8 : nil
    }

    func path(for entry: Entry) -> String {
        switch self {
        case .utf8:
            return entry.path(using: .utf8)
        case .archiveDefault:
            return entry.path
        }
    }
}

enum IPAArchivePathPolicy {
    static func isPackagingMetadata(_ path: String) -> Bool {
        (ArchivePathValidator.normalizedArchivePath(path) ?? path)
            .split(separator: "/").contains {
                $0 == "__MACOSX" || $0 == ".DS_Store" || $0.hasPrefix("._")
            }
    }

    static func isMainInfoPlist(_ path: String) -> Bool {
        guard let normalized = ArchivePathValidator.normalizedArchivePath(path) else {
            return false
        }
        let components = normalized.split(separator: "/")
        return components.count == 3 && components[0] == "Payload"
            && components[1].lowercased().hasSuffix(".app") && components[2] == "Info.plist"
            && !isPackagingMetadata(normalized)
    }

    static func canImportDownloadedIPA(in archive: Archive) throws -> Bool {
        var hasPayload = false
        var nestedCount = 0
        for (index, entry) in archive.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            guard let path = ArchivePathValidator.normalizedArchivePath(entry.path) else {
                return false
            }
            if path == "Payload" || path.hasPrefix("Payload/") { hasPayload = true }
            if entry.type == .file, !isPackagingMetadata(path), path.lowercased().hasSuffix(".ipa") {
                nestedCount += 1
            }
        }
        // The import workflow unwraps one embedded IPA and validates it after extraction.
        if !hasPayload { return nestedCount == 1 }
        try Task.checkCancellation()
        let limit = ArchiveLimits().maximumMetadataSize
        return hasDeclaredMainExecutable(in: archive, pathEncoding: .utf8, maximumMetadataSize: limit)
            || hasDeclaredMainExecutable(in: archive, pathEncoding: nil, maximumMetadataSize: limit)
    }

    static func selectEncoding(
        utf8Archive: Archive?,
        defaultArchive: Archive,
        maximumMetadataSize: UInt64
    ) -> IPAArchivePathEncoding {
        if let utf8Archive,
           hasDeclaredMainExecutable(
               in: utf8Archive,
               pathEncoding: .utf8,
               maximumMetadataSize: maximumMetadataSize
           ) {
            return .utf8
        }
        if hasDeclaredMainExecutable(
            in: defaultArchive,
            pathEncoding: nil,
            maximumMetadataSize: maximumMetadataSize
        ) {
            return .archiveDefault
        }
        if let utf8Archive, hasMainAppInfo(in: utf8Archive, pathEncoding: .utf8) {
            return .utf8
        }
        return .archiveDefault
    }

    static func hasDeclaredMainExecutable(
        in archive: Archive,
        pathEncoding: String.Encoding?,
        maximumMetadataSize: UInt64
    ) -> Bool {
        func path(for entry: Entry) -> String {
            let raw = pathEncoding.map { entry.path(using: $0) } ?? entry.path
            return ArchivePathValidator.normalizedArchivePath(raw) ?? raw
        }
        var infoEntry: Entry?
        var infoCount = 0
        for entry in archive {
            guard entry.type == .file, isMainInfoPlist(path(for: entry)) else { continue }
            infoCount += 1
            guard infoCount == 1 else { return false }
            infoEntry = entry
        }
        guard infoCount == 1,
              let infoEntry,
              infoEntry.uncompressedSize <= maximumMetadataSize else { return false }

        var infoData = Data()
        do {
            _ = try archive.extract(infoEntry) { chunk in
                let currentSize = UInt64(infoData.count)
                guard currentSize <= maximumMetadataSize,
                      UInt64(chunk.count) <= maximumMetadataSize - currentSize else {
                    throw CocoaError(.fileReadTooLarge)
                }
                infoData.append(chunk)
            }
        } catch {
            return false
        }
        guard let info = try? PropertyListSerialization.propertyList(
            from: infoData,
            options: [],
            format: nil
        ) as? [String: Any],
        let executable = info["CFBundleExecutable"] as? String,
        executable.isEmpty == false,
        executable.contains("/") == false,
        executable.contains("\\") == false,
        executable.contains("\0") == false else { return false }

        let appRoot = path(for: infoEntry).split(separator: "/").dropLast().joined(separator: "/")
        let executablePath = "\(appRoot)/\(executable)"
        for entry in archive {
            if path(for: entry) == executablePath,
               entry.type == .file,
               entry.uncompressedSize > 0 {
                return true
            }
        }
        return false
    }

    private static func hasMainAppInfo(
        in archive: Archive,
        pathEncoding: String.Encoding?
    ) -> Bool {
        var infoCount = 0
        for entry in archive {
            let path = pathEncoding.map { entry.path(using: $0) } ?? entry.path
            if entry.type == .file, isMainInfoPlist(path) {
                infoCount += 1
                if infoCount > 1 { return false }
            }
        }
        return infoCount == 1
    }
}
