import ActivityKit
import AppIntents
import Foundation
import Network
import os

/// `RefreshAllAppsIntent.perform()` 的请求接收结果。
///
/// **刻意不用 `Bool`** ——「没启动」只有一种表现（返回 `false`），但有两种完全不同的原因，
/// 下一步动作也不同：容器还没装配好是**等一等再试**，而本地存储初始化失败是
/// **先打开一次 Seal 把数据修好**。折成 `Bool` 就只能给一句没有指向的提示。
enum SealRenewalIntentOutcome: Sendable {
    /// 已接收请求，正在准备后台续签所需的设备连接。
    case accepted
    /// 界面尚未装配完（后台唤起的极早期），或本地存储初始化失败。
    case notReady
    case busy
}

/// 「续签全部应用」——**不打开 App** 的那条入口。
///
/// 🔴 它只负责**点火**：iOS 给后台任务的时间窗只有约 30 秒，而大包续签（抖音 658 MB）
/// 要几分钟到十几分钟。真正让续签跑完的是 `BackgroundKeepAliveService`
/// （静音音频无限循环，由 ViewModel 的快捷指令准备状态按需启动，整轮结束后关闭）。
///
/// ⚠️ **不自己拼一套续签流程**：直接调 `AppsViewModel.refreshAllFromBackgroundTrigger()` ——
/// 它复用「Seal 最后」排序、队列持久化、中断恢复与单飞闸门（`batchRefreshTask` /
/// `signingTask` / `OperationCoordinator`）。另起一套会绕过这些，造出第二次 installd
/// 命令（历史事故，见守卫 R05）。
struct RefreshAllAppsIntent: AppIntent {
    /// ⚠️ 用 `let` 而不是 `var`：`static var` 是**非隔离的全局可变状态**，
    /// 在 `SWIFT_STRICT_CONCURRENCY = complete` + Swift 6 下会报
    /// 「static property 'title' is not concurrency-safe …」；`AppIntent` 的这条要求
    /// 是 `{ get }`，`let` 同样满足（本机无 Swift 工具链 ⇒ 这类错只能靠云构建暴露，
    /// 所以写的时候就要避开）。
    static let title: LocalizedStringResource = "续签全部应用"

    /// 后台执行，**不把 Seal 拉到前台** —— 这正是「不打开 App」这条需求本身。
    /// ⚠️ 改成 `true` 会让快捷指令自动化每次弹出 Seal 界面，等于这条链路白做。
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let model = await shortcutRenewalModel(action: "wifi-legacy") else {
            return .result(dialog: "Seal 还没准备好，请先打开 Seal 再试一次。")
        }
        if (try? await RequiresCellularRenewalIntent.requiresCellularRenewal()) == true {
            let result = await model.renewUsingReachableCellularRouteForShortcut()
            return .result(dialog: IntentDialog(stringLiteral: result.userMessage))
        }
        let outcome = await MainActor.run { () -> SealRenewalIntentOutcome in
            // `refreshAllFromBackgroundTrigger()` 先登记 admission 状态；
            // ViewModel 的活动状态回调会在此时启动后台保活，直到整轮续签结算。
            switch model.refreshAllFromBackgroundTrigger() {
            case .accepted: return .accepted
            case .busy: return .busy
            case .notReady: return .notReady
            }
        }
        switch outcome {
        case .accepted:
            return .result(dialog: "已接收后台续签请求，正在准备设备连接。")
        case .notReady:
            return .result(dialog: "Seal 还没准备好，请先打开 Seal 再试一次。")
        case .busy:
            return .result(dialog: "已有操作正在使用设备，请等它完成后再试。")
        }
    }
}

enum AutomaticRenewalShortcut {
    static let name = "Seal 自动续签"
    static let shareURL = URL(string: "https://www.icloud.com/shortcuts/28f86d405c454ab2a5774dc95c12866a")!
    static let callbackHost = "renew-shortcut-result"

    enum Outcome: String, CaseIterable {
        case success, error, cancel
    }

    static func runURL(id: UUID, cellularInstallation: Bool = false) -> URL? {
        var request = URLComponents()
        request.scheme = "shortcuts"
        request.host = "x-callback-url"
        request.path = "/run-shortcut"
        request.queryItems = [URLQueryItem(name: "name", value: name)]
            + Outcome.allCases.map { outcome in
                URLQueryItem(
                    name: "x-" + outcome.rawValue,
                    value: "seal://\(callbackHost)?id=\(id.uuidString)&outcome=\(outcome.rawValue)"
                )
            }
        if cellularInstallation {
            request.queryItems?.append(URLQueryItem(name: "input", value: "text"))
            request.queryItems?.append(URLQueryItem(name: "text", value: id.uuidString))
        }
        return request.url
    }
}

struct ContinuePendingCellularInstallationIntent: AppIntent {
    static let title: LocalizedStringResource = "继续最近的蜂窝安装"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let model = await shortcutRenewalModel() else { return .result(value: "请先打开 Seal。") }
        return .result(value: await model.continuePendingCellularInstallationFromLocalAction())
    }
}

struct CellularInstallationShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "继续 Seal 蜂窝安装"
    static let openAppWhenRun = false

    @Parameter(title: "安装凭据", default: "")
    var token: String
    @Parameter(title: "安装步骤")
    var step: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let input = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty, step == "inspect" { return .result(value: "renew") }
        let model = await shortcutRenewalModel()
        let result = await model?.cellularInstallationShortcutStep(token: input, step: step)
        return .result(value: result ?? "finish")
    }
}

struct RequiresCellularRenewalIntent: AppIntent {
    static let title: LocalizedStringResource = "判断 Seal 续签网络"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        while true {
            try Task.checkCancellation()
            do {
                return .result(value: try await Self.requiresCellularRenewal())
            } catch let failure as ImportFailure where failure.code == "SEAL-RENEW-NETWORK" {
                try await Task.sleep(for: .seconds(2))
            } catch is HardTimeout.TimeoutError {
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    static func requiresCellularRenewal() async throws -> Bool {
        let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        defer {
            wifi.cancel()
            cellular.cancel()
        }
        async let wifiPaths = Self.start(wifi, interface: .wifi)
        async let cellularPaths = Self.start(cellular, interface: .cellular)
        let streams = await (wifiPaths, cellularPaths)
        return try await HardTimeout.run(seconds: 4) {
            async let firstWiFi = Self.firstPath(streams.0)
            async let firstCellular = Self.firstPath(streams.1)
            let (w, c) = await (firstWiFi, firstCellular)
            if w == .usable { return false }
            try Task.checkCancellation()
            guard w == .unavailable, c == .usable else {
                throw Self.unknownNetwork
            }
            // Confirm the constrained paths again after transient route changes.
            try await Task.sleep(for: .milliseconds(350))
            if Self.status(wifi.currentPath, interface: .wifi) == .usable { return false }
            guard Self.status(wifi.currentPath, interface: .wifi) == .unavailable,
                  Self.status(cellular.currentPath, interface: .cellular) == .usable else {
                throw Self.unknownNetwork
            }
            return true
        }
    }

    static func waitForCellularPath(available: Bool, timeout: Double) async -> Bool {
        let monitor = NWPathMonitor(requiredInterfaceType: .cellular)
        defer { monitor.cancel() }
        let stream = await start(monitor, interface: .cellular)
        let desired: PathState = available ? .usable : .unavailable
        return (try? await HardTimeout.run(seconds: timeout) {
            for await state in stream where state == desired {
                try await Task.sleep(for: .milliseconds(350))
                if status(monitor.currentPath, interface: .cellular) == desired { return true }
            }
            return false
        }) ?? false
    }

    private enum PathState: Sendable { case usable, unavailable, unknown }

    private static var unknownNetwork: ImportFailure {
        ImportFailure(
            title: "无法确定续签网络",
            reason: "Wi-Fi 或蜂窝网络尚未就绪。",
            recovery: "确认网络已连接，再试一次。",
            code: "SEAL-RENEW-NETWORK"
        )
    }

    private static func start(
        _ monitor: NWPathMonitor, interface: NWInterface.InterfaceType
    ) async -> AsyncStream<PathState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                continuation.yield(Self.status(path, interface: interface))
            }
            monitor.start(queue: DispatchQueue(label: "Seal.RenewalNetwork"))
        }
    }

    private static func firstPath(_ stream: AsyncStream<PathState>) async -> PathState {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? .unknown
    }

    private static func status(_ path: NWPath, interface: NWInterface.InterfaceType) -> PathState {
        switch path.status {
        case .satisfied: path.usesInterfaceType(interface) ? .usable : .unknown
        case .unsatisfied: .unavailable
        case .requiresConnection: .unknown
        @unknown default: .unknown
        }
    }
}

/// Cellular settings are changed by the system Shortcuts actions between these two steps.
struct PrepareCellularRenewalIntent: AppIntent {
    static let title: LocalizedStringResource = "准备蜂窝续签"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let viewModel = await shortcutRenewalModel(action: "cellular-prepare") else {
            throw ImportFailure(title: "Seal 尚未就绪", reason: "请先打开 Seal。", recovery: "", code: "SEAL-RENEW-CELLULAR")
        }
        let token = try await viewModel.prepareCellularRenewalForShortcut()
        return .result(value: token)
    }
}

struct WriteCellularRenewalIntent: AppIntent {
    static let title: LocalizedStringResource = "写入蜂窝续签"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let viewModel = await shortcutRenewalModel(action: "cellular-write") else {
            return .result(value: "Seal 尚未就绪，续签未写入。请恢复蜂窝数据。")
        }
        do {
            let result = try await viewModel.applyCellularRenewalForShortcut(token: token)
            return .result(value: "成功 \(result.succeeded) 个，失败 \(result.failed) 个，跳过 \(result.needsAction) 个。")
        } catch {
            // Return failures as values so Shortcuts still runs its unconditional cellular On action.
            let reason = (error as? ImportFailure)?.reason ?? error.localizedDescription
            return .result(value: "续签未完成：\(reason)")
        }
    }
}

struct RenewWiFiAndWaitIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Wi-Fi 续签并等待结果"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let model = await shortcutRenewalModel(action: "wifi")
        let succeeded = await model?.renewOnWiFiAndWaitForShortcut() ?? false
        return .result(value: succeeded)
    }
}

struct WriteCellularRenewalAndCheckIntent: AppIntent {
    static let title: LocalizedStringResource = "写入蜂窝续签并核对结果"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let viewModel = SealAppEnvironment.container?.appsViewModel,
              let result = try? await viewModel.applyCellularRenewalForShortcut(token: token) else {
            return .result(value: false)
        }
        return .result(value: result.total > 0 && result.succeeded == result.total)
    }
}

/// The same action is used before and after the system's cellular switch.
struct CheckedCellularRenewalStepIntent: AppIntent {
    static let title: LocalizedStringResource = "核对并写入蜂窝续签"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @Parameter(title: "仅预检", default: true)
    var preflightOnly: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let viewModel = SealAppEnvironment.container?.appsViewModel else { return .result(value: false) }
        if preflightOnly {
            let ready = await viewModel.validatePreparedCellularRenewalForShortcut(token: token)
            return .result(value: ready)
        }
        guard let result = try? await viewModel.applyCellularRenewalForShortcut(token: token) else {
            return .result(value: false)
        }
        return .result(value: result.total > 0 && result.succeeded == result.total)
    }
}

struct BeginStagedCellularRenewalIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "开始分步蜂窝续签"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let model = await shortcutRenewalModel(action: "cellular") else {
            throw ImportFailure(title: "Seal 尚未就绪", reason: "请先打开 Seal。", recovery: "", code: "SEAL-RENEW-CELLULAR")
        }
        let token = try await model.beginStagedCellularRenewalForShortcut()
        await ShortcutRenewalActivity.start(roundID: token, network: "蜂窝")
        return .result(value: token)
    }
}

struct StagedCellularRenewalStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "核对分步蜂窝续签状态"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String
    @Parameter(title: "检查是否进入写入阶段", default: false)
    var needsWrite: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let model = await shortcutRenewalModel(action: "cellular"),
              let phase = await model.stagedCellularPhaseForShortcut(token: token) else {
            throw ImportFailure(
                title: "无法读取本轮续签状态",
                reason: "续签凭据已失效或 Seal 尚未就绪。",
                recovery: "确认蜂窝数据已恢复后，重新运行快捷指令",
                code: "SEAL-RENEW-CELLULAR"
            )
        }
        return .result(value: needsWrite ? phase == "write" : phase == "done")
    }
}

struct AdvanceStagedCellularRenewalIntent: AppIntent {
    static let title: LocalizedStringResource = "继续分步蜂窝续签"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let advanced = await SealAppEnvironment.container?.appsViewModel.advanceStagedCellularRenewalForShortcut(token: token)
        return .result(value: advanced == .advanced)
    }
}

/// One continuation action for the combined shortcut. Seal selects the next
/// network state, while Shortcuts performs the system cellular toggle.
struct ContinueCellularRenewalWorkflowIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "继续 Seal 蜂窝续签流程"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @Parameter(title: "上一步要求")
    var step: String

    @Parameter(title: "支持本轮切回联网", default: false)
    var supportsOnlineRestoration: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let model = await shortcutRenewalModel() else {
            return .result(value: "finish")
        }
        let phase = await model.stagedCellularPhaseForShortcut(token: token)
        if phase == "restore" {
            guard supportsOnlineRestoration else { return .result(value: "finish") }
            if step == "restore",
               await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6),
               await model.confirmStagedCellularRestorationForShortcut(token: token) {
                return .result(value: "online")
            }
            try await Task.sleep(for: .seconds(2))
            return .result(value: "restore")
        }
        switch (step, phase) {
        case ("inspect", "prepare"):
            return .result(value: "online")
        case ("inspect", "write"), ("online", "write"):
            let marked = await model.markStagedCellularOfflineForShortcut(token: token)
            if !marked { try await Task.sleep(for: .seconds(2)) }
            return .result(value: marked ? "offline" : "online")
        case ("online", "prepare"):
            let outcome = await model.advanceStagedCellularRenewalForShortcut(token: token)
            if outcome == .retryOnline || outcome == .retryChannel {
                try await Task.sleep(for: .seconds(2))
                return .result(value: "online")
            }
            guard outcome == .advanced else { return .result(value: "finish") }
            switch await model.stagedCellularPhaseForShortcut(token: token) {
            case "prepare": return .result(value: "online")
            case "write":
                let marked = await model.markStagedCellularOfflineForShortcut(token: token)
                return .result(value: marked ? "offline" : "online")
            default: return .result(value: "finish")
            }
        case ("offline", "write"), ("write", "write"), ("retry", "write"):
            guard await RequiresCellularRenewalIntent.waitForCellularPath(available: false, timeout: 4) else {
                return .result(value: "offline")
            }
            let outcome = await model.advanceStagedCellularRenewalForShortcut(token: token)
            if outcome == .retryChannel {
                try await Task.sleep(for: .seconds(2))
                return .result(value: "retry")
            }
            guard outcome == .advanced else { return .result(value: "finish") }
            switch await model.stagedCellularPhaseForShortcut(token: token) {
            case "write": return .result(value: "write")
            case "restore": return .result(value: supportsOnlineRestoration ? "restore" : "finish")
            default: return .result(value: "finish")
            }
        default:
            return .result(value: "finish")
        }
    }
}

struct FinishStagedCellularRenewalIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "完成分步蜂窝续签"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let model = await shortcutRenewalModel() else { return .result(value: "请先打开 Seal。") }
        if await model.stagedCellularRestorationTokenForShortcut() == token {
            guard await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6),
                  await model.confirmStagedCellularRestorationForShortcut(token: token) else {
                let message = "蜂窝数据尚未确认恢复。请检查蜂窝数据，再运行快捷指令。"
                await ShortcutRenewalActivity.finish(token, detail: message)
                return .result(value: message)
            }
        }
        return .result(value: await model.finishStagedCellularRenewalForShortcut(token: token))
    }
}

struct NeedsStagedCellularRestorationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "检查蜂窝续签是否需要恢复网络"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据", default: "")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let model = await shortcutRenewalModel() else { return .result(value: false) }
        guard let interruptedToken = await model.stagedCellularRestorationTokenForShortcut() else {
            return .result(value: false)
        }
        return .result(value: token.isEmpty || token == interruptedToken)
    }
}

struct ConfirmCellularRestorationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "核对蜂窝数据已恢复"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let model = await shortcutRenewalModel() else { return .result(value: false) }
        let interruptedToken = await model.stagedCellularRestorationTokenForShortcut()
        guard await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6) else {
            return .result(value: false)
        }
        if let interruptedToken {
            return .result(value: await model.confirmStagedCellularRestorationForShortcut(token: interruptedToken))
        }
        return .result(value: true)
    }
}

/// 让「续签全部应用」在快捷指令里**开箱可见** —— 用户不用自己拼动作。
///
/// ⚠️ Apple 的硬要求：**每一条** phrase 都必须带 `\(.applicationName)`，
/// 否则这条 App Shortcut **不会注册** —— 编译不报错、运行不报错，只是界面上永远不出现，
/// 排查起来极贵。守卫 R90 按「每条 phrase 都含 `.applicationName`」钉住。
struct SealAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshAllAppsIntent(),
            phrases: [
                "用 \(.applicationName) 续签全部应用",
                "\(.applicationName) 续签全部应用"
            ],
            shortTitle: "续签全部应用",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}

@MainActor
private func shortcutRenewalModel(action: String? = nil) async -> AppsViewModel? {
    let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.mjorb.seal", category: "ShortcutRenewal")
    if let action { logger.notice("续签动作已触发：\(action, privacy: .public)") }
    let deadline = ContinuousClock.now + .seconds(action == nil ? 4 : 8)
    while !Task.isCancelled {
        if let model = SealAppEnvironment.container?.appsViewModel {
            if let action { logger.notice("Seal 容器已就绪：\(action, privacy: .public)") }
            return model
        }
        guard ContinuousClock.now < deadline else { break }
        try? await Task.sleep(for: .milliseconds(150))
    }
    if let action {
        if Task.isCancelled {
            logger.notice("等待 Seal 容器时动作被取消：\(action, privacy: .public)")
        } else {
            logger.error("等待 Seal 容器超时：\(action, privacy: .public)")
        }
    }
    return nil
}

@MainActor
enum ShortcutRenewalActivity {
    static func start(roundID: String, network: String) async {
        guard activity(roundID) == nil else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            await log("实时活动未启用（\(network)续签）", level: .warning)
            return
        }
        for stale in Activity<RenewalActivityAttributes>.activities where stale.activityState == .stale {
            await stale.end(nil, dismissalPolicy: .immediate)
        }
        do {
            _ = try Activity.request(
                attributes: RenewalActivityAttributes(roundID: roundID, network: network),
                content: .init(state: .init(title: "正在续签", detail: "正在准备续签", completed: 0, total: 0),
                               staleDate: Date().addingTimeInterval(120)),
                pushType: nil
            )
            await log("已创建实时活动（\(network)续签）", level: .info)
        } catch {
            await log("无法创建实时活动（\(network)续签）：\(ErrorDiagnosticFormatter.diagnostic(for: error))", level: .warning)
        }
    }

    private static func log(_ message: String, level: SealLogEntry.Level) async {
        let store = SealAppEnvironment.container?.logStore
        try? await store?.append(category: .renewal, level: level, message: message, code: "SEAL-RENEW-LIVE-001")
        await store?.forceMirrorToDocuments()
    }

    static func update(_ roundID: String, detail: String, completed: Int = 0, total: Int = 0) async {
        guard let activity = activity(roundID) else { return }
        let state = RenewalActivityAttributes.ContentState(title: "正在续签", detail: detail,
            completed: completed, total: total)
        guard activity.content.state != state else { return }
        // ActivityKit owns this handle across executors; only pass it to its update API.
        nonisolated(unsafe) let handle = activity
        await handle.update(.init(state: state, staleDate: Date().addingTimeInterval(120)))
    }

    @discardableResult
    static func finish(_ roundID: String, result: BatchRefreshResult? = nil, detail: String = "请在 Seal 查看续签结果") async -> Bool {
        guard let activity = activity(roundID) else { return false }
        let wasActive = activity.activityState == .active
        let clean = result.map { $0.total > 0 && $0.succeeded == $0.total } ?? false
        let summary = result.map { result in
            clean ? "\(result.succeeded) 个应用已续签" :
                ["\(result.succeeded) 个成功", "\(result.failed) 个失败",
                 result.needsAction > 0 ? "\(result.needsAction) 个需处理" : nil,
                 result.awaitingConfirmation > 0 ? "\(result.awaitingConfirmation) 个待确认" : nil]
                    .compactMap { $0 }.joined(separator: " · ")
        }
        let state = RenewalActivityAttributes.ContentState(title: clean ? "续签完成" : "续签结束",
            detail: summary ?? detail, completed: result?.succeeded ?? 0, total: result?.total ?? 0)
        nonisolated(unsafe) let handle = activity
        await handle.end(.init(state: state, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(clean ? 10 : 60)))
        return wasActive
    }

    private static func activity(_ roundID: String) -> Activity<RenewalActivityAttributes>? {
        Activity<RenewalActivityAttributes>.activities.first { $0.attributes.roundID == roundID && ($0.activityState == .active || $0.activityState == .stale) }
    }
}
