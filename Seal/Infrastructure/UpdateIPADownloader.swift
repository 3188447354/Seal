import CryptoKit
import Foundation

/// 应用内更新 IPA 下载服务：后台 URLSession 流式下载到 Application Support/Seal/Downloads，
/// 带节流合并的进度回调、断点续传与更新清单 SHA256 完整性校验。
/// 遵循项目「大包流式处理」纪律，不整块载入内存。
///
/// 并发说明（不新增第 6 份手写并发盒）：
/// - 跨 delegate 回调「只恢复一次」的 continuation 一律复用既有 `ContinuationBox`；
/// - 进度由一个 NSLock 保护的节流持有者（`UpdateDownloadProgressCoalescer`）合并，
///   它不是 continuation 盒，只保存最新进度值与上次回调锚点，谁在保护它见其注释；
/// - 会话注册表由 `UpdateDownloadSessionController` 的 NSLock 保护，见其注释。
struct UpdateIPADownloader {
    static let shared = UpdateIPADownloader()

    private static let automaticRetryDelaysNanoseconds: [UInt64] = [
        1_000_000_000,
        2_000_000_000,
        4_000_000_000,
        8_000_000_000,
        15_000_000_000,
    ]

    /// 后台会话标识：进程被系统杀掉后，系统仍用同一标识把已完成任务的事件交还给新进程。
    static let backgroundSessionIdentifier = "eu.seal.update-ipa-download"

    static var downloadsDirectoryURL: URL {
        let fileManager = FileManager.default
        let support = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first!
        return support.appending(path: "Seal/Downloads", directoryHint: .isDirectory)
    }

    enum Channel: CaseIterable, Sendable {
        case update, source, link

        var identifier: String {
            switch self {
            case .update: UpdateIPADownloader.backgroundSessionIdentifier
            case .source: "eu.seal.source-ipa-download"
            case .link: "eu.seal.link-ipa-download"
            }
        }

        var directory: URL {
            switch self {
            case .update: UpdateIPADownloader.downloadsDirectoryURL
            case .source: UpdateIPADownloader.downloadsDirectoryURL.appending(path: "Source", directoryHint: .isDirectory)
            case .link: UpdateIPADownloader.downloadsDirectoryURL.appending(path: "Link", directoryHint: .isDirectory)
            }
        }

        fileprivate var controller: UpdateDownloadSessionController {
            switch self {
            case .update: .shared
            case .source: .source
            case .link: .link
            }
        }
    }

    let channel: Channel

    init(channel: Channel = .update) {
        self.channel = channel
    }

    private var downloadsDirectory: URL { channel.directory }
    private var sessionController: UpdateDownloadSessionController { channel.controller }

    static func restoreBackgroundSessions() {
        for channel in Channel.allCases where UpdateDownloadPendingStore.all(in: channel.directory).isEmpty == false {
            _ = channel.controller
        }
    }

    func restorableSourceURL() -> URL? {
        restorableSourceURLs().first
    }

    func restorableSourceURLs() -> [URL] {
        let values = UpdateDownloadPendingStore.all(in: downloadsDirectory).map(\.sourceURL)
            + UpdateDownloadCompletedStore.all(in: downloadsDirectory).map(\.sourceURL)
        var result: [URL] = []
        for value in values {
            guard let url = URL(string: value), url.scheme?.lowercased() == "https", result.contains(url) == false else { continue }
            result.append(url)
        }
        return result
    }

    private static var requestedUpdateURL: URL {
        downloadsDirectoryURL.appending(path: "seal-update-request.json")
    }

    static func rememberRequestedUpdate(_ notice: UpdateNotice) {
        try? FileManager.default.createDirectory(at: downloadsDirectoryURL, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(notice) else { return }
        try? data.write(to: requestedUpdateURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func restoreRequestedUpdate() -> UpdateNotice? {
        guard let data = try? Data(contentsOf: requestedUpdateURL),
              let notice = try? JSONDecoder().decode(UpdateNotice.self, from: data),
              let url = notice.ipaDownloadURL,
              shared.hasRestorableDownload(for: url),
              let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              Version.compareIfValid(notice.version, current) == .orderedDescending else { return nil }
        return notice
    }

    static func forgetRequestedUpdate() {
        try? FileManager.default.removeItem(at: requestedUpdateURL)
    }

    func activeSourceDownloadURLs() async -> Set<URL> {
        await sessionController.activeDownloadURLs()
    }

    func waitForSourceDownloadDiscard(for url: URL) async {
        await sessionController.waitForDiscard(for: url)
    }

    func hasRestorableDownload(for url: URL) -> Bool {
        UpdateDownloadPendingStore.load(for: url, in: downloadsDirectory) != nil
            || UpdateDownloadCompletedStore.load(for: url, in: downloadsDirectory) != nil
    }

    func restorableFileURL(for url: URL) -> URL? {
        if let completed = UpdateDownloadCompletedStore.load(for: url, in: downloadsDirectory) {
            let file = downloadsDirectory.appending(path: completed.fileName, directoryHint: .notDirectory).standardizedFileURL
            if file.deletingLastPathComponent() == downloadsDirectory.standardizedFileURL,
               FileManager.default.fileExists(atPath: file.path) { return file }
        }
        if let pending = UpdateDownloadPendingStore.load(for: url, in: downloadsDirectory), pending.isFinished {
            let file = URL(fileURLWithPath: pending.destinationPath).standardizedFileURL
            if file.deletingLastPathComponent() == downloadsDirectory.standardizedFileURL,
               FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    func pauseDownload(for url: URL) { sessionController.pauseDownload(for: url) }

    func resumeDownload(for url: URL) { sessionController.resumeDownload(for: url) }

    func discardDownload(for url: URL) { sessionController.discardDownload(for: url) }

    /// 下载 IPA 到本地，返回落盘文件 URL。
    /// - Parameter expectedSize: 更新清单中的精确 IPA 大小（响应无 Content-Length 时的进度分母）。
    /// - Parameter expectedSHA256: 已随 HTTPS 更新清单取得的 IPA SHA256；下载完成后本地流式计算并比对，
    ///   不再额外请求 `.sha256` 文件，避免网络切换发生在 100% 后时把完整 IPA 判失败。
    /// - Parameter onProgress: 节流合并后的进度回调（已接收字节数, 总字节数可空），见
    ///   `UpdateDownloadProgressPolicy`：约 150ms 或 256KB 增量才回调一次，终态必达。
    /// - 断点续传：失败 / 取消时系统给出的 resumeData 会持久化到 Downloads 目录
    ///   （按源 URL 摘要命名），下次调用优先续传；续传被服务端拒绝且没有新 resumeData 时，
    ///   自动回退一次全新下载（判据是纯函数 `UpdateDownloadResumePolicy`）。
    /// - 取消：Swift Task 取消会经 `withTaskCancellationHandler` 传导到传输任务，
    ///   并以 `cancel(byProducingResumeData:)` 停任务以便下次续传。
    func download(
        from url: URL,
        expectedSize: Int64? = nil,
        expectedSHA256: String,
        onProgress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) async throws -> URL {
        guard UpdateChecker.expectedSHA256(from: expectedSHA256) != nil else {
            throw UpdateDownloadChecksumPolicy.failure()
        }
        return try await downloadPackage(request: URLRequest(url: url), expectedSize: expectedSize,
                                         expectedSHA256: expectedSHA256, onProgress: onProgress)
    }

    func downloadPackage(
        request: URLRequest,
        expectedSize: Int64?,
        expectedSHA256: String?,
        sourceTrace: (@Sendable (String) -> Void)? = nil,
        onProgress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) async throws -> URL {
        guard let url = request.url, AppSourcePackageTransport.allows(url, legacySource: channel == .source) else {
            throw UpdateDownloadError.transport(URLError(.unsupportedURL))
        }
        let controller = sessionController
        try Task.checkCancellation()
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: downloadsDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                      ofItemAtPath: downloadsDirectory.path)
        var unbackedDirectory = downloadsDirectory
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try? unbackedDirectory.setResourceValues(resources)

        let knownSize = expectedSize.flatMap { $0 > 0 ? $0 : nil }
        await onProgress(0, knownSize)

        // 完成登记复用：同一源 URL 已有下载通过校验、尚未转入待安装列表的包时，
        // 先按本次更新清单里的摘要再校验一次。源 URL 内容或清单摘要若有变化，
        // 旧文件不会绕过当前版本的完整性校验。
        if let completed = UpdateDownloadCompletedStore.load(for: url, in: downloadsDirectory) {
            let completedURL = downloadsDirectory.appending(
                path: completed.fileName, directoryHint: .notDirectory)
            if fileManager.fileExists(atPath: completedURL.path) {
                do {
                    try await verifyChecksumIfNeeded(fileURL: completedURL, expectedSHA256: expectedSHA256)
                    await onProgress(knownSize ?? 0, knownSize)
                    return completedURL
                } catch {
                    UpdateDownloadCompletedStore.clear(for: url, in: downloadsDirectory)
                }
            } else {
                UpdateDownloadCompletedStore.clear(for: url, in: downloadsDirectory)
            }
        }

        var resumeData = UpdateDownloadResumeStore.load(for: url, in: downloadsDirectory)
        var attemptKind: UpdateDownloadAttemptKind =
            UpdateDownloadResumePolicy.startDecision(hasStoredResumeData: resumeData != nil) == .resume
                ? .resumed
                : .fresh
        var alreadyRetriedFresh = false
        var automaticRetryAttempts = 0

        while true {
            try Task.checkCancellation()
            let destination = downloadsDirectory
                .appending(path: "seal-update-\(UUID().uuidString).ipa")
            do {
                // 先快照成 let 再进闭包，避免并发闭包捕获循环可变量。
                let attemptResumeData = resumeData
                let attemptKindSnapshot = attemptKind
                let attemptAlreadyRetriedFresh = alreadyRetriedFresh
                let fileURL = try await withTaskCancellationHandler {
                    try await controller.download(
                        request: request,
                        resumeData: attemptResumeData,
                        attemptKind: attemptKindSnapshot,
                        alreadyRetriedFresh: attemptAlreadyRetriedFresh,
                        expectedSize: knownSize,
                        destination: destination,
                        sourceTrace: sourceTrace,
                        onProgress: onProgress
                    )
                } onCancel: {
                    controller.cancelDownload(for: url)
                }
                // 成功：清掉续传残留与进行中记录，随后按清单中的摘要校验；校验失败不返回文件。
                UpdateDownloadResumeStore.clear(for: url, in: downloadsDirectory)
                try await verifyChecksumIfNeeded(fileURL: fileURL, expectedSHA256: expectedSHA256)
                try Task.checkCancellation()
                // 完成登记：从这里到转入待安装列表之间进程被杀 / 抽屉被关，
                // 靠登记把包找回（见 UpdateDownloadCompletedStore 与本函数开头
                // 的复用检查）。换新包时顺手删掉上一份未转交的旧包，
                // 不让下载目录攒无人认领的孤儿。
                UpdateDownloadCompletedStore.save(
                    .init(sourceURL: url.absoluteString,
                          fileName: fileURL.lastPathComponent,
                          savedAt: Date()),
                    for: url, in: downloadsDirectory)
                UpdateDownloadPendingStore.clear(for: url, in: downloadsDirectory)
                return fileURL
            } catch let attemptFailure as UpdateDownloadAttemptFailure {
                switch attemptFailure.plan {
                case .discardResumeDataAndRetryFresh:
                    // 续传数据已被服务端拒绝且无新 resumeData：下载器已清掉持久化残留，
                    // 这里自动回退全新下载（只回退一次，alreadyRetriedFresh 钉住上限）。
                    alreadyRetriedFresh = true
                    resumeData = nil
                    attemptKind = .fresh
                    await onProgress(0, knownSize)
                    continue
                case .persistResumeDataAndFail:
                    // 切换 Wi-Fi/蜂窝后给系统与新网络更多恢复时间；优先续传已有字节，
                    // 若系统没能生成 resumeData，则从头重试。用户主动取消不自动重开。
                    guard Task.isCancelled == false,
                          automaticRetryAttempts < Self.automaticRetryDelaysNanoseconds.count,
                          Self.isTransientNetworkFailure(attemptFailure.underlying) else {
                        throw attemptFailure.underlying
                    }
                    automaticRetryAttempts += 1
                    resumeData = UpdateDownloadResumeStore.load(for: url, in: downloadsDirectory)
                    attemptKind = resumeData == nil ? .fresh : .resumed
                    if resumeData == nil {
                        UpdateDownloadResumeStore.clear(for: url, in: downloadsDirectory)
                        await onProgress(0, knownSize)
                    }
                    try await Task.sleep(
                        nanoseconds: Self.automaticRetryDelaysNanoseconds[automaticRetryAttempts - 1])
                    continue
                case .fail:
                    // 某些网络切换错误不会附带 resumeData；这时从头重试，避免收到大部分
                    // 数据后直接报失败。错误类型仍受限为可恢复的网络错误，且重试有上限。
                    guard Task.isCancelled == false,
                          automaticRetryAttempts < Self.automaticRetryDelaysNanoseconds.count,
                          Self.isTransientNetworkFailure(attemptFailure.underlying) else {
                        throw attemptFailure.underlying
                    }
                    automaticRetryAttempts += 1
                    if attemptKind == .resumed {
                        UpdateDownloadResumeStore.clear(for: url, in: downloadsDirectory)
                    }
                    resumeData = nil
                    attemptKind = .fresh
                    await onProgress(0, knownSize)
                    try await Task.sleep(
                        nanoseconds: Self.automaticRetryDelaysNanoseconds[automaticRetryAttempts - 1])
                    continue
                }
            } catch let checksumFailure as ImportFailure
                where checksumFailure.code == UpdateDownloadChecksumPolicy.failureCode
                    && alreadyRetriedFresh == false {
                // 无论完整下载还是续传，摘要不符都再进行一次完整下载；仍不匹配则拒绝交付。
                alreadyRetriedFresh = true
                resumeData = nil
                attemptKind = .fresh
                await onProgress(0, knownSize)
                continue
            }
        }
    }

    fileprivate static func isTransientNetworkFailure(_ error: Error) -> Bool {
        if let downloadError = error as? UpdateDownloadError {
            switch downloadError {
            case .timeout:
                return true
            case .transport(let underlying):
                return isTransientNetworkFailure(underlying)
            case .badHTTPStatus, .saveFailed, .insufficientStorage, .busy:
                return false
            }
        }

        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: nsError.code) {
        case .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .timedOut, .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    private func verifyChecksumIfNeeded(fileURL: URL, expectedSHA256: String?) async throws {
        guard let expectedSHA256, !expectedSHA256.isEmpty else { return }
        try await Task.detached(priority: .utility) {
            try verifyChecksum(fileURL: fileURL, expectedSHA256: expectedSHA256)
        }.value
    }

    /// 用检查更新时已取得的 HTTPS 清单摘要校验 IPA，不在大包下载结束后再依赖一次网络请求。
    private func verifyChecksum(fileURL: URL, expectedSHA256: String) throws {
        let actual: String
        do {
            actual = try AppFileStore.streamingSHA256(url: fileURL)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw UpdateDownloadChecksumPolicy.failure()
        }
        let classification = UpdateDownloadChecksumPolicy.classification(
            expectedChecksumText: expectedSHA256,
            actualSHA256: actual
        )
        guard classification == .verified else {
            try? FileManager.default.removeItem(at: fileURL)
            throw UpdateDownloadChecksumPolicy.failure()
        }
    }

    /// 删除指定下载文件（导入成功后清理）。
    func deleteDownloadedFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 包已转入待安装列表：只清完成登记，文件由转交方按既有流程清理下载副本。
    func clearCompletedDownload(for fileURL: URL) {
        guard let record = UpdateDownloadCompletedStore.all(in: downloadsDirectory)
            .first(where: { $0.fileName == fileURL.lastPathComponent }),
              let url = URL(string: record.sourceURL) else { return }
        UpdateDownloadCompletedStore.clear(for: url, in: downloadsDirectory)
    }

    /// 包被判无效（版本对不上 / 解析失败）：连文件带完成登记一起丢弃。
    func discardCompletedDownload(at fileURL: URL) {
        clearCompletedDownload(for: fileURL)
        deleteDownloadedFile(at: fileURL)
    }

    /// AppDelegate 的 `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// 转发点：系统在后台事件全部交付后要求调用这个 handler，否则下次唤醒会被推迟。
    /// 接线在 `Seal/App/SealApp.swift` 的 `SealAppDelegate`（UIApplicationDelegateAdaptor）。
    static func setBackgroundSessionCompletionHandler(for identifier: String, _ handler: @escaping () -> Void) {
        guard let channel = Channel.allCases.first(where: { $0.identifier == identifier }) else {
            handler()
            return
        }
        UpdateDownloadSessionController.setBackgroundCompletionHandler(for: identifier, handler)
        _ = channel.controller
    }

    static func isStorageFull(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError)
            || (error.domain == NSPOSIXErrorDomain && error.code == 28)
    }
}

enum UpdateDownloadProgress {
    static func fraction(received: Int64, total: Int64?) -> Double? {
        guard let total, total > 0 else { return nil }
        return min(max(Double(received) / Double(total), 0), 1)
    }

    /// 下载任务在 URLSession 确认响应完成前最多显示 99%；100% 留给后续校验阶段。
    static func inFlightFraction(received: Int64, total: Int64?) -> Double? {
        fraction(received: received, total: total).map { min($0, 0.99) }
    }
}

// MARK: - 进度节流（纯函数判据 + 线程安全持有者）

/// 进度回调的节流判据（纯函数，可单测）。
/// UI 只需要「数字在走」：约 150ms 或每多下 256KB 才回调一次；首个样本与终态必达。
enum UpdateDownloadProgressPolicy {
    static let minimumEmitInterval: TimeInterval = 0.15
    static let minimumEmitByteDelta: Int64 = 256 * 1024

    static func shouldEmit(
        received: Int64,
        lastEmittedReceived: Int64,
        lastEmittedAt: TimeInterval,
        now: TimeInterval,
        force: Bool
    ) -> Bool {
        if force { return true }
        if lastEmittedReceived < 0 { return true }
        // 续传/重开导致计数回退时立即回调，让 UI 回到真实位置而不是停在旧百分比。
        if received < lastEmittedReceived { return true }
        if received - lastEmittedReceived >= minimumEmitByteDelta { return true }
        if received != lastEmittedReceived, now - lastEmittedAt >= minimumEmitInterval { return true }
        return false
    }
}

/// 线程安全的进度持有者：`didWriteData` 在会话 delegate 队列上只把最新值写进来，
/// 是否回调 UI 由 `UpdateDownloadProgressPolicy` 决定；只有决定回调时才起一个 Task，
/// 不再像旧实现那样每块数据起一个无结构 Task 洪泛 UI。
/// 全部可变状态由内部 NSLock 保护（这就是它 `@unchecked Sendable` 的依据）。
final class UpdateDownloadProgressCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmittedReceived: Int64 = -1
    private var lastEmittedAt: TimeInterval = 0
    private let sink: @Sendable (Int64, Int64?) async -> Void
    private let now: @Sendable () -> TimeInterval

    init(
        onProgress: @escaping @Sendable (Int64, Int64?) async -> Void,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.sink = onProgress
        self.now = now
    }

    func update(received: Int64, total: Int64?) {
        emit(received: received, total: total, force: false)
    }

    /// 终态（完成/失败前）强制回调一次最新值，保证 UI 数字必达终态。
    func finish(received: Int64, total: Int64?) {
        emit(received: received, total: total, force: true)
    }

    private func emit(received: Int64, total: Int64?, force: Bool) {
        lock.lock()
        let shouldEmit = UpdateDownloadProgressPolicy.shouldEmit(
            received: received,
            lastEmittedReceived: lastEmittedReceived,
            lastEmittedAt: lastEmittedAt,
            now: now(),
            force: force
        )
        if shouldEmit {
            lastEmittedReceived = received
            lastEmittedAt = now()
        }
        lock.unlock()
        guard shouldEmit else { return }
        let sink = self.sink
        Task { await sink(received, total) }
    }
}

// MARK: - 断点续传（纯函数判据 + 持久化）

enum UpdateDownloadAttemptKind: String, Codable, Equatable, Sendable {
    case fresh
    case resumed
}

/// 续传决策（纯函数，可单测）。
enum UpdateDownloadResumePolicy {
    enum StartDecision: Equatable, Sendable {
        case fresh
        case resume
    }

    /// 有持久化的 resumeData（按源 URL 存放，天然同源）才续传。
    static func startDecision(hasStoredResumeData: Bool) -> StartDecision {
        hasStoredResumeData ? .resume : .fresh
    }

    enum FailurePlan: Equatable, Sendable {
        /// 保存（新的）resumeData 后失败退出，下次调用优先续传。
        case persistResumeDataAndFail
        /// 续传数据已失效：丢弃它并在同一次调用内自动回退全新下载。
        case discardResumeDataAndRetryFresh
        /// 直接失败，不动续传状态。
        case fail
    }

    static func failurePlan(
        attempt: UpdateDownloadAttemptKind,
        errorCarriesResumeData: Bool,
        alreadyRetriedFresh: Bool,
        isCancellation: Bool
    ) -> FailurePlan {
        if isCancellation {
            // 用户主动取消：有 resumeData 就存好供下次续传，绝不自动重开下载。
            return errorCarriesResumeData ? .persistResumeDataAndFail : .fail
        }
        if errorCarriesResumeData {
            // 含切网络失败：系统给了 resumeData 就走续传，而不是删档重来。
            return .persistResumeDataAndFail
        }
        if attempt == .resumed, alreadyRetriedFresh == false {
            // 续传被服务端拒绝且没有给出新的 resumeData：判定续传数据失效，回退全新下载。
            return .discardResumeDataAndRetryFresh
        }
        return .fail
    }
}

/// resumeData 持久化：按源 URL 的 SHA256 摘要命名，与下载任务一一对应；
/// 文件只放不透明的系统 resumeData，不解析内容。
enum UpdateDownloadResumeStore {
    static func fileURL(for sourceURL: URL, in directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(sourceURL.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appending(path: "seal-update-resume-\(String(digest.prefix(32))).data")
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

/// 进行中下载的持久化记录：进程被杀后新进程靠它把后台任务的结果对上号
/// （源 URL + 目标落盘路径 + 是否已完成）。同一时刻只允许一笔更新下载，与 UI 单任务一致。
private struct UpdateDownloadPendingRecord: Codable {
    var sourceURL: String
    var destinationPath: String
    var expectedSize: Int64?
    var isFinished: Bool
    /// 本次尝试的种类与「已回退过全新下载」标记（2026-10-23 补）：进程被杀后
    /// 接管任务时凭它恢复原尝试语义，不再一律降级为 `.fresh`。可选是为了
    /// 兼容旧版本写下的无此字段记录（解码缺省 nil，接管侧回退 `.fresh`）。
    var attemptKind: UpdateDownloadAttemptKind?
    var alreadyRetriedFresh: Bool?
}

private enum UpdateDownloadPendingStore {
    private static func digest(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    private static func fileURL(for url: URL, in directory: URL) -> URL {
        directory.appending(path: "seal-update-pending-\(digest(url)).json")
    }

    private static func legacyFileURL(in directory: URL) -> URL {
        directory.appending(path: "seal-update-pending.json")
    }

    static func save(_ record: UpdateDownloadPendingRecord, in directory: URL) throws {
        guard let url = URL(string: record.sourceURL) else { return }
        try JSONEncoder().encode(record).write(to: fileURL(for: url, in: directory),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load(for url: URL, in directory: URL) -> UpdateDownloadPendingRecord? {
        if let data = try? Data(contentsOf: fileURL(for: url, in: directory)),
           let record = try? JSONDecoder().decode(UpdateDownloadPendingRecord.self, from: data) { return record }
        guard let legacy = loadLegacy(in: directory), legacy.sourceURL == url.absoluteString else { return nil }
        return legacy
    }

    static func loadLegacy(in directory: URL) -> UpdateDownloadPendingRecord? {
        guard let data = try? Data(contentsOf: legacyFileURL(in: directory)) else { return nil }
        return try? JSONDecoder().decode(UpdateDownloadPendingRecord.self, from: data)
    }

    static func all(in directory: URL) -> [UpdateDownloadPendingRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return (files.filter { $0.lastPathComponent.hasPrefix("seal-update-pending-") && $0.pathExtension == "json" }
            + [legacyFileURL(in: directory)])
            .compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? JSONDecoder().decode(UpdateDownloadPendingRecord.self, from: $0) }
            .reduce(into: [String: UpdateDownloadPendingRecord]()) { $0[$1.sourceURL] = $1 }
            .map(\.value)
    }

    static func clear(for url: URL, in directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: url, in: directory))
        if loadLegacy(in: directory)?.sourceURL == url.absoluteString {
            try? FileManager.default.removeItem(at: legacyFileURL(in: directory))
        }
    }
}


/// 已下载并校验通过、尚未转入待安装列表的更新包登记。
///
/// 下载完成到抽屉自动转交之间只有约一秒，过去这段时间里进程被杀或抽屉
/// 被关掉，包就成了没人认领的孤儿（随机文件名、无记录指向），只能重新
/// 下载。登记在校验通过后写入、转交成功或判无效时清除；同一时刻只登记
/// 一份（单任务下载），新包写入时顺手删旧包文件。
struct UpdateDownloadCompletedRecord: Codable {
    var sourceURL: String
    var fileName: String
    var savedAt: Date
}

enum UpdateDownloadCompletedStore {
    private static func digest(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    private static func fileURL(for url: URL, in directory: URL) -> URL {
        directory.appending(path: "seal-update-completed-\(digest(url)).json")
    }

    private static func legacyFileURL(in directory: URL) -> URL {
        directory.appending(path: "seal-update-completed.json")
    }

    static func save(_ record: UpdateDownloadCompletedRecord, for url: URL, in directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: fileURL(for: url, in: directory), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load(for url: URL, in directory: URL) -> UpdateDownloadCompletedRecord? {
        if let data = try? Data(contentsOf: fileURL(for: url, in: directory)),
           let record = try? JSONDecoder().decode(UpdateDownloadCompletedRecord.self, from: data) { return record }
        guard let legacy = loadLegacy(in: directory), legacy.sourceURL == url.absoluteString else { return nil }
        return legacy
    }

    static func loadLegacy(in directory: URL) -> UpdateDownloadCompletedRecord? {
        guard let data = try? Data(contentsOf: legacyFileURL(in: directory)) else { return nil }
        return try? JSONDecoder().decode(UpdateDownloadCompletedRecord.self, from: data)
    }

    static func all(in directory: URL) -> [UpdateDownloadCompletedRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return (files.filter { $0.lastPathComponent.hasPrefix("seal-update-completed-") && $0.pathExtension == "json" }
            + [legacyFileURL(in: directory)])
            .compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? JSONDecoder().decode(UpdateDownloadCompletedRecord.self, from: $0) }
            .reduce(into: [String: UpdateDownloadCompletedRecord]()) { $0[$1.sourceURL] = $1 }
            .map(\.value)
    }

    static func clear(for url: URL, in directory: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: url, in: directory))
        if loadLegacy(in: directory)?.sourceURL == url.absoluteString {
            try? FileManager.default.removeItem(at: legacyFileURL(in: directory))
        }
    }
}

// MARK: - SHA256 校验分类（纯函数）

/// 下载文件与 Release `.sha256` 资产的比对结果分类（纯函数，可单测）。
enum UpdateDownloadChecksumPolicy {
    enum Classification: Equatable, Sendable {
        case verified
        case mismatch
        /// 更新清单里的校验值缺失或格式非法：fail closed，不放行安装。
        case checksumUnavailable
    }

    static func classification(expectedChecksumText: String?, actualSHA256: String) -> Classification {
        guard let text = expectedChecksumText,
              let expected = UpdateChecker.expectedSHA256(from: text) else {
            return .checksumUnavailable
        }
        return UpdateChecker.hashMatches(expected: expected, actual: actualSHA256)
            ? .verified
            : .mismatch
    }

    /// 顺延现有 `SEAL-UPDATE-DL-501…505`（UpdateDownloadError）的唯一新码。
    static let failureCode = "SEAL-UPDATE-DL-506"

    static func failure() -> ImportFailure {
        ImportFailure(
            title: "更新包校验失败",
            reason: "下载的更新包与发布方提供的校验值不一致，文件可能已损坏或被替换。",
            recovery: "重新下载更新包",
            code: failureCode,
            condition: .signedArtifactInvalid,
            action: .retry,
            retryDisposition: .manual,
            origin: .fileStore
        )
    }
}

struct SourceDownloadWebResponse: LocalizedError {
    let externalURL: URL?

    var errorDescription: String? {
        externalURL == nil ? "源站暂未返回安装包，请重试。" : "打开下载页，在 Seal 内继续。"
    }
}

struct SourceDownloadPlaceholderResponse: Error {}

struct BackgroundDownloadHTTPFailure: Error {
    let status: Int
}

enum UpdateDownloadError: LocalizedError {
    case busy
    case badHTTPStatus
    case saveFailed
    case insufficientStorage
    case timeout
    case transport(Error)

    var errorDescription: String? {
        switch self {
        case .busy:
            return "已有同类下载正在进行"
        case .badHTTPStatus:
            return "下载失败（服务器响应异常）"
        case .saveFailed:
            return "下载文件保存失败"
        case .insufficientStorage:
            return "设备存储空间不足"
        case .timeout:
            return "网络下载超时，请检查网络后重试"
        case .transport:
            return "网络下载失败，请稍后重试"
        }
    }

    var code: String {
        switch self {
        case .busy, .badHTTPStatus: return "SEAL-UPDATE-DL-501"
        case .saveFailed: return "SEAL-UPDATE-DL-502"
        case .insufficientStorage: return "SEAL-UPDATE-DL-505"
        case .timeout: return "SEAL-UPDATE-DL-504"
        case .transport: return "SEAL-UPDATE-DL-503"
        }
    }
}

/// 一次下载尝试的内部失败载荷：把已映射好的用户错误与续传处置计划一起带回
/// `UpdateIPADownloader.download` 的重试循环，不对外暴露。
private struct UpdateDownloadAttemptFailure: Error {
    let underlying: Error
    let plan: UpdateDownloadResumePolicy.FailurePlan
}

// MARK: - 后台会话控制器

/// 单个下载任务在会话侧的登记状态。全部字段只在控制器的 NSLock 下读写
/// （delegate 回调与调用方并发到达），这是它 `@unchecked Sendable` 的依据。
private final class UpdateDownloadTaskState: @unchecked Sendable {
    let sourceURL: URL
    let destination: URL
    let expectedSize: Int64?
    let attemptKind: UpdateDownloadAttemptKind
    let alreadyRetriedFresh: Bool
    var task: URLSessionDownloadTask?
    var box: ContinuationBox<URL>?
    var coalescer: UpdateDownloadProgressCoalescer?
    var sourceTrace: (@Sendable (String) -> Void)?
    var finishedFileURL: URL?
    var terminalFailure: UpdateDownloadAttemptFailure?
    var delivered = false
    var resumedOffset: Int64 = 0
    var receivedBytesAfterResume: Int64 = 0
    var didResume = false

    init(
        sourceURL: URL,
        destination: URL,
        expectedSize: Int64?,
        attemptKind: UpdateDownloadAttemptKind,
        alreadyRetriedFresh: Bool
    ) {
        self.sourceURL = sourceURL
        self.destination = destination
        self.expectedSize = expectedSize
        self.attemptKind = attemptKind
        self.alreadyRetriedFresh = alreadyRetriedFresh
    }
}

/// 后台 URLSession 的唯一持有者（单例，会话永不 invalidate——后台会话失效会连带
/// 取消系统侧任务；进程重启后用同一 identifier 重建会话即可重新接上）。
///
/// 后台会话不能用前台会话的 async `download(for:delegate:)`：它没有 per-task delegate，
/// 结果只经会话 delegate 的 `didFinishDownloadingTo` / `didCompleteWithError` 交付，
/// 且临时文件必须在 `didFinishDownloadingTo` 返回前同步移走，否则系统会删掉它。
/// 这里用既有 `ContinuationBox` 把 delegate 事件桥回 async 世界（只恢复一次，迟到事件丢弃）。
/// `@unchecked Sendable` 的依据：全部可变状态由 NSLock 保护（静态 handler 另有一把静态锁），
/// `downloadsDirectory` 不可变，`session` 只在 init 里赋值一次且 URLSession 本身线程安全。
private final class UpdateDownloadSessionController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = UpdateDownloadSessionController(channel: .update)
    static let source = UpdateDownloadSessionController(channel: .source)
    static let link = UpdateDownloadSessionController(channel: .link)

    private let channel: UpdateIPADownloader.Channel
    private let downloadsDirectory: URL
    private let lock = NSLock()
    private var states: [Int: UpdateDownloadTaskState] = [:]
    private var sourcePauseRequests: [String: Bool] = [:]
    private var discardedSourceURLs = Set<String>()
    private var session: URLSession!

    private static let backgroundHandlerLock = NSLock()
    nonisolated(unsafe) private static var backgroundCompletionHandlers: [String: () -> Void] = [:]

    static func setBackgroundCompletionHandler(for identifier: String, _ handler: @escaping () -> Void) {
        backgroundHandlerLock.withLock { backgroundCompletionHandlers[identifier] = handler }
    }

    private static func takeBackgroundCompletionHandler(for identifier: String) -> (() -> Void)? {
        backgroundHandlerLock.withLock { backgroundCompletionHandlers.removeValue(forKey: identifier) }
    }

    init(channel: UpdateIPADownloader.Channel) {
        self.channel = channel
        self.downloadsDirectory = channel.directory
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: channel.identifier)
        configuration.waitsForConnectivity = true
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        // Keep source IPA requests independent even when several files come
        // from the same origin. The delegate queue only serializes callbacks.
        if channel == .source {
            configuration.httpMaximumConnectionsPerHost = 6
            // Foundation selects cookies for each request URL and redirect.
            // Use the same store as the source catalog and card redemption.
            configuration.httpCookieStorage = .shared
            configuration.httpShouldSetCookies = true
            configuration.httpCookieAcceptPolicy = .always
        }
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.name = "Seal.UpdateDownloadSession"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
        adoptExistingTasks()
    }

    // MARK: 调用入口

    func download(
        request: URLRequest,
        resumeData: Data?,
        attemptKind: UpdateDownloadAttemptKind,
        alreadyRetriedFresh: Bool,
        expectedSize: Int64?,
        destination: URL,
        sourceTrace: (@Sendable (String) -> Void)?,
        onProgress: @escaping @Sendable (Int64, Int64?) async -> Void
    ) async throws -> URL {
        guard let url = request.url else { throw URLError(.badURL) }
        try Task.checkCancellation()
        guard !lock.withLock({ discardedSourceURLs.contains(url.absoluteString) }) else {
            throw CancellationError()
        }
        // 进程曾被杀、任务在系统侧已完成：delegate 在新进程里已把文件移到记录中的落盘路径，
        // 直接交还那个文件，不再发新请求。
        if let recovered = recoveredFile(for: url) { return recovered }

        // URLSession.getAllTasks 在当前 SDK 只有 completionHandler 形态（无 async 重载，
        // CI run 39871049020 实证），用 continuation 适配；显式标注元素类型避免推断爆炸。
        let existingTasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
        try Task.checkCancellation()
        guard !lock.withLock({ discardedSourceURLs.contains(url.absoluteString) }) else {
            throw CancellationError()
        }
        // Completion can arrive while getAllTasks is awaiting the system.
        if let recovered = recoveredFile(for: url) { return recovered }
        let activeTasks = existingTasks.compactMap { $0 as? URLSessionDownloadTask }.filter {
            $0.state == .running || $0.state == .suspended
        }
        let existingTask = activeTasks.first { ($0.originalRequest?.url ?? $0.currentRequest?.url) == url }
        return try await withCheckedThrowingContinuation { continuation in
            let box = ContinuationBox<URL>(continuation)
            let coalescer = UpdateDownloadProgressCoalescer(onProgress: onProgress)

            if let existingTask {
                attach(box: box, coalescer: coalescer, sourceTrace: sourceTrace, to: existingTask, fallbackURL: url)
                if Task.isCancelled { cancelDownload(for: url) }
                return
            }

            let state = UpdateDownloadTaskState(
                sourceURL: url,
                destination: destination,
                expectedSize: expectedSize,
                attemptKind: attemptKind,
                alreadyRetriedFresh: alreadyRetriedFresh
            )
            state.box = box
            state.coalescer = coalescer
            state.sourceTrace = sourceTrace

            let task: URLSessionDownloadTask
            if let resumeData {
                task = session.downloadTask(withResumeData: resumeData)
            } else {
                task = session.downloadTask(with: request)
            }
            state.task = task

            do {
                try UpdateDownloadPendingStore.save(
                    UpdateDownloadPendingRecord(
                        sourceURL: url.absoluteString, destinationPath: destination.path,
                        expectedSize: expectedSize, isFinished: false,
                        attemptKind: attemptKind, alreadyRetriedFresh: alreadyRetriedFresh
                    ),
                    in: downloadsDirectory
                )
            } catch {
                task.cancel()
                let failure: UpdateDownloadError = UpdateIPADownloader.isStorageFull(error as NSError)
                    ? .insufficientStorage : .saveFailed
                box.resume(throwing: failure)
                return
            }

            let cancelled = Task.isCancelled
            lock.withLock {
                states[task.taskIdentifier] = state
                if !cancelled, sourcePauseRequests[url.absoluteString] != true { task.resume() }
            }
            if cancelled { cancelDownload(for: url) }
        }
    }

    private func recoveredFile(for url: URL) -> URL? {
        guard let record = UpdateDownloadPendingStore.load(for: url, in: downloadsDirectory) else { return nil }
        let file = URL(fileURLWithPath: record.destinationPath).standardizedFileURL
        guard file.deletingLastPathComponent() == downloadsDirectory.standardizedFileURL,
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    func pauseDownload(for url: URL) {
        setSourceDownloadPaused(true, for: url)
    }

    func resumeDownload(for url: URL) {
        setSourceDownloadPaused(false, for: url)
    }

    private func setSourceDownloadPaused(_ paused: Bool, for url: URL) {
        let key = url.absoluteString
        let foundTask = lock.withLock {
            sourcePauseRequests[key] = paused
            guard let task = states.values.first(where: { $0.sourceURL == url })?.task else { return false }
            applySourcePause(paused, to: task)
            return true
        }
        if !foundTask {
            session.getAllTasks { tasks in
                guard let task = tasks.first(where: { ($0.originalRequest?.url ?? $0.currentRequest?.url) == url }) else {
                    return
                }
                self.lock.withLock {
                    // A newer tap may have arrived while the background session was enumerating tasks.
                    guard self.sourcePauseRequests[key] == paused else { return }
                    self.applySourcePause(paused, to: task)
                }
            }
        }
    }

    private func applySourcePause(_ paused: Bool, to task: URLSessionTask) {
        if paused, task.state == .running { task.suspend() }
        if !paused, task.state == .suspended { task.resume() }
    }

    /// 取消指定源地址的任务并保留 URLSession 提供的断点数据；不同应用的下载互不影响。
    func cancelDownload(for url: URL) {
        lock.lock()
        if discardedSourceURLs.contains(url.absoluteString) {
            lock.unlock()
            return
        }
        sourcePauseRequests.removeValue(forKey: url.absoluteString)
        let task = states.values.first(where: { $0.sourceURL == url })?.task
        lock.unlock()
        if let task {
            task.cancel(byProducingResumeData: { _ in })
        } else {
            session.getAllTasks { tasks in
                (tasks.first { ($0.originalRequest?.url ?? $0.currentRequest?.url) == url } as? URLSessionDownloadTask)?
                    .cancel(byProducingResumeData: { _ in })
            }
        }
    }

    func activeDownloadURLs() async -> Set<URL> {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: Set(tasks.compactMap { task in
                    guard task.state == .running || task.state == .suspended else { return nil }
                    return task.originalRequest?.url ?? task.currentRequest?.url
                }))
            }
        }
    }

    func waitForDiscard(for url: URL) async {
        for _ in 0..<100 {
            guard lock.withLock({ discardedSourceURLs.contains(url.absoluteString) }) else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func discardDownload(for url: URL) {
        lock.lock()
        discardedSourceURLs.insert(url.absoluteString)
        sourcePauseRequests.removeValue(forKey: url.absoluteString)
        let knownTask = states.values.first(where: { $0.sourceURL == url })?.task
        lock.unlock()
        clearFiles(for: url)

        if let knownTask {
            knownTask.cancel()
            return
        }
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            guard let task = tasks.first(where: { ($0.originalRequest?.url ?? $0.currentRequest?.url) == url }) as? URLSessionDownloadTask else {
                self.lock.withLock { self.discardedSourceURLs.remove(url.absoluteString) }
                return
            }
            task.cancel()
        }
    }

    private func clearFiles(for url: URL) {
        if let pending = UpdateDownloadPendingStore.load(for: url, in: downloadsDirectory) {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: pending.destinationPath))
        }
        if let completed = UpdateDownloadCompletedStore.load(for: url, in: downloadsDirectory) {
            try? FileManager.default.removeItem(at: downloadsDirectory.appending(path: completed.fileName, directoryHint: .notDirectory))
        }
        UpdateDownloadResumeStore.clear(for: url, in: downloadsDirectory)
        UpdateDownloadPendingStore.clear(for: url, in: downloadsDirectory)
        UpdateDownloadCompletedStore.clear(for: url, in: downloadsDirectory)
    }

    // MARK: 任务接管（进程重启后）

    /// 新进程重建会话后，把系统交还的在途任务重新登记；
    /// 它们的落盘路径以持久化记录为准，没有记录的落到 recovered 路径，文件不丢。
    private func adoptExistingTasks() {
        let records = UpdateDownloadPendingStore.all(in: downloadsDirectory)
        session.getTasksWithCompletionHandler { _, _, downloadTasks in
            for task in downloadTasks where task.state == .running || task.state == .suspended {
                let sourceURL = task.originalRequest?.url
                    ?? task.currentRequest?.url
                    ?? URL(fileURLWithPath: "/")
                let destination: URL
                let matchedRecord = records.first { $0.sourceURL == sourceURL.absoluteString }
                if let matchedRecord {
                    destination = URL(fileURLWithPath: matchedRecord.destinationPath)
                } else {
                    destination = self.downloadsDirectory.appending(
                        path: "seal-update-recovered-\(task.taskIdentifier).ipa"
                    )
                }
                let state = UpdateDownloadTaskState(
                    sourceURL: sourceURL,
                    destination: destination,
                    expectedSize: matchedRecord?.expectedSize,
                    attemptKind: matchedRecord?.attemptKind ?? .fresh,
                    alreadyRetriedFresh: matchedRecord?.alreadyRetriedFresh ?? false
                )
                state.task = task
                self.lock.lock()
                if self.states[task.taskIdentifier] == nil {
                    self.states[task.taskIdentifier] = state
                }
                let key = sourceURL.absoluteString
                if let paused = self.sourcePauseRequests[key] {
                    self.applySourcePause(paused, to: task)
                } else if task.state == .suspended {
                    self.sourcePauseRequests[key] = true
                }
                self.lock.unlock()
            }
        }
    }

    private func attach(
        box: ContinuationBox<URL>,
        coalescer: UpdateDownloadProgressCoalescer,
        sourceTrace: (@Sendable (String) -> Void)?,
        to task: URLSessionDownloadTask,
        fallbackURL: URL
    ) {
        lock.lock()
        var state = states[task.taskIdentifier]
        if state == nil {
            let record = UpdateDownloadPendingStore.load(for: fallbackURL, in: downloadsDirectory)
            let destination = record.map { URL(fileURLWithPath: $0.destinationPath) }
                ?? downloadsDirectory.appending(path: "seal-update-recovered-\(task.taskIdentifier).ipa")
            let created = UpdateDownloadTaskState(
                sourceURL: fallbackURL,
                destination: destination,
                expectedSize: record?.expectedSize,
                attemptKind: record?.attemptKind ?? .fresh,
                alreadyRetriedFresh: record?.alreadyRetriedFresh ?? false
            )
            created.task = task
            states[task.taskIdentifier] = created
            state = created
        }
        guard let state else {
            lock.unlock()
            box.resume(throwing: UpdateDownloadError.transport(URLError(.unknown)))
            return
        }
        let finished = state.finishedFileURL
        let failure = state.terminalFailure
        if finished == nil, failure == nil {
            state.box = box
            state.coalescer = coalescer
            state.sourceTrace = sourceTrace
        }
        lock.unlock()

        if let finished {
            box.resume(returning: finished)
        } else if let failure {
            box.resume(throwing: failure)
        } else {
            lock.withLock {
                applySourcePause(sourcePauseRequests[fallbackURL.absoluteString] == true, to: task)
            }
            let received = task.countOfBytesReceived
            if received > 0 {
                let expected = task.countOfBytesExpectedToReceive
                coalescer.update(received: received, total: state.expectedSize ?? (expected > 0 ? expected : nil))
            }
        }
    }

    private func state(for task: URLSessionTask) -> UpdateDownloadTaskState? {
        lock.lock()
        defer { lock.unlock() }
        if let state = states[task.taskIdentifier] { return state }
        // A cold launch may receive delegate completion before getAllTasks.
        guard let downloadTask = task as? URLSessionDownloadTask,
              let url = downloadTask.originalRequest?.url ?? downloadTask.currentRequest?.url,
              let pending = UpdateDownloadPendingStore.load(for: url, in: downloadsDirectory) else { return nil }
        let state = UpdateDownloadTaskState(
            sourceURL: url, destination: URL(fileURLWithPath: pending.destinationPath),
            expectedSize: pending.expectedSize, attemptKind: pending.attemptKind ?? .fresh,
            alreadyRetriedFresh: pending.alreadyRetriedFresh ?? false
        )
        state.task = downloadTask
        states[task.taskIdentifier] = state
        return state
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didResumeAtOffset fileOffset: Int64,
        expectedTotalBytes: Int64
    ) {
        guard let state = state(for: downloadTask) else { return }
        let offset = max(0, fileOffset)
        lock.lock()
        state.resumedOffset = offset
        state.receivedBytesAfterResume = 0
        state.didResume = true
        let coalescer = state.coalescer
        lock.unlock()

        let responseTotal = expectedTotalBytes > 0 ? expectedTotalBytes : nil
        coalescer?.update(
            received: offset,
            total: state.expectedSize ?? responseTotal
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let state = state(for: downloadTask) else { return }
        // totalBytesExpectedToWrite 在无 Content-Length（跨源重定向后的响应、
        // chunked transfer）时为 -1，不能作为进度分母；总大小仍未知时传 nil，
        // 由 UI 展示已下载字节数，不发假百分比。
        var responseExpected = downloadTask.countOfBytesExpectedToReceive
        if responseExpected <= 0 { responseExpected = totalBytesExpectedToWrite }
        // manifest 的 size 是整份 IPA 的大小；续传响应的 Content-Length 可能只是剩余区间，
        // 不能拿它作整包进度分母，否则 Wi-Fi/蜂窝切换后的 206 会提前显示 100%。
        let total: Int64? = state.expectedSize ?? (responseExpected > 0 ? responseExpected : nil)
        lock.lock()
        let received: Int64
        if state.didResume {
            state.receivedBytesAfterResume += max(0, bytesWritten)
            received = state.resumedOffset + state.receivedBytesAfterResume
        } else {
            received = totalBytesWritten
        }
        let coalescer = state.coalescer
        lock.unlock()
        coalescer?.update(received: received, total: total)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // 后台会话的临时文件在本方法返回后即被系统删除，必须同步移走。
        guard let state = state(for: downloadTask) else { return }

        if lock.withLock({ discardedSourceURLs.contains(state.sourceURL.absoluteString) }) {
            try? FileManager.default.removeItem(at: location)
            try? FileManager.default.removeItem(at: state.destination)
            clearFiles(for: state.sourceURL)
            lock.lock()
            state.delivered = true
            let box = state.box
            lock.unlock()
            box?.resume(throwing: CancellationError())
            return
        }

        if let http = downloadTask.response as? HTTPURLResponse {
            let acceptedStatus = http.statusCode == 200
                || (state.attemptKind == .resumed && http.statusCode == 206)
            let legacyTransfer = channel == .source && AppSourcePackageTransport.isQianxueLegacyFile(state.sourceURL)
            guard acceptedStatus, let responseURL = http.url,
                  AppSourcePackageTransport.allows(responseURL, legacySource: legacyTransfer) else {
                let plan = UpdateDownloadResumePolicy.failurePlan(
                    attempt: state.attemptKind,
                    errorCarriesResumeData: false,
                    alreadyRetriedFresh: state.alreadyRetriedFresh,
                    isCancellation: false
                )
                if plan == .discardResumeDataAndRetryFresh {
                    UpdateDownloadResumeStore.clear(for: state.sourceURL, in: downloadsDirectory)
                }
                deliver(
                    state: state,
                    failure: UpdateDownloadAttemptFailure(
                        underlying: channel == .update || acceptedStatus
                            ? UpdateDownloadError.badHTTPStatus
                            : BackgroundDownloadHTTPFailure(status: http.statusCode),
                        plan: plan
                    )
                )
                return
            }
            if channel == .source, let handle = try? FileHandle(forReadingFrom: location) {
                let prefix = (try? handle.read(upToCount: 512)) ?? Data()
                try? handle.close()
                let kind = AppSourcePackageTransport.classifyFileResponse(prefix, mimeType: http.mimeType)
                let trace = lock.withLock { state.sourceTrace }
                trace?("源文件响应：host=\(http.url?.host ?? "unknown")，HTTP=\(http.statusCode)，类型=\(kind.rawValue)，bytes=\(downloadTask.countOfBytesReceived)")
                if kind == .placeholder {
                    UpdateDownloadResumeStore.clear(for: state.sourceURL, in: downloadsDirectory)
                    deliver(state: state, failure: UpdateDownloadAttemptFailure(
                        underlying: SourceDownloadPlaceholderResponse(), plan: .fail
                    ))
                    return
                }
                if kind == .page {
                    deliver(state: state, failure: UpdateDownloadAttemptFailure(
                        underlying: SourceDownloadWebResponse(
                            externalURL: (AppSourceExternalAction.resolve(responseURL.absoluteString, website: true)
                                ?? AppSourceExternalAction.legacyBrowserDownload(responseURL.absoluteString, relativeTo: nil))?.url
                        ),
                        plan: .fail
                    ))
                    return
                }
            }
            let expectedLength = http.value(forHTTPHeaderField: "Content-Encoding") == nil
                ? http.expectedContentLength : -1
            let completedSize = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            let completeLength = http.statusCode == 206
                ? http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) } ?? -1
                : expectedLength
            if completeLength > 0, completedSize != completeLength {
                deliver(state: state, failure: UpdateDownloadAttemptFailure(
                    underlying: UpdateDownloadError.transport(URLError(.networkConnectionLost)),
                    plan: .fail
                ))
                return
            }
        } else {
            deliver(state: state, failure: UpdateDownloadAttemptFailure(underlying: UpdateDownloadError.badHTTPStatus, plan: .fail))
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: state.destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: state.destination.path) {
                try FileManager.default.removeItem(at: state.destination)
            }
            try FileManager.default.moveItem(at: location, to: state.destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: state.destination.path)
        } catch let error as NSError where UpdateIPADownloader.isStorageFull(error) {
            deliver(
                state: state,
                failure: UpdateDownloadAttemptFailure(
                    underlying: UpdateDownloadError.insufficientStorage,
                    plan: .fail
                )
            )
            return
        } catch {
            deliver(
                state: state,
                failure: UpdateDownloadAttemptFailure(
                    underlying: UpdateDownloadError.saveFailed,
                    plan: .fail
                )
            )
            return
        }

        // 先落记录再恢复 continuation：进程若在此后立刻被杀，新进程能靠记录找回文件。
        try? UpdateDownloadPendingStore.save(
            UpdateDownloadPendingRecord(
                sourceURL: state.sourceURL.absoluteString,
                destinationPath: state.destination.path,
                expectedSize: state.expectedSize,
                isFinished: true,
                attemptKind: state.attemptKind,
                alreadyRetriedFresh: state.alreadyRetriedFresh
            ),
            in: downloadsDirectory
        )
        UpdateDownloadResumeStore.clear(for: state.sourceURL, in: downloadsDirectory)
        let bytesOnDisk = (try? state.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        lock.lock()
        let coalescer = state.coalescer
        state.finishedFileURL = state.destination
        let box = state.box
        let shouldDeliver = state.delivered == false
        state.delivered = true
        lock.unlock()
        coalescer?.finish(received: bytesOnDisk ?? downloadTask.countOfBytesReceived,
                          total: bytesOnDisk ?? state.expectedSize)
        if shouldDeliver { box?.resume(returning: state.destination) }
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard channel == .source, let state = state(for: task),
              let trace = lock.withLock({ state.sourceTrace }) else { return }
        let hops = metrics.transactionMetrics.prefix(8).map { transaction in
            let host = transaction.request.url?.host ?? "unknown"
            let status = (transaction.response as? HTTPURLResponse)?.statusCode ?? 0
            return "\(host)(\(status))"
        }
        trace("源文件请求链：跳转=\(metrics.redirectCount)，\(hops.joined(separator: " → "))")
    }


    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let state = state(for: task) else { return }

        lock.lock()
        let alreadyDelivered = state.delivered
        let wasDiscarded = discardedSourceURLs.contains(state.sourceURL.absoluteString)
        states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        if wasDiscarded {
            clearFiles(for: state.sourceURL)
            lock.withLock { discardedSourceURLs.remove(state.sourceURL.absoluteString) }
            if alreadyDelivered == false { state.box?.resume(throwing: CancellationError()) }
            return
        }
        // error == nil 的完成已由 didFinishDownloadingTo 交付，这里只收尾；
        // 若没等到 didFinish 就无错完成（异常路径），也要交付失败避免调用方永久挂起。
        guard let error else {
            if alreadyDelivered == false {
                clearPending(for: state)
                deliver(
                    state: state,
                    failure: UpdateDownloadAttemptFailure(
                        underlying: UpdateDownloadError.transport(URLError(.badServerResponse)),
                        plan: .fail
                    )
                )
            }
            return
        }
        if alreadyDelivered { return }

        let nsError = error as NSError
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let isCancellation = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        let plan = UpdateDownloadResumePolicy.failurePlan(
            attempt: state.attemptKind,
            errorCarriesResumeData: resumeData != nil,
            alreadyRetriedFresh: state.alreadyRetriedFresh,
            isCancellation: isCancellation
        )
        switch plan {
        case .persistResumeDataAndFail:
            if let resumeData {
                UpdateDownloadResumeStore.save(resumeData, for: state.sourceURL, in: downloadsDirectory)
            }
        case .discardResumeDataAndRetryFresh:
            UpdateDownloadResumeStore.clear(for: state.sourceURL, in: downloadsDirectory)
        case .fail:
            break
        }
        if isCancellation || !UpdateIPADownloader.isTransientNetworkFailure(error) {
            clearPending(for: state)
        }

        let underlying: Error
        if isCancellation {
            underlying = CancellationError()
        } else if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorTimedOut {
            underlying = UpdateDownloadError.timeout
        } else {
            underlying = UpdateDownloadError.transport(error)
        }
        deliver(
            state: state,
            failure: UpdateDownloadAttemptFailure(underlying: underlying, plan: plan)
        )
    }

    // MARK: URLSessionDelegate

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        let pending = states.values.filter { $0.delivered == false }
        for state in pending { state.delivered = true }
        lock.unlock()
        for state in pending {
            state.box?.resume(
                throwing: UpdateDownloadAttemptFailure(
                    underlying: UpdateDownloadError.transport(error ?? URLError(.unknown)),
                    plan: .fail
                )
            )
        }
    }

    /// 后台事件全部交付完毕：调用系统给的 completion handler（在主队列），
    /// 否则系统会推迟下一次后台唤醒。handler 由 AppDelegate 转发点存入。
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let handler = Self.takeBackgroundCompletionHandler(for: channel.identifier) else { return }
        DispatchQueue.main.async { handler() }
    }

    private func clearPending(for state: UpdateDownloadTaskState) {
        guard UpdateDownloadPendingStore.load(for: state.sourceURL, in: downloadsDirectory)?.destinationPath == state.destination.path else { return }
        UpdateDownloadPendingStore.clear(for: state.sourceURL, in: downloadsDirectory)
    }

    private func deliver(state: UpdateDownloadTaskState, failure: UpdateDownloadAttemptFailure) {
        if !UpdateIPADownloader.isTransientNetworkFailure(failure.underlying) {
            clearPending(for: state)
        }
        lock.lock()
        if state.terminalFailure == nil { state.terminalFailure = failure }
        let box = state.box
        let shouldDeliver = state.delivered == false
        state.delivered = true
        lock.unlock()
        // 失败终态由 UI 切到失败阶段表达，这里不再补发进度（补发 0 会把进度条打回起点）。
        if shouldDeliver { box?.resume(throwing: failure) }
    }
}
