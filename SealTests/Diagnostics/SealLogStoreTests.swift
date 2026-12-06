import Foundation
import Testing
@testable import Seal

struct SealLogStoreTests {
    @Test
    func exportDocumentRejectsMissingFile() {
        let missing = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-missing-\(UUID().uuidString)")

        #expect(LogExportDocument(url: missing) == nil)
    }

    @Test
    func keepsOnlyNewestEntries() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SealLogStore(
            fileURL: directory.appending(path: "Logs.json"),
            maximumEntries: 2,
            fileProtector: MarkerFileProtector()
        )

        try await store.append(category: .system, message: "one")
        try await store.append(category: .system, message: "two")
        try await store.append(category: .system, message: "three")
        let entries = try await store.entries()

        #expect(entries.map(\.message) == ["three", "two"])
    }

    @Test
    func retainsOperationResultsAheadOfDiagnosticNoiseAndPersistsThemImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "Logs.json")
        let store = SealLogStore(
            fileURL: fileURL,
            maximumEntries: 2,
            fileProtector: MarkerFileProtector()
        )

        try await store.append(
            category: .installation,
            message: "设备核验通过：Seal",
            operationResult: .success
        )
        try await store.append(category: .account, message: "认证诊断一")
        try await store.append(category: .system, message: "认证诊断二")

        #expect(try await store.entries().map(\.message) == ["认证诊断二", "设备核验通过：Seal"])

        let reopened = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector())
        let entries = try await reopened.entries()
        #expect(entries.map(\.message) == ["设备核验通过：Seal"])
    }

    @Test
    func redactsSensitiveAppleAndPairingValuesBeforePersistence() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "Logs.json")
        let store = SealLogStore(
            fileURL: fileURL,
            fileProtector: MarkerFileProtector()
        )
        let uuid = "12345678-1234-1234-1234-1234567890AB"
        let jwt = "eyJabcdefghijk.abcdefghijklmnop.abcdefghijklmnop"
        try await store.append(
            category: .account,
            message: "Apple ID demo@icloud.com Team ID: ABCDEFGHIJ Serial: 1234567890ABCDEF UDID: 000081100012345678901234 UUID: \(uuid) Authorization: Bearer-secret Cookie: session-secret JWT: \(jwt)"
        )
        await store.flush()

        let storedText = String(decoding: try Data(contentsOf: fileURL), as: UTF8.self)
        #expect(storedText.contains("demo@icloud.com") == false)
        #expect(storedText.contains("1234567890ABCDEF") == false)
        #expect(storedText.contains(uuid) == false)
        #expect(storedText.contains(jwt) == false)
        #expect(storedText.contains("Bearer-secret") == false)
        #expect(storedText.contains("session-secret") == false)
    }

    @Test
    func launchMirrorLoadsExistingLogBeforeWriting() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "Logs.json")
        let first = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector())
        try await first.append(category: .system, message: "persisted-before-relaunch")
        await first.flush()

        let relaunched = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector())
        await relaunched.flush()

        #expect(try await relaunched.entries().map(\.message) == ["persisted-before-relaunch"])
    }

    @Test
    func materializeExportCreatesReadableDocumentOnFirstRequest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let documents = directory.appending(path: "Documents", directoryHint: .isDirectory)
        let store = SealLogStore(
            fileURL: directory.appending(path: "Logs.json"),
            fileProtector: MarkerFileProtector(),
            documentsDirectory: documents
        )

        try await store.append(category: SealLogEntry.Category.renewal, message: "单独续签完成")
        let exportURL = try await store.materializeExport()

        #expect(exportURL == documents.appending(path: "Seal-log.txt"))
        #expect(FileManager.default.fileExists(atPath: exportURL.path))
        #expect(try String(contentsOf: exportURL, encoding: .utf8).contains("单独续签完成"))
    }

    @Test
    func connectionStepsRefreshFilesMirrorAfterRecentWrite() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let documents = directory.appending(path: "Documents", directoryHint: .isDirectory)
        let store = SealLogStore(
            fileURL: directory.appending(path: "Logs.json"),
            fileProtector: MarkerFileProtector(),
            documentsDirectory: documents
        )

        await store.flush()
        let summary = "Wi‑Fi 未连接 · 蜂窝 已连接 · 回环 VPN 已检测到接口 · 隧道地址 utun2（对端 10.7.0.1，本机 10.7.0.2/255.255.255.255，路由 无）"
        await store.appendConnectionStep("检查设备连接", summary: summary)
        await store.flush()
        await store.appendConnectionStep("检查设备连接", summary: summary)
        await store.flush()

        let file = documents.appending(path: "Seal-log.txt")
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(contents.components(separatedBy: summary).count == 3)
        #expect(try await LogViewerPolicy.visibleEntries(store.entries()).isEmpty)
    }

    /// 即使当前没有轮次日志，导出也必须先物化一个可分享文件；日志页不能把“镜像尚未存在”
    /// 当成导出失败或用文件存在性决定页面是否为空。
    @Test
    func materializeExportCreatesDocumentForAnEmptyLogStore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SealTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let documents = directory.appending(path: "Documents", directoryHint: .isDirectory)
        let store = SealLogStore(
            fileURL: directory.appending(path: "Logs.json"),
            fileProtector: MarkerFileProtector(),
            documentsDirectory: documents
        )

        let exportURL = try await store.materializeExport()

        #expect(FileManager.default.fileExists(atPath: exportURL.path))
        #expect((try String(contentsOf: exportURL, encoding: .utf8)).isEmpty == false)
    }

}
