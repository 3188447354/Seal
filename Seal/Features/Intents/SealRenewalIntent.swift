import ActivityKit
import AppIntents
import CryptoKit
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
        if try await RequiresCellularRenewalIntent.resolveNetwork() {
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

/// The installed shortcut passes a request UUID to its initial inspection.
/// Later network-specific actions have no input parameter, so keep the selected
/// apps bound to that inspected request until one of those actions starts.
struct RenewalShortcutHandoff: Codable, Equatable, Sendable {
    let id: UUID
    let appIDs: [UUID]?
    let createdAt: Date
    private(set) var inspected = false
    private(set) var started = false

    mutating func inspect(_ input: UUID?, now: Date) -> Bool {
        guard !started, !inspected, (0..<60).contains(now.timeIntervalSince(createdAt)),
              appIDs == nil ? input == nil : (input == id && appIDs?.isEmpty == false) else { return false }
        inspected = true
        return true
    }

    func isCurrent(at now: Date) -> Bool {
        (0..<90).contains(now.timeIntervalSince(createdAt))
    }

    mutating func claim(now: Date) -> Bool {
        guard isCurrent(at: now),
              !started, appIDs == nil || (inspected && appIDs?.isEmpty == false) else { return false }
        started = true
        return true
    }
}

/// Keep public deep links unchanged. A signed copy must never inherit the
/// original app's private return scheme when both copies are installed.
enum SealShortcutCallback {
    private static let prefix = "seal-renew-"

    static func scheme(for identifier: String) -> String {
        let digest = SHA256.hash(data: Data(identifier.lowercased().utf8))
        return prefix + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func rewrite(_ types: inout [[String: Any]], for identifier: String) {
        guard let index = types.firstIndex(where: {
            ($0["CFBundleURLSchemes"] as? [String])?.contains("seal") == true
        }) else { return }
        for offset in types.indices {
            guard var list = types[offset]["CFBundleURLSchemes"] as? [String] else { continue }
            list.removeAll { $0.lowercased().hasPrefix(prefix) }
            if offset == index { list.append(scheme(for: identifier)) }
            types[offset]["CFBundleURLSchemes"] = list
        }
    }

    static var current: String {
        let bundle = Bundle.main
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let registered = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        return resolve(identifier: bundle.bundleIdentifier ?? "", registered: registered)
    }

    static func resolve(identifier: String, registered: [String]) -> String {
        let expected = scheme(for: identifier)
        if registered.contains(expected) { return expected }
        // A pre-upgrade Seal signer appended this per-ID scheme but left
        // the original template's private callback in the new copy.
        let legacy = identifier.replacingOccurrences(of: ".", with: "-").lowercased()
        if !legacy.isEmpty, registered.contains(where: { $0.lowercased() == legacy }) {
            return legacy
        }
        // External signers sometimes change only CFBundleIdentifier.
        return registered.first { $0.hasPrefix(prefix) } ?? "seal"
    }

    static func accepts(_ url: URL) -> Bool {
        guard url.host?.lowercased() == AutomaticRenewalShortcut.callbackHost,
              let scheme = url.scheme?.lowercased() else { return false }
        return scheme == current || scheme == "seal"
    }
}

enum AutomaticRenewalShortcut {
    static let name = "Seal 自动续签"
    static let callbackHost = "renew-shortcut-result"
    static let setupHelp = "确认指令名为「Seal 自动续签」，末尾不带数字。编辑指令，在「连接」和「断开」两处选同一个回环 VPN，按提示允许访问「设置」。"

    static var editorURL: URL? {
        var url = URLComponents()
        url.scheme = "shortcuts"
        url.host = "open-shortcut"
        url.queryItems = [URLQueryItem(name: "name", value: name)]
        return url.url
    }

    enum Outcome: String, CaseIterable {
        case success, error, cancel
    }

    static func runURL(
        id: UUID, includesRequestID: Bool = false, callbackScheme: String = SealShortcutCallback.current
    ) -> URL? {
        var request = URLComponents()
        request.scheme = "shortcuts"
        request.host = "x-callback-url"
        request.path = "/run-shortcut"
        request.queryItems = [URLQueryItem(name: "name", value: name)]
            + Outcome.allCases.map { outcome in
                URLQueryItem(
                    name: "x-" + outcome.rawValue,
                    value: "\(callbackScheme)://\(callbackHost)?id=\(id.uuidString)&outcome=\(outcome.rawValue)"
                )
            }
        if includesRequestID {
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

/// One foreground installation. Only a verified result for the original app
/// may release the selected external VPN. Never infer success from an exit URL.
struct InstallationVPNRun {
    enum Completion: Equatable { case answerExisting, stayInSeal, checkWiFiCleanup }

    static func completion(hasRequest: Bool, isRenewal: Bool) -> Completion {
        if hasRequest { return .answerExisting }
        return isRenewal ? .stayInSeal : .checkWiFiCleanup
    }

    enum RestoreMode {
        case compatibility, observe, trial

        static var current: Self {
            #if DEBUG && SEAL_SHARED_TUNNEL_TRIAL
            return .trial
            #elseif SEAL_LEGACY_CELLULAR_RESTORE
            return .compatibility
            #else
            return .observe
            #endif
        }

        func permits(_ kind: CellularTunnelEvidence.Kind, legacy: Bool) -> Bool {
            // A different live tunnel cannot be controlled by the old request.
            guard kind != .changed else { return false }
            return legacy || (self == .trial && kind == .shared)
        }
    }

    enum Path { case wifi, cellular, cleanup }
    let id: UUID
    let appID: UUID
    let path: Path
    let startedAt = ContinuousClock.now
    private(set) var verified: Bool?
    private(set) var decided = false
    private(set) var returned = false
    var receivedPlan = false
    static let cellularRestoreDelay: Duration = .seconds(12)
    var supportsResultCheck = false
    private(set) var releasedCellularEarly = false
    var beforePause: CellularTunnelEvidence?
    var observedAttempt: UUID?
    private(set) var restorationPending = false

    mutating func requestedPause(request: UUID, evidence: CellularTunnelEvidence?) {
        guard id == request, path == .cellular, !returned, !decided, !restorationPending else { return }
        restorationPending = true
        beforePause = evidence
    }

    mutating func confirmRestoration(request: UUID) {
        guard request == id else { return }
        restorationPending = false
    }

    /// Finish just the data-off step. This must never grant VPN disconnect
    /// permission, confirm installation, or cause another submission.
    mutating func releaseCellularIfStalled(
        request: UUID, app: UUID, submittedAt: ContinuousClock.Instant,
        sharedTunnel: Bool, now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard request == id, app == appID, path == .cellular, receivedPlan, supportsResultCheck, restorationPending,
              !returned, !decided, !expired, verified == nil, !releasedCellularEarly,
              sharedTunnel, submittedAt >= startedAt, now - submittedAt >= Self.cellularRestoreDelay else { return false }
        releasedCellularEarly = true
        return true
    }

    var expired: Bool { startedAt.duration(to: .now) >= .seconds(900) }

    mutating func finish(app: UUID, installed: Bool, cancelled: Bool) {
        guard app == appID, verified == nil, !returned else { return }
        verified = installed && !cancelled
    }

    // Keep the terminal state until the next signing operation. A late success
    // must never launch a second shortcut after cancellation or an early exit.
    mutating func markReturned() {
        returned = true
        if verified == nil { verified = false }
    }

    mutating func consume(request: UUID, mode: String, ticket: String) -> Bool {
        guard id == request, !decided, !returned else { return false }
        defer { decided = true }
        return shouldDisconnect(request: request, mode: mode, ticket: ticket)
    }

    func shouldDisconnect(request: UUID, mode: String, ticket: String) -> Bool {
        guard id == request, !decided, !returned, !restorationPending, verified == true, !expired, mode == "disconnect" else { return false }
        if path == .cleanup { return ticket == "install-cleanup" }
        return ticket == "install-connect" || ticket == "install-keep"
    }
}

/// The remote pairing service can be offline until cellular data is paused.
/// Check the tunnel route first. The installation channel still verifies device identity.
enum InstallationVPN {
    // An idle utun or stale host route alone must not skip the Connect action.
    static func hasReachableService() async -> Bool {
        guard let interfaces = await DeviceTunnelLink.shortcutTunnelSnapshot(),
              !interfaces.isEmpty else { return false }
        return await LocalDevVPNOnDemandActivator().probeTunnel()
    }

    @MainActor
    static func prepare(retryExternal: Bool) async -> String {
        let action: String
        let message: String
        if SealVPNRoutePolicy.usesBuiltInTunnel {
            action = "install-internal"
            message = "请求连接内置回环"
            await SealPacketTunnelController.shared.prepareForDeviceWork()
        } else if !retryExternal, await hasReachableService() {
            action = "install-keep"
            message = "设备服务可达，复用现有回环"
        } else {
            action = "install-connect"
            message = "请求快捷指令连接指定 VPN"
        }
        try? await SealAppEnvironment.container?.logStore?.append(category: .installation,
            message: "安装回环：\(message)")
        return action
    }

    static func waitForReachableServiceAfterError() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            guard !Task.isCancelled else { return false }
            if await hasReachableService() { return true }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return false }
        } while ContinuousClock.now < deadline
        return false
    }

    static func waitForRoute(cellular: Bool = false) async -> CellularTunnelEvidence? {
        let deadline = ContinuousClock.now + .seconds(cellular ? 12 : 8)
        var previous: CellularTunnelEvidence?
        repeat {
            guard !Task.isCancelled else { return nil }
            let route = await DeviceTunnelLink.cellularTunnelEvidence()
            let ready = route.hasStandardRoute ? true : await hasReachableService()
            if ready, let previous, (!cellular || previous.link == route.link) {
                return Task.isCancelled ? nil : route
            }
            previous = ready ? route : nil
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        } while ContinuousClock.now < deadline
        return nil
    }
}

struct CellularInstallationShortcutIntent: AppIntent {
    static let title: LocalizedStringResource = "继续 Seal 蜂窝安装"
    static let openAppWhenRun = false

    @Parameter(title: "安装凭据", default: "")
    var token: String
    @Parameter(title: "安装步骤")
    var step: String
    @Parameter(title: "支持安装结果核对", default: false)
    var supportsInstallationResult: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let input = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = await shortcutRenewalModel()
        let result = await model?.cellularInstallationShortcutStep(
            token: input, step: step, supportsInstallationResult: supportsInstallationResult
        )
        return .result(value: result ?? "finish")
    }
}

struct RequiresCellularRenewalIntent: AppIntent {
    static let title: LocalizedStringResource = "判断 Seal 续签网络"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: try await Self.resolveNetwork())
    }

    static func resolveNetwork() async throws -> Bool {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                return try await requiresCellularRenewal()
            } catch let failure as ImportFailure where failure.code == "SEAL-RENEW-NETWORK" {
                // A path may disappear briefly when the tunnel starts.
            } catch is HardTimeout.TimeoutError {
                // A missing path callback is not evidence of a Wi-Fi connection.
            }
            if attempt == 0 { try await Task.sleep(for: .seconds(1)) }
        }
        try Task.checkCancellation()
        throw unknownNetwork
    }

    static func requiresCellularRenewal(rechecking: Bool = false) async throws -> Bool {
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
            // Inspection has already waited for both the initial network and VPN.
            if rechecking { return true }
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
            return .result(value: result.shortcutSummary)
        } catch {
            // Return failures as values so Shortcuts still runs its unconditional cellular On action.
            let reason = (error as? ImportFailure)?.reason ?? error.localizedDescription
            return .result(value: "续签未完成：\(reason)")
        }
    }
}

// An active interface does not identify the VPN selected in Shortcuts.
struct ShortcutVPNRun {
    private var ticket: String?
    private var connect = false
    private var verified = false
    private var managedDisconnect = false
    private var connectionActionCompleted = false

    mutating func prepare(hasWork: Bool, active: Set<String>?, firstUse: Bool, mode: String = "") -> String {
        let id = UUID().uuidString
        // An overlapping empty probe must not replace a run awaiting its result.
        if !hasWork, ticket != nil { return id }
        self = Self()
        ticket = id
        managedDisconnect = mode == "disconnect"
        // Older workflows only supply the switch at the end of the run.
        connect = hasWork && (managedDisconnect || active?.isEmpty == true || (mode.isEmpty && firstUse))
        return id
    }

    func shouldConnect(_ id: String) -> Bool {
        ticket == id && connect
    }

    mutating func observedConnectAction(_ id: String) {
        if shouldConnect(id) { connectionActionCompleted = true }
    }

    enum Decision: String {
        case expired = "本轮已失效，保留连接"
        case disabled = "开关关闭，保留连接"
        case incomplete = "本轮未确认全部成功，保留连接"
        case noConnection = "未完成指定 VPN 连接动作，保留连接"
        case disconnect = "全部续签成功，请求断开指定 VPN"
    }

    mutating func consumePlan(_ id: String) -> Decision {
        guard ticket == id else { return .expired }
        defer { self = Self() }
        guard managedDisconnect else { return .disabled }
        guard verified else { return .incomplete }
        return connectionActionCompleted ? .disconnect : .noConnection
    }

    mutating func finish(_ id: String, verified: Bool) {
        guard ticket == id else { return }
        self.verified = verified
    }

    mutating func consume(_ id: String, disconnect: Bool) -> Bool {
        guard ticket == id else { return false }
        defer { self = Self() }
        return disconnect && verified
    }
}

@MainActor private var shortcutVPNRun = ShortcutVPNRun()

// Records completion of the native action only. Only Shortcuts controls permission.
private let renewalVPNConnectCompleted = "seal.shortcut.vpn.connectCompleted.v1"

// The first visible action is a pure preference. It never opens a connection
// or resets a pending run when the same shortcut is used for installation.
struct RenewalVPNModeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "签名或续签成功后自动断开 VPN"
    static let openAppWhenRun = false
    @Parameter(title: "签名或续签成功后自动断开 VPN", default: true) var disconnect: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("签名或续签成功后自动断开 VPN \(\.$disconnect)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: disconnect ? "disconnect" : "keep")
    }
}

struct PrepareRenewalVPNIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "检查是否需要连接 VPN"
    static let openAppWhenRun = false
    @Parameter(title: "续签后的 VPN 操作", default: "") var vpnMode: String

    @Parameter(title: "操作类型", default: "renew") var route: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        // An installation has an active signing lease. Never consume or reset a renewal ticket.
        if route == "cleanup" { return .result(value: "install-cleanup") }
        if route == "install" {
            let retry = SealAppEnvironment.container?.appsViewModel.requiresWiFiVPNReconnect == true
            let action = await InstallationVPN.prepare(retryExternal: retry)
            try Task.checkCancellation()
            return .result(value: action)
        }
        guard route == "renew" else { return .result(value: "skip") }
        guard let model = await shortcutRenewalModel() else {
            throw ImportFailure(title: "Seal 尚未就绪", reason: "无法检查续签队列。",
                                recovery: "打开 Seal 后重新运行快捷指令。", code: "SEAL-RENEW-CELLULAR")
        }
        let work = try await model.hasShortcutVPNWork()
        var active = vpnMode == "disconnect" ? nil : await DeviceTunnelLink.shortcutTunnelSnapshot()
        if work, active?.isEmpty == false, !SealVPNRoutePolicy.usesBuiltInTunnel,
           !(await InstallationVPN.hasReachableService()) {
            // Reassert the configured connection without toggling an unrelated VPN.
            active = []
        }
        try Task.checkCancellation()
        let firstUse = !UserDefaults.standard.bool(forKey: renewalVPNConnectCompleted)
        let id = shortcutVPNRun.prepare(hasWork: work, active: active, firstUse: firstUse, mode: vpnMode)
        let plan = !work ? "预检跳过连接" : (shortcutVPNRun.shouldConnect(id) ? "请求连接指定 VPN" : "沿用当前连接")
        let mode = vpnMode.isEmpty ? "旧版" : (vpnMode == "disconnect" ? "开启" : "关闭")
        try? await SealAppEnvironment.container?.logStore?.append(category: .renewal,
            message: "快捷指令 VPN（\(id.prefix(8))）自动断开\(mode)，\(plan)")
        return .result(value: id)
    }
}

struct RenewalVPNConnectionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "续签前的 VPN 操作"
    static let openAppWhenRun = false
    @Parameter(title: "本轮连接") var vpnTicket: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try Task.checkCancellation()
        let connect = vpnTicket == "install-connect" || shortcutVPNRun.shouldConnect(vpnTicket)
        return .result(value: connect ? "connect" : "keep")
    }
}

struct ObserveRenewalVPNIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "等待本轮 VPN 连接"
    static let openAppWhenRun = false
    @Parameter(title: "本轮连接") var vpnTicket: String

    @MainActor
    func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        if vpnTicket == "install-connect" { return .result() } // inspect waits for the route.
        shortcutVPNRun.observedConnectAction(vpnTicket)
        let deadline = ContinuousClock.now + .seconds(6)
        var previous: Set<String>?
        repeat {
            try Task.checkCancellation()
            let active = await DeviceTunnelLink.shortcutTunnelSnapshot()
            // The tunnel may still be acquiring its addresses when Connect returns.
            guard let active else { break }
            if !active.isEmpty, previous == active {
                if shortcutVPNRun.shouldConnect(vpnTicket) {
                    UserDefaults.standard.set(true, forKey: renewalVPNConnectCompleted)
                }
                break
            }
            previous = active
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        // Device reachability and identity are checked by the renewal channel,
        // including the offline write stage on cellular.
        return .result()
    }
}

struct FinishRenewalVPNIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "核对操作结果与 VPN 设置"
    static let openAppWhenRun = false
    @Parameter(title: "本轮连接") var vpnTicket: String

    @Parameter(title: "安装凭据", default: "") var installationID: String
    @Parameter(title: "自动断开设置", default: "") var vpnMode: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        try Task.checkCancellation()
        if vpnTicket.hasPrefix("install-") {
            guard let id = UUID(uuidString: installationID.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let model = SealAppEnvironment.container?.appsViewModel else { return .result(value: "keep") }
            let close = await model.consumeInstallationVPN(id: id, mode: vpnMode, ticket: vpnTicket)
            try Task.checkCancellation()
            return .result(value: close ? "disconnect" : "keep")
        }
        let decision = shortcutVPNRun.consumePlan(vpnTicket)
        let label = UUID(uuidString: vpnTicket)?.uuidString.prefix(8) ?? "无效"
        try? await SealAppEnvironment.container?.logStore?.append(category: .renewal,
            message: "快捷指令 VPN（\(label)）\(decision.rawValue)")
        try Task.checkCancellation()
        if decision == .disconnect { SealPacketTunnelController.shared.expectShortcutDisconnect() }
        return .result(value: decision == .disconnect ? "disconnect" : "keep")
    }
}

struct ShouldDisconnectRenewalVPNIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "检查续签后是否断开 VPN"
    static let openAppWhenRun = false
    @Parameter(title: "本轮连接") var vpnTicket: String
    @Parameter(title: "全部续签成功后自动断开 VPN", default: false) var disconnect: Bool

    // Installed shortcuts expect the original Boolean output.
    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let allowed = try await RenewalVPNDecisionIntent.shouldDisconnect(vpnTicket, disconnect: disconnect)
        return .result(value: allowed)
    }
}

struct RenewalVPNDecisionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "续签后的 VPN 操作"
    static let openAppWhenRun = false
    @Parameter(title: "本轮连接") var vpnTicket: String
    @Parameter(title: "全部续签成功后自动断开 VPN", default: true) var disconnect: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("全部续签成功后自动断开 VPN \(\.$disconnect)") {
            \.$vpnTicket
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let allowed = try await Self.shouldDisconnect(vpnTicket, disconnect: disconnect)
        // A nonempty Boolean output can still be false. Require an exact text match in Shortcuts.
        return .result(value: allowed ? "disconnect" : "keep")
    }

    @MainActor
    fileprivate static func shouldDisconnect(_ vpnTicket: String, disconnect: Bool) async throws -> Bool {
        try Task.checkCancellation()
        let allowed = shortcutVPNRun.consume(vpnTicket, disconnect: disconnect)
        let decision = !disconnect ? "开关关闭，保留连接" : (allowed ? "全部续签成功，请求断开指定 VPN" : "本轮未确认全部成功，保留连接")
        let store = SealAppEnvironment.container?.logStore
        try? await store?.append(category: .renewal, message: "快捷指令 VPN：\(decision)")
        try Task.checkCancellation()
        if allowed { SealPacketTunnelController.shared.expectShortcutDisconnect() }
        return allowed
    }
}

struct RenewWiFiAndWaitIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Wi-Fi 续签并等待结果"
    static let openAppWhenRun = false

    @Parameter(title: "本轮连接", default: "") var vpnTicket: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let model = await shortcutRenewalModel(action: "wifi")
        let succeeded = await model?.renewOnWiFiAndWaitForShortcut() ?? false
        shortcutVPNRun.finish(vpnTicket, verified: succeeded && !Task.isCancelled)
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
        guard let viewModel = await shortcutRenewalModel(),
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
        guard let viewModel = await shortcutRenewalModel() else { return .result(value: false) }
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
        let advanced = await shortcutRenewalModel()?.advanceStagedCellularRenewalForShortcut(token: token)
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
        guard phase != nil else { return .result(value: "finish") }
        if phase == "restore" {
            guard supportsOnlineRestoration else { return .result(value: "finish") }
            if step == "restore",
               await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6),
               await model.confirmStagedCellularRestorationForShortcut(token: token) {
                model.cellularShortcutRetries.reset(token: token)
                return .result(value: "online")
            }
            if step == "restore", !model.cellularShortcutRetries.allowRetry(token: token) {
                return .result(value: "finish")
            }
            try await Task.sleep(for: .seconds(2))
            return .result(value: "restore")
        }
        switch (step, phase) {
        case ("inspect", "prepare"):
            return .result(value: "online")
        case ("inspect", "write"), ("online", "write"):
            let marked = await model.markStagedCellularOfflineForShortcut(token: token)
            if !marked {
                guard model.cellularShortcutRetries.allowRetry(token: token) else { return .result(value: "finish") }
                try await Task.sleep(for: .seconds(2))
            }
            return .result(value: marked ? "offline" : "online")
        case ("online", "prepare"):
            let outcome = await model.advanceStagedCellularRenewalForShortcut(token: token)
            if outcome == .retryOnline || outcome == .retryChannel {
                guard model.cellularShortcutRetries.allowRetry(token: token) else { return .result(value: "finish") }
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
                guard model.cellularShortcutRetries.allowRetry(token: token) else { return .result(value: "finish") }
                return .result(value: "offline")
            }
            let outcome = await model.advanceStagedCellularRenewalForShortcut(token: token)
            if outcome == .retryChannel {
                guard model.cellularShortcutRetries.allowRetry(token: token) else { return .result(value: "finish") }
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

    @Parameter(title: "本轮连接", default: "") var vpnTicket: String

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
        let result = await model.finishStagedCellularRenewalForShortcut(token: token)
        shortcutVPNRun.finish(vpnTicket, verified: result.verified && !Task.isCancelled)
        return .result(value: result.message)
    }
}

struct NeedsStagedCellularRestorationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "检查蜂窝续签是否需要恢复网络"
    static let openAppWhenRun = false

    @Parameter(title: "续签凭据", default: "")
    var token: String

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let interruptedToken = SigningCoordinator.savedCellularRestorationToken() else {
            guard token.isEmpty, let model = SealAppEnvironment.container?.appsViewModel,
                  let id = model.interruptedInstallationRestorationID() else { return .result(value: false) }
            if await DeviceTunnelLink.hasUsableCellular() {
                model.confirmInstallationRestoration(id: id)
                return .result(value: false)
            }
            guard await RequiresCellularRenewalIntent.waitForCellularPath(available: false, timeout: 2) else {
                return .result(value: false)
            }
            return .result(value: !Task.isCancelled && model.interruptedInstallationRestorationID() == id)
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
        let installation = model.interruptedInstallationRestorationID()
        guard await RequiresCellularRenewalIntent.waitForCellularPath(available: true, timeout: 6),
              !Task.isCancelled else { return .result(value: false) }
        if let installation { model.confirmInstallationRestoration(id: installation) }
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
    nonisolated static func endSuperseded(_ roundID: String) async {
        // Acquire and end the SDK handle on the same executor. Only the round ID
        // crosses the MainActor boundary, never ActivityKit's non-Sendable handle.
        guard let activity = Activity<RenewalActivityAttributes>.activities.first(where: {
            $0.attributes.roundID == roundID && ($0.activityState == .active || $0.activityState == .stale)
        }) else { return }
        await activity.end(nil, dismissalPolicy: .immediate)
        await log("旧续签轮已被新轮替代，旧实时活动已结束", level: .info)
    }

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
