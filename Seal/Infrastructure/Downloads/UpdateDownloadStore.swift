import CryptoKit
import Foundation

private func downloadFileKey(for url: URL) -> String {
    let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
    return String(digest.prefix(32))
}

private protocol UpdateDownloadRecord: Codable {
    var sourceURL: String { get }
}

/// 两种下载登记共用文件索引。namespace 与目录一起区分记录类型和下载渠道。
private struct UpdateDownloadRecordFiles<Record: UpdateDownloadRecord>: Sendable {
    let namespace: String

    func save(_ record: Record, for url: URL, in directory: URL) throws {
        try JSONEncoder().encode(record).write(
            to: fileURL(for: url, in: directory),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    func load(for url: URL, in directory: URL) -> Record? {
        read(at: fileURL(for: url, in: directory))
            ?? matchingLegacyRecord(for: url, in: directory)
    }

    func all(in directory: URL) -> [Record] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let currentFiles = files.filter {
            $0.lastPathComponent.hasPrefix("\(namespace)-") && $0.pathExtension == "json"
        }
        // 保留既有枚举语义：旧记录排在最后，同一源 URL 的重复项以最后解码的一份为准。
        let records = (currentFiles + [legacyFileURL(in: directory)]).compactMap { read(at: $0) }
        return Array(records.reduce(into: [String: Record]()) { $0[$1.sourceURL] = $1 }.values)
    }

    func clear(for url: URL, in directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: url, in: directory))
        if matchingLegacyRecord(for: url, in: directory) != nil {
            try? FileManager.default.removeItem(at: legacyFileURL(in: directory))
        }
    }

    private func fileURL(for url: URL, in directory: URL) -> URL {
        directory.appending(path: "\(namespace)-\(downloadFileKey(for: url)).json")
    }

    private func legacyFileURL(in directory: URL) -> URL {
        directory.appending(path: "\(namespace).json")
    }

    private func matchingLegacyRecord(for url: URL, in directory: URL) -> Record? {
        guard let legacy = read(at: legacyFileURL(in: directory)), legacy.sourceURL == url.absoluteString else {
            return nil
        }
        return legacy
    }

    private func read(at file: URL) -> Record? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
}

/// 文件只存储系统提供的不透明 resumeData。文件名沿用下载源 URL 的摘要。
enum UpdateDownloadResumeStore {
    static func fileURL(for sourceURL: URL, in directory: URL) -> URL {
        directory.appending(path: "seal-update-resume-\(downloadFileKey(for: sourceURL)).data")
    }

    static func save(_ data: Data, for sourceURL: URL, in directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL(for: sourceURL, in: directory), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load(for sourceURL: URL, in directory: URL) -> Data? {
        try? Data(contentsOf: fileURL(for: sourceURL, in: directory))
    }

    static func clear(for sourceURL: URL, in directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: sourceURL, in: directory))
    }
}

/// 后台会话重连时用源 URL 和输出路径匹配任务，沿用当前重试预算。
struct UpdateDownloadPendingRecord: UpdateDownloadRecord {
    var sourceURL: String
    var destinationPath: String
    var expectedSize: Int64?
    var isFinished: Bool
    /// 旧版本记录缺少这两个字段；接管时继续按已有默认值恢复。
    var attemptKind: UpdateDownloadAttemptKind?
    var alreadyRetriedFresh: Bool?
}

enum UpdateDownloadPendingStore {
    private static let files = UpdateDownloadRecordFiles<UpdateDownloadPendingRecord>(namespace: "seal-update-pending")

    static func save(_ record: UpdateDownloadPendingRecord, in directory: URL) throws {
        guard let url = URL(string: record.sourceURL) else { return }
        try files.save(record, for: url, in: directory)
    }

    static func load(for url: URL, in directory: URL) -> UpdateDownloadPendingRecord? {
        files.load(for: url, in: directory)
    }

    static func all(in directory: URL) -> [UpdateDownloadPendingRecord] {
        files.all(in: directory)
    }

    static func clear(for url: URL, in directory: URL) {
        files.clear(for: url, in: directory)
    }
}

/// 校验通过后、交给导入流程前，用完成登记找回已落盘的包。
struct UpdateDownloadCompletedRecord: UpdateDownloadRecord {
    var sourceURL: String
    var fileName: String
    var savedAt: Date
}

enum UpdateDownloadCompletedStore {
    private static let files = UpdateDownloadRecordFiles<UpdateDownloadCompletedRecord>(namespace: "seal-update-completed")

    static func save(_ record: UpdateDownloadCompletedRecord, for url: URL, in directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? files.save(record, for: url, in: directory)
    }

    static func load(for url: URL, in directory: URL) -> UpdateDownloadCompletedRecord? {
        files.load(for: url, in: directory)
    }

    static func all(in directory: URL) -> [UpdateDownloadCompletedRecord] {
        files.all(in: directory)
    }

    static func clear(for url: URL, in directory: URL) {
        files.clear(for: url, in: directory)
    }
}
