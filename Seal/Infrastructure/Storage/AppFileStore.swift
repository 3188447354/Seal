import CryptoKit
import Darwin
import Foundation
import ZIPFoundation

struct SettingsStorageUsage: Equatable, Sendable {
    var originalIPAs: Int64
    var signedIPAs: Int64
    var iconFiles: Int64
    var records: Int64
    var temporary: Int64
    var orphaned: Int64
    var sourceDownloads: Int64
    var otherFiles: Int64

    static let empty = SettingsStorageUsage(
        originalIPAs: 0,
        signedIPAs: 0,
        iconFiles: 0,
        records: 0,
        temporary: 0,
        orphaned: 0,
        sourceDownloads: 0,
        otherFiles: 0
    )

    var total: Int64 {
        originalIPAs + signedIPAs + iconFiles + records + temporary + orphaned + sourceDownloads + otherFiles
    }

}

struct StoredOriginalIPA: Sendable {
    let appID: UUID
    let relativePath: String
    let url: URL
}

/// 孤儿目录清理的结果。删除是不可逆动作，必须可审计：
/// 删了什么、跳过了什么、为什么跳过。
struct OrphanSweepReport: Equatable, Sendable {
    /// 被删除的应用目录（`Apps/<uuid>` 形式，DB 已无引用）。
    var removedAppDirectories = 0
    /// 被删除的事务残留目录（`.<uuid>.pending-*` / `.<uuid>.backup-*`，对应 journal 已不存在）。
    var removedTransactionDirectories = 0
    /// 因导入事务仍在进行而跳过的目录 —— 跳对了就是避免了一次数据丢失。
    var skippedInFlightTransactions = 0
    /// 因处于新建保护期内而跳过的目录。
    var skippedRecent = 0

    static let empty = OrphanSweepReport()

    var removedTotal: Int { removedAppDirectories + removedTransactionDirectories }

    var isEmpty: Bool {
        removedAppDirectories == 0
            && removedTransactionDirectories == 0
            && skippedInFlightTransactions == 0
            && skippedRecent == 0
    }
}

actor AppFileStore: ImportFileStore {
    private let documentsDirectory: URL
    private let applicationSupportDirectory: URL
    private let temporaryDirectory: URL
    private let fileProtector: any FileProtecting

    init(
        documentsDirectory: URL,
        cacheDirectory: URL,
        applicationSupportDirectory: URL? = nil,
        fileProtector: any FileProtecting = CompleteFileProtector()
    ) {
        self.documentsDirectory = documentsDirectory.standardizedFileURL
        self.applicationSupportDirectory = applicationSupportDirectory?.standardizedFileURL ?? documentsDirectory.standardizedFileURL
        self.fileProtector = fileProtector
        temporaryDirectory = cacheDirectory
            .appending(path: "Seal/Temp", directoryHint: .isDirectory)
            .standardizedFileURL
        // 不在初始化时清空缓存。空闲维护仅回收上次运行遗留的工作目录，
        // 当前会话文件、持久图标和源缓存保持可用。
        try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    static func live() throws -> AppFileStore {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first,
        let cache = fileManager.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first,
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw ImportFailure(
                title: "无法保存 IPA",
                reason: "无法访问本机应用目录（Documents / Caches / Application Support）。",
                recovery: "重新打开 Seal",
                code: "SEAL-IPA-201",
                condition: .localStorageWriteFailed,
                action: .restartSeal,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
        return AppFileStore(
            documentsDirectory: documents,
            cacheDirectory: cache,
            applicationSupportDirectory: applicationSupport.appending(
                path: AppConfiguration.Paths.applicationSupportSubdirectory,
                directoryHint: .isDirectory
            )
        )
    }

    func stage(sourceURL: URL) throws -> StagedIPA {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let id = UUID()
        let directory = temporaryDirectory
            .appending(path: id.uuidString, directoryHint: .isDirectory)
        let stagedURL = directory.appending(path: "Input.ipa")
        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            try copyImportSource(sourceURL, to: stagedURL)
            // 检测并解包嵌套 IPA（外层只有一个 .ipa 文件的情况）
            // 部分第三方平台下载的 IPA 是这种结构，不解包会导致签名时找不到 Payload
            try extractNestedIPAIfNeeded(at: stagedURL, fileManager: fileManager)
            try protect(stagedURL)
            return StagedIPA(id: id, url: stagedURL)
        } catch is CancellationError {
            do {
                try Self.removeIfExists(directory, fileManager: fileManager)
            } catch {
                throw Self.temporaryCleanupFailure(
                    reason: "导入已取消，但暂存目录无法删除。"
                )
            }
            throw CancellationError()
        } catch let failure as ImportFailure {
            do {
                try Self.removeIfExists(directory, fileManager: fileManager)
            } catch {
                throw Self.temporaryCleanupFailure(
                    reason: "导入失败，且暂存目录无法删除。"
                )
            }
            throw failure
        } catch {
            do {
                try Self.removeIfExists(directory, fileManager: fileManager)
            } catch {
                throw Self.temporaryCleanupFailure(
                    reason: "文件复制失败，且暂存目录无法删除。"
                )
            }
            throw ImportFailure(
                title: "无法导入 IPA",
                reason: "文件 \(sourceURL.lastPathComponent) 复制失败。",
                recovery: "重新选择 IPA",
                code: "SEAL-IPA-202",
                condition: .unexpected,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
    }

    private func copyImportSource(_ sourceURL: URL, to stagedURL: URL) throws {
        let fileExtension = sourceURL.pathExtension.lowercased()

        if fileExtension == "ipa" {
            if SealPickedFileCopy.owns(sourceURL),
               (try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
                   .map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true {
                _ = try positiveFileSize(at: sourceURL)
                try Task.checkCancellation()
                // The Files picker already produced this private local copy.
                // Link it into the transaction before the picker staging directory is discarded.
                if (try? FileManager.default.linkItem(at: sourceURL, to: stagedURL)) != nil { return }
            }
            try withCoordinatedRead(of: sourceURL) { coordinatedURL in
                let sourceSizeBefore = try positiveFileSize(at: coordinatedURL)
                // A clone is an independent copy without recopying the IPA bytes.
                if clonefile(coordinatedURL.path, stagedURL.path, 0) != 0 {
                    try FileManager.default.copyItem(at: coordinatedURL, to: stagedURL)
                }
                try Task.checkCancellation()
                let sourceSizeAfter = try positiveFileSize(at: coordinatedURL)
                let stagedSize = try positiveFileSize(at: stagedURL)
                guard sourceSizeBefore == sourceSizeAfter,
                      sourceSizeAfter == stagedSize else {
                    throw incompleteImportSourceFailure(sourceURL)
                }
            }
            return
        }

        if fileExtension == "zip" {
            try withCoordinatedRead(of: sourceURL) { coordinatedURL in
                let sourceSizeBefore = try positiveFileSize(at: coordinatedURL)
                try copyOrExtractZIPImportSource(coordinatedURL, to: stagedURL)
                guard sourceSizeBefore == (try positiveFileSize(at: coordinatedURL)) else {
                    throw incompleteImportSourceFailure(sourceURL)
                }
            }
            return
        }

        try withCoordinatedRead(of: sourceURL) { coordinatedURL in
            guard isReadableZIPArchive(coordinatedURL) else {
                throw ImportFailure(
                    title: "无法导入 IPA",
                    reason: "请选择 .ipa 文件，或包含单个 .ipa 的构建产物 zip。当前文件：\(sourceURL.lastPathComponent)",
                    recovery: "重新选择文件",
                    code: "SEAL-IPA-207",
                    condition: .unexpected,
                    action: .reimportIPA,
                    retryDisposition: .manual,
                    operation: .importIPA,
                    origin: .fileStore
                )
            }
            let sourceSizeBefore = try positiveFileSize(at: coordinatedURL)
            try copyOrExtractZIPImportSource(coordinatedURL, to: stagedURL)
            guard sourceSizeBefore == (try positiveFileSize(at: coordinatedURL)) else {
                throw incompleteImportSourceFailure(sourceURL)
            }
        }
    }

    /// 文件 App 的 URL 可能来自 iCloud Drive 或其他文件提供方。协调读取会等待提供方交付
    /// 稳定文件，再复制到 Seal 私有暂存区，避免把下载中的临时内容保存成原始 IPA。
    private func withCoordinatedRead<T>(of sourceURL: URL, operation: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var operationResult: Result<T, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: sourceURL,
            options: [],
            error: &coordinationError
        ) { coordinatedURL in
            operationResult = Result { try operation(coordinatedURL) }
        }

        if let coordinationError {
            throw incompleteImportSourceFailure(sourceURL, underlying: coordinationError)
        }
        guard let operationResult else {
            throw incompleteImportSourceFailure(sourceURL)
        }
        return try operationResult.get()
    }

    private func positiveFileSize(at url: URL) throws -> UInt64 {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else {
                throw incompleteImportSourceFailure(url)
            }
            return UInt64(size)
        } catch let failure as ImportFailure {
            throw failure
        } catch {
            throw incompleteImportSourceFailure(url, underlying: error)
        }
    }

    private func incompleteImportSourceFailure(_ sourceURL: URL, underlying: Error? = nil) -> ImportFailure {
        let detail = underlying.map { "（\($0.localizedDescription)）" } ?? ""
        return ImportFailure(
            title: "IPA 文件未完整读取",
            reason: "Seal 无法确认 \(sourceURL.lastPathComponent) 已完整读取。\(detail)",
            recovery: "先在“文件”App 中确认文件已下载完成，再重新导入。",
            code: "SEAL-IPA-214",
            condition: .unexpected,
            action: .reimportIPA,
            retryDisposition: .manual,
            operation: .importIPA,
            origin: .fileStore
        )
    }

    private func copyOrExtractZIPImportSource(_ sourceURL: URL, to stagedURL: URL) throws {
        let archive = try openArchive(sourceURL)

        if archiveContainsPayloadApp(archive) {
            let sourceSize = try positiveFileSize(at: sourceURL)
            if clonefile(sourceURL.path, stagedURL.path, 0) != 0 {
                try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
            }
            guard sourceSize == (try positiveFileSize(at: stagedURL)) else {
                throw incompleteImportSourceFailure(sourceURL)
            }
            return
        }

        try extractSingleIPA(from: archive, to: stagedURL)
    }

    /// 检测并解包嵌套 IPA（外层 zip 只有一个 .ipa 文件，没有 Payload 目录）
    /// 部分第三方平台下载的 IPA 是这种结构，不解包会导致签名时找不到 Payload
    private func extractNestedIPAIfNeeded(at ipaURL: URL, fileManager: FileManager) throws {
        let archive: Archive
        do {
            archive = try Archive(url: ipaURL, accessMode: .read)
        } catch {
            return
        }
        // 逐项扫描，避免大型 IPA 的中央目录被额外复制到内存数组。
        var hasPayload = false
        var nestedIPAEntry: Entry?
        var nestedIPAEntryCount = 0
        for entry in archive {
            if IPAArchivePathPolicy.containsPayload(entry.path) {
                hasPayload = true
                break
            }
            if entry.type == .file && entry.path.lowercased().hasSuffix(".ipa") && !IPAArchivePathPolicy.isPackagingMetadata(entry.path) {
                nestedIPAEntryCount += 1
                if nestedIPAEntryCount == 1 {
                    nestedIPAEntry = entry
                } else {
                    nestedIPAEntry = nil
                }
            }
        }
        guard hasPayload == false,
              nestedIPAEntryCount == 1,
              let nestedIPAEntry else { return }

        // 解压嵌套 IPA 到临时文件
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("SealNestedExtract-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let nestedIPATempURL = tempDir.appendingPathComponent("nested.ipa")
        // 流式落盘，不再整份累积进内存：本文件 `extractSingleIPA` 用的就是同一条
        // `extract(_:to:)` 接口。原先 `Data` + `reserveCapacity(uncompressedSize)` 会把
        // 嵌套 IPA **全部**读进内存，而 uncompressedSize 是外层包里攻击者自填的声明值
        // ⇒ 500MB+ 的包选完文件即被 jetsam 杀掉（表现为"点了没反应"）。
        _ = try archive.extract(nestedIPAEntry, to: nestedIPATempURL)

        // 用解包后的 IPA 替换原文件
        try fileManager.removeItem(at: ipaURL)
        try fileManager.moveItem(at: nestedIPATempURL, to: ipaURL)
    }

    private func isReadableZIPArchive(_ sourceURL: URL) -> Bool {
        do {
            _ = try Archive(url: sourceURL, accessMode: .read, pathEncoding: nil)
            return true
        } catch {
            return false
        }
    }

    private func openArchive(_ sourceURL: URL) throws -> Archive {
        do {
            return try Archive(url: sourceURL, accessMode: .read)
        } catch {
            throw ImportFailure(
                title: "无法导入构建产物",
                reason: "本机文件 \(sourceURL.lastPathComponent) 无法读取。",
                recovery: "重新选择",
                code: "SEAL-IPA-208",
                condition: .unexpected,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
    }

    private func archiveContainsPayloadApp(_ archive: Archive) -> Bool {
        archive.contains { entry in
            let path = entry.path
            return IPAArchivePathPolicy.containsPayload(path) && path.lowercased().contains(".app/")
        }
    }

    private func extractSingleIPA(from archive: Archive, to stagedURL: URL) throws {
        let ipaEntries = archive.filter { entry in
            entry.type == .file && entry.path.lowercased().hasSuffix(".ipa") && !IPAArchivePathPolicy.isPackagingMetadata(entry.path)
        }

        guard ipaEntries.count == 1, let ipaEntry = ipaEntries.first else {
            throw ImportFailure(
                title: "无法导入构建产物",
                reason: ipaEntries.isEmpty ? "压缩包中没有找到 IPA。" : "压缩包中包含多个 IPA，无法判断要导入哪一个。",
                recovery: "先在文件 App 中解压，再选择具体 IPA",
                code: "SEAL-IPA-209",
                condition: .unexpected,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }

        do {
            _ = try archive.extract(ipaEntry, to: stagedURL)
        } catch {
            throw ImportFailure(
                title: "无法导入构建产物",
                reason: "无法从压缩包中取出 IPA。",
                recovery: "先解压后再导入 IPA",
                code: "SEAL-IPA-210",
                condition: .unexpected,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
    }

    func prepareImportCommit(
        staged: StagedIPA,
        appID: UUID,
        iconData: Data?,
        preferredIconData: Data? = nil
    ) throws -> PreparedAppFileTransaction {
        try Task.checkCancellation()
        guard isDescendant(staged.url, of: temporaryDirectory) else {
            throw invalidStagedFileFailure()
        }

        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: appsRoot, withIntermediateDirectories: true)

        let transactionID = UUID()
        let appDirectoryName = appID.uuidString
        let pendingDirectoryName = ".\(appDirectoryName).pending-\(transactionID.uuidString)"
        let backupDirectoryName = ".\(appDirectoryName).backup-\(transactionID.uuidString)"
        let finalDirectory = appsRoot.appending(path: appDirectoryName, directoryHint: .isDirectory)
        let pendingDirectory = appsRoot.appending(path: pendingDirectoryName, directoryHint: .isDirectory)

        let files = StoredAppFiles(
            ipaRelativePath: "Apps/\(appDirectoryName)/Original.ipa",
            iconRelativePath: iconData == nil ? nil : "Apps/\(appDirectoryName)/Icon.png",
            preferredIconRelativePath: preferredIconData == nil ? nil : "Apps/\(appDirectoryName)/PreferredIcon.png"
        )
        let transaction = PreparedAppFileTransaction(
            id: transactionID,
            appID: appID,
            pendingDirectoryName: pendingDirectoryName,
            backupDirectoryName: backupDirectoryName,
            hadExistingFinalDirectory: fileManager.fileExists(atPath: finalDirectory.path),
            files: StoredAppFilesCodable(files),
            phase: .prepared
        )

        do {
            try fileManager.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
            let pendingIPA = pendingDirectory.appending(path: "Original.ipa")
            // Caches 与 Documents 在同一应用容器卷时，硬链接复用暂存 IPA，
            // 避免大型游戏包在导入提交阶段再占用一整份空间。不支持硬链接时
            // 回退到复制，保持原有导入事务和回滚流程。
            do {
                try fileManager.linkItem(at: staged.url, to: pendingIPA)
            } catch {
                try fileManager.copyItem(at: staged.url, to: pendingIPA)
            }
            try protect(pendingIPA)
            guard (try? pendingIPA.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 > 0 }) == true else {
                throw invalidStagedFileFailure()
            }

            if let iconData {
                let iconURL = pendingDirectory.appending(path: "Icon.png")
                try iconData.write(to: iconURL, options: .atomic)
                try protect(iconURL)
            }
            if let preferredIconData {
                let preferredIconURL = pendingDirectory.appending(path: "PreferredIcon.png")
                try preferredIconData.write(to: preferredIconURL, options: .atomic)
                try protect(preferredIconURL)
            }
            try protect(pendingDirectory)
            try writeImportTransactionJournal(transaction)
            return transaction
        } catch is CancellationError {
            do {
                try Self.removeIfExists(pendingDirectory, fileManager: fileManager)
                try removeImportTransactionJournal(id: transaction.id)
            } catch {
                throw Self.importRecoveryFailure(
                    reason: "导入准备已取消，但临时事务文件无法完整清理。"
                )
            }
            throw CancellationError()
        } catch {
            do {
                try Self.removeIfExists(pendingDirectory, fileManager: fileManager)
                try removeImportTransactionJournal(id: transaction.id)
            } catch {
                throw Self.importRecoveryFailure(
                    reason: "导入准备失败，且临时事务文件无法完整清理。"
                )
            }
            throw ImportFailure(
                title: "无法保存 IPA",
                reason: "本地存储准备失败。",
                recovery: "检查存储空间后重试",
                code: "SEAL-IPA-203",
                condition: .localStorageWriteFailed,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
    }

    func markDatabaseCommitPending(
        _ transaction: PreparedAppFileTransaction
    ) throws -> PreparedAppFileTransaction {
        var updated = transaction
        updated.phase = .databaseCommitPending
        try writeImportTransactionJournal(updated)
        return updated
    }

    func finalizeImportCommit(
        _ transaction: PreparedAppFileTransaction
    ) throws -> PreparedAppFileTransaction {
        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let finalDirectory = appsRoot.appending(path: transaction.appID.uuidString, directoryHint: .isDirectory)
        let pendingDirectory = appsRoot.appending(path: transaction.pendingDirectoryName, directoryHint: .isDirectory)
        let backupDirectory = appsRoot.appending(path: transaction.backupDirectoryName, directoryHint: .isDirectory)

        // Idempotent finalize: useful when recovering after the app was terminated.
        if fileManager.fileExists(atPath: pendingDirectory.path) == false,
           fileManager.fileExists(atPath: finalDirectory.path) {
            var updated = transaction
            updated.phase = .finalized
            try writeImportTransactionJournal(updated)
            return updated
        }

        guard fileManager.fileExists(atPath: pendingDirectory.path) else {
            throw ImportFailure(
                title: "无法保存 IPA",
                reason: "待提交的暂存目录缺失（\(pendingDirectory.lastPathComponent)）。",
                recovery: "重新导入 IPA",
                code: "SEAL-IPA-211a",
                condition: .unexpected,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }

        do {
            if fileManager.fileExists(atPath: finalDirectory.path),
               fileManager.fileExists(atPath: backupDirectory.path) == false {
                try fileManager.moveItem(at: finalDirectory, to: backupDirectory)
            }
            do {
                try fileManager.moveItem(at: pendingDirectory, to: finalDirectory)
            } catch {
                if fileManager.fileExists(atPath: backupDirectory.path) {
                    guard fileManager.fileExists(atPath: finalDirectory.path) == false else {
                        throw Self.importRecoveryFailure(
                            reason: "新旧应用目录同时存在，无法安全恢复旧文件。"
                        )
                    }
                    do {
                        try fileManager.moveItem(at: backupDirectory, to: finalDirectory)
                    } catch {
                        throw Self.importRecoveryFailure(
                            reason: "文件提交失败，并且旧应用目录恢复失败。"
                        )
                    }
                }
                throw error
            }
            var updated = transaction
            updated.phase = .finalized
            try writeImportTransactionJournal(updated)
            return updated
        } catch let failure as ImportFailure {
            throw failure
        } catch {
            throw ImportFailure(
                title: "无法保存 IPA",
                reason: "文件提交失败。",
                recovery: "检查存储空间后重试",
                code: "SEAL-IPA-212",
                condition: .localStorageWriteFailed,
                action: .reimportIPA,
                retryDisposition: .manual,
                operation: .importIPA,
                origin: .fileStore
            )
        }
    }

    func completeImportCommit(_ transaction: PreparedAppFileTransaction) throws {
        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let backupDirectory = appsRoot.appending(path: transaction.backupDirectoryName, directoryHint: .isDirectory)
        let pendingDirectory = appsRoot.appending(path: transaction.pendingDirectoryName, directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: backupDirectory.path) {
            try fileManager.removeItem(at: backupDirectory)
        }
        if fileManager.fileExists(atPath: pendingDirectory.path) {
            try fileManager.removeItem(at: pendingDirectory)
        }
        try removeImportTransactionJournal(id: transaction.id)
    }

    func abortImportCommit(_ transaction: PreparedAppFileTransaction) throws {
        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let finalDirectory = appsRoot.appending(path: transaction.appID.uuidString, directoryHint: .isDirectory)
        let backupDirectory = appsRoot.appending(path: transaction.backupDirectoryName, directoryHint: .isDirectory)
        let pendingDirectory = appsRoot.appending(path: transaction.pendingDirectoryName, directoryHint: .isDirectory)

        if transaction.phase == .finalized {
            if fileManager.fileExists(atPath: backupDirectory.path) {
                if fileManager.fileExists(atPath: finalDirectory.path) {
                    try fileManager.removeItem(at: finalDirectory)
                }
                try fileManager.moveItem(at: backupDirectory, to: finalDirectory)
            } else if transaction.hadExistingFinalDirectory == false,
                      fileManager.fileExists(atPath: finalDirectory.path) {
                try fileManager.removeItem(at: finalDirectory)
            }
        }
        if fileManager.fileExists(atPath: pendingDirectory.path) {
            try fileManager.removeItem(at: pendingDirectory)
        }
        try removeImportTransactionJournal(id: transaction.id)
    }

    func pendingImportTransactions() throws -> [PreparedAppFileTransaction] {
        let directory = importTransactionsDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let journalURLs = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension == "json" }
        let transactions = try journalURLs.map { url in
            do {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode(PreparedAppFileTransaction.self, from: data)
            } catch {
                throw Self.importRecoveryFailure(
                    reason: "本地导入事务记录无法读取，已保留原文件以便诊断。"
                )
            }
        }
        return transactions.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Compatibility helper used by existing tests/callers that do not have a
    /// database transaction. New imports use prepare -> DB -> finalize -> complete.
    func commit(
        staged: StagedIPA,
        appID: UUID,
        iconData: Data?
    ) throws -> StoredAppFiles {
        var transaction = try prepareImportCommit(staged: staged, appID: appID, iconData: iconData)
        do {
            transaction = try finalizeImportCommit(transaction)
            try completeImportCommit(transaction)
            return transaction.storedFiles
        } catch {
            let originalError = error
            do {
                try abortImportCommit(transaction)
            } catch {
                throw Self.importRecoveryFailure(
                    reason: "文件提交失败，并且回滚未能完成。"
                )
            }
            throw originalError
        }
    }

    func cancel(_ staged: StagedIPA) throws {
        guard isDescendant(staged.url, of: temporaryDirectory) else {
            throw invalidStagedFileFailure()
        }
        let directory = staged.url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func rollback(_ files: StoredAppFiles) throws {
        let ipaURL = documentsDirectory.appending(path: files.ipaRelativePath)
        guard isDescendant(ipaURL, of: documentsDirectory.appending(path: "Apps")) else {
            throw invalidStagedFileFailure()
        }
        let directory = ipaURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// 读一个文件。
    ///
    /// ⚠️ **返回值是 mmap 出来的 `Data` —— 调用方绝不许原地改写它** ✗✗
    /// （`replaceSubrange` / `withUnsafeMutableBytes` 直写都不行 ✓）。
    ///
    /// 原因（2026-09-19 真机 SIGBUS 事故 ✓）：mmap 的页是**只读**的，
    /// Swift 的 COW 对「唯一引用」的 mmap Data **不复制** ⇒ 直接写映射页 ⇒ SIGBUS ✗。
    /// 当前所有调用点都是**纯读**（图标 / IPA 数据 / 已签包）✓，所以暂时安全；
    /// **新增调用方若要改写，请改用普通读取**（`Data(contentsOf:)` 不带 options）✓。
    func read(relativePath: String) throws -> Data {
        let url = try fileURL(relativePath: relativePath)
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    func iconData(for app: AppRecord) -> Data? {
        for path in AppIconDataResolver.iconRelativePaths(for: app) {
            if let data = try? read(relativePath: path) {
                return data
            }
        }
        return nil
    }

    func fileURL(relativePath: String) throws -> URL {
        let url = documentsDirectory.appending(path: relativePath).standardizedFileURL
        guard isDescendant(url, of: documentsDirectory) else {
            throw invalidStagedFileFailure()
        }
        return url
    }

    private func pluginDraftURL(for ipa: URL) throws -> URL {
        let attributes = try FileManager.default.attributesOfItem(atPath: ipa.path)
        guard let file = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let date = attributes[.modificationDate] as? Date else {
            throw IPAPluginEdit.failure("无法确认待安装包身份。")
        }
        let identity = "\(file.uint64Value)-\(size.uint64Value)-\(date.timeIntervalSince1970.bitPattern)"
        return ipa.deletingLastPathComponent().appendingPathComponent(".plugin-draft-\(identity).ipa")
    }

    private func removeStalePluginDrafts(beside ipa: URL) {
        let fm = FileManager.default
        let directory = ipa.deletingLastPathComponent()
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        let sources = entries.filter {
            !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension.lowercased() == "ipa"
        }
        var retained = Set<String>()
        for source in sources {
            guard (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let draft = try? pluginDraftURL(for: source) else { return }
            retained.insert(draft.lastPathComponent)
            retained.insert(draft.deletingPathExtension().appendingPathExtension("workspace").lastPathComponent)
            retained.insert(draft.deletingPathExtension().appendingPathExtension("changes").lastPathComponent)
        }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.range(of: #"^\.plugin-draft-[0-9]+-[0-9]+-[0-9]+\.(ipa|workspace|changes)$"#,
                             options: .regularExpression) != nil, !retained.contains(name) else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    func pluginEditingSource(relativePath: String) throws -> (url: URL, hasDraft: Bool, isWorkspace: Bool) {
        let ipa = try fileURL(relativePath: relativePath)
        let draft = try pluginDraftURL(for: ipa)
        removeStalePluginDrafts(beside: ipa)
        let workspace = draft.deletingPathExtension().appendingPathExtension("workspace")
        let fm = FileManager.default
        if fm.fileExists(atPath: workspace.path) { return (workspace, true, true) }
        if fm.fileExists(atPath: draft.path) { return (draft, true, false) }
        return (ipa, false, false)
    }

    func savePluginPlan(
        relativePath: String, plan: IPAPluginPlan, additions: [UUID: URL]
    ) throws {
        let ipa = try fileURL(relativePath: relativePath)
        let directory = try IPAPluginPlan.directory(for: ipa)
        let manifest = directory.appendingPathComponent("plan.json")
        let previous = try IPAPluginPlan.read(for: ipa)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try protect(directory)
        var created: [URL] = []
        do {
            for addition in plan.additions {
                let container = directory.appendingPathComponent(addition.id.uuidString, isDirectory: true)
                let destination = container.appendingPathComponent(addition.name)
                guard ArchivePathValidator.isSafe(addition.name), !addition.name.contains("/") else {
                    throw IPAPluginEdit.failure("插件文件名无效。")
                }
                if fm.fileExists(atPath: destination.path) { continue }
                guard let source = additions[addition.id], source.lastPathComponent == addition.name else {
                    throw IPAPluginEdit.failure("找不到「\(addition.name)」的文件，请重新选择。")
                }
                try fm.createDirectory(at: container, withIntermediateDirectories: false)
                created.append(container)
                try fm.copyItem(at: source, to: destination)
                try protect(destination)
            }
            guard try IPAPluginPlan.directory(for: ipa) == directory else {
                throw IPAPluginEdit.failure("待安装包已变化，请重新打开插件管理。")
            }
            try JSONEncoder().encode(plan).write(to: manifest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            for url in created { try? fm.removeItem(at: url) }
            throw error
        }
        let retained = Set(plan.additions.map(\.id))
        for item in previous.additions where !retained.contains(item.id) {
            try? fm.removeItem(at: directory.appendingPathComponent(item.id.uuidString))
        }
    }

    func savePluginDraft(relativePath: String) async throws {
        let ipa = try fileURL(relativePath: relativePath)
        let legacyDraft = try pluginDraftURL(for: ipa)
        let source = try pluginEditingSource(relativePath: relativePath)
        let fm = FileManager.default
        guard source.hasDraft else { throw IPAPluginEdit.failure("找不到当前待安装包的插件草稿。") }
        let output = ipa.deletingLastPathComponent().appendingPathComponent(".plugin-save-" + UUID().uuidString + ".ipa")
        defer { try? fm.removeItem(at: output) }
        if source.isWorkspace {
            let worker = Task.detached(priority: .userInitiated) {
                let expected = try IPAPluginEdit.workspacePlugins(in: source.url)
                try FileManager.default.zipItem(at: source.url, to: output, shouldKeepParent: false, compressionMethod: .deflate)
                guard try IPAPluginEdit.list(in: output) == expected else {
                    throw IPAPluginEdit.failure("保存后的 IPA 插件清单与草稿不一致。")
                }
            }
            try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            try protect(output)
        }
        guard try pluginDraftURL(for: ipa) == legacyDraft else {
            throw IPAPluginEdit.failure("待安装包在保存时已变化。")
        }
        let original = ipa.deletingLastPathComponent().appendingPathComponent(".plugin-base-" + ipa.lastPathComponent)
        if !fm.fileExists(atPath: original.path) {
            try fm.linkItem(at: ipa, to: original)
        }
        guard Darwin.rename((source.isWorkspace ? output : source.url).path, ipa.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if source.isWorkspace { try? fm.removeItem(at: source.url) }
    }

    func editPlugins(relativePath: String, edit: IPAPluginEdit) async throws -> [String] {
        let ipa = try fileURL(relativePath: relativePath)
        let legacyDraft = try pluginDraftURL(for: ipa)
        let workspace = legacyDraft.deletingPathExtension().appendingPathExtension("workspace")
        let source = try pluginEditingSource(relativePath: relativePath)
        let temporary = ipa.deletingLastPathComponent()
            .appendingPathComponent(".plugin-edit-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temporary) }
        let worker = Task.detached(priority: .userInitiated) {
            if source.isWorkspace {
                try FileManager.default.copyItem(at: source.url, to: temporary)
            } else {
                try SigningWorkspace().unpackPluginWorkspace(from: source.url, to: temporary)
            }
            try Task.checkCancellation()
            let app = try IPAPluginEdit.workspaceApp(in: temporary)
            try edit.apply(to: app)
            let paths = try IPAPluginEdit.workspacePlugins(in: temporary)
            switch edit {
            case .remove(let path):
                guard !paths.contains(path) else { throw IPAPluginEdit.failure("仍检测到已移除的插件。") }
            case .add, .addDeb, .replace:
                let expected: String?
                if case .replace(_, let replacement) = edit { expected = replacement.proposedName }
                else { expected = edit.proposedName }
                guard let expected, paths.contains(where: { IPAPluginEdit.displayName($0) == expected }) else {
                    throw IPAPluginEdit.failure("找不到新增插件或其加载引用，已保留原草稿。")
                }
            }
            return paths
        }
        let paths = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard try pluginDraftURL(for: ipa) == legacyDraft else {
            throw IPAPluginEdit.failure("待安装包已变化，请重新打开插件管理后再试。")
        }
        // Both directory trees live on the same volume. Keep the previous draft until the swap succeeds.
        let result = source.isWorkspace
            ? Darwin.renamex_np(temporary.path, workspace.path, UInt32(RENAME_SWAP))
            : Darwin.rename(temporary.path, workspace.path)
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        if source.hasDraft && !source.isWorkspace { try? fm.removeItem(at: source.url) }
        return paths
    }

    func exists(relativePath: String) throws -> Bool {
        let url = try fileURL(relativePath: relativePath)
        return FileManager.default.fileExists(atPath: url.path)
    }

    func storedOriginalIPAs() throws -> [StoredOriginalIPA] {
        let appsRoot = documentsDirectory.appending(
            path: "Apps",
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(atPath: appsRoot.path) else { return [] }

        return try FileManager.default.contentsOfDirectory(
            at: appsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).compactMap { directory in
            guard let appID = UUID(uuidString: directory.lastPathComponent) else { return nil }
            let ipaURL = directory.appending(path: "Original.ipa")
            guard FileManager.default.fileExists(atPath: ipaURL.path) else { return nil }
            return StoredOriginalIPA(
                appID: appID,
                relativePath: "Apps/\(appID.uuidString)/Original.ipa",
                url: ipaURL
            )
        }
    }

    func storedSignedIPA(appID: UUID) throws -> (relativePath: String, url: URL)? {
        let relativePath = "Apps/\(appID.uuidString)/Signed.ipa"
        let url = try fileURL(relativePath: relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (relativePath, url)
    }

    func signingWorkspace(appID: UUID) throws -> URL {
        let url = temporaryDirectory
            .deletingLastPathComponent()
            .appending(path: "Signing/\(appID.uuidString)", directoryHint: .isDirectory)
            .standardizedFileURL
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func storeSignedIPA(sourceURL: URL, appID: UUID) throws -> String {
        let relativePath = "Apps/\(appID.uuidString)/Signed.ipa"
        let destination = documentsDirectory.appending(path: relativePath).standardizedFileURL
        let directory = destination.deletingLastPathComponent()
        guard isDescendant(destination, of: documentsDirectory) else {
            throw invalidStagedFileFailure()
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let pending = directory.appending(path: ".Signed.pending-\(UUID().uuidString).ipa")
        let backup = directory.appending(path: ".Signed.backup-\(UUID().uuidString).ipa")
        do {
            // 性能：同卷 move 是秒级 rename（2026-10-04）。源在 workspace(tmp)，
            // 存完即弃，move 安全；跨卷失败时回退 copy。
            do {
                try fileManager.moveItem(at: sourceURL, to: pending)
            } catch {
                try fileManager.copyItem(at: sourceURL, to: pending)
            }
            try protect(pending)
            guard (try? pending.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 > 0 }) == true else {
                throw invalidStagedFileFailure()
            }
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.moveItem(at: destination, to: backup)
            }
            do {
                try fileManager.moveItem(at: pending, to: destination)
            } catch {
                let moveError = error
                if fileManager.fileExists(atPath: backup.path) {
                    do {
                        try fileManager.moveItem(at: backup, to: destination)
                    } catch {
                        throw Self.signedArtifactRecoveryFailure(
                            reason: "Signed.ipa 写入失败，旧签名包也未能恢复；备份仍保留在应用目录中。"
                        )
                    }
                }
                throw moveError
            }
            if fileManager.fileExists(atPath: backup.path) {
                do {
                    try fileManager.removeItem(at: backup)
                } catch {
                    // The committed Signed.ipa is already valid. Keep the hidden
                    // backup rather than turning a successful signing into a false failure.
                }
            }
            return relativePath
        } catch {
            let originalError = error
            if fileManager.fileExists(atPath: pending.path) {
                do {
                    try fileManager.removeItem(at: pending)
                } catch {
                    // Preserve the primary failure; stale hidden pending files are
                    // safe to clean during storage maintenance.
                }
            }
            if fileManager.fileExists(atPath: destination.path) == false,
               fileManager.fileExists(atPath: backup.path) {
                do {
                    try fileManager.moveItem(at: backup, to: destination)
                } catch {
                    throw Self.signedArtifactRecoveryFailure(
                        reason: "签名包写入失败后无法恢复旧 Signed.ipa；备份仍保留在应用目录中。"
                    )
                }
            }
            throw originalError
        }
    }

    /// Completes a Signed.ipa replacement interrupted between moving the old package
    /// aside and committing the new one. Called during startup record recovery.
    func recoverSignedIPAReplacementArtifacts() throws {
        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: appsRoot.path) else { return }

        let appDirectories = try fileManager.contentsOfDirectory(
            at: appsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        for directory in appDirectories {
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let files = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: []
            )
            let backups = files.filter {
                $0.lastPathComponent.hasPrefix(".Signed.backup-")
                    && $0.pathExtension.caseInsensitiveCompare("ipa") == .orderedSame
            }
            let pending = files.filter {
                $0.lastPathComponent.hasPrefix(".Signed.pending-")
                    && $0.pathExtension.caseInsensitiveCompare("ipa") == .orderedSame
            }
            guard backups.isEmpty == false || pending.isEmpty == false else { continue }

            let destination = directory.appending(path: "Signed.ipa")
            let destinationExists = fileManager.fileExists(atPath: destination.path)
            let destinationIsUsable = destinationExists
                && (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 > 0 }) == true

            if destinationIsUsable == false {
                guard backups.count <= 1 else {
                    throw Self.signedArtifactRecoveryFailure(
                        reason: "发现多个旧 Signed.ipa 备份，无法安全判断应恢复哪一份；备份均已保留。"
                    )
                }
                if let backup = backups.first {
                    if destinationExists {
                        try fileManager.removeItem(at: destination)
                    }
                    do {
                        try fileManager.moveItem(at: backup, to: destination)
                    } catch {
                        throw Self.signedArtifactRecoveryFailure(
                            reason: "启动恢复旧 Signed.ipa 失败；备份仍保留在应用目录中。"
                        )
                    }
                } else if pending.count == 1, let pendingIPA = pending.first {
                    if destinationExists {
                        try fileManager.removeItem(at: destination)
                    }
                    do {
                        try fileManager.moveItem(at: pendingIPA, to: destination)
                    } catch {
                        throw Self.signedArtifactRecoveryFailure(
                            reason: "启动恢复待提交 Signed.ipa 失败；待提交文件仍保留在应用目录中。"
                        )
                    }
                } else if pending.count > 1 {
                    throw Self.signedArtifactRecoveryFailure(
                        reason: "发现多个待提交 Signed.ipa，无法安全判断应恢复哪一份；文件均已保留。"
                    )
                } else if destinationExists {
                    throw Self.signedArtifactRecoveryFailure(
                        reason: "Signed.ipa 文件为空且没有可恢复的备份；原文件已保留，请重新签名。"
                    )
                }
            }

            // Destination is either the committed non-empty package or the restored backup.
            // Remove hidden transaction files only after that state has been established.
            for url in backups + pending where fileManager.fileExists(atPath: url.path) {
                do {
                    try fileManager.removeItem(at: url)
                } catch {
                    throw Self.signedArtifactRecoveryFailure(
                        reason: "Signed.ipa 已恢复，但清理事务残留失败；下次启动会继续处理。"
                    )
                }
            }
        }
    }

    func sha256(relativePath: String) throws -> String {
        let url = try fileURL(relativePath: relativePath)
        return try Self.streamingSHA256(url: url)
    }

    nonisolated func fingerprint(of staged: StagedIPA) throws -> String {
        try Self.streamingSHA256(url: staged.url)
    }

    func validateSHA256(relativePath: String, expected: String) throws -> Bool {
        try sha256(relativePath: relativePath).caseInsensitiveCompare(expected) == .orderedSame
    }

    func storePreferredIcon(data: Data, appID: UUID) throws -> String {
        try writeIcon(data, appID: appID, filename: "PreferredIcon.png")
    }

    func storeIcon(data: Data, appID: UUID) throws -> String {
        try writeIcon(data, appID: appID, filename: "Icon.png")
    }

    private func writeIcon(_ data: Data, appID: UUID, filename: String) throws -> String {
        let relativePath = "Apps/\(appID.uuidString)/\(filename)"
        let destination = try fileURL(relativePath: relativePath)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
        try protect(destination)
        return relativePath
    }

    func removePreferredIcon(appID: UUID) throws {
        let relativePath = "Apps/\(appID.uuidString)/PreferredIcon.png"
        let url = try fileURL(relativePath: relativePath)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }


    func removeSignedIPACache(appID: UUID) throws {
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let signedIPA = appsRoot
            .appending(path: appID.uuidString, directoryHint: .isDirectory)
            .appending(path: "Signed.ipa")
            .standardizedFileURL
        guard isDescendant(signedIPA, of: appsRoot) else {
            throw invalidStagedFileFailure()
        }
        if FileManager.default.fileExists(atPath: signedIPA.path) {
            try FileManager.default.removeItem(at: signedIPA)
        }
    }

    static func streamingSHA256(url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 清理孤儿应用目录。
    ///
    /// 三重保护（缺一不可）：
    ///
    /// 1. **跳过进行中的导入事务目录**。`.pending-<txid>` / `.backup-<txid>` 是导入事务的中间态：
    ///    只要 `Transactions/import-<txid>.json` 还在，这次导入就还没结束。删掉它会让正在进行的
    ///    导入失败并可能丢数据。旧实现无条件删除所有隐藏目录，是一条真实的数据丢失路径。
    /// 2. **新目录保护期**。修改时间在 `minimumAge` 内的目录一律不删，避免与
    ///    「DB 记录刚写入 / 目录刚建好」的时序窗口赛跑 —— 后台清理是可被前台操作抢占的，
    ///    检查点通过之后用户仍可能开始导入并新建目录。
    /// 3. **删除前复核 DB 引用**由调用方保证：`validAppIDs` 必须是**调用时刻**刚取到的有效 ID 集合，
    ///    不能复用更早的快照（`AppMaintenanceJob` 在删除前重新 `fetchAll()`）。
    ///
    /// - Parameters:
    ///   - minimumAge: 新建保护期秒数。用户主动清理（已持有操作租约、不会有并发写入）可传 0。
    ///   - now: 注入当前时间，便于测试。
    @discardableResult
    func clearOrphanedAppFiles(
        validAppIDs: Set<UUID>,
        minimumAge: TimeInterval = 600,
        now: Date = Date()
    ) throws -> OrphanSweepReport {
        let fileManager = FileManager.default
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: appsRoot.path) else { return .empty }

        let liveTransactionIDs = try liveImportTransactionIDs()
        let directories = try fileManager.contentsOfDirectory(
            at: appsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        )

        var report = OrphanSweepReport.empty
        for directory in directories {
            let name = directory.lastPathComponent
            let values = try? directory.resourceValues(forKeys: [.contentModificationDateKey])
            if let modifiedAt = values?.contentModificationDate,
               now.timeIntervalSince(modifiedAt) < minimumAge {
                report.skippedRecent += 1
                continue
            }

            if name.hasPrefix(".") {
                if let transactionID = Self.transactionID(fromDirectoryName: name),
                   liveTransactionIDs.contains(transactionID) {
                    report.skippedInFlightTransactions += 1
                    continue
                }
                try fileManager.removeItem(at: directory)
                report.removedTransactionDirectories += 1
                continue
            }

            guard let appID = UUID(uuidString: name) else { continue }
            guard validAppIDs.contains(appID) == false else { continue }
            try fileManager.removeItem(at: directory)
            report.removedAppDirectories += 1
        }
        return report
    }

    /// `Transactions/import-<txid>.json` → 仍在进行中的事务 ID（小写）。
    private func liveImportTransactionIDs() throws -> Set<String> {
        let directory = importTransactionsDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var ids: Set<String> = []
        for url in urls where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard stem.hasPrefix("import-") else { continue }
            ids.insert(String(stem.dropFirst("import-".count)).lowercased())
        }
        return ids
    }

    /// `.<appID>.pending-<txid>` / `.<appID>.backup-<txid>` → `<txid>`（小写）。
    /// 用反向查找，因为 UUID 里不含 `.`，最后一个标记之后就是事务 ID。
    private static func transactionID(fromDirectoryName name: String) -> String? {
        for marker in [".pending-", ".backup-"] {
            if let range = name.range(of: marker, options: .backwards) {
                return String(name[range.upperBound...]).lowercased()
            }
        }
        return nil
    }

    func removeApp(appID: UUID) throws {
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let directory = appsRoot
            .appending(path: appID.uuidString, directoryHint: .isDirectory)
            .standardizedFileURL
        guard isDescendant(directory, of: appsRoot) else {
            throw invalidStagedFileFailure()
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// 仅回收上次进程遗留的工作目录；当前会话创建或修改过的目录不动。
    /// 软件源只清理上一进程的临时下载包，保留图标、源记录和已导入的文件。
    @discardableResult
    func clearAbandonedTemporaryFiles(before sessionStart: Date, now: Date = Date()) throws -> Int {
        try TemporaryCacheCleanupPolicy.removeAbandonedDirectories(
            in: temporaryDirectory.deletingLastPathComponent(), before: sessionStart, now: now)
    }

    func clearTemporaryFiles(appID: UUID? = nil) throws {
        let fileManager = FileManager.default
        let cacheRoot = temporaryDirectory.deletingLastPathComponent()
        let targets: [URL]
        if let appID {
            targets = [
                temporaryDirectory,
                cacheRoot.appending(path: "Signing/\(appID.uuidString)", directoryHint: .isDirectory),
                cacheRoot.appending(path: "Exports/\(appID.uuidString)", directoryHint: .isDirectory)
            ]
        } else if fileManager.fileExists(atPath: cacheRoot.path) {
            targets = try fileManager.contentsOfDirectory(
                at: cacheRoot,
                includingPropertiesForKeys: nil,
                options: []
            )
        } else {
            targets = []
        }

        for target in targets where fileManager.fileExists(atPath: target.path) {
            try fileManager.removeItem(at: target)
        }
        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    func storageUsage() throws -> SettingsStorageUsage {
        try storageUsage(apps: nil, signingHistory: [])
    }

    func storageUsage(
        apps: [AppRecord]?,
        signingHistory: [SigningHistoryRecord]
    ) throws -> SettingsStorageUsage {
        let appsRoot = documentsDirectory.appending(path: "Apps", directoryHint: .isDirectory)
        let sealCache = temporaryDirectory.deletingLastPathComponent()
        var usage = SettingsStorageUsage.empty

        let appRecords = apps ?? []
        let validAppIDs = Set(appRecords.map(\.id))
        let originalPaths = Set(appRecords.map(\.ipaRelativePath))
        let signedPaths = Set(appRecords.compactMap(\.signedIPARelativePath))
        let iconPaths = Set(
            appRecords.flatMap { app in
                [app.iconRelativePath, app.preferredIconRelativePath].compactMap { $0 }
            } + signingHistory.compactMap(\.iconRelativePath)
        )

        try enumerateFiles(at: documentsDirectory) { url, size in
            let relativePath = Self.relativePath(from: documentsDirectory, to: url)
            if originalPaths.contains(relativePath) {
                usage.originalIPAs += size
            } else if signedPaths.contains(relativePath) {
                usage.signedIPAs += size
            } else if iconPaths.contains(relativePath) {
                usage.iconFiles += size
            } else if relativePath.hasPrefix("Apps/") {
                if apps != nil && Self.isOrphanedAppFile(url, appsRoot: appsRoot, validAppIDs: validAppIDs) {
                    usage.orphaned += size
                } else {
                    switch url.lastPathComponent.lowercased() {
                    case "original.ipa": usage.originalIPAs += size
                    case "signed.ipa": usage.signedIPAs += size
                    default: usage.otherFiles += size
                    }
                }
            } else if relativePath.hasPrefix("Transactions/") {
                usage.records += size
            } else {
                usage.otherFiles += size
            }
        }

        if applicationSupportDirectory.path != documentsDirectory.path {
            try enumerateFiles(at: applicationSupportDirectory) { url, size in
                let path = Self.relativePath(from: applicationSupportDirectory, to: url)
                if path.hasPrefix("AppSourceIcons/") {
                    usage.iconFiles += size
                } else if path.hasPrefix("Downloads/Source/") || path.hasPrefix("Downloads/Link/") {
                    usage.sourceDownloads += size
                } else {
                    usage.records += size
                }
            }
        }
        try enumerateFiles(at: sealCache) { url, size in
            let path = Self.relativePath(from: sealCache, to: url)
            if path.hasPrefix("SourceDownloads/") {
                usage.sourceDownloads += size
            } else if path.hasPrefix("AppSourceIcons/") {
                usage.iconFiles += size
            } else {
                usage.temporary += size
            }
        }
        return usage
    }


    private var importTransactionsDirectory: URL {
        documentsDirectory.appending(path: "Transactions", directoryHint: .isDirectory)
    }

    private func importTransactionJournalURL(id: UUID) -> URL {
        importTransactionsDirectory.appending(path: "import-\(id.uuidString).json")
    }

    private func writeImportTransactionJournal(_ transaction: PreparedAppFileTransaction) throws {
        let directory = importTransactionsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(transaction)
        let url = importTransactionJournalURL(id: transaction.id)
        try data.write(to: url, options: .atomic)
        try protect(url)
    }

    private func removeImportTransactionJournal(id: UUID) throws {
        let url = importTransactionJournalURL(id: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func relativePath(from root: URL, to url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func isOrphanedAppFile(
        _ url: URL,
        appsRoot: URL,
        validAppIDs: Set<UUID>
    ) -> Bool {
        let relative = relativePath(from: appsRoot, to: url)
        guard let first = relative.split(separator: "/").first else { return true }
        if first.hasPrefix(".") { return true }
        guard let appID = UUID(uuidString: String(first)) else { return true }
        return validAppIDs.contains(appID) == false
    }

    private func enumerateFiles(
        at directory: URL,
        _ body: (URL, Int64) throws -> Void
    ) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return }

        for case let url as URL in enumerator {
            try Task.checkCancellation()
            // A download or maintenance job can move a file during the scan.
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            try body(url, Int64(values.fileSize ?? 0))
        }
    }

    private func protect(_ url: URL) throws {
        try fileProtector.protect(url)
    }

    /// 判断 `candidate` 是否真的位于 `parent` 之内。
    ///
    /// **必须解析符号链接**：`standardizedFileURL` 只规范化 `.` / `..`，
    /// **不解析 symlink**。于是 `Apps/<uuid>` 一旦被换成指向别处的符号链接，
    /// 纯字符串前缀比较依然通过，写入就会落到 Apps 目录之外（路径逃逸）。
    /// 这里两侧都用 `resolvingSymlinksInPath()` 先取真实路径再比较 ——
    /// 两侧都解析很重要：iOS 上 `Documents` 本身就可能位于符号链接路径下，
    /// 只解析一侧会得出错误的结论。
    private func isDescendant(_ candidate: URL, of parent: URL) -> Bool {
        let parentPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let candidatePath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        return candidatePath.hasPrefix("/\(parentPath)/")
    }

    private static func removeIfExists(_ url: URL, fileManager: FileManager) throws {
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    private static func temporaryCleanupFailure(reason: String) -> ImportFailure {
        ImportFailure(
            title: "临时文件清理失败",
            reason: reason,
            recovery: "稍后在存储维护中重试清理",
            code: "SEAL-STORAGE-004"
        )
    }

    private static func importRecoveryFailure(reason: String) -> ImportFailure {
        ImportFailure(
            title: "导入事务恢复未完成",
            reason: reason,
            recovery: "下次启动 Seal 会自动继续恢复；如持续失败请复制诊断日志",
            code: "SEAL-IPA-215"
        )
    }

    private static func signedArtifactRecoveryFailure(reason: String) -> ImportFailure {
        ImportFailure(
            title: "签名包恢复未完成",
            reason: reason,
            recovery: "保留当前文件，下次启动 Seal 会自动继续恢复；如持续失败请复制诊断日志",
            code: "SEAL-IPA-216"
        )
    }

    private func invalidStagedFileFailure() -> ImportFailure {
        ImportFailure(
            title: "无法保存 IPA",
            reason: "暂存文件无效（不在可用临时目录内）。",
            recovery: "重新选择 IPA",
            code: "SEAL-IPA-204",
            condition: .unexpected,
            action: .reimportIPA,
            retryDisposition: .manual,
            operation: .importIPA,
            origin: .fileStore
        )
    }
}
