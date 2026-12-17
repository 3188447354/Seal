import Foundation

/// 独立于操作日志的运行版本履历。只有实际启动的构建才写入。
struct SealBuildHistory: Codable {
    let timestamp: Date
    let label: String
    // 旧版只有导出文件表头，能确认上一构建，不能推断它的首次启动时间。
    let previousLabel: String?

    static func url(for log: URL) -> URL {
        log.appendingPathExtension("builds.json")
    }

    static func read(for log: URL) throws -> [Self] {
        do {
            return try JSONDecoder().decode([Self].self, from: Data(contentsOf: url(for: log)))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return []
        }
    }

    /// 在日志缓冲和业务数据库打开前执行。只轮换诊断文件，安装核验、续签队列由各自的恢复流程收尾。
    static func record(
        for log: URL,
        documentsDirectory: URL? = nil,
        label: String = SealLogTextFormatter.currentBuildLabel,
        now: Date = Date()
    ) throws {
        guard let first = label.first, first.isNumber else { return }
        var entries = try read(for: log)
        guard entries.last?.label != label else { return }
        let mirror = documentsDirectory?.appending(path: "Seal-log.txt")
        let legacy = entries.isEmpty ? try mirror.flatMap(legacyBuildLabel) : nil
        let shouldRotate = legacy != label
        entries.append(Self(timestamp: now, label: label, previousLabel: shouldRotate ? legacy : nil))

        let files = FileManager.default
        try files.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 先替换旧数组，再提交版本标记。中途退出时不会把上一版记录读成当前版。
        if shouldRotate, files.fileExists(atPath: log.path) {
            try Data("[]".utf8).write(to: log, options: [.atomic, .completeFileProtection])
        }
        try JSONEncoder().encode(entries).write(to: url(for: log), options: [.atomic, .completeFileProtection])
        if let mirror, shouldRotate {
            // 即使后续数据库初始化失败，文件 App 中也只显示本次启动的版本和履历。
            try files.createDirectory(at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
            let text = SealLogTextFormatter.exportText(
                [], capacity: LogRetentionPolicy.defaultMaximumEntries,
                notice: summary(entries), buildLabel: label
            )
            try text.write(to: mirror, atomically: true, encoding: .utf8)
        }
    }

    private static func legacyBuildLabel(_ mirror: URL) throws -> String? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: mirror)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        // 旧文件可能有上万行。只认 Seal 表头，不从操作内容或待安装包推断当前版本。
        let data = try handle.read(upToCount: 512) ?? Data()
        let header = String(decoding: data, as: UTF8.self).split(separator: "\n", maxSplits: 2)
        guard header.count == 3, header[0].hasPrefix("Seal 日志 · "),
              header[1].hasPrefix("构建 "), let end = header[1].range(of: " · ") else { return nil }
        let value = String(header[1][..<end.lowerBound].dropFirst("构建 ".count))
        guard value.range(of: #"^[0-9]+(\.[0-9]+)*( \([0-9]+(\.[0-9]+)*\))?$"#,
                          options: .regularExpression) != nil else { return nil }
        return value
    }

    static func summary(for log: URL) -> String? {
        guard let entries = try? read(for: log), !entries.isEmpty else { return nil }
        return summary(entries)
    }

    private static func summary(_ entries: [Self]) -> String {
        var lines = ["版本记录（首次启动时间）"]
        for i in entries.indices.reversed() {
            let entry = entries[i]
            let previous = i == 0 ? entry.previousLabel : entries[i - 1].label
            let from = previous.map { $0 + " → " } ?? ""
            lines.append("\(SealSettingsDateFormatter.string(from: entry.timestamp))  \(from)\(entry.label)")
        }
        return LogPrivacyRedactor.redact(lines.joined(separator: "\n"))
    }
}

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
    // 锁屏下履历文件可能暂不可读。先缓存本次操作，能核对版本后再与磁盘记录合并。
    private var pendingLaunch: (label: String, time: Date)?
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
        documentsDirectory: URL? = nil,
        launchBuildLabel: String? = nil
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
        if let label = launchBuildLabel {
            let time = Date()
            do {
                try SealBuildHistory.record(for: fileURL, documentsDirectory: self.documentsDirectory, label: label, now: time)
            } catch {
                pendingLaunch = (label, time)
            }
        }
    }

    private func completeLaunchIfNeeded() throws {
        guard let launch = pendingLaunch else { return }
        try SealBuildHistory.record(
            for: fileURL, documentsDirectory: documentsDirectory, label: launch.label, now: launch.time
        )
        pendingLaunch = nil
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
        try completeLaunchIfNeeded()
        buffer = []
        bufferLoaded = true
        droppedSinceClear = 0
        needsPersistence = false
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        _ = try materializeExport()
    }

    func exportText() throws -> String {
        loadBufferIfNeeded()
        let history = SealBuildHistory.summary(for: fileURL)
        // 最近的完整现场保留。较早的例行连接检查只保留警告、错误与操作结果。
        let detailed = Set(buffer.suffix(200).map(\.id))
        let exportEntries = buffer.filter { entry in
            if detailed.contains(entry.id) || entry.level != .info ||
                entry.operationResult != nil || entry.operationSummary != nil { return true }
            return entry.code != SealLogEntry.connectionStepCode &&
                entry.code != "SEAL-VPN-006" && entry.code != "SEAL-NOTIF-DBG" &&
                !entry.message.hasPrefix("小组件数据发布：")
        }
        let notice = [history, droppedSinceClear > 0 ? "更早的诊断记录已省略" : nil]
            .compactMap { $0 }.joined(separator: "\n")
        // 构建标识显式传下去（而不是靠默认参数）：这条依赖是「日志能不能定版」的关键，
        // 要能被守卫的源码断言看见 —— 删掉它守卫就该红。
        // 🔴 导出（= 镜像到 Documents 的 `Seal-log.txt`）**也必须过脱敏**（AGENTS.md §4）。
        // `append` 只保证**新写入**的那份已脱敏；升级前遗留的未脱敏 JSON 在
        // `loadBufferIfNeeded` 读入时已统一脱敏一次，因此这里与 `entries()` 同源、无需重复处理。
        return SealLogTextFormatter.exportText(
            exportEntries.reversed().sorted { $0.timestamp > $1.timestamp },
            capacity: maximumEntries,
            notice: notice.isEmpty ? nil : notice,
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
        do {
            try completeLaunchIfNeeded()
        } catch {
            return
        }
        // 磁盘上的历史条目可能是升级前写入的未脱敏版本，读入时统一脱敏一次；
        // 之后 buffer 里的条目恒为脱敏态，读取与导出都不再重复处理。
        let saved = (try? read()) ?? []
        // 旧版最多遗留一万条。先截取窗口，避免在启动时逐条处理过期日志。
        let recent = saved.suffix(max(0, maximumEntries - buffer.count))
        droppedSinceClear += saved.count - recent.count
        buffer = recent.map(Self.redacted) + buffer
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
        guard bufferLoaded else { return }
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
        try completeLaunchIfNeeded()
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
        _ = try? materializeExport()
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
