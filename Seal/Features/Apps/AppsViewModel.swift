import Combine
import CryptoKit
import Darwin
import os
import Foundation
import ImageIO
import Network
import UIKit
import ZIPFoundation
@preconcurrency import Minimuxer
import StikJIT

/// Supplies the complete, verified image set used by the precompiled StikJIT framework.
private enum SealDeveloperImageDownload {
    private static let repository = "doronz88/DeveloperDiskImage"
    private static let revision = "a9ae4c1c47105d195d860badf04c0e2a835b99d8"

    private static let usesCryptex: Bool = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4)
    }()

    private struct Asset: Sendable {
        let url: URL
        let size: Int
        let checksum: String

        init(_ path: String, _ size: Int, _ checksum: String) {
            self.url = URL(fileURLWithPath: path)
            self.size = size
            self.checksum = checksum
        }

        func matches(_ file: URL) -> Bool {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, values.fileSize == size,
                  let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            var hash = SHA256()
            do {
                while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    hash.update(data: chunk)
                }
            } catch {
                return false
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            return actual == checksum
        }
    }

    private static func assets(at paths: DDIPaths) -> [Asset] {
        if usesCryptex {
            return [
                Asset(paths.manifestPath, 804_097, "537391eb2f37e604fc693f422c1568af97220067853e663391ba3e8258569d6e"),
                Asset(paths.imagePath, 17_239_040, "500d4139f7963650e6c796d950267ed38909e7d183ad26bba073257529bfe173"),
                Asset(paths.trustcachePath, 1_851, "2719aa3f1c99245432512116fb8a56d55ec224c706e545772d4c17c1233ac475"),
                Asset(paths.cryptexInfoPath, 428, "0180ee20ce5daa7978fe38f24c742361726789ea6af82c3c1d2afc480734a531"),
                Asset(paths.rootHashPath, 229, "5f3281961396be5fe008e11641ffc25c7db24c11d3789ff0c4ff0fa6d47b94ca")
            ]
        }
        return [
            Asset(paths.manifestPath, 800_656, "3c4eee2be4a0a853044dc32dbbd62699302b1dfd317aaf4f1cf36368b7639bb0"),
            Asset(paths.imagePath, 17_084_416, "0de55b0ccde9d5790c9c9f4e1a413225443fce7ea75acb503aca11e7d8156646"),
            Asset(paths.trustcachePath, 1_851, "f0fb56da2829f69b8aae113584349635738e68d77c82a726ed72040890f16bf4")
        ]
    }

    static func prepare(_ paths: DDIPaths, progress: JITScriptProgressCollector) throws {
        let missing = assets(at: paths).filter { !$0.matches($0.url) }
        if !missing.isEmpty {
            let variant = usesCryptex ? "Cryptex" : "Personalized"
            let folder = "PersonalizedImages/Xcode_iOS_DDI_\(variant)"
            var sources = [
                URL(string: "https://cdn.jsdmirror.com/gh/\(repository)@\(revision)/\(folder)")!,
                URL(string: "https://cdn.jsdelivr.net/gh/\(repository)@\(revision)/\(folder)")!,
                URL(string: "https://raw.githubusercontent.com/\(repository)/\(revision)/\(folder)")!
            ]
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.timeoutIntervalForResource = 45
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }

            progress.record("正在下载并验证开发者镜像")
            for asset in missing {
                try progress.checkYield()
                let source = try download(asset, sources: sources, session: session, progress: progress)
                if source != sources[0] {
                    progress.record("已切换开发者镜像下载源")
                    sources.removeAll { $0 == source }
                    sources.insert(source, at: 0)
                }
            }
        }
        if !usesCryptex {
            let fm = FileManager.default
            for path in [paths.cryptexInfoPath, paths.rootHashPath] where fm.fileExists(atPath: path) {
                try fm.removeItem(atPath: path)
            }
        }
    }

    private static func download(
        _ asset: Asset, sources: [URL], session: URLSession, progress: JITScriptProgressCollector
    ) throws -> URL {
        let name = asset.url.lastPathComponent
        let fm = FileManager.default
        let directory = asset.url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var failures: [String] = []
        for source in sources {
            try progress.checkYield()
            let url = source.appendingPathComponent(name)
            let staging = directory.appendingPathComponent(".ddi-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            let result = OSAllocatedUnfairLock(initialState: Optional<String>.none)
            let completed = DispatchSemaphore(value: 0)
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let task = session.downloadTask(with: request) { temporary, response, error in
                defer { completed.signal() }

                if let error {
                    let failure = error as NSError
                    result.withLock { $0 = "\(failure.domain) \(failure.code)" }
                    return
                }
                guard let http = response as? HTTPURLResponse, let temporary else {
                    result.withLock { $0 = "无有效下载响应" }
                    return
                }
                guard http.statusCode == 200 || http.statusCode == 206 else {
                    result.withLock { $0 = "HTTP \(http.statusCode)" }
                    return
                }
                guard asset.matches(temporary) else {
                    result.withLock { $0 = "镜像大小或 SHA-256 校验失败" }
                    return
                }
                do {
                    try FileManager.default.moveItem(at: temporary, to: staging)
                } catch {
                    let failure = error as NSError
                    result.withLock { $0 = "\(failure.domain) \(failure.code)" }
                }
            }
            task.resume()
            while completed.wait(timeout: .now() + 0.25) == .timedOut {
                do { try progress.checkYield() }
                catch {
                    task.cancel()
                    completed.wait()
                    throw error
                }
            }
            try progress.checkYield()
            if let error = result.withLock({ $0 }) {
                failures.append("\(url.host ?? "") \(error)")
                continue
            }
            guard Darwin.rename(staging.path, asset.url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return source
        }
        throw StikJITError.ddiDownload("\(name) · " + failures.joined(separator: " | "))
    }
}

enum BackgroundRenewalAdmission: Equatable, Sendable {
    case accepted
    case busy(String)
    case notReady
}

struct IPAPluginPlanSnapshot: Sendable {
    let libraries: [IPAPluginLibrary]
    let plan: IPAPluginPlan
    let oldDraft: Bool
}

/// 收集 StikJIT 脚本的进度输出，作为「JIT 协议是否真的跑到 detach」的日志证据。
/// 脚本输出是英文，这里只保留关键节点并转成中文，未知行直接丢弃。
private final class JITScriptProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    private var scriptStarted = false

    private var yieldRequested = false
    private var deviceActionStarted = false

    func requestYield() -> Bool {
        lock.withLock {
            guard !deviceActionStarted else { return false }
            yieldRequested = true
            return true
        }
    }

    func checkYield() throws {
        if lock.withLock({ yieldRequested }) { throw Self.yieldFailure }
    }

    func beginDeviceAction() throws {
        try lock.withLock {
            guard !yieldRequested else { throw Self.yieldFailure }
            deviceActionStarted = true
        }
    }

    static let yieldFailure = ImportFailure(
        title: "JIT 已让位",
        reason: "设备连接已让给签名、续签或安装。",
        recovery: "操作完成后可重新启用 JIT。",
        code: "SEAL-JIT-025"
    )

    func append(_ line: String) {
        guard let localized = Self.localize(line) else { return }
        record(localized, startsScript: localized == "脚本开始附加目标进程" || localized == "设备已确认附加目标进程")
    }

    func record(_ stage: String, startsScript: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        scriptStarted = scriptStarted || startsScript
        guard storage.last != stage else { return }
        storage.append(stage)
        if storage.count > 120 { storage.removeFirst(storage.count - 120) }
    }

    var hasStartedScript: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scriptStarted
    }

    func recordPreparation(_ stage: StikJIT.PreparationStage) {
        switch stage {
        case .checkingReachability: record("检测设备端点")
        case .checkingDDI: record("检查开发者镜像")
        case .downloadingDDI: record("下载开发者镜像")
        case .mountingDDI: record("挂载开发者镜像")
        case .verifyingDDI: record("核对开发者镜像")
        case .ready: record("调试环境准备完成")
        @unknown default: break
        }
    }

    /// 末尾几行，用来判断脚本停在哪一步。
    func tail(_ count: Int = 4) -> String {
        lock.lock()
        defer { lock.unlock() }
        return storage.suffix(count).joined(separator: " | ")
    }

    private static func localize(_ line: String) -> String? {
        let lower = line.lowercased()
        if lower.hasPrefix("seal jit attach confirmed") { return "设备已确认附加目标进程" }
        if lower.hasPrefix("seal jit detach confirmed") { return "设备已确认解除调试" }
        if lower.hasPrefix("seal jit first stop reply:") { return "首次调试停止响应：\(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "未知")" }
        if lower.hasPrefix("seal jit queried stop reply:") { return "补读调试停止响应：\(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "未知")" }
        if lower.hasPrefix("seal jit cleanup detach:") { return "脚本异常后的解除调试响应：\(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "未知")" }
        if lower.contains("jit script finished") { return "脚本已完成并断开调试" }
        if lower.contains("running "), lower.contains(" against pid") { return "脚本开始附加目标进程" }
        if lower.contains("attach_response") { return "附加目标进程已返回" }
        if lower.contains("detachresponse") { return "已断开调试连接" }
        if lower.contains("handling signal") { return "处理调试信号" }
        if lower.contains("brk immediate") { return "命中断点" }
        if lower.contains("instruction at pc") { return "读取断点指令" }
        if lower.contains("skipping") { return "跳过未识别断点" }
        if lower.contains("script failed:") || lower.contains("failed") || lower.contains("error") {
            let detail = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard detail.isEmpty == false else { return "脚本报告错误" }
            return String(detail.prefix(320))
        }
        return nil
    }
}

@MainActor
final class AppsViewModel: ObservableObject {
    struct BatchCertificateRecovery: Identifiable, Equatable {
        let appID: UUID
        let accountID: UUID
        let isSeal: Bool
        var id: UUID { appID }
    }
    enum Phase: Equatable {
        case idle
        case preparing
        case committing
    }

    enum AppListLoadState: Equatable {
        case loading
        case loaded
        case failed
    }

    enum SigningChannelStatus: Equatable {
        case idle
        case connecting
        case ready
        case unavailable
    }

    @Published private(set) var apps: [AppRecord] {
        didSet {
            cachedUnsignedApps = nil
            cachedInstalledApps = nil
        }
    }
    private var cachedUnsignedApps: [AppRecord]?
    private var cachedInstalledApps: [AppRecord]?
    private struct PluginPlanRequest {
        let id: UUID
        let package: URL
        let task: Task<IPAPluginPlanSnapshot, Error>
    }
    private var pluginPlanRequests: [UUID: PluginPlanRequest] = [:]
    private var pluginPlanCache: [UUID: (package: URL, snapshot: IPAPluginPlanSnapshot)] = [:]
    @Published private(set) var importedCertificateExpiryFallbacks: [UUID: Date] = [:]
    private var importedCertificateExpiryGeneration = 0
    @Published private(set) var lastImportedAppID: UUID?
    @Published private(set) var appListLoadState: AppListLoadState = .loading
    @Published private(set) var accounts: [AppleAccountRecord]
    @Published private(set) var fullAccountEmails: [UUID: String] = [:]
    /// 每个**已安装**应用的「本机是否持有当前证书私钥」（界面在「证书序列号」行下面用）。
    /// 与 `fullAccountEmails` 在**同一批** Keychain 读取里算出，不额外读一次钥匙串。
    ///
    /// ⚠️ **它必须跟着 `apps` 走**：这个状态的输入是「记录里的 `certificateSerialNumber`」，
    /// 而续签 / 自替换结算会改掉那个字段。只在这里算一次（旧实现只写在 `load()` 的后台任务里）
    /// 会出现**文案与颜色不同帧**：详情页的颜色读的是当前记录、已经变了，
    /// 而「需重新签名」文案读的是这份快照、还停在旧序列号上，要等下一次 `load()` 才消失
    ///（2026-10-08 真机：重新续签 + 安装替换 Seal 后正是这个现象）。
    /// ⇒ 非初始化路径上任何写入 `apps` 的地方都必须紧接着异步刷新派生状态；P12 解析在后台完成。
    @Published private(set) var localCertificateAvailabilityByAppID:
        [UUID: ProfileOnlyRenewalPolicy.LocalCertificateAvailability] = [:]
    /// 一次 Keychain 读取的结果（与 `fullAccountEmails` 同批）。
    /// 存下来是为了让上面那份派生状态能在**记录变化时**就地重算 —— 不必再读一次钥匙串。
    private var accountSecrets: [UUID: AccountSecret] = [:]
    private var certificateAvailabilityGeneration = 0
    private var selfRecordSnapshotGeneration = 0
    @Published private(set) var activeAccountID: UUID?
    @Published private(set) var iconData: [UUID: Data]
    /// 解码后的图标缓存（性能优化 2026-10-04）：`UIImage(data:)` 的 PNG/JPEG 解码
    /// 在列表滚动时重复触发，这里按 App ID 缓存解码结果。
    /// 硬上限 10 张：NSCache 的 totalCostLimit 必须传 cost 才生效，这里手动控制。
    private let decodedIconCache = NSCache<NSString, UIImage>()
    private var decodedIconOrder: [NSString] = []
    private let decodedIconMaxCount = 24

    /// 问题22修复：内存警告观察者 token，deinit 时移除，避免观察者泄漏。
    /// nonisolated(unsafe)：NotificationCenter 的 add/removeObserver 线程安全；
    /// deinit 是非隔离上下文，不能直接访问 @MainActor 隔离属性。
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    /// 账号重新验证成功观察者 token，同上，deinit 时移除。
    nonisolated(unsafe) private var accountReverifiedObserver: NSObjectProtocol?

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = accountReverifiedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 取指定 App 的解码后图标（走 NSCache，未命中时解码并缓存）。
    /// 超过限额时移除最久未使用的图标。
    func decodedIcon(for appID: UUID) -> UIImage? {
        let key = appID.uuidString as NSString
        if let cached = decodedIconCache.object(forKey: key) {
            // 问题24修复：LRU，命中时把 key 移到末尾，避免常用图标被误删
            if let idx = decodedIconOrder.firstIndex(of: key) {
                decodedIconOrder.remove(at: idx)
                decodedIconOrder.append(key)
            }
            return cached
        }
        guard let data = iconData[appID], let image = Self.makeIconThumbnail(data, pixelSize: 288) else { return nil }
        storeDecodedIcon(image, key: key)
        return image
    }

    func loadListIcon(for appID: UUID, data: Data) async -> UIImage? {
        let key = appID.uuidString as NSString
        if let cached = decodedIconCache.object(forKey: key) { return cached }
        let image = await Task.detached(priority: .utility) {
            Self.makeIconThumbnail(data, pixelSize: 288)
        }.value
        guard !Task.isCancelled, iconData[appID] == data, let image else { return nil }
        storeDecodedIcon(image, key: key)
        return image
    }

    private func storeDecodedIcon(_ image: UIImage, key: NSString) {
        if decodedIconOrder.count >= decodedIconMaxCount,
           let oldest = decodedIconOrder.first {
            decodedIconCache.removeObject(forKey: oldest)
            decodedIconOrder.removeFirst()
        }
        // 问题11修复：totalCostLimit 只有传 cost 才生效，按 RGBA 估算内存占用
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        decodedIconCache.setObject(image, forKey: key, cost: cost)
        if !decodedIconOrder.contains(key) {
            decodedIconOrder.append(key)
        }
    }

    nonisolated static func makeIconThumbnail(_ data: Data, pixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            .map { UIImage(cgImage: $0) }
    }

    /// 图标数据更新时同步失效解码缓存。
    func invalidateDecodedIcon(for appID: UUID) {
        let key = appID.uuidString as NSString
        decodedIconCache.removeObject(forKey: key)
        decodedIconOrder.removeAll { $0 == key }
    }

    /// 清空解码缓存（同时清顺序表）。
    private func clearDecodedIconCache() {
        decodedIconCache.removeAllObjects()
        decodedIconOrder.removeAll()
    }
    @Published private(set) var phase: Phase
    @Published var isImporterPresented = false
    @Published var isImportSheetPresented: Bool
    @Published private(set) var sheetDraft: ImportDraft?
    @Published private(set) var sheetFailure: ImportFailure?
    /// 导入时用户选的自定义图标：record 建好后应用（.completed 里）。
    @Published var pendingImportIconData: Data?
    private var didSelectImportIcon = false

    func selectImportIcon(_ data: Data?) {
        pendingImportIconData = data
        didSelectImportIcon = true
    }
    /// 导入时用户改的自定义名称：record 建好后应用（.completed 里）。
    @Published var pendingImportDisplayName: String?
    /// 已安装包再导入时的系统弹窗（不走抽屉）：非空 ⇒ 显示"已安装"弹窗。
    @Published var alreadyInstalledDraft: ImportDraft?
    /// 导入的 IPA 与某条**已安装**记录同身份时的覆盖更新候选（见 `ImportReplacementPolicy`）。
    /// 非空 ⇒ 导入确认页给用户「覆盖更新 / 多开」的选择，而不是直接入库。
    @Published private(set) var importReplacementCandidate: AppRecord?
    @Published var alertFailure: ImportFailure?
    @Published var accountSelectionApp: AppRecord?
    @Published var selectedOperationApp: AppRecord?
    @Published var signingSession: SigningSession?
    private var isSigningCancellationDismissing = false
    private var isBatchCancellationDismissing = false
    private enum BatchRestartRequest {
        case all
        case selected([UUID])
    }
    @Published private var pendingBatchRestart: BatchRestartRequest?
    @Published private(set) var isLaunchingRenewalShortcut = false
    private var isRunningLocalCellularShortcut = false
    @Published private(set) var isUpdateProtectedWorkActive = false
    @Published var showsRenewalShortcutSetup = false
    private var renewalShortcutHandoff: RenewalShortcutHandoff?
    // Keep the narrow selection across a process restart between shortcut actions.
    private static let inspectedRenewalKey = "seal.renewal.inspectedSelection"
    private var renewalShortcutTimeout: Task<Void, Never>?
    private enum CellularHandoffEvent: Sendable {
        case accepted, unavailable, shortcutStopped, vpnStepError, routeUnavailable
    }

    private struct CellularInstallationHandoff {
        let id: UUID
        let appID: UUID
        let startedAt: Date
        let readiness: AsyncStream<CellularHandoffEvent>.Continuation
        let installationBundleID: String?
        var accepted = false
        var finished = false
        var returned = false
    }
    private var installationVPN: InstallationVPNRun?
    var requiresWiFiVPNReconnect: Bool { wifiVPNRequest != nil }
    private var wifiVPNRequest: (id: UUID, result: AsyncStream<Bool>.Continuation)?
    private var cellularInstallationHandoff: CellularInstallationHandoff?
    private struct CellularInstallationReceipt: Codable {
        let id: UUID
        let appID: UUID
        let startedAt: Date
        var askedToPauseCellular = false
        // Optional for receipts saved by older builds. An issued request alone
        // never authorizes switching data on in a later shortcut.
        var pauseConfirmed: Bool? = nil
        var artifactSHA256: String? = nil
        var recoveryFinished: Bool? = nil
    }
    private var recoveringCellularInstallationID: UUID?
    private var recoveringCellularInstallationTask: Task<Void, Never>?
    private var cellularInstallationReceiptURL: URL {
        URL.applicationSupportDirectory.appending(path: "Seal/CellularInstallation.json")
    }

    private func readCellularInstallationReceipt(allowExpired: Bool = false) -> CellularInstallationReceipt? {
        guard let data = try? Data(contentsOf: cellularInstallationReceiptURL),
              let receipt = try? JSONDecoder().decode(CellularInstallationReceipt.self, from: data),
              allowExpired || Date().timeIntervalSince(receipt.startedAt) < 15 * 60 else { return nil }
        return receipt
    }

    private func saveCellularInstallationReceipt(_ receipt: CellularInstallationReceipt) throws {
        let url = cellularInstallationReceiptURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func clearCellularInstallationReceipt(id: UUID) {
        guard readCellularInstallationReceipt(allowExpired: true)?.id == id else { return }
        try? FileManager.default.removeItem(at: cellularInstallationReceiptURL)
    }

    var isBatchRestartQueued: Bool { pendingBatchRestart != nil }
    @Published var batchRefreshSession: BatchRefreshSession? {
        didSet {
            guard let waiter = waitingWiFiShortcut, let session = batchRefreshSession,
                  session.id == waiter.roundID,
                  session.succeeded != oldValue?.succeeded || session.total != oldValue?.total else { return }
            waiter.events.yield(())
        }
    }
    private var waitingWiFiShortcut: (
        roundID: UUID, result: BatchRefreshResult?, events: AsyncStream<Void>.Continuation,
        connectionFailure: ImportFailure?
    )?
    var cellularShortcutRetries = CellularShortcutRetries()
    /// 后台快捷指令也会建立批量会话以汇总结果，但它不能自动抢占前台抽屉。
    @Published private(set) var isBatchRefreshSheetPresented = false
    /// 持久化批量结果「已登记待呈现」：后台进程与启动 `load()` 只登记到这里，
    /// 绝不直接置 `isBatchRefreshSheetPresented`（判据见 `BatchResultRestorePolicy`）。
    /// 呈现层看到它翻 true 后，在宿主就绪且 App active 时发起一次经授权的恢复；
    /// 结果抽屉被用户关闭、载荷被清除后才回到 false —— 关闭后才算已消费。
    @Published private(set) var hasPendingBatchResultAwaitingPresentation = false
    /// 一次性呈现授权：只有 `presentSettledBackgroundBatchResultIfNeeded` 在调用
    /// 恢复前置位、恢复返回时清位。`load()` / 队列恢复 / 复查轮询都拿不到授权，
    /// 只能登记待呈现，或原地更新已经在本进程呈现过的会话内容。
    private var batchResultPresentationAuthorized = false
    /// 最近一次登记的待呈现载荷指纹 —— 识别「已登记的载荷在本进程内被结算改写」。
    private var registeredPendingBatchResultFingerprint: String?
    private var pendingBatchResultRegistrationRecheckTask: Task<Void, Never>?
    struct PickedImportProgress: Equatable {
        let position: Int
        let total: Int
        let filename: String
    }

    @Published private(set) var pickedImportProgress: PickedImportProgress?
    @Published private(set) var linkImportProgress: AppSourceDownloadProgress?
    private var didTryRestoringLinkedIPA = false
    var hasImportTransfer: Bool { pickedImportProgress != nil || linkImportProgress != nil }

    private var pickedImportURLs: ArraySlice<URL> = []
    private var currentPickedImportURL: URL?
    private var onPickedImportCommitted: ((URL) -> Void)?
    private var pickedImportCount = 0
    private var pickedImportFailures: [String] = []
    private var advancingPickedImports = false
    private var isPickedImportSheetVisible = false

    @Published private(set) var importCompletionCount = 0
    @Published private(set) var lastImportCompletedInstalledApp = false
    @Published var shouldOpenSettings = false
    /// 被双重认证中断的签名自动续跑时置位，`RootTabView` 据此切回「应用」页。
    @Published var shouldOpenApps = false
    @Published var requestedSettingsRoute: SettingsRoute?
    var isSigningDeviceRecoveryPresented = false
    @Published private(set) var signingChannelStatus: SigningChannelStatus = .idle
    @Published private(set) var installingCachedPackageAppID: UUID?
    private var installedAppRefreshPendingAfterOperation = false
    private var pendingInventoryPull = false
    private var lastInventoryPathUsedWiFi: Bool?
    private var pendingWiFiVerification = false
    private var inventoryGraceTask: Task<Void, Never>?
    private var installedRecordRecoveryPendingAfterOperation = false
    private var pendingNativeInstallRecoveryTask: Task<Void, Never>?
    private var installedRecordRecoveryRetryArmed = false
    /// 设备完整清单不可用后的冷却时间，避免「失败 → 立即重排 → 再失败」的紧循环。
    private var lastDeviceInventoryFailureAt: Date?
    private static let observedInstallMarkersKey = "seal.installedApp.observedMarkers.v1"
    private static let deviceInventoryFailureCooldown: TimeInterval = 20
    /// 账号重新验证后，本机清单不可用时仍必须继续通过配对设备恢复记录。
    private var installedRecordRecoveryRequiresDeviceFallback = false
    private var installedAppRefreshInProgressCount = 0

    private let workflow: ImportWorkflow?
    private let appStore: (any AppStore)?
    private let fileStore: AppFileStore?
    private let accountRepository: (any AccountRepository)?
    private let pairingStore: PairingStore?
    private let keychain: KeychainVault?
    private let signingCoordinator: SigningCoordinator?
    private let installChannel: (any InstallChannel)?
    private let renewalCoordinator: RenewalCoordinator?
    private let logStore: SealLogStore?
    /// 液态玻璃诊断进主日志用（服务层不持有日志存储，由列表页传入）。
    var glassLogStore: SealLogStore? { logStore }
    private let signingHistoryStore: SigningHistoryStore?
    private let notificationScheduler: ExpiryNotificationScheduler?
    private let notificationPreferences: NotificationPreferences?
    private let backgroundRenewalNotifier: BackgroundRenewalNotifier?
    /// 任务/操作租约变化时通知容器，容器据此按需开关后台保活。
    var onBackgroundWorkActivityChanged: ((Bool) -> Void)?
    private let signingPreferenceStore: SigningPreferenceStore?
    private let operationCoordinator: OperationCoordinator?
    private let installedAppScanner: (any InstalledAppScanning)?
    private let maintenanceJob: AppMaintenanceJob?
    /// Seal 自替换事务未完成时，必须保留供新进程接手的 Signed.ipa。
    private let selfReplacementTransactionStore: SelfReplacementTransactionStore?
    private let installRecoveryJournal: InstallRecoveryJournalStore?
    private var publicOTAReturnHomeTask: Task<Void, Never>?
    private var localOTAReconciliationTask: Task<Void, Never>?
    private var automaticStorageTask: Task<Void, Never>?
    private var installedRecordRecoveryTask: Task<Void, Never>?
    private var groupResponse: (sessionID: UUID, result: AsyncStream<CertificateAppGroups.Choices>.Continuation)?
    private var signingTask: Task<Void, Never>? {
        didSet { refreshBackgroundWorkActivity() }
    }
    private var cachedPackageInstallTask: Task<Bool, Never>? {
        didSet { refreshBackgroundWorkActivity() }
    }
    private var batchRefreshTask: Task<Void, Never>? {
        didSet {
            refreshBackgroundWorkActivity()
            waitingWiFiShortcut?.events.yield(())
        }
    }
    private var channelTask: Task<Bool, Never>?
    private var channelPrewarmTask: Task<Bool, Never>?
    private var deviceChannelPathMonitor: NWPathMonitor?
    private var deviceChannelPathSignature: String?
    private var isApplicationForeground = false
    private var hasRecoveredCertificateInstallIdentity = false
    private var isResumingDeferredCertificateInstall = false
    /// 「这一轮批量续签是**快捷指令在后台**点火的」—— 请求级瞬态标记。
    ///
    /// 🔴 用途只有一个：决定批量收尾时要不要发系统通知。用户明确要求
    /// **「只有快捷指令续签成功才通知，Seal 内手动续签不通知」**。
    ///
    /// 🔴 必须在 `runBatchRefresh` **入口处**（任何 `guard` / `throw` 之前）消费并清位 ——
    /// 那里就是「一轮」的起点。放到拿到 `result` 之后清位是错的：协调器缺失、任务取消或
    /// `refreshAll` 抛错都可能不产生 `result`，
    /// 标记会**跨轮存活** ⇒ 用户先跑一次失败的快捷指令、再手动点「续签全部」时
    /// 就会收到一条本不该有的通知（用户明确要求手动续签不通知）。
    private var backgroundTriggerRequested = false
    /// 后台的全量续签通过这个瞬态标记
    /// 告知入口不要展示 sheet，绝不绕过它的单飞/队列保护。
    private var backgroundBatchPresentationRequested = false
    private var backgroundTriggerAdmissionPending = false {
        didSet {
            refreshBackgroundWorkActivity()
            waitingWiFiShortcut?.events.yield(())
        }
    }
    /// 后台批次只持久化结果；用户回到 Seal 后再恢复为结果抽屉。
    private var isBackgroundBatchRefresh = false
    /// 用户选定证书并确认后，因证书被撤而失效、待自动重签的已装 App。
    /// 仅本次签名重试成功后才会消费；重试失败时清空并提示手动续签。
    /// 证书轮换**子流程**自己的阶段簿记 —— 它**不写进父会话**（判据见
    /// `SigningStageAttribution`），所以父会话的 `InstallStageTimeline` 不能给它当闸门。
    ///
    /// 子流程重签的是**另一个** App（通常是 Seal 自己），它的阶段只用于两件事：
    /// ① 留痕（`SEAL-STAGE-001`）；② 触发 Seal 自替换的「回主屏」。
    /// 后者必须在 `.installing` 上**只触发一次**，而同一个阶段会被重复推送
    /// ⇒ 这里单独记「同一个子流程 App 上一次推进到哪个阶段」。
    /// 每次 `startSigning` / `restartSigning` 开新会话时清空。
    private var rotationSubflowStage: (appID: UUID, stage: SigningStage)?
    private var pendingVPNAction: PendingVPNAction?

    /// 因双重认证中断、等账号重新验证成功后自动续跑的签名会话（101a 恢复链）。
    /// 只留内存：进程被杀即消失，用户手动重发即可，不做持久化。
    private var pendingReauthenticationSigning: SigningSession?
    /// 近期因「未受信任」失败的 JIT 目标：冷却期内不再发起原生 launch，
    /// 避免 iOS 反复弹出「未受信任的开发者」把手机卡住（真机反馈）。
    private var untrustedJITTargets: [String: Date] = [:]
    @Published private var installedJITPermissions: [JITEligibility.Install: Bool] = [:]

    func canOfferJIT(for app: AppRecord) -> Bool {
        let key = JITEligibility.Install(app)
        return JITEligibility.canOffer(app, devicePermission: installedJITPermissions[key])
    }

    // The sheet may still hold its original record when a background refresh finishes.
    func canEnableJIT(for selection: JITEligibility.Install, requestedID: String) -> Bool {
        installedApps.contains {
            selection.matches($0, requestedID: requestedID) && canOfferJIT(for: $0)
        }
    }

    func refreshLocalJITPermission(for app: AppRecord) async {
        let key = JITEligibility.Install(app)
        guard !app.isSeal, JITEligibility.isTarget(key.bundleID),
              let permission = await InstalledAppScanner().jitPermission(for: key.bundleID),
              !Task.isCancelled, installedApps.contains(where: { JITEligibility.Install($0) == key }),
              installedJITPermissions[key] != false, installedJITPermissions[key] != permission else { return }
        installedJITPermissions[key] = permission
    }

    // A failed scan is not proof of an uninstall. Replace only with a verified inventory.
    private func updateJITPermissions(_ snapshot: [DeviceInstalledApplicationSummary], records: [AppRecord]) {
        let inventory = Dictionary(snapshot.map { ($0.bundleIdentifier.lowercased(), $0) },
                                   uniquingKeysWith: { first, _ in first })
        var permissions: [JITEligibility.Install: Bool] = [:]
        for app in records where !app.isSeal {
            let key = JITEligibility.Install(app)
            guard let device = inventory[key.bundleID.lowercased()],
                  device.shortVersion.isEmpty || device.shortVersion == key.version,
                  device.buildNumber.isEmpty || device.buildNumber == key.build,
                  device.teamIdentifier == nil || key.team == nil || device.teamIdentifier == key.team
            else {
                permissions[key] = false
                continue
            }
            permissions[key] = device.profileValidated == false ? false : device.allowsJITDebugging
        }
        if installedJITPermissions != permissions { installedJITPermissions = permissions }
    }
    private let untrustedJITCooldown: TimeInterval = 600
    private var hasLoaded = false
    private var loadGeneration = 0
    // 自更新下载导入完成后，自动打开签名抽屉（仅 Seal 自身更新触发）
    private var autoOpenSigningAfterImport = false
    private var autoInstallSourceAfterImport = false
    private var sourceInstallAppID: UUID?

    private enum PendingVPNAction {
        case signing(
            AppRecord,
            accountID: UUID?,
            requestedBundleIdentifier: String?,
            completionMode: SigningCompletionMode
        )
        case batch
    }

    var canRetryAppListLoad: Bool { appStore != nil }

    init(
        workflow: ImportWorkflow,
        appStore: any AppStore,
        fileStore: AppFileStore,
        accountRepository: any AccountRepository,
        keychain: KeychainVault,
        signingCoordinator: SigningCoordinator,
        installChannel: any InstallChannel,
        renewalCoordinator: RenewalCoordinator,
        logStore: SealLogStore,
        signingHistoryStore: SigningHistoryStore,
        notificationScheduler: ExpiryNotificationScheduler,
        notificationPreferences: NotificationPreferences,
        backgroundRenewalNotifier: BackgroundRenewalNotifier? = nil,
        signingPreferenceStore: SigningPreferenceStore,
        pairingStore: PairingStore? = nil,
        operationCoordinator: OperationCoordinator? = nil,
        installedAppScanner: (any InstalledAppScanning)? = nil,
        maintenanceJob: AppMaintenanceJob? = nil,
        selfReplacementTransactionStore: SelfReplacementTransactionStore? = nil,
        installRecoveryJournal: InstallRecoveryJournalStore? = nil
    ) {
        self.workflow = workflow
        self.appStore = appStore
        self.fileStore = fileStore
        self.accountRepository = accountRepository
        self.pairingStore = pairingStore
        self.keychain = keychain
        self.signingCoordinator = signingCoordinator
        self.installChannel = installChannel
        self.renewalCoordinator = renewalCoordinator
        self.logStore = logStore
        self.signingHistoryStore = signingHistoryStore
        self.notificationScheduler = notificationScheduler
        self.notificationPreferences = notificationPreferences
        self.backgroundRenewalNotifier = backgroundRenewalNotifier
        self.signingPreferenceStore = signingPreferenceStore
        self.operationCoordinator = operationCoordinator
        self.installedAppScanner = installedAppScanner
        self.maintenanceJob = maintenanceJob
        self.selfReplacementTransactionStore = selfReplacementTransactionStore
        self.installRecoveryJournal = installRecoveryJournal
        apps = []
        accounts = []
        iconData = [:]
        decodedIconCache.removeAllObjects()
        decodedIconOrder.removeAll()
        decodedIconCache.countLimit = decodedIconMaxCount
        decodedIconCache.totalCostLimit = 50 * 1024 * 1024
        phase = .idle
        isImportSheetPresented = false
        // 问题22修复：存下 token，deinit 时移除观察者
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clearDecodedIconCache()
        }
        // 账号重新验证成功（设置页发 `.sealAccountReverified`）⇒ 若有被双重认证
        // 中断的签名在等，自动续跑（见 `resumeInterruptedSigningAfterReauthentication`）。
        accountReverifiedObserver = NotificationCenter.default.addObserver(
            forName: .sealAccountReverified,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let accountID = notification.userInfo?["accountID"] as? UUID else { return }
            self?.resumeInterruptedSigningAfterReauthentication(accountID: accountID)
            self?.refreshInstalledRecordsAfterSigningIdentityChange()
        }
    }

    init(startupFailure: ImportFailure) {
        workflow = nil
        appStore = nil
        fileStore = nil
        accountRepository = nil
        pairingStore = nil
        keychain = nil
        signingCoordinator = nil
        installChannel = nil
        renewalCoordinator = nil
        logStore = nil
        signingHistoryStore = nil
        notificationScheduler = nil
        notificationPreferences = nil
        backgroundRenewalNotifier = nil
        signingPreferenceStore = nil
        operationCoordinator = nil
        installedAppScanner = nil
        maintenanceJob = nil
        selfReplacementTransactionStore = nil
        installRecoveryJournal = nil
        apps = []
        accounts = []
        iconData = [:]
        decodedIconCache.removeAllObjects()
        decodedIconOrder.removeAll()
        phase = .idle
        isImportSheetPresented = false
        appListLoadState = .failed
        alertFailure = startupFailure
    }

    private init(apps: [AppRecord], draft: ImportDraft?, phase: Phase = .idle) {
        alertFailure = nil
        workflow = nil
        appStore = nil
        fileStore = nil
        accountRepository = nil
        pairingStore = nil
        keychain = nil
        signingCoordinator = nil
        installChannel = nil
        renewalCoordinator = nil
        logStore = nil
        signingHistoryStore = nil
        notificationScheduler = nil
        notificationPreferences = nil
        backgroundRenewalNotifier = nil
        signingPreferenceStore = nil
        operationCoordinator = nil
        installedAppScanner = nil
        maintenanceJob = nil
        selfReplacementTransactionStore = nil
        installRecoveryJournal = nil
        self.apps = apps
        accounts = []
        iconData = [:]
        decodedIconCache.removeAllObjects()
        decodedIconOrder.removeAll()
        self.phase = phase
        sheetDraft = draft
        isImportSheetPresented = draft != nil
        hasLoaded = true
        appListLoadState = .loaded
    }

    var unsignedApps: [AppRecord] {
        if let cachedUnsignedApps { return cachedUnsignedApps }
        let installedKeys = installedAppIdentityKeys
        let result = apps
            // 首页只保留两个稳定分组：「待安装」承接尚未安装到设备的所有本地 IPA，
            // 行内标签再明确区分待签名与已签名待安装，避免三个分页把主路径拆碎。
            .filter { $0.belongsInUnsignedList || $0.belongsInSignedList }
            // 覆盖更新包和已签名待安装包都可能与设备上的旧版本使用同一个 Bundle ID；
            // 不能因 identityKeys 相同而从待处理里藏掉。
            .filter {
                $0.belongsInSignedList
                    || $0.replacesInstalledAppID != nil
                    || $0.userIdentityKeys.isDisjoint(with: installedKeys)
            }
            .sorted { lhs, rhs in
                if lhs.importedAt != rhs.importedAt { return lhs.importedAt > rhs.importedAt }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        cachedUnsignedApps = result
        return result
    }

    private var installedAppIdentityKeys: Set<String> {
        apps
            .filter(\.belongsInInstalledList)
            .reduce(into: Set<String>()) { result, app in
                result.formUnion(app.userIdentityKeys)
            }
    }

    // 按已安装身份排序，待更新包的签名方式不改变当前分组。
    nonisolated static func installedListOrder(_ lhs: AppRecord, _ rhs: AppRecord) -> Bool {
        func usesAppleID(_ app: AppRecord) -> Bool {
            // Seal 首次启动时可能尚未绑定本地账号。
            if app.isSeal { return !app.usesImportedSigningCertificate }
            return app.accountID != nil || app.capabilityValidationStatus == "已按 Apple App ID 与描述文件校验"
        }
        func missingIPA(_ app: AppRecord) -> Bool {
            app.needsIPAImport || app.ipaRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let lhsUsesAppleID = usesAppleID(lhs)
        let rhsUsesAppleID = usesAppleID(rhs)
        if lhsUsesAppleID != rhsUsesAppleID { return lhsUsesAppleID }
        if lhs.isSeal != rhs.isSeal { return lhs.isSeal }
        if lhsUsesAppleID {
            let leftMissing = missingIPA(lhs)
            if leftMissing != missingIPA(rhs) { return !leftMissing }
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        }

        let lhsExpiry = lhs.expiryDate ?? .distantPast
        let rhsExpiry = rhs.expiryDate ?? .distantPast
        if lhsExpiry != rhsExpiry { return lhsExpiry > rhsExpiry }
        if lhs.importedAt != rhs.importedAt { return lhs.importedAt > rhs.importedAt }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    var installedApps: [AppRecord] {
        if let cachedInstalledApps { return cachedInstalledApps }
        let result = apps.filter(\.belongsInInstalledList).sorted(by: Self.installedListOrder)
        cachedInstalledApps = result
        return result
    }

    /// 已安装的空壳记录已有对应覆盖导入包时，列表展示下一步“待签名”。
    /// 原记录仍代表设备上已安装的版本，不改 needsIPAImport 或签名身份。
    func hasUnsignedReplacement(for app: AppRecord) -> Bool {
        guard app.needsIPAImport else { return false }
        return apps.contains {
            $0.replacesInstalledAppID == app.id && $0.state == .imported
        }
    }

    func unsignedReplacement(for app: AppRecord) -> AppRecord? {
        guard app.needsIPAImport else { return nil }
        return apps.first {
            $0.replacesInstalledAppID == app.id && $0.state == .imported
        }
    }

    var hasPendingVPNRecovery: Bool {
        pendingVPNAction != nil
    }

    var isBatchRefreshActive: Bool {
        batchRefreshTask != nil
    }

    @Published private(set) var batchCertificateRecovery: BatchCertificateRecovery?

    var availableAccounts: [AppleAccountRecord] {
        accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
    }

    // Kept for existing call sites; locally available accounts remain selectable
    // while offline even if a fresh Portal validation has not run yet.
    var verifiedAccounts: [AppleAccountRecord] { availableAccounts }

    func selectActiveAccount(id: UUID) async {
        guard availableAccounts.contains(where: { $0.id == id }) else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 切换活跃账号: \(id.uuidString.prefix(8))")
        activeAccountID = id
        await signingPreferenceStore?.setActiveAccountID(id)
    }

    func refreshActiveAccountSelection() async {
        guard let signingPreferenceStore else { return }
        let storedID = await signingPreferenceStore.activeAccountID()
        if let storedID, accounts.contains(where: { $0.id == storedID }) {
            activeAccountID = storedID
        } else if let current = activeAccountID, accounts.contains(where: { $0.id == current }) {
            // Keep the in-memory choice. Do not clear it because connectivity changed.
        } else if activeAccountID == nil {
            activeAccountID = availableAccounts.first?.id
            if storedID == nil {
                await signingPreferenceStore.setActiveAccountID(activeAccountID)
            }
        }
    }

    func presentOperation(for app: AppRecord) {
        selectedOperationApp = app
    }

    /// No source IPA is needed when the persisted signing identity is complete enough for a
    /// profile-only renewal. The active signing certificate is verified against Apple’s portal.
    func canRenewProfileOnlyWithoutIPA(_ app: AppRecord) -> Bool {
        app.needsIPAImport && ProfileOnlyRenewalPolicy.hasPersistedTargetsForRenewal(app)
    }

    func dismissOperation() {
        guard signingTask == nil, cachedPackageInstallTask == nil else { return }
        selectedOperationApp = nil
        signingSession = nil
    }

    func finalizeOperationDismissal() {
        if signingSession?.groupReview != nil { cancelSigning() }
        if isSigningCancellationDismissing {
            isSigningCancellationDismissing = false
            signingSession = nil
        }
        dismissOperation()
    }

    func beginRenewalDirectly(
        for app: AppRecord, overrideAccountID: UUID? = nil, requiresFullReinstall: Bool = false
    ) async {
        if app.usesImportedSigningCertificate || app.requiresExplicitRecoveredSigningAccount {
            presentOperation(for: app)
            return
        }
        guard !app.isSeal || ProvisioningProfileReader.runningSealDistribution == nil else { return }
        await performDirectRenewal(for: app, overrideAccountID: overrideAccountID, requiresFullReinstall: requiresFullReinstall)
    }

    private func performDirectRenewal(
        for app: AppRecord, overrideAccountID: UUID?, requiresFullReinstall: Bool,
        allowsRenewalShortcut: Bool = true
    ) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 开始续签: \(app.displayName) (\(app.id.uuidString.prefix(8)))")
        guard app.belongsInInstalledList else {
            presentOperation(for: app)
            return
        }
        if let overrideAccountID {
            await beginSigning(for: app, accountID: overrideAccountID, requiresFullReinstall: requiresFullReinstall)
            if signingSession?.app.id == app.id {
                selectedOperationApp = signingSession?.app ?? app
            }
            return
        }
        // 选择优先级：用户手动覆盖 > 记录账号（**必须真的存在**）> 同 Team > 活跃账号 > 第一个可选账号。
        // ⚠️ 判据集中在 `RenewalAccountResolver`：记录里的 `accountID` 可能是**悬空引用**
        //（删过 Apple ID 再重新添加之后），旧实现在这里直接采用它 ⇒ 续签必然被拒，
        // 而界面还显示「未记录·自动选择」。
        let resolution = RenewalAccountResolver.resolve(
            recordedAccountID: app.accountID,
            recordedTeamID: app.effectiveSigningTeamID,
            accounts: accounts,
            fallbackAccountID: activeAccountID
        )
        guard let account = await resolvedRenewalAccount(resolution, app: app) else { return }
        // 单项蜂窝续签必须在签名任务占用设备之前交接。安装阶段的接力只切换蜂窝数据。
        if allowsRenewalShortcut, !requiresFullReinstall, RefreshPlanner.isCandidate(app) {
            guard !isLaunchingRenewalShortcut, signingTask == nil else { return }
            isLaunchingRenewalShortcut = true
            guard let cellularOnly = await resolveManualRenewalNetwork() else { return }
            if cellularOnly {
                guard !hasActiveSigningWork, !isBatchCancellationDismissing, signingTask == nil,
                      cellularInstallationHandoff?.finished != false, recoveringCellularInstallationID == nil else {
                    isLaunchingRenewalShortcut = false
                    alertFailure = Self.operationInProgressFailure(blockedBy: activeOperationDescription)
                    return
                }
                await launchRenewalShortcut(appIDs: [app.id])
                return
            }
            isLaunchingRenewalShortcut = false
        }
        await beginSigning(
            for: app,
            accountID: account.id,
            requestedBundleIdentifier: nil,
            completionMode: .signAndInstall,
            requiresFullReinstall: requiresFullReinstall
        )
        if signingSession?.app.id == app.id {
            selectedOperationApp = signingSession?.app ?? app
        }
    }

    @discardableResult
    func refreshSigningChannel() async -> Bool {
        if let channelTask {
            return await channelTask.value
        }
        guard let installChannel else {
            signingChannelStatus = .unavailable
            return false
        }
        // 用户主动刷新（VPN 恢复重试、设置页刷新）：先清熔断，保证这次真实重跑诊断，
        // 而不是把 60 秒前的失败原样还回去。
        await installChannel.clearFailureCooldown()

        signingChannelStatus = .connecting
        let task = Task {
            do {
                _ = try await installChannel.start()
                return true
            } catch {
                return false
            }
        }
        channelTask = task
        let ready = await task.value
        channelTask = nil
        signingChannelStatus = ready ? .ready : .unavailable
        return ready
    }

    /// 启动时预热设备通道，并把真实结果同步给签名进度界面。
    /// 只有预热完整成功才将状态记为 ready；未配对或 VPN 未开启属于正常跳过，
    /// 后续用户操作仍会自行发起连接，不会被误判为失败。
    func prewarmSigningChannelAtLaunch() async {
        guard !hasActiveBackgroundKeepAliveWork, let installChannel else { return }
        // NWPathMonitor 会在 VPN 接口和 Wi-Fi 路由变化时多次回调。已有设备会话仍处于
        // ready 时无需每次都重新做 Minimuxer/RSD 活性探测；真正操作前 `start()` 仍会
        // 检查缓存会话，路径掉线则由 monitor 将状态清回 idle。
        guard signingChannelStatus != .ready else { return }
        if let channelTask {
            _ = await channelTask.value
            return
        }
        if let channelPrewarmTask {
            let ready = await channelPrewarmTask.value
            guard self.channelTask == nil else { return }
            signingChannelStatus = ready ? .ready : .idle
            return
        }
        // Launch, foreground and path callbacks share one check, including its TCP probe.
        let task = Task { [weak self] in
            let signature = await DeviceTunnelLink.foregroundRouteSnapshot().signature
            guard await DeviceTunnelLink.permitsPassiveDeviceCheck(on: signature),
                  self?.hasActiveBackgroundKeepAliveWork == false,
                  self?.isLaunchingRenewalShortcut == false,
                  await SealVPNOnDemandActivator().probeTunnel(),
                  await DeviceTunnelLink.foregroundRouteSnapshot().signature == signature,
                  let self, !Task.isCancelled, !self.hasActiveBackgroundKeepAliveWork,
                  !self.isLaunchingRenewalShortcut, self.channelTask == nil else { return false }
            self.signingChannelStatus = .connecting
            let ready = await installChannel.prewarmAtLaunch()
            return await DeviceTunnelLink.foregroundRouteSnapshot().signature == signature && ready
        }
        channelPrewarmTask = task
        let ready = await task.value
        channelPrewarmTask = nil
        // 若预热与用户操作并发，用户操作的单飞任务负责最终状态，避免启动回调
        // 把正在进行的连接错误覆盖成 idle。
        guard channelTask == nil else { return }
        signingChannelStatus = ready ? .ready : .idle
    }

    /// VPN 路由变化时重新核验通道；连通后提前建好 Minimuxer 会话，掉线时不再显示旧的 ready 状态。
    func startDeviceChannelPathMonitoring() {
        guard isApplicationForeground || hasActiveBackgroundKeepAliveWork else { return }
        guard deviceChannelPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        deviceChannelPathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.isApplicationForeground || self.hasActiveBackgroundKeepAliveWork else { return }
                let signature = Self.makeDeviceChannelPathSignature(for: path)
                let routeChanged = self.deviceChannelPathSignature.map { $0 != signature } ?? false
                self.deviceChannelPathSignature = signature
                let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
                let returnedToWiFi = self.lastInventoryPathUsedWiFi == false && onWiFi
                self.lastInventoryPathUsedWiFi = onWiFi
                if routeChanged {
                    self.markSigningChannelUnavailableIfIdle()
                }
                guard path.status == .satisfied else {
                    self.markSigningChannelUnavailableIfIdle()
                    return
                }
                // The signing or renewal operation owns routing during a cellular switch.
                guard !self.hasActiveBackgroundKeepAliveWork, !self.isLaunchingRenewalShortcut else { return }
                await self.prewarmSigningChannelAtLaunch()
                if returnedToWiFi, self.isApplicationForeground, !self.hasActiveBackgroundKeepAliveWork,
                   !self.isLaunchingRenewalShortcut {
                    self.lastDeviceInventoryFailureAt = nil
                    if self.installedAppRefreshInProgressCount == 0 {
                        await self.refreshInstalledApps(retryDeviceRecordRecovery: true)
                    } else {
                        self.installedAppRefreshPendingAfterOperation = true
                        self.pendingWiFiVerification = true
                    }
                }
                if routeChanged && onWiFi {
                    await self.retryConfirmedProfileCleanupIfReady()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.mjorb.seal.device-channel-path"))
    }

    func setApplicationForeground(_ isForeground: Bool) {
        guard isApplicationForeground != isForeground else { return }
        isApplicationForeground = isForeground
        if isForeground && (signingSession?.otaSubmittedAt != nil || apps.contains(where: {
            SignedArtifactSnapshot.shouldWaitForSubmittedOTA($0)
        })) {
            recheckLocalOTAInstallations()
        }
        if isForeground {
            observeDeferredCertificateInstall(in: apps)
            resumeDeferredCertificateInstallIfReady()
        } else {
            publicOTAReturnHomeTask?.cancel()
            publicOTAReturnHomeTask = nil
            SealLocalOTAInstaller.shared.stopObservingInstallIdentityRecovery()
        }
        synchronizeDeviceChannelPathMonitoring()
    }

    func certificateInstallIdentityDidRecover() {
        hasRecoveredCertificateInstallIdentity = true
        resumeDeferredCertificateInstallIfReady()
    }

    private func observeDeferredCertificateInstall(in records: [AppRecord]) {
        guard isApplicationForeground, records.contains(where: isDeferredCertificateInstall) else { return }
        SealLocalOTAInstaller.shared.observeInstallIdentityRecovery()
    }

    private func isDeferredCertificateInstall(_ app: AppRecord) -> Bool {
        app.signedArtifactUsesImportedCertificate && app.signedArtifactStatus == .available
            && app.lastInstallFailureCode == SealLocalOTAInstaller.identityUnavailableCode
            && app.pendingSignedSnapshot?.installAttemptID == nil
            && app.pendingSignedSnapshot?.identity.map({ Date().timeIntervalSince($0.signedAt) < 15 * 60 }) == true
    }

    private func resumeDeferredCertificateInstallIfReady() {
        guard isApplicationForeground, hasRecoveredCertificateInstallIdentity,
              !isResumingDeferredCertificateInstall, !hasActiveBackgroundKeepAliveWork, let appStore else { return }
        isResumingDeferredCertificateInstall = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isResumingDeferredCertificateInstall = false }
            guard let records = try? await appStore.fetchAll(), self.isApplicationForeground,
                  !self.hasActiveBackgroundKeepAliveWork,
                  !records.contains(where: {
                      SignedArtifactSnapshot.shouldWaitForSubmittedOTA($0)
                  }) else { return }
            self.hasRecoveredCertificateInstallIdentity = false
            let candidates = records.filter(self.isDeferredCertificateInstall)
            guard let app = candidates.max(by: {
                ($0.pendingSignedSnapshot?.identity?.signedAt ?? .distantPast)
                    < ($1.pendingSignedSnapshot?.identity?.signedAt ?? .distantPast)
            }) else { return }
            _ = await self.installSignedArtifact(app)
        }
    }

    /// Called by task state changes and operation lease changes. One authoritative
    /// decision keeps signing and shortcut renewal from stopping each other's lease.
    func refreshBackgroundWorkActivity() {
        let isActive = hasActiveBackgroundKeepAliveWork
        if isUpdateProtectedWorkActive != isActive {
            isUpdateProtectedWorkActive = isActive
        }
        onBackgroundWorkActivityChanged?(isActive)
        if !isActive { resumeDeferredCertificateInstallIfReady() }
        synchronizeDeviceChannelPathMonitoring()
    }

    private var hasActiveBackgroundKeepAliveWork: Bool {
        signingTask != nil
            || cachedPackageInstallTask != nil
            || batchRefreshTask != nil
            || isRunningLocalCellularShortcut
            || backgroundTriggerAdmissionPending
            || operationCoordinator?.hasActiveBackgroundKeepAliveWork == true
    }

    private func synchronizeDeviceChannelPathMonitoring() {
        if isApplicationForeground || hasActiveBackgroundKeepAliveWork {
            startDeviceChannelPathMonitoring()
        } else if let monitor = deviceChannelPathMonitor {
            markSigningChannelUnavailableIfIdle()
            monitor.cancel()
            deviceChannelPathMonitor = nil
            deviceChannelPathSignature = nil
        }
    }

    private static func makeDeviceChannelPathSignature(for path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .requiresConnection: status = "requiresConnection"
        case .unsatisfied: status = "unsatisfied"
        @unknown default: status = "unknown"
        }
        let interfaces = path.availableInterfaces
            .map { "\($0.name):\($0.index)" }
            .sorted()
            .joined(separator: ",")
        return "\(status)|\(path.isExpensive)|\(path.isConstrained)|\(path.supportsIPv4)|\(path.supportsIPv6)|\(interfaces)"
    }

    func markSigningChannelUnavailableIfIdle() {
        guard channelTask == nil, channelPrewarmTask == nil else { return }
        if signingChannelStatus == .ready || signingChannelStatus == .connecting {
            signingChannelStatus = .idle
        }
    }

    private var firstListLoad: Task<Void, Never>?

    /// 首屏的多个入口共用一次本机对账和读取。写入后的强制刷新仍需再读，避免丢掉新记录。
    func load(force: Bool = false, settleOTAOnLoad: Bool = false) async {
        guard force || !hasLoaded else { return }
        if hasLoaded {
            await readAppList(settleOTAOnLoad: settleOTAOnLoad)
            return
        }
        if let firstListLoad {
            await firstListLoad.value
            guard force || settleOTAOnLoad else { return }
            await readAppList(settleOTAOnLoad: settleOTAOnLoad)
            return
        }
        let task = Task {
            await self.readAppList(settleOTAOnLoad: settleOTAOnLoad)
            self.firstListLoad = nil
        }
        firstListLoad = task
        await task.value
    }

    private func readAppList(settleOTAOnLoad: Bool) async {
        guard let appStore else { return }
        let beforeSync = ProcessInfo.processInfo.systemUptime
        let isInitialListLoad = hasLoaded == false
        if isInitialListLoad {
            appListLoadState = .loading
            if let logStore {
                Task {
                    try? await logStore.append(
                        category: .system,
                        level: .info,
                        message: "应用列表首屏读取开始：核对当前 Seal 并读取本机记录"
                    )
                }
            }
        }
        await synchronizeBeforeFirstSnapshot()
        let loadStartedAt = ProcessInfo.processInfo.systemUptime
        loadGeneration &+= 1
        let generation = loadGeneration

        do {
            let fetched = try await appStore.fetchAll()
            guard generation == loadGeneration else { return }

            if apps != fetched { apps = fetched }
            observeDeferredCertificateInstall(in: fetched)
            observeInstalledMarkers(in: fetched)
            refreshImportedCertificateExpiryFallbacks()
            // 首屏只依赖本机应用记录。先把记录显示出来，再读取账号状态；账号修复、钥匙串和
            // 证书私钥派生都不能让两个应用列表一直停在“正在读取”。后续完整加载会更新同一份列表。
            if isInitialListLoad {
                hasLoaded = true
                appListLoadState = .loaded
                let elapsed = ProcessInfo.processInfo.systemUptime - loadStartedAt
                if let logStore {
                    let count = fetched.count
                    let syncDuration = String(format: "%.2f", loadStartedAt - beforeSync)
                    let duration = String(format: "%.2f", elapsed)
                    Task {
                        try? await logStore.append(
                            category: .system,
                            level: .info,
                            message: "应用列表首屏读取完成：本机记录 \(count) 个，自身同步 \(syncDuration) 秒，列表读取 \(duration) 秒"
                        )
                    }
                }
            }

            Task(priority: .utility) { [weak self] in
                guard let self, generation == self.loadGeneration else { return }
                let firstRows = Array(self.installedApps.prefix(8)) + Array(self.unsignedApps.prefix(8))
                let icons = await self.loadAppIcons(for: fetched, prioritizing: firstRows, generation: generation)
                guard generation == self.loadGeneration else { return }
                self.applyAppIcons(icons)
            }

            if settleOTAOnLoad {
                _ = await finishConfirmedCertificateInstallIfNeeded()
            }

            var fetchedAccounts = try await accountRepository?.fetchAll() ?? []
            guard generation == loadGeneration else { return }
            fetchedAccounts = try await repairLegacyAccountStatuses(fetchedAccounts)
            guard generation == loadGeneration else { return }

            let preferredAccountID: UUID?
            if let signingPreferenceStore {
                preferredAccountID = await signingPreferenceStore.activeAccountID()
            } else {
                preferredAccountID = nil
            }
            guard generation == loadGeneration else { return }

            let selectableAccounts = fetchedAccounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
            let resolvedAccountID: UUID?
            if let preferredAccountID, fetchedAccounts.contains(where: { $0.id == preferredAccountID }) {
                resolvedAccountID = preferredAccountID
            } else if let current = activeAccountID, fetchedAccounts.contains(where: { $0.id == current }) {
                resolvedAccountID = current
            } else {
                resolvedAccountID = selectableAccounts.first?.id
                if preferredAccountID == nil {
                    await signingPreferenceStore?.setActiveAccountID(resolvedAccountID)
                }
            }

            // 应用快照已在读取账号前发布；此处不重复写入旧快照。
            guard generation == loadGeneration else { return }
            // 2026-10-09 重设计：证书可用性不在这里重算。此时 accountSecrets 还是旧的，
            // 用旧钥匙串算新记录必错。等钥匙串重读回来（下方的 refreshCertAvailability）
            // 再算。UI 短暂显示旧值，好过显示错值。
            if accounts != fetchedAccounts { accounts = fetchedAccounts }
            if activeAccountID != resolvedAccountID { activeAccountID = resolvedAccountID }
            if appListLoadState != .loaded { appListLoadState = .loaded }
            await reloadPendingBatchResult()
            restorePendingBatchResultIfNeeded()

            // 后台只做「读取 + 派生」：邮箱、图标、签名历史、通知调度。
            // 每一步都校验加载代次 —— 快速连续 load（导入/签名/删除后都会触发）会同时存在
            // 多个后台任务，旧代次的任务不得回写 UI 状态，否则新数据会被旧数据覆盖。
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }

                // ⚠️ **一次** Keychain 读取同时喂两个用途（邮箱 + 本机证书状态）：
                // 拆成两次读会把 N 个账号的钥匙串访问翻倍，而它们本来就要一起用。
                let secrets = await self.loadAccountSecrets(for: fetchedAccounts)
                let accepted = await MainActor.run {
                    guard self.loadGeneration == generation else { return false }
                    self.accountSecrets = secrets
                    let emails = secrets.mapValues { $0.email }
                    if self.fullAccountEmails != emails { self.fullAccountEmails = emails }
                    return true
                }
                guard accepted else { return }
                await self.refreshCertAvailability()



                await self.seedSigningHistoryIfNeeded(apps: fetched, accounts: fetchedAccounts)

                guard await self.isCurrentLoad(generation) else { return }
                if let notificationScheduler = self.notificationScheduler,
                   let notificationPreferences = self.notificationPreferences {
                    do {
                        try await notificationScheduler.reschedule(apps: fetched, enabled: notificationPreferences.isEnabled, leadHours: notificationPreferences.leadHours)
                    } catch {
                        try? try? await self.logStore?.append(
                            category: .system,
                            level: .error,
                            message: NotificationSchedulingFailure.diagnostic(for: error),
                            code: "SEAL-NOTIFY-002a"
                        )
                    }
                }
            }
        } catch let failure as ImportFailure {
            guard generation == loadGeneration else { return }
            if hasLoaded == false { appListLoadState = .failed }
            alertFailure = failure
        } catch {
            guard generation == loadGeneration else { return }
            if hasLoaded == false { appListLoadState = .failed }
            alertFailure = ImportFailure(
                title: "无法读取应用",
                reason: "本地应用数据读取失败，应用列表无法加载。请先完全退出再重新打开 Seal；如果还是加载不出来，\(ImportFailure.sendLogToAuthor)。",
                recovery: "知道了",
                code: "SEAL-APP-002"
            )
        }
    }

    /// 自替换后的通知不能走渐进式 `load()`：记录先发布、钥匙串派生状态后发布时，
    /// 用户可在两者之间打开抽屉并看到过期的“需重新签名”。
    func reloadSelfRecordSnapshot() async {
        if !hasLoaded {
            await load()
            guard hasLoaded else { return }
        }
        await synchronizeBeforeFirstSnapshot()
        guard let appStore else { return }
        loadGeneration += 1
        let loadToken = loadGeneration
        selfRecordSnapshotGeneration += 1
        let generation = selfRecordSnapshotGeneration
        do {
            let fetchedApps = try await appStore.fetchAll()
            let fetchedAccounts = try await accountRepository?.fetchAll() ?? []
            let secrets = await loadAccountSecrets(for: fetchedAccounts)
            guard generation == selfRecordSnapshotGeneration,
                  loadToken == loadGeneration else { return }

            apps = fetchedApps
            accounts = fetchedAccounts
            accountSecrets = secrets
            fullAccountEmails = secrets.mapValues(\.email)
            await refreshCertAvailability()
            guard generation == selfRecordSnapshotGeneration,
                  loadToken == loadGeneration else { return }
            hasLoaded = true
            appListLoadState = .loaded
        } catch {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "Seal 自替换状态同步失败，保留当前界面状态。诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-APP-004"
            )
        }
    }

    /// 后台任务的加载代次校验。`loadGeneration` 属于主 actor，后台任务必须 `await` 访问。
    private func loadAppIcons(
        for apps: [AppRecord], prioritizing firstRows: [AppRecord], generation: Int
    ) async -> [UUID: Data] {
        guard let fileStore else { return [:] }
        let firstIDs = Set(firstRows.map(\.id))
        let ordered = firstRows + apps.filter { !firstIDs.contains($0.id) }
        var icons: [UUID: Data] = [:]
        for (index, app) in ordered.enumerated() {
            guard generation == loadGeneration else { return [:] }
            if let data = await fileStore.iconData(for: app) {
                icons[app.id] = data
            }
            if index + 1 == firstRows.count, generation == loadGeneration {
                applyAppIcons(iconData.merging(icons) { _, updated in updated })
            }
        }
        return AppIconDataResolver.fillingMissingInstalledIcons(in: apps, iconDataByAppID: icons)
    }

    private func applyAppIcons(_ icons: [UUID: Data]) {
        guard icons != iconData else { return }
        for id in iconData.keys where iconData[id] != icons[id] {
            invalidateDecodedIcon(for: id)
        }
        iconData = icons
    }

    private func isCurrentLoad(_ generation: Int) -> Bool {
        loadGeneration == generation
    }

    /// 空闲时执行维护作业：记录恢复 → Seal 自注册 → 孤儿文件清理 → 设备端旧描述文件清理。
    ///
    /// 互斥由 `MaintenanceGate` 保证：非空闲（用户正在签名 / 安装 / 续签，或已有维护作业在跑）
    /// 时直接跳过本轮，**不做任何写入或删除**，也不阻塞用户操作。
    /// 调用方在拿到 `.completed` 之后应当重新 `load()` —— 恢复与自注册可能新增或更新了记录。
    ///
    /// **每个非 `.completed` 的结果都要留痕**：真机日志里「设备端旧描述文件清理」一次都没出现过
    /// （`AppMaintenanceJob` 那条日志是**无条件**写的），而 `.skipped` 原先只有一句 `break`、
    /// `.failed` 只弹窗不写日志 —— 于是「profile 为什么一直在堆」完全无法归因。
    /// Seal 自注册：启动时无条件调用，不受空闲门禁限制。
    /// 自安装重启后必须立即同步记录，否则"有新版本待安装"标签不消失。
    private var synchronizedFirstSnapshot = false

    private func synchronizeBeforeFirstSnapshot() async {
        guard !synchronizedFirstSnapshot else { return }
        await syncSelfRecordOnLaunch(postNotification: false)
    }

    func syncSelfRecordOnLaunch(postNotification: Bool = true) async {
        await maintenanceJob?.syncSelfRecord(postNotification: postNotification)
        synchronizedFirstSnapshot = maintenanceJob != nil
    }

    /// 启动关键路径只读取本机 LaunchServices 清单，不等待配对设备或 Apple 服务。
    /// 远端描述文件补充在列表显示后单独运行。
    @discardableResult
    func runEssentialMaintenanceIfIdle() async -> Bool {
        guard let maintenanceJob else { return false }
        switch await maintenanceJob.restoreLocalRecords() {
        case .completed(let changed):
            installedRecordRecoveryPendingAfterOperation = false
            installedRecordRecoveryRetryArmed = false
            return changed
        case .skipped, .aborted:
            installedRecordRecoveryPendingAfterOperation = true
            return false
        case .unavailable:
            installedRecordRecoveryPendingAfterOperation = true
            return false
        case .failed(let changed):
            installedRecordRecoveryPendingAfterOperation = false
            installedRecordRecoveryRetryArmed = false
            return changed
        }
    }

    /// 启动非关键路径：孤儿文件清理 + 设备端旧描述文件清理。
    ///
    /// 在首屏出来后于后台延迟执行，不阻塞用户。用户一旦开始签名 / 安装 / 续签，
    /// 作业自动中止（`MaintenanceGate`），未执行的步骤下次再跑。
    /// 日志留痕与原 `runMaintenanceIfIdle()` 的 `.completed` 分支保持一致。
    func scheduleAutomaticStorageCleanup(after delay: TimeInterval = 2) {
        guard automaticStorageTask == nil, let maintenanceJob else { return }
        automaticStorageTask = Task { [weak self, maintenanceJob] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            guard UIApplication.shared.applicationState == .active else {
                self.automaticStorageTask = nil
                return
            }
            let report = await maintenanceJob.sweepLocalStorageIfIdle()
            let reclaimedCount = report != nil ? await self.reclaimConfirmedInstallCachesIfIdle() : nil
            if let reclaimedCount, reclaimedCount > 0 {
                await self.load(force: true)
                try? await self.logStore?.append(category: .system, message: "自动清理了 \(reclaimedCount) 个已确认安装的签名缓存")
            }
            self.automaticStorageTask = nil
            if reclaimedCount == nil { self.scheduleAutomaticStorageCleanup(after: 15) }
            else if let report, report.skippedRecent > 0 { self.scheduleAutomaticStorageCleanup(after: 600) }
        }
    }

    /// Signed.ipa is an installation artifact. Keep it until installation is confirmed
    /// and reclaim it only when the editable source IPA can still be used for a full resign.
    private func reclaimConfirmedInstallCachesIfIdle() async -> Int? {
        guard let appStore, let fileStore, let operationCoordinator else { return 0 }
        guard UIApplication.shared.applicationState == .active,
              installedAppRefreshInProgressCount == 0,
              maintenanceJob?.hasActiveWork != true,
              !operationCoordinator.hasActiveLease,
              let lease = operationCoordinator.begin(.maintainingStorage) else { return nil }
        defer { operationCoordinator.end(lease) }

        do {
            let records = try await appStore.fetchAll()
            let pendingSelfReplacementTransaction: Bool?
            if let selfReplacementTransactionStore {
                do {
                    pendingSelfReplacementTransaction = try await selfReplacementTransactionStore.loadPending() != nil
                } catch {
                    // 普通 App 缓存仍可清理；Seal 的缓存在无法确认自替换事务状态时一律保留。
                    pendingSelfReplacementTransaction = nil
                    try? await logStore?.append(
                        category: .system,
                        level: .warning,
                        message: "无法确认 Seal 自替换事务状态，本轮跳过 Seal 签名缓存清理：\(ErrorDiagnosticFormatter.diagnostic(for: error))"
                    )
                }
            } else {
                pendingSelfReplacementTransaction = nil
            }
            var removed = 0
            for record in records {
                let cachePath = "Apps/\(record.id.uuidString)/Signed.ipa"
                let cacheWasCleared = record.signedIPARelativePath == nil && record.signedIPASHA256 == nil
                let canReclaim = SignedIPACacheCleanupPolicy.decision(for: record) == .reclaimable
                // Recover a possible leftover file if the app stopped after clearing the metadata.
                let canReclaimLeftover = cacheWasCleared && record.state == .installed
                    && record.signedArtifactStatus == .installed && record.pendingSignedSnapshot == nil
                    && !record.hasPendingSelfUpdateSource
                let selfReplacementIsSettled = !record.isSeal
                    || pendingSelfReplacementTransaction == false
                guard selfReplacementIsSettled, !record.needsIPAImport,
                      record.replacesInstalledAppID == nil, record.pendingFileTransactionID == nil,
                      (canReclaim && record.signedIPARelativePath == cachePath) || canReclaimLeftover,
                      (try? await fileStore.exists(relativePath: cachePath)) == true || canReclaim,
                      let original = try? await fileStore.fileURL(relativePath: record.ipaRelativePath),
                      original.lastPathComponent == "Original.ipa",
                      let originalInfo = try? original.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      originalInfo.isRegularFile == true, (originalInfo.fileSize ?? 0) > 0 else { continue }

                var cleared = record
                cleared.clearSignedIPACacheMetadata()
                do {
                    if canReclaim { try await appStore.save(cleared) }
                    do {
                        try await fileStore.removeSignedIPACache(appID: record.id)
                    } catch {
                        if canReclaim { try await appStore.save(record) }
                        throw error
                    }
                    removed += 1
                } catch {
                    try? await logStore?.append(
                        category: .system, level: .warning,
                        message: "自动清理签名缓存未完成：\(record.displayName)；\(ErrorDiagnosticFormatter.diagnostic(for: error))"
                    )
                }
            }
            return removed
        } catch {
            try? await logStore?.append(category: .system, level: .warning, message: "无法读取安装记录，暂未清理签名缓存")
            return 0
        }
    }

    private func permitsAutomaticDeviceMaintenance() async -> Bool {
        guard isApplicationForeground, !hasActiveBackgroundKeepAliveWork, !isLaunchingRenewalShortcut else { return false }
        let signature = await DeviceTunnelLink.foregroundRouteSnapshot().signature
        guard await DeviceTunnelLink.permitsPassiveDeviceCheck(on: signature) else { return false }
        return isApplicationForeground && !hasActiveBackgroundKeepAliveWork && !isLaunchingRenewalShortcut
    }

    private var canCleanDeviceProfiles: Bool {
        hasLoaded && signingChannelStatus == .ready && isApplicationForeground &&
            !hasActiveBackgroundKeepAliveWork && !isLaunchingRenewalShortcut &&
            installedAppRefreshInProgressCount == 0
    }

    @discardableResult
    func retryConfirmedProfileCleanupIfReady() async -> ProfileCleanupSummary? {
        guard hasLoaded, let maintenanceJob else { return nil }
        if let channelPrewarmTask { _ = await channelPrewarmTask.value }
        guard canCleanDeviceProfiles, await permitsAutomaticDeviceMaintenance() else { return nil }
        return await maintenanceJob.cleanConfirmedProfilesIfIdle { [weak self] in
            self?.canCleanDeviceProfiles == true
        }
    }

    func runDeferredMaintenanceIfIdle() async {
        guard let maintenanceJob else { return }
        let cleanup = await retryConfirmedProfileCleanupIfReady()
        // A profile dump is also device work. Keep local housekeeping independent
        // of a cellular switch, including when the app returns from Shortcuts.
        guard canCleanDeviceProfiles, await permitsAutomaticDeviceMaintenance(),
              cleanup == nil || cleanup?.stage == "done" || cleanup?.stage == "skipped-identity-changed" else {
            _ = await maintenanceJob.sweepLocalStorageIfIdle()
            return
        }
        guard let report = await maintenanceJob.sweepIfIdle() else { return }
        if report.orphans.removedTotal > 0 {
            try? await logStore?.append(
                category: .system,
                message: "已清理 \(report.orphans.removedTotal) 个未使用的应用目录",
                code: "SEAL-STORAGE-005"
            )
        }
        if report.orphans.skippedInFlightTransactions > 0 {
            // 跳过说明确实存在进行中的导入事务；留痕便于排查「为什么没清干净」。
            try? await logStore?.append(
                category: .system,
                message: "有 \(report.orphans.skippedInFlightTransactions) 个导入事务目录仍在进行，本轮未清理",
                code: "SEAL-STORAGE-008"
            )
        }
        if report.profiles.removed > 0 {
            try? await logStore?.append(
                category: .system,
                message: "已清理 \(report.profiles.removed) 份设备端旧描述文件",
                code: "SEAL-PROFILE-321"
            )
        }
    }

    func runMaintenanceIfIdle() async -> AppMaintenanceJob.Outcome {
        guard let maintenanceJob else { return .skipped }
        let outcome = await maintenanceJob.run()
        switch outcome {
        case .skipped:
            // 非空闲就跳过是**设计意图**（低优先级、可抢占，永不阻塞用户操作），
            // 但必须能回答「这一轮到底跑没跑」—— 否则 profile 堆积看起来像清理逻辑坏了。
            try? await logStore?.append(
                category: .system,
                message: "维护作业本轮跳过：有前台操作正在进行（下次启动或空闲时再试）",
                code: "SEAL-STORAGE-009"
            )
        case .completed(let report):
            if report.orphans.removedTotal > 0 {
                try? await logStore?.append(
                    category: .system,
                    message: "已清理 \(report.orphans.removedTotal) 个未使用的应用目录",
                    code: "SEAL-STORAGE-005"
                )
            }
            if report.orphans.skippedInFlightTransactions > 0 {
                // 跳过说明确实存在进行中的导入事务；留痕便于排查「为什么没清干净」。
                try? await logStore?.append(
                    category: .system,
                    message: "有 \(report.orphans.skippedInFlightTransactions) 个导入事务目录仍在进行，本轮未清理",
                    code: "SEAL-STORAGE-008"
                )
            }
            if report.profiles.removed > 0 {
                try? await logStore?.append(
                    category: .system,
                    message: "已清理 \(report.profiles.removed) 份设备端旧描述文件",
                    code: "SEAL-PROFILE-321"
                )
            }
        case .aborted(let stage, let reason):
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "维护作业在「\(stage)」阶段被打断（\(reason)），未执行的步骤已跳过",
                code: "SEAL-STORAGE-006"
            )
        case .failed(let failure):
            // 原先只弹窗：用户划掉弹窗后日志里什么都没留下，事后完全查不出是哪一步失败。
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "维护作业失败：\(failure.title)（\(failure.code)）",
                code: "SEAL-STORAGE-010"
            )
            alertFailure = failure
        }
        return outcome
    }

    func fullEmail(for account: AppleAccountRecord) -> String {
        fullAccountEmails[account.id] ?? "未记录"
    }

    /// 显示当前确实可用于该应用续签的账号。旧记录缺少 accountID 时，
    /// 续签器会按 Team 匹配；这里明确标出这是续签匹配账号，避免误称为历史签名账号。
    func renewalAccountSummary(for app: AppRecord) -> String {
        if app.hasUnresolvedRecoveredSigningSource { return "签名方式待确认" }
        if app.requiresExplicitRecoveredSigningAccount { return "原 Apple ID 未确认" }
        switch RenewalAccountResolver.resolve(
            recordedAccountID: app.accountID,
            recordedTeamID: app.effectiveSigningTeamID,
            accounts: accounts
        ) {
        case .resolved(let accountID):
            guard let account = accounts.first(where: { $0.id == accountID }) else { return "暂无可用 Apple ID" }
            let recordedEmail = fullEmail(for: account)
            let email = recordedEmail == "未记录" ? "Apple ID" : recordedEmail
            if app.accountID == accountID { return email }
            return app.effectiveSigningTeamID == nil ? "续签使用 · \(email)" : "同团队续签 · \(email)"
        case .recordedAccountNeedsVerification(let accountID):
            guard let account = accounts.first(where: { $0.id == accountID }) else { return "账号需重新验证" }
            let recordedEmail = fullEmail(for: account)
            let email = recordedEmail == "未记录" ? "Apple ID" : recordedEmail
            return "需重新验证 · \(email)"
        case .recordedAccountMissing:
            return "缺少原团队的 Apple ID"
        case .noSelectableAccount:
            return accounts.isEmpty ? "未添加 Apple ID" : "Apple ID 需重新验证"
        }
    }

    func hasUsableRenewalAccount(for app: AppRecord) -> Bool {
        guard !app.requiresExplicitRecoveredSigningAccount else { return false }
        if case .resolved = RenewalAccountResolver.resolve(
            recordedAccountID: app.accountID,
            recordedTeamID: app.effectiveSigningTeamID,
            accounts: accounts
        ) {
            return true
        }
        return false
    }

    /// 该应用「本机是否持有当前证书私钥」——界面在「证书序列号」行下面据此给一句说明。
    /// 读不到时返回 `.undetermined`（**不显示任何话** —— 不能凭空断言缺私钥）。
    func localCertificateAvailability(
        for app: AppRecord
    ) -> ProfileOnlyRenewalPolicy.LocalCertificateAvailability {
        localCertificateAvailabilityByAppID[app.id] ?? .undetermined
    }

    /// 用**当前**的 `apps` 与 `accountSecrets` 重算上面那份派生状态。
    ///
    /// 判据一律走 `ProfileOnlyRenewalPolicy`（与续签准入同源，R85②），这里只负责「什么时候算」。
    /// 在钥匙串快照与 `apps` 已配对时调用。签名成功会先写入完成记录、再重读钥匙串，
    /// 这样抽屉不会继续拿旧序列号显示“需重新签名”。
    private func refreshCertAvailability() async {
        certificateAvailabilityGeneration += 1
        let generation = certificateAvailabilityGeneration
        let currentApps = apps
        let currentSecrets = accountSecrets
        let currentAccounts = accounts
        let availability = await Task.detached(priority: .utility) {
            ProfileOnlyRenewalPolicy.availabilityByAppID(
                apps: currentApps,
                secretsByAccount: currentSecrets,
                accounts: currentAccounts
            )
        }.value
        guard generation == certificateAvailabilityGeneration,
              apps == currentApps,
              accountSecrets == currentSecrets,
              accounts == currentAccounts else { return }
        if localCertificateAvailabilityByAppID != availability {
            localCertificateAvailabilityByAppID = availability
        }
    }

    /// 签名成功后直接置 `.ready`：刚用私钥签完，本机一定有，不等钥匙串重读。
    /// 下次钥匙串重读后 `refreshCertAvailability()` 会再校验，若真有问题会纠回来。
    func markLocalCertificateReady(for appID: UUID) {
        localCertificateAvailabilityByAppID[appID] = .ready
    }

    /// 签名成功后的最小状态对账：先让观察中的抽屉收到最新 App，再以新钥匙串快照重算全部证书文案。
    /// 不能依赖 `load()` 的后台派生任务；它会在用户已经重新打开抽屉之后才完成。
    private func reconcileAfterSuccessfulSigning(_ completed: AppRecord) async {
        if let index = apps.firstIndex(where: { $0.id == completed.id }) {
            apps[index] = completed
        }

        // 刚完成签名这一刻已知私钥可用，即使 Keychain 读回因瞬时错误失败也不能误报“需重新签名”。
        markLocalCertificateReady(for: completed.id)

        let secrets = await loadAccountSecrets(for: accounts)
        guard secrets.isEmpty == false || accounts.isEmpty else { return }
        accountSecrets = secrets
        fullAccountEmails = secrets.mapValues(\.email)
        await refreshCertAvailability()
        // 成功签名是比一次短暂 Keychain 读取更强的事实；保留该确定状态直到下次完整加载复核。
        markLocalCertificateReady(for: completed.id)
    }

    /// 单项签名与单项续签写入和「续签全部」相同的轮次语法。
    /// 日志页/导出页只解析这一份格式，耗时取单调时钟实测值。
    private func appendSingleOperationRound(
        operation: RenewalRoundOperation,
        app: AppRecord,
        startedAt: Date,
        startedAtUptime: TimeInterval,
        outcome: RenewalRoundItem.Outcome,
        failure: ImportFailure? = nil,
        networkRoute: OperationNetworkRoute? = nil,
        profileOnly: Bool? = nil
    ) async {
        let duration = max(0, ProcessInfo.processInfo.systemUptime - startedAtUptime)
        let endedAt = Date()
        let item = RenewalRoundItem(
            appName: app.displayName,
            outcome: outcome,
            duration: duration,
            profileExpirationDate: outcome == .succeeded
                ? AppSigningPresentationHelpers.effectiveExpirationDate(for: app)
                : nil,
            failureCode: failure?.code,
            failureReason: failure?.reason,
            failureRecovery: failure?.recovery,
            profileOnly: profileOnly
        )
        let summary = RenewalRoundSummary(
            roundNumber: 0,
            triggerSource: .manual,
            operation: operation,
            startedAt: startedAt,
            endedAt: endedAt,
            items: [item],
            measuredDuration: duration,
            networkRoute: networkRoute
        )
        let hasFailure = outcome == .failed || outcome == .needsAction
        let category: SealLogEntry.Category
        switch operation {
        case .singleSigning, .certificateSigning: category = .signing
        case .singleUpdate: category = .installation
        case .singleInstallation: category = .installation
        case .singleRenewal, .batchRenewal: category = .renewal
        }
        try? await logStore?.append(
            category: category,
            level: hasFailure ? .warning : .info,
            message: summary.humanReadableMessage(),
            code: failure?.code,
            operationResult: outcome == .succeeded ? .success : outcome == .failed ? .failure : nil,
            operationSummary: summary
        )
    }

    /// 一次读完所有账号的密钥 —— 邮箱显示与「本机证书状态」都从这里派生。
    ///
    /// 两者共用一次读取是**刻意的**：它们本来就要一起用，分两次读会把 N 个账号的
    /// 钥匙串访问翻倍（旧实现只为邮箱读一次，本轮的证书状态就是搭这趟车）。
    private func loadAccountSecrets(
        for accounts: [AppleAccountRecord]
    ) async -> [UUID: AccountSecret] {
        guard let keychain else { return [:] }
        var values: [UUID: AccountSecret] = [:]
        for account in accounts {
            guard let secret = try? await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else { continue }
            values[account.id] = secret
        }
        return values
    }

    func refreshUnsignedApps() async {
        await load(force: true)
    }

    /// - Parameter userInitiated: 是否由用户主动触发。
    ///
    ///   ⚠️ **默认 `false`**（2026-09-25 改）：三个调用点（启动 / 回前台 / 下拉刷新）本来
    ///   全都显式传 `false`，而设备查询失败在「刚启动、通道还没就绪」时是**预期**现象
    ///   （真机构建 37：三次 `SEAL-INSTALL-707` 全部落在冷启动或自替换重启后的十几秒内，
    ///   同一次会话稍后就自愈）。⇒ 默认值必须在「**不打扰用户**」的那一侧；想弹阻断式提示
    ///   必须**显式**传 `true` —— 否则将来谁调用不带参数的版本，都会突然给用户弹窗。
    func refreshInstalledApps(
        userInitiated: Bool = false,
        retryDeviceRecordRecovery: Bool = false,
        isPullToRefresh: Bool = false
    ) async {
        if operationCoordinator?.blockingLease(for: .updatingApp)?.kind == .maintainingStorage {
            installedAppRefreshPendingAfterOperation = true
            pendingInventoryPull = pendingInventoryPull || isPullToRefresh
            if retryDeviceRecordRecovery {
                pendingWiFiVerification = true
                installedRecordRecoveryPendingAfterOperation = true
                installedRecordRecoveryRequiresDeviceFallback = true
            }
            return
        }
        installedAppRefreshInProgressCount += 1
        defer {
            installedAppRefreshInProgressCount -= 1
            if installedAppRefreshInProgressCount == 0 {
                resumePendingInstalledAppWork()
            }
        }
        await load(force: true)
        let duplicateChanged = await removeDuplicateInstalledRecords(installedApps)
        if duplicateChanged { await load(force: true) }
        schedulePostInstallInventoryCheck()
        var verifyListedApps = isPullToRefresh || userInitiated
        if !verifyListedApps && retryDeviceRecordRecovery && lastInventoryPathUsedWiFi == true {
            verifyListedApps = await permitsAutomaticDeviceMaintenance()
        }
        let (unresolved, missingAfterObservation) = await reconcileInstalledAppsFromLocalSnapshot(
            verifyListedApps: verifyListedApps
        )
        var locallyChanged = false
        for app in missingAfterObservation {
            guard !Task.isCancelled, operationCoordinator?.hasDeviceSessionConflict != true else {
                installedAppRefreshPendingAfterOperation = true
                pendingInventoryPull = pendingInventoryPull || isPullToRefresh
                break
            }
            if await markMissingOnDevice(app) { locallyChanged = true }
        }
        if locallyChanged { await load(force: true) }
        // Pull-to-refresh is an explicit device query, even when its errors are silent.
        if !userInitiated && !isPullToRefresh {
            guard await permitsAutomaticDeviceMaintenance() else {
                // Wi-Fi 预热、描述文件扫描仍不允许在蜂窝上自动发起。仅有未决记录时，
                // 用已有回环做一次只读清单核验，失败或阳性对照缺失都保留原记录。
                var changed = false
                if !unresolved.isEmpty, installedAppScanner != nil, isApplicationForeground,
                   !hasActiveBackgroundKeepAliveWork, !isLaunchingRenewalShortcut,
                   lastDeviceInventoryFailureAt.map({ Date().timeIntervalSince($0) >= Self.deviceInventoryFailureCooldown }) ?? true {
                    let tunnels = await DeviceTunnelLink.shortcutTunnelSnapshot()
                    if InstalledAppRefreshProbePolicy.canProbeUnresolvedInventory(
                        hasCandidates: !unresolved.isEmpty, foreground: isApplicationForeground,
                        busy: hasActiveBackgroundKeepAliveWork || isLaunchingRenewalShortcut || Task.isCancelled,
                        hasTunnel: tunnels?.isEmpty == false
                    ) {
                        let removed = await reconcileInstalledAppsWithDevice(userInitiated: false, records: unresolved)
                        changed = changed || removed
                    }
                }
                if case .completed(changed: true) = await maintenanceJob?.restoreLocalRecords() {
                    changed = true
                }
                if changed { await load(force: true) }
                return
            }
        }
        if retryDeviceRecordRecovery {
            installedRecordRecoveryPendingAfterOperation = true
            installedRecordRecoveryRequiresDeviceFallback = true
        }
        let changed: Bool
        if unresolved.isEmpty {
            changed = duplicateChanged
        } else {
            // 设备清单不可用时不要「失败 → 立即重排 → 再失败」地紧循环。
            // 真机日志（1.0.3.106）曾在 1 秒内重复写 1609 次 SEAL-INSTALL-707。
            if !retryDeviceRecordRecovery, !userInitiated, !isPullToRefresh, let lastFailure = lastDeviceInventoryFailureAt,
               Date().timeIntervalSince(lastFailure) < Self.deviceInventoryFailureCooldown {
                changed = duplicateChanged
            } else {
                let deviceChanged = await reconcileInstalledAppsWithDevice(userInitiated: userInitiated, records: unresolved)
                if isPullToRefresh && installedAppRefreshPendingAfterOperation { pendingInventoryPull = true }
                changed = duplicateChanged || deviceChanged
            }
        }
        if changed {
            await load(force: true)
        }
        // 每次刷新都做本机轻量恢复，补齐“只丢了部分记录”的情况；它不走设备隧道。
        // profile 元数据仅在没有前台事务时补充，不能让后台检查挡住用户操作。
        installedRecordRecoveryPendingAfterOperation = true
        installedRecordRecoveryRetryArmed = true
        _ = scheduleInstalledRecordRecovery()
    }

    @discardableResult
    private func scheduleInstalledRecordRecovery() -> Bool {
        guard let maintenanceJob,
              installedRecordRecoveryTask == nil,
              maintenanceJob.hasActiveWork == false else {
            return false
        }
        installedRecordRecoveryTask = Task { [weak self, maintenanceJob] in
            let localAttempt = await maintenanceJob.restoreLocalRecords()
            guard let self else { return }
            if case .completed(changed: true) = localAttempt {
                await self.load(force: true)
            }
            let requiresDeviceFallback = self.installedRecordRecoveryRequiresDeviceFallback
            if case .unavailable = localAttempt, requiresDeviceFallback == false {
                self.installedRecordRecoveryTask = nil
                return
            }
            let attempt: AppMaintenanceJob.RecordRecoveryAttempt
            attempt = await maintenanceJob.restoreInstalledApps(
                logEmptyResult: requiresDeviceFallback
            )
            self.installedRecordRecoveryTask = nil
            switch attempt {
            case .completed(let changed):
                self.installedRecordRecoveryPendingAfterOperation = false
                self.installedRecordRecoveryRetryArmed = false
                self.installedRecordRecoveryRequiresDeviceFallback = false
                if changed {
                    await self.load(force: true)
                }
            case .unavailable:
                self.installedRecordRecoveryRetryArmed = false
                self.installedRecordRecoveryRequiresDeviceFallback = false
            case .failed(let changed):
                self.installedRecordRecoveryPendingAfterOperation = false
                self.installedRecordRecoveryRetryArmed = false
                self.installedRecordRecoveryRequiresDeviceFallback = false
                if changed {
                    await self.load(force: true)
                }
            case .skipped, .aborted:
                self.installedRecordRecoveryPendingAfterOperation = true
                self.installedRecordRecoveryRetryArmed = true
                guard maintenanceJob.hasActiveWork == false,
                      self.operationCoordinator?.hasActiveLease != true else { break }
                // 延迟重试，避免维护任务被跳过时立即重排形成紧循环。
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    self?.resumePendingInstalledAppWork()
                }
            }
        }
        return true
    }

    func resumePendingInstalledAppWork() {
        guard installedAppRefreshInProgressCount == 0 else {
            return
        }
        if installedAppRefreshPendingAfterOperation {
            // Both refresh completion and lease release enter here. Keep the
            // pending bit until the scan and any record updates can proceed.
            guard operationCoordinator?.shouldDeferInstalledAppRefresh != true else { return }
            installedAppRefreshPendingAfterOperation = false
            Task { [weak self] in
                await Task.yield()
                guard let self else { return }
                let pull = self.pendingInventoryPull
                self.pendingInventoryPull = false
                let verify = self.pendingWiFiVerification
                self.pendingWiFiVerification = false
                await self.refreshInstalledApps(userInitiated: false, retryDeviceRecordRecovery: verify, isPullToRefresh: pull)
            }
            return
        }
        guard installedRecordRecoveryPendingAfterOperation,
              installedRecordRecoveryRetryArmed else {
            return
        }
        _ = scheduleInstalledRecordRecovery()
    }

    /// Adding a certificate or refreshing an account can identify apps already present on the device.
    func refreshInstalledRecordsAfterSigningIdentityChange() {
        refreshImportedCertificateExpiryFallbacks()
        installedRecordRecoveryPendingAfterOperation = true
        installedRecordRecoveryRetryArmed = true
        installedRecordRecoveryRequiresDeviceFallback = true
        if installedAppRefreshInProgressCount > 0 {
            installedAppRefreshPendingAfterOperation = true
            return
        }
        _ = scheduleInstalledRecordRecovery()
    }

    private func refreshImportedCertificateExpiryFallbacks() {
        importedCertificateExpiryGeneration &+= 1
        let generation = importedCertificateExpiryGeneration
        let missingProfile = apps.filter {
            $0.belongsInInstalledList && $0.usesImportedSigningCertificate
                && $0.expiryDate == nil && $0.provisioningProfileExpirationDate == nil
        }
        guard !missingProfile.isEmpty else {
            if !importedCertificateExpiryFallbacks.isEmpty { importedCertificateExpiryFallbacks = [:] }
            return
        }
        Task { [weak self] in
            let expiries = await Task.detached(priority: .utility) {
                let certificates = (try? ImportedSigningCertificate.loadAll()) ?? []
                return missingProfile.reduce(into: [UUID: Date]()) { result, app in
                    result[app.id] = ImportedSigningCertificate.matching(app, in: certificates)?.expires
                }
            }.value
            guard let self, self.importedCertificateExpiryGeneration == generation,
                  self.importedCertificateExpiryFallbacks != expiries else { return }
            self.importedCertificateExpiryFallbacks = expiries
        }
    }

    /// 设备安装命令迟到成功、但对应本地记录已被移除时，按已安装应用清单补回记录。
    func requestInstalledRecordRecoveryAfterInstallSettlement() {
        if batchRefreshSession?.items.contains(where: { $0.state == .awaitingInstallationConfirmation }) == true {
            Task { [weak self] in
                await self?.reloadPendingBatchResult()
                self?.restorePendingBatchResultIfNeeded(replacingRestoredSession: true)
            }
        }
        installedRecordRecoveryPendingAfterOperation = true
        installedRecordRecoveryRetryArmed = true
        installedRecordRecoveryRequiresDeviceFallback = true
        if installedAppRefreshInProgressCount > 0 {
            installedAppRefreshPendingAfterOperation = true
            return
        }
        _ = scheduleInstalledRecordRecovery()
    }

    func resumeInterruptedInstallations() {
        guard pendingNativeInstallRecoveryTask == nil, let signingCoordinator else { return }
        let pending = apps.filter {
            !$0.isSeal && (!$0.signedArtifactUsesImportedCertificate || SignedArtifactSnapshot.pendingPairedCertificateInstall($0))
                && ($0.pendingSignedSnapshot?.installAttemptID != nil
                    || $0.lastInstallFailureCode == "SEAL-INSTALL-702p"
                    || $0.lastInstallFailureCode == "SEAL-INSTALL-702t")
        }
        guard !pending.isEmpty else { return }
        pendingNativeInstallRecoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pendingNativeInstallRecoveryTask = nil }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(Int(InstallRecoveryJournalEntry.confirmationGrace) + 15))
            var waiting = pending
            while !waiting.isEmpty && clock.now < deadline {
                var remaining: [AppRecord] = []
                for app in waiting {
                    guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                    let lease = if let operationCoordinator = self.operationCoordinator {
                        operationCoordinator.begin(.installing, appID: app.id, accountID: app.accountID)
                    } else {
                        Optional(OperationCoordinator.Lease.uncoordinated(.installing, appID: app.id, accountID: app.accountID))
                    }
                    guard let lease else {
                        remaining.append(app)
                        continue
                    }
                    do {
                        defer { self.releaseOperation(lease) }
                        if try await signingCoordinator.resumePendingNativeInstall(appID: app.id) != nil {
                            await self.load(force: true)
                        }
                    } catch is CancellationError {
                        return
                    } catch let failure as ImportFailure
                        where MinimuxerInstallChannel.isWaitingForInstallResult(failure) {
                        remaining.append(app)
                    } catch {
                        try? await self.logStore?.append(
                            category: .installation, level: .warning,
                            message: "自动恢复安装：\(ErrorDiagnosticFormatter.diagnostic(for: error))"
                        )
                    }
                }
                waiting = remaining
                if !waiting.isEmpty {
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                }
            }
        }
    }

    /// Reopening a drawer may reconcile a previous submission but never starts another one.
    func resumeSubmittedOTA(for app: AppRecord) {
        guard signingSession == nil, selectedOperationApp?.id == app.id,
              SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app) else { return }
        let signed = SignedArtifactSnapshot.installationValidationRecord(from: app)
        var session = SigningSession(app: app, requestedBundleIdentifier: signed.mappedBundleIdentifier,
                                     selectedCertificateSerialNumber: signed.certificateSerialNumber,
                                     isInstallationOnly: true, status: .awaitingInstallation(app))
        session.otaSubmittedArtifact = app
        session.otaSubmittedAt = app.pendingSignedSnapshot?.otaSubmittedAt ?? Date()
        session.usesPublicOTA = app.pendingSignedSnapshot?.usesPublicOTA == true
        _ = consumeSourceInstallRequest(for: app.id)
        signingSession = session
        if SignedArtifactSnapshot.canRecheckUnconfirmedOTA(app, now: Date()) {
            let id = session.id
            Task { [weak self] in
                await self?.checkSubmittedOTA(sessionID: id)
                guard self?.signingSession?.id == id else { return }
                self?.recheckLocalOTAInstallations()
            }
            return
        }
        recheckLocalOTAInstallations()
    }

    func checkSubmittedOTA(sessionID: UUID) async {
        guard let maintenanceJob, signingSession?.id == sessionID,
              let expected = signingSession?.otaSubmittedArtifact else { return }
        let confirmation = await maintenanceJob.restoreConfirmedOTAInstallations()
        await load(force: true, settleOTAOnLoad: true)
        guard signingSession?.id == sessionID, signingSession?.otaSubmittedArtifact != nil,
              case .completed = confirmation,
              SignedArtifactSnapshot.canRecheckUnconfirmedOTA(expected, now: Date()) else { return }
        await restoreUninstalledPackage(expected, sessionID: sessionID)
    }

    /// Only reopen/check can get here. Closing the drawer and background polling
    /// must leave the system handoff alone. Never resubmit an install here.
    private func restoreUninstalledPackage(_ expected: AppRecord, sessionID: UUID) async {
        guard let appStore, let installRecoveryJournal, let operationCoordinator,
              let bundle = expected.signedArtifactBundleIdentifier, !bundle.isEmpty,
              let hash = expected.signedIPASHA256, let attempt = expected.pendingSignedSnapshot?.installAttemptID,
              let lease = operationCoordinator.begin(.updatingApp, appID: expected.id) else { return }
        defer { operationCoordinator.end(lease) }
        func canInspect() -> Bool {
            !Task.isCancelled && signingSession?.id == sessionID && signingSession?.otaSubmittedArtifact != nil
                && selectedOperationApp?.id == expected.id && UIApplication.shared.applicationState == .active
                && !SealLocalOTAInstaller.shared.isSupplyingInstallation(for: bundle)
                && !SealLocalOTAInstaller.shared.hasSubmitted(bundleID: bundle, artifactSHA256: hash)
                && !MinimuxerInstallChannel.nativeInstallCommandIsActive()
        }
        do {
            guard canInspect(), let entry = try await installRecoveryJournal.entries().first(where: {
                $0.appRecordID == expected.id && $0.attemptID == attempt && $0.bundleIdentifier == bundle
            }), entry.phase == .awaitingDeviceConfirmation,
               entry.selfOTASubmitter != InstallRecoveryJournalEntry.processToken else { return }
            let scanner = InstalledAppScanner()
            let copy = await scanner.installedCopy(for: bundle)
            var missing = false
            // A complete inventory is necessary to infer absence, never to read a known copy.
            if copy == nil {
                guard let snapshot = await scanner.installedIdentifiers(),
                      let control = Bundle.main.bundleIdentifier, snapshot.contains(control.lowercased()),
                      !snapshot.contains(bundle.lowercased()) else { return }
                missing = await scanner.confirmedMissingApplications([bundle], firstSnapshot: snapshot).contains(bundle)
            }
            let records = try await appStore.fetchAll()
            let previous = records.first { $0.id == (entry.replacesInstalledRecordID ?? expected.id) }
            guard let latest = records.first(where: { $0.id == expected.id }),
                  let ready = SignedArtifactSnapshot.afterUnconfirmedOTACheck(
                    latest, expected: expected, entry: entry, confirmedMissing: missing,
                    installedMarker: nil, now: Date(), installedCopy: copy, previous: previous
                  ), canInspect(),
                  entry.artifactMarker.map({ !SealInstalledAppMarker.isArtifactDeclared($0) }) ?? true,
                  try await appStore.saveReconciled(ready, ifCurrent: latest) else { return }
            _ = try await installRecoveryJournal.removeUnconfirmedOrphan(entry)
            try? await logStore?.append(category: .installation, level: .info,
                message: missing ? "未检测到目标应用，已保留签名包。" : "核对到其他安装版本，已保留原应用和本次签名包。")
        } catch {
            try? await logStore?.append(category: .installation, level: .warning,
                                        message: "核对待安装记录失败，稍后重新检查。")
        }
        await load(force: true, settleOTAOnLoad: true)
        guard signingSession?.id == sessionID, signingSession?.otaSubmittedArtifact != nil,
              apps.contains(where: { $0.id == expected.id && $0.signedArtifactStatus == .available
                  && $0.signedIPASHA256 == hash && $0.pendingSignedSnapshot?.installAttemptID == nil }) else { return }
        signingSession = nil
    }

    /// Keep checking the current OTA handoff until iOS registers the signed
    /// artifact or the local host can no longer observe that handoff.
    func recheckLocalOTAInstallations() {
        guard localOTAReconciliationTask == nil, let maintenanceJob else { return }
        localOTAReconciliationTask = Task { [weak self, maintenanceJob] in
            defer { self?.localOTAReconciliationTask = nil }
            let clock = ContinuousClock()
            let started = clock.now
            await self?.load()
            var nextInventoryRecovery = started.advanced(by: .seconds(8))
            while !Task.isCancelled, let self, SigningCoordinator.canContinueCurrentRound() {
                let confirmation = await maintenanceJob.restoreConfirmedOTAInstallations()
                if case .completed(changed: true) = confirmation {
                    await self.load(force: true, settleOTAOnLoad: true)
                }
                if await self.finishConfirmedCertificateInstallIfNeeded() { continue }
                let hasPending = self.apps.contains {
                    SignedArtifactSnapshot.shouldWaitForSubmittedOTA($0)
                        && $0.pendingSignedSnapshot?.installAttemptID != nil
                }
                guard hasPending || self.signingSession?.otaSubmittedAt != nil else { return }
                if clock.now >= nextInventoryRecovery {
                    nextInventoryRecovery = clock.now.advanced(by: .seconds(25))
                    if case .completed(changed: true) = await maintenanceJob.restoreLocalRecords() {
                        await self.load(force: true, settleOTAOnLoad: true)
                    }
                }
                let elapsed = started.duration(to: clock.now)
                var hasActiveHandoff = false
                if let session = self.signingSession, let artifact = session.otaSubmittedArtifact {
                    let bundleID = artifact.signedArtifactBundleIdentifier
                    if session.usesPublicOTA {
                        // 公网由系统下载，不会产生本机供包会话。普通 IPA 保持验证进度，直到
                        // 真实安装记录转正或超出本次等待预算。自更新由新进程核验。
                        hasActiveHandoff = SignedArtifactSnapshot.waitForPublicInstall(
                            isSelf: SelfInstallAutoBackground.isCurrentBundle(bundleID),
                            submittedAt: session.otaSubmittedAt, now: Date()
                        )
                    } else if let bundleID {
                        hasActiveHandoff = SealLocalOTAInstaller.shared.isSupplyingInstallation(for: bundleID)
                    }
                    if !hasActiveHandoff, case .running = session.status {
                        // 供包结束只说明 HTTP 会话结束。普通应用仍由系统安装，继续计时和核验。
                        self.signingSession?.status = .awaitingInstallation(artifact)
                        if SelfInstallAutoBackground.isCurrentBundle(bundleID) {
                            await self.recordCertificateSigning(session, app: artifact, outcome: .awaitingConfirmation)
                        }
                    }
                }
                // The polling budget belongs to a submission, not to a drawer or an older task.
                let now = Date()
                let checking = self.apps.contains {
                    guard SignedArtifactSnapshot.shouldWaitForSubmittedOTA($0) else { return false }
                    guard let submitted = $0.pendingSignedSnapshot?.otaSubmittedAt else {
                        return $0.pendingSignedSnapshot?.installAttemptID != nil && elapsed < .seconds(170)
                    }
                    return SignedArtifactSnapshot.isWithinOTACheckWindow(submitted, now: now)
                }
                if let session = self.signingSession, let submitted = session.otaSubmittedAt,
                   !hasActiveHandoff, !SignedArtifactSnapshot.isWithinOTACheckWindow(submitted, now: now),
                   !session.otaVerificationPaused {
                    self.signingSession?.otaVerificationPaused = true
                }
                let observing = self.signingSession?.otaSubmittedAt != nil && self.signingSession?.otaVerificationPaused == false
                guard hasActiveHandoff || checking || observing else { return }
                let seconds = elapsed < .seconds(30) ? 1 : 2
                do { try await Task.sleep(for: .seconds(seconds)) }
                catch { return }
            }
        }
    }

    @discardableResult
    private func finishConfirmedCertificateInstallIfNeeded() async -> Bool {
        guard var session = signingSession, session.otaSubmittedAt != nil,
              let expected = session.otaSubmittedArtifact,
              !SelfInstallAutoBackground.isCurrentBundle(expected.signedArtifactBundleIdentifier),
              let installed = apps.first(where: {
                  SignedArtifactSnapshot.confirmsInstalledOTA($0, expected: expected)
              }) else { return false }
        if let bundleID = expected.signedArtifactBundleIdentifier {
            SealLocalOTAInstaller.shared.confirmInstalled(bundleID: bundleID)
        }
        session.otaVerificationPaused = false
        session.otaSubmittedAt = nil
        session.otaSubmittedArtifact = nil
        session.status = .succeeded(installed)
        signingSession = session
        await recordCertificateSigning(session, app: installed, outcome: .succeeded)
        return true
    }

    private func recordCertificateSigning(
        _ session: SigningSession, app: AppRecord, outcome: RenewalRoundItem.Outcome, failure: ImportFailure? = nil
    ) async {
        let isInstallFailure = failure.map {
            $0.code.hasPrefix("SEAL-OTA-") || $0.code.hasPrefix("SEAL-INSTALL-")
        } ?? false
        let recordedFailure = if isInstallFailure, let failure {
            ImportFailure(title: "安装失败", reason: "安装阶段：" + failure.reason,
                          recovery: failure.recovery, code: failure.code)
        } else { failure }
        await appendSingleOperationRound(
            operation: .certificateSigning, app: app, startedAt: session.startedAt,
            startedAtUptime: session.startedAtUptime, outcome: outcome, failure: recordedFailure
        )
    }

    private func observeInstalledMarkers(in records: [AppRecord]) {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: Self.observedInstallMarkersKey) as? [String: String] ?? [:]
        var observed: [String: String] = [:]
        for app in records where !app.isSeal && app.belongsInInstalledList {
            guard let bundleID = installedBundleIdentifier(for: app) else { continue }
            let key = app.id.uuidString
            let token = Self.installMarkerObservation(bundleID: bundleID, installedAt: app.lastInstalledAt)
            if previous[key] == token ||
                (app.pendingSignedSnapshot == nil && SealInstalledAppMarker.isDeclared(for: bundleID)) {
                observed[key] = token
            }
        }
        if observed != previous { defaults.set(observed, forKey: Self.observedInstallMarkersKey) }
    }

    private static func installMarkerObservation(bundleID: String, installedAt: Date?) -> String {
        "\(bundleID.lowercased())|\(installedAt?.timeIntervalSinceReferenceDate ?? 0)"
    }

    // 在安装保护期内卸载后，保护期结束主动复查一次，避免只能靠下一次前台事件刷新。
    private func schedulePostInstallInventoryCheck() {
        guard inventoryGraceTask == nil else { return }
        let now = Date()
        let remaining = installedApps.compactMap { app -> TimeInterval? in
            guard !app.isSeal, let installed = app.lastInstalledAt else { return nil }
            let age = now.timeIntervalSince(installed)
            guard age >= 0, age < InstalledAppRefreshProbePolicy.postInstallVisibilityGrace else { return nil }
            return InstalledAppRefreshProbePolicy.postInstallVisibilityGrace - age
        }.min()
        guard let remaining else { return }
        inventoryGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining + 0.2))
            guard let self else { return }
            self.inventoryGraceTask = nil
            guard !Task.isCancelled, self.isApplicationForeground else { return }
            await self.refreshInstalledApps()
        }
    }

    private func reconcileInstalledAppsFromLocalSnapshot(verifyListedApps: Bool) async -> (unresolved: [AppRecord], missingAfterObservation: [AppRecord]) {
        let scanner = InstalledAppScanner()
        let installedBundleIdentifiers = await scanner.installedIdentifiers() ?? []
        let candidates = reconcileInstalledAppsFromMarkers(
            installedApps, installedBundleIdentifiers: installedBundleIdentifiers, verifyListedApps: verifyListedApps
        )
        let absentIDs = candidates.compactMap { app -> String? in
            guard let id = installedBundleIdentifier(for: app),
                  !installedBundleIdentifiers.contains(id.lowercased()) else { return nil }
            return id
        }
        let confirmed = await scanner.confirmedMissingApplications(absentIDs, firstSnapshot: installedBundleIdentifiers)
        guard !candidates.isEmpty, let sealBundleID = Bundle.main.bundleIdentifier,
              (installedBundleIdentifiers.contains(sealBundleID.lowercased()) ||
               SealInstalledAppMarker.isDeclared(for: sealBundleID)),
              operationCoordinator?.hasDeviceSessionConflict != true else {
            return (candidates, [])
        }
        let observed = UserDefaults.standard.object(forKey: Self.observedInstallMarkersKey) as? [String: String] ?? [:]
        var unresolved: [AppRecord] = []
        var missing: [AppRecord] = []
        for app in candidates {
            guard app.pendingSignedSnapshot == nil,
                  let bundleID = installedBundleIdentifier(for: app),
                  !InstalledAppRefreshProbePolicy.contains(bundleID, in: installedBundleIdentifiers),
                  confirmed.contains(bundleID) || missingObservedMarker(app, bundleIdentifier: bundleID, observed: observed) else {
                unresolved.append(app)
                continue
            }
            missing.append(app)
        }
        return (unresolved, missing)
    }

    private func missingObservedMarker(_ app: AppRecord, bundleIdentifier: String, observed: [String: String]) -> Bool {
        observed[app.id.uuidString] == Self.installMarkerObservation(bundleID: bundleIdentifier, installedAt: app.lastInstalledAt)
            && !SealInstalledAppMarker.isDeclared(for: bundleIdentifier)
    }

    private func reconcileInstalledAppsFromMarkers(
        _ records: [AppRecord], installedBundleIdentifiers: Set<String>, verifyListedApps: Bool
    ) -> [AppRecord] {
        records.filter { app in
            guard app.isSeal == false,
                  InstalledAppRefreshProbePolicy.canReconcileAbsence(lastInstalledAt: app.lastInstalledAt),
                  let bundleIdentifier = installedBundleIdentifier(for: app) else { return false }
            guard app.pendingSignedSnapshot == nil, app.signedArtifactStatus != .awaitingVerification else { return false }
            // 两种签名共用同一套核验。注册标记可能滞后，不能据此跳过设备清单。
            return verifyListedApps || !InstalledAppRefreshProbePolicy.contains(bundleIdentifier, in: installedBundleIdentifiers)
        }
    }

    private func reconcileInstalledAppsWithDevice(userInitiated: Bool, records installedRecords: [AppRecord]) async -> Bool {
        guard installedRecords.isEmpty == false else { return false }

        // InstallationProxy reads run independently from misagent profile operations. The full
        // snapshot is collected first; record changes are deferred below during an install so
        // an app partway through installation cannot look absent.

        var mutations: [Bool] = []
        do {
            // 🔴 **阳性对照**：Lockdown 的 `isAppInstalled` 会把 RPC 失败与「没查到」
            // 返回成同一个空结果，通道半坏时可能对每个 Bundle ID 静默答「没装」。
            // 因此必须先确认 Seal 自己仍在设备清单里，之后才允许更新任何记录。
            // 本机完整快照可离线完成这一步；快照不可用时才走设备 verifier。
            //
            // 同时遵守「先问完、再动手」：先收集全部缺失项，查询中断时不做部分清理。
            guard let controlBundleID = Bundle.main.bundleIdentifier,
                  controlBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                try? await logStore?.append(
                    category: .system,
                    level: .warning,
                    message: "已安装页设备核验中止：拿不到阳性对照的 Bundle ID ⇒ 本轮一条记录都不删。",
                    code: "SEAL-INSTALL-739"
                )
                return false
            }

            let inventoryRecords = installedApps
            let deviceSnapshot: [DeviceInstalledApplicationSummary]?
            if let installedAppScanner {
                if operationCoordinator?.hasConflict(for: .scanningDeviceInventory) == true {
                    installedAppRefreshPendingAfterOperation = true
                    return false
                }
                guard let snapshot = await installedAppScanner.scanUserApplications() else {
                    if operationCoordinator?.hasConflict(for: .scanningDeviceInventory) == true {
                        installedAppRefreshPendingAfterOperation = true
                    }
                    lastDeviceInventoryFailureAt = Date()
                    try? await logStore?.append(
                        category: .system,
                        level: .warning,
                        message: "已安装页完整设备清单不可用；本轮保留现有记录，不继续发起逐应用查询。",
                        code: "SEAL-INSTALL-707"
                    )
                    if userInitiated {
                        alertFailure = ImportFailure(
                            title: "无法读取已安装应用",
                            reason: "设备没有返回完整应用清单，本轮没有更改已安装记录。",
                            recovery: "请检查网络和\(SealVPNRoutePolicy.activeTunnelName)后重试",
                            code: "SEAL-INSTALL-707"
                        )
                    }
                    return false
                }
                lastDeviceInventoryFailureAt = nil
                deviceSnapshot = snapshot
            } else {
                deviceSnapshot = nil
            }
            let deviceBundleIdentifiers = deviceSnapshot.map { snapshot in
                Set(snapshot.compactMap {
                    InstalledAppRefreshProbePolicy.normalizedBundleIdentifier($0.bundleIdentifier)
                })
            }
            let controlInstalled: Bool
            if let deviceBundleIdentifiers {
                controlInstalled = InstalledAppRefreshProbePolicy.hasPositiveControl(
                    controlBundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                    installedBundleIdentifiers: Array(deviceBundleIdentifiers)
                )
            } else {
                controlInstalled = try await InstalledAppDeviceVerifier.isInstalled(
                    bundleIdentifier: controlBundleID,
                    operationCoordinator: operationCoordinator
                )
            }
            guard controlInstalled else {
                try? await logStore?.append(
                    category: .system,
                    level: .warning,
                    message: "已安装页设备核验中止：阳性对照未通过（\(controlBundleID) 被答成未安装）⇒ 通道此刻不可信，本轮一条记录都不删。",
                    code: "SEAL-INSTALL-739"
                )
                return false
            }

            if let deviceSnapshot {
                updateJITPermissions(deviceSnapshot, records: inventoryRecords)
            }

            // 两种清单路径都先核实 Seal 阳性对照，再完整收集缺失项，最后才改记录。
            // 这样查询失败或通道给出假阴性时，不会先删重复记录或只删列表的一部分。
            var missingOnDevice: [AppRecord] = []
            if let deviceBundleIdentifiers {
                missingOnDevice = installedRecords.filter { app in
                    guard app.isSeal == false,
                          let bundleIdentifier = installedBundleIdentifier(for: app) else {
                        return false
                    }
                    return InstalledAppRefreshProbePolicy.contains(
                        bundleIdentifier,
                        in: deviceBundleIdentifiers
                    ) == false
                }
            } else {
                for app in installedRecords {
                    guard let bundleIdentifier = installedBundleIdentifier(for: app) else { continue }

                    let existsOnDevice = try await InstalledAppDeviceVerifier.isInstalled(
                        bundleIdentifier: bundleIdentifier,
                        operationCoordinator: operationCoordinator
                    )
                    if existsOnDevice == false {
                        missingOnDevice.append(app)
                    }
                }
            }

            if operationCoordinator?.hasDeviceSessionConflict == true {
                installedAppRefreshPendingAfterOperation = true
                return false
            }

            // 导入与已安装 IPA 相同（签名后的 Bundle ID 一致）会残留多条相同身份的记录，
            // iOS 无法并存同 Bundle ID 的应用，这里按身份合并去重，只保留真实存在的一条。
            mutations.append(await removeDuplicateInstalledRecords(installedRecords))
            for app in missingOnDevice {
                mutations.append(await markMissingOnDevice(app))
            }
            return InstalledAppRefreshPolicy.requiresReload(after: mutations)
        } catch {
            if InstalledAppRefreshFailure.shouldLogDiagnostic(for: error) {
                try? await logStore?.append(
                    category: .system,
                    level: .warning,
                    message: "已安装页设备核验未完成，已保留当前列表，本轮未删除任何记录。诊断：\(InstalledAppRefreshFailure.diagnostic(for: error))",
                    code: "SEAL-INSTALL-707"
                )
            }
            if userInitiated {
                alertFailure = ImportFailure(
                    title: "\u{65E0}\u{6CD5}\u{5237}\u{65B0}\u{5DF2}\u{5B89}\u{88C5}\u{5E94}\u{7528}",
                    reason: "\u{672A}\u{80FD}\u{4ECE}\u{8BBE}\u{5907}\u{8BFB}\u{53D6}\u{771F}\u{5B9E}\u{5DF2}\u{5B89}\u{88C5}\u{5E94}\u{7528}\u{72B6}\u{6001}\u{3002}",
                    recovery: "请检查回环连接后重试",
                    code: "SEAL-INSTALL-707"
                )
            }
        }
        return InstalledAppRefreshPolicy.requiresReload(after: mutations)
    }

    /// 外部卸载后回到普通待签名导入状态：保留源 IPA、清理可再生的签名包缓存。
    /// 源包缺失时保留唯一可安装的签名包；`delete(_:)` 仍表示删除整条本地资料。
    private func markMissingOnDevice(_ app: AppRecord) async -> Bool {
        guard let appStore, let fileStore else { return false }
        let lease: OperationCoordinator.Lease
        if let operationCoordinator {
            guard let acquired = operationCoordinator.begin(.maintainingStorage, appID: app.id) else {
                installedAppRefreshPendingAfterOperation = true
                return false
            }
            lease = acquired
        } else {
            lease = .uncoordinated(.maintainingStorage, appID: app.id, accountID: nil)
        }
        defer { releaseOperation(lease) }

        // A device scan can complete after an install or a newer reconciliation has committed.
        guard app.belongsInInstalledList,
              app.pendingSignedSnapshot == nil,
              InstalledAppRefreshProbePolicy.canReconcileAbsence(lastInstalledAt: app.lastInstalledAt) else {
            return false
        }
        let sourceURL = try? await fileStore.fileURL(relativePath: app.ipaRelativePath)
        let sourceValues = sourceURL.flatMap {
            try? $0.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        }
        let hasResignableSource = sourceURL?.lastPathComponent == "Original.ipa"
            && sourceValues?.isRegularFile == true
            && (sourceValues?.fileSize ?? 0) > 0
        let signedURL = try? await fileStore.fileURL(relativePath: "Apps/\(app.id.uuidString)/Signed.ipa")
        let signedValues = signedURL.flatMap {
            try? $0.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        }
        let hasReusableSignedArtifact = app.hasSignedArtifact
            && signedURL?.lastPathComponent == "Signed.ipa"
            && signedValues?.isRegularFile == true
            && (signedValues?.fileSize ?? 0) > 0

        var updated = app
        updated.markMissingOnDevice(
            preservingSignedArtifact: !hasResignableSource && hasReusableSignedArtifact
        )
        updated.needsIPAImport = !hasResignableSource
        do {
            guard try await appStore.saveReconciled(updated, ifCurrent: app) else { return false }
            if hasResignableSource {
                do {
                    try await fileStore.removeSignedIPACache(appID: app.id)
                } catch {
                    // 文件清理失败时恢复记录，避免 UI 显示“待签名”但实际缓存仍在。
                    _ = try? await appStore.saveReconciled(app, ifCurrent: updated)
                    throw error
                }
            }
            if let id = installedBundleIdentifier(for: app) {
                await RecentUninstalls.shared.record(id)
            }
            let outcomeMessage: String
            if hasResignableSource {
                outcomeMessage = "设备确认已卸载：已清理签名包并保留源 IPA，应用已恢复为普通待签名导入（\(app.displayName)）"
            } else if hasReusableSignedArtifact {
                outcomeMessage = "设备确认已卸载：未找到可重新签名的源 IPA，暂时保留签名包供重装（\(app.displayName)）"
            } else {
                outcomeMessage = "设备确认已卸载：源 IPA 与签名包均不可用，已从安装列表移除（\(app.displayName)）"
            }
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: outcomeMessage,
                code: "SEAL-INSTALL-740"
            )
            return true
        } catch {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "设备确认已卸载，但本地状态更新失败；已保留现有列表。诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-INSTALL-741"
            )
            return false
        }
    }

    private func installedBundleIdentifier(for app: AppRecord) -> String? {
        if let mapped = app.mappedBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           mapped.isEmpty == false {
            return mapped
        }
        if let preferred = app.preferredBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           preferred.isEmpty == false {
            return preferred
        }
        return nil
    }

    /// 合并本机已安装列表中「签名后 Bundle ID 相同」的重复记录，只保留最可信的一条，
    /// 删除其余重复记录及其文件夹。仅处理非 Seal 的第三方应用；Seal 自身由 SelfAppRegistrar 管理。
    private func removeDuplicateInstalledRecords(_ records: [AppRecord]) async -> Bool {
        var bestByBundle: [String: AppRecord] = [:]
        var duplicates: [AppRecord] = []
        for record in records where record.isSeal == false {
            guard let bundle = installedBundleIdentifier(for: record)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  bundle.isEmpty == false else {
                continue
            }
            if let existing = bestByBundle[bundle] {
                if preferKeeping(record, over: existing) {
                    duplicates.append(existing)
                    bestByBundle[bundle] = record
                } else {
                    duplicates.append(record)
                }
            } else {
                bestByBundle[bundle] = record
            }
        }
        var mutations: [Bool] = []
        for duplicate in duplicates {
            mutations.append(await delete(duplicate, refreshAfterDeletion: false))
        }
        return InstalledAppRefreshPolicy.requiresReload(after: mutations)
    }

    private func preferKeeping(_ lhs: AppRecord, over rhs: AppRecord) -> Bool {
        if lhs.hasSignedArtifact != rhs.hasSignedArtifact {
            return lhs.hasSignedArtifact
        }
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned
        }
        // 设备上只有一个应用，保留 state == .installed 的那条更接近真实状态。
        if lhs.state == .installed && rhs.state != .installed { return true }
        if rhs.state == .installed && lhs.state != .installed { return false }
        let lhsDate = lhs.lastInstalledAt ?? lhs.importedAt
        let rhsDate = rhs.lastInstalledAt ?? rhs.importedAt
        return lhsDate >= rhsDate
    }

    private func seedSigningHistoryIfNeeded(
        apps: [AppRecord],
        accounts: [AppleAccountRecord]
    ) async {
        guard let signingHistoryStore else { return }
        let existingRecords: [SigningHistoryRecord]
        do {
            existingRecords = try await signingHistoryStore.records()
        } catch {
            surfaceHistoryWarning(
                title: "签名历史读取失败",
                reason: "无法读取历史记录，已跳过本次历史回填。",
                code: "SEAL-HISTORY-004"
            )
            return
        }
        let existingKeys = Set(
            existingRecords.compactMap { record -> String? in
                guard let appID = record.appID else { return nil }
                return "\(record.accountID.uuidString)-\(appID.uuidString)"
            }
        )

        for app in apps where app.belongsInInstalledList {
            guard let accountID = app.accountID,
                  let account = accounts.first(where: { $0.id == accountID }) else {
                continue
            }
            let key = "\(accountID.uuidString)-\(app.id.uuidString)"
            guard existingKeys.contains(key) == false else { continue }
            let record = SigningHistoryRecord(
                app: app,
                account: account,
                action: .imported,
                result: .success,
                signedAt: app.importedAt,
                attemptedBundleIdentifier: app.preferredBundleIdentifier,
                finalSignedBundleIdentifier: app.mappedBundleIdentifier,
                lifecycleStatus: .active
            )
            do {
                try await signingHistoryStore.append(record)
            } catch {
                surfaceHistoryWarning(
                    title: "签名历史回填未完成",
                    reason: "部分已有应用的历史记录无法保存。",
                    code: "SEAL-HISTORY-004a"
                )
                return
            }
        }
    }

    func presentImporter(reportConflict: Bool = false) {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 打开导入器") }
        guard workflow != nil, phase == .idle, sheetDraft == nil, !hasImportTransfer else {
            if reportConflict { alertFailure = operationConflictFailure(requested: .importing) }
            return
        }
        isImporterPresented = true
    }

    @Published var incomingCertificate: ImportedSigningCertificateSheet.Input?

    func importPickedFiles(_ urls: [URL]) async {
        guard let first = urls.first else { return }
        try? await logStore?.append(category: .system, message: "文件选择器已交付 \(urls.count) 份文件副本")
        if urls.count == 1 {
            defer { SealPickedFileCopy.discard(at: first) }
            await importSelectedFile(first)
            return
        }
        guard beginPickedImports(urls, didCommit: nil) else {
            urls.forEach { SealPickedFileCopy.discard(at: $0) }
            alertFailure = operationConflictFailure(requested: .importing)
            return
        }
        await resumePickedImports()
    }

    /// Share the file picker’s queue, including any per-file overwrite confirmation.
    /// Keep source downloads on disk until the corresponding import commits.
    func enqueueSourcePackages(_ urls: [URL], didCommit: @escaping (URL) -> Void) -> Bool {
        guard beginPickedImports(urls, didCommit: didCommit) else {
            alertFailure = operationConflictFailure(requested: .importing)
            return false
        }
        schedulePickedImports()
        return true
    }

    private func beginPickedImports(_ urls: [URL], didCommit: ((URL) -> Void)?) -> Bool {
        guard let first = urls.first, workflow != nil, phase == .idle,
              sheetDraft == nil, !hasImportTransfer else { return false }
        pickedImportURLs = urls[...]
        currentPickedImportURL = nil
        onPickedImportCommitted = didCommit
        pickedImportCount = 0
        pickedImportFailures = []
        pickedImportProgress = PickedImportProgress(position: 1, total: urls.count, filename: first.lastPathComponent)
        return true
    }

    func pickedImportSheetDidAppear() {
        isPickedImportSheetVisible = pickedImportProgress != nil
    }

    func pickedImportSheetDidDismiss() async {
        isPickedImportSheetVisible = false
        await resumePickedImports()
    }

    private func schedulePickedImports() {
        guard pickedImportProgress != nil else { return }
        Task { await resumePickedImports() }
    }

    private func resumePickedImports() async {
        guard let initial = pickedImportProgress, !advancingPickedImports, !isPickedImportSheetVisible,
              !isImportSheetPresented, incomingCertificate == nil, phase == .idle, sheetDraft == nil else { return }
        advancingPickedImports = true
        defer { advancingPickedImports = false }

        while let url = pickedImportURLs.popFirst() {
            currentPickedImportURL = url
            pickedImportProgress = PickedImportProgress(
                position: initial.total - pickedImportURLs.count, total: initial.total, filename: url.lastPathComponent
            )
            let failuresBefore = pickedImportFailures.count
            let accepted = await importSelectedFile(url, autoOpenSigning: false, isFromImportTransfer: true)
            // The import transaction owns its own staged file after prepare,
            // even when user confirmation pauses this batch.
            SealPickedFileCopy.discard(at: url)
            // The existing confirmation keeps sole ownership of the current draft.
            if sheetDraft != nil || incomingCertificate != nil { return }
            if !accepted, pickedImportFailures.count == failuresBefore {
                pickedImportFailures.append(url.lastPathComponent)
            }
            if isPickedImportSheetVisible { return }
        }

        if pickedImportCount > 0 {
            await load(force: true)
            lastImportCompletedInstalledApp = false
            importCompletionCount += 1
        }
        if !pickedImportFailures.isEmpty {
            let names = pickedImportFailures.prefix(3).joined(separator: "、")
            alertFailure = ImportFailure(
                title: "部分 IPA 未能导入",
                reason: "已导入 \(pickedImportCount) 项，失败 \(pickedImportFailures.count) 项。\(names)",
                recovery: "知道了",
                code: "SEAL-IPA-219"
            )
        }
        pickedImportProgress = nil
        currentPickedImportURL = nil
        onPickedImportCommitted = nil
        pickedImportFailures.removeAll()
    }

    func restoreLinkedIPADownloadIfNeeded() async {
        let downloader = UpdateIPADownloader(channel: .link)
        guard !didTryRestoringLinkedIPA, !hasImportTransfer, phase == .idle, sheetDraft == nil,
              let url = downloader.restorableSourceURL() else { return }
        didTryRestoringLinkedIPA = true
        await importLinkedIPA(url)
    }

    func importLinkedIPA(_ url: URL) async {
        guard workflow != nil, phase == .idle, sheetDraft == nil, !hasImportTransfer else { return }
        linkImportProgress = AppSourceDownloadProgress(receivedBytes: 0, expectedBytes: -1)
        defer { linkImportProgress = nil }
        let downloader = AppSourcesViewModel()
        do {
            let temporary = try await downloader.downloadDirectPackage(from: url) { [weak self] progress in
                self?.linkImportProgress = progress
            }
            try Task.checkCancellation()
            if await importSelectedFile(temporary, autoOpenSigning: false, isFromImportTransfer: true) {
                downloader.discardDownloadedPackage(at: temporary)
            }
        } catch is CancellationError {
            return
        } catch {
            alertFailure = ImportFailure(
                title: "无法下载 IPA",
                reason: error.localizedDescription,
                recovery: "知道了",
                code: "SEAL-IPA-220"
            )
        }
    }

    func importSelectedFile(_ url: URL) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 导入文件: \(url.lastPathComponent)")
        _ = await importSelectedFile(url, autoOpenSigning: false)
    }

    @discardableResult
    func importSharedFile(_ request: SealIncomingURL, from file: URL) async -> Bool {
        try? await logStore?.append(
            category: .system,
            message: "外部分享交付文件：\(request.url.lastPathComponent)，已暂存副本：\(file != request.url)"
        )
        let accepted = await importSelectedFile(file, autoOpenSigning: false)
        if !accepted {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "外部分享未进入导入确认：\(alertFailure?.code ?? sheetFailure?.code ?? "无错误码")"
            )
        }
        // 保持场景回调取得的权限直到导入流程完成暂存。
        withExtendedLifetime(request) {}
        return accepted
    }

    func importSourcePackage(_ url: URL) async -> Bool {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 从软件源导入文件: \(url.lastPathComponent)")
        return await importSelectedFile(url, autoOpenSigning: false)
    }

    func importSourceDownloadToPending(_ url: URL, signing: AppSourceSigningAction? = nil) async -> Result<Void, ImportFailure> {
        if await importSelectedFile(url, autoOpenSigning: signing != nil, directlyToPending: true,
                                    autoInstallSource: signing == .install) {
            return .success(())
        }
        let failure = alertFailure ?? operationConflictFailure(requested: .importing)
        alertFailure = nil
        return .failure(failure)
    }

    func consumeSourceInstallRequest(for id: UUID) -> Bool {
        guard sourceInstallAppID == id else { return false }
        sourceInstallAppID = nil
        return true
    }

    /// 导入用户选中的 Seal 更新包，成功后自动打开签名抽屉覆盖安装。
    /// 返回 true 表示 IPA 已进入受管理导入流程（等待确认或已完成）；失败时保留下载源供用户重试。
    @discardableResult
    func importSelfUpdateFile(_ url: URL) async -> Bool {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 导入自更新文件: \(url.lastPathComponent)")
        return await importSelectedFile(url, autoOpenSigning: true, isSelfUpdate: true)
    }

    @discardableResult
    private func importSelectedFile(
        _ url: URL,
        autoOpenSigning: Bool,
        isSelfUpdate: Bool = false,
        isFromImportTransfer: Bool = false,
        directlyToPending: Bool = false,
        autoInstallSource: Bool = false
    ) async -> Bool {
        guard let workflow else { return false }
        guard incomingCertificate == nil else { return false }
        // `RootTabView` can hand a downloaded Seal update to this method after
        // another user-selected IPA has already entered its confirmation flow.
        // Do not silently discard that deliberate update request: the file is
        // retained by the downloader, and the user gets the same actionable
        // transaction conflict as every other foreground import.
        guard phase == .idle, sheetDraft == nil, !hasImportTransfer || isFromImportTransfer,
              let operationLease = await acquireOperation(.importing) else {
            let failure = operationConflictFailure(requested: .importing)
            if pickedImportProgress == nil || !isFromImportTransfer { alertFailure = failure }
            await logImportFailure(failure)
            return false
        }
        defer { releaseOperation(operationLease) }
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if !isSelfUpdate && !autoOpenSigning && !directlyToPending &&
            ["zip", "p12"].contains(url.pathExtension.lowercased()) {
            do {
                if let input = try await Task.detached(priority: .userInitiated, operation: {
                    try ImportedSigningCertificateSheet.inputIfCertificate(url)
                }).value {
                    incomingCertificate = input
                    try? await logStore?.append(category: .system, message: "已识别证书文件，转交证书导入")
                    return true
                }
            } catch {
                alertFailure = (error as? ImportFailure) ?? ImportedSigningCertificate.failure("请检查证书 ZIP 后重新选择。")
                return false
            }
        }
        alertFailure = nil
        sheetFailure = nil
        pendingImportIconData = nil
        pendingImportDisplayName = nil
        didSelectImportIcon = false
        importReplacementCandidate = nil
        isImportSheetPresented = false
        autoOpenSigningAfterImport = autoOpenSigning
        autoInstallSourceAfterImport = autoInstallSource
        phase = .preparing
        await workflow.prepare(sourceURL: url, isSelfUpdate: isSelfUpdate, directlyToPending: directlyToPending)
        await consumeWorkflowState(directlyToPending: directlyToPending)
        switch await workflow.state {
        case .completed:
            return true
        case .awaitingConfirmation:
            // 交互式入口此时已取得可确认的事务副本。
            return !directlyToPending
        case .idle, .preparing, .committing, .failed:
            if directlyToPending { await workflow.cancel() }
            return false
        }
    }

    func continueInstalledVersionImport(_ draft: ImportDraft, asNewRecord: Bool = false) async {
        guard case .alreadyLatest = draft.versionCheck, sheetDraft?.id == draft.id else { return }
        alreadyInstalledDraft = nil
        if asNewRecord {
            await confirmImportAsNewRecord()
        } else {
            await confirmImport()
        }
    }

    func confirmImport(asNewRecord: Bool = false) async {
        guard let workflow else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 确认导入: 覆盖更新=\(importReplacementCandidate != nil)")
        guard let operationLease = await acquireOperation(.importing) else {
            sheetFailure = operationConflictFailure(requested: .importing)
            isImportSheetPresented = true
            return
        }
        defer {
            releaseOperation(operationLease)
            schedulePickedImports()
        }
        guard let draft = sheetDraft else {
            sheetFailure = ImportFailure(
                title: "无法导入 IPA",
                reason: "导入确认信息已失效，请重新选择 IPA。",
                recovery: "重新选择",
                code: "SEAL-IPA-211"
            )
            isImportSheetPresented = true
            phase = .idle
            return
        }

        phase = .committing
        sheetFailure = nil
        isImportSheetPresented = true
        // 用户在确认页选的是「覆盖更新」还是「多开」，就在这一步定下来。
        // 目标记录会在 `ImportWorkflow.commit` 里**按 id 复核**后才真的替换。
        let target: ImportCommitTarget
        if asNewRecord {
            autoOpenSigningAfterImport = false
            target = .newCopy
        } else if case .alreadyLatest(_, let installedAppID) = draft.versionCheck {
            target = .replaceInstalled(appID: installedAppID)
        } else {
            target = importReplacementCandidate.map { .replaceInstalled(appID: $0.id) } ?? .newRecord
        }
        await workflow.confirm(preferredDraft: draft, target: target)
        await consumeWorkflowState()
    }

    func retryImport() async {
        guard let workflow, sheetDraft != nil else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重试导入")
        guard let operationLease = await acquireOperation(.importing) else {
            sheetFailure = operationConflictFailure(requested: .importing)
            isImportSheetPresented = true
            return
        }
        defer {
            releaseOperation(operationLease)
            schedulePickedImports()
        }
        phase = .committing
        sheetFailure = nil
        await workflow.retry()
        await consumeWorkflowState()
    }

    /// 导入确认页不能把所有失败都错误地送进同一条 `workflow.retry()`：
    /// 重新选择 IPA 与重新提交当前事务是两种不同的恢复动作。这里只消费已结构化的
    /// failure action；历史失败则维持旧行为，直到各发射点完成迁移。
    func performImportPrimaryAction() async {
        guard let failure = sheetFailure else {
            await confirmImport()
            return
        }
        guard failure.hasStructuredSemantics else {
            await retryImport()
            return
        }
        switch failure.action {
        case .retry:
            await retryImport()
        case .reimportIPA:
            await reselectImportIPA()
        default:
            break
        }
    }

    private func reselectImportIPA() async {
        await cancelImport()
        guard alertFailure == nil else { return }
        presentImporter()
    }

    func cancelImport() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 取消导入")
        var cleanupFailure: ImportFailure?
        if let workflow {
            await workflow.cancel()
            cleanupFailure = await workflow.takeCleanupFailure()
        }
        operationCoordinator?.forceRelease(kinds: [.importing])
        sheetDraft = nil
        sheetFailure = nil
        importReplacementCandidate = nil
        alreadyInstalledDraft = nil
        pendingImportIconData = nil
        pendingImportDisplayName = nil
        isImportSheetPresented = false
        phase = .idle
        if let cleanupFailure {
            alertFailure = cleanupFailure
        }
        schedulePickedImports()
    }

    /// 收起正在提交的导入抽屉，事务继续处理。
    /// 不取消工作流，避免在文件与数据库提交之间拆开事务；根视图的
    /// `cancelDraftIfNeeded()` 会因 `.committing` 保留工作流，完成或失败后照常结算。
    func dismissImportProgress() {
        guard phase == .committing else { return }
        isImportSheetPresented = false
        Task {
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: "导入进度抽屉已收起，事务继续处理"
            )
        }
    }

    /// 用户在导入确认页选择「多开」：放弃覆盖更新，按原行为新建一条
    /// 待签名记录。这是「同一个 IPA 导入多个副本、用不同 Bundle ID 分别签名同时安装」
    /// 那条刻意保留路径的入口。
    func confirmImportAsNewRecord() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 导入确认为多开")
        alreadyInstalledDraft = nil
        importReplacementCandidate = nil
        await confirmImport(asNewRecord: true)
    }

    /// 导入包是否与某条已安装记录同身份（⇒ 可以覆盖更新）。
    /// 读**当前**记录而不是 `apps` 快照：用户可能在导入前刚装过东西。
    /// 读失败回落 nil —— 那只会让本次走「新建」，不会破坏任何已有记录。
    private func replacementCandidate(for draft: ImportDraft) async -> AppRecord? {
        guard let appStore, let records = try? await appStore.fetchAll() else { return nil }
        return ImportReplacementPolicy.installedReplacementCandidate(
            for: draft.parsedIPA,
            in: records
        )
    }

    /// Seal 自更新的覆盖候选：installedReplacementCandidate 把 Seal 排除在外，
    /// 这里单独找 Seal 记录。返回 nil 表示不是 Seal 自更新或无需确认。
    private func sealReplacementCandidate(for draft: ImportDraft) async -> AppRecord? {
        guard let appStore, let records = try? await appStore.fetchAll() else { return nil }
        if draft.isSelfUpdate,
           let expectedID = draft.selfUpdateTargetRecordID {
            return records.first(where: {
                $0.id == expectedID && $0.isSeal && $0.belongsInInstalledList
            })
        }
        // 只处理 Seal 自身的 IPA
        let sealBundleIDs = ["com.mjorb.seal", "com.mjorb.Seal"]
        guard sealBundleIDs.contains(where: {
            draft.parsedIPA.bundleIdentifier.caseInsensitiveCompare($0) == .orderedSame
        }) else { return nil }
        return records.first(where: { $0.isSeal && $0.belongsInInstalledList })
    }

    /// 覆盖更新的结果必须留痕。
    ///
    /// 用户点「覆盖更新」后，`ImportWorkflow.commit` 会**按 id 复核**目标记录；复核不过
    ///（记录被删、或已不再是已安装状态）时会**安全回落**成新建一条待签名记录 ——
    /// 结果又回到「待签名」页，看起来就像「覆盖更新没生效」。
    /// 静默回落会让这个现象永远查不出原因，所以成功与回落各留一条带码日志。
    func recordSourceRequestDiagnostic(_ message: String) async {
        try? await logStore?.append(category: .system, level: .info, message: message)
    }

    private func logImportReplacementOutcome(
        requested: AppRecord?,
        record: AppRecord
    ) async {
        guard let requested else { return }
        if record.isSeal, record.belongsInInstalledList == false {
            try? await logStore?.append(
                category: .installation,
                level: .info,
                message: "Seal 更新包已导入待安装列表；当前运行版记录会在新版安装确认后更新。"
            )
            return
        }
        if record.replacesInstalledAppID == requested.id {
            try? await logStore?.append(
                category: .installation, level: .info,
                message: "已导入覆盖安装包，\(record.displayName) v\(requested.version) (\(requested.buildNumber))"
                    + " → v\(record.version) (\(record.buildNumber))，安装确认前保留旧版。",
                code: "SEAL-IPA-212"
            )
        } else if record.belongsInInstalledList {
            try? await logStore?.append(
                category: .installation,
                level: .info,
                message: "导入覆盖更新：\(record.displayName) v\(requested.version) → v\(record.version)，"
                    + "已替换已安装记录 \(record.id.uuidString)",
                code: "SEAL-IPA-212"
            )
        } else {
            try? await logStore?.append(
                category: .installation,
                level: .warning,
                message: "覆盖更新目标已失效（记录 \(requested.id.uuidString) 已不是已安装状态），"
                    + "已回落为新建待签名记录：\(record.displayName)",
                code: "SEAL-IPA-213"
            )
        }
    }

    func performAlertRecovery(for failure: ImportFailure) {
        alertFailure = nil
        let recovery = failure.recovery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard recovery != "知道了" else { return }
        if failure.action == .openLocalDevVPN && failure.route != .pairing && !SealVPNRoutePolicy.usesBuiltInTunnel {
            // 不再强制拉起 LocalDevVPN：隧道缺失时只关闭弹窗，由用户连接能提供设备对端 IP 的隧道；
            // 隧道在位的僵尸连接直接在本页重试。
            return
        }
        if failure.hasStructuredSemantics {
            switch failure.action {
            case .reimportIPA:
                presentImporter()
            default:
                if let route = settingsRoute(for: failure) {
                    openSettings(route: route)
                }
            }
            return
        }
        if failure.code.hasPrefix("SEAL-IPA-") {
            presentImporter()
        } else if let route = settingsRoute(for: failure) {
            openSettings(route: route)
        }
    }

    func openSettings(route: SettingsRoute) {
        requestedSettingsRoute = route
        shouldOpenSettings = true
    }

    private static var jitScriptChanged: ImportFailure {
        ImportFailure(title: "请重新选择 JIT 脚本", reason: "无法确认应用或脚本仍与上次选择一致。",
                      recovery: "长按闪电按钮，选择适用于该应用的脚本。", code: "SEAL-JIT-026")
    }

    private var activeJITProgress: JITScriptProgressCollector?

    private func clearJITProgress(_ progress: JITScriptProgressCollector) {
        if activeJITProgress === progress { activeJITProgress = nil }
    }

    /// 在非 TXM 设备上沿用 attach/detach；TXM 设备执行 StikJIT 断点脚本。
    /// 外部应用可以传入 PID，并选择 Seal 随包提供的脚本。
    /// FFI 不可取消，超时后继续持有设备操作租约，直到原生调用真正返回。
    func enableJIT(
        bundleIdentifier: String,
        appName: String,
        processID: Int32? = nil,
        externalScript: VerifiedJITScript.Selection? = nil,
        expectedInstall: JITEligibility.Install? = nil,
        sourceScheme: String? = nil,
        keepLiveContainerInBackground: Bool = false
    ) async -> ImportFailure? {
        let normalizedBundleIdentifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedBundleIdentifier.isEmpty == false || (processID.map { $0 > 0 } == true) else {
            return ImportFailure(
                title: "无法启用 JIT",
                reason: "请求没有有效的 Bundle ID 或进程 ID。",
                recovery: "在「已安装」中点开应用，再点闪电按钮。",
                code: "SEAL-JIT-001"
            )
        }
        if processID.map({ $0 <= 0 }) == true {
            return ImportFailure(
                title: "无法启用 JIT",
                reason: "请求中的进程 ID 无效。",
                recovery: "返回发起请求的应用后重试",
                code: "SEAL-JIT-016"
            )
        }
        // 刚被 iOS 以「未受信任」拦过的目标：冷却期内直接给出说明，
        // 不再调用 launchAppForJIT —— 否则每点一次就多弹一次系统“未受信任”警告。
        if let recordedAt = untrustedJITTargets[normalizedBundleIdentifier],
           Date().timeIntervalSince(recordedAt) < untrustedJITCooldown {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "JIT 目标仍未受信任，冷却期内不再拉起：\(appName)（\(normalizedBundleIdentifier)）",
                code: "SEAL-JIT-017"
            )
            return Self.untrustedJITFailure(appName: appName)
        }
        if let expectedInstall, let record = installedApps.first(where: {
            expectedInstall.matches($0, requestedID: normalizedBundleIdentifier)
        }) {
            await refreshLocalJITPermission(for: record)
        }
        let installedRecord = installedApps.first {
            JITEligibility.Install($0).bundleID.caseInsensitiveCompare(normalizedBundleIdentifier) == .orderedSame
        }
        // In-app and Shortcuts actions must still match the confirmed installation.
        // A guest request may refer to a host that Seal did not install.
        func confirmedTarget() -> Bool {
            guard !Task.isCancelled, let expectedInstall else { return false }
            return canEnableJIT(for: expectedInstall, requestedID: normalizedBundleIdentifier)
        }
        let eligible: Bool
        if sourceScheme == nil || expectedInstall != nil {
            eligible = confirmedTarget()
        } else if let installedRecord {
            eligible = JITEligibility.permission(for: installedRecord,
                devicePermission: installedJITPermissions[.init(installedRecord)]) != false
        } else {
            eligible = normalizedBundleIdentifier.isEmpty || JITEligibility.isTarget(normalizedBundleIdentifier)
        }
        guard eligible else {
            return ImportFailure(title: "无法启用 JIT",
                reason: "当前安装版本未确认调试权限。",
                recovery: "刷新已安装列表，或用允许调试的描述文件重新签名并安装。",
                code: "SEAL-JIT-022")
        }
        guard let operationCoordinator else {
            return ImportFailure(
                title: "无法启用 JIT",
                reason: "设备操作协调器尚未就绪。",
                recovery: "返回应用页后重试",
                code: "SEAL-JIT-002"
            )
        }
        guard let channel = installChannel else {
            return ImportFailure(
                title: "无法启用 JIT",
                reason: "设备连接通道尚未配置。",
                recovery: "返回应用页后重新连接设备",
                code: "SEAL-JIT-002",
                route: .pairing
            )
        }
        let txmPresence = StikJIT.isTXMPresent
        let requiresStikJIT = txmPresence != false
        let scriptChoice: JITScriptLibrary.Choice?
        let customSource: String?
        if requiresStikJIT {
            let assignment = JITScriptLibrary.assignment(for: normalizedBundleIdentifier)
            guard let choice = VerifiedJITScript.resolve(
                externalScript, assignment: assignment, appName: installedRecord?.name ?? appName,
                bundleID: installedRecord?.originalBundleIdentifier ?? normalizedBundleIdentifier
            ) else {
                return ImportFailure(title: "没有可用的 JIT 脚本",
                    reason: "外部请求中的脚本与内置脚本不匹配。",
                    recovery: "请在发起请求的应用中选择内置脚本。",
                    code: "SEAL-JIT-019")
            }
            scriptChoice = choice
            if case .local = choice {
                guard confirmedTarget(), processID == nil, externalScript == nil, sourceScheme == nil
                else { return Self.jitScriptChanged }
                do {
                    customSource = try await Task.detached(priority: .userInitiated) {
                        try JITScriptLibrary.shared.trustedSource(for: choice)
                    }.value
                } catch { return Self.jitScriptChanged }
                guard !Task.isCancelled, JITScriptLibrary.assignment(for: normalizedBundleIdentifier) == choice,
                      confirmedTarget()
                else { return Self.jitScriptChanged }
            } else { customSource = nil }
        } else {
            scriptChoice = nil
            customSource = nil
        }
        let scriptResource = customSource == nil ? scriptChoice?.name : "自定义"

        guard let operationLease = operationCoordinator.begin(.enablingJIT) else {
            return operationCoordinator.conflictFailure(requested: .enablingJIT)
        }
        let jitProgress = JITScriptProgressCollector()
        activeJITProgress = jitProgress
        var nativeCleanupOwnsProgress = false
        defer {
            if !nativeCleanupOwnsProgress { clearJITProgress(jitProgress) }
        }
        if let sourceScheme {
            let target = normalizedBundleIdentifier.isEmpty ? "PID \(processID ?? 0)" : normalizedBundleIdentifier
            let processDescription = processID.map { String($0) } ?? "未提供"
            let txmDescription = txmPresence.map { $0 ? "存在" : "不存在" } ?? "未知"
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: "外部 JIT 请求已解析：来源=\(sourceScheme)，目标=\(target)，PID=\(processDescription)，脚本=\(scriptResource ?? "无需脚本")，TXM=\(txmDescription)"
            )
        }
        let pairingFileURL: URL?
        if requiresStikJIT {
            do {
                pairingFileURL = try await pairingStore?.remotePairingFileURLForJIT()
                guard pairingFileURL != nil else { throw StikJITError.deviceNotReady("缺少配对记录") }
            } catch {
                operationCoordinator.end(operationLease)
                try? await logStore?.append(
                    category: .system,
                    level: .warning,
                    message: "StikJIT 配对材料不可用：\(error.localizedDescription)",
                    code: "SEAL-JIT-018"
                )
                return ImportFailure(
                    title: "无法准备 JIT",
                    reason: "当前设备需要通过 StikJIT 完成调试，配对记录尚未就绪。",
                    recovery: "检查 Seal 的设备配对，然后从目标应用重新发起 JIT。",
                    code: "SEAL-JIT-018",
                    route: .pairing
                )
            }
        } else {
            pairingFileURL = nil
        }

        let targetLabel = normalizedBundleIdentifier.isEmpty
            ? "PID \(processID ?? 0)"
            : normalizedBundleIdentifier

        // JIT 可能由外部 App 的 URL scheme 直接触发，进程内的 Minimuxer 状态
        // 此时未必已由设备通道初始化。以持久化配对记录为准；类型不一致时先丢弃
        // 旧会话，再建立当前配对对应的 RSD 会话，避免把“尚未初始化”误报成未配对。
        if let pairingStore,
           let savedPairing = try? await pairingStore.current(),
           savedPairing.isRemotePairing != Minimuxer.isRemotePairing {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "启用 JIT 前发现内存中的配对类型与已保存配对不一致，正在重建设备通道。",
                code: "SEAL-JIT-020"
            )
            await channel.resetWithDiagnosticContext()
            await channel.clearFailureCooldown()
        }

        do {
            try jitProgress.checkYield()
            _ = try await channel.startForJIT(reconnect: false)
            try jitProgress.checkYield()
        } catch let failure as ImportFailure where failure.code == "SEAL-JIT-025" {
            operationCoordinator.end(operationLease)
            return failure
        } catch {
            operationCoordinator.end(operationLease)
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "启用 JIT 前设备通道未能就绪：\(error)",
                code: "SEAL-JIT-007"
            )
            if let failure = error as? ImportFailure { return Self.jitAdjustedFailure(failure) }
            return ImportFailure(
                title: "设备连接未就绪",
                reason: error.localizedDescription,
                recovery: "确认设备已配对，并且当前隧道能连到设备服务后重试",
                code: "SEAL-JIT-007",
                route: SealVPNRoutePolicy.tunnelUnavailableRoute
            )
        }

        guard let nativeLease = await operationCoordinator.acquireNativeDeviceSessionLease() else {
            operationCoordinator.end(operationLease)
            return ImportFailure(
                title: "设备正在更新配对",
                reason: "当前设备连接正在重置。",
                recovery: "配对完成后重试",
                code: "SEAL-JIT-003"
            )
        }

        try? await logStore?.append(
            category: .system,
            level: .info,
            message: requiresStikJIT
                ? "请求通过 StikJIT 启用：\(appName)（\(targetLabel)），TXM：\(txmPresence.map { $0 ? "存在" : "不存在" } ?? "未知")，脚本：\(scriptResource ?? "无需脚本")"
                : "请求通过 debugger attach/detach 启用 JIT：\(appName)（\(targetLabel)）"
        )

        let coordinator = operationCoordinator
        let operationLogStore = logStore
        let nativeCallLease = nativeLease
        let transactionLease = operationLease
        // StikJIT 断点脚本正常情况下几十秒内返回；900 秒的旧上限会让
        // RootTabView 的「正在为 X 启用 JIT」横幅在前台挂十几分钟不清，
        // 120 秒后退出等待界面，底层任务仍持有操作租约。
        let nativeTimeout = requiresStikJIT ? 120.0 : BlockingCall.queryTimeoutSeconds
        let launchLiveContainerGuest = keepLiveContainerInBackground && processID == nil
        let logLiveContainerStage: @Sendable (String) -> Void = { stage in
            guard keepLiveContainerInBackground else { return }
            Task {
                try? await operationLogStore?.append(
                    category: .system, level: .info, message: "LiveContainer JIT（\(targetLabel)）：\(stage)"
                )
            }
        }
        let resolveExistingPID: @Sendable () throws -> Int32? = {
            // LiveContainer's classic launch URL supplies only the host ID. Its
            // guest selection is consumed when the container starts, as in StikDebug.
            if launchLiveContainerGuest { return nil }
            if keepLiveContainerInBackground || (
                Minimuxer.isRemotePairing && !normalizedBundleIdentifier.isEmpty && processID != nil
            ) {
                guard Minimuxer.isRemotePairing, !normalizedBundleIdentifier.isEmpty else {
                    throw ImportFailure(
                        title: "无法核对 LiveContainer 进程",
                        reason: "当前设备连接未提供 LiveContainer 的进程核对服务。",
                        recovery: "检查设备配对后，从 LiveContainer 重新启动目标应用。",
                        code: "SEAL-JIT-023"
                    )
                }
                jitProgress.record("核对目标应用的运行进程")
                let runningPID = try Minimuxer.runningAppForJIT(bundleId: normalizedBundleIdentifier)
                if keepLiveContainerInBackground, let processID, processID != runningPID,
                   try Minimuxer.verifyLiveContainerProcess(bundleID: normalizedBundleIdentifier, pid: UInt32(processID)) {
                    jitProgress.record("已核对 LiveContainer 多任务进程")
                    return processID
                }
                guard let runningPID else {
                    throw ImportFailure(
                        title: "找不到正在等待 JIT 的进程",
                        reason: "设备服务未找到目标应用的运行进程。",
                        recovery: "回到目标应用，重新发起带 JIT 的启动。",
                        code: "SEAL-JIT-023"
                    )
                }
                if let processID, processID != runningPID {
                    throw ImportFailure(
                        title: "目标进程已变化",
                        reason: "LiveContainer 请求 PID \(processID)，设备查到 PID \(runningPID)。",
                        recovery: "回到 LiveContainer，从目标应用重新发起带 JIT 的启动。",
                        code: "SEAL-JIT-023"
                    )
                }
                jitProgress.record("已核对目标应用进程")
                return runningPID
            }
            if let processID { return processID }
            return nil
        }
        let jitWork: @Sendable () throws -> Void = {
            try jitProgress.checkYield()
            if requiresStikJIT {
                guard let scriptChoice else { throw StikJITError.scriptUnavailable }
                guard let pairingFileURL else {
                    throw NSError(
                        domain: "Seal.JIT",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "缺少 Remote Pairing 配对文件"]
                    )
                }
                let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Seal/StikJIT", isDirectory: true)
                try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
                let paths = DDIPaths.default(in: caches)
                let selectedScript: StikJIT.Script
                switch scriptChoice {
                case .bundled(let name): selectedScript = try VerifiedJITScript.officialScript(named: name)
                case .local:
                    guard let customSource else { throw StikJITError.scriptUnavailable }
                    selectedScript = .customBase64(Data(customSource.utf8).base64EncodedString())
                case .automatic: throw StikJITError.scriptUnavailable
                }
                let verifiedScript = try VerifiedJITScript.prepare(selectedScript)
                let configuration = StikJIT.Configuration(
                    deviceAddress: Minimuxer.tunnelHost,
                    rsdPort: Minimuxer.remotePairingPort,
                    automaticallyDiscoverRSDPort: false
                )
                if try !StikJIT.isDDIMounted(pairingFile: pairingFileURL, configuration: configuration) {
                    try SealDeveloperImageDownload.prepare(paths, progress: jitProgress)
                }
                let readiness = StikJIT.prepareDevice(
                    pairingFile: pairingFileURL,
                    paths: paths,
                    configuration: configuration,
                    progress: { jitProgress.recordPreparation($0) }
                )
                switch readiness {
                case .ready:
                    break
                case .unreachable(let reason), .preparationFailed(let reason):
                    throw StikJITError.deviceNotReady(reason)
                @unknown default:
                    throw StikJITError.deviceNotReady("设备未返回已知的调试就绪状态。")
                }
                try jitProgress.checkYield()
                let existingPID = try resolveExistingPID()
                try jitProgress.beginDeviceAction()
                let targetPID: Int32
                if let existingPID {
                    targetPID = existingPID
                } else {
                    jitProgress.record("正在启动目标 App")
                    logLiveContainerStage("正在按应用标识启动，等待设备返回 PID")
                    targetPID = try Minimuxer.launchAppForJIT(bundleId: normalizedBundleIdentifier)
                }
                jitProgress.record("已获取目标 PID，正在连接调试服务")
                logLiveContainerStage("已取得目标 PID \(targetPID)，正在连接调试服务")
                // Use the prepared-session entry point so the verified device
                // setup is not repeated after the target has been selected.
                if customSource != nil { jitProgress.record("开始执行自定义脚本", startsScript: true) }
                try StikJIT.enableJIT(
                    targetPID: targetPID,
                    pairingFile: pairingFileURL,
                    configuration: configuration,
                    script: verifiedScript,
                    forceScript: true,
                    progress: { line in
                        jitProgress.append(line)
                        if line.hasPrefix("Seal JIT attach confirmed") {
                            logLiveContainerStage("已附加目标 PID \(targetPID)，等待应用响应")
                        } else if line.hasPrefix("Seal JIT detach confirmed") {
                            logLiveContainerStage("目标 PID \(targetPID) 已完成调试")
                        }
                    }
                )
            } else if let existingPID = try resolveExistingPID() {
                try jitProgress.beginDeviceAction()
                jitProgress.record("正在附加调试器", startsScript: true)
                try Minimuxer.attachDebugger(pid: UInt32(existingPID))
            } else if Minimuxer.isRemotePairing {
                // Remote Pairing can suspend and launch without killing an existing instance.
                try jitProgress.beginDeviceAction()
                jitProgress.append("正在启动目标 App")
                let targetPID = try Minimuxer.launchAppForJIT(bundleId: normalizedBundleIdentifier)
                jitProgress.record("已获取目标 PID，正在附加调试器", startsScript: true)
                try Minimuxer.attachDebugger(pid: UInt32(targetPID))
            } else {
                // LockDown JIT supports the non-Remote-Pairing device provider.
                try jitProgress.beginDeviceAction()
                try Minimuxer.debugApp(appId: normalizedBundleIdentifier)
            }
        }
        // Every entry point can foreground the target before the debug service replies.
        // Request only the system handoff allowance, never the renewal audio session.
        var handoffTask = UIBackgroundTaskIdentifier.invalid
        @MainActor func endHandoff() {
            guard handoffTask != .invalid else { return }
            let task = handoffTask
            handoffTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
        handoffTask = UIApplication.shared.beginBackgroundTask(withName: "Seal JIT") {
            MainActor.assumeIsolated { endHandoff() }
        }
        defer { endHandoff() }

        // Keep the operation and pairing leases until the native call returns.
        // Dismissing progress only dismisses the UI.
        nativeCleanupOwnsProgress = true
        let releaseLeases: @Sendable () async -> Void = { [weak self] in
            await self?.clearJITProgress(jitProgress)
            await coordinator.releaseDeviceSessionLeaseAfterNativeCall(nativeCallLease)
            await coordinator.end(transactionLease)
        }

        var outcome = await BlockingCall.bounded(
            seconds: nativeTimeout,
            cancelsWorkOnTimeout: false,
            onLateCompletion: { result in
                let message: String
                switch result {
                case .success:
                    message = "JIT 原生调用在等待超时后完成：\(appName)（\(targetLabel)）"
                case .failure(let error):
                    message = "JIT 原生调用在等待超时后失败：\(appName)（\(targetLabel)），\(error.description)"
                }
                try? await operationLogStore?.append(
                    category: .system,
                    level: .warning,
                    message: message,
                    code: "SEAL-JIT-004"
                )
                await releaseLeases()
            },
            onWorkNeverStarted: {
                await releaseLeases()
            },
            jitWork
        )

        if let firstResult = outcome,
           case .failure(let firstError) = firstResult,
           !jitProgress.hasStartedScript,
           Self.isRecoverableJITTransportFailure(firstError) {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "JIT 设备服务中断，正在作废失效的 RSD 会话并自动重试：\(appName)（\(normalizedBundleIdentifier)），\(firstError.localizedDescription)",
                code: "SEAL-JIT-008"
            )
            do {
                _ = try await channel.startForJIT(reconnect: true)
                outcome = await BlockingCall.bounded(
                    seconds: nativeTimeout,
                    cancelsWorkOnTimeout: false,
                    onLateCompletion: { result in
                        let message: String
                        switch result {
                        case .success:
                            message = "JIT 自动重试在等待超时后完成：\(appName)（\(targetLabel)）"
                        case .failure(let error):
                            message = "JIT 自动重试在等待超时后失败：\(appName)（\(targetLabel)），\(error.description)"
                        }
                        try? await operationLogStore?.append(
                            category: .system,
                            level: .warning,
                            message: message,
                            code: "SEAL-JIT-004"
                        )
                        await releaseLeases()
                    },
                    onWorkNeverStarted: { await releaseLeases() },
                    jitWork
                )
            } catch {
                try? await logStore?.append(
                    category: .system,
                    level: .warning,
                    message: "JIT 自动恢复未能重建设备通道：\(error)",
                    code: "SEAL-JIT-009"
                )
            }
        }

        guard let outcome else {
            let evidence = jitProgress.tail()
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "启用 JIT 等待设备响应超时；原生调用仍在后台运行：\(appName)（\(targetLabel)）\(evidence.isEmpty ? "" : "；脚本尾部：\(evidence)")",
                code: "SEAL-JIT-005"
            )
            return ImportFailure(
                title: "设备响应超时",
                reason: "启用 JIT 的设备调用超过等待时限，仍可能在后台完成。",
                recovery: "先不要重复点击；检查设备连接，稍后再试",
                code: "SEAL-JIT-005"
            )
        }

        // Foregrounding is separate from the JIT result. Run the request
        // while the device lease is still held and only if Seal is still active.
        if case .success = outcome, keepLiveContainerInBackground, let processID,
           UIApplication.shared.applicationState == .active {
            let activation = await BlockingCall.bounded(
                seconds: 5,
                cancelsWorkOnTimeout: false,
                onLateCompletion: { _ in await releaseLeases() },
                onWorkNeverStarted: releaseLeases
            ) {
                try Minimuxer.returnToRunningJITApp(
                    bundleID: normalizedBundleIdentifier, expectedPID: UInt32(processID)
                )
            }
            if activation != nil { await releaseLeases() }
            let matched = (try? activation?.get()) == true
            logLiveContainerStage(matched ? "已请求返回原 LiveContainer" : "需手动返回原 LiveContainer")
        } else {
            await releaseLeases()
        }
        switch outcome {
        case .success:
            let evidence = jitProgress.tail()
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: requiresStikJIT
                    ? "StikJIT 调试脚本已完成，设备已确认解除调试：\(appName)（\(targetLabel)）\(evidence.isEmpty ? "" : "；脚本尾部：\(evidence)")"
                    : "JIT 调试请求已完成，尚未独立核验目标进程状态：\(appName)（\(targetLabel)）"
            )
            return nil
        case .failure(let error):
            if let failure = error as? ImportFailure, ["SEAL-JIT-023", "SEAL-JIT-025"].contains(failure.code) {
                try? await logStore?.append(category: .system, level: .warning,
                                           message: failure.reason, code: failure.code)
                return failure
            }
            if Self.isUntrustedJITFailure(error) {
                untrustedJITTargets[normalizedBundleIdentifier] = Date()
                try? await logStore?.append(
                    category: .system,
                    level: .error,
                    message: "启用 JIT 被「未受信任」拦截：\(appName)（\(normalizedBundleIdentifier)），\(error.localizedDescription)",
                    code: "SEAL-JIT-017"
                )
                return Self.untrustedJITFailure(appName: appName)
            }
            let reason: String
            if let minimuxerError = error as? MinimuxerError {
                reason = Minimuxer.describeError(minimuxerError)
            } else {
                reason = error.localizedDescription
            }
            let evidence = jitProgress.tail()
            let targetExited = Self.isJITTargetExit(reason)
            try? await logStore?.append(
                category: .system,
                level: .error,
                message: "启用 JIT 失败：\(appName)（\(targetLabel)），\(reason)\(evidence.isEmpty ? "" : "；脚本尾部：\(evidence)")",
                code: targetExited ? "SEAL-JIT-024" : "SEAL-JIT-006"
            )
            if let failure = error as? StikJITError, case .ddiDownload = failure {
                return ImportFailure(
                    title: "开发者镜像下载失败",
                    reason: "下载未完成，请检查网络后重试。",
                    recovery: "重新启用 JIT",
                    code: "SEAL-JIT-006"
                )
            }
            if targetExited {
                let aborted = reason.localizedCaseInsensitiveContains("JIT target exited: X06")
                return ImportFailure(
                    title: aborted ? "\(appName) 启动时崩溃" : "\(appName) 已退出",
                    reason: aborted ? "目标应用在启用 JIT 的过程中崩溃，本次启动未完成。" : "目标应用在启用 JIT 的过程中退出。",
                    recovery: aborted ? "先单独打开目标应用。如果仍闪退，请检查该应用的安装版本。" : "重新打开目标应用后再试。",
                    code: "SEAL-JIT-024"
                )
            }
            if reason.localizedCaseInsensitiveContains("JIT attach was rejected: E96") {
                return ImportFailure(
                    title: "系统拒绝附加调试器",
                    reason: "设备已连接，但系统拒绝对当前应用进程启用调试（E96）。",
                    recovery: "退出目标应用已开启的调试会话，确认安装版本允许开发调试，再从应用发起 JIT。",
                    code: "SEAL-JIT-006"
                )
            }
            return ImportFailure(
                title: "无法启用 JIT",
                reason: reason,
                recovery: "确认设备已配对且连接可用，然后重试",
                code: "SEAL-JIT-006",
                route: .pairing
            )
        }
    }

    /// 设备通道的通用失败文案面向签名/续签；JIT 场景要换成对应措辞，
    /// 避免用户开 JIT 时被引导去「重试签名或续签」。
    private static func jitAdjustedFailure(_ failure: ImportFailure) -> ImportFailure {
        let reason: String
        let recovery: String
        switch failure.code {
        case "SEAL-INSTALL-701":
            reason = "\(SealVPNRoutePolicy.activeTunnelName) 通道未连接，无法为应用开启 JIT。"
            recovery = SealVPNRoutePolicy.tunnelUnavailableRecovery
        default:
            return failure
        }
        return ImportFailure(
            title: failure.title,
            reason: reason,
            recovery: recovery,
            code: failure.code,
            condition: failure.condition,
            action: failure.action,
            route: failure.route,
            retryDisposition: failure.retryDisposition,
            operation: failure.operation,
            origin: failure.origin
        )
    }

    private static func isJITTargetExit(_ reason: String) -> Bool {
        reason.localizedCaseInsensitiveContains("JIT target exited:")
    }

    private static func isRecoverableJITTransportFailure(_ error: Error) -> Bool {
        if let failure = error as? StikJITError, case .ddiDownload = failure { return false }
        // 「未受信任」不是传输抖动：重试只会让 iOS 再弹一次系统警告。
        let reason = error.localizedDescription
        guard !isJITTargetExit(reason), !isUntrustedJITFailure(error) else { return false }
        let message = reason.lowercased()
        return [
            "socket", "connection reset", "connection refused", "broken pipe",
            "timed out", "timeout", "unexpectedresponse", "unexpected response",
            "remote server", "dtx", "eof", "peer"
        ].contains(where: message.contains)
    }

    /// iOS 以「未受信任的开发者」拦截启动时的错误判定（中英文都覆盖）。
    static func isUntrustedJITFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        let texts = [nsError.localizedDescription]
            + nsError.userInfo.values.compactMap { $0 as? String }
        let message = texts.joined(separator: " ").lowercased()
        return [
            "untrusted", "not trusted", "未受信任", "不受信任",
            "未受信的开发者", "信任该开发者"
        ].contains(where: message.contains)
    }

    static func untrustedJITFailure(appName: String) -> ImportFailure {
        ImportFailure(
            title: "应用未受信任",
            reason: "「\(appName)」的新签名还没有被 iOS 信任，系统会拦截启动并反复弹出「未受信任的开发者」。",
            recovery: "去「设置 → 通用 → VPN与设备管理」信任该开发者后，再回来开启 JIT",
            code: "SEAL-JIT-017"
        )
    }

    func requestSigning(for app: AppRecord) async {
        guard signingTask == nil else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 请求签名: \(app.displayName) (\(app.id.uuidString.prefix(8)))")
        await load(force: true)
        // 已安装应用的单项续签与“全部续签/重试失败项”必须共用同一个队列：
        // 这样 profile-only、完整重签、Seal-last 与启动期自替换结算不会各走一份规则。
        if app.belongsInInstalledList {
            requestRenewalFromUI(appIDs: [app.id])
            return
        }
        let availableAccounts = accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
        guard availableAccounts.isEmpty == false else {
            alertFailure = accounts.isEmpty
                ? AccountAvailabilityFailure.missingAccount(operation: .sign)
                : AccountAvailabilityFailure.accountNeedsVerification(operation: .sign)
            return
        }

        // 宽松策略：已安装应用没有记录签名账号时，不拒绝，让用户选择账号进行续签
        continueSigningRequest(for: app, availableAccounts: availableAccounts)
    }

    /// 把 `RenewalAccountResolver` 的结果变成「账号」或「一条说清原因的提示 + 日志」。
    ///
    /// ⚠️ 每条失败出口都必须留痕：旧实现只设 `alertFailure`、**一行日志都不写** ⇒
    /// 真机上点「立即续签」被拒之后，日志里一条线索都没有
    ///（2026-09-24 构建 34 实测：`SEAL-AUTH-104b` 在 233 行日志里**零命中**，
    /// 而「点了续签却什么都没发生」正是最需要日志的场景）。
    /// 判据按 `AGENTS.md` §4：拿着这条日志要能说出下一步做什么。
    private func resolvedRenewalAccount(
        _ resolution: RenewalAccountResolver.Resolution,
        app: AppRecord
    ) async -> AppleAccountRecord? {
        switch resolution {
        case .resolved(let id):
            guard let account = verifiedAccounts.first(where: { $0.id == id }) else {
                // 解析器刚判定可用、这里却查不到：只可能被并发改动，如实报出即可。
                await logAccountResolutionFailure(
                    app: app,
                    code: "SEAL-AUTH-104b",
                    detail: "解析出的账号已不可用"
                )
                alertFailure = ImportFailure(
                    title: "Apple ID 不可用",
                    reason: "请选择一个已验证的 Apple ID 进行续签。",
                    recovery: "去「我的」",
                    code: "SEAL-AUTH-104b"
                )
                return nil
            }
            return account
        case .recordedAccountNeedsVerification(let id):
            let email = accounts.first(where: { $0.id == id })?.maskedEmail ?? "记录中的 Apple ID"
            await logAccountResolutionFailure(
                app: app,
                code: "SEAL-AUTH-104f",
                detail: "记录的签名账号需重新验证（\(email)）"
            )
            alertFailure = ImportFailure(
                title: "Apple ID 需要重新验证",
                reason: "\(app.name) 记录的签名账号（\(accounts.first(where: { $0.id == id }).map { fullEmail(for: $0) } ?? "Apple ID")）当前不可用，需要先在「我的」里重新验证后才能续签。",
                recovery: "前往「我的」重新验证 Apple ID",
                code: "SEAL-AUTH-104f",
                condition: .accountVerificationRequired,
                action: .reauthenticateAccount,
                route: .account,
                retryDisposition: .manual,
                operation: .renew,
                origin: .authentication
            )
            return nil
        case .recordedAccountMissing(let teamID):
            let team = (teamID?.isEmpty == false ? teamID! : "未知")
            await logAccountResolutionFailure(
                app: app,
                code: "SEAL-AUTH-104g",
                detail: "记录的账号已不存在，且没有同 Team（\(team)）的可用账号"
            )
            alertFailure = ImportFailure(
                title: "找不到原来的签名账号",
                reason: "前往「我的」添加原签名团队的 Apple ID，然后再续签。",
                recovery: "前往「我的」添加原团队的 Apple ID",
                code: "SEAL-AUTH-104g",
                condition: .recordedSigningIdentityUnavailable,
                action: .addAccount,
                route: .account,
                retryDisposition: .manual,
                operation: .renew,
                origin: .authentication
            )
            return nil
        case .noSelectableAccount:
            let failure = accounts.isEmpty
                ? AccountAvailabilityFailure.missingAccount(operation: .renew)
                : AccountAvailabilityFailure.accountNeedsVerification(operation: .renew)
            await logAccountResolutionFailure(
                app: app,
                code: failure.code,
                detail: "没有可用的 Apple ID（账号记录 \(accounts.count) 条）"
            )
            alertFailure = failure
            return nil
        }
    }

    /// 续签被拒时的统一留痕。
    ///
    /// 刻意把「应用、记录里的账号 UUID、记录里的 Team、账号记录条数」一起写进去 ——
    /// 只说一句「不可用」的日志，用户和排查者都看不出下一步做什么。
    private func logAccountResolutionFailure(
        app: AppRecord,
        code: String,
        detail: String
    ) async {
        let bundleID = app.mappedBundleIdentifier
            ?? app.preferredBundleIdentifier
            ?? app.originalBundleIdentifier
        try? await logStore?.append(
            category: .signing,
            level: .error,
            message: "续签被拒 [\(code)] \(app.name)（\(bundleID)）：\(detail)"
                + "；记录账号=\(app.accountID?.uuidString ?? "无")"
                + "，记录 Team=\(app.signingTeamID ?? "无")"
                + "，账号记录 \(accounts.count) 条（可用 \(verifiedAccounts.count) 条）",
            code: code
        )
    }

    func beginSigning(
        for app: AppRecord,
        accountID: UUID,
        requestedBundleIdentifier: String? = nil,
        completionMode: SigningCompletionMode = .signAndInstall,
        requiresFullReinstall: Bool = false
    ) async {
        guard signingTask == nil else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 开始签名: \(app.displayName) (\(app.id.uuidString.prefix(8))), 续签=\(app.belongsInInstalledList)")
        let isRenewal = app.belongsInInstalledList
        // 签名抽屉已选定账号，直接续签也已完成解析。这里只确认该账号仍可用。
        var account: AppleAccountRecord
        if isRenewal {
            let needsVerification = accounts.contains {
                $0.id == accountID && !AccountAvailabilityPolicy.isSelectable($0)
            }
            let resolution: RenewalAccountResolver.Resolution = needsVerification
                ? .recordedAccountNeedsVerification(accountID) : .resolved(accountID)
            guard let resolved = await resolvedRenewalAccount(resolution, app: app) else { return }
            account = resolved
        } else {
            // 全新签名：账号是用户在签名页明确选定的，不替换、不猜测。
            guard let picked = verifiedAccounts.first(where: { $0.id == accountID }) else {
                await logAccountResolutionFailure(
                    app: app,
                    code: "SEAL-AUTH-104b",
                    detail: "所选账号不可用"
                )
                alertFailure = ImportFailure(
                    title: "Apple ID 不可用",
                    reason: "请选择一个已验证的 Apple ID",
                    recovery: "去「我的」",
                    code: "SEAL-AUTH-104b"
                )
                return
            }
            account = picked
        }

        // Seal 覆盖安装必须保留运行包的 Team 与 Bundle ID：两者共同决定应用容器和
        // Keychain 访问组。身份读不到或目标不一致时停止，避免更新后 Apple ID 与本机数据丢失。
        if app.isSeal {
            let currentSeal = await SelfAppMetadata.installedIdentitySnapshot()
            guard let currentSeal, currentSeal.canSafelyIdentifySigners,
                  let currentSealTarget = currentSeal.mainTargetForSelfUpdate else {
                let evidence = currentSeal?.readFailureSummary ?? "运行包不可读"
                try? await logStore?.append(
                    category: .signing, level: .warning,
                    message: "自更新身份读取失败：\(evidence)", code: "SEAL-SELF-116"
                )
                alertFailure = ImportFailure(
                    title: "无法确认当前 Seal 身份",
                    reason: "Seal 无法读取当前安装包的 Team ID 或 Bundle ID。为保护 Apple ID、证书和本机数据，本次更新已停止。",
                    recovery: "重新打开 Seal 后重试",
                    code: "SEAL-SELF-116",
                    condition: .unexpected,
                    action: .restartSeal,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
                return
            }
            let currentSealTeam = currentSealTarget.teamIdentifier

            let targetBundleIdentifier: String
            do {
                targetBundleIdentifier = try BundleIDPolicy.targetBundleIdentifier(
                    for: app,
                    requestedBundleIdentifier: requestedBundleIdentifier
                )
            } catch let failure as ImportFailure {
                alertFailure = failure
                return
            } catch {
                alertFailure = ImportFailure(
                    title: "无法确认 Seal 更新包",
                    reason: "Seal 更新记录中的 Bundle ID 无法读取，不能确认它会覆盖当前应用。为保护 Apple ID 和本机数据，本次更新已停止。",
                    recovery: "重新导入与当前 Seal 相同的更新包",
                    code: "SEAL-SELF-117",
                    condition: .signedArtifactInvalid,
                    action: .reimportIPA,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
                return
            }
            guard targetBundleIdentifier.caseInsensitiveCompare(currentSealTarget.bundleIdentifier) == .orderedSame else {
                alertFailure = ImportFailure(
                    title: "Seal 更新包身份不一致",
                    reason: "当前 Seal 的 Bundle ID 是 \(currentSealTarget.bundleIdentifier)，更新包是 \(targetBundleIdentifier)。不同 Bundle ID 会被系统视为另一款 App，原有 Apple ID 和本机数据无法迁移。",
                    recovery: "重新导入与当前 Seal Bundle ID 相同的更新包",
                    code: "SEAL-SELF-117",
                    condition: .signedArtifactInvalid,
                    action: .reimportIPA,
                    retryDisposition: .manual,
                    operation: .sign,
                    origin: .signing
                )
                return
            }

            if account.teamID.caseInsensitiveCompare(currentSealTeam) != .orderedSame {
                if !isRenewal, let sameTeamAccount = verifiedAccounts.first(where: {
                    $0.teamID.caseInsensitiveCompare(currentSealTeam) == .orderedSame
                }) {
                    account = sameTeamAccount
                    try? await logStore?.append(
                        category: .signing,
                        message: "Seal 自更新沿用同 Team 账号 \(sameTeamAccount.maskedEmail)，保留原应用数据与 Keychain 访问组"
                    )
                } else {
                    alertFailure = ImportFailure(
                        title: "无法跨团队更新 Seal",
                        reason: "当前 Seal 属于团队 \(currentSealTeam)，所选账号属于团队 \(account.teamID)。跨团队签名会让 iOS 将 Seal 视为另一款应用，原有 Apple ID、应用记录和本机数据无法迁移。请添加或验证当前团队的 Apple ID 后重试。",
                        recovery: "前往「我的」",
                        code: "SEAL-AUTH-115",
                        condition: .accountVerificationRequired,
                        action: .addAccount,
                        route: .account,
                        retryDisposition: .manual,
                        operation: .sign,
                        origin: .authentication
                    )
                    return
                }
            }
        }

        if isRenewal == false {
            await selectActiveAccount(id: account.id)
        }
        startSigning(
            app: app,
            account: account,
            requestedBundleIdentifier: isRenewal ? nil : requestedBundleIdentifier,
            completionMode: completionMode,
            requiresFullReinstall: requiresFullReinstall
        )
    }

    private func continueSigningRequest(
        for app: AppRecord,
        availableAccounts: [AppleAccountRecord]
    ) {
        if app.belongsInInstalledList {
            guard let accountID = app.accountID,
                  let account = availableAccounts.first(where: { $0.id == accountID }) else {
                alertFailure = ImportFailure(
                    title: "签名账号不可用",
                reason: "上次签名这个应用的 Apple ID 已被删除或凭据失效。",
                recovery: "去「我的」添加账号",
                    code: "SEAL-AUTH-104c"
                )
                return
            }
            startSigning(app: app, account: account)
        } else if let activeAccountID,
                  let account = availableAccounts.first(where: { $0.id == activeAccountID }) {
            startSigning(app: app, account: account)
        } else if availableAccounts.count == 1, let account = availableAccounts.first {
            startSigning(app: app, account: account)
        } else {
            accountSelectionApp = app
        }
    }

    func resumePendingVPNAction() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 恢复 VPN 后继续操作")
        guard let action = pendingVPNAction else {
            _ = await refreshSigningChannel()
            return
        }
        alertFailure = nil
        guard await refreshSigningChannel() else {
            // 这一轮已经为了恢复连接跳过一次 LocalDevVPN：回跳后仍不可用就收口，
            // 不再弹同一个 706，否则会变成「弹窗 → LocalDevVPN → 回跳 → 弹窗」死循环。
            presentVPNRecovery(for: action, afterLocalDevVPNRoundTrip: true)
            return
        }
        pendingVPNAction = nil
        switch action {
        case .signing(
            let app,
            let accountID,
            let requestedBundleIdentifier,
            let completionMode
        ):
            if let accountID {
                await beginSigning(
                    for: app,
                    accountID: accountID,
                    requestedBundleIdentifier: requestedBundleIdentifier,
                    completionMode: completionMode
                )
            } else {
                await requestSigning(for: app)
            }
        case .batch:
            requestRenewAllFromUI()
        }
    }

    func cancelPendingVPNRecovery() {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 取消 VPN 恢复") }
        pendingVPNAction = nil
        alertFailure = nil
    }

    func selectAccount(_ account: AppleAccountRecord, for app: AppRecord) {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 为应用选择账号: \(app.displayName)，账号 \(account.id.uuidString.prefix(8))") }
        accountSelectionApp = nil
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard Task.isCancelled == false else { return }
            await self?.selectActiveAccount(id: account.id)
            self?.startSigning(app: app, account: account)
        }
    }

    func chooseAnotherAccount(for app: AppRecord) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 为应用换账号: \(app.displayName)")
        await load(force: true)
        guard accounts.contains(where: { AccountAvailabilityPolicy.isSelectable($0) }) else {
            let operation: FailureOperation = app.belongsInInstalledList ? .renew : .sign
            alertFailure = accounts.isEmpty
                ? AccountAvailabilityFailure.missingAccount(operation: operation)
                : AccountAvailabilityFailure.accountNeedsVerification(operation: operation)
            return
        }
        accountSelectionApp = app
    }

    func retrySigning() {
        guard let session = signingSession else { return }
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重试签名: \(session.app.displayName)") }
        restartSigning(session)
    }

    /// 「重新签名」场景：签名包已缺失/损坏/过期/设备不符/结构不完整，
    /// 必须强制重新走完整签名（不复用本机缓存的旧签名包），否则会对同一个坏包反复安装。
    func retrySigningFromScratch() {
        guard let session = signingSession else { return }
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 从头重新签名: \(session.app.displayName)") }
        restartSigning(
            session,
            forceResign: true
        )
    }

    /// 签名被双重认证中断时（SEAL-AUTH-101a），进度页跳去账号验证**前**调用：
    /// 把失败会话存下，等重新验证成功后自动续跑（见下面的 resume）。
    /// 其他失败不存 —— 它们的恢复路径不经过账号验证，存了会被无关的验证
    /// 事件误触发；批量续签不走单签会话，也不在此列。
    func stashInterruptedSigningForReauthentication() {
        guard let session = signingSession,
              case .failed(let failure) = session.status,
              failure.isTwoFactorInterruption else { return }
        pendingReauthenticationSigning = session
        Task { try? await logStore?.append(category: .signing, level: .info, message: "[SEAL-OP] 签名被双重认证中断，已保留上下文，等待重新验证后自动续跑: \(session.app.displayName)") }
    }

    /// 账号重新验证成功后，把被双重认证中断的那次签名接着跑完。
    ///
    /// 守门（任一不过都不动，且**不消费**待续签名）：
    /// ① 验证成功的必须是当初签名用的那个账号 —— 验证了别的账号，
    ///    原签名照样过不了 Apple 那关，续跑只是再失败一次；
    /// ② 当前没有别的签名在跑、没有签名会话开着 —— 不抢占用户正在做的事。
    /// 真正开跑前再复核一遍 ②（等验证页退场的那 400ms 里用户可能已手动开签）。
    private func resumeInterruptedSigningAfterReauthentication(accountID: UUID) {
        guard let pending = pendingReauthenticationSigning else { return }
        guard pending.account?.id == accountID else { return }
        guard signingTask == nil, signingSession == nil else { return }
        pendingReauthenticationSigning = nil
        Task { [weak self] in
            guard let self else { return }
            // 等设置页的全屏验证页退场后再呈现签名抽屉，避免两层呈现抢占
            // （`selectAccount` 用的同一招：延迟 350ms 等退场动画走完）。
            try? await Task.sleep(for: .milliseconds(400))
            guard signingTask == nil, signingSession == nil else {
                pendingReauthenticationSigning = pending
                return
            }
            await load(force: true)
            guard let account = accounts.first(where: { $0.id == accountID }),
                  AccountAvailabilityPolicy.isSelectable(account) else {
                try? await logStore?.append(
                    category: .signing,
                    level: .warning,
                    message: "自动续跑签名取消：重新验证的账号当前不可用（\(pending.app.displayName)）"
                )
                return
            }
            let app = apps.first(where: { $0.id == pending.app.id }) ?? pending.app
            var resumed = SigningSession(
                app: app,
                account: account,
                requestedBundleIdentifier: pending.requestedBundleIdentifier,
                selectedCertificateSerialNumber: pending.selectedCertificateSerialNumber,
                completionMode: pending.completionMode,
                status: .running(.preparingAccount)
            )
            try? await logStore?.append(
                category: .signing,
                level: .info,
                message: "[SEAL-OP] 账号已重新验证，自动续跑被双重认证中断的签名: \(app.displayName)"
            )
            // 落会话与开跑之间不许再有 await：上面那次日志写入是最后一次让行，
            // 让行期间用户可能已手动开签 —— 再复核一遍，忙就把待续签名放回去。
            guard signingTask == nil, signingSession == nil else {
                pendingReauthenticationSigning = pending
                return
            }
            resumed.requiresFullReinstall = pending.requiresFullReinstall
            signingSession = resumed
            selectedOperationApp = app
            shouldOpenApps = true
            restartSigning(resumed)
        }
    }

    func didImportDevelopmentCertificate(_ account: AppleAccountRecord, secret: AccountSecret) async {
        guard hasLoaded, let index = accounts.firstIndex(where: { $0.id == account.id }) else {
            await load(force: true)
            return
        }
        // 导入前开始的钥匙串读取不能覆盖刚通过回读校验的证书。
        loadGeneration &+= 1
        accounts[index] = account
        accountSecrets[account.id] = secret
        fullAccountEmails[account.id] = secret.email
        await refreshCertAvailability()
    }

    func resumeAfterCertificateImport(_ account: AppleAccountRecord, sessionID: UUID?, batch: BatchCertificateRecovery?) {
        if let batch {
            guard batch.accountID == account.id, batchCertificateRecovery == batch else { return }
            Task {
                if let batchRefreshTask { await batchRefreshTask.value }
                guard batchCertificateRecovery == batch else { return }
                batchCertificateRecovery = nil
                refreshFailedItems()
            }
            return
        }
        guard var current = signingSession, current.id == sessionID, current.account?.id == account.id,
              case .failed(let failure) = current.status,
              CertificateRequestFailurePolicy.recoveryEligibleCodes.contains(failure.code) else { return }
        current.selectedCertificateSerialNumber = account.selectedCertificateSerialNumber
        signingSession = current
        restartSigning(current, importedAccount: account)
    }

    func loadCertificateSacrificeCandidates() async throws -> CertificateSacrificeCandidateLoadResult {
        guard let session = signingSession else {
            try? await logStore?.append(
                category: .signing,
                level: .warning,
                message: "证书候选读取未发起：签名恢复会话已结束，未请求 Apple"
            )
            return .empty(.recoverySessionEnded)
        }
        guard case .failed(let failure) = session.status,
              CertificateRequestFailurePolicy.recoveryEligibleCodes.contains(failure.code) else {
            try? await logStore?.append(
                category: .signing,
                level: .warning,
                message: "证书候选读取未发起：当前签名状态不允许证书恢复，未请求 Apple"
            )
            return .empty(.recoverySessionEnded)
        }
        guard let account = session.account, let signingCoordinator else {
            try? await logStore?.append(
                category: .signing,
                level: .error,
                message: "证书候选读取未发起：签名协调器不可用，未请求 Apple"
            )
            return .empty(.recoverySessionEnded)
        }
        return try await signingCoordinator.certificateSacrificeCandidates(
            accountID: account.id,
            allowSealSigner: session.app.isSeal
        )
    }

    /// 用户在证书页点击主按钮后，只撤销所选证书，再重试当前签名。
    func confirmCertificateSacrificeAndRetry(serialNumber: String) {
        guard let session = signingSession,
              let account = session.account,
              case .failed(let failure) = session.status,
              CertificateRequestFailurePolicy.recoveryEligibleCodes.contains(failure.code),
              signingTask == nil,
              let signingCoordinator else { return }
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 确认证书牺牲并重试签名: \(session.app.displayName)") }
        // 走同一条阶段推进路径（而不是直接赋值 `status`）：阶段与「本阶段起点」一起落。
        // 绕过 `updateSigningStage` 的话，进度估算的起点会停在**上一个**阶段 ——
        // 表现是进度从旧阶段的数值开始爬，而不是从本阶段的地板值起。
        updateSigningStage(.preparingCertificate)
        signingTask = Task { [weak self] in
            guard let self else { return }
            var retrySession: SigningSession?
            // defer 保证取消路径也释放 signingTask（restartSigning 有 signingTask == nil 门禁，
            // 漏清会把后续所有重试卡死）；成功时在 defer 里接力重启签名。
            defer {
                signingTask = nil
                if let retrySession {
                    restartSigning(
                        retrySession
                    )
                }
            }
            do {
                let result = try await signingCoordinator
                    .revokeKeylessCertificateAfterConfirmation(
                        accountID: account.id,
                        serialNumber: serialNumber,
                        allowSealSigner: session.app.isSeal
                    )
                try? await logStore?.append(
                    category: .signing,
                    message: "用户确认撤销 \(result.revokedSerials.count) 张无钥匙证书，继续本次签名"
                )
                retrySession = session
            } catch is CancellationError {
                if !isSigningCancellationDismissing { signingSession = nil }
            } catch let sacrificeFailure as ImportFailure {
                signingSession?.status = .failed(sacrificeFailure)
            } catch {
                try? await logStore?.append(category: .signing, level: .error,
                    message: "SEAL-SIGN-500 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-SIGN-500")
                signingSession?.status = .failed(Self.unexpectedSigningFailure(error))
            }
        }
    }

    func loadBatchCertificateSacrificeCandidates() async throws -> CertificateSacrificeCandidateLoadResult {
        guard let recovery = batchCertificateRecovery,
              let signingCoordinator else { return .empty(.recoverySessionEnded) }
        return try await signingCoordinator.certificateSacrificeCandidates(
            accountID: recovery.accountID,
            allowSealSigner: recovery.isSeal
        )
    }

    func confirmBatchCertificateSacrificeAndRetry(serialNumber: String) {
        guard let recovery = batchCertificateRecovery,
              let signingCoordinator else { return }
        Task {
            // 批次结果可能先于日志镜像及列表刷新显示；待本轮完全收尾后再改证书。
            if let batchRefreshTask { await batchRefreshTask.value }
            guard batchCertificateRecovery == recovery else { return }
            do {
                _ = try await signingCoordinator.revokeKeylessCertificateAfterConfirmation(
                    accountID: recovery.accountID,
                    serialNumber: serialNumber,
                    allowSealSigner: recovery.isSeal
                )
                batchCertificateRecovery = nil
                refreshFailedItems()
            } catch let failure as ImportFailure {
                alertFailure = failure
            } catch {
                alertFailure = Self.unexpectedSigningFailure(error)
            }
        }
    }

    /// 取消当前签名 / 续签（运行中抽屉的「取消」）。
    ///
    /// **硬取消**：界面立刻收起、任务立刻取消、相关租约立刻全部释放，并且主动拆掉
    /// 底层设备会话 —— 用户取消后可以马上发起下一次签名 / 续签，不必等上一轮退出。
    /// `Minimuxer.stageAndInstall` 是同步阻塞 FFI、没有取消机制，所以「终止」的实际
    /// 手段是 `channel.reset()`（`RustIdevice.invalidateConnection()`）：它让正在阻塞的
    /// 调用尽快失败返回，随后的新操作会重建连接。
    func cancelSigning() {
        guard !isSigningCancellationDismissing else { return }
        isSigningCancellationDismissing = true
        if let receipt = readCellularInstallationReceipt(allowExpired: true),
           let appID = signingSession?.app.id ?? selectedOperationApp?.id, receipt.appID == appID {
            if recoveringCellularInstallationID == receipt.id { recoveringCellularInstallationTask?.cancel() }
            abandonInstallationReceipt(id: receipt.id)
        }
        let appName = signingSession?.app.displayName
        if let appName {
            Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 取消签名: \(appName)") }
        }
        if let session = signingSession, let artifact = session.otaSubmittedArtifact {
            if let bundleID = artifact.mappedBundleIdentifier { SealLocalOTAInstaller.shared.detach(bundleID: bundleID) }
            if case .running = session.status {
                Task { await recordCertificateSigning(session, app: artifact, outcome: .awaitingConfirmation) }
            }
        }
        // 不等旧任务自行收尾：直接清会话与任务引用。旧任务的 defer 稍后会再置一次
        // nil（无害）；若它永远挂在 FFI 上，也不会把下一次操作挡在门禁外。
        signingSession = nil
        signingTask?.cancel()
        signingTask = nil
        cachedPackageInstallTask?.cancel()
        cachedPackageInstallTask = nil
        installingCachedPackageAppID = nil
        selectedOperationApp = nil
        operationCoordinator?.forceRelease(kinds: [.signing, .renewing, .installing])
        // Cancellation belongs to this task. Resetting the shared channel here can
        // destroy a newer diagnostic or an uncancellable native installation.
        guard let appName else { return }
        Task { [weak self] in
            try? await self?.logStore?.append(
                category: .signing,
                level: .warning,
                message: "用户取消签名/续签：\(appName)，已取消本轮等待；已提交的系统安装以实际结果为准",
                code: "SEAL-SIGN-012"
            )
            await self?.load(force: true)
        }
    }

    func dismissSigningResult() {
        guard let signingSession else { return }
        if case .running = signingSession.status { return }
        self.signingSession = nil
        selectedOperationApp = nil
        // 结果已在 runSigning 结束时作为 RenewalRoundSummary 写入；关闭抽屉只是 UI
        // 清理，不能再制造一条旧格式结果日志，否则单独续签会显示两次结果。
    }

    @discardableResult
    func updatePreferredBundleIdentifier(for app: AppRecord, value: String, forCertificate: Bool) async -> Bool {
        guard let appStore, BundleIDPolicy.isEditable(app) else { return false }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 修改 Bundle ID: \(app.displayName) -> \(value)")
        guard let operationLease = await acquireOperation(.updatingApp, appID: app.id) else {
            alertFailure = operationConflictFailure(requested: .updatingApp)
            return false
        }
        defer { releaseOperation(operationLease) }
        guard let latest = try? await appStore.fetchAll().first(where: { $0.id == app.id }),
              latest.ipaRelativePath == app.ipaRelativePath,
              BundleIDPolicy.isEditable(latest) else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let validationError = BundleIDPolicy.validationError(for: trimmed, allowsEmoji: forCertificate) {
            alertFailure = ImportFailure(
                title: "应用 ID 无效",
                reason: validationError,
                recovery: "修改应用 ID",
                code: "SEAL-BUNDLE-001a"
            )
            return false
        }
        do {
            var updated = latest
            if forCertificate {
                updated.certificateBundleIDDraft = trimmed
            } else {
                updated.preferredBundleIdentifier = trimmed
            }
            try await appStore.save(updated)
            await load(force: true)
            return true
        } catch {
            alertFailure = ImportFailure(
                title: "无法保存应用 ID",
                reason: "Bundle ID 没能保存到本机。请检查本机存储空间是否充足，然后重新输入保存；如果反复失败，\(ImportFailure.sendLogToAuthor)。",
                recovery: "知道了",
                code: "SEAL-BUNDLE-003"
            )
            return false
        }
    }

    @discardableResult
    func updatePreferredDisplayName(for app: AppRecord, name: String) async -> Bool {
        guard let appStore else { return false }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 修改显示名: \(app.displayName) -> \(name)")
        guard let operationLease = await acquireOperation(.updatingApp, appID: app.id) else {
            alertFailure = operationConflictFailure(requested: .updatingApp)
            return false
        }
        defer { releaseOperation(operationLease) }
        guard let latest = try? await appStore.fetchAll().first(where: { $0.id == app.id }),
              latest.ipaRelativePath == app.ipaRelativePath else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            alertFailure = ImportFailure(
                title: "App 名称无效",
                reason: "App 名称不能为空。",
                recovery: "修改 App 名称",
                code: "SEAL-CUSTOM-001"
            )
            return false
        }
        do {
            var updated = latest
            guard latest.signedArtifactStatus != .awaitingVerification else { return false }
            updated.preferredDisplayName = trimmed == latest.name ? nil : trimmed
            if updated.preferredDisplayName != latest.preferredDisplayName {
                SignedArtifactSnapshot.markCustomizationChanged(in: &updated)
            }
            try await appStore.save(updated)
            await load(force: true)
            return true
        } catch {
            alertFailure = ImportFailure(
                title: "无法保存 App 名称",
                reason: "App 名称没能保存到本机。请检查本机存储空间是否充足，然后重新输入保存；如果反复失败，\(ImportFailure.sendLogToAuthor)。",
                recovery: "知道了",
                code: "SEAL-CUSTOM-002"
            )
            return false
        }
    }

    /// Repair old installed records only from the exact signed artifact. The unsigned source
    /// may differ from the package installed on device and cannot prove its plugin inventory.
    func signedPluginPaths(for app: AppRecord) async throws -> [String] {
        if let paths = app.pendingSignedSnapshot?.installedPluginPaths, !paths.isEmpty { return paths }
        guard let fileStore, let path = app.signedIPARelativePath, !path.isEmpty else {
            throw CocoaError(.fileNoSuchFile)
        }
        let url = try await fileStore.fileURL(relativePath: path)
        return try await Task.detached(priority: .utility) {
            let archive = try ZIPFoundation.Archive(url: url, accessMode: .read)
            return try IPAPluginEdit.validateSignedArtifact(signedArchive: archive)
        }.value
    }

    func recoverInstalledPluginInventory(for appID: UUID) async {
        guard let appStore, let fileStore,
              let record = apps.first(where: { $0.id == appID }),
              record.belongsInInstalledList,
              record.installedPluginPaths == nil || record.installedPluginPaths?.isEmpty == true else { return }

        guard let signedPath = record.signedIPARelativePath,
              !signedPath.isEmpty,
              (try? await fileStore.exists(relativePath: signedPath)) == true,
              let signedURL = try? await fileStore.fileURL(relativePath: signedPath),
              let inventory = try? await Task.detached(priority: .utility, operation: {
                  let archive = try ZIPFoundation.Archive(url: signedURL, accessMode: .read)
                  return try IPAPluginEdit.validateSignedArtifact(signedArchive: archive)
              }).value,
              var latest = try? await appStore.fetchAll().first(where: { $0.id == appID }),
              latest.belongsInInstalledList,
              latest.installedPluginPaths == nil || latest.installedPluginPaths?.isEmpty == true else { return }

        // A previous Seal version could have persisted a false empty inventory. Re-scan
        // the package, but avoid rewriting an already-correct empty list on every detail open.
        if inventory.isEmpty, latest.installedPluginPaths?.isEmpty == true { return }

        latest.installedPluginPaths = inventory
        do {
            try await appStore.save(latest)
            try? await logStore?.append(
                category: .installation,
                level: .info,
                message: "已从最终签名包补齐已安装应用插件清单：\(latest.displayName)，核验 \(inventory.count) 个"
            )
            await load(force: true)
        } catch {
            try? await logStore?.append(
                category: .installation,
                level: .warning,
                message: "已读取插件清单，但写回应用记录失败：\(latest.displayName)；\(ErrorDiagnosticFormatter.diagnostic(for: error))"
            )
        }
    }

    func pluginPlan(for app: AppRecord) async throws -> IPAPluginPlanSnapshot {
        guard let fileStore else { throw IPAPluginEdit.failure("找不到待安装包。") }
        let ipa = try await fileStore.fileURL(relativePath: app.ipaRelativePath)
        let oldDraft = try await fileStore.pluginEditingSource(relativePath: app.ipaRelativePath).hasDraft
        let package = try IPAPluginPlan.directory(for: ipa)

        if let cached = pluginPlanCache[app.id], cached.package == package,
           cached.snapshot.oldDraft == oldDraft {
            return cached.snapshot
        }
        if let request = pluginPlanRequests[app.id], request.package == package {
            return try await request.task.value
        }

        let task = Task.detached(priority: .userInitiated) {
            let plan = try IPAPluginPlan.read(for: ipa)
            let items = try IPAPluginEdit.injectedInventory(ipa: ipa)
            return IPAPluginPlanSnapshot(libraries: items, plan: plan, oldDraft: oldDraft)
        }
        let requestID = UUID()
        pluginPlanRequests[app.id] = PluginPlanRequest(id: requestID, package: package, task: task)
        defer {
            if pluginPlanRequests[app.id]?.id == requestID {
                pluginPlanRequests.removeValue(forKey: app.id)
            }
        }
        let snapshot = try await task.value
        if pluginPlanRequests[app.id]?.id == requestID {
            if pluginPlanCache.count >= 24, pluginPlanCache[app.id] == nil {
                pluginPlanCache.removeAll(keepingCapacity: true)
            }
            pluginPlanCache[app.id] = (package, snapshot)
        }
        return snapshot
    }

    private func invalidatePluginPlan(for appID: UUID) {
        pluginPlanCache.removeValue(forKey: appID)
        pluginPlanRequests.removeValue(forKey: appID)
    }

    private func updateCachedPluginPlan(_ plan: IPAPluginPlan, for appID: UUID) {
        pluginPlanRequests.removeValue(forKey: appID)
        if let cached = pluginPlanCache[appID], !cached.snapshot.oldDraft {
            pluginPlanCache[appID] = (cached.package, IPAPluginPlanSnapshot(
                libraries: cached.snapshot.libraries, plan: plan, oldDraft: false
            ))
        }
    }

    func logPluginFailure(operation: String, failure: ImportFailure) async {
        try? await logStore?.append(
            category: .system,
            level: .warning,
            message: "插件\(operation)失败：\(failure.userMessage)",
            code: failure.code
        )
    }

    func savePluginPlan(for app: AppRecord, plan: IPAPluginPlan, additions: [UUID: URL]) async throws {
        guard let appStore, let fileStore,
              let lease = await acquireOperation(.updatingApp, appID: app.id) else {
            throw operationConflictFailure(requested: .updatingApp)
        }
        defer { releaseOperation(lease) }
        guard let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.canManageSigningPlugins, current.ipaRelativePath == app.ipaRelativePath,
              current.importedAt == app.importedAt, current.belongsInInstalledList == app.belongsInInstalledList else {
            throw IPAPluginEdit.failure("待安装包已变化。")
        }
        try await fileStore.savePluginPlan(relativePath: current.ipaRelativePath, plan: plan, additions: additions)
        updateCachedPluginPlan(plan, for: current.id)
    }

    func preparePluginImports(
        _ urls: [URL], for app: AppRecord, targetBundleIdentifier: String
    ) async throws -> [URL] {
        guard let fileStore else { throw IPAPluginEdit.failure("找不到待安装包。") }
        let source = try await fileStore.fileURL(relativePath: app.ipaRelativePath)
        let logger = logStore
        try? await logger?.append(category: .system,
            message: "插件添加：选择器已交付 \(urls.count) 项，开始读取本地副本")
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let copies = try SealPickedFileCopy.stageCopies(urls)
            do {
                try Task.checkCancellation()
                try? await logger?.append(category: .system,
                    message: "插件添加：文件副本读取完成，开始解析格式与目标架构")
                let prepared = try IPAPluginEdit.preparePickerImports(
                    copies, appIPA: source, targetBundleIdentifier: targetBundleIdentifier
                )
                if Task.isCancelled {
                    prepared.forEach { SealPickedFileCopy.discard(at: $0) }
                    throw CancellationError()
                }
                try? await logger?.append(category: .system,
                    message: "插件添加：解析通过，共 \(prepared.count) 项，交回插件列表")
                return prepared
            } catch {
                copies.forEach { SealPickedFileCopy.discard(at: $0) }
                throw error
            }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func queueDownloadedPlugins(_ urls: [URL], for app: AppRecord) async throws {
        guard let fileStore, let appStore,
              let lease = await acquireOperation(.updatingApp, appID: app.id) else {
            throw operationConflictFailure(requested: .updatingApp)
        }
        defer { releaseOperation(lease) }
        guard let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.canEditPlugins, current.ipaRelativePath == app.ipaRelativePath else {
            throw IPAPluginEdit.failure("待签名包已变化。")
        }
        let draft = try await pluginPlan(for: current)
        guard !draft.oldDraft else {
            throw IPAPluginEdit.failure("请先在此应用的插件管理中保存旧草稿。")
        }
        let sourceIPA = try await fileStore.fileURL(relativePath: current.ipaRelativePath)
        // 下载中心尚未选签名方式。只采用明确的目标，不把两份不同的草稿混在一起。
        let target = current.pluginImportTarget
        try await Task.detached(priority: .userInitiated) {
            try IPAPluginEdit.preflightImports(urls, appIPA: sourceIPA, targetBundleIdentifier: target)
        }.value
        var plan = draft.plan
        var existing = Set(plan.additions.map { $0.name.lowercased() })
        existing.formUnion(draft.libraries.filter { !plan.removals.contains($0.path) }.map { $0.name.lowercased() })
        var additions: [UUID: URL] = [:]
        for url in urls {
            let name = url.lastPathComponent
            guard existing.insert(name.lowercased()).inserted else {
                throw IPAPluginEdit.failure("应用内已有同名库「\(name)」，请在插件管理中处理。")
            }
            let addition = IPAPluginPlan.Addition(id: UUID(), name: name)
            plan.additions.append(addition)
            additions[addition.id] = url
        }
        try await fileStore.savePluginPlan(relativePath: current.ipaRelativePath, plan: plan, additions: additions)
        updateCachedPluginPlan(plan, for: current.id)
    }

    func pluginDraft(for app: AppRecord) async throws -> (paths: [String], hasDraft: Bool) {
        guard let fileStore else { throw IPAPluginEdit.failure("找不到待安装包。") }
        let source = try await fileStore.pluginEditingSource(relativePath: app.ipaRelativePath)
        let paths = try await Task.detached(priority: .userInitiated) {
            try source.isWorkspace ? IPAPluginEdit.workspacePlugins(in: source.url) : IPAPluginEdit.list(in: source.url)
        }.value
        return (paths, source.hasDraft)
    }

    func savePluginDraft(for app: AppRecord) async throws {
        guard let appStore, let fileStore,
              let lease = await acquireOperation(.updatingApp, appID: app.id) else {
            throw operationConflictFailure(requested: .updatingApp)
        }
        defer { releaseOperation(lease) }
        guard let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.canManageSigningPlugins, current.ipaRelativePath == app.ipaRelativePath,
              current.importedAt == app.importedAt, current.belongsInInstalledList == app.belongsInInstalledList else {
            throw IPAPluginEdit.failure("待安装包已变化。")
        }
        try await fileStore.savePluginDraft(relativePath: current.ipaRelativePath)
        invalidatePluginPlan(for: current.id)
    }

    func pluginComponents(for app: AppRecord, path: String) async throws -> [String] {
        guard let fileStore else { throw IPAPluginEdit.failure("找不到待安装包。") }
        let source = try await fileStore.pluginEditingSource(relativePath: app.ipaRelativePath)
        return try await Task.detached(priority: .userInitiated) {
            if source.isWorkspace {
                let plugin = try IPAPluginEdit.workspacePlugin(at: path, in: source.url)
                return try FileManager.default.contentsOfDirectory(atPath: plugin.path).sorted()
            }
            return try IPAPluginEdit.components(of: path, in: source.url)
        }.value
    }

    func exportPlugins(
        for app: AppRecord, paths: [String], additions: [IPAPluginPlan.Addition], staged: [UUID: URL]
    ) async throws -> IPAPluginEdit.Export {
        guard let fileStore, let lease = await acquireOperation(.updatingApp, appID: app.id) else {
            throw operationConflictFailure(requested: .updatingApp)
        }
        defer { releaseOperation(lease) }
        return try await IPAExportService.preparePlugins(
            relativePath: app.ipaRelativePath,
            paths: paths,
            additions: additions,
            staged: staged,
            fileStore: fileStore
        )
    }

    func editPlugins(for app: AppRecord, edit: IPAPluginEdit) async throws -> [String] {
        guard let appStore, let fileStore,
              let lease = await acquireOperation(.updatingApp, appID: app.id) else {
            throw operationConflictFailure(requested: .updatingApp)
        }
        defer { releaseOperation(lease) }
        guard let current = try await appStore.fetchAll().first(where: { $0.id == app.id }),
              current.canEditPlugins else {
            throw IPAPluginEdit.failure("此包已不在待签名列表。请返回列表后重试。")
        }
        do {
            let updated = try await fileStore.editPlugins(relativePath: current.ipaRelativePath, edit: edit)
            invalidatePluginPlan(for: current.id)
            try? await logStore?.append(
                category: .system,
                message: "待安装 IPA 插件草稿已写入，共 \(updated.count) 个插件",
                code: "SEAL-PLUGIN-002"
            )
            return updated
        } catch {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "待安装 IPA 插件修改失败：\((error as? ImportFailure)?.userMessage ?? error.localizedDescription)",
                code: "SEAL-PLUGIN-001"
            )
            throw error
        }
    }

    func reportIconFileImportFailure(_ error: Error) async {
        let failure = ImportFailure(title: "无法导入图标", reason: error.localizedDescription,
                                    recovery: "重新选择可读取的图片", code: "SEAL-CUSTOM-006")
        alertFailure = failure
        await logImportFailure(failure)
    }

    @discardableResult
    func updatePreferredIcon(for app: AppRecord, data: Data?) async -> Bool {
        guard let appStore, let fileStore else { return false }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 修改图标: \(app.displayName) (\(app.id.uuidString.prefix(8)))")
        guard let operationLease = await acquireOperation(.updatingApp, appID: app.id) else {
            alertFailure = operationConflictFailure(requested: .updatingApp)
            return false
        }
        defer { releaseOperation(operationLease) }
        guard let latest = try? await appStore.fetchAll().first(where: { $0.id == app.id }),
              latest.ipaRelativePath == app.ipaRelativePath else { return false }
        guard latest.signedArtifactStatus != .awaitingVerification else { return false }
        let previousIconData: Data?
        do {
            if let previousPath = latest.preferredIconRelativePath,
               try await fileStore.exists(relativePath: previousPath) {
                previousIconData = try await fileStore.read(relativePath: previousPath)
            } else {
                previousIconData = nil
            }
        } catch {
            alertFailure = ImportFailure(
                title: "无法读取现有图标",
                reason: "Seal 无法先保存当前图标的恢复副本，因此没有更改图标。",
                recovery: "检查应用存储空间后重试",
                code: "SEAL-CUSTOM-005"
            )
            return false
        }
        do {
            var updated = latest
            if let data {
                updated.preferredIconRelativePath = try await fileStore.storePreferredIcon(data: data, appID: app.id)
            } else {
                try await fileStore.removePreferredIcon(appID: app.id)
                updated.preferredIconRelativePath = nil
            }
            if previousIconData != data || latest.preferredIconRelativePath != updated.preferredIconRelativePath {
                SignedArtifactSnapshot.markCustomizationChanged(in: &updated)
            }
            try await appStore.save(updated)
            let newIconData: Data?
            if let path = updated.displayIconRelativePath,
               let data = try? await fileStore.read(relativePath: path) {
                newIconData = data
            } else {
                newIconData = nil
            }
            await MainActor.run {
                iconData[updated.id] = newIconData
            }
            invalidateDecodedIcon(for: updated.id)
            // 问题8修复：跟 updatePreferredDisplayName 保持一致，保存成功后刷新 apps，
            // 避免后续用旧记录保存时把新图标路径覆盖掉。
            await load(force: true)
            return true
        } catch {
            // 文件先写、记录后存。记录保存失败时补回旧文件状态，避免显示失败但磁盘图标已换。
            do {
                if let previousIconData {
                    _ = try await fileStore.storePreferredIcon(data: previousIconData, appID: app.id)
                } else {
                    try await fileStore.removePreferredIcon(appID: app.id)
                }
            } catch {
                try? await logStore?.append(
                    category: .system,
                    level: .error,
                    message: "回滚自定义图标失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: "SEAL-CUSTOM-004"
                )
            }
            alertFailure = ImportFailure(
                title: "无法保存 App 图标",
                reason: "图标文件没能写入本机存储，可能是存储空间不足。请清理一些空间后，重新选择图标。",
                recovery: "知道了",
                code: "SEAL-CUSTOM-003"
            )
            return false
        }
    }

    func retryInstallationForCurrentSigningSession(usePublicOTA: Bool = false, expectedSessionID: UUID? = nil) async {
        guard let session = signingSession, canRetryInstallation(in: session) else { return }
        if let expectedSessionID, session.id != expectedSessionID { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重试安装: \(session.app.displayName)")
        await load(force: true)
        guard canRetryInstallation(in: session) else { return }
        guard let signedApp = apps.first(where: { $0.id == session.app.id && $0.hasSignedArtifact }) else {
            alertFailure = ImportFailure(
                title: "无法重新安装",
                reason: "本机没有可用于安装的签名包。",
                recovery: "重新签名",
                code: "SEAL-INSTALL-715"
            )
            return
        }
        _ = await installSignedArtifact(signedApp, retrying: session, usePublicOTA: usePublicOTA)
    }

    private func canRetryInstallation(in session: SigningSession) -> Bool {
        guard case .failed(let failure) = session.status,
              !MinimuxerInstallChannel.isWaitingForInstallResult(failure) else { return false }
        return !Task.isCancelled && !isSigningCancellationDismissing
            && selectedOperationApp?.id == session.app.id
            && signingSession?.id == session.id && signingSession?.status == session.status
    }

    func hasReusableSignedPackage(for session: SigningSession) async -> Bool {
        let app = await latestStoredApp(for: session.app)
        let signedAt = app.pendingSignedSnapshot?.identity?.signedAt ?? app.lastSignedAt
        return app.hasSignedArtifact && SignedArtifactSnapshot.canReuseCustomization(app) && (signedAt.map { $0 >= session.startedAt } ?? false)
    }

    func distributionUpdateAction(for app: AppRecord) async -> String? {
        await signingCoordinator?.distributionUpdateAction(for: app)
    }

    func installDistributionUpdate(
        _ app: AppRecord,
        onHandoff: @escaping @MainActor @Sendable () -> Void
    ) async -> Bool {
        guard let signingCoordinator,
              let lease = await acquireOperation(.installing, appID: app.id) else {
            alertFailure = operationConflictFailure(requested: .installing)
            return false
        }
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Seal Distribution Update")
        defer {
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
            releaseOperation(lease)
        }
        do {
            let useCellularHandoff = (try? await RequiresCellularRenewalIntent.resolveNetwork()) == true
            let pauseCellular: (@Sendable () async throws -> Bool)?
            if useCellularHandoff {
                pauseCellular = { [weak self] in
                    try await self?.pauseCellularForInstallation(appID: app.id) ?? false
                }
            } else {
                pauseCellular = nil
            }
            defer { if useCellularHandoff { finishCellularInstallationHandoff() } }
            try await signingCoordinator.installDistributionUpdate(
                app, pauseCellularForInstallation: pauseCellular, onHandoff: onHandoff
            )
            try? await logStore?.append(
                category: .installation,
                message: "分发包已提交系统，等待新版 Seal 启动核验"
            )
            return true
        } catch let failure as ImportFailure {
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "分发包覆盖安装失败：\(failure.userMessage)",
                code: failure.code,
                operationResult: .failure
            )
            alertFailure = failure
            return false
        } catch {
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "分发包覆盖安装失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-SELF-121",
                operationResult: .failure
            )
            alertFailure = ImportFailure(
                title: "无法安装 Seal",
                reason: "请确认 IPA 使用当前 Seal 的证书签名，描述文件仍有效，并适用于这台设备。",
                recovery: "知道了",
                code: "SEAL-SELF-121"
            )
            return false
        }
    }

    func prepareCellularRenewalForShortcut() async throws -> String {
        SealPacketTunnelController.shared.enterShortcut()
        defer { SealPacketTunnelController.shared.leaveShortcut() }
        guard renewalShortcutHandoff?.appIDs == nil, inspectedRenewalSelection() == nil else {
            throw operationConflictFailure(requested: .renewing)
        }
        let startedAt = Date()
        do {
            try Task.checkCancellation()
            guard let signingCoordinator,
                  let coordinator = operationCoordinator,
                  let lease = await coordinator.beginWaiting(.renewing, timeout: 3) else {
                try Task.checkCancellation()
                throw operationConflictFailure(requested: .renewing)
            }
            defer { releaseOperation(lease) }
            return try await withTaskCancellationHandler {
                try await signingCoordinator.prepareCellularRenewal()
            } onCancel: {
                Task { @MainActor in coordinator.end(lease) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try? await logStore?.append(category: .renewal, level: .warning,
                message: "蜂窝续签准备描述文件失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
            await recordShortcutRenewalFailure(error, source: .cellularShortcut, startedAt: startedAt, roundID: UUID())
            throw error
        }
    }

    func validatePreparedCellularRenewalForShortcut(token: String) async -> Bool {
        guard !hasActiveSigningWork, signingTask == nil,
              let signingCoordinator,
              operationCoordinator?.blockingLease(for: .renewing) == nil else { return false }
        return await signingCoordinator.hasPreparedCellularRenewal(token: token)
    }

    func applyCellularRenewalForShortcut(token: String) async throws -> BatchRefreshResult {
        SealPacketTunnelController.shared.enterShortcut()
        defer { SealPacketTunnelController.shared.leaveShortcut() }
        let startedAt = Date()
        let roundID = UUID(uuidString: token) ?? UUID()
        do {
            guard let signingCoordinator, let lease = operationCoordinator?.begin(.renewing) else {
                throw operationConflictFailure(requested: .renewing)
            }
            defer { releaseOperation(lease) }
            let report = try await signingCoordinator.applyCellularRenewal(token: token)
            await reloadPendingBatchResult()
            let saved = hasRecordedCellularResult(report, roundID: roundID)
                ? true : await publishCellularRenewal(report, roundID: roundID)
            if saved { try await signingCoordinator.acknowledgeLegacyCellularRenewal(token: token) }
            return report.counts
        } catch {
            try? await logStore?.append(category: .renewal, level: .warning,
                message: "蜂窝续签写入并核对描述文件失败：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
            await recordShortcutRenewalFailure(error, source: .cellularShortcut, startedAt: startedAt, roundID: roundID)
            throw error
        }
    }

    func beginStagedCellularRenewalForShortcut(isLocalAction: Bool = false) async throws -> String {
        guard !backgroundTriggerAdmissionPending, batchRefreshTask == nil,
              (!isRunningLocalCellularShortcut || isLocalAction), cellularInstallationHandoff?.finished != false,
              recoveringCellularInstallationID == nil,
              let signingCoordinator, let lease = operationCoordinator?.begin(.renewing) else {
            throw operationConflictFailure(requested: .renewing)
        }
        defer { releaseOperation(lease) }
        guard !isLocalAction || (renewalShortcutHandoff == nil && inspectedRenewalSelection() == nil) else {
            throw operationConflictFailure(requested: .renewing)
        }
        let selection = try claimRenewalShortcut()
        // The published shortcut may have been imported before the restoration preflight existed.
        if let interruptedToken = await signingCoordinator.stagedCellularRestorationToken(),
           await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 4) {
            try await signingCoordinator.confirmStagedCellularRestoration(token: interruptedToken)
        }
        let token = try await signingCoordinator.beginStagedCellularRenewal(appIDs: selection)
        cellularShortcutRetries = CellularShortcutRetries(token: token)
        return token
    }

    func stagedCellularPhaseForShortcut(token: String) async -> String? {
        try? await signingCoordinator?.stagedCellularPhase(token: token)
    }

    func markStagedCellularOfflineForShortcut(token: String) async -> Bool {
        guard let signingCoordinator, let lease = operationCoordinator?.begin(.renewing) else { return false }
        defer { releaseOperation(lease) }
        do {
            try await signingCoordinator.markStagedCellularOffline(token: token)
            return true
        } catch {
            return false
        }
    }

    func isTemporarilySwitchingCellularForDeviceWork() async -> Bool {
        if cellularInstallationHandoff?.accepted == true, cellularInstallationHandoff?.returned == false,
           installationVPN?.restorationPending == true {
            return true
        }
        if let receipt = readCellularInstallationReceipt(), receipt.askedToPauseCellular {
            if await DeviceTunnelLink.hasUsableCellular() {
                if receipt.recoveryFinished == true { confirmInstallationRestoration(id: receipt.id) }
            } else {
                return true
            }
        }
        return await stagedCellularRestorationTokenForShortcut() != nil
    }

    func stagedCellularRestorationTokenForShortcut() async -> String? {
        await signingCoordinator?.stagedCellularRestorationToken()
    }

    func confirmStagedCellularRestorationForShortcut(token: String) async -> Bool {
        guard let signingCoordinator, let lease = operationCoordinator?.begin(.renewing) else { return false }
        defer { releaseOperation(lease) }
        do {
            try await signingCoordinator.confirmStagedCellularRestoration(token: token)
            return true
        } catch {
            return false
        }
    }

    enum StagedCellularAdvance {
        case advanced, retryOnline, retryChannel, stopped
    }

    enum LocalCellularRenewalResult {
        case requiresSplitWorkflow
        case message(String)

        var userMessage: String {
            switch self {
            case .requiresSplitWorkflow:
                "当前回环需要切换蜂窝数据。请运行「Seal 自动续签」。"
            case .message(let message): message
            }
        }
    }

    func renewUsingReachableCellularRouteForShortcut() async -> LocalCellularRenewalResult {
        guard !isRunningLocalCellularShortcut, !hasActiveSigningWork else {
            return .message("Seal 正在续签，请等本轮完成后再试。")
        }
        guard let installChannel else { return .message("请先打开 Seal。") }
        isRunningLocalCellularShortcut = true
        refreshBackgroundWorkActivity()
        defer {
            isRunningLocalCellularShortcut = false
            refreshBackgroundWorkActivity()
        }
        guard (try? await installChannel.checkExistingConnection(prefersCellularLoopback: true)) != nil else {
            return .requiresSplitWorkflow
        }
        let token: String
        do {
            token = try await beginStagedCellularRenewalForShortcut(isLocalAction: true)
        } catch {
            return .message((error as? ImportFailure)?.userMessage ?? "未能开始蜂窝续签。")
        }
        await ShortcutRenewalActivity.start(roundID: token, network: "蜂窝")
        while !Task.isCancelled {
            switch await stagedCellularPhaseForShortcut(token: token) {
            case "done": return .message(await finishStagedCellularRenewalForShortcut(token: token).message)
            case "prepare", "write":
                let outcome = await advanceStagedCellularRenewalForShortcut(token: token)
                if outcome == .advanced { continue }
                if (outcome == .retryChannel || outcome == .retryOnline), cellularShortcutRetries.allowRetry(token: token) {
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                    continue
                }
            default: break
            }
            break
        }
        await ShortcutRenewalActivity.finish(token, detail: "续签进度已保存")
        let message = try? await signingCoordinator?.stagedCellularWaitingMessage(token: token)
        return .message(message ?? "本轮已暂停。连接恢复后重新运行，将开始新一轮续签。")
    }

    func advanceStagedCellularRenewalForShortcut(token: String) async -> StagedCellularAdvance {
        SealPacketTunnelController.shared.enterShortcut()
        defer { SealPacketTunnelController.shared.leaveShortcut() }
        do {
            try Task.checkCancellation()
            guard let signingCoordinator,
                  let coordinator = operationCoordinator,
                  let lease = await coordinator.beginWaiting(.renewing, timeout: 3) else {
                try Task.checkCancellation()
                throw operationConflictFailure(requested: .renewing)
            }
            defer { operationCoordinator?.end(lease) }
            try await signingCoordinator.advanceStagedCellularRenewal(token: token)
            cellularShortcutRetries.reset(token: token)
            return .advanced
        } catch is CancellationError {
            await ShortcutRenewalActivity.finish(token, detail: "已停止等待，重新运行将开始新一轮")
            return .stopped
        } catch {
            try? await logStore?.append(category: .renewal, level: .warning,
                message: "蜂窝续签分步操作中断：\(DeviceChannelTransientPolicy.diagnostic(error))")
            if SigningCoordinator.isCellularPreparationTransportFailure(error),
               (try? await signingCoordinator?.stagedCellularPhase(token: token)) == "prepare" {
                await ShortcutRenewalActivity.update(token, detail: "正在等待网络恢复")
                return .retryOnline
            }
            if let failure = error as? ImportFailure, MinimuxerInstallChannel.isWaitingForInstallResult(failure) {
                await ShortcutRenewalActivity.update(token, detail: "安装已提交，等待设备确认")
                return .stopped
            }
            if DeviceChannelTransientPolicy.isTransientChannelFailure(error)
                || (error as? ImportFailure)?.code == "SEAL-OP-001" {
                await ShortcutRenewalActivity.update(token, detail: "正在重连，已完成的应用会保留")
                return .retryChannel
            }
            await ShortcutRenewalActivity.update(token, detail: "续签未完成，已保留进度")
            return .stopped
        }
    }

    var shortcutVPNIdle: Bool {
        !hasActiveSigningWork && signingTask == nil && cellularInstallationHandoff?.finished != false
            && operationCoordinator?.hasActiveDeviceWork == false
    }

    func hasShortcutVPNWork() async throws -> Bool {
        guard let appStore else { throw operationConflictFailure(requested: .renewing) }
        let request = renewalShortcutHandoff ?? inspectedRenewalSelection()
        // Inventory reads on cold launch can outlast the old 800 ms window.
        // Never return "empty" for a busy device or an unreadable store: the
        // shortcut would otherwise still start the write without connecting.
        let emptyCheck = ContinuousClock.now + .milliseconds(800)
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try Task.checkCancellation()
            if shortcutVPNIdle, let records = try? await appStore.fetchAll(), shortcutVPNIdle {
                try Task.checkCancellation()
                guard (renewalShortcutHandoff ?? inspectedRenewalSelection())?.id == request?.id else {
                    throw operationConflictFailure(requested: .renewing)
                }
                if !RefreshPlanner.cellularCandidates(records, appIDs: request?.appIDs).isEmpty { return true }
                if !records.isEmpty || ContinuousClock.now >= emptyCheck { return false }
            }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        try? await logStore?.append(category: .renewal, level: .warning,
            message: "续签预检未能确认队列，已在切换网络前停止。")
        throw operationConflictFailure(requested: .renewing)
    }

    func finishStagedCellularRenewalForShortcut(token: String) async -> (message: String, verified: Bool) {
        SealPacketTunnelController.shared.enterShortcut()
        defer { SealPacketTunnelController.shared.leaveShortcut() }
        guard let signingCoordinator else { return ("请先打开 Seal。", false) }
        guard let lease = operationCoordinator?.begin(.renewing) else { return ("Seal 正在续签，请稍后继续。", false) }
        defer { releaseOperation(lease) }
        do {
            if let waiting = try await signingCoordinator.stagedCellularWaitingMessage(token: token) {
                await ShortcutRenewalActivity.finish(token, detail: waiting)
                try? await logStore?.append(category: .renewal, message: "蜂窝续签等待接续：\(waiting)")
                await logStore?.forceMirrorToDocuments()
                return (waiting, false)
            }
            let report = try await signingCoordinator.finishStagedCellularRenewal(token: token)
            let roundID = try await signingCoordinator.stagedCellularResultRoundID(token: token)
            await reloadPendingBatchResult()
            let result = report.counts
            let counts = result.shortcutSummary
            if hasRecordedCellularResult(report, roundID: roundID) {
                await ShortcutRenewalActivity.finish(token, result: result)
            } else if !(await publishCellularRenewal(report, roundID: roundID, activityID: token)) {
                await ShortcutRenewalActivity.finish(token, result: result)
                return ("\(counts)结果记录保存失败。", false)
            }
            try await signingCoordinator.acknowledgeStagedCellularRenewal(token: token)
            return (counts, result.allShortcutItemsVerified && report.completedAt != nil)
        } catch {
            let reason = (error as? ImportFailure)?.reason ?? "续签尚未完成，请重新运行快捷指令。"
            await ShortcutRenewalActivity.finish(token, detail: reason)
            try? await logStore?.append(category: .renewal, level: .warning,
                message: "蜂窝续签收尾未完成：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
            return (reason, false)
        }
    }

    private func hasRecordedCellularResult(_ report: SigningCoordinator.CellularRenewalResult, roundID: UUID) -> Bool {
        guard let payload = loadPendingBatchResultPayload(),
              PendingBatchResultPayload.roundID(in: payload) == roundID,
              payload[PendingBatchResultPayload.Key.failure] == nil,
              let items = payload[PendingBatchResultPayload.Key.items] as? [[String: Any]] else { return false }
        // A failed first write can leave an empty failure payload with the same
        // round ID. Only a complete per-app result can suppress publishing.
        let identifiers = items.compactMap { ($0[PendingBatchResultPayload.Key.id] as? String).flatMap(UUID.init(uuidString:)) }
        return !items.isEmpty && items.count == report.items.count
            && Set(identifiers) == Set(report.items.map { $0.app.id })
    }

    private func publishCellularRenewal(
        _ report: SigningCoordinator.CellularRenewalResult, roundID: UUID, activityID: String? = nil
    ) async -> Bool {
        let result = report.counts
        var session = BatchRefreshSession(id: roundID)
        session.status = .completed(result)
        session.total = result.total
        session.succeeded = result.succeeded
        session.failed = result.failed
        session.items = report.items.map { item in
            let state: BatchRefreshSession.Item.State = switch item.outcome {
            case .succeeded: .completed
            case .failed: .failed
            case .needsAction: .waiting
            case .awaitingConfirmation: item.app.isSeal ? .awaitingSealConfirmation : .awaitingInstallationConfirmation
            }
            return .init(id: item.app.id, name: item.app.displayName, isSeal: item.app.isSeal,
                         state: state, installAttemptID: item.app.pendingSignedSnapshot?.installAttemptID,
                         failure: item.failure)
        }
        let completedAt = report.completedAt ?? Date()
        guard await persistPendingBatchResult(forceSealAwaiting: false, session: session, completedAt: completedAt) else {
            return false
        }
        await notifyBackgroundRenewalIfNeeded(wasBackgroundTriggered: true, result: result, roundID: roundID, activityID: activityID)
        await writeShortcutRenewalSummary(source: .cellularShortcut, startedAt: report.startedAt,
            endedAt: completedAt, items: report.items.map(\.logItem))
        await load(force: true)
        if result.succeeded > 0 { await rescheduleNotificationsAfterRenewal() }
        NotificationCenter.default.post(name: .sealRenewalCompleted, object: nil)
        return true
    }

    func renewOnWiFiAndWaitForShortcut() async -> Bool {
        SealPacketTunnelController.shared.enterShortcut()
        defer { SealPacketTunnelController.shared.leaveShortcut() }
        guard waitingWiFiShortcut == nil else { return false }
        let selection: [UUID]?
        do { selection = try claimRenewalShortcut() } catch { return false }
        let roundID = UUID()
        let activityID = roundID.uuidString
        switch refreshAllFromBackgroundTrigger(activityID: activityID, appIDs: selection) {
        case .accepted: break
        case .busy, .notReady:
            try? await logStore?.append(category: .renewal, message: "Wi-Fi 快捷指令本次未获执行，保留已有续签结果。")
            return false
        }
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waitingWiFiShortcut = (roundID, nil, events.continuation, nil)
        defer {
            events.continuation.finish()
            waitingWiFiShortcut = nil
        }
        await ShortcutRenewalActivity.start(roundID: activityID, network: "Wi-Fi")
        for await _ in events.stream {
            guard waitingWiFiShortcut?.result == nil, hasActiveSigningWork else { break }
            if let session = batchRefreshSession, session.id == roundID {
                await ShortcutRenewalActivity.update(activityID, detail: "正在续签并核验应用",
                    completed: session.succeeded, total: session.total)
            }
        }
        guard let result = waitingWiFiShortcut?.result else {
            await ShortcutRenewalActivity.finish(activityID)
            return false
        }
        await ShortcutRenewalActivity.finish(activityID, result: result)
        guard let renewalCoordinator,
              let outstanding = try? await renewalCoordinator.outstandingQueueItems() else { return false }
        let hasUnverified = outstanding.contains {
            $0.shortcutRoundID == roundID && ($0.state == .unknown || $0.state == .running)
        }
        return result.allShortcutItemsVerified && !hasUnverified
    }

    private func recordShortcutRenewalFailure(
        _ error: Error, source: RenewalTriggerSource, startedAt: Date, roundID: UUID, presentsResult: Bool = true,
        networkRoute: OperationNetworkRoute? = nil
    ) async {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            try? await logStore?.append(
                category: .renewal, message: "快捷指令续签已取消，本轮不记为失败。",
                code: "SEAL-RENEW-CANCELLED"
            )
            return
        }
        let failure = (error as? ImportFailure) ?? FailureClassifier.classify(error, operation: .batchRenew, origin: .signing)
        if presentsResult { await persistPendingBackgroundBatchFailure(failure, roundID: roundID) }
        await writeShortcutRenewalSummary(source: source, startedAt: startedAt, networkRoute: networkRoute, items: [
            .init(appName: networkRoute.map { $0.label + "续签" } ?? "续签", outcome: .failed,
                  duration: Date().timeIntervalSince(startedAt), profileExpirationDate: nil,
                  failureCode: failure.code, failureReason: failure.reason, failureRecovery: failure.recovery)
        ])
        if presentsResult {
            _ = await backgroundRenewalNotifier?.post(.init(reason: .roundFailed(title: failure.title)), roundID: roundID)
            NotificationCenter.default.post(name: .sealRenewalCompleted, object: nil)
        }
    }

    private func writeShortcutRenewalSummary(
        source: RenewalTriggerSource, startedAt: Date, endedAt: Date = Date(),
        networkRoute: OperationNetworkRoute? = nil, items: [RenewalRoundItem]
    ) async {
        let summary = RenewalRoundSummary(roundNumber: RenewalCoordinator.nextRoundNumber(), triggerSource: source, operation: .batchRenewal,
            startedAt: startedAt, endedAt: endedAt, items: items, measuredDuration: max(0, endedAt.timeIntervalSince(startedAt)),
            networkRoute: networkRoute ?? (source == .cellularShortcut ? .cellular : nil))
        let hasFailure = summary.failedCount > 0 || summary.needsActionCount > 0
        try? await logStore?.append(category: .renewal, level: hasFailure ? .warning : .info,
            message: summary.humanReadableMessage(), code: "SEAL-RENEW-ROUND",
            operationResult: summary.awaitingCount > 0 ? .notFinal : (hasFailure ? .failure : .success),
            operationSummary: summary)
        await logStore?.forceMirrorToDocuments()
    }

    nonisolated static func importedCertificateName(for app: AppRecord) -> String? {
        let certificates = (try? ImportedSigningCertificate.loadAll()) ?? []
        if let package = ImportedSigningCertificate.matching(app, in: certificates) {
            return package.displayName(in: certificates)
        }
        guard app.usesImportedSigningCertificate, let bundle = app.mappedBundleIdentifier,
              let receipt = InstalledAppRecoveryReceipt.read(for: bundle),
              receipt.version == app.version, receipt.build == app.buildNumber,
              receipt.installedAt == app.lastInstalledAt, receipt.team == app.effectiveSigningTeamID,
              SigningCertificateSelectionPolicy.normalizedSerialNumber(receipt.serial)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(app.certificateSerialNumber ?? "")
        else { return nil }
        return receipt.certificateName
    }

    func previewAppGroups(for app: AppRecord, identity: ImportedSigningCertificate,
                          bundleID: String) async throws -> [CertificateAppGroups] {
        guard let signingCoordinator else { throw CocoaError(.fileNoSuchFile) }
        return try await signingCoordinator.previewAppGroups(for: app, identity: identity, bundleID: bundleID)
    }

    private func confirmGroups(_ review: CertificateAppGroups.Review, sessionID: UUID) async throws
        -> CertificateAppGroups.Choices {
        guard !Task.isCancelled, signingSession?.id == sessionID,
              selectedOperationApp?.id == signingSession?.app.id else { throw CancellationError() }
        let (responses, result) = AsyncStream.makeStream(of: CertificateAppGroups.Choices.self,
                                                         bufferingPolicy: .bufferingOldest(1))
        groupResponse = (sessionID, result)
        signingSession?.groupReview = review
        defer {
            result.finish()
            if groupResponse?.sessionID == sessionID { groupResponse = nil }
            if signingSession?.id == sessionID { signingSession?.groupReview = nil }
        }
        for await accepted in responses {
            guard !Task.isCancelled, signingSession?.id == sessionID else { break }
            signingSession?.appGroupChoices.merge(accepted) { current, _ in current }
            return accepted
        }
        throw CancellationError()
    }

    func acceptGroups(_ choices: CertificateAppGroups.Choices, sessionID: UUID) {
        guard let response = groupResponse, response.sessionID == sessionID,
              signingSession?.id == sessionID, signingSession?.groupReview?.accepts(choices) == true else { return }
        response.result.yield(choices)
        response.result.finish()
    }

    func startSigningWithImportedCertificate(
        _ app: AppRecord, identity: ImportedSigningCertificate, displayName: String, requestedBundleID: String?,
        appGroupChoices: CertificateAppGroups.Choices = [:]
    ) {
        guard let signingCoordinator, signingTask == nil else {
            alertFailure = operationConflictFailure(requested: .installing)
            return
        }
        let session = SigningSession(
            app: app, importedCertificateID: identity.id, importedCertificateName: displayName,
            appGroupChoices: appGroupChoices, requestedBundleIdentifier: requestedBundleID,
            selectedCertificateSerialNumber: identity.serial, status: .running(.preparingBundle)
        )
        signingSession = session
        signingTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled || signingSession?.id == session.id { signingTask = nil } }
            guard let lease = await acquireOperation(.installing, appID: app.id) else {
                if !Task.isCancelled, signingSession?.id == session.id {
                    let failure = operationConflictFailure(requested: .installing)
                    signingSession?.status = .failed(failure)
                    await recordCertificateSigning(session, app: app, outcome: .failed, failure: failure)
                }
                return
            }
            let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
                releaseOperation(lease)
            }
            do {
                let completed = try await signingCoordinator.signWithImportedCertificate(
                    source: app, identity: identity, requestedBundleID: requestedBundleID,
                    appGroupChoices: appGroupChoices,
                    reviewAppGroups: { [weak self] review in
                        guard let self else { throw CancellationError() }
                        return try await self.confirmGroups(review, sessionID: session.id)
                    },
                    onInstallProgress: { [weak self] progress in
                        await self?.updateImportedInstallProgress(progress, sessionID: session.id)
                    }
                ) { [weak self] update in
                    await self?.updateImportedSigningStage(update, sessionID: session.id)
                }
                if completed.signedArtifactStatus != .awaitingVerification {
                    await cleanTemporaryFilesIfNeeded(appID: app.id)
                }
                await load(force: true)
                if !Task.isCancelled, signingSession?.id == session.id {
                    if completed.signedArtifactStatus == .awaitingVerification {
                        signingSession?.otaSubmittedArtifact = completed
                        signingSession?.otaSubmittedAt = completed.pendingSignedSnapshot?.otaSubmittedAt ?? Date()
                        signingSession?.usesPublicOTA = completed.pendingSignedSnapshot?.usesPublicOTA == true
                        if await finishConfirmedCertificateInstallIfNeeded() { return }
                        if (signingSession?.installProgress ?? 0) >= 1 {
                            updateSigningStage(.verifying)
                        } else if signingSession?.installProgress == nil {
                            updateSigningStage(.pushing, detail: SigningStageUpdate.confirmSystemInstallation)
                        }
                        recheckLocalOTAInstallations()
                    } else {
                        signingSession?.status = .succeeded(completed)
                        await recordCertificateSigning(session, app: completed, outcome: .succeeded)
                    }
                }
            } catch {
                guard !Task.isCancelled, signingSession?.id == session.id else { return }
                let failure: ImportFailure
                if let knownFailure = error as? ImportFailure {
                    failure = knownFailure
                } else if DeviceChannelTransientPolicy.isTransientChannelFailure(error) {
                    failure = ImportFailure(
                        title: "无法连接设备",
                        reason: "安装时未能连接设备服务。",
                        recovery: "请检查回环连接后重试安装。",
                        code: "SEAL-INSTALL-CHANNEL"
                    )
                } else {
                    failure = ImportedSigningCertificate.failure(error.localizedDescription)
                }
                await load(force: true)
                guard !Task.isCancelled, signingSession?.id == session.id else { return }
                signingSession?.hasCurrentSignedArtifact = apps.contains { record in
                    let signedAt = record.pendingSignedSnapshot?.identity?.signedAt ?? record.lastSignedAt
                    return record.id == app.id && record.hasSignedArtifact
                        && (signedAt.map { $0 >= session.startedAt } ?? false)
                }
                signingSession?.status = .failed(failure)
                await recordCertificateSigning(session, app: app, outcome: .failed, failure: failure)
                try? await logStore?.append(category: .signing, level: .error,
                                           message: "付费证书签名：\(app.displayName)：\(failure.reason)", code: failure.code)
            }
        }
    }

    private func updateImportedInstallProgress(_ progress: Double, sessionID: UUID) {
        guard !Task.isCancelled, signingSession?.id == sessionID else { return }
        guard case .running = signingSession?.status else { return }
        // The device channel has its own stage callbacks. For local OTA first
        // bytes switch from the system prompt to the shared transfer animation.
        if signingSession?.otaSubmittedAt != nil
            || signingSession?.stageDetail == SigningStageUpdate.confirmSystemInstallation {
            if progress >= 1 {
                signingSession?.installProgress = 1
                updateSigningStage(.verifying)
                return
            }
            guard (signingSession?.installProgress ?? 0) < 1 else { return }
            if case .running(.pushing) = signingSession?.status, signingSession?.stageDetail == nil {
                // Keep the current transfer time and percentage.
            } else {
                updateSigningStage(.pushing)
            }
        }
        updateInstallProgress(progress)
    }

    private func updateImportedSigningStage(_ update: SigningStageUpdate, sessionID: UUID) {
        guard !Task.isCancelled, signingSession?.id == sessionID else { return }
        updateSigningStage(update.stage, subject: update.subject, detail: update.detail)
    }

    func installSignedArtifact(
        _ app: AppRecord,
        retrying session: SigningSession? = nil,
        usePublicOTA: Bool = false
    ) async -> Bool {
        guard cachedPackageInstallTask == nil else {
            alertFailure = operationConflictFailure(requested: .installing)
            return false
        }
        let task = Task { [weak self] in
            guard let self else { return false }
            return await self.performCachedPackageInstallation(
                app, retrying: session,
                usePublicOTA: usePublicOTA
            )
        }
        cachedPackageInstallTask = task
        defer { cachedPackageInstallTask = nil }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // 每次提交（包括重试）都有新的会话 ID。切后台、关闭抽屉、切换任务后不再触发转场。
    private func schedulePublicOTAReturnHome(for artifact: AppRecord, sessionID: UUID) {
        publicOTAReturnHomeTask?.cancel()
        let target = artifact.signedArtifactBundleIdentifier
        guard SelfInstallAutoBackground.shouldReturnHomeForPublicOTA(
            target: target, running: Bundle.main.bundleIdentifier,
            submitted: artifact.signedArtifactStatus == .awaitingVerification,
            standaloneCopy: artifact.isStandaloneSealCopy, sessionIsCurrent: signingSession?.id == sessionID
        ) else { return }
        publicOTAReturnHomeTask = Task { @MainActor [weak self, logStore] in
            await SelfInstallAutoBackground.returnHomeAfterOTA(logStore: logStore, publicSubmission: true) {
                guard let current = self?.signingSession, current.id == sessionID,
                      current.usesPublicOTA, self?.isSigningCancellationDismissing == false else { return false }
                switch current.status {
                case .running, .awaitingInstallation: return true
                case .succeeded, .failed: return false
                }
            }
        }
    }

    private func performCachedPackageInstallation(
        _ app: AppRecord,
        retrying sessionToResume: SigningSession?,
        usePublicOTA: Bool
    ) async -> Bool {
        guard let signingCoordinator else { return false }
        if let sessionToResume, !canRetryInstallation(in: sessionToResume) { return false }
        // 签名或批量续签占用设备通道时，由下方的 OperationCoordinator
        // 等待并串行化；它们是正常连续操作，不应让用户手动重试。
        // 这里只拦住另一条“已签名包安装”本身，避免同一份 IPA 被重复下发。
        guard installingCachedPackageAppID == nil else {
            alertFailure = operationConflictFailure(requested: .installing)
            return false
        }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 安装已签名包: \(app.displayName) (\(app.id.uuidString.prefix(8)))")
        guard let operationLease = await acquireOperation(
            .installing,
            appID: app.id,
            accountID: app.accountID
        ) else {
            alertFailure = operationConflictFailure(requested: .installing)
            return false
        }
        defer { releaseOperation(operationLease) }
        installingCachedPackageAppID = app.id
        defer { installingCachedPackageAppID = nil }
        guard !Task.isCancelled else { return false }
        let validationApp = SignedArtifactSnapshot.installationValidationRecord(from: app)
        let identity: (id: String, name: String)?
        if validationApp.usesImportedSigningCertificate {
            identity = await Task.detached(priority: .userInitiated) {
                let certificates = (try? ImportedSigningCertificate.loadAll()) ?? []
                return ImportedSigningCertificate.matching(validationApp, in: certificates).map {
                    (id: $0.id, name: $0.displayName(in: certificates))
                }
            }.value
            guard !Task.isCancelled else { return false }
        } else {
            identity = nil
        }
        let signingAccount = accounts.first { $0.id == validationApp.accountID }
        let useCellularHandoff = if validationApp.usesImportedSigningCertificate {
            false
        } else {
            (try? await RequiresCellularRenewalIntent.resolveNetwork()) == true
        }
        let pauseCellular: (@Sendable () async throws -> Bool)?
        if useCellularHandoff {
            pauseCellular = { [weak self] in
                try await self?.pauseCellularForInstallation(appID: app.id) ?? false
            }
        } else {
            pauseCellular = nil
        }
        if let sessionToResume, !canRetryInstallation(in: sessionToResume) { return false }
        installationVPN = nil
        defer {
            installationVPN?.finish(app: app.id, installed: false, cancelled: Task.isCancelled)
            if useCellularHandoff { finishCellularInstallationHandoff() }
        }
        var session = SigningSession(
            app: app,
            account: signingAccount,
            importedCertificateID: identity?.id,
            importedCertificateName: identity?.name,
            requestedBundleIdentifier: validationApp.mappedBundleIdentifier,
            selectedCertificateSerialNumber: validationApp.certificateSerialNumber,
            isInstallationOnly: true,
            status: .running(.preparingBundle)
        )
        session.usesPublicOTA = usePublicOTA
        let sessionID = session.id
        isSigningCancellationDismissing = false
        signingSession = session
        let operationStartedAtUptime = session.startedAtUptime
        let operationStartedAt = session.startedAt
        let originalNetworkRoute = app.pendingSignedSnapshot?.networkRoute
        let wasSigning = originalNetworkRoute != nil || app.lastInstallFailureCode == "SEAL-CELL-SIGN-001"
        let installOperation: RenewalRoundOperation = if validationApp.usesImportedSigningCertificate {
            .certificateSigning
        } else if app.replacesInstalledAppID != nil {
            .singleUpdate
        } else {
            wasSigning || useCellularHandoff ? .singleSigning : .singleInstallation
        }
        let installNetworkRoute: OperationNetworkRoute? = if useCellularHandoff {
            .cellular
        } else if await DeviceTunnelLink.hasUsableWiFi() {
            .wifi
        } else {
            nil
        }
        do {
            let installed = try await signingCoordinator.installSignedArtifact(
                appID: app.id,
                pauseCellularForInstallation: pauseCellular,
                connectWiFiVPN: { [weak self] in
                    await self?.connectWiFiVPNForInstallation(appID: app.id) ?? false
                },
                expectedArtifactSHA256: app.signedIPASHA256,
                usePublicOTA: usePublicOTA,
                onInstallProgress: { [weak self] progress in
                    await self?.updateImportedInstallProgress(progress, sessionID: sessionID)
                },
                progress: { [weak self] update in
                    await self?.updateImportedSigningStage(
                        update, sessionID: sessionID
                    )
                }
            )
            try Task.checkCancellation()
            guard signingSession?.id == session.id else { return false }
            if !validationApp.usesImportedSigningCertificate {
                await confirmInstallationVPN(appID: app.id, installed: installed)
                try Task.checkCancellation()
                guard signingSession?.id == session.id else { return false }
            }
            let awaitingConfirmation = (installed.isSeal || installed.signedArtifactUsesImportedCertificate)
                && installed.signedArtifactStatus == .awaitingVerification
            if !awaitingConfirmation || !installed.signedArtifactUsesImportedCertificate {
                await appendSingleOperationRound(
                    operation: installOperation,
                    app: installed,
                    startedAt: operationStartedAt,
                    startedAtUptime: operationStartedAtUptime,
                    outcome: awaitingConfirmation ? .awaitingConfirmation : .succeeded,
                    networkRoute: installNetworkRoute
                )
            }
            if usePublicOTA && awaitingConfirmation && installed.signedArtifactUsesImportedCertificate {
                schedulePublicOTAReturnHome(for: installed, sessionID: sessionID)
            }
            if !awaitingConfirmation { await cleanTemporaryFilesIfNeeded(appID: app.id) }
            await load(force: true)
            guard !Task.isCancelled, signingSession?.id == session.id else { return false }
            if awaitingConfirmation && installed.signedArtifactUsesImportedCertificate {
                guard var submitted = signingSession else { return false }
                submitted.otaSubmittedArtifact = installed
                submitted.otaSubmittedAt = installed.pendingSignedSnapshot?.otaSubmittedAt ?? Date()
                submitted.usesPublicOTA = installed.pendingSignedSnapshot?.usesPublicOTA ?? usePublicOTA
                signingSession = submitted
                if await finishConfirmedCertificateInstallIfNeeded() { return true }
                if usePublicOTA {
                    updateSigningStage(.verifying, detail: SigningStageUpdate.waitingForInstallConfirmation)
                } else if (signingSession?.installProgress ?? 0) >= 1 {
                    updateSigningStage(.verifying)
                }
                recheckLocalOTAInstallations()
            } else {
                signingSession?.status = awaitingConfirmation ? .awaitingInstallation(installed) : .succeeded(installed)
            }
            return true
        } catch is CancellationError {
            if signingSession?.id == session.id { signingSession = nil }
            await load(force: true)
            return false
        } catch let failure as ImportFailure {
            guard !Task.isCancelled, signingSession?.id == session.id else { return false }
            let awaiting = MinimuxerInstallChannel.isWaitingForInstallResult(failure)
            signingSession?.status = .failed(failure)
            await appendSingleOperationRound(
                operation: installOperation,
                app: app,
                startedAt: operationStartedAt,
                startedAtUptime: operationStartedAtUptime,
                outcome: awaiting ? .awaitingConfirmation : .failed,
                failure: awaiting ? nil : failure,
                networkRoute: installNetworkRoute
            )
        } catch {
            guard !Task.isCancelled, signingSession?.id == session.id else { return false }
            try? await logStore?.append(category: .signing, level: .error,
                message: "SEAL-SIGN-500 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-SIGN-500")
            let failure = Self.unexpectedSigningFailure(error)
            await appendSingleOperationRound(
                operation: installOperation,
                app: app,
                startedAt: operationStartedAt,
                startedAtUptime: operationStartedAtUptime,
                outcome: .failed,
                failure: failure,
                networkRoute: installNetworkRoute
            )
            signingSession?.status = .failed(failure)
        }
        await load(force: true)
        return false
    }


    /// 墓碑要覆盖这个 App 的**全部**生效 Bundle ID 形态（主 App ＋ 扩展）：
    /// 扫回的候选是按设备端 profile 的 Bundle ID **逐个**判定的 —— 只记主 App，
    /// 扩展的 profile 仍会被捞成候选（`isExtensionBundleID` 只有在父 App 也在候选里时才命中）。
    private static func tombstoneBundleIdentifiers(for app: AppRecord) -> [String] {
        var identifiers: [String] = []
        if let main = ProfileReclaimPolicy.effectiveBundleID(
            mapped: app.mappedBundleIdentifier,
            preferred: app.preferredBundleIdentifier
        ) {
            identifiers.append(main)
        }
        for extensionRecord in app.extensions {
            if let extensionID = ProfileReclaimPolicy.effectiveBundleID(
                mapped: extensionRecord.mappedBundleIdentifier,
                preferred: nil
            ) {
                identifiers.append(extensionID)
            }
        }
        return identifiers
    }

    func delete(_ app: AppRecord, refreshAfterDeletion: Bool = true) async -> Bool {
        guard let appStore, let fileStore else { return false }
        guard let operationLease = await acquireOperation(.maintainingStorage, appID: app.id) else {
            // 后台的去重清理与前台删除共用此方法；仅前台用户动作需要弹出冲突提示。
            if refreshAfterDeletion {
                alertFailure = operationConflictFailure(requested: .maintainingStorage)
            }
            return false
        }
        defer { releaseOperation(operationLease) }
        return await removeStoredApp(app, appStore: appStore, fileStore: fileStore,
                                     refreshAfterDeletion: refreshAfterDeletion, reportsFailures: true)
    }

    func deletePendingApps(ids: Set<UUID>) async -> Set<UUID> {
        guard !ids.isEmpty, let appStore, let fileStore else { return [] }
        guard let lease = await acquireOperation(.maintainingStorage) else { return [] }
        defer { releaseOperation(lease) }

        var removed = Set<UUID>()
        do {
            // The selection is advisory. Read again after securing the storage lease
            // so an app installed while the confirmation was open is never removed.
            let current = try await appStore.fetchAll()
            for app in current where ids.contains(app.id) && app.canBatchDeletePendingIPA {
                if await removeStoredApp(app, appStore: appStore, fileStore: fileStore,
                                         refreshAfterDeletion: false, reportsFailures: false) {
                    removed.insert(app.id)
                }
            }
        } catch {
            try? await logStore?.append(category: .system, level: .error,
                                       message: "批量删除前无法重新读取待安装列表")
        }
        await load(force: true)
        let remaining = ids.count - removed.count
        if remaining > 0 {
            alertFailure = ImportFailure(
                title: remaining == ids.count ? "未能删除所选应用" : "部分应用未删除",
                reason: "已删除 \(removed.count) 项，\(remaining) 项未删除。",
                recovery: "检查仍在待安装列表的项目后重试",
                code: "SEAL-APP-005"
            )
        }
        return removed
    }

    private func removeStoredApp(
        _ app: AppRecord,
        appStore: any AppStore,
        fileStore: AppFileStore,
        refreshAfterDeletion: Bool,
        reportsFailures: Bool
    ) async -> Bool {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 删除应用: \(app.displayName) (\(app.id.uuidString.prefix(8)))")
        do {
            try await appStore.delete(id: app.id)
            do {
                try await fileStore.removeApp(appID: app.id)
            } catch {
                do {
                    try await appStore.save(app)
                } catch {
                    if reportsFailures {
                        alertFailure = ImportFailure(
                            title: "应用删除失败",
                            reason: "本地文件删除失败，并且应用数据库记录未能恢复。",
                            recovery: "重新打开 Seal 让启动恢复检查本地文件",
                            code: "SEAL-APP-ROLLBACK-001"
                        )
                        await load(force: true)
                    }
                    try? await logStore?.append(category: .system, level: .error,
                                               message: "删除应用后恢复记录失败", code: "SEAL-APP-ROLLBACK-001")
                    return false
                }
                throw error
            }

            // 记墓碑：删除记录**不会**卸载设备上的应用（确认文案就是这么写的），
            // 而设备端扫回会把「设备上装着、记录里没有」的 Seal 签名应用补回列表 ——
            // 少了这一笔，用户删一次、下次启动又回来一次，永远删不掉。
            // 只在**已安装列表**里的记录上记：待签名记录没有设备端 profile，扫回本来就看不见它。
            if app.belongsInInstalledList {
                let bundleIdentifiers = Self.tombstoneBundleIdentifiers(for: app)
                DismissedInstalledRecordTombstones.insert(bundleIdentifiers)
                try? await installRecoveryJournal?.removeEntriesAfterExplicitDeletion(of: app)
            }

            var historyFailure: ImportFailure?
            if let signingHistoryStore {
                do {
                    try await signingHistoryStore.markDeleted(appID: app.id)
                } catch {
                    historyFailure = ImportFailure(
                        title: "应用已删除",
                        reason: "「\(app.displayName)」和本地文件已删除，但签名历史状态未能同步。",
                        recovery: "稍后在设置日志中核对；如仍失败请重新打开 Seal",
                        code: "SEAL-HISTORY-003"
                    )
                }
            }
            if refreshAfterDeletion {
                await load(force: true)
            }
            if let historyFailure {
                if reportsFailures { alertFailure = historyFailure }
                else {
                    try? await logStore?.append(category: .system, level: .warning,
                                               message: historyFailure.reason, code: historyFailure.code)
                }
            }
            return true
        } catch {
            if !reportsFailures {
                try? await logStore?.append(category: .system, level: .error,
                                           message: "无法移除应用：\(app.displayName)", code: "SEAL-APP-003")
                return false
            }
            alertFailure = ImportFailure(
                title: "无法移除应用",
                reason: "「\(app.displayName)」的本地文件没能删掉。请先完全退出再重新打开 Seal，然后再删一次；如果还是删不掉，\(ImportFailure.sendLogToAuthor)。",
                recovery: "知道了",
                code: "SEAL-APP-003"
            )
            return false
        }
    }

    func refreshAll(activityID: String? = nil) {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 全部续签") }
        let presentsSheet = backgroundBatchPresentationRequested == false
        backgroundBatchPresentationRequested = false
        startBatchRefresh(presentsSheet: presentsSheet, activityID: activityID)
    }

    func requestRenewAllFromUI() {
        requestRenewalFromUI()
    }

    private func resolveManualRenewalNetwork() async -> Bool? {
        do {
            return try await RequiresCellularRenewalIntent.resolveNetwork()
        } catch {
            isLaunchingRenewalShortcut = false
            alertFailure = error as? ImportFailure ?? ImportFailure(
                title: "无法确定续签网络", reason: "未能读取 Wi-Fi 或蜂窝网络状态。",
                recovery: "确认网络已连接，再试一次。", code: "SEAL-RENEW-NETWORK-TIMEOUT"
            )
            return nil
        }
    }

    /// A selected retry must stay selected even if Wi-Fi returns while opening Shortcuts.
    private func requestRenewalFromUI(appIDs: [UUID]? = nil) {
        guard !isLaunchingRenewalShortcut, appIDs?.isEmpty != true else { return }
        if batchRefreshTask != nil || isBatchCancellationDismissing {
            startBatchRefresh(appIDs: appIDs)
            return
        }
        guard !backgroundTriggerAdmissionPending, !isRunningLocalCellularShortcut else {
            alertFailure = Self.operationInProgressFailure(blockedBy: activeOperationDescription)
            return
        }
        isLaunchingRenewalShortcut = true
        Task { [weak self] in
            guard let self, let cellularOnly = await self.resolveManualRenewalNetwork() else { return }
            if self.hasActiveSigningWork || self.isBatchCancellationDismissing {
                self.isLaunchingRenewalShortcut = false
                if self.backgroundTriggerAdmissionPending || self.isRunningLocalCellularShortcut {
                    self.alertFailure = Self.operationInProgressFailure(blockedBy: self.activeOperationDescription)
                } else {
                    self.startBatchRefresh(appIDs: appIDs)
                }
            } else if cellularOnly {
                await self.launchRenewalShortcut(appIDs: appIDs)
            } else {
                self.isLaunchingRenewalShortcut = false
                self.startBatchRefresh(appIDs: appIDs)
            }
        }
    }

    // A status poll or an x-callback-url success only means the action ended.
    // The install channel must have verified the app before we allow Disconnect.
    private func confirmInstallationVPN(appID: UUID, installed: AppRecord, isRenewal: Bool = false) async {
        guard !Task.isCancelled, installed.id == appID, installed.state == .installed,
              installed.signedArtifactStatus == .installed, installed.pendingSignedSnapshot == nil,
              !installed.signedArtifactUsesImportedCertificate else { return }
        // Match Renew All: a renewal started and completed in Seal never opens
        // Shortcuts just to clean up an existing Wi-Fi tunnel, even on a full re-sign.
        switch InstallationVPNRun.completion(hasRequest: installationVPN?.appID == appID, isRenewal: isRenewal) {
        case .answerExisting:
            installationVPN?.finish(app: appID, installed: true, cancelled: Task.isCancelled)
            return
        case .stayInSeal: return
        case .checkWiFiCleanup: break
        }
        // Wi-Fi may have succeeded through an already running external tunnel.
        // Only Shortcuts knows the user's switch. Do not reconnect or run a renewal.
        guard installationVPN == nil, !SealVPNRoutePolicy.usesBuiltInTunnel,
              UIApplication.shared.applicationState == .active,
              let connection = await installChannel?.verifiedConnectionSnapshot(),
              connection.usesTunnel, !connection.usedCellularRoute,
              await DeviceTunnelLink.hasUsableWiFi(), !Task.isCancelled,
              installationVPN == nil, !isLaunchingRenewalShortcut else { return }
        let id = UUID()
        guard let url = AutomaticRenewalShortcut.runURL(id: id, includesRequestID: true) else { return }
        var run = InstallationVPNRun(id: id, appID: appID, path: .cleanup)
        run.finish(app: appID, installed: true, cancelled: Task.isCancelled)
        installationVPN = run
        if !(await UIApplication.shared.open(url)), installationVPN?.id == id {
            installationVPN = nil
            showsRenewalShortcutSetup = true
        }
    }

    func consumeInstallationVPN(id: UUID, mode: String, ticket: String) async -> Bool {
        // Cellular data is restored before signing can finish its bookkeeping.
        // Give the result time to arrive without holding the device offline.
        let releasedEarly = installationVPN?.id == id && installationVPN?.releasedCellularEarly == true
        let deadline = ContinuousClock.now + .seconds(releasedEarly ? 20 : 10)
        if installationVPN?.id == id, installationVPN?.restorationPending == true,
           await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6),
           !Task.isCancelled, installationVPN?.id == id {
            confirmInstallationRestoration(id: id)
        }
        while installationVPN?.id == id, installationVPN?.verified == nil,
              !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard !Task.isCancelled, installationVPN?.id == id, installationVPN?.decided == false,
              installationVPN?.returned == false else { return false }
        var mode = mode
        if let initial = installationVPN?.beforePause?.link, mode == "disconnect",
           let active = await DeviceTunnelLink.cellularTunnelEvidence().link, initial != active {
            mode = "keep"
        }
        guard !Task.isCancelled, installationVPN?.id == id, installationVPN?.decided == false,
              installationVPN?.returned == false else { return false }
        let close = installationVPN?.consume(request: id, mode: mode, ticket: ticket) == true
        try? await logStore?.append(category: .installation,
            message: close ? "安装已核验，请求断开指定 VPN。" : "本轮安装保留 VPN 连接。")
        return close && !Task.isCancelled && installationVPN?.id == id && installationVPN?.returned == false
    }

    private func connectWiFiVPNForInstallation(appID: UUID) async -> Bool {
        guard !Task.isCancelled, UIApplication.shared.applicationState == .active,
              !isLaunchingRenewalShortcut, wifiVPNRequest == nil, installationVPN?.path != .wifi,
              cellularInstallationHandoff?.finished != false,
              await DeviceTunnelLink.hasUsableWiFi(), !Task.isCancelled else { return false }
        let id = UUID()
        guard let url = AutomaticRenewalShortcut.runURL(id: id, includesRequestID: true) else { return false }
        let (events, result) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        installationVPN = InstallationVPNRun(id: id, appID: appID, path: .wifi)
        wifiVPNRequest = (id, result)
        defer {
            result.finish()
            if wifiVPNRequest?.id == id { wifiVPNRequest = nil }
        }
        updateSigningStage(.waitingForChannel, detail: SigningStageUpdate.connectingWiFiLoopback)
        try? await logStore?.append(category: .installation, message: "Wi-Fi 直连未就绪，请求快捷指令连接回环。")
        guard !Task.isCancelled, await UIApplication.shared.open(url) else { return false }
        let ready = (try? await HardTimeout.run(seconds: 25) {
            var iterator = events.makeAsyncIterator()
            return await iterator.next() ?? false
        }) ?? false
        guard ready, !Task.isCancelled, await DeviceTunnelLink.hasUsableWiFi() else {
            try? await logStore?.append(category: .installation, level: .warning,
                message: "Wi-Fi 回环连接未完成，已停止等待。")
            return false
        }
        updateSigningStage(.waitingForChannel, detail: SigningStageUpdate.verifyingWiFiDevice)
        return true
    }

    private func pauseCellularForInstallation(appID: UUID) async throws -> Bool {
        if try await requestCellularInstallationPause(appID: appID) { return true }
        guard !Task.isCancelled,
              let handoff = cellularInstallationHandoff, handoff.appID == appID,
              !handoff.finished, !handoff.returned, let receipt = readCellularInstallationReceipt(), receipt.id == handoff.id,
              !receipt.askedToPauseCellular else { return false }
        // A retry is safe only before the previous shortcut was told to change network settings.
        finishCellularInstallationHandoff()
        return try await requestCellularInstallationPause(appID: appID, canRecoverVPN: false)
    }

    private func requestCellularInstallationPause(appID: UUID, canRecoverVPN: Bool = true) async throws -> Bool {
        guard !Task.isCancelled, cellularInstallationHandoff?.finished != false,
              !isLaunchingRenewalShortcut, !hasActiveSigningWork,
              (try? await RequiresCellularRenewalIntent.resolveNetwork()) == true else { return false }
        guard !Task.isCancelled, cellularInstallationHandoff?.finished != false,
              !isLaunchingRenewalShortcut, !hasActiveSigningWork else { return false }
        let id = UUID()
        guard let url = AutomaticRenewalShortcut.runURL(id: id, includesRequestID: true) else { return false }
        let startedAt = Date()
        let installationBundleID: String?
        do {
            let records = try await appStore?.fetchAll()
            let candidate = records?.first { $0.id == appID && $0.pendingSignedSnapshot != nil }
            let hash = candidate?.signedIPASHA256
            if let candidate, !candidate.isSeal, !candidate.signedArtifactUsesImportedCertificate, hash != nil {
                installationBundleID = candidate.signedArtifactBundleIdentifier
            } else {
                installationBundleID = nil
            }
            try Task.checkCancellation()
            guard cellularInstallationHandoff?.finished != false, !hasActiveSigningWork,
                  !isLaunchingRenewalShortcut, recoveringCellularInstallationID == nil else { return false }
            try saveCellularInstallationReceipt(.init(id: id, appID: appID, startedAt: startedAt, artifactSHA256: hash))
        } catch {
            try? await logStore?.append(category: .installation, level: .error,
                message: "蜂窝签名接力记录无法保存。", code: "SEAL-CELL-SIGN-002")
            return false
        }
        let (events, readiness) = AsyncStream.makeStream(of: CellularHandoffEvent.self, bufferingPolicy: .bufferingOldest(1))
        defer { readiness.finish() }
        installationVPN = InstallationVPNRun(id: id, appID: appID, path: .cellular)
        cellularInstallationHandoff = CellularInstallationHandoff(
            id: id,
            appID: appID,
            startedAt: startedAt,
            readiness: readiness,
            installationBundleID: installationBundleID
        )
        updateSigningStage(.waitingForChannel, detail: SigningStageUpdate.switchingCellularForInstallation)
        guard await UIApplication.shared.open(url) else {
            clearCellularInstallationReceipt(id: id)
            cellularInstallationHandoff = nil
            return false
        }
        let event = (try? await HardTimeout.run(seconds: 35) {
            var iterator = events.makeAsyncIterator()
            return await iterator.next() ?? .unavailable
        }) ?? .unavailable
        try Task.checkCancellation()
        switch event {
        case .routeUnavailable:
            throw SigningCoordinator.cellularSwitchFailure("回环 VPN 未就绪",
                reason: "未检测到可用的回环连接，已保留蜂窝数据。",
                recovery: "检查回环配置，连接 VPN 后重试安装。")
        case .vpnStepError:
            // A Connect action may report an error while the tunnel is still starting.
            // Only reuse a now reachable service. Never repeat a data-off command.
            if canRecoverVPN, installationVPN?.id == id, !SealVPNRoutePolicy.usesBuiltInTunnel,
               await InstallationVPN.waitForReachableServiceAfterError(),
               !Task.isCancelled, installationVPN?.id == id, cellularInstallationHandoff == nil {
                try? await logStore?.append(category: .installation,
                    message: "快捷指令报错后回环已可达，复用现有连接重试一次安装接力。")
                guard installationVPN?.id == id, cellularInstallationHandoff == nil else { return false }
                if try await requestCellularInstallationPause(appID: appID, canRecoverVPN: false) { return true }
                try Task.checkCancellation()
                throw SigningCoordinator.cellularSwitchFailure()
            }
            throw SigningCoordinator.cellularSwitchFailure("快捷指令未完成 VPN 连接步骤",
                reason: "快捷指令在检查回环前返回错误。",
                recovery: "检查「Seal 自动续签」中的连接 VPN 动作，重试安装。")
        case .shortcutStopped:
            throw SigningCoordinator.cellularSwitchFailure("安装接力已中断",
                reason: "快捷指令未完成安装接力。",
                recovery: "保持蜂窝数据开启，重试安装。")
        case .unavailable:
            return false
        case .accepted:
            guard cellularInstallationHandoff?.id == id else { return false }
        }
        let paused = await RequiresCellularRenewalIntent.waitForCellularPath(available: false, timeout: 6)
        try? await logStore?.append(
            category: .installation, level: paused ? .info : .warning,
            message: paused ? "蜂窝数据已暂停，继续写入设备。" : "快捷指令已接力，但蜂窝网络未切换。"
        )
        try Task.checkCancellation()
        guard cellularInstallationHandoff?.id == id, cellularInstallationHandoff?.finished == false,
              cellularInstallationHandoff?.returned == false, installationVPN?.id == id,
              installationVPN?.returned == false, var receipt = readCellularInstallationReceipt(),
              receipt.id == id, receipt.askedToPauseCellular, receipt.recoveryFinished != true else {
            throw SigningCoordinator.cellularSwitchFailure()
        }
        guard paused else {
            throw SigningCoordinator.cellularSwitchFailure("蜂窝数据未暂停",
                reason: "已连接回环，未确认蜂窝数据暂停。",
                recovery: "允许快捷指令访问「设置」后重试安装。")
        }
        receipt.pauseConfirmed = true
        do { try saveCellularInstallationReceipt(receipt) }
        catch { throw SigningCoordinator.cellularSwitchFailure() }
        return true
    }

    func cellularInstallationShortcutStep(
        token: String, step: String, supportsInstallationResult: Bool = false
    ) async -> String {
        // Wi-Fi never pauses cellular data. A legacy shortcut must not treat
        // the new cleanup-only request as a request to renew every app.
        if let run = installationVPN, run.id == UUID(uuidString: token) {
            if run.expired || run.returned || run.decided { return "finish" }
            if step == "plan" {
                // Result verification is optional for older workflows. Its absence
                // does not mean the shortcut is missing or the connection failed.
                installationVPN?.receivedPlan = true
                installationVPN?.supportsResultCheck = supportsInstallationResult
                showsRenewalShortcutSetup = false
                let check = supportsInstallationResult ? "开启" : "关闭"
                Task { [logStore] in
                    try? await logStore?.append(category: .installation,
                        message: "快捷指令已接收安装请求，结果核对：\(check)")
                }
            }
            if run.path == .cleanup {
                return step == "plan" && supportsInstallationResult ? "cleanup" : "finish"
            }
            if run.path == .wifi, step == "status" {
                if run.verified == nil { try? await Task.sleep(for: .milliseconds(500)) }
                return !Task.isCancelled && installationVPN?.id == run.id &&
                    installationVPN?.verified == nil ? "wait" : "finish"
            }
        }
        if let request = wifiVPNRequest {
            guard UUID(uuidString: token) == request.id else { return "finish" }
            if step == "plan" { return "install" }
            if step == "inspect" {
                let ready = await InstallationVPN.waitForRoute() != nil
                guard wifiVPNRequest?.id == request.id else { return "finish" }
                request.result.yield(ready)
                return ready ? "online" : "finish"
            }
            return "finish"
        }
        var routeBeforePause: CellularTunnelEvidence?
        if step == "plan" || step == "inspect" {
            if token.isEmpty { return inspectRenewalShortcut(input: nil) }
            if let id = UUID(uuidString: token),
               (renewalShortcutHandoff ?? inspectedRenewalSelection())?.id == id {
                return inspectRenewalShortcut(input: id)
            }
            guard let id = UUID(uuidString: token),
                  let receipt = readCellularInstallationReceipt(), receipt.id == id,
                  !receipt.askedToPauseCellular, receipt.recoveryFinished != true else { return "finish" }
            if let current = cellularInstallationHandoff {
                guard current.id == id, !current.finished, !current.accepted else { return "finish" }
            } else {
                guard !hasActiveSigningWork, signingTask == nil,
                      let hash = receipt.artifactSHA256,
                      let app = try? await appStore?.fetchAll().first(where: { $0.id == receipt.appID }),
                      app.signedIPASHA256 == hash, app.pendingSignedSnapshot != nil else { return "finish" }
            }
            // The plan never marks data as paused. Only inspect may authorize that action.
            if step == "plan" { return "install" }
            guard let route = await InstallationVPN.waitForRoute(cellular: true), !Task.isCancelled else {
                if cellularInstallationHandoff?.id == id {
                    cellularInstallationHandoff?.readiness.yield(.routeUnavailable)
                    finishCellularInstallationHandoff()
                }
                try? await logStore?.append(category: .installation, level: .warning,
                    message: "蜂窝安装：回环未就绪，保留蜂窝数据。请检查「Seal 自动续签」的连接 VPN 动作。")
                return "finish"
            }
            // A second import or cancellation while Connect was in progress
            // must not pause data on behalf of a superseded signed package.
            if let handoff = cellularInstallationHandoff, handoff.id == id,
               let bundle = handoff.installationBundleID {
                guard let hash = receipt.artifactSHA256,
                      let target = try? await appStore?.fetchAll().first(where: { $0.id == handoff.appID }),
                      target.pendingSignedSnapshot != nil, target.signedIPASHA256 == hash,
                      target.signedArtifactBundleIdentifier == bundle else {
                    if cellularInstallationHandoff?.id == id {
                        handoff.readiness.yield(.shortcutStopped)
                        finishCellularInstallationHandoff()
                    }
                    return "finish"
                }
            }
            // The user may have joined Wi-Fi while the external VPN started.
            // The coordinator can still reselect Wi-Fi before any submission.
            guard (try? await RequiresCellularRenewalIntent.requiresCellularRenewal(rechecking: true)) == true,
                  !Task.isCancelled else {
                if cellularInstallationHandoff?.id == id {
                    cellularInstallationHandoff?.readiness.yield(.routeUnavailable)
                    finishCellularInstallationHandoff()
                }
                return "finish"
            }
            routeBeforePause = route
        }
        if step == "status", let id = UUID(uuidString: token), recoveringCellularInstallationID == id {
            try? await Task.sleep(for: .seconds(1))
            return recoveringCellularInstallationID == id ? "wait" : "finish"
        }
        guard let handoff = cellularInstallationHandoff,
              UUID(uuidString: token) == handoff.id, !handoff.finished else {
            guard var receipt = readCellularInstallationReceipt(), receipt.id == UUID(uuidString: token),
                  receipt.recoveryFinished != true, cellularInstallationHandoff?.id != receipt.id else { return "finish" }
            if step == "inspect" {
                guard !receipt.askedToPauseCellular, !hasActiveSigningWork, signingTask == nil,
                      let hash = receipt.artifactSHA256,
                      let app = try? await appStore?.fetchAll().first(where: { $0.id == receipt.appID }),
                      app.signedIPASHA256 == hash, app.pendingSignedSnapshot != nil,
                      !Task.isCancelled, !hasActiveSigningWork, signingTask == nil,
                      let latest = readCellularInstallationReceipt(), latest.id == receipt.id,
                      latest.artifactSHA256 == hash, !latest.askedToPauseCellular,
                      latest.recoveryFinished != true else { return "finish" }
                receipt.askedToPauseCellular = true
                do { try saveCellularInstallationReceipt(receipt) } catch { return "finish" }
                return "offline"
            }
            guard step == "install" || step == "status" else { return "finish" }
            if recoveringCellularInstallationID == nil, !resumeInterruptedCellularInstallation(receipt) { return "finish" }
            guard recoveringCellularInstallationID == receipt.id else { return "finish" }
            try? await Task.sleep(for: .seconds(1))
            return recoveringCellularInstallationID == receipt.id ? "wait" : "finish"
        }
        switch step {
        case "inspect":
            guard !handoff.accepted, !handoff.returned, !Task.isCancelled,
                  let run = installationVPN, run.id == handoff.id, run.appID == handoff.appID,
                  !run.decided, !run.returned, !run.expired,
                  var receipt = readCellularInstallationReceipt(), receipt.id == handoff.id,
                  receipt.appID == handoff.appID, !receipt.askedToPauseCellular, receipt.recoveryFinished != true else {
                return "finish"
            }
            receipt.askedToPauseCellular = true
            do {
                try saveCellularInstallationReceipt(receipt)
                installationVPN?.requestedPause(request: handoff.id, evidence: routeBeforePause)
                return "offline"
            } catch {
                handoff.readiness.yield(.unavailable)
                return "finish"
            }
        case "install":
            guard !handoff.accepted, let receipt = readCellularInstallationReceipt(),
                  receipt.id == handoff.id, receipt.askedToPauseCellular,
                  receipt.recoveryFinished != true else { return "finish" }
            cellularInstallationHandoff?.accepted = true
            handoff.readiness.yield(.accepted)
            return "wait"
        case "status":
            guard handoff.accepted else { return "finish" }
            // Some shared shortcuts have a repeat limit and no wait action.
            // Pace their requests so they cannot exhaust the loop during upload.
            do { try await Task.sleep(for: .seconds(1)) } catch { return "finish" }
            guard let current = cellularInstallationHandoff,
                  current.id == handoff.id, !current.finished else { return "finish" }
            if await releaseStalledCellularInstallation(current) { return "finish" }
            guard cellularInstallationHandoff?.id == current.id,
                  cellularInstallationHandoff?.finished == false else { return "finish" }
            return "wait"
        default:
            return "finish"
        }
    }

    // The existing shortcut restores cellular data on "finish", then asks
    // consumeInstallationVPN for a separate, verified disconnect decision.
    private func releaseStalledCellularInstallation(_ handoff: CellularInstallationHandoff) async -> Bool {
        guard let bundleID = handoff.installationBundleID, !bundleID.isEmpty,
              !SealVPNRoutePolicy.usesBuiltInTunnel, !handoff.returned, handoff.accepted,
              let run = installationVPN, run.id == handoff.id, run.supportsResultCheck else { return false }
        if run.releasedCellularEarly { return true }
        let delay = InstallationVPNRun.cellularRestoreDelay
        guard run.restorationPending, run.startedAt.duration(to: .now) >= delay,
              let submitted = await installChannel?.pendingCellularSubmission(for: bundleID),
              submitted.startedAt >= run.startedAt, submitted.startedAt.duration(to: .now) >= delay,
              !Task.isCancelled else { return false }
        let current = await DeviceTunnelLink.cellularTunnelEvidence()
        let policy = InstallationVPNRun.RestoreMode.current
        let kind: CellularTunnelEvidence.Kind = policy == .compatibility ? .unknown :
            run.beforePause?.classify(after: current, verifiedHost: submitted.verifiedHost) ?? .unknown
        let allow = policy.permits(kind, legacy: current.legacyMatch)
        // A transient route gap should not suppress the previous workaround.
        // Continue checking via the existing polls, logging only the first decision or a release.
        if !allow, run.observedAttempt == submitted.attempt { return false }
        guard var receipt = readCellularInstallationReceipt(), receipt.id == handoff.id,
              receipt.appID == handoff.appID, receipt.pauseConfirmed == true, receipt.recoveryFinished != true,
              let hash = receipt.artifactSHA256, !hash.isEmpty,
              let app = try? await appStore?.fetchAll().first(where: { $0.id == handoff.appID }),
              !app.isSeal, !app.signedArtifactUsesImportedCertificate, app.pendingSignedSnapshot != nil,
              app.signedIPASHA256 == hash, app.signedArtifactBundleIdentifier == bundleID else { return false }
        guard await installChannel?.pendingCellularSubmission(for: bundleID) == submitted,
              !Task.isCancelled, cellularInstallationHandoff?.id == handoff.id,
              cellularInstallationHandoff?.finished == false, cellularInstallationHandoff?.returned == false,
              var decision = installationVPN, decision.id == handoff.id, decision.restorationPending,
              !decision.returned, !decision.decided, decision.verified == nil, !decision.expired,
              let latest = readCellularInstallationReceipt(), latest.id == receipt.id,
              latest.askedToPauseCellular, latest.recoveryFinished != true, latest.artifactSHA256 == hash
        else { return installationVPN?.id == handoff.id && installationVPN?.releasedCellularEarly == true }
        let release = decision.releaseCellularIfStalled(request: handoff.id, app: handoff.appID,
            submittedAt: submitted.startedAt, sharedTunnel: allow)
        if release {
            // Terminal for submission replay only. Keep the restoration obligation
            // on disk until the cellular path has actually returned.
            receipt.recoveryFinished = true
            do { try saveCellularInstallationReceipt(receipt) } catch { return false }
        }
        decision.observedAttempt = submitted.attempt
        installationVPN = decision
        let elapsed = submitted.startedAt.duration(to: .now).components.seconds
        let result = release ? "请求恢复蜂窝，保留 VPN 继续核验" : "继续等待安装"
        let legacy = current.legacyMatch ? "命中" : "未命中"
        try? await logStore?.append(category: .installation,
            message: "安装 \(handoff.id.uuidString.prefix(8)) 提交后 \(elapsed) 秒，\(kind.rawValue)，兼容规则\(legacy)，\(result)。")
        return release
    }

    // A completed handoff is not proof that the system turned cellular data back on.
    func interruptedInstallationRestorationID() -> UUID? {
        guard recoveringCellularInstallationID == nil, cellularInstallationHandoff?.finished != false,
              let receipt = readCellularInstallationReceipt(), receipt.askedToPauseCellular,
              receipt.pauseConfirmed == true, receipt.recoveryFinished == true else { return nil }
        return receipt.id
    }

    func confirmInstallationRestoration(id: UUID) {
        installationVPN?.confirmRestoration(request: id)
        if let receipt = readCellularInstallationReceipt(allowExpired: true),
           receipt.id == id, receipt.recoveryFinished == true { clearCellularInstallationReceipt(id: id) }
    }

    private func abandonInstallationReceipt(id: UUID) {
        guard var receipt = readCellularInstallationReceipt(allowExpired: true), receipt.id == id else { return }
        guard receipt.askedToPauseCellular else { clearCellularInstallationReceipt(id: id); return }
        receipt.recoveryFinished = true
        try? saveCellularInstallationReceipt(receipt)
    }

    private func finishCellularInstallationHandoff() {
        if let handoff = cellularInstallationHandoff, var receipt = readCellularInstallationReceipt(allowExpired: true), receipt.id == handoff.id {
            receipt.recoveryFinished = true
            try? saveCellularInstallationReceipt(receipt)
        }
        cellularInstallationHandoff?.finished = true
        cellularInstallationHandoff?.readiness.finish()
        if cellularInstallationHandoff?.returned == true {
            cellularInstallationHandoff = nil
        }
    }

    func resumeCellularInstallationAfterLaunch() {
        guard cellularInstallationHandoff == nil, let receipt = readCellularInstallationReceipt() else { return }
        _ = resumeInterruptedCellularInstallation(receipt)
    }

    func continuePendingCellularInstallationFromLocalAction() async -> String {
        guard var receipt = readCellularInstallationReceipt(), receipt.artifactSHA256 != nil,
              receipt.recoveryFinished != true else { return "请先在 Seal 签好要安装的 IPA。" }
        if recoveringCellularInstallationID == nil {
            receipt.askedToPauseCellular = true
            do { try saveCellularInstallationReceipt(receipt) } catch { return "无法保存安装接力记录。" }
            guard resumeInterruptedCellularInstallation(receipt) else { return "Seal 正在处理另一项操作，请稍后再试。" }
        }
        guard recoveringCellularInstallationID == receipt.id, let task = recoveringCellularInstallationTask else {
            return "Seal 正在处理另一项操作，请稍后再试。"
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard let record = await confirmedCellularInstallation(appID: receipt.appID, startedAt: receipt.startedAt),
              record.signedIPASHA256 == receipt.artifactSHA256 else {
            return "安装尚未确认，请在 Seal 查看安装结果。"
        }
        return "安装已核验。"
    }

    @discardableResult
    private func resumeInterruptedCellularInstallation(_ receipt: CellularInstallationReceipt) -> Bool {
        guard receipt.askedToPauseCellular, receipt.recoveryFinished != true,
              let hash = receipt.artifactSHA256, recoveringCellularInstallationID == nil,
              let signingCoordinator, let appStore, !hasActiveSigningWork, signingTask == nil,
              cachedPackageInstallTask == nil else { return false }
        recoveringCellularInstallationID = receipt.id
        if installationVPN == nil {
            installationVPN = InstallationVPNRun(id: receipt.id, appID: receipt.appID, path: .cellular)
        }
        installationVPN?.requestedPause(request: receipt.id, evidence: nil)
        recoveringCellularInstallationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.installationVPN?.id == receipt.id {
                    self.installationVPN?.finish(app: receipt.appID, installed: false, cancelled: Task.isCancelled)
                }
                self.recoveringCellularInstallationID = nil
                self.recoveringCellularInstallationTask = nil
            }
            guard let app = try? await appStore.fetchAll().first(where: { $0.id == receipt.appID }),
                  app.signedIPASHA256 == hash, !app.signedArtifactUsesImportedCertificate else { return }
            let wifi = await DeviceTunnelLink.hasUsableWiFi()
            let offline = if wifi { false } else {
                await RequiresCellularRenewalIntent.waitForCellularPath(available: false, timeout: 5)
            }
            let readyOverCellular = if !wifi, !offline, let installChannel = self.installChannel {
                (try? await installChannel.checkExistingConnection(prefersCellularLoopback: true)) != nil
            } else { false }
            guard wifi || offline || readyOverCellular else { return }
            guard let lease = await self.acquireOperation(.installing, appID: app.id, accountID: app.accountID) else { return }
            defer { self.releaseOperation(lease) }
            do {
                try Task.checkCancellation()
                guard self.readCellularInstallationReceipt()?.id == receipt.id else { return }
                if app.signedArtifactStatus != .installed || app.pendingSignedSnapshot != nil {
                    if app.isSeal, try await signingCoordinator.hasUnsettledSelfInstallation() { return }
                    let installed = try await signingCoordinator.installSignedArtifact(appID: app.id,
                        usesCellularLoopback: offline || readyOverCellular, expectedArtifactSHA256: hash, progress: { _ in })
                    guard installed.signedArtifactStatus == .installed else { return }
                }
                if var latest = self.readCellularInstallationReceipt(allowExpired: true), latest.id == receipt.id {
                    latest.recoveryFinished = true
                    try self.saveCellularInstallationReceipt(latest)
                }
                if let record = await self.confirmedCellularInstallation(appID: receipt.appID, startedAt: receipt.startedAt),
                   record.signedIPASHA256 == hash, self.installationVPN?.id == receipt.id {
                    self.installationVPN?.finish(app: receipt.appID, installed: true, cancelled: Task.isCancelled)
                }
                await self.load(force: true, settleOTAOnLoad: true)
            } catch {
                try? await self.logStore?.append(category: .installation, level: .warning,
                    message: "蜂窝签名接续：\(ErrorDiagnosticFormatter.diagnostic(for: error))")
            }
        }
        return true
    }

    private func restoreCellularAfterInstallation(appID: UUID? = nil) async {
        guard let handoff = cellularInstallationHandoff, handoff.accepted, !handoff.finished,
              appID == nil || handoff.appID == appID else { return }
        finishCellularInstallationHandoff()
        if installationVPN?.id == handoff.id, installationVPN?.restorationPending == false {
            clearCellularInstallationReceipt(id: handoff.id)
            return
        }
        try? await logStore?.append(category: .installation,
            message: "蜂窝安装接力已释放，等待快捷指令恢复蜂窝数据，任务 \(handoff.id.uuidString.prefix(8))")
        if await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6) {
            confirmInstallationRestoration(id: handoff.id)
            try? await logStore?.append(category: .installation,
                message: "蜂窝安装接力已确认网络恢复，任务 \(handoff.id.uuidString.prefix(8))")
        } else {
            try? await logStore?.append(category: .installation, level: .warning,
                message: "蜂窝安装接力已通知恢复，尚未观察到蜂窝网络，保留任务记录 \(handoff.id.uuidString.prefix(8))")
        }
    }

    private func launchRenewalShortcut(appIDs: [UUID]?) async {
        if let seal = RefreshPlanner.soleSealForCellularRenewal(apps, appIDs: appIDs),
           let signingCoordinator {
            let needsForeground = await signingCoordinator.needsForegroundSealRenewal(seal)
            guard !Task.isCancelled, signingTask == nil, !hasActiveSigningWork, !isBatchCancellationDismissing else {
                isLaunchingRenewalShortcut = false
                return
            }
            if needsForeground {
                isLaunchingRenewalShortcut = false
                try? await logStore?.append(category: .renewal,
                    message: "蜂窝单项续签：由 Seal 在前台核对本机签名身份，安装时再按需切换网络。")
                await performDirectRenewal(for: seal, overrideAccountID: nil,
                                           requiresFullReinstall: false, allowsRenewalShortcut: false)
                return
            }
        }
        let id = UUID()
        guard let url = AutomaticRenewalShortcut.runURL(id: id, includesRequestID: appIDs != nil) else {
            isLaunchingRenewalShortcut = false
            showsRenewalShortcutSetup = true
            return
        }
        let request = RenewalShortcutHandoff(id: id, appIDs: appIDs, createdAt: Date())
        if appIDs != nil {
            // Save the selection before leaving Seal. The process may be relaunched
            // even before Shortcuts delivers its first inspection action.
            guard let data = try? JSONEncoder().encode(request) else {
                isLaunchingRenewalShortcut = false
                alertFailure = operationConflictFailure(requested: .renewing)
                return
            }
            UserDefaults.standard.set(data, forKey: Self.inspectedRenewalKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.inspectedRenewalKey)
        }
        renewalShortcutHandoff = request
        scheduleRenewalShortcutTimeout(id: id, seconds: 60)
        let opened = await UIApplication.shared.open(url)
        if !opened, renewalShortcutHandoff?.id == id {
            clearRenewalShortcutHandoff()
            showsRenewalShortcutSetup = true
        }
    }

    private func scheduleRenewalShortcutTimeout(id: UUID, seconds: Int) {
        renewalShortcutTimeout?.cancel()
        renewalShortcutTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, let handoff = self.renewalShortcutHandoff, handoff.id == id else { return }
            // A delayed start carries no request ID. Until a new inspection, it
            // must still encounter the expired selection and fail closed.
            self.clearRenewalShortcutHandoff(keepSelection: handoff.inspected && handoff.appIDs != nil)
            if !handoff.started { self.showsRenewalShortcutSetup = true }
        }
    }

    private func inspectRenewalShortcut(input: UUID?) -> String {
        guard var request = renewalShortcutHandoff ?? (input != nil ? inspectedRenewalSelection() : nil) else {
            // A targeted request with a lost handoff must never become "renew all".
            guard input == nil else { return "finish" }
            if inspectedRenewalSelection() != nil { return "finish" }
            UserDefaults.standard.removeObject(forKey: Self.inspectedRenewalKey)
            return "renew"
        }
        guard request.inspect(input, now: Date()) else { return "finish" }
        if request.appIDs != nil {
            guard let data = try? JSONEncoder().encode(request) else { return "finish" }
            UserDefaults.standard.set(data, forKey: Self.inspectedRenewalKey)
            scheduleRenewalShortcutTimeout(id: request.id, seconds: 90)
        }
        renewalShortcutHandoff = request
        isLaunchingRenewalShortcut = true
        return "renew"
    }

    private func inspectedRenewalSelection() -> RenewalShortcutHandoff? {
        guard let data = UserDefaults.standard.data(forKey: Self.inspectedRenewalKey),
              let request = try? JSONDecoder().decode(RenewalShortcutHandoff.self, from: data),
              request.isCurrent(at: Date()) else { return nil }
        return request
    }

    private func claimRenewalShortcut() throws -> [UUID]? {
        guard var request = renewalShortcutHandoff ?? inspectedRenewalSelection() else {
            guard UserDefaults.standard.data(forKey: Self.inspectedRenewalKey) == nil else {
                throw operationConflictFailure(requested: .renewing)
            }
            return nil
        }
        guard request.claim(now: Date()) else { throw operationConflictFailure(requested: .renewing) }
        if request.appIDs != nil {
            // Persist consumption as well as inspection in case Shortcuts
            // relaunches the app and delivers the same start action again.
            let data = try JSONEncoder().encode(request)
            UserDefaults.standard.set(data, forKey: Self.inspectedRenewalKey)
        }
        renewalShortcutHandoff = request
        isLaunchingRenewalShortcut = true
        // Let the verified new result replace the previous retry sheet on return.
        if isBatchRefreshSheetPresented, batchRefreshTask == nil { dismissBatchRefresh() }
        scheduleRenewalShortcutTimeout(id: request.id, seconds: 900)
        return request.appIDs
    }

    private func clearRenewalShortcutHandoff(keepSelection: Bool = false) {
        renewalShortcutTimeout?.cancel()
        renewalShortcutTimeout = nil
        if !keepSelection { UserDefaults.standard.removeObject(forKey: Self.inspectedRenewalKey) }
        renewalShortcutHandoff = nil
        isLaunchingRenewalShortcut = false
    }

    func handleRenewalShortcutCallback(_ url: URL) {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value.flatMap({ UUID(uuidString: $0) }),
              let rawOutcome = items.first(where: { $0.name == "outcome" })?.value,
              let outcome = AutomaticRenewalShortcut.Outcome(rawValue: rawOutcome) else { return }
        if let run = installationVPN, run.id == id, !run.returned {
            installationVPN?.markReturned()
            if outcome != .success || !run.receivedPlan {
                let stage = run.receivedPlan ? "接收安装请求后" : "未接收安装请求"
                Task { [logStore] in
                    try? await logStore?.append(category: .installation, level: .warning,
                        message: "快捷指令返回：\(stage)，\(outcome.rawValue)")
                }
            }
            if outcome == .error && run.path == .cleanup && !run.receivedPlan {
                showsRenewalShortcutSetup = true
            }
        }
        if let request = wifiVPNRequest, request.id == id {
            request.result.finish()
            return
        }
        if let installation = cellularInstallationHandoff, installation.id == id {
            // Shortcuts may return as soon as the device install has been verified,
            // a moment before the signing task publishes its terminal UI state.
            // Reconcile only from the persisted install record and timestamp, never
            // from the callback alone, so a completed shortcut cannot fake success.
            if outcome == .success {
                Task { [weak self] in
                    await self?.settleCellularInstallationAfterShortcutReturn(appID: installation.appID, startedAt: installation.startedAt)
                }
            }
            if installation.finished || !installation.accepted {
                if !installation.accepted {
                    let receipt = readCellularInstallationReceipt()
                    let beforePause = receipt?.id == id && receipt?.askedToPauseCellular == false
                    let vpnError = outcome == .error && beforePause && installationVPN?.id == id
                        && installationVPN?.receivedPlan == true
                    installation.readiness.yield(vpnError ? .vpnStepError : .shortcutStopped)
                    installation.readiness.finish()
                    abandonInstallationReceipt(id: id)
                }
                cellularInstallationHandoff = nil
            } else {
                cellularInstallationHandoff?.returned = true
            }
            return
        }
        if let receipt = readCellularInstallationReceipt(), receipt.id == id {
            if outcome == .cancel, recoveringCellularInstallationID == receipt.id {
                recoveringCellularInstallationTask?.cancel()
            }
            Task { [weak self] in
                guard let self else { return }
                guard let current = self.readCellularInstallationReceipt(), current.id == receipt.id else { return }
                if current.recoveryFinished == true || outcome != .success {
                    self.abandonInstallationReceipt(id: current.id)
                    if current.askedToPauseCellular, await DeviceTunnelLink.hasUsableCellular() {
                        self.confirmInstallationRestoration(id: current.id)
                    }
                } else {
                    _ = self.resumeInterruptedCellularInstallation(current)
                }
                if outcome == .success {
                    await self.settleCellularInstallationAfterShortcutReturn(appID: receipt.appID, startedAt: receipt.startedAt)
                }
            }
            return
        }
        guard let handoff = renewalShortcutHandoff ?? inspectedRenewalSelection(), handoff.id == id else { return }
        clearRenewalShortcutHandoff()
        // Shortcuts returning successfully is not proof of renewal. Seal's
        // existing verified batch result drives the notification and sheet.
        if outcome == .error && !handoff.started {
            showsRenewalShortcutSetup = true
        }
        // Request presentation from the real persisted result on return, even
        // when no notification was tapped and its completion event was missed.
        NotificationCenter.default.post(name: .sealRenewalCompleted, object: nil)
    }

    private func confirmedCellularInstallation(appID: UUID, startedAt: Date) async -> AppRecord? {
        guard let appStore,
              let record = try? await appStore.fetchAll().first(where: { $0.id == appID }),
              record.state == .installed,
              record.signedArtifactStatus == .installed,
              record.pendingSignedSnapshot == nil,
              let installedAt = record.lastInstalledAt,
              installedAt >= startedAt else { return nil }
        return record
    }

    private func settleCellularInstallationAfterShortcutReturn(
        appID: UUID, startedAt: Date
    ) async {
        guard let record = await confirmedCellularInstallation(appID: appID, startedAt: startedAt) else { return }
        if let index = apps.firstIndex(where: { $0.id == record.id }) {
            apps[index] = record
        } else {
            apps.append(record)
        }
        guard var session = signingSession, session.app.id == record.id else { return }
        if case .running = session.status {
            session.status = .succeeded(record)
            signingSession = session
        }
    }

    /// 「不打开 App」的续签入口：App Intent（快捷指令）走这里。
    ///
    /// 与界面上的「全部续签」**复用同一条链路**（`refreshAll` ⇒ `startBatchRefresh`）——
    /// 「Seal 最后」排序、队列持久化、中断恢复、单飞闸门（`batchRefreshTask` / `signingTask`）
    /// 全部一致。**不要**在这里另起一套：那会绕过单飞判据，造出第二次 installd 命令
    /// （历史事故，见守卫 R05）。
    ///
    /// ⚠️ 必须留痕「是谁触发的」：真机排查的第一个问题永远是「用户当时是不是自己点的」，
    /// 而这条链路在后台跑、界面上什么都没有 —— 日志是唯一的证据。
    ///
    /// 🔴 **点火前必须先等设备通道真正就绪**（2026-09-26 构建 53 真机）。
    ///
    /// 快捷指令触发走的是**冷启动的新进程**；后台保活现在由 admission 状态触发，
    /// 不再随 `SealApp.init()` 启动。此时设备通道还在起步。
    /// 而 `SigningCoordinator` 里那道「profile-only 之前先 `isReady()`」的闸门
    /// **只是一次裸 TCP 可达性探测**（`Minimuxer.ready()` → `testDeviceConnection`，
    /// 连的是 `rsdPort` / `lockdowndPort`）—— 隧道端口一通它就放行。
    /// 构建 53 的日志正是这个组合：闸门放行（**没有** `SEAL-PROFILE-360`），
    /// 紧接着 `SEAL-PROFILE-363` 的 `fallbackReason` 却写着
    /// 「设备端描述文件枚举不可用（通道未就绪或解析失败）」，
    /// 最终两项都以 `Minimuxer.MinimuxerError 1`（`NoConnection`）失败；
    /// 而同一构建、几分钟前的前台续签 2/2 成功。
    /// ⇒ 点火前改用**强判据**：`installChannel.start()` 会走完整个诊断
    /// （reset + RSD 握手 + 轮询；已就绪时 900 秒缓存秒回、失败熔断 60 秒、单飞合并并发启动）。
    func refreshAllFromBackgroundTrigger(activityID: String? = nil, appIDs: [UUID]? = nil) -> BackgroundRenewalAdmission {
        guard renewalCoordinator != nil else { return .notReady }
        guard hasActiveSigningWork == false, cellularInstallationHandoff?.finished != false,
              activityID != nil || (renewalShortcutHandoff?.appIDs == nil && inspectedRenewalSelection() == nil) else {
            return .busy(activeOperationDescription)
        }
        backgroundTriggerAdmissionPending = true
        Task { [weak self] in
            guard let self else { return }
            try? try? await self.logStore?.append(
                category: .renewal,
                message: appIDs == nil ? "快捷指令在后台触发「续签全部应用」（未打开 App）" : "快捷指令仅续签本轮选中的应用",
                code: "SEAL-BACKGROUND-006"
            )
            let startedAt = Date()
            await self.installChannel?.clearFailureCooldown()
            await self.awaitDeviceChannelBeforeBackgroundRenewal()
            if let activityID {
                // Cancelling the waiting shortcut also cancels admission, never
                // turn an abandoned selection into an unattended batch.
                guard let waiter = self.waitingWiFiShortcut, waiter.roundID.uuidString == activityID else {
                    self.backgroundTriggerAdmissionPending = false
                    return
                }
                if let failure = waiter.connectionFailure {
                    self.showsRenewalShortcutSetup = true
                    await self.recordShortcutRenewalFailure(
                        failure, source: .shortcut, startedAt: startedAt, roundID: waiter.roundID, networkRoute: .wifi
                    )
                    self.backgroundTriggerAdmissionPending = false
                    waiter.events.finish()
                    return
                }
            }
            // 同一批任务已由逐 App 租约处理；这里仅避免重复启动另一批。
            guard self.batchRefreshTask == nil else {
                if let activityID, self.waitingWiFiShortcut?.roundID.uuidString == activityID {
                    self.waitingWiFiShortcut?.events.finish()
                }
                self.backgroundTriggerAdmissionPending = false
                let blocker = self.activeOperationDescription
                try? try? await self.logStore?.append(
                    category: .renewal,
                    message: "后台触发让位：\(blocker)尚未完成，"
                        + "本轮不重复点火（进行中的那一轮会完成续签）",
                    code: "SEAL-BACKGROUND-014"
                )
                if self.hasActiveRenewalWork == false {
                    await self.notifyBackgroundRenewalSkipped(
                        .blockedByOtherOperation(blocker)
                    )
                }
                return
            }
            // Wi-Fi may return after the selected shortcut was launched. Keep its app IDs.
            // 标记「这一轮是快捷指令点火的」—— 批量收尾处据此决定要不要发系统通知。
            // ⚠️ 放在让位 `guard` **之后**：被让位时本轮根本没跑，标记不该置位
            //    （让位那一档若确实需要通知，由上面那段**直接**发，不靠这个标记）。
            self.backgroundTriggerRequested = true
            if let appIDs {
                self.startBatchRefresh(appIDs: appIDs, presentsSheet: false, activityID: activityID)
            } else {
                self.backgroundBatchPresentationRequested = true
                self.refreshAll(activityID: activityID)
            }
            self.backgroundTriggerAdmissionPending = false
        }
        return .accepted
    }

    /// 是否已有批量续签或后台点火检查在跑。单项签名与批量续签可以并行，
    /// 同一 App 的冲突由逐 App 操作租约处理。
    private var hasActiveSigningWork: Bool {
        backgroundTriggerAdmissionPending
            || batchRefreshTask != nil
            || isRunningLocalCellularShortcut
    }

    /// 是否有**签名 / 续签**正在跑（即「那一轮本身会把应用续完」）。
    ///
    /// 🔴 这个区分是 2026-09-28 为「让位要不要发通知」加的：让位给续签 ⇒ 那一轮会给出
    /// 结论（后台轮自己发通知、手动轮用户在场）⇒ **不发**；让位给配对导入 / 证书管理
    /// ⇒ 那项操作不续签、没有任何一轮会补上 ⇒ **必须发**。
    private var hasActiveRenewalWork: Bool {
        signingTask != nil || batchRefreshTask != nil
    }

    /// 当前占用通道的操作名，用于「让位」日志与冲突提示；读不到时给一句兜底。
    private var activeOperationDescription: String {
        if batchRefreshTask != nil { return "「续签全部应用」" }
        if signingTask != nil { return "单应用签名 / 续签" }
        if let lease = operationCoordinator?.blockingLease(for: .renewing) { return "「\(lease.kind.title)」" }
        return "另一项操作"
    }

    /// 「已有操作在进行」的可操作提示（**不再静默丢弃**）。
    ///
    /// 🔴 为什么必须有（2026-09-27）：签名/续签入口的 `guard` 原来一律直接 `return` ——
    /// 用户点了「续签全部」/「签名」却**什么都不发生**，日志里也一行没有。
    /// 真机上这最容易被误读成「快捷指令的自动续签把通道占住了 / 手动和自动互相影响」，
    /// 而实际只是「前一项还没做完」。现在明确说出**被谁挡住**、以及下一步做什么。
    ///
    /// ⚠️ 文案刻意点明「也可能是快捷指令在后台触发」：后台那一轮**没有界面**，
    /// 用户只看到自己点的那一下没反应。
    private static func operationInProgressFailure(blockedBy blocker: String) -> ImportFailure {
        ImportFailure(
            title: "已有操作在进行",
            reason: "\(blocker)尚未完成（可能是你刚发起的，也可能是快捷指令在后台触发的自动续签）。"
                + "为避免同时执行两次安装、把设备上的应用装坏，本次请求没有开始。",
            recovery: "等它完成后再试",
            code: "SEAL-OP-002"
        )
    }

    /// 快捷指令已执行过连接动作。即使有配对记录，也要在整批准备前确认设备服务可用。
    private func awaitDeviceChannelBeforeBackgroundRenewal() async {
        guard let installChannel else { return }
        let round = waitingWiFiShortcut?.roundID
        let checksVPN = round != nil && !SealVPNRoutePolicy.usesBuiltInTunnel
            && !SealVPNRoutePolicy.promptsToEnableBuiltInVPN
        let needsIdentity = await installChannel.verifiedDeviceIdentifier() == nil
        if !needsIdentity {
            guard checksVPN, let records = try? await appStore?.fetchAll() else { return }
            let selection = (renewalShortcutHandoff ?? inspectedRenewalSelection())?.appIDs
            guard !RefreshPlanner.cellularCandidates(records, appIDs: selection).isEmpty else { return }
        }
        let startedAt = Date()
        try? await logStore?.append(
            category: .renewal,
            message: "后台触发：先确认设备通道就绪再点火（冷启动时通道可能还在起步）",
            code: "SEAL-BACKGROUND-007"
        )
        let failureDetail: String?
        do {
            try await DeviceConnectionLogContext.$handlesExternalVPN.withValue(checksVPN) {
                _ = try await installChannel.start()
            }
            failureDetail = nil
        } catch {
            if let round, checksVPN, waitingWiFiShortcut?.roundID == round,
               let failure = error as? ImportFailure, DeviceChannelTransientPolicy.needsExternalVPN(failure) {
                waitingWiFiShortcut?.connectionFailure = failure
                try? await logStore?.append(
                    category: .renewal, level: .warning,
                    message: "Wi-Fi 续签前未能连接设备，本轮未开始。请核对快捷指令中选择的回环 VPN。",
                    code: failure.code
                )
                return
            }
            failureDetail = DeviceChannelTransientPolicy.diagnostic(error)
        }
        let waited = Int(Date().timeIntervalSince(startedAt))
        if let failureDetail {
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "后台触发：设备通道未就绪（\(failureDetail)），等待 \(waited) 秒后仍照常点火；"
                    + "批量预检会复用本次诊断结果",
                code: "SEAL-BACKGROUND-009"
            )
        } else {
            try? await logStore?.append(
                category: .renewal,
                message: "后台触发：设备通道已就绪（等待 \(waited) 秒），开始续签",
                code: "SEAL-BACKGROUND-008"
            )
        }
    }

    func retryCurrentBatch() {
        guard let session = batchRefreshSession else { return }
        if session.items.isEmpty {
            requestRenewalFromUI(appIDs: session.requestedAppIDs)
        } else {
            let remaining = session.items.filter { $0.state == .failed || $0.state == .waiting }
            requestRenewalFromUI(appIDs: remaining.map(\.id))
        }
    }

    /// 「重试失败项」：只重试上一轮失败的 App，避免对已成功应用重复签名/上传/安装。
    func refreshFailedItems() {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重试失败的续签项") }
        let failedIDs = batchRefreshSession?.items
            .filter { $0.state == .failed }
            .map { $0.id } ?? []
        guard failedIDs.isEmpty == false else {
            alertFailure = ImportFailure(
                title: "无法定位失败项",
                reason: "本轮没有可识别的失败应用，未重新处理已成功应用。",
                recovery: "查看续签结果；如确需全部续签，请重新发起全部续签",
                code: "SEAL-RENEW-QUEUE-006"
            )
            return
        }
        requestRenewalFromUI(appIDs: failedIDs)
    }

    func retryBatchAfterDeviceRecovery(roundID: UUID) {
        guard let session = batchRefreshSession, session.id == roundID else { return }
        switch session.status {
        case .failed(let failure):
            guard SigningDeviceRecovery(failure) != nil else { return }
            retryCurrentBatch()
        case .completed:
            let affected = session.items.filter {
                $0.state == .failed && $0.failure.flatMap(SigningDeviceRecovery.init) != nil
            }.map(\.id)
            if !affected.isEmpty { requestRenewalFromUI(appIDs: affected) }
        default:
            return
        }
    }

    /// 取消本轮批量续签（运行中抽屉的「取消续签」）。
    ///
    /// 取消本轮 Swift 任务并退出界面；不重置其他操作共用的设备连接。
    /// 已提交的原生安装不能靠取消界面撤销，仍由原生调用门禁跟踪。
    func cancelBatchRefresh() {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 取消批量续签") }
        // 已终态项数才是真实已处理数；currentIndex 是最后完成项的队列下标，
        // 并行时完成顺序是乱的，不能拿它当计数（BatchRefreshView 同一教训）。
        let processed = batchRefreshSession?.items.filter {
            switch $0.state {
            case .completed, .failed, .waiting, .awaitingSealConfirmation, .awaitingInstallationConfirmation: return true
            case .running, .preparingSealUpdate: return false
            }
        }.count ?? 0
        let total = batchRefreshSession?.total ?? 0
        guard !isBatchCancellationDismissing else { return }
        isBatchCancellationDismissing = true
        batchRefreshTask?.cancel()
        batchRefreshTask = nil
        isBatchRefreshSheetPresented = false
        operationCoordinator?.forceRelease(kinds: [.signing, .renewing, .installing])
        // Cancellation belongs to this task. Resetting the shared channel here can
        // destroy a newer diagnostic or an uncancellable native installation.
        Task { [weak self] in
            try? await self?.logStore?.append(
                category: .renewal,
                level: .warning,
                message: "用户取消批量续签：已处理 \(processed)/\(total)，已取消本轮等待；已提交的系统安装以实际结果为准",
                code: "SEAL-RENEW-011"
            )
        }
    }

    func dismissBatchRefresh() {
        isBatchRefreshSheetPresented = false
        guard let batchRefreshSession else { return }
        Task { try? await logStore?.append(category: .renewal, level: .info, message: "批量续签结果抽屉已关闭（\(batchRefreshSession.status)）", code: "SEAL-RENEW-025") }
        switch batchRefreshSession.status {
        case .preparing, .running, .preparingSealUpdate:
            return
        case .completed, .failed:
            // 持久化结果与会话状态等外层 sheet 的 onDismiss 收到退场完成后再清理。
            return
        }
    }

    func finalizeBatchRefreshDismissal() {
        if isBatchCancellationDismissing {
            isBatchCancellationDismissing = false
            batchCertificateRecovery = nil
            if batchRefreshTask == nil { batchRefreshSession = nil }
            startQueuedBatchRestartIfReady()
            return
        }
        guard let batchRefreshSession else { return }
        switch batchRefreshSession.status {
        case .preparing, .running, .preparingSealUpdate:
            return
        case .completed, .failed:
            clearPendingBatchResult(roundID: batchRefreshSession.id)
            self.batchRefreshSession = nil
        }
    }

    private func startBatchRefresh(
        appIDs: [UUID]? = nil,
        presentsSheet: Bool = true,
        activityID: String? = nil
    ) {
        guard renewalCoordinator != nil else { return }
        if presentsSheet && (isBatchCancellationDismissing || batchRefreshTask?.isCancelled == true) {
            pendingBatchRestart = appIDs.map(BatchRestartRequest.selected) ?? .all
            return
        }
        guard batchRefreshTask == nil else {
            // 不再静默丢弃（2026-09-27）：原来这里直接 `return`，用户点了「续签全部」
            // 却什么都不发生、日志里也一行没有 —— 真机上最容易被误读成
            // 「快捷指令的自动续签把通道占住了 / 手动和自动互相影响」。
            alertFailure = Self.operationInProgressFailure(blockedBy: activeOperationDescription)
            return
        }
        batchCertificateRecovery = nil
        isBackgroundBatchRefresh = presentsSheet == false
        isBatchRefreshSheetPresented = presentsSheet
        batchRefreshSession = BatchRefreshSession(id: activityID.flatMap { UUID(uuidString: $0) } ?? UUID())
        batchRefreshSession?.requestedAppIDs = appIDs
        batchRefreshTask = Task { [weak self] in
            guard let self else { return }
            if presentsSheet { await self.installChannel?.clearFailureCooldown() }
            await self.runBatchRefresh(appIDs: appIDs, activityID: activityID)
        }
    }

    private func startQueuedBatchRestartIfReady() {
        guard !isBatchCancellationDismissing, batchRefreshTask == nil,
              let request = pendingBatchRestart else { return }
        pendingBatchRestart = nil
        switch request {
        case .all:
            requestRenewAllFromUI()
        case .selected(let appIDs):
            requestRenewalFromUI(appIDs: appIDs)
        }
    }

    /// 展示「需要恢复连接」。
    ///
    /// 只有**隧道没开**时才提供「恢复连接」（打开 LocalDevVPN）。
    /// `afterLocalDevVPNRoundTrip` 标记「这一轮已经跳过一次 LocalDevVPN」，
    /// 加上「隧道接口已在位」两种情况下都不再跳 App —— 否则会变成
    /// 「弹窗 → LocalDevVPN → 回跳 → 弹窗」的来回跳转（1.0.3.109 真机反馈）。
    private func presentVPNRecovery(
        for action: PendingVPNAction,
        afterLocalDevVPNRoundTrip: Bool = false
    ) {
        let interfacePresent = DeviceTunnelLink.isInterfacePresent
        guard afterLocalDevVPNRoundTrip || interfacePresent else {
            pendingVPNAction = action
            alertFailure = ImportFailure(
                title: "需要恢复连接",
                reason: Self.connectionRecoveryReason,
                recovery: "恢复连接",
                code: "SEAL-INSTALL-706",
                condition: .tunnelUnavailable,
                action: .openLocalDevVPN,
                route: SealVPNRoutePolicy.tunnelUnavailableRoute,
                retryDisposition: .manual,
                operation: .renew,
                origin: .deviceChannel
            )
            return
        }
        pendingVPNAction = nil
        Task {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: interfacePresent
                    ? "已检测到隧道接口但设备服务不可达，已停止本轮恢复（不再跳 App）"
                    : "设备隧道回跳后仍未建立，已停止本轮恢复（不再重复弹窗）",
                code: "SEAL-INSTALL-706f"
            )
        }
        alertFailure = ImportFailure(
            title: interfacePresent ? "设备服务暂时不可达" : "设备隧道未连接",
            reason: interfacePresent
                ? "请检查回环连接后重试。仍无法连接时，请在设备页重新检测。"
                : "设备隧道接口尚未建立。本轮已停止，避免反复跳转；请先连接能向 Seal 提供设备对端 IP 的隧道，再重新续签。",
            recovery: "知道了",
            code: "SEAL-INSTALL-706f"
        )
    }

    /// 启动恢复：把上一轮被中断留下的 `running` 项降级为 `unknown`。
    ///
    /// 必须放在**启动路径**上，不能等到续签前：`run(queue:)` 会用新队列整体覆盖队列文件，
    /// 一旦开始新一轮，上一轮的 `running` 残留就被冲掉了，再恢复也来不及。
    ///
    /// 恢复只改状态、不做任何签名/安装动作 —— 被中断的项结果未知，贸然重做可能造成
    /// 第二次安装或误删新 profile。此处只让用户知情，由用户决定下一步。
    func recoverInterruptedQueueIfNeeded() async {
        guard let renewalCoordinator else { return }
        // ⚠️ **顺序：先处置批量续签结果载荷，再结算队列。**
        //
        // Seal 自己替换自己时，进程必然在队列项还是 `running` 的时候被杀。当前实现先由
        // `SelfAppRegistrar` 读取新运行包身份，再把 `awaitingSealConfirmation` 结算成终态；
        // 这里仅消费已经由新进程确认的终态，绝不让旧进程伪造成功。
        // 注意这一步在呈现解耦后只是**登记待呈现**（或原地更新已呈现会话），
        // 不在这里弹抽屉；队列结算读的是载荷本身，不依赖会话是否已恢复。
        await reloadPendingBatchResult()
        restorePendingBatchResultIfNeeded(replacingRestoredSession: true)
        let payload = loadPendingBatchResultPayload()
        let settled = settledQueueStates(from: payload)
        do {
            let outcome = try await renewalCoordinator.recoverInterruptedQueue(
                settled: settled, settledRoundID: payload.flatMap { PendingBatchResultPayload.roundID(in: $0) }
            )
            if outcome.settledFromResult > 0 {
                // 正常路径也要留痕：否则下次只看到「0 个未知」，
                // 无法判断是「本来就没有被中断的项」还是「被结果结算掉了」。
                try? await logStore?.append(
                    category: .renewal,
                    level: .info,
                    message: "上次续签被中断，但 \(outcome.settledFromResult) 个应用的结果"
                        + "已从持久化载荷结算（不再标为未知）",
                    code: "SEAL-RENEW-026"
                )
            }
            guard outcome.downgraded > 0 else { return }
            let identifiers = outcome.downgradedAppIDs
                .map(\.uuidString)
                .joined(separator: ", ")
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "上次续签被中断，\(outcome.downgraded) 个应用的结果未知，需要重新核验"
                    + "（队列项：\(identifiers)）",
                code: "SEAL-RENEW-007"
            )
        } catch {
            let nsError = error as NSError
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "续签队列恢复失败：\(nsError.domain) \(nsError.code)",
                code: "SEAL-RENEW-008"
            )
        }
    }

    /// 从持久化载荷里取出**已经有结论**的项（appID → 队列状态）。
    ///
    /// 判据本体在 `PendingBatchResultPayload`（那里可单测 —— 本类是 `@MainActor`、
    /// 依赖一大堆、测试构造不出来）；这里只留一层转调，免得「同一条规则两份实现」。
    private func settledQueueStates(from payload: [String: Any]?) -> [UUID: RefreshQueueItem.State] {
        PendingBatchResultPayload.settledQueueStates(from: payload)
    }

    private func runBatchRefresh(appIDs: [UUID]? = nil, activityID: String? = nil) async {
        // 🔴 **第一件事就是读并清位**：标记只属于「这一轮」，而本函数就是那一轮。
        // 放在这里（而不是拿到 `result` 之后）是因为本轮可能提前返回、取消或抛错 ——
        // 这些情况都不产生 `result`；
        // 若只在成功路径清位，标记会**跨轮存活**：用户先跑一次失败的快捷指令续签、
        // 之后手动点「续签全部」时会收到一条本不该有的通知（用户明确要求手动续签不通知）。
        let wasBackgroundTriggered = consumeBackgroundTriggerFlag()
        guard let renewalCoordinator else {
            return
        }
        var shouldPostRenewalCompleted = false
        var awaitingSelfReplacement = false
        var shortcutResult: BatchRefreshResult?
        // 批量续签只使用已保存会话；会话过期会快速失败，并统一引导到「我的」页重新验证。
        do {
            try Task.checkCancellation()
            // 局部闭包变量默认逃逸，可直接传给 @escaping 参数的 refreshAll/refreshFailedItems；
            // 声明处不能写 @escaping（仅函数参数位合法）。
            let progress: @Sendable (BatchRefreshEvent) async -> Void = { [weak self] event in
                await self?.consumeBatchEvent(event)
            }
            let result: BatchRefreshResult
            let triggerSource: RenewalTriggerSource = wasBackgroundTriggered ? .shortcut : .manual
            if let appIDs {
                result = try await renewalCoordinator.refresh(
                    appIDs: appIDs, triggerSource: triggerSource, roundID: batchRefreshSession?.id ?? UUID(),
                    progress: progress
                )
            } else {
                // 🔴 快捷指令触发 = 全量续签（2026-10-03 用户明确要求）：
                // 触发就走续签，不做预测式过滤。之前预测式（48h 窗口）让测试连点时
                // 每轮 0 个纳入、静默结束 —— 用户要的是"点了就有动作"。
                result = try await renewalCoordinator.refreshAll(
                    triggerSource: triggerSource,
                    shortcutRoundID: wasBackgroundTriggered ? batchRefreshSession?.id : nil,
                    manualRoundID: wasBackgroundTriggered ? nil : batchRefreshSession?.id,
                    progress: progress
                )
            }
            // 已提交的 Seal 自替换需要留下核验记录，即使用户刚点了取消。
            if result.awaitingConfirmation == 0 { try Task.checkCancellation() }
            shortcutResult = result
            // 拿到结果就发通知（标记已在函数入口读并清位，见那里的说明）。
            if result.total == 0 {
                batchRefreshSession = nil
                if wasBackgroundTriggered {
                    // 🔴 预测式后台轮「没有到期的应用」是**正常**的（说明大家都还健康），
                    // 不是异常 —— 不能留一个「没有可续签的应用」的过期 alert，
                    // 否则下次用户进 App 会看到一条莫名其妙的报错。
                    // 通知也不发（`notifyBackgroundRenewalIfNeeded` 本来就只在 total > 0 时发）。
                    try? await logStore?.append(
                        category: .renewal,
                        level: .info,
                        message: "后台预测式续签：本轮没有需要续签的应用（都在有效期内），静默结束",
                        code: "SEAL-RENEW-029"
                    )
                } else {
                    alertFailure = ImportFailure(
                        title: "没有可续签的应用",
                        reason: "当前没有已安装的应用记录",
                        recovery: "知道了",
                        code: "SEAL-RENEW-001"
                    )
                }
            } else {
                shouldPostRenewalCompleted = true
                if batchRefreshSession?.items.contains(where: { $0.state == .awaitingSealConfirmation }) == true {
                    awaitingSelfReplacement = true
                    // 不能让旧进程关闭并清掉载荷。Seal 的结果只能由下一次启动中
                    // `SelfAppRegistrar` 读真实运行包身份后结算。
                    batchRefreshSession?.status = .preparingSealUpdate
                    await persistPendingBatchResult(forceSealAwaiting: true)
                } else {
                    batchRefreshSession?.status = .completed(result)
                    // 非自替换（含 Seal 走 profile-only、只换描述文件没换进程）已拿到终态，
                    // 照样持久化。快捷指令在后台跑完这一轮后进程很可能被系统回收；只留在
                    // 内存里的话，下次进 Seal 就恢复不出「续签成功」抽屉
                    //（2026-09-29 真机反馈「通知成功了、进 App 抽屉却有延迟」）。
                    let persisted = await persistPendingBatchResult(forceSealAwaiting: false)
                    if persisted, wasBackgroundTriggered, result.awaitingConfirmation == 0,
                       let session = batchRefreshSession {
                        do {
                            try await renewalCoordinator.acknowledgeShortcutResult(
                                roundID: session.resumedShortcutRoundID ?? session.id
                            )
                        } catch {
                            try? await logStore?.append(category: .renewal, level: .warning,
                                message: "续签结果已保存，但暂未能清理本轮已完成队列。",
                                code: "SEAL-RENEW-QUEUE-005")
                        }
                    }
                }
                // 续签完成清理图片解码缓存，释放续签过程中积累的内存
                clearDecodedIconCache()
                // 深度清理：URLSession 缓存、临时文件
                URLCache.shared.removeAllCachedResponses()
                // 记录缓存状态用于诊断内存增长
                let iconDataCount = iconData.count
                let iconDataBytes = iconData.values.reduce(0) { $0 + $1.count }
                let cacheOrderCount = decodedIconOrder.count
                try? await logStore?.append(
                    category: .system,
                    level: .info,
                    message: "续签完成缓存状态：iconData \(iconDataCount)项/\(iconDataBytes/1024)KB，解码缓存 \(cacheOrderCount)项",
                    code: "SEAL-MEM-001"
                )
                // 续签完成立即强制镜像日志到 Documents，跳过 30 秒节流，
                // 让用户进日志页立马能看到本轮日志。
                // 必须 await：日志页收到 .sealRenewalCompleted 后直接读文件，
                // fire-and-forget 会造成"刷新了但读到旧文件"的竞态。
                // 注意顺序：必须放在所有 append 之后，否则本轮最后几条
                // （含上面的 SEAL-MEM-001）要等下个 30 秒窗口才落盘。
                await logStore?.forceMirrorToDocuments()
                // 续签后立即重排通知（用新到期时间），并刷新状态，避免提醒时间滞后
                // 同时刷新内存中的应用列表，让已安装页立即显示新日期
                // 两阶段提交：重排完成后再发 .sealRenewalCompleted，观察者读到的是新状态，不用睡2秒碰运气
                await notifyBackgroundRenewalIfNeeded(
                    wasBackgroundTriggered: wasBackgroundTriggered,
                    result: result, activityID: activityID
                )
                await self.rescheduleNotificationsAfterRenewal()
                // 轮次总结已由 RenewalCoordinator 写入 SEAL-RENEW-ROUND
                //（人话层：每 App 结果+耗时、本轮总耗时、成功/失败数），
                // 这里不再重复写 SEAL-RENEW-009，避免一轮两条总结。
                await cleanTemporaryFilesIfNeeded()
            }
            await load(force: true)
        } catch is CancellationError {
            if !isBatchCancellationDismissing { batchRefreshSession = nil }
            await load(force: true)
            // 取消**刻意不发通知**：这条路径只可能是本轮任务被取消（App 被收走 / 用户离开），
            // 不是「试过了没成」，弹一条失败通知会误导。
        } catch let failure as ImportFailure {
            batchRefreshSession?.status = .failed(failure)
            // 🔴 整轮抛错是**最大的静默口子**（2026-09-28 挖出）：原来只写进
            //    `batchRefreshSession.status`，而快捷指令那一轮根本没有界面 ⇒ 用户
            //    什么都收不到。逐项 `failed` 计数覆盖不到这里（整轮没产出 result）。
            if wasBackgroundTriggered {
                await notifyBackgroundRenewalSkipped(.roundFailed(title: failure.title))
            }
        } catch {
            let failure = FailureClassifier.classify(
                error,
                operation: .batchRenew,
                origin: .signing
            )
            batchRefreshSession?.status = .failed(failure)
            try? await logStore?.append(
                category: .renewal,
                level: .error,
                message: "批量续签整轮未能完成：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: failure.code
            )
            if wasBackgroundTriggered {
                await notifyBackgroundRenewalSkipped(.roundFailed(title: failure.title))
            }
        }
        if wasBackgroundTriggered {
            // 旧进程的安装阶段绝不能遗留给新进程显示；最终结果已在上面持久化。
            batchRefreshSession = nil
        }
        if Task.isCancelled {
            if awaitingSelfReplacement { pendingBatchRestart = nil }
            if !isBatchCancellationDismissing { batchRefreshSession = nil }
        }
        // The caller owns this round's result even if the foreground sheet is dismissed.
        if wasBackgroundTriggered, let activityID,
           waitingWiFiShortcut?.roundID.uuidString == activityID {
            waitingWiFiShortcut?.result = shortcutResult
            waitingWiFiShortcut?.events.finish()
        }
        batchRefreshTask = nil
        isBackgroundBatchRefresh = false
        if shouldPostRenewalCompleted {
            // 结果载荷和后台运行状态都已结算，前台现在可以安全恢复结果抽屉。
            NotificationCenter.default.post(name: .sealRenewalCompleted, object: nil)
        }
        if wasBackgroundTriggered, signingTask == nil {
            refreshBackgroundWorkActivity()
        }
        startQueuedBatchRestartIfReady()
    }

    /// 读一次并清位。**在 `runBatchRefresh` 入口处调用**（拿到 `result` 之前）——
    /// 本轮有三条不产生 `result` 的出口（协调器缺失、抢不到锁、整轮抛错），
    /// 只在成功路径清位会让标记跨轮存活，害得之后的手动续签误发通知。
    private func consumeBackgroundTriggerFlag() -> Bool {
        let requested = backgroundTriggerRequested
        backgroundTriggerRequested = false
        return requested
    }

    /// 续签后重排通知：await 完成后才返回，调用方发 .sealRenewalCompleted 时状态已是新的。
    /// 两阶段提交的一部分：消除 fire-and-forget + 睡2秒的竞态。
    private func rescheduleNotificationsAfterRenewal() async {
        await self.load(force: true)
        let hasScheduler = self.notificationScheduler != nil
        let hasPrefs = self.notificationPreferences != nil
        let hasStore = self.appStore != nil
        try? await self.logStore?.append(
            category: .system,
            level: .info,
            message: "[SEAL-NOTIF-DBG] 续签后重排通知：scheduler=\(hasScheduler), prefs=\(hasPrefs), store=\(hasStore)"
        )
        if let scheduler = self.notificationScheduler,
           let prefs = self.notificationPreferences,
           let store = self.appStore {
            let apps = (try? await store.fetchAll()) ?? []
            try? await self.logStore?.append(
                category: .system,
                level: .info,
                message: "[SEAL-NOTIF-DBG] 重排通知：apps=\(apps.count), enabled=\(prefs.isEnabled)"
            )
            do {
                try await scheduler.reschedule(apps: apps, enabled: prefs.isEnabled, leadHours: prefs.leadHours)
                try? await self.logStore?.append(
                    category: .system,
                    level: .info,
                    message: "[SEAL-NOTIF-DBG] 重排通知成功"
                )
            } catch {
                try? await self.logStore?.append(
                    category: .system,
                    level: .error,
                    message: "[SEAL-NOTIF-DBG] 重排通知失败：\(error.localizedDescription)"
                )
            }
        }
    }

    /// 快捷指令后台续签结束后的**系统通知**（成功、部分失败、全失败都走这里）。
    ///
    /// 🔴 只有快捷指令点火的那一轮会走到这里（`wasBackgroundTriggered` 来自
    /// `refreshAllFromBackgroundTrigger()` 置的请求级标记）；Seal 内手动「续签全部」
    /// 永远是 `false`，用户明确要求手动续签不发通知。
    ///
    /// 判据与文案在 `BackgroundRenewalNotificationResult`（纯类型、可单测）；
    /// 没权限时只留日志、不去要权限（原因见 `BackgroundRenewalNotifier`）。
    private func notifyBackgroundRenewalIfNeeded(
        wasBackgroundTriggered: Bool,
        result: BatchRefreshResult,
        roundID: UUID? = nil,
        activityID: String? = nil
    ) async {
        guard wasBackgroundTriggered else { return }
        if let activityID {
            await ShortcutRenewalActivity.finish(activityID, result: result)
        }
        guard let backgroundRenewalNotifier else { return }
        let delivery = await backgroundRenewalNotifier.post(
            BackgroundRenewalNotificationResult(
                total: result.total,
                succeeded: result.succeeded,
                failed: result.failed,
                needsAction: result.needsAction,
                awaitingConfirmation: result.awaitingConfirmation
            ),
            roundID: roundID ?? batchRefreshSession?.id
        )
        // 无论发没发都留痕：真机上「用户说没收到通知」与「其实没给权限」必须能分辨。
        try? await logStore?.append(
            category: .renewal,
            level: delivery == .delivered ? .info : .warning,
            message: "快捷指令后台续签通知：\(Self.describeNotificationDelivery(delivery))",
            code: "SEAL-BACKGROUND-015"
        )
    }

    /// 本轮**根本没跑起来**时的通知（让位给非续签操作 / 等锁超时 / 整轮抛错）。
    ///
    /// 🔴 三种情形都**不会自动补上**，而快捷指令那一轮没有界面 ⇒ 不发就是静默丢失。
    /// 让位给「签名/续签」的那一档刻意不走这里（那一轮自己会给出结论）。
    private func notifyBackgroundRenewalSkipped(
        _ reason: BackgroundRenewalSkippedNotice.Reason
    ) async {
        let failure: ImportFailure
        switch reason {
        case .blockedByOtherOperation(let blocker):
            failure = ImportFailure(
                title: "续签未执行",
                reason: "\(blocker)正占用设备通道，本轮没有续签。",
                recovery: "稍后重跑一次快捷指令即可。",
                code: "SEAL-BACKGROUND-014"
            )
        case .roundFailed(let title):
            if case .failed(let storedFailure)? = batchRefreshSession?.status {
                failure = storedFailure
            } else {
                failure = ImportFailure(
                    title: title,
                    reason: "本轮续签未能完成。打开 Seal 查看日志并按提示处理。",
                    recovery: "打开 Seal 查看日志中的失败详情后重试。",
                    code: "SEAL-RENEW-500"
                )
            }
        }
        let roundID: UUID
        if case .roundFailed = reason,
           case .failed? = batchRefreshSession?.status,
           let batchRefreshSession {
            roundID = batchRefreshSession.id
        } else {
            roundID = UUID()
        }
        await persistPendingBackgroundBatchFailure(failure, roundID: roundID)
        await writeShortcutRenewalSummary(source: .shortcut, startedAt: Date(), items: [
            .init(appName: "快捷指令续签", outcome: .failed, duration: 0, profileExpirationDate: nil,
                  failureCode: failure.code, failureReason: failure.reason, failureRecovery: failure.recovery)
        ])
        guard let backgroundRenewalNotifier else { return }
        let delivery = await backgroundRenewalNotifier.post(
            BackgroundRenewalSkippedNotice(reason: reason),
            roundID: roundID
        )
        try? await logStore?.append(
            category: .renewal,
            level: delivery == .delivered ? .info : .warning,
            message: "快捷指令后台续签通知（未执行/整轮失败）："
                + "\(Self.describeNotificationDelivery(delivery))",
            code: "SEAL-BACKGROUND-016"
        )
    }

    /// 整轮失败或被其他操作占用时也保存可恢复的结果抽屉内容。
    /// 固定通知只保留最新一轮，因此持久化结果和通知使用同一个 roundID。
    private func persistPendingBackgroundBatchFailure(_ failure: ImportFailure, roundID: UUID) async {
        var payload: [String: Any] = [
            PendingBatchResultPayload.Key.roundID: roundID.uuidString,
            "succeeded": 0,
            "failed": 0,
            "total": 0,
            "timestamp": Date().timeIntervalSince1970,
            "items": [[String: Any]](),
            PendingBatchResultPayload.Key.failure: [
                "title": failure.title,
                "reason": failure.reason,
                "recovery": failure.recovery,
                "code": failure.code
            ]
        ]
        if let data = try? JSONEncoder().encode(failure) {
            payload[PendingBatchResultPayload.Key.failure] = data.base64EncodedString()
        }
        _ = await savePendingBatchResult(payload)
    }

    private static func describeNotificationDelivery(
        _ delivery: BackgroundRenewalNotificationDelivery
    ) -> String {
        switch delivery {
        case .delivered:
            return "已发出"
        case .skippedNothingToRenew:
            return "本轮没有需要续签的项，按规则不发"
        case .skippedNotAuthorized:
            return "用户未开启 Seal 的通知权限，未发出"
        case .failed(let detail):
            return "投递失败：\(detail)"
        }
    }

    private func consumeBatchEvent(_ event: BatchRefreshEvent) async {
        guard batchRefreshSession != nil else { return }
        switch event {
        case .prepared(let apps):
            batchRefreshSession?.items = apps.map {
                BatchRefreshSession.Item(id: $0.id, name: $0.displayName, isSeal: $0.isSeal, state: .waiting)
            }
            batchRefreshSession?.total = apps.count
        case .resumedShortcut(let roundID, let completed):
            batchRefreshSession?.resumedShortcutRoundID = roundID
            batchRefreshSession?.items.insert(contentsOf: completed, at: 0)
            batchRefreshSession?.succeeded = completed.count
        case .addedCertificateRecovery(let app):
            batchRefreshSession?.items.append(.init(id: app.id, name: app.displayName, isSeal: true, state: .waiting))
            batchRefreshSession?.total += 1
        case .started(let total):
            batchRefreshSession?.total = total
            batchRefreshSession?.status = .running
        case .appInstallProgress(let index, let total, let app, let progress):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.recordInstallProgress(progress)
        case .appWorkUnits(_, _, _, let units):
            // 阶段内部的可数进度：只喂底部轨道，**不动阶段、不动任何计数**。
            // index / app 这里用不上（会话已按 .appProgress 对齐到当前项），
            // 采信与丢弃都集中在 `recordWorkUnits` 里。
            batchRefreshSession?.recordWorkUnits(units)
        case .appRenewalExecutionPath(let index, let total, let app, let path):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.currentRenewalExecutionPath = path
        case .appAwaitingInstallationConfirmation(let index, let total, let app, let attemptID):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.currentInstallProgress = nil
            batchRefreshSession?.installStartedAt = nil
            updateBatchItem(appID: app.id, name: app.displayName,
                            isSeal: app.isSeal, state: .awaitingInstallationConfirmation,
                            installAttemptID: attemptID)
        case .appAwaitingSealConfirmation(let index, let total, let app):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.currentInstallProgress = nil
            batchRefreshSession?.installStartedAt = nil
            batchRefreshSession?.status = .preparingSealUpdate
            updateBatchItem(
                appID: app.id,
                name: app.displayName,
                isSeal: true,
                state: .awaitingSealConfirmation
            )
        case .appProgress(let index, let total, let app, let stage):
            if batchRefreshSession?.currentIndex != index {
                batchRefreshSession?.currentRenewalExecutionPath = nil
            }
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            // 阶段推进集中走 advanceStage：它同时负责安装起点计时与上传进度的清理，
            // 避免「上一项的 87% / 已等待」泄漏到下一项。
            // 它返回的 `Tick` 同时是「是否首次进入该阶段」的判据 —— 下面触发「回主页」要用。
            // `?? .clear` 只是让类型确定下来；函数开头的 `guard batchRefreshSession != nil`
            // 已经保证这里拿得到真实的 `Tick`。
            let enteringStage = batchRefreshSession?.currentStage != stage
            let tick = batchRefreshSession?.advanceStage(stage) ?? .clear
            let itemState: BatchRefreshSession.Item.State = app.isSeal && (stage == .pushing || stage == .installing) ? .preparingSealUpdate : .running
            if app.isSeal && (stage == .pushing || stage == .installing) {
                batchRefreshSession?.status = .preparingSealUpdate
                let sessionID = batchRefreshSession?.id
                if enteringStage {
                    await persistPendingBatchResult(forceSealAwaiting: true)
                    guard !Task.isCancelled, batchRefreshSession?.id == sessionID else { return }
                }
                // 批量续签 Seal：进入 .installing（上传完成）后同样自动回主页触发 iOS 替换，
                // 与单签 SigningProgressView 行为一致。Seal 自续签必然替换运行中的自己，
                // 进程会被新包终止，其后排队的续签项会一并中断（与手按 Home 相同）。
                //
                // `.restart` 闸门：`.installing` 会被**重复推送**，不设闸门就会排出多个
                // 「回主页」任务。这种重复本身是良性的（第一个任务转场后进程被挂起，后续
                // 任务不会执行；转场失败时第一个 `exit(0)` 已结束进程），但**每个任务都会
                // 写一遍「上传完成 / 触发转场」日志**，把真机排查最关键的那段时序信息淹没。
                // 单签那条链路本来就用同一个闸门，这里与它对齐。
                if stage == .installing, tick == .restart {
                    SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore) { [weak self] in
                    await self?.restoreCellularAfterInstallation()
                }
                }
            } else {
                batchRefreshSession?.status = .running
            }
            updateBatchItem(appID: app.id, name: app.displayName, isSeal: app.isSeal, state: itemState, stage: stage)
        case .appSucceeded(let index, let total, let app):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.currentInstallProgress = nil
            batchRefreshSession?.installStartedAt = nil
            batchRefreshSession?.succeeded += 1
            updateBatchItem(appID: app.id, name: app.displayName, isSeal: app.isSeal, state: .completed)
            Task { [weak self] in
                await self?.recordSigningHistory(
                    app: app,
                    action: .renew,
                    result: .success,
                    attemptedBundleIdentifier: app.preferredBundleIdentifier ?? app.mappedBundleIdentifier,
                    finalSignedBundleIdentifier: app.mappedBundleIdentifier,
                    lifecycleStatus: .active
                )
            }
        case .appFailed(let index, let total, let app, let accountID, let failure):
            batchRefreshSession?.currentIndex = index
            batchRefreshSession?.total = total
            batchRefreshSession?.currentAppName = app.displayName
            batchRefreshSession?.currentInstallProgress = nil
            batchRefreshSession?.installStartedAt = nil
            // 「本轮未执行」不是失败：它根本没被尝试过，下一步动作也不同（去补前置条件，
            // 不是重试）。复用失败事件只是为了让它在列表里可见，计数与状态都必须分开，
            // 否则用户会以为「重试就能好」，而真实原因是缺账号。
            let isNeedsAction = failure.code == RenewalCoordinator.requiresActionCode
            if isNeedsAction == false {
                batchRefreshSession?.failed += 1
            }
            if isBackgroundBatchRefresh == false,
               batchCertificateRecovery == nil,
               let accountID,
               CertificateRequestFailurePolicy.recoveryEligibleCodes.contains(failure.code) {
                batchCertificateRecovery = BatchCertificateRecovery(
                    appID: app.id,
                    accountID: accountID,
                    isSeal: app.isSeal
                )
            }
            updateBatchItem(
                appID: app.id,
                name: app.displayName,
                isSeal: app.isSeal,
                state: isNeedsAction ? .waiting : .failed,
                failure: failure
            )
            Task { [weak self] in
                await self?.recordSigningHistory(
                    app: app,
                    action: .renew,
                    result: .failed,
                    attemptedBundleIdentifier: app.preferredBundleIdentifier ?? app.mappedBundleIdentifier,
                    lifecycleStatus: app.belongsInInstalledList ? .active : .unknown,
                    failure: failure
                )
            }
        }
    }

    private func updateBatchItem(
        appID: UUID,
        name: String,
        isSeal: Bool,
        state: BatchRefreshSession.Item.State,
        stage: SigningStage? = nil,
        installAttemptID: UUID? = nil,
        failure: ImportFailure? = nil
    ) {
        guard batchRefreshSession != nil else { return }
        if let index = batchRefreshSession?.items.firstIndex(where: { $0.id == appID }) {
            batchRefreshSession?.items[index].name = name
            batchRefreshSession?.items[index].isSeal = isSeal
            batchRefreshSession?.items[index].state = state
            batchRefreshSession?.items[index].stage = stage
            batchRefreshSession?.items[index].installAttemptID = installAttemptID
            batchRefreshSession?.items[index].failure = failure
        } else {
            batchRefreshSession?.items.append(.init(
                id: appID, name: name, isSeal: isSeal, state: state, stage: stage,
                installAttemptID: installAttemptID, failure: failure
            ))
        }
    }

    /// 把当前批量续签结果持久化到载荷，供下次启动恢复结果抽屉。
    ///
    /// - Parameter forceSealAwaiting: 是否把 Seal 项写成 `awaitingSealConfirmation`。
    ///   只有「Seal 覆盖安装已提交、等待新进程核验运行包身份」时才该传 `true`；
    ///   其余（没有 Seal，或 Seal 走 profile-only、只换描述文件没换进程）都已拿到终态，
    ///   必须传 `false` —— 否则载荷会把一个其实已经成功的 Seal 记成「等待核验」，
    ///   下次启动非但恢复不出成功，还会误标成「结果未知」。
    @discardableResult
    private func persistPendingBatchResult(
        forceSealAwaiting: Bool, session suppliedSession: BatchRefreshSession? = nil, completedAt: Date = Date()
    ) async -> Bool {
        guard let session = suppliedSession ?? batchRefreshSession else {
            Task { try? await logStore?.append(category: .renewal, level: .warning, message: "批量续签结果未能持久化：当前没有进行中的会话", code: "SEAL-RENEW-022") }
            return false
        }
        let itemPayload = session.items.map { item -> [String: Any] in
            let persistedState: String
            if item.isSeal && forceSealAwaiting {
                persistedState = BatchRefreshSession.Item.State.awaitingSealConfirmation.storageValue
            } else if case .waiting = item.state {
                // In a terminal result, waiting means the app was deliberately not
                // attempted (for example, no usable Apple ID), not an unfinished task.
                persistedState = "needsAction"
            } else {
                persistedState = item.state.storageValue
            }
            var payload: [String: Any] = [
                "id": item.id.uuidString,
                "name": item.name,
                "isSeal": item.isSeal,
                "state": persistedState
            ]
            if let attemptID = item.installAttemptID {
                payload["installAttemptID"] = attemptID.uuidString
            }
            if let failure = item.failure, SigningDeviceRecovery(failure) != nil,
               let data = try? JSONEncoder().encode(failure) {
                payload[PendingBatchResultPayload.Key.failure] = data.base64EncodedString()
            }
            return payload
        }
        let succeeded = itemPayload.filter { ($0["state"] as? String) == "completed" }.count
        let payload: [String: Any] = [
            PendingBatchResultPayload.Key.roundID: (session.resumedShortcutRoundID ?? session.id).uuidString,
            "succeeded": succeeded,
            "failed": session.failed,
            "total": session.total,
            "timestamp": completedAt.timeIntervalSince1970,
            "items": itemPayload
        ]
        guard await savePendingBatchResult(payload) else { return false }
        let sealWaiting = forceSealAwaiting || session.items.contains { $0.isSeal && $0.state == .awaitingSealConfirmation }
        let sealNote = sealWaiting ? "Seal 等待新进程核验" : "Seal 无待核验项"
        Task { try? await logStore?.append(category: .renewal, level: .info, message: "批量续签结果已持久化（共 \(session.total)，成功 \(succeeded)，失败 \(session.failed)，\(sealNote)，明细 \(itemPayload.count) 项）", code: "SEAL-RENEW-023") }
        return true
    }

    private var pendingBatchResultPayload: [String: Any]?
    private var pendingBatchResultRevision = 0
    private var pendingBatchResultClearTask: Task<Void, Never>?

    func reloadPendingBatchResult() async {
        let revision = pendingBatchResultRevision
        await pendingBatchResultClearTask?.value
        let snapshot = await PendingBatchResultStore.shared.load()
        guard pendingBatchResultRevision == revision else { return }
        pendingBatchResultPayload = snapshot?.payload
    }

    private func loadPendingBatchResultPayload() -> [String: Any]? {
        pendingBatchResultPayload
    }

    private func savePendingBatchResult(_ payload: [String: Any]) async -> Bool {
        await pendingBatchResultClearTask?.value
        pendingBatchResultRevision &+= 1
        let revision = pendingBatchResultRevision
        do {
            try await PendingBatchResultStore.shared.save(PendingBatchResultSnapshot(payload: payload))
            if revision == pendingBatchResultRevision {
                pendingBatchResultPayload = payload
            }
            return true
        } catch {
            try? await logStore?.append(category: .renewal, level: .warning,
                message: "批量续签结果未能写入：\((error as NSError).domain)/\((error as NSError).code)",
                code: "SEAL-RENEW-022")
            return false
        }
    }

    /// 恢复「批量续签结果」。
    ///
    /// ⚠️ **这里刻意不写轮询日志。** 本函数由 `load()` 每 ~9 秒调用一次，而
    /// 本次启动是否已经把「待恢复的批量续签结果」装进会话。
    ///
    /// 021 的判据是「**确实有待恢复的数据、却被跳过**」—— 那才是「结果丢了」的征兆。
    /// 但「已经恢复进会话」不是跳过：载荷要等抽屉关闭（`dismissBatchRefresh`）才清，
    /// 这中间每次 `load()` 轮询都会看到「载荷还在 + 会话开着」，于是**反复报同一条警告**
    /// （2026-09-17 真机实测）。用这个标志把「已恢复」与「真被跳过」分开。
    private var hasRestoredPendingBatchResult = false
    /// 已装入抽屉的持久化载荷指纹。新进程自替换结算会改写同一份载荷；没有这层比较，
    /// 界面若恰好先读到旧的 awaiting 状态，就会永久显示过期的等待计数。
    private var restoredPendingBatchResultFingerprint: String?
    private var pendingBatchResultRecheckTask: Task<Void, Never>?

    /// 把上一轮持久化的批量续签结果装回会话 —— 但只有拿到呈现授权时才真装。
    ///
    /// 无授权调用（`load()` 轮询、队列恢复、复查）走 `BatchResultRestorePolicy`
    /// 的登记路线：只置 `hasPendingBatchResultAwaitingPresentation`，等呈现层
    /// 在前台就绪后经 `presentSettledBackgroundBatchResultIfNeeded` 授权恢复。
    ///
    /// 见 `AppsViewModel` 顶部关于「没有成功日志 ≠ 没成功」的说明：
    /// 这条路径是「Seal 自替换把自己杀掉」之后，用户还能看到结果**唯一**的途径。
    /// 「没有待恢复的数据」与「当前有会话在进行」都是**正常路径**。
    /// 2026-09-17 真机日志实测：原先这两条轮询日志占了全部日志的 **30%**（73/244 行），
    /// 把真实信号挤出了只保留 1000 条的环形缓冲。
    /// 唯一值得留痕的是「**确实有待恢复的数据、却被跳过**」—— 那才是「结果丢了」的征兆。
    private func restorePendingBatchResultIfNeeded(replacingRestoredSession: Bool = false) {
        guard isBackgroundBatchRefresh == false else { return }
        let pendingPayload = loadPendingBatchResultPayload()
        let pendingFingerprint = pendingPayload.flatMap(PendingBatchResultPayload.restorationFingerprint(from:))
        let canReplaceRestoredSession = replacingRestoredSession
            && hasRestoredPendingBatchResult
            && batchRefreshTask == nil
        let hasUpdatedRestoredPayload = hasRestoredPendingBatchResult
            && pendingFingerprint != restoredPendingBatchResultFingerprint
            && batchRefreshTask == nil
        guard batchRefreshSession == nil || canReplaceRestoredSession || hasUpdatedRestoredPayload,
              batchRefreshTask == nil else {
            if pendingPayload != nil, hasRestoredPendingBatchResult == false {
                Task { try? await logStore?.append(category: .renewal, level: .warning, message: "待恢复的批量续签结果被跳过：当前有进行中的会话或结果抽屉仍开着", code: "SEAL-RENEW-021") }
            }
            return
        }
        guard let payload = pendingPayload else { return }
        // ── 呈现解耦（log-47 冷启动死锁修复）──
        // 未经呈现层授权的调用（后台进程里的 load、启动队列恢复、复查轮询）
        // 只登记待呈现：不动会话、不置呈现标志、不写 024。否则结果会在没有
        // 呈现层的进程里被「恢复消费」，进前台后抽屉不弹、列表又被待呈现
        // 优先逻辑吞掉点按。已呈现会话的载荷更新是唯一例外（原地更新内容）。
        let restoreRoute = BatchResultRestorePolicy.route(
            hasPayload: true,
            presentationAuthorized: batchResultPresentationAuthorized,
            hasPresentedSession: hasRestoredPendingBatchResult,
            payloadFingerprintChanged: pendingFingerprint != restoredPendingBatchResultFingerprint,
            hasActiveBatchTask: batchRefreshTask != nil,
            hasLiveUnrestoredSession: batchRefreshSession != nil && hasRestoredPendingBatchResult == false
        )
        switch restoreRoute {
        case .registerAwaitingPresentation:
            registerPendingBatchResultAwaitingPresentation(
                payload: payload,
                fingerprint: pendingFingerprint
            )
            return
        case .ignore:
            return
        case .restoreForPresentation, .updatePresentedSession:
            break
        }
        let result = PendingBatchResultPayload.restoredResult(from: payload)
        // 载荷结算后必须保留同一张抽屉的身份。换 UUID 会让 SwiftUI 认为旧 sheet
        // 已结束、需要再展示一张新 sheet，造成“先闪一下等待核验、再弹已更新”。
        var restored = BatchRefreshSession(
            id: PendingBatchResultPayload.roundID(in: payload)
                ?? batchRefreshSession?.id
                ?? UUID()
        )
        // 旧持久化载荷没有 needsAction 字段，但计数不变量 `成功+失败+未执行 == 总数` 成立，
        // 因此第三个桶可以直接由差值还原（旧载荷的差值本来就是「未完成」）。
        let restoredFailure = PendingBatchResultPayload.failure(from: payload)
        if let restoredFailure {
            restored.status = .failed(restoredFailure)
        } else {
            restored.status = .completed(result)
        }
        restored.currentIndex = result.total
        restored.total = result.total
        if restoredFailure == nil,
           let itemPayload = payload["items"] as? [[String: Any]] {
            restored.items = itemPayload.compactMap { item in
                guard let idString = item["id"] as? String,
                      let id = UUID(uuidString: idString),
                      let name = item["name"] as? String else { return nil }
                let isSeal = item["isSeal"] as? Bool ?? false
                let state = BatchRefreshSession.Item.State(storageValue: item["state"] as? String)
                return BatchRefreshSession.Item(
                    id: id, name: name, isSeal: isSeal, state: state,
                    installAttemptID: (item["installAttemptID"] as? String).flatMap(UUID.init(uuidString:)),
                    failure: PendingBatchResultPayload.failure(from: item)
                )
            }
        }
        batchRefreshSession = restored
        isBatchRefreshSheetPresented = true
        hasPendingBatchResultAwaitingPresentation = false
        hasRestoredPendingBatchResult = true
        restoredPendingBatchResultFingerprint = pendingFingerprint
        schedulePendingBatchResultRecheckIfNeeded(result)
        Task { try? await logStore?.append(category: .renewal, level: .info, message: "批量续签结果已从持久化载荷恢复（共 \(result.total)，成功 \(result.succeeded)，失败 \(result.failed)，等待 Seal 核验 \(result.awaitingConfirmation)，明细 \(restored.items.count) 项）", code: "SEAL-RENEW-024") }
    }

    /// 快捷指令完成后，用户从系统通知回到 Seal 时应立即看到已经结算的结果。
    ///
    /// 这一步不依赖应用列表、设备探测或维护作业。若 Seal 自替换仍待新进程
    /// 对账，保留启动流程的原有顺序，绝不提前显示成功。
    func hasSettledBackgroundBatchResultReadyForPresentation(roundID: UUID? = nil) -> Bool {
        // 快捷指令尚在运行时不展示半成品；通知只会在它结算后发出。
        guard isBackgroundBatchRefresh == false else { return false }
        guard let payload = loadPendingBatchResultPayload(),
              PendingBatchResultPayload.isReadyForImmediatePresentation(payload) else {
            return false
        }
        if let roundID,
           PendingBatchResultPayload.roundID(in: payload) != roundID {
            return false
        }
        return true
    }

    @discardableResult
    func presentSettledBackgroundBatchResultIfNeeded(roundID: UUID? = nil) -> Bool {
        guard hasSettledBackgroundBatchResultReadyForPresentation(roundID: roundID) else { return false }
        // 呈现层（宿主已就绪且 App active）显式授权这一次恢复真正呈现。
        // 返回值必须诚实：恢复被现场会话挡住时返回 false，呈现层保留待呈现
        // 请求重试 —— 旧实现直接回读呈现标志，后台进程预置的 true 会被误报
        // 成「已呈现」，正是冷启动列表点不动死锁的一环。
        batchResultPresentationAuthorized = true
        defer { batchResultPresentationAuthorized = false }
        restorePendingBatchResultIfNeeded()
        let didRestore = isBatchRefreshSheetPresented
            && hasRestoredPendingBatchResult
            && batchRefreshSession != nil
        if didRestore {
            noteBackgroundRenewalResultPresentation("后台续签结果已恢复，等待应用页提交抽屉")
        }
        return didRestore
    }

    func noteBackgroundRenewalResultPresentation(_ message: String) {
        Task {
            try? await logStore?.append(
                category: .renewal,
                level: .info,
                message: "[SEAL-RENEW-032] \(message)",
                code: "SEAL-RENEW-032"
            )
        }
    }

    /// 把持久化载荷登记为「待呈现」—— 恢复与呈现解耦后的唯一非呈现入口。
    ///
    /// 只记标记与指纹，绝不动 `batchRefreshSession` / `isBatchRefreshSheetPresented`、
    /// 绝不写 SEAL-RENEW-024。载荷本身也不清：消费（清除）只发生在用户关闭
    /// 结果抽屉时（`dismissBatchRefresh` → `clearPendingBatchResult`）。
    ///
    /// 已登记的载荷若在本进程内被结算改写（指纹变化）且变得可立即呈现，
    /// 用呈现层已经在监听的 `.sealRenewalCompleted` 路由提醒它再 flush 一次；
    /// 仍在等 Seal 核验的载荷则安排登记侧复查，盯着指纹变化。
    private func registerPendingBatchResultAwaitingPresentation(
        payload: [String: Any],
        fingerprint: String?
    ) {
        let wasAwaitingPresentation = hasPendingBatchResultAwaitingPresentation
        let fingerprintChanged = fingerprint != registeredPendingBatchResultFingerprint
        registeredPendingBatchResultFingerprint = fingerprint
        hasPendingBatchResultAwaitingPresentation = true
        if wasAwaitingPresentation,
           fingerprintChanged,
           PendingBatchResultPayload.isReadyForImmediatePresentation(payload) {
            NotificationCenter.default.post(name: .sealRenewalCompleted, object: nil)
            return
        }
        if PendingBatchResultPayload.restoredResult(from: payload).awaitingConfirmation > 0 {
            schedulePendingBatchResultRegistrationRecheckIfNeeded()
        }
    }

    /// 登记侧复查：等 Seal 核验的载荷在本进程内被结算改写后，指纹变化会让
    /// `registerPendingBatchResultAwaitingPresentation` 发出呈现提醒。
    /// 没有会话可查，只能盯载荷本身；载荷消失或不再等待核验即停。
    private func schedulePendingBatchResultRegistrationRecheckIfNeeded() {
        guard pendingBatchResultRegistrationRecheckTask == nil else { return }
        pendingBatchResultRegistrationRecheckTask = Task { [weak self] in
            defer { self?.pendingBatchResultRegistrationRecheckTask = nil }
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(500))
                guard Task.isCancelled == false,
                      let self,
                      self.hasPendingBatchResultAwaitingPresentation else { return }
                await self.reloadPendingBatchResult()
                guard !Task.isCancelled,
                      let payload = self.loadPendingBatchResultPayload() else { return }
                self.registerPendingBatchResultAwaitingPresentation(
                    payload: payload,
                    fingerprint: PendingBatchResultPayload.restorationFingerprint(from: payload)
                )
                guard PendingBatchResultPayload.restoredResult(from: payload).awaitingConfirmation > 0
                else { return }
            }
        }
    }

    private func schedulePendingBatchResultRecheckIfNeeded(_ result: BatchRefreshResult) {
        guard result.awaitingConfirmation > 0, pendingBatchResultRecheckTask == nil else { return }
        pendingBatchResultRecheckTask = Task { [weak self] in
            defer { self?.pendingBatchResultRecheckTask = nil }
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(500))
                guard Task.isCancelled == false else { return }
                await self?.reloadPendingBatchResult()
                guard !Task.isCancelled else { return }
                self?.restorePendingBatchResultIfNeeded()
                guard case .completed(let updated)? = self?.batchRefreshSession?.status,
                      updated.awaitingConfirmation > 0 else { return }
            }
        }
    }

    private func clearPendingBatchResult(roundID: UUID) {
        pendingBatchResultRecheckTask?.cancel()
        pendingBatchResultRecheckTask = nil
        pendingBatchResultRegistrationRecheckTask?.cancel()
        pendingBatchResultRegistrationRecheckTask = nil
        hasPendingBatchResultAwaitingPresentation = false
        registeredPendingBatchResultFingerprint = nil
        hasRestoredPendingBatchResult = false
        restoredPendingBatchResultFingerprint = nil
        pendingBatchResultRevision &+= 1
        if pendingBatchResultPayload.flatMap(PendingBatchResultPayload.roundID(in:)) == roundID {
            pendingBatchResultPayload = nil
        }
        let previous = pendingBatchResultClearTask
        pendingBatchResultClearTask = Task { [logStore] in
            await previous?.value
            do {
                try await PendingBatchResultStore.shared.clear(roundID: roundID)
            } catch {
                try? await logStore?.append(category: .renewal, level: .warning,
                    message: "未能清理已关闭的批量续签结果：\((error as NSError).domain)/\((error as NSError).code)",
                    code: "SEAL-RENEW-022")
            }
        }
    }

    private func startSigning(
        app: AppRecord,
        account: AppleAccountRecord,
        requestedBundleIdentifier: String? = nil,
        completionMode: SigningCompletionMode = .signAndInstall,
        requiresFullReinstall: Bool = false
    ) {
        guard signingCoordinator != nil else { return }
        guard signingTask == nil else {
            // 不再静默丢弃（2026-09-27）：理由与文案见 `operationInProgressFailure`。
            alertFailure = Self.operationInProgressFailure(blockedBy: activeOperationDescription)
            return
        }
        // 用户手动发起了新签名 ⇒ 之前存下的「待自动续跑」作废，
        // 否则日后任意一次账号验证成功都会把那次旧签名莫名其妙跑起来。
        pendingReauthenticationSigning = nil
        let selectedCertificateSerialNumber: String?
        if app.belongsInInstalledList {
            selectedCertificateSerialNumber = nil
        } else {
            selectedCertificateSerialNumber = try? SigningCertificateSelectionPolicy
                .resolvedSerialNumber(
                    for: app,
                    account: account,
                    knownAccountIDs: Set(accounts.map(\.id))
                )
        }
        signingSession = SigningSession(
            app: app,
            account: account,
            requestedBundleIdentifier: requestedBundleIdentifier,
            selectedCertificateSerialNumber: selectedCertificateSerialNumber,
            completionMode: completionMode,
            status: .running(.preparingAccount)
        )
        signingSession?.requiresFullReinstall = requiresFullReinstall
        // 新会话 ⇒ 子流程的簿记也要清空，否则上一轮留下的「上次停在 .installing」
        // 会让本轮 Seal 自替换的「回主屏」判据拿不到 `.restart`（静默不触发）。
        rotationSubflowStage = nil
        let targetBundleIdentifier = (try? BundleIDPolicy.targetBundleIdentifier(
            for: app,
            requestedBundleIdentifier: requestedBundleIdentifier
        )) ?? app.mappedBundleIdentifier ?? app.originalBundleIdentifier
        let startMessage: String
        if app.belongsInInstalledList {
            startMessage = "开始续签：\(app.name)，Apple ID：\(account.maskedEmail)，Team：\(account.teamID)，Bundle ID：\(targetBundleIdentifier)"
        } else {
            startMessage = "准备签名：\(app.name)，Apple ID：\(account.maskedEmail)，Team：\(account.teamID)，Bundle ID：\(targetBundleIdentifier)"
        }
        Task { [weak self] in
            try? await self?.logStore?.append(
                category: app.belongsInInstalledList ? .renewal : .signing,
                message: startMessage
            )
        }
        signingTask = Task { [weak self] in
            await self?.runSigning(
                app: app,
                account: account,
                requestedBundleIdentifier: requestedBundleIdentifier,
                selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                completionMode: completionMode,
                requiresFullReinstall: requiresFullReinstall
            )
        }
    }

    private func restartSigning(
        _ session: SigningSession,
        forceResign: Bool = false,
        importedAccount: AppleAccountRecord? = nil
    ) {
        guard signingCoordinator != nil else { return }
        guard signingTask == nil else {
            // 不再静默丢弃（2026-09-27）：理由与文案见 `operationInProgressFailure`。
            alertFailure = Self.operationInProgressFailure(blockedBy: activeOperationDescription)
            return
        }
        if let certificateID = session.importedCertificateID {
            let certificates = (try? ImportedSigningCertificate.loadAll()) ?? []
            guard let identity = certificates.first(where: { $0.id == certificateID }) else {
                alertFailure = ImportedSigningCertificate.failure("证书已从本机移除，请重新导入。")
                return
            }
            startSigningWithImportedCertificate(
                session.app, identity: identity, displayName: identity.displayName(in: certificates),
                requestedBundleID: session.requestedBundleIdentifier, appGroupChoices: session.appGroupChoices
            )
            return
        }
        guard let account = importedAccount ?? session.account else { return }
        signingSession?.renewalExecutionPath = nil
        // 重试 = 又要跑一遍 `signAndInstall` ⇒ 子流程簿记同样清空（理由见 `startSigning`）。
        rotationSubflowStage = nil
        // 同上：阶段推进统一走 `updateSigningStage`，让「本阶段起点」与阶段一起落。
        updateSigningStage(.preparingAccount)
        signingTask = Task { [weak self] in
            await self?.runSigning(
                app: session.app,
                account: account,
                requestedBundleIdentifier: session.requestedBundleIdentifier,
                selectedCertificateSerialNumber: session.selectedCertificateSerialNumber,
                completionMode: session.completionMode,
                forceResign: forceResign,
                requiresFullReinstall: session.requiresFullReinstall
            )
        }
    }

    private func runSigning(
        app: AppRecord,
        account: AppleAccountRecord,
        requestedBundleIdentifier: String? = nil,
        selectedCertificateSerialNumber: String?,
        completionMode: SigningCompletionMode,
        forceResign: Bool = false,
        requiresFullReinstall: Bool = false
    ) async {
        guard let signingCoordinator else { return }
        var deferredSigningDeviceIdentifier: String?
        var signingNetworkRoute: OperationNetworkRoute?
        installationVPN = nil
        defer {
            installationVPN?.finish(app: app.id, installed: false, cancelled: Task.isCancelled)
            if cellularInstallationHandoff?.appID == app.id { finishCellularInstallationHandoff() }
            signingTask = nil
        }
        let isRenewal = app.belongsInInstalledList
        let isApplicationUpdate = app.replacesInstalledAppID != nil || app.isSealUpdateCandidate
        let singleOperation: RenewalRoundOperation = isApplicationUpdate
            ? .singleUpdate
            : isRenewal ? .singleRenewal : .singleSigning
        let operationKind: OperationCoordinator.Kind = isRenewal ? .renewing : .signing
        guard let operationLease = await acquireOperation(
            operationKind,
            appID: app.id,
            accountID: account.id
        ) else {
            if Task.isCancelled {
                if !isSigningCancellationDismissing { signingSession = nil }
            } else if let operationCoordinator {
                let failure = operationCoordinator.conflictFailure(requested: operationKind)
                signingSession?.status = .failed(failure)
                try? await logStore?.append(category: .signing, level: .warning,
                                           message: "\(failure.title)：\(failure.reason)", code: failure.code)
            }
            return
        }
        defer { releaseOperation(operationLease) }
        let operationStartedAtUptime = ProcessInfo.processInfo.systemUptime
        let operationStartedAt = Date()
        async let usedWiFi = DeviceTunnelLink.hasUsableWiFi()
        let attemptedBundleIdentifier = try? BundleIDPolicy.targetBundleIdentifier(
            for: app,
            requestedBundleIdentifier: requestedBundleIdentifier
        )
        do {
            if completionMode == .signAndInstall {
                if let pairing = try? await pairingStore?.current(), pairing.isPaired {
                    deferredSigningDeviceIdentifier = pairing.effectiveDeviceIdentifier
                }
                if let cellularOnly = try? await RequiresCellularRenewalIntent.resolveNetwork() {
                    signingNetworkRoute = cellularOnly ? .cellular : .wifi
                }
                await installChannel?.clearFailureCooldown()
            }
            try Task.checkCancellation()
            let completed = try await signWithChannelRetry(
                app: app,
                account: account,
                requestedBundleIdentifier: requestedBundleIdentifier,
                selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                forceResign: forceResign || isRenewal,
                requiresFullReinstall: requiresFullReinstall,
                deferredSigningDeviceIdentifier: deferredSigningDeviceIdentifier,
                signingNetworkRoute: signingNetworkRoute
            )
            if completionMode == .signAndInstall {
                await confirmInstallationVPN(appID: app.id, installed: completed, isRenewal: singleOperation == .singleRenewal)
            }
            let awaitingConfirmation = completed.signedArtifactStatus == .awaitingVerification
            // 先让列表接收已经落盘的安装结果，再展示成功；日志、钥匙串和清理不应挡住列表。
            loadGeneration &+= 1
            if let replacedID = app.replacesInstalledAppID, completed.belongsInInstalledList, !awaitingConfirmation {
                apps.removeAll { $0.id == replacedID && $0.id != completed.id }
            }
            if let index = apps.firstIndex(where: { $0.id == completed.id }) {
                apps[index] = completed
            } else {
                apps.append(completed)
            }
            signingSession?.status = awaitingConfirmation ? .awaitingInstallation(completed) : .succeeded(completed)
            await appendSingleOperationRound(
                operation: singleOperation,
                app: completed,
                startedAt: operationStartedAt,
                startedAtUptime: operationStartedAtUptime,
                outcome: awaitingConfirmation ? .awaitingConfirmation : .succeeded,
                networkRoute: signingNetworkRoute != nil ? signingNetworkRoute : (await usedWiFi ? .wifi : nil),
                profileOnly: signingSession?.renewalExecutionPath == .profileOnly ? true : nil
            )
            // 签名/续签完成立即强制镜像日志，让日志页立马能看到。
            // 必须 await：fire-and-forget 会造成"刷新了但读到旧文件"的竞态（批量路径已修过）。
            await logStore?.forceMirrorToDocuments()
            guard !awaitingConfirmation else {
                await load(force: true)
                return
            }
            await recordSigningHistory(
                app: completed,
                account: account,
                action: isRenewal ? .renew : .sign,
                result: .success,
                attemptedBundleIdentifier: attemptedBundleIdentifier,
                finalSignedBundleIdentifier: completed.mappedBundleIdentifier,
                lifecycleStatus: completed.belongsInInstalledList ? .active : .unknown
            )
            await cleanTemporaryFilesIfNeeded(appID: completed.id)
            await reconcileAfterSuccessfulSigning(completed)
            await load(force: true)
        } catch is CancellationError {
            if !isSigningCancellationDismissing { signingSession = nil }
        } catch let failure as ImportFailure {
            signingSession?.status = .failed(failure)
            let awaiting = MinimuxerInstallChannel.isWaitingForInstallResult(failure)

            await appendSingleOperationRound(
                operation: singleOperation,
                app: app,
                startedAt: operationStartedAt,
                startedAtUptime: operationStartedAtUptime,
                outcome: awaiting ? .awaitingConfirmation : .failed,
                failure: awaiting ? nil : failure,
                networkRoute: signingNetworkRoute != nil ? signingNetworkRoute : (await usedWiFi ? .wifi : nil)
            )

            try? await logStore?.append(
                category: .signing,
                level: failure.code == "SEAL-CELL-SIGN-001" ? .warning : .error,
                message: "\(failure.title)：\(failure.reason)",
                code: failure.code
            )
            if awaiting {
                await load(force: true)
                return
            }
            let latestApp = await latestStoredApp(for: app)
            await recordSigningHistory(
                app: latestApp,
                account: account,
                action: isRenewal ? .renew : .sign,
                result: .failed,
                attemptedBundleIdentifier: attemptedBundleIdentifier,
                lifecycleStatus: isRenewal ? .active : .unknown,
                failure: failure
            )
            await load(force: true)
        } catch {
            let failure = Self.signingFailure(
                for: error,
                operation: isRenewal ? .renew : .sign
            )
            signingSession?.status = .failed(failure)
            await appendSingleOperationRound(
                operation: singleOperation,
                app: app,
                startedAt: operationStartedAt,
                startedAtUptime: operationStartedAtUptime,
                outcome: .failed,
                failure: failure,
                networkRoute: signingNetworkRoute != nil ? signingNetworkRoute : (await usedWiFi ? .wifi : nil)
            )
            if failure.code == "SEAL-SIGN-500" {
                try? await logStore?.append(
                    category: .signing,
                    level: .error,
                    message: "SEAL-SIGN-500 底层诊断：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                    code: failure.code
                )
            } else {
                try? await logStore?.append(
                    category: .signing,
                    level: .error,
                    message: failure.reason,
                    code: failure.code
                )
            }
            let latestApp = await latestStoredApp(for: app)
            await recordSigningHistory(
                app: latestApp,
                account: account,
                action: isRenewal ? .renew : .sign,
                result: .failed,
                attemptedBundleIdentifier: attemptedBundleIdentifier,
                lifecycleStatus: isRenewal ? .active : .unknown,
                failure: failure
            )
            await load(force: true)
        }
    }

    /// 单应用签名 / 续签的**设备通道瞬时失败**重试（2026-09-27 真机）。
    ///
    /// 背景：Seal 自替换后 3 秒自动续签自己，`SEAL-PROFILE-363`（设备端描述文件枚举
    /// 不可用）开场，约 24 秒后以 `Minimuxer.MinimuxerError 1`（`NoConnection`）
    /// 硬失败成 `SEAL-SIGN-500`。批量 / 后台续签早就有了这条重试
    /// （`RenewalCoordinator` + `DeviceChannelTransientPolicy`），**单应用路径没有**
    /// ⇒ 同一个通道抖动，批量能自愈、单签整轮白做。
    ///
    /// 这里把批量那条策略**原样**接到单签路径：同一份词表（`isTransientChannelFailure`）、
    /// 通道层先复用本轮材料重连。外层只在执行时间与尝试次数都足够时重试。
    private func signWithChannelRetry(
        app: AppRecord,
        account: AppleAccountRecord,
        requestedBundleIdentifier: String?,
        selectedCertificateSerialNumber: String?,
        forceResign: Bool,
        requiresFullReinstall: Bool,
        deferredSigningDeviceIdentifier: String?,
        signingNetworkRoute: OperationNetworkRoute?
    ) async throws -> AppRecord {
        guard let signingCoordinator else {
            try? await logStore?.append(category: .signing, level: .error,
                message: "SEAL-SIGN-500 底层诊断：[Seal.AppsViewModel 1] signingCoordinator 为空",
                code: "SEAL-SIGN-500")
            throw Self.unexpectedSigningFailure(
                NSError(domain: "Seal.AppsViewModel", code: 1)
            )
        }
        let renewalRoundID = UUID()
        let retryWindow = ContinuousClock.now
        let maxAttempts = DeviceChannelTransientPolicy.singleAppMaxAttempts
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            let generation = await signingCoordinator.channelRecoveryGeneration
            do {
                return try await signingCoordinator.signAndInstall(
                    appID: app.id,
                    accountID: account.id,
                    requestedBundleIdentifier: requestedBundleIdentifier,
                    selectedCertificateSerialNumber: selectedCertificateSerialNumber,
                    forceResign: forceResign,
                    requiresFullReinstall: requiresFullReinstall,
                    deferredSigningDeviceIdentifier: deferredSigningDeviceIdentifier,
                    signingNetworkRoute: signingNetworkRoute,
                    pauseCellularForInstallation: { [weak self] in
                        try await self?.pauseCellularForInstallation(appID: app.id) ?? false
                    },
                    connectWiFiVPN: { [weak self] in
                        await self?.connectWiFiVPNForInstallation(appID: app.id) ?? false
                    },
                    onCellularInstallationFinished: { [weak self] in
                        await self?.restoreCellularAfterInstallation(appID: app.id)
                    },
                    progress: { [weak self] update in
                        await self?.updateSigningStage(update.stage, subject: update.subject, detail: update.detail)
                    },
                    onCertificateResolved: { [weak self] serialNumber in
                        await self?.updateResolvedCertificateSerialNumber(serialNumber)
                    },
                    onRenewalExecutionPath: { [weak self] path in
                        await self?.updateRenewalExecutionPath(path)
                    },
                    onInstallProgress: { [weak self] progress in
                        await self?.updateInstallProgress(progress)
                    },
                    onWorkUnits: { [weak self] units in
                        await self?.updateWorkUnits(units)
                    },
                    renewalRoundID: renewalRoundID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard cellularInstallationHandoff?.accepted != true else { throw error }
                guard RenewalCoordinator.isRetryable(error),
                      RenewalExecutionPolicy.mayRetry(failures: attempt, elapsed: retryWindow.duration(to: .now), limit: maxAttempts - 1),
                      await SigningCoordinator.canContinueCurrentRound() else { throw error }
                let isChannelFailure = DeviceChannelTransientPolicy.isTransientChannelFailure(error)
                let retryReason = isChannelFailure ? "设备通道瞬时失败" : "签名网络请求暂时失败"
                try? await logStore?.append(
                    category: app.belongsInInstalledList ? .renewal : .signing,
                    level: .warning,
                    message: "\(retryReason)（第 \(attempt) 次尝试）："
                        + DeviceChannelTransientPolicy.diagnostic(error),
                    code: "SEAL-SIGN-503"
                )
                if isChannelFailure {
                    do {
                        _ = try await signingCoordinator.recoverInstallChannel(
                            after: error, generation: generation, attempt: min(attempt, maxAttempts)
                        )
                    } catch {
                        guard error is HardTimeout.TimeoutError || DeviceChannelTransientPolicy.isTransientChannelFailure(error) else {
                            throw error
                        }
                        try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
                    }
                } else {
                    try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
                }
            }
        }
    }

    private func latestStoredApp(for fallback: AppRecord) async -> AppRecord {
        guard let appStore,
              let stored = try? await appStore.fetchAll().first(where: {
                  $0.id == fallback.id
              }) else {
            return fallback
        }
        return stored
    }

    /// 推进抽屉阶段。
    ///
    /// - Parameter subject: **这个阶段属于谁**（见 `SigningStageUpdate`）。省略时按
    ///   「会话主体」处理 —— 那正是本 App 自己的阶段。证书轮换子流程推进的是**另一个**
    ///   App（含 Seal 自己）的阶段，必须由信号自带主体；拿会话主体去判断会得出错误结论
    ///   （构建 31 真机：Seal 自替换的「回主屏」永不触发，抽屉停在「正在验证安装」）。
    private func updateSigningStage(_ stage: SigningStage, subject: SigningStageSubject? = nil, detail: String? = nil) {
        let currentStage: SigningStage?
        if case .running(let running) = signingSession?.status {
            currentStage = running
        } else {
            currentStage = nil
        }
        // 起点规则与批量续签共用 InstallStageTimeline：同一阶段被重复推送时不重置，
        // 每次都重置会让「已等待 m:ss」永远停在 0:0x，反而更像卡死。
        let tick = InstallStageTimeline.tick(entering: stage, currentStage: currentStage)
        // ⚠️ **每个阶段真正进入时记一行**（2026-09-18）—— 这是「**分段耗时**」的唯一来源。
        //
        // 背景：`SigningProgressBudget` 的 τ（每阶段时长）现在是**估的**，要靠真机日志里
        // 各阶段的时间戳差来校准。而在此之前 `updateSigningStage` **只改状态、一行都不落**
        // ⇒ 阶段切换在日志里没有任何时间戳 ⇒ 那份数据**根本拿不到**，
        // 三条线（进度 τ 校准 / 大包耗时归因 / 请求量判据）都在等它。
        //
        // ⚠️ **必须排在下面那个 `guard signingSession != nil` 之前**（2026-09-18 真机，构建 133）：
        // **批量续签走的是 `BatchRefreshSession`，`signingSession` 可能为空** ⇒ 原来那个 guard
        // 会让整段直接 return、日志不落 ⇒ 实测整份日志只有 **2 条** `SEAL-STAGE-001`
        //（而且都是 `installing`）✗。而「每阶段耗时」的样本**恰恰主要来自批量续签**
        //（用户最常用的入口）⇒ 日志必须与 session 状态**解耦**。
        //
        // ⚠️ **闸门必须是「阶段真的变了」（`stage != currentStage`），不能用 `tick`**
        //（2026-09-19 真机踩到 ✗）：`InstallStageTimeline.tick` 只对 **`.installing`** 返回
        // `.restart`，**其余阶段一律返回 `.clear`** —— 它是「安装计时起点」的簿记，
        // **不是**「阶段是否切换」✗。拿它当闸门 ⇒ **只有 `installing` 会落日志** ✗✗
        //（真机实测：整份日志只有 1 条 `SEAL-STAGE-001`，正是 `installing` ✓ 完全印证）。
        // 同一阶段会被**重复推送**（安装通道的 >1.0 哨兵 + 签名侧补发），所以闸门仍然需要 ✓。
        // ⚠️ 用 `Task` 是因为本函数是**同步**的（改完 `status` 要立刻返回，不能为了记日志
        // 改成 async 去波及所有调用点）；日志晚几毫秒不影响「算时间戳差」。
        if stage != currentStage {
            let entered = stage
            // 主体跟着信号走：子流程推进的是**另一个** App 的阶段，只有信号自带的
            // 那个主体才是对的（见 `SigningStageUpdate`）；缺省时才是会话主体。
            // 留在日志里的价值：真机上「谁在走这个阶段」原来只能靠上下文猜，
            // 而构建 31 那次卡住的根因恰恰是「阶段属于谁」被搞错了。
            let enteredBy = subject?.appName ?? signingSession?.app.displayName ?? "未知应用"
            Task { [logStore] in
                try? await logStore?.append(
                    category: .signing,
                    level: .info,
                    message: "阶段进入：\(entered)（\(enteredBy)）",
                    code: "SEAL-STAGE-001"
                )
            }
        }

        guard let sessionAppID = signingSession?.app.id else { return }
        // 🔴 阶段属于谁 —— 只有「属于**会话主体**」才写父会话的显示状态。
        //
        // 证书轮换子流程推进的是**另一个** App（通常是 Seal 自己），它写进去会让抽屉在
        // 父会话已经装完、正在验证之后又跳回签名阶段（2026-09-26 构建 48 真机：
        // 10:07:44 父会话 `verifying（Guoguo）`，紧接着 10:07:44-10:07:47 被子流程的
        // `waitingForChannel` / `preparingAccount` / `preparingBundle` / `preparingCertificate（Seal）`
        // 覆盖 ⇒ 用户看到的就是「**签名到安装步骤后又重签一次**」）。判据见 `SigningStageAttribution`。
        switch SigningStageAttribution.target(for: subject, sessionAppID: sessionAppID) {
        case .session:
            signingSession?.installStartedAt = InstallStageTimeline.applied(
                tick,
                startedAt: signingSession?.installStartedAt
            )
            // 当前阶段的起点：进度不再只随阶段跳变，阶段内部要按「已过时间」估算
            // （见 `SigningProgressBudget`），所以每个阶段都要有一个起点。
            // 规则同样抽在 `InstallStageTimeline` 里，理由与上面那条一样：
            // 「起点该不该重置」只许有一处答案。
            signingSession?.stageStartedAt = InstallStageTimeline.stageStart(
                entering: stage,
                currentStage: currentStage,
                previous: signingSession?.stageStartedAt
            )
            // 同阶段子状态提示：带 detail 的更新只改提示文案，不重置阶段起点
            // （stageStart 本就对同阶段保持起点）；无 detail 的阶段推进则清掉
            // 上一阶段残留的子状态，不让它串到下一阶段。
            signingSession?.stageDetail = detail
            signingSession?.status = .running(stage)
            // Seal 自续签 = 覆盖安装运行中的自己：iOS 只有在旧进程让出前台后才完成替换，
            // 所以必须由 Seal 主动「回主页」。
            //
            // 触发点刻意放在**状态层**，而不是 SigningProgressView 的 `.onChange`：
            // 抽屉现在有「取消」按钮（软取消：立即关界面，已下发的安装由 installd 跑完），
            // 用户一旦在 Seal 安装期间点取消，界面就没了 —— 挂在界面上的触发点收不到
            // 后续阶段推进，「回主页」永远不会发生，Seal 的替换会**静默失败**
            //（旧版本继续跑，用户以为更新没生效）。批量续签那条链路本来就是在状态层触发的
            //（见 consumeBatchEvent），这里与它对齐。
            //
            // `.restart` 保证只在**首次**进入安装阶段触发一次：同一阶段会被重复推送
            //（安装通道的 >1.0 哨兵 + 签名侧补发），不设闸门会排出多个「回主页」任务。
            // 主体判据必须用**信号自带的主体**，不能用会话主体：证书轮换子流程里重新
            // 签名安装的是 Seal 自己，而会话主体是用户那个 App ⇒ 判据恒假 ⇒
            // 自替换拿不到「该回主屏了」，installd 一直等旧进程让位（构建 31 真机）。
            // 省略 subject 时等价于会话主体，与旧行为一致。
            if stage == .installing,
               tick == .restart,
               (subject?.isSeal ?? signingSession?.app.isSeal) == true {
                SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore) { [weak self] in
                    await self?.restoreCellularAfterInstallation()
                }
            }
        case .otherApp(let other):
            // 子流程阶段：**只留痕**（上面的 `SEAL-STAGE-001` 已经写过）＋ 评估 Seal
            // 自替换的「回主屏」，**不碰父会话的任何显示状态**（阶段文案 / 进度环 / 计时起点）。
            //
            // ⚠️ 回主屏不能跟着父会话走：它的判据是「**Seal** 被覆盖安装」，与父会话是谁
            // 无关 —— 构建 31 真机就是因为拿会话主体去判，子流程里恒假 ⇒ installd 一直等
            // 旧进程让位，直到 `waitForSelfReplacement` 的 894 秒上限（R66）。
            //
            // ⚠️ 闸门必须改用**子流程自己的**簿记：父会话的 `InstallStageTimeline` 收不到
            // 子流程的阶段（这正是本次的修复），拿它当闸门等于没有闸门 ——
            // `.installing` 会被重复推送，会排出多个「回主页」任务。
            let previous = rotationSubflowStage?.appID == other.appID
                ? rotationSubflowStage?.stage
                : nil
            if SigningStageAttribution.isFirstInstallEntry(entering: stage, previous: previous),
               other.isSeal {
                SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore) { [weak self] in
                    await self?.restoreCellularAfterInstallation()
                }
            }
            rotationSubflowStage = (other.appID, stage)
        }
    }

    // 安装通道 AFC 上传阶段的真实进度（0-1）→ 刷新进度 UI。
    // Rust 上传结束、installd 安装命令即将下发时的哨兵（>1.0，101→1.01）会让进度条
    // 停在 100% 干等 installd 解压/复制，故在这里把阶段切到 .installing（文案「正在安装」），
    // 进度归 1.0 收尾，避免 UI 一直显示「正在传输 100%」。
    private func updateInstallProgress(_ progress: Double) {
        guard signingSession != nil else { return }
        if progress > 1.0 {
            signingSession?.installProgress = 1.0
            if case .running(.pushing) = signingSession?.status {
                // 走同一条阶段推进路径：状态与计时起点一起落，避免「切阶段」和「记起点」
                // 分成两处各写一遍（两处漂移不会编译失败，只会让计时变成假象）。
                updateSigningStage(.installing)
            }
            return
        }
        // ⚠️ **按 1% 步进采信**（2026-09-19 性能收敛）：`SigningSession` 是 struct，
        // 挂在 `@Published var signingSession` 上 ⇒ 每一次赋值都会让整张抽屉重算。
        // AFC 回调可以每几毫秒来一次，全量转发的话「更流畅」反而制造掉帧；
        // 环本来就只显示整数百分比，1% 就是它能表达的最小粒度。
        let previous = signingSession?.installProgress ?? 0
        guard progress - previous >= 0.01 else { return }
        signingSession?.installProgress = progress
    }

    /// 阶段内部的真实计数（第 i / N 个 Bundle ID、第 i / N 份描述文件）→ 刷新进度 UI。
    ///
    /// ⚠️ **同一阶段的倒退计数直接丢弃**：Phase 1 有「扩展失败就降级/跳过」的分支，
    /// 跳过后再回报会让 `done` 变小 ⇒ 环上的数字往回跳一格，正是「跳着走」的观感来源。
    /// 跨阶段的计数不在这里判（判据只有一处：`SigningProgressBudget` 会校验
    /// `workUnits.stage` 与当前阶段一致，残留旧阶段的值不会被采信）。
    private func updateWorkUnits(_ units: SigningWorkUnits) {
        guard signingSession != nil else { return }
        // 采信规则与批量共用一份（`SigningWorkUnits.shouldAccept`）：
        // 两处各写一遍的话，改了一处另一处会静默漂移。
        guard SigningWorkUnits.shouldAccept(units, over: signingSession?.workUnits) else { return }
        signingSession?.workUnits = units
    }

    // SigningCoordinator 在证书序列号确定后回传（actor 上下文 → hop 回 MainActor 更新快照）
    private func updateResolvedCertificateSerialNumber(_ serialNumber: String) {
        signingSession?.selectedCertificateSerialNumber = serialNumber
    }

    private func updateRenewalExecutionPath(_ path: RenewalExecutionPath) async {
        guard signingSession?.app.belongsInInstalledList == true else { return }
        signingSession?.renewalExecutionPath = path
        try? await logStore?.append(category: .renewal, message: path.confirmedLogMessage)
    }

    private func recordSigningHistory(
        app: AppRecord,
        account explicitAccount: AppleAccountRecord? = nil,
        action: SigningHistoryRecord.Action,
        result: SigningHistoryRecord.Result,
        attemptedBundleIdentifier: String? = nil,
        finalSignedBundleIdentifier: String? = nil,
        lifecycleStatus: SigningHistoryRecord.LifecycleStatus? = nil,
        failure: ImportFailure? = nil
    ) async {
        guard let signingHistoryStore else { return }
        let account = await resolvedHistoryAccount(for: app, explicitAccount: explicitAccount)
        guard let account else { return }
        let record = SigningHistoryRecord(
            app: app,
            account: account,
            action: action,
            result: result,
            attemptedBundleIdentifier: attemptedBundleIdentifier,
            finalSignedBundleIdentifier: finalSignedBundleIdentifier,
            lifecycleStatus: lifecycleStatus,
            errorCode: failure?.code,
            errorReason: failure?.reason
        )
        do {
            try await signingHistoryStore.append(record)
        } catch {
            surfaceHistoryWarning(
                title: "签名历史未保存",
                reason: "签名结果已经完成，但历史记录无法写入。",
                code: "SEAL-HISTORY-005"
            )
        }
    }

    private func resolvedHistoryAccount(
        for app: AppRecord,
        explicitAccount: AppleAccountRecord?
    ) async -> AppleAccountRecord? {
        if let explicitAccount { return explicitAccount }
        guard let accountID = app.accountID else { return nil }
        if let account = accounts.first(where: { $0.id == accountID }) {
            return account
        }
        guard let accountRepository else { return nil }
        do {
            let fetchedAccounts = try await accountRepository.fetchAll()
            return fetchedAccounts.first { $0.id == accountID }
        } catch {
            surfaceHistoryWarning(
                title: "签名历史账号读取失败",
                reason: "无法读取历史记录关联的 Apple ID。",
                code: "SEAL-HISTORY-006"
            )
            return nil
        }
    }

    private func surfaceHistoryWarning(
        title: String,
        reason: String,
        code: String
    ) {
        guard alertFailure == nil else { return }
        alertFailure = ImportFailure(
            title: title,
            reason: reason,
            recovery: "知道了",
            code: code
        )
    }

    private func cleanTemporaryFilesIfNeeded(appID: UUID? = nil) async {
        guard UserDefaults.standard.bool(forKey: "behavior.deleteIPAAfterInstall"),
              let fileStore else { return }
        do {
            try await fileStore.clearTemporaryFiles(appID: appID)
            try? await logStore?.append(
                category: .system,
                message: appID == nil ? "安装完成后已清理临时签名工作区" : "安装完成后已清理当前应用临时签名工作区"
            )
        } catch {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "安装完成后清理签名缓存失败",
                code: "SEAL-STORAGE-001"
            )
        }
    }

    private func repairLegacyAccountStatuses(
        _ records: [AppleAccountRecord]
    ) async throws -> [AppleAccountRecord] {
        guard let accountRepository, let keychain else { return records }
        var repaired = records
        for index in repaired.indices where repaired[index].status == .needsVerification {
            let hasLocalSecret: Bool
            do {
                let secret = try await keychain.load(
                    accountID: repaired[index].id, accountIdentifier: repaired[index].accountIdentifier
                )
                hasLocalSecret = secret.map {
                    !repaired[index].accountIdentifier.isEmpty && $0.accountIdentifier == repaired[index].accountIdentifier
                } ?? false
            } catch CredentialVaultFileStoreError.missingEncryptionKey {
                // 只保留本账号原来的待验证状态，其他账号仍可续签。
                continue
            }
            let status = AccountAvailabilityPolicy.repairedStatus(
                for: repaired[index],
                hasLocalSecret: hasLocalSecret
            )
            guard status != repaired[index].status else { continue }
            repaired[index].status = status
            repaired[index].verificationFailureReason = nil
            try await accountRepository.save(repaired[index])
        }
        return repaired
    }

    private func operationConflictFailure(requested: OperationCoordinator.Kind) -> ImportFailure {
        operationCoordinator?.conflictFailure(requested: requested)
            ?? Self.operationInProgressFailure(blockedBy: activeOperationDescription)
    }

    private func acquireOperation(
        _ kind: OperationCoordinator.Kind,
        appID: UUID? = nil,
        accountID: UUID? = nil
    ) async -> OperationCoordinator.Lease? {
        guard let operationCoordinator else {
            return .uncoordinated(kind, appID: appID, accountID: accountID)
        }
        let needsDeviceOperation = kind == .signing || kind == .renewing || kind == .installing
        if needsDeviceOperation,
           operationCoordinator.blockingLease(for: kind, appID: appID, accountID: accountID)?.kind == .enablingJIT,
           activeJITProgress?.requestYield() == true {
            return await operationCoordinator.beginWaiting(kind, appID: appID, accountID: accountID, timeout: 5)
        }
        return await operationCoordinator.beginWaiting(
            kind, appID: appID, accountID: accountID,
            stopWaitingWhenBlockedBy: needsDeviceOperation ? .enablingJIT : nil
        )
    }




    private func releaseOperation(_ lease: OperationCoordinator.Lease) {
        // 回前台时若刚好在签名/安装，设备核验会为了不抢 RSD 会话而跳过。
        // 操作结束后补一次合并刷新，让用户外部卸载的 App 不必等下一次前后台切换才消失。
        let operationNeedsRefresh = [.signing, .installing, .renewing].contains(lease.kind)
        if operationNeedsRefresh {
            installedAppRefreshPendingAfterOperation = true
        }
        if let operationCoordinator {
            operationCoordinator.end(lease)
        } else if operationNeedsRefresh || installedAppRefreshPendingAfterOperation {
            resumePendingInstalledAppWork()
        }
    }

    /// 失败 → 设置页的路由。判据在 `InstallFailureSettingsRoute`（显式码集合 + 可单测）。
    ///
    /// ⚠️ 这里原先按「`SEAL-INSTALL-` 前缀」一律判定为 `.localDevVPN`，把全部安装族错误
    /// （存储不足 / 免费账号上限 / DRM 残留 / 超时 / 签名包损坏 / 需重启 Seal）都送去
    /// 设备连接诊断。**不要再把前缀判断写回这里。**
    private func settingsRoute(for failure: ImportFailure) -> SettingsRoute? {
        InstallFailureSettingsRoute.route(for: failure)
    }

    /// ⚠️ 这里**不再**带 `[域 码]`：用户文案保持干净无术语（2026-10-04 MJ 要求）。
    /// 诊断信息改走日志（见各调用点的 logStore.append），R92⑧ 已同步更新为检查"日志有诊断"。
    /// 旧文案「技术信息已写入脱敏日志」是空话的教训仍在：必须真写日志，不能只写文案。
    private nonisolated static func unexpectedSigningFailure(_ error: Error) -> ImportFailure {
        return ImportFailure(
            title: "签名失败",
            reason: "签名失败了，遇到了未知错误。\(ImportFailure.sendLogToAuthor)。",
            recovery: "查看日志中的失败详情后重试；仍失败请将日志发给作者。",
            code: "SEAL-SIGN-500"
        )
    }

    /// 单项和批量续签共用一套失败归类，保留设备与账号的恢复入口。
    nonisolated static func signingFailure(
        for error: Error,
        operation: FailureOperation = .sign
    ) -> ImportFailure {
        FailureClassifier.classify(error, operation: operation, origin: .signing)
    }

    private func consumeWorkflowState(directlyToPending: Bool = false) async {
        guard let workflow else { return }
        let workflowState = await workflow.state
        switch workflowState {
        case .idle:
            phase = .idle
        case .preparing:
            phase = .preparing
        case .awaitingConfirmation(let draft):
            if directlyToPending {
                // 下载中心的「导入」只新增待安装记录，保留原有已安装应用。
                phase = .committing
                let target = draft.versionCheck.downloadTarget(
                    isSelfUpdate: draft.isSelfUpdate, installedID: draft.selfUpdateTargetRecordID
                )
                if draft.isSelfUpdate { autoInstallSourceAfterImport = false }
                await workflow.confirm(preferredDraft: draft, target: target)
                await consumeWorkflowState(directlyToPending: true)
                return
            }
            sheetDraft = draft
            sheetFailure = nil
            // 已安装的包再导入：不走抽屉，直接系统弹窗。
            if case .alreadyLatest = draft.versionCheck {
                alreadyInstalledDraft = draft
                isImportSheetPresented = false
                phase = .idle
                return
            }
            // 全新导入：不弹抽屉，直接导进来。
            if case .newApp = draft.versionCheck {
                guard draft.isSelfUpdate == false else {
                    // 应用内更新不允许落入普通新应用的自动导入分支。
                    // 正常情况下 prepare 已强制解析并绑定当前 Seal 记录；这里是第二道 fail-closed。
                    alertFailure = ImportFailure(
                        title: "Seal 更新身份无法确认",
                        reason: "找不到与当前 Seal 对应的已安装记录。为保护 Apple ID 和本机数据，本次更新已停止。",
                        recovery: "重新打开 Seal 后重试更新",
                        code: "SEAL-SELF-117",
                        condition: .signedArtifactInvalid,
                        action: .restartSeal,
                        retryDisposition: .manual,
                        operation: .importIPA,
                        origin: .fileStore
                    )
                    phase = .idle
                    isImportSheetPresented = false
                    return
                }
                importReplacementCandidate = nil
                isImportSheetPresented = false
                phase = .committing
                await workflow.confirm(preferredDraft: draft)
                await consumeWorkflowState()
                return
            }
            // Seal 自更新：installedReplacementCandidate 把 Seal 排除了，这里单独处理。
            // 有真实版本变化（非 alreadyLatest）时弹抽屉确认。
            if let sealCandidate = await sealReplacementCandidate(for: draft) {
                importReplacementCandidate = sealCandidate
                isImportSheetPresented = true
                phase = .idle
                return
            }
            if let candidate = await replacementCandidate(for: draft) {
                // 覆盖更新会**替换**一条已安装记录（连带它的 IPA 与签名身份）——
                // 这是破坏性操作，必须让用户看见并显式确认，不能像新建记录那样直接入库。
                importReplacementCandidate = candidate
                isImportSheetPresented = true
                phase = .idle
            } else {
                importReplacementCandidate = nil
                isImportSheetPresented = false
                phase = .committing
                await workflow.confirm(preferredDraft: draft)
                await consumeWorkflowState()
            }
        case .committing(let draft):
            phase = .committing
            sheetDraft = draft
            isImportSheetPresented = true
        case .completed(let record):
            let isPickedBatch = pickedImportProgress != nil
            if !isPickedBatch { phase = .idle }
            sheetDraft = nil
            sheetFailure = nil
            // 用户点的是「覆盖更新」还是「多开」决定这次要不要留痕（见下方日志）。
            let requestedOverwrite = importReplacementCandidate
            importReplacementCandidate = nil
            isImportSheetPresented = false
            // 导入时选的自定义图标：先保存到文件，load 后再设置内存缓存（load 会重建整个 iconData）
            let pendingIconData = pendingImportIconData
            pendingImportIconData = nil
            if didSelectImportIcon {
                didSelectImportIcon = false
                _ = await updatePreferredIcon(for: record, data: pendingIconData)
            }
            // 导入时改的自定义名称：应用到新记录上。
            // 问题2修复：updatePreferredIcon 已刷新 apps，这里用最新记录，
            // 避免旧 record 的 preferredIconRelativePath 覆盖刚保存的新图标。
            if let displayName = pendingImportDisplayName {
                pendingImportDisplayName = nil
                let latest = apps.first(where: { $0.id == record.id }) ?? record
                _ = await updatePreferredDisplayName(for: latest, name: displayName)
            }
            if !isPickedBatch { await load(force: true) }
            // load 会重建整个 iconData，在这里设置确保不被覆盖
            if let iconData = pendingIconData {
                await MainActor.run {
                    self.iconData[record.id] = iconData
                    self.invalidateDecodedIcon(for: record.id)
                }
                try? await logStore?.append(
                    category: .system,
                    level: .info,
                    message: "导入图标已应用到记录 \(record.displayName) (\(record.id.uuidString.prefix(8)))，\(iconData.count) 字节",
                    code: "SEAL-ICON-001"
                )
            } else {
                try? await logStore?.append(
                    category: .system,
                    level: .info,
                    message: "导入完成但 pendingIconData 为空，未应用自定义图标",
                    code: "SEAL-ICON-002"
                )
            }
            if !record.isSeal { lastImportedAppID = record.id }
            await logImportReplacementOutcome(requested: requestedOverwrite, record: record)
            try? await logStore?.append(
                category: .ipaImport,
                message: "已导入 \(record.displayName)",
                operationResult: .success
            )
            // 2026-10-09: 详细记录导入结果，用于诊断覆盖更新包不显示问题
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: "[SEAL-IMPORT-DBG] 导入完成：id=\(record.id.uuidString.prefix(8)), isSeal=\(record.isSeal), state=\(record.state), replacesInstalledAppID=\(record.replacesInstalledAppID?.uuidString.prefix(8) ?? "nil"), belongsInInstalled=\(record.belongsInInstalledList), belongsInUnsigned=\(record.belongsInUnsignedList)"
            )
            // About 下载由入口标记识别；「+」导入则由已确认的 Seal 记录识别，两者共用签名抽屉。
            if !isPickedBatch, autoOpenSigningAfterImport || (!directlyToPending && record.isSeal) {
                autoOpenSigningAfterImport = false
                if let refreshed = apps.first(where: { $0.id == record.id }) {
                    sourceInstallAppID = autoInstallSourceAfterImport ? refreshed.id : nil
                    selectedOperationApp = refreshed
                }
            }
            autoInstallSourceAfterImport = false
            // 2026-10-09 重设计：覆盖更新（Seal 或其它 App）都进待签名页，不再跳已安装。
            // 待签名的更新包（replacesInstalledAppID 非空）必须去待签名，用户在那签名。
            let isPendingUpdate = record.replacesInstalledAppID != nil
            let shouldJumpInstalled = (record.belongsInInstalledList && !isPendingUpdate)
            try? await logStore?.append(
                category: .system,
                level: .info,
                message: "[SEAL-IMPORT-DBG] 导入完成跳转：isSeal=\(record.isSeal), belongsInInstalled=\(record.belongsInInstalledList), isPendingUpdate=\(isPendingUpdate), 跳转已安装=\(shouldJumpInstalled)"
            )
            if isPickedBatch {
                if let url = currentPickedImportURL { onPickedImportCommitted?(url) }
                currentPickedImportURL = nil
                pickedImportCount += 1
                phase = .idle
            } else if !directlyToPending {
                lastImportCompletedInstalledApp = shouldJumpInstalled
                importCompletionCount += 1
            }
            if let cleanupFailure = await workflow.takeCleanupFailure() {
                alertFailure = cleanupFailure
            }
        case .failed(let failure):
            await logImportFailure(failure)
            phase = .idle
            if let progress = pickedImportProgress {
                pickedImportFailures.append(progress.filename)
                if sheetDraft != nil { await cancelImport() }
            } else if sheetDraft == nil {
                alertFailure = failure
            } else {
                sheetFailure = failure
                isImportSheetPresented = true
            }
        }
    }

    private func logImportFailure(_ failure: ImportFailure) async {
        try? await logStore?.append(
            category: .ipaImport,
            level: .error,
            message: "\(failure.title)：\(failure.userMessage)",
            code: failure.code,
            operationResult: .failure
        )
    }

    static func uiTestModel(arguments: [String]) -> AppsViewModel? {
        if arguments.contains("--ui-testing-empty") {
            return AppsViewModel(apps: [], draft: nil)
        }

        let appID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
        let record = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.example.demo",
            name: "Demo",
            version: "1.0",
            buildNumber: "1",
            size: 1_234_567,
            state: .preflightPassed,
            ipaRelativePath: "Apps/\(appID.uuidString)/Original.ipa",
            preferredBundleIdentifier: arguments.contains("--ui-testing-invalid-bundle-id")
                ? "com.example.demo_test"
                : nil,
            importedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        if arguments.contains("--ui-testing-imported") {
            return AppsViewModel(apps: [record], draft: nil)
        }
        if arguments.contains("--ui-testing-confirmation")
            || arguments.contains("--ui-testing-import-committing") {
            let draft = ImportDraft(
                appID: appID,
                parsedIPA: ParsedIPA(
                    name: "Demo",
                    bundleIdentifier: "com.example.demo",
                    version: "1.0",
                    buildNumber: "1",
                    fileSize: 1_234_567,
                    iconData: nil,
                    extensions: [
                        AppExtensionRecord(
                            name: "Share",
                            originalBundleIdentifier: "com.example.demo.share",
                            kind: .share
                        )
                    ],
                    entitlementKeys: [],
                    importWarnings: []
                ),
                stagedIPA: StagedIPA(
                    id: appID,
                    url: FileManager.default.temporaryDirectory.appending(path: "Demo.ipa")
                ),
                versionCheck: .newApp
            )
            let phase: Phase = arguments.contains("--ui-testing-import-committing") ? .committing : .idle
            return AppsViewModel(apps: [], draft: draft, phase: phase)
        }
        return nil
    }

    private static var connectionRecoveryReason: String {
        "请确认网络可用（Wi-Fi）并检查\(SealVPNRoutePolicy.activeTunnelName)。若长时间无响应，请到手机「设置」中确认设备通道已连接后再重试。"
    }
}
