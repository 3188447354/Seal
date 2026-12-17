import Foundation
import Testing
@testable import Seal

struct SealLogStoreTests {
    @Test
    func changingBuildRotatesBothLogsAndLeavesRecoveryStateAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "Logs/Seal.json")
        let documents = root.appending(path: "Documents")
        let mirror = documents.appending(path: "Seal-log.txt")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = "1.0.0.1 (1)"
        let second = "1.0.0.2 (1)"
        try SealBuildHistory.record(for: log, documentsDirectory: documents, label: first, now: start)
        let original = SealLogStore(fileURL: log, documentsDirectory: documents)
        try await original.append(category: .renewal, message: "上轮失败", operationResult: .failure)
        try await original.append(category: .installation, message: "上轮待核验", operationResult: .notFinal)
        await original.flush()
        let receipts = ["InstallRecoveryJournal.json", "SelfSigningHandoff.json", "RefreshQueue.json"]
        for name in receipts {
            try Data("pending".utf8).write(to: root.appending(path: name))
        }

        // 同版重启、构建信息不完整时，不得误清或重复记录履历。
        let before = try Data(contentsOf: mirror)
        for label in [first, "未知", "(1)", ""] {
            try SealBuildHistory.record(for: log, documentsDirectory: documents, label: label)
        }
        #expect(try Data(contentsOf: mirror) == before)
        let reopened = SealLogStore(fileURL: log, documentsDirectory: documents)
        #expect(try await reopened.entries().count == 2)
        #expect(try SealBuildHistory.read(for: log).map(\.timestamp) == [start])

        let update = start.addingTimeInterval(60)
        try SealBuildHistory.record(for: log, documentsDirectory: documents, label: second, now: update)
        let initial = try String(contentsOf: mirror, encoding: .utf8)
        #expect(initial.contains("构建 " + second))
        #expect(initial.contains(first + " → " + second))
        #expect(!initial.contains("上轮"))
        #expect(try String(contentsOf: log, encoding: .utf8) == "[]")
        for name in receipts {
            #expect(try Data(contentsOf: root.appending(path: name)) == Data("pending".utf8))
        }
        let upgraded = SealLogStore(fileURL: log, documentsDirectory: documents)
        #expect(try await upgraded.entries().isEmpty)
        try await upgraded.append(category: .installation, message: "本次核验成功", operationResult: .success)
        #expect(try await upgraded.entries().map(\.message) == ["本次核验成功"])
        #expect(try await upgraded.exportText().contains("上轮") == false)

        // 回到原来的版本也要开始一轮新日志。
        let rollback = update.addingTimeInterval(60)
        try SealBuildHistory.record(for: log, documentsDirectory: documents, label: first, now: rollback)
        let restored = SealLogStore(fileURL: log, documentsDirectory: documents)
        #expect(try await restored.entries().isEmpty)
        let history = try SealBuildHistory.read(for: log)
        #expect(history.map(\.label) == [first, second, first])
        #expect(history.map(\.timestamp) == [start, update, rollback])
        #expect(try String(contentsOf: mirror, encoding: .utf8).contains(second + " → " + first))
    }

    @Test
    func firstUpgradeRetainsOnlyVerifiedLegacyHeaderAndNoInventedDate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "Logs/Seal.json")
        let mirror = root.appending(path: "Seal-log.txt")
        let previous = SealLogStore(fileURL: log, documentsDirectory: root)
        try await previous.append(category: .pairing, message: "配对旧记录", operationResult: .failure)
        await previous.flush()
        let text = SealLogTextFormatter.exportText(
            try await previous.entries(), capacity: 10_000, buildLabel: "1.0.0.1 (1)"
        )
        try text.write(to: mirror, atomically: true, encoding: .utf8)
        try SealBuildHistory.record(for: log, documentsDirectory: root, label: "1.0.0.2 (1)")
        let history = try SealBuildHistory.read(for: log)
        #expect(history.count == 1)
        #expect(history.first?.previousLabel == "1.0.0.1 (1)")
        let output = try String(contentsOf: mirror, encoding: .utf8)
        #expect(output.contains("1.0.0.1 (1) → 1.0.0.2 (1)"))
        #expect(!output.contains("配对旧记录"))
    }

    @Test
    func sameLegacyBuildAndManualClearRespectHistoryAndMirror() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "Logs/Seal.json")
        let mirror = root.appending(path: "Seal-log.txt")
        let previous = SealLogStore(fileURL: log, documentsDirectory: root)
        try await previous.append(category: .system, message: "同版记录", operationResult: .success)
        await previous.flush()
        let text = SealLogTextFormatter.exportText(try await previous.entries(), buildLabel: "1.0 (1)")
        try text.write(to: mirror, atomically: true, encoding: .utf8)
        try SealBuildHistory.record(for: log, documentsDirectory: root, label: "1.0 (1)")
        let store = SealLogStore(fileURL: log, documentsDirectory: root)
        _ = try await store.materializeExport()
        #expect(try await store.entries().map(\.message) == ["同版记录"])
        try await store.clear()
        let output = try String(contentsOf: mirror, encoding: .utf8)
        #expect(!output.contains("同版记录"))
        #expect(output.contains("1.0 (1)"))
        #expect(try SealBuildHistory.read(for: log).count == 1)
    }

    @Test(arguments: [true, false])
    func unavailableHistoryDefersDiskAccessAndRetainsNewEvents(sameBuild: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appending(path: "Logs/Seal.json")
        let history = SealBuildHistory.url(for: log)
        let mirror = root.appending(path: "Seal-log.txt")
        let original = SealLogStore(fileURL: log, documentsDirectory: root, launchBuildLabel: "1.0 (1)")
        try await original.append(category: .signing, message: "上次启动", operationResult: .success)
        let validHistory = try Data(contentsOf: history)
        let saved = try Data(contentsOf: log)
        let exported = try Data(contentsOf: mirror)
        try Data("unreadable".utf8).write(to: history)
        let label = sameBuild ? "1.0 (1)" : "1.0 (2)"
        let current = SealLogStore(fileURL: log, documentsDirectory: root, launchBuildLabel: label)
        try await current.append(category: .renewal, message: "本次启动", operationResult: .success)
        #expect(try await current.entries().map(\.message) == ["本次启动"])
        #expect(try Data(contentsOf: log) == saved)
        #expect(try Data(contentsOf: mirror) == exported)

        try validHistory.write(to: history)
        await current.flush()
        let reloaded = SealLogStore(fileURL: log, documentsDirectory: root, launchBuildLabel: label)
        let expected = sameBuild ? ["本次启动", "上次启动"] : ["本次启动"]
        #expect(try await reloaded.entries().map(\.message) == expected)
        #expect(try SealBuildHistory.read(for: log).last?.label == label)
        #expect(try String(contentsOf: mirror, encoding: .utf8).contains("上次启动") == sameBuild)
    }

    @Test
    func oldHistoryWithoutPreviousLabelRemainsReadable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appending(path: "Seal.json")
        let history = SealBuildHistory.url(for: log)
        try Data(#"[{"timestamp":1,"label":"1.0 (1)"}]"#.utf8).write(to: history)
        try Data("old".utf8).write(to: log)
        let store = SealLogStore(fileURL: log, documentsDirectory: root, launchBuildLabel: "1.0 (2)")
        #expect(try await store.entries().isEmpty)
        #expect(try await store.exportText().contains("1.0 (1) → 1.0 (2)"))
        #expect(try SealBuildHistory.read(for: log).first?.timestamp == Date(timeIntervalSinceReferenceDate: 1))
    }

    @Test
    func versionTransitionsSurviveRoutineLogRotation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Logs.json")
        let store = SealLogStore(fileURL: url, maximumEntries: 2, fileProtector: MarkerFileProtector(), documentsDirectory: root)
        for label in ["1.1.1.57", "1.1.1.58", "1.1.1.58", "1.1.2"] {
            try SealBuildHistory.record(for: url, label: label)
        }
        for i in 0..<6 { try await store.append(category: .system, message: "step-\(i)") }
        await store.flush()
        let output = try await store.exportText()
        #expect(try SealBuildHistory.read(for: url).count == 3)
        #expect(output.contains("1.1.1.57 → 1.1.1.58"))
        #expect(output.contains("1.1.1.58 → 1.1.2"))
        #expect(!output.contains("step-0"))
    }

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
            fileProtector: MarkerFileProtector(),
            documentsDirectory: directory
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
            fileProtector: MarkerFileProtector(),
            documentsDirectory: directory
        )

        try await store.append(
            category: .installation,
            message: "设备核验通过：Seal",
            operationResult: .success
        )
        try await store.append(category: .account, message: "认证诊断一")
        try await store.append(category: .system, message: "认证诊断二")

        #expect(try await store.entries().map(\.message) == ["认证诊断二", "设备核验通过：Seal"])

        let reopened = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector(), documentsDirectory: directory)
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
            fileProtector: MarkerFileProtector(),
            documentsDirectory: directory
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
        let first = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector(), documentsDirectory: directory)
        try await first.append(category: .system, message: "persisted-before-relaunch")
        await first.flush()

        let relaunched = SealLogStore(fileURL: fileURL, fileProtector: MarkerFileProtector(), documentsDirectory: directory)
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
