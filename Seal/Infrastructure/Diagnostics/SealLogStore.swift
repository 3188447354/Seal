import Foundation

actor SealLogStore {
    private let fileURL: URL
    private let documentsDirectory: URL
    private let maximumEntries: Int
    private let fileProtector: any FileProtecting
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // 普通诊断日志由 flush_task 节流批量落盘；用户可见的操作结果立即持久化，
    // 避免更新替换进程时丢掉刚完成的签名、续签或安装记录。
    private var buffer: [SealLogEntry] = []
    private var bufferLoaded = false
    private var pendingFlush = false
    private var needsPersistence = false
    private var hasProtectedOnce = false
    // 2026-10-04: mirror 节流。flush 每次都全量写 Documents/Seal-log.txt（1000 条 encode + atomic 写），
    // 签名/续签期间高频调用。节流到最多 30 秒一次，保留用户排障通道（注释要求不能关）。
    private var lastMirrorDate: Date?
    private var hasUnmirroredConnectionSteps = false
    /// 自上次清空以来被环形丢弃的更早日志条数（导出时提示，避免误以为历史完整）
    private var droppedSinceClear = 0

    init(
        fileURL: URL,
        maximumEntries: Int = LogRetentionPolicy.defaultMaximumEntries,
        fileProtector: any FileProtecting = CompleteFileProtector(),
        documentsDirectory: URL? = nil
    ) {
        self.fileURL = fileURL
        self.documentsDirectory = documentsDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileURL.deletingLastPathComponent()
        self.maximumEntries = maximumEntries
        self.fileProtector = fileProtector
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func appendConnectionStep(_ step: String, summary: String, timestamp: Date = Date()) {
        try? append(
            category: .pairing,
            message: "\(step) · \(summary)",
            code: SealLogEntry.connectionStepCode,
            timestamp: timestamp
        )
        hasUnmirroredConnectionSteps = true
    }

    func append(
        category: SealLogEntry.Category,
        level: SealLogEntry.Level = .info,
        message: String,
        code: String? = nil,
        operationResult: SealLogEntry.OperationResult? = nil,
        operationSummary: RenewalRoundSummary? = nil,
        timestamp: Date = Date()
    ) throws {
        loadBufferIfNeeded()
        // 脱敏必须在去重比对之前：合并键用的是脱敏后的 message/code，
        // 只差邮箱/序列号的同类事件因此同键（见 `LogDedupPolicy`）。
        let entry = SealLogEntry(
            timestamp: timestamp,
            category: category,
            level: level,
            message: LogPrivacyRedactor.redact(message),
            code: code.map(LogPrivacyRedactor.redact),
            operationResult: operationResult,
            operationSummary: operationSummary.map(Self.redacted)
        )
        if let merged = LogDedupPolicy.merging(entry, into: buffer) {
            // 重复日志只合并计数：不新增条目、不计入环形丢弃数。
            buffer = merged
        } else {
            buffer.append(entry)
            if buffer.count > maximumEntries {
                let retained = LogRetentionPolicy.retainedEntries(
                    buffer, capacity: maximumEntries
                )
                droppedSinceClear += buffer.count - retained.count
                buffer = retained
            }
        }
        needsPersistence = true
        if LogRetentionPolicy.isOperationResult(entry) || operationSummary != nil {
            flush()
        } else {
            scheduleFlush()
        }
    }

    func entries() throws -> [SealLogEntry] {
        loadBufferIfNeeded()
        // buffer 内的条目在 append／loadBufferIfNeeded 时已脱敏，这里不再逐条重脱敏。
        // 全量重脱敏（每条 11 个正则）是日志页每次进入都要等一两秒的根因。
        return Array(buffer.reversed())
    }

    func clear() throws {
        buffer = []
        bufferLoaded = true
        droppedSinceClear = 0
        needsPersistence = false
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        mirrorToDocuments()
    }

    func exportText() throws -> String {
        loadBufferIfNeeded()
        let notice = droppedSinceClear > 0
            ? "（自上次清空以来已有 \(droppedSinceClear) 条诊断记录因容量限制被丢弃；签名、续签和安装结果优先保留）"
            : nil
        // 构建标识显式传下去（而不是靠默认参数）：这条依赖是「日志能不能定版」的关键，
        // 要能被守卫的源码断言看见 —— 删掉它守卫就该红。
        // 🔴 导出（= 镜像到 Documents 的 `Seal-log.txt`）**也必须过脱敏**（AGENTS.md §4）。
        // `append` 只保证**新写入**的那份已脱敏；升级前遗留的未脱敏 JSON 在
        // `loadBufferIfNeeded` 读入时已统一脱敏一次，因此这里与 `entries()` 同源、无需重复处理。
        return SealLogTextFormatter.exportText(
            buffer.reversed().sorted { $0.timestamp > $1.timestamp },
            capacity: maximumEntries,
            notice: notice,
            buildLabel: SealLogTextFormatter.currentBuildLabel
        )
    }

    private static func redacted(_ entry: SealLogEntry) -> SealLogEntry {
        SealLogEntry(
            id: entry.id,
            timestamp: entry.timestamp,
            category: entry.category,
            level: entry.level,
            message: LogPrivacyRedactor.redact(entry.message),
            code: entry.code.map(LogPrivacyRedactor.redact),
            operationResult: entry.operationResult,
            operationSummary: LogViewerPolicy.operationSummary(for: entry).map(Self.redacted),
            repeatCount: entry.repeatCount
        )
    }

    private static func redacted(_ summary: RenewalRoundSummary) -> RenewalRoundSummary {
        RenewalRoundSummary(
            roundNumber: summary.roundNumber,
            triggerSource: summary.triggerSource,
            operation: summary.operation,
            startedAt: summary.startedAt,
            endedAt: summary.endedAt,
            items: summary.items.map { item in
                RenewalRoundItem(
                    appName: LogPrivacyRedactor.redact(item.appName),
                    outcome: item.outcome,
                    duration: item.duration,
                    profileExpirationDate: item.profileExpirationDate,
                    failureCode: item.failureCode.map(LogPrivacyRedactor.redact),
                    failureReason: item.failureReason.map(LogPrivacyRedactor.redact),
                    failureRecovery: item.failureRecovery.map(LogPrivacyRedactor.redact),
                    profileOnly: item.profileOnly
                )
            },
            measuredDuration: summary.measuredDuration,
            isCellularSigning: summary.isCellularSigning,
            networkRoute: summary.networkRoute
        )
    }

    private func loadBufferIfNeeded() {
        guard !bufferLoaded else { return }
        // 磁盘上的历史条目可能是升级前写入的未脱敏版本，读入时统一脱敏一次；
        // 之后 buffer 里的条目恒为脱敏态，读取与导出都不再重复处理。
        buffer = ((try? read()) ?? []).map(Self.redacted)
        bufferLoaded = true
    }

    private func scheduleFlush() {
        guard !pendingFlush else { return }
        pendingFlush = true
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            await self?.performFlush()
        }
    }

    private func performFlush() {
        pendingFlush = false
        flush()
    }

    /// 立即把内存缓冲落盘（供测试及需要即时持久的场景；日常 append 仍走节流批量落盘）
    func flush() {
        loadBufferIfNeeded()
        if needsPersistence {
            needsPersistence = !persist(buffer)
        }
        // 每次落盘都同步镜像到 Documents：只镜像 error 会导致顺利签名/续签后
        // 文件 App 的 Seal 文件夹里根本没有 Seal-log.txt 可查。
        mirrorToDocuments()
    }

    /// 强制镜像到 Documents（跳过 30 秒节流）：续签/签名完成后调用，让日志页立即能看到
    func forceMirrorToDocuments() {
        lastMirrorDate = nil
        mirrorToDocuments()
    }

    /// 将当前内存缓冲确定性写入可分享的日志文件，并在写入成功后才返回 URL。
    /// 不能让界面靠通知加固定延时猜测 actor 是否已完成镜像。
    func materializeExport() throws -> URL {
        let exportURL = documentsDirectory.appending(path: "Seal-log.txt")
        try FileManager.default.createDirectory(
            at: documentsDirectory,
            withIntermediateDirectories: true
        )
        try exportText().write(to: exportURL, atomically: true, encoding: .utf8)
        lastMirrorDate = Date()
        hasUnmirroredConnectionSteps = false
        return exportURL
    }

    /// 把最近日志镜像到 Documents（文件 App → 我的 iPhone → Seal → Seal-log.txt）
    /// 2026-10-04: 节流到 30 秒一次。高频 flush 时全量 encode+写文件是 MB 级磁盘写。
    private func mirrorToDocuments() {
        let now = Date()
        // Write connection steps on the next flush even if a recent mirror used the
        // regular throttle. The existing scheduled flush batches nearby steps.
        if !hasUnmirroredConnectionSteps, let last = lastMirrorDate, now.timeIntervalSince(last) < 30 {
            return
        }
        lastMirrorDate = now
        try? materializeExport()
    }

    private func persist(_ entries: [SealLogEntry]) -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        do {
            try encoder.encode(entries).write(to: fileURL, options: .atomic)
            if !hasProtectedOnce {
                try fileProtector.protect(fileURL)
                hasProtectedOnce = true
            }
            return true
        } catch {
            return false
        }
    }

    private func read() throws -> [SealLogEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try decoder.decode(
            [SealLogEntry].self,
            from: Data(contentsOf: fileURL)
        )
    }
}
