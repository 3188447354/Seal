import Foundation

/// Box 专属日志：单独一份文件，不混进 Seal 主日志。
/// 路径 ~/Library/Application Support/Seal/BoxV2/box.log，宿主、客进程
/// （LiveProcess 扩展/经典模式）、TweakLoader 都往同一文件追加，每行实时
/// 写盘（synchronize），崩了不丢尾巴。Box 页内可查看/分享导出。
enum BoxLog {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Seal/BoxV2/box.log")
    }

    private static let lock = NSLock()
    private static let maxBytes: UInt64 = 512 * 1024

    static func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value,
           size > maxBytes {
            try? fm.removeItem(at: url)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "\(stamp) pid=\(ProcessInfo.processInfo.processIdentifier) \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.synchronize()
        } else {
            try? data.write(to: url)
        }
    }

    static func read() -> String {
        (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "（暂无 Box 日志）"
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }
}
