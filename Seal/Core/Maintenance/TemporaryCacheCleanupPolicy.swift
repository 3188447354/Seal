import Foundation

/// 清理明确的历史工作目录；当前进程碰过的目录、持久缓存与符号链接都保留。
enum TemporaryCacheCleanupPolicy {
    static func removeAbandonedDirectories(in sealCache: URL, before sessionStart: Date, now: Date = Date()) throws -> Int {
        let manager = FileManager.default
        guard manager.fileExists(atPath: sealCache.path),
              try sealCache.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return 0 }
        let cutoff = min(sessionStart, now.addingTimeInterval(-600))
        var removed = 0
        for name in ["Temp", "Signing", "Exports"] {
            let root = sealCache.appending(path: name, directoryHint: .isDirectory)
            guard manager.fileExists(atPath: root.path),
                  try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            let candidates = try manager.contentsOfDirectory(at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey], options: [])
            for candidate in candidates {
                try Task.checkCancellation()
                guard UUID(uuidString: candidate.lastPathComponent) != nil else { continue }
                let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isSymbolicLinkKey]
                let values = try candidate.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true, let modified = values.contentModificationDate,
                      modified < cutoff else { continue }
                guard let files = manager.enumerator(at: candidate, includingPropertiesForKeys: Array(keys)) else { continue }
                var safe = true
                for case let file as URL in files {
                    let metadata = try file.resourceValues(forKeys: keys)
                    if metadata.isSymbolicLink == true || metadata.contentModificationDate.map({ $0 >= cutoff }) != false {
                        safe = false; break
                    }
                }
                guard safe else { continue }
                try manager.removeItem(at: candidate)
                removed += 1
            }
        }
        // Source downloads are one-shot files handed to import or share.
        let downloads = sealCache.appending(path: "SourceDownloads", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .creationDateKey]
        if manager.fileExists(atPath: downloads.path),
           try downloads.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
            for package in try manager.contentsOfDirectory(at: downloads, includingPropertiesForKeys: Array(keys)) {
                try Task.checkCancellation()
                guard package.pathExtension == "ipa",
                      UUID(uuidString: package.deletingPathExtension().lastPathComponent) != nil,
                      let values = try? package.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      let created = values.creationDate, created < sessionStart,
                      let modified = values.contentModificationDate, modified < sessionStart else { continue }
                do {
                    try manager.removeItem(at: package)
                    removed += 1
                } catch CocoaError.fileNoSuchFile {
                    continue
                }
            }
        }
        return removed
    }
}
