import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Box 专属日志：单独一份文件，不混进 Seal 主日志。
/// 路径 ~/Library/Application Support/Seal/BoxV2/box.log，宿主、客进程
/// （LiveProcess 扩展/经典模式）、TweakLoader 都往同一文件追加，每行实时
/// 写盘（synchronize），崩了不丢尾巴。Box 页内可查看/分享导出。
///
/// 写入与读出都脱敏：完整沙盒路径只留末段、邮箱打码、单行限长，分享的
/// 是脱敏副本而不是原文件。Swift 与 ObjC 写者（Runtime/LiveProcess/
/// Multitask）统一 flock 串行化+同口径脱敏；轮转只在 Swift 侧做，
/// 轮转窗口内可能丢极少数行。
enum BoxLog {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Seal/BoxV2/box.log")
    }

    private static let lock = NSLock()
    private static let maxBytes: UInt64 = 512 * 1024
    private static let maxLineCharacters = 2_000

    /// Redact anything that should not leave the device in a shared log:
    /// absolute paths collapse to their last component, the home directory
    /// becomes ~, email addresses are masked, and overlong lines (exception
    /// reasons, call stacks, dlerror dumps) are truncated.
    static func redacted(_ line: String) -> String {
        var text = line
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if !home.isEmpty {
            text = text.replacingOccurrences(of: home, with: "~")
        }
        // /a/b/c/d -> …/d  (keep short relative fragments readable)
        if let regex = try? NSRegularExpression(
            pattern: #"(?:/[A-Za-z0-9._~%+-]+){3,}"#) {
            let range = NSRange(text.startIndex..., in: text)
            var result = ""
            var cursor = text.startIndex
            for match in regex.matches(in: text, range: range) {
                guard let matchRange = Range(match.range, in: text) else { continue }
                result += text[cursor..<matchRange.lowerBound]
                let last = text[matchRange].split(separator: "/").last.map(String.init) ?? ""
                result += "…/" + last
                cursor = matchRange.upperBound
            }
            result += text[cursor...]
            text = result
        }
        if let regex = try? NSRegularExpression(
            pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#) {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text),
                withTemplate: "<email>")
        }
        if text.count > maxLineCharacters {
            text = String(text.prefix(maxLineCharacters)) + "…<truncated>"
        }
        return text
    }

    static func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        rotateIfNeeded(url)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "\(stamp) pid=\(ProcessInfo.processInfo.processIdentifier) \(redacted(line))\n"
        guard let data = entry.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            #if canImport(Darwin)
            flock(handle.fileDescriptor, LOCK_EX)
            defer { flock(handle.fileDescriptor, LOCK_UN) }
            #endif
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.synchronize()
        } else {
            try? data.write(to: url)
        }
    }

    /// Keep the newest half instead of deleting the whole log at the cap,
    /// so the lines leading up to a crash survive rotation.
    private static func rotateIfNeeded(_ url: URL) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value,
              size > maxBytes,
              let data = try? Data(contentsOf: url), data.count > Int(maxBytes / 2) else { return }
        var tail = data.suffix(Int(maxBytes / 2))
        if let newline = tail.firstIndex(of: 0x0A) {
            tail = tail[tail.index(after: newline)...]
        }
        try? Data(tail).write(to: url, options: .atomic)
    }

    /// Create the log file if absent so sharing never points at a
    /// nonexistent file. Returns whether a readable file is in place.
    @discardableResult
    static func ensureFile() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            try? Data().write(to: url)
        }
        return fm.fileExists(atPath: url.path)
    }

    static func read() -> String {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return "（暂无 Box 日志）"
        }
        // Display/share only a bounded tail; the file itself is capped by
        // rotation, but ObjC writers can still grow it between rotations.
        let tail = data.suffix(256 * 1024)
        let text = String(decoding: tail, as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { redacted(String($0)) }
            .joined(separator: "\n")
    }

    /// A redacted copy for sharing; the live log file is never shared raw.
    static func exportURL() -> URL {
        ensureFile()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("box-log-export.log")
        try? Data(read().utf8).write(to: url, options: .atomic)
        return url
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL)
    }
}
