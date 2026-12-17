import CryptoKit
import Foundation
import os
@preconcurrency import Minimuxer

/// `stageAndInstall` has no cancellation API. Keep one native install command in flight
/// process-wide even when its Swift waiter times out or is cancelled; the semaphore is
/// released only when the synchronous native call actually returns.
private let nativeInstallCommandGate = DispatchSemaphore(value: 1)
private let nativeInstallSubmissionProgress = 1.01

private func installCommandAlreadyRunningFailure() -> ImportFailure {
    ImportFailure(
        title: "上一次安装仍在进行中",
        reason: "设备端上一条安装命令尚未返回，本次没有重复下发。",
        recovery: "等待设备完成安装后刷新列表，再决定是否重试",
        code: "SEAL-INSTALL-738",
        condition: .installationStillRunning,
        action: .checkInstallationResult,
        retryDisposition: .waitForInFlightWork,
        operation: .install,
        origin: .installer
    )
}

/// 自替换安装的「单飞」闸门。
///
/// 2026-09-16 真机日志（Seal-log(8)）显示：`19:43:50` 提交了一笔自替换安装，
/// `19:45:51` 又提交了一笔 —— 间隔只有 91 秒，而第一笔的 `stageAndInstall`
/// **根本没有返回**。`Minimuxer.stageAndInstall` 是同步阻塞 FFI，没有取消机制，
/// 于是同一个 Bundle ID 上会同时存在两个 installd 安装命令，正是 R05 要防的
/// 「第二次安装」（表现为 `ApplicationVerificationFailed`、白图标、装到一半的应用）。
///
/// 抽成纯类型是为了能单测：**超时不得放行第二次安装**（底下那次很可能还在跑），
/// 只有安装真的返回、或真的抛错（非超时）才解锁。
struct SelfReplacementInstallGate {
    private(set) var isInFlight = false

    /// 取闸。返回 `false` 表示已有安装在进行中，调用方必须直接拒绝本次请求。
    mutating func acquire() -> Bool {
        guard isInFlight == false else { return false }
        isInFlight = true
        return true
    }

    /// 归还闸。`timedOut` 为真时**保持置位**：超时只代表上层不再等待，
    /// 底层同步 FFI 很可能仍在设备端执行；此时放行第二次安装就是在制造并发安装。
    mutating func release(timedOut: Bool) {
        guard timedOut == false else { return }
        isInFlight = false
    }
}

/// RSD 的暂存区绑定同一条隧道会话，必须使用 Rust 合并入口；Lockdown 不存在 RSD
/// 暂存区，必须依次走 AFC + installation_proxy。若两者混用，17.0–17.3.1 会直接
/// 调到没有 RPPairing 文件的 Rust FFI，安装和续签均无法开始。
enum PairingInstallTransport: Equatable {
    case remotePairing
    case lockdown
}

func pairingInstallTransport(isRemotePairing: Bool) -> PairingInstallTransport {
    isRemotePairing ? .remotePairing : .lockdown
}

/// Requests are counted on the channel actor. Never cancel a native call to change owners.
struct DeviceStartPriority {
    private(set) var activeRequests = 0

    mutating func enter() { activeRequests += 1 }
    mutating func leave() { activeRequests -= 1 }

    func shouldYield(passiveStart: Bool, checkingInstallation: Bool) -> Bool {
        activeRequests > 0 && passiveStart && checkingInstallation
    }

    static func freshIdentity(age: TimeInterval) -> Bool {
        age >= 0 && age < 5
    }
}

private enum DeviceRoutePreference: String, Equatable {
    case automatic = "自动选路"
    case directFirst = "先尝试 RemotePairing 直连"
    case tunnelOnly = "仅尝试设备隧道"
    case cellularOffline = "蜂窝场景本机设备连接"
    case cellularDeveloperService = "无 Wi-Fi 开发服务回环隧道"
}

private enum DeviceRouteKind: String, Sendable {
    case unavailable = "未选出可用路径"
    case directRemotePairing = "RemotePairing 直连"
    case directLockdown = "本机 Lockdown 直连"
    case externalTunnel = "设备隧道"
    case builtInTunnel = "Seal 内置隧道"
    case simulator = "模拟器"
}

private struct InstallChannelDiagnosisAttempt: Sendable {
    let diagnostics: InstallChannelDiagnostics
    let routeKind: DeviceRouteKind
    let verifiedRouteSignature: String?
    var usedLockdownFallback = false

    var hasCurrentRoute: Bool {
        routeKind == .simulator || verifiedRouteSignature == DeviceTunnelLink.connectionSignature
    }

    var verifiedPhoneIdentifier: String? {
        guard diagnostics.failure == nil else { return nil }
        let matched = diagnostics.steps.contains { $0.kind == .pairingMatch && $0.status == .passed }
        return PairingValidationStartPolicy.verifiedIdentifier(
            diagnostics.deviceIdentifier, matched: matched, currentRoute: hasCurrentRoute
        )
    }
}

/// ⚠️ `progress` **必须带 `@escaping`**（2026-09-21，CI 实报）✗ ——
/// `Minimuxer.stageAndInstall(bundleId:ipaBytes:progress:)` 的参数是 `@escaping`，
/// 而 Swift 的闭包参数**默认 non-escaping** ⇒ 少了它编译失败：
/// `passing non-escaping parameter 'progress' to function expecting an '@escaping' closure`。
/// 本机没有 Swift 工具链，这类错误只在云构建暴露 ⇒ 透传闭包时先看目标签名。
private func installIPAUsingActivePairingTransport(
    bundleID: String,
    ipaData: Data,
    progress: @escaping @Sendable (Double) -> Void
) throws {
    guard nativeInstallCommandGate.wait(timeout: .now()) == .success else {
        throw installCommandAlreadyRunningFailure()
    }
    defer { nativeInstallCommandGate.signal() }

    switch pairingInstallTransport(isRemotePairing: Minimuxer.isRemotePairing) {
    case .remotePairing:
        try Minimuxer.stageAndInstall(bundleId: bundleID, ipaBytes: ipaData, progress: progress)
    case .lockdown:
        try Minimuxer.yeetAppAfc(bundleId: bundleID, ipaBytes: ipaData)
        progress(1.0)
        try Minimuxer.installLockdownIpa(bundleId: bundleID) {
            progress(nativeInstallSubmissionProgress)
        }
    }
}

actor MinimuxerInstallChannel: InstallChannel {
    private var diagnosticSessionRevision: UInt64 = 0
    private struct CellularSubmission {
        let attempt: UUID
        let bundleID: String
        let started: OSAllocatedUnfairLock<ContinuousClock.Instant?>
        let revision: UInt64
        let verifiedHost: String?
    }
    private var cellularSubmission: CellularSubmission?

    func pendingCellularSubmission(for bundleID: String) async -> PendingCellularSubmission? {
        guard let pending = cellularSubmission, pending.bundleID == bundleID,
              let started = pending.started.withLock({ $0 }) else { return nil }
        let sameSession = pending.revision == diagnosticSessionRevision
            && cachedDeviceRouteKind == .externalTunnel && cachedStartRoute == .cellularOffline
            && verifiedTunnelHost?.routeSignature == cachedTunnelRouteSignature
            && verifiedTunnelHost?.host == pending.verifiedHost
        return .init(attempt: pending.attempt, startedAt: started,
                     verifiedHost: sameSession ? pending.verifiedHost : nil)
    }

    private var activeDiagnosticAttempts: Set<String> = []

    private let pairingStore: PairingStore
    private let logDirectory: URL
    private let onDemandActivator: any VPNOnDemandActivating
    private let operationCoordinator: OperationCoordinator?
    /// 安装链路自己的日志出口（可选：测试桩与预览不传）。
    ///
    /// 2026-09-16 之前这条链路**一行日志都没有**：真机日志里 Seal 自替换在
    /// 「签名产物核验通过」之后 93 秒完全空白，既没有「安装调用已返回」，
    /// 也没有任何失败结论 —— 无法区分「还在装」和「已经死了」。
    /// 对照同一天的普通 App 安装：`16:59:06` 开始 → `16:59:13` 就写出
    /// 「签名并安装成功」，只有 7 秒。安装是整条链路里唯一会静默卡死的一段，
    /// 它必须留下日志。
    private let logStore: SealLogStore?
    /// 自替换安装的单飞闸门，见 `SelfReplacementInstallGate`。
    private var selfReplacementGate = SelfReplacementInstallGate()
    private var cachedDeviceIdentifier: String?
    private var cachedDeviceRouteKind: DeviceRouteKind?
    private var lastSuccessfulStart: Date?
    private var cachedTunnelRouteSignature: String?
    private var tunnelRemotePairingPort: UInt16?
    private var verifiedTunnelHost: (host: String, routeSignature: String)?
    private var pairingRouteCredential: SHA256.Digest?
    private var lastAttemptedRouteSignature: String?
    /// 正在进行的通道启动/复核。签名链路、ViewModel 和启动预热会并发请求通道；
    /// 单飞覆盖完整诊断与缓存 RSD 活性探测，避免并发调用分别重复做原生检查。
    private var inFlightStart: Task<String, Error>?
    private var phoneRouteHint: PairingValidationStartPolicy.RouteHint?
    private var inFlightPhonePairing: Task<String, Error>?
    // A real device handshake can drive the status UI, but never satisfy start()'s installation cache.
    private var phoneIdentity: (identifier: String, route: DeviceRouteKind, signature: String, checkedAt: ContinuousClock.Instant)?
    private var inFlightDeveloperServiceStart: Task<String, Error>?
    private var waitingForOfflineStart = 0
    private var startPriority = DeviceStartPriority()

    private func checkProbePriority(requiresInstallationService: Bool) throws {
        try Task.checkCancellation()
        if startPriority.shouldYield(passiveStart: inFlightStartIsPassive,
                                     checkingInstallation: requiresInstallationService) {
            throw CancellationError()
        }
    }
    private var inFlightStartRoute: DeviceRoutePreference?
    private var inFlightStartIsPassive = false
    private var inFlightStartDeadline: ContinuousClock.Instant?
    private var lastDirectProbe: (routeSignature: String, endpoint: RemotePairingServiceEndpoint)?
    private var cachedStartRoute: DeviceRoutePreference?
    private var inFlightManualDiagnosis: Task<InstallChannelDiagnostics, Never>?
    private var lastDiagnosis: InstallChannelDiagnostics?
    private var lastIdentityProbeAt: Date?
    private var lastPairingHealthProbeAt: Date?
    /// 最近一次“拿不到设备标识”的底层错误文本（Rust IdeviceError Debug），用于精准分类，不再黑盒。
    private var lastDiscoveryDetail: String?
    /// 最近一次就绪探测给出的**不就绪原因**（`MinimuxerReadyIssue.rawValue`）。
    ///
    /// 与 `lastDiscoveryDetail` **分开存**：后者是设备/底层错误的**文本**，走
    /// `classifyDiscoveryFailure` 的字符串匹配；这里是就绪判据的**枚举原因**，走
    /// `ChannelReadinessPolicy` 那张唯一分类表。混进同一个字段会让两张表互相污染。
    ///
    /// 为什么必须有它（2026-09-28 真机）：RemotePairing 模式下设备 RSD 端口变化后，
    /// 就绪判据报 `.tunnelUnreachable`；而 `readyDeviceIdentifier()` 过去用裸 `isReady()`
    /// 把原因丢光 ⇒ 最终失败落到 `discoveryFailure(tunnelReachable: true, detail: nil)`
    /// ⇒ 被误报成 `SEAL-INSTALL-708`「设备未响应」⇒ 端口自愈（只认 710）**永不触发**
    /// ⇒ 用户「Wi-Fi 与 LocalDevVPN 都连了」仍然签不上。
    private var lastReadinessIssueRaw: String?
    /// 失败熔断：最近一次诊断失败的时间与错误。
    /// 用途是让批量续签在通道不可用时**只付一次**诊断代价，而不是 N×75s。
    private var lastFailureAt: Date?
    private var lastFailure: Error?

    private static let startHardTimeoutSeconds: Double = 75
    private static let blockingCallTimeoutSeconds: Double = 5.0
    @TaskLocal private static var phoneVerificationDeadline: ContinuousClock.Instant?
    /// 设备标识缓存窗口。签名/续签是一条从「连设备」到「装完」的长会话，
    /// 批量续签在两次 start 之间会隔很久（每个 App 都要签名、申请描述文件），
    /// 原 60s 窗口一过期就整体重跑诊断（reset + 18s RSD 握手 + 36×500ms 轮询），
    /// 于是每个 App 都在「连接设备」卡一下。窗口放宽到整场会话，
    /// 命中仍要求 isReady() 为真，设备真的断开不会用到陈腐缓存。
    private static let cacheWindowSeconds: Double = 900
    private static let pairingHealthRefreshSeconds: TimeInterval = 45
    private static let pairingHealthWindowSeconds: TimeInterval = 60
    /// 诊断失败后的熔断窗口（秒）。
    ///
    /// 批量续签若把前置的「通道可用性判定」拿掉，通道不可用时 N 个 App 会各自
    /// 重跑一遍完整诊断（每个最长 75s）。有了这段窗口，第一个 App 付掉诊断代价，
    /// 后续 App 在窗口内直接拿到同一个错误快速失败。
    ///
    /// 取值 60 秒：需要覆盖「一轮批量里从第一个 App 失败到最后一个 App 尝试」的跨度 ——
    /// 每个 App 失败前还会走一遍申请证书/描述文件，间隔可能到几十秒，窗口太短会在
    /// 中途过期，导致又有一个 App 重跑 75s 诊断。
    ///
    /// 这不会挡住用户的手动重试：用户发起的签名/续签会话（`runSigning` /
    /// `startBatchRefresh` / `refreshSigningChannel`）都会在开始时显式调用
    /// `clearFailureCooldown()`，只有**同一轮批量内部**的连续调用才吃熔断。
    private static let failureCooldownSeconds: TimeInterval = 60

    /// 安装等待的心跳间隔。
    ///
    /// 安装阶段 installd **不回报任何进度**，所以「等待中」和「已死」在日志上
    /// 本来长得一模一样。心跳是这段唯一的活性信号（普通 App 安装实测 7 秒，
    /// 心跳通常不会触发；真机 93 秒静默就是缺了它）。
    ///
    /// ⚠️ **两条安装路径共用这一个常量与同一个 `beginInstallHeartbeat`**。
    /// 2026-09-17 真机（构建 97）：普通安装卡了 **9 分多钟**，日志里从「开始安装」
    /// 到用户导出日志**一行都没有** —— 因为心跳当时只加在**自替换**那条路径上。
    /// 同一条规则只落在两条链路中的一条，正是本仓库反复踩到的形态。
    private static let installHeartbeatNanoseconds: UInt64 = 15_000_000_000

    /// 等待安装返回期间的活性心跳。
    ///
    /// - Parameter label: 进日志的前缀，例如 `安装` / `自替换安装`。
    /// - Returns: 需要在等待结束后 `cancel()` 的任务。
    ///
    /// 刻意做成「返回任务、由调用方 `defer { cancel() }`」而不是包住一段闭包：
    /// 两条路径的等待原语不同（`offThread` 返回 `Result?`，自替换走 `HardTimeout.run`），
    /// 包闭包会把它们各自的语义压平。共用的是**心跳本身**，不是等待方式。
    /// 安装等待「明显超常」的阈值：超过它就在心跳里**多写一条可判读的记录**（只写一次）。
    ///
    /// 这条记录的价值是把「卡在哪儿」从一句笼统的「没有进度回报」里区分出来 ——
    /// 两者的排查方向完全不同：
    ///
    /// - 界面**仍显示上传百分比** ⇒ 卡在**传输**（会话 / 隧道问题）
    /// - 界面显示「**设备正在安装**」⇒ 卡在 **installd**（安装阶段）
    ///
    /// ⚠️ **只记日志、不改变行为**：等待上限按包大小算（小包 804 秒、大包 2400 秒），
    /// 而「慢」与「死」在没有设备端进度信号时无法区分，所以不能据此提前放弃。
    /// 它只是让下一次真机日志可判读。
    ///
    /// ⚠️ 阈值**按本次等待上限算**（2026-09-17 修正）：第一版写死 **120 秒** ——
    /// 那是按「普通小包 7–11 秒」定的，但**大包本来就慢**（抖音 779 MB 的上限是 2400 秒，
    /// 等两分钟完全正常）。写死阈值会对大包报**假警报**，而假警报会把真信号埋掉。
    /// ⇒ 取上限的四分之一：小包 804/4 ≈ 201 秒、抖音 2400/4 = 600 秒。
    private static func abnormalInstallWaitSeconds(budget: Double) -> Double {
        max(120.0, budget / 4.0)
    }

    private func beginInstallHeartbeat(_ label: String, budget: Double) -> Task<Void, Never> {
        let threshold = Self.abnormalInstallWaitSeconds(budget: budget)
        let startedAt = Date()
        return Task.detached(priority: .utility) { [weak self] in
            var didReportAbnormal = false
            while Task.isCancelled == false {
                try? await Task.sleep(nanoseconds: Self.installHeartbeatNanoseconds)
                if Task.isCancelled { return }
                let waited = Int(Date().timeIntervalSince(startedAt))
                await self?.log("\(label)仍在等待：已等待 \(waited) 秒（installd 安装阶段不回报进度）")
                if didReportAbnormal == false, Double(waited) >= threshold {
                    didReportAbnormal = true
                    await self?.log(
                        "\(label)等待已明显超常：已等待 \(waited) 秒"
                        + "（本次等待上限 \(Int(budget)) 秒；普通小包安装约 7–11 秒）。"
                        + "判读：界面仍显示上传百分比 ⇒ 卡在传输；显示「设备正在安装」"
                        + "⇒ 卡在 installd",
                        level: .warning
                    )
                }
            }
        }
    }

    /// 复用缓存通道前，超过这个时长就做一次**有界**的活性探测。
    ///
    /// 60 秒是「批量续签里相邻两个 App 的间隔」量级：比它短的复用**完全跳过**探测，
    /// 保住 `start()` 那 900 秒缓存的意义（不为每个 App 都多问一次设备）。
    private static let cachedSessionProbeThresholdSeconds: TimeInterval = 60

    /// 活性探测的硬上限。探测**自己也不能卡住** —— 它要验证的正是「死连接会阻塞」。
    private static let cachedSessionProbeTimeoutSeconds: Double = 5

    /// **只取证、不改变行为**的缓存会话活性探测（2026-09-17）。
    ///
    /// ## 为什么需要它
    ///
    /// 安装复用 `connect_to_rsd_services` 的**缓存隧道会话**，而这条链路上**没有任何
    /// 一处验证会话在链路上还活着**：
    /// - `start()` 的 900 秒缓存只查 `Minimuxer.ready()` 这个**标志位**；
    /// - `installSignedIPA` 的唯一漏斗 `if !isReady() { start() }` 同样只查标志位
    ///   ⇒ 标志为真时**连 `start()` 都不会调**，更不会重建连接。
    ///
    /// 而本仓自己的注释**三处**都记着这个失败模式：
    /// 「推送大文件后 RSD 连接可能超时断开，**isReady() 只检查 TCP 不检查 RSD 服务**」、
    /// 「RSD 缓存连接可能已随隧道断开；不复位会让重试一直复用死连接」、
    /// 「验证前重置连接，避免用死连接查询」。
    ///
    /// 死会话上跑同步 FFI 不会立刻报错，而是**阻塞到操作系统放弃** ——
    /// 2026-09-17 真机：普通安装静默 **9 分多钟**（等待上限 804 秒），日志里一行都没有，
    /// 而同一次会话里前一次安装只用了 10.7 秒（那次会话是刚建立的）。
    ///
    /// ## 为什么现在**只记日志**
    ///
    /// 真正的补救是重建连接（`Minimuxer.reset()` 内部的
    /// `RustIdevice.invalidateConnection()`；注意 `Install.resetProvider()` **只清
    /// Swift 侧对象、清不掉 Rust 的会话缓存**，所以那个不是杠杆）。
    /// 但 `Minimuxer.reset()` 会拆掉**可能仍在跑**的上一笔安装连接（R05）——
    /// 在拿到「会话确实是死的」这条直接证据之前不动行为。
    /// 这次探测就是为了拿到它：下一次再卡住，日志里会**先**出现这一条。
    private func probeCachedSessionIfStale() async {
        guard let lastStart = lastSuccessfulStart,
              Date().timeIntervalSince(lastStart) > Self.cachedSessionProbeThresholdSeconds else {
            return
        }
        // start() may just have performed this same live UDID query for an older session.
        if let lastIdentityProbeAt, DeviceStartPriority.freshIdentity(age: Date().timeIntervalSince(lastIdentityProbeAt)) {
            return
        }
        let age = Int(Date().timeIntervalSince(lastStart))
        let outcome = await offThread(seconds: Self.cachedSessionProbeTimeoutSeconds) {
            try Minimuxer.fetchUDIDDetailed()
        }
        // 成功路径**不写日志**：每次安装都多一行会把真实信号淹掉（本仓已有一次
        // 「临时脚手架占了 30% 日志」的教训）。
        if case .none = outcome {
            await log(
                "安装前探测：复用已启动 \(age) 秒的缓存会话，"
                + "\(Int(Self.cachedSessionProbeTimeoutSeconds)) 秒无响应（疑似死连接）",
                level: .warning
            )
        } else if case .some(.failure(let error)) = outcome {
            await log(
                "安装前探测：复用已启动 \(age) 秒的缓存会话，查询报错（疑似死连接）—— "
                + Self.diagnostic(error),
                level: .warning
            )
        }
    }

    /// 复用缓存通道前的 **RSD 级**活性判据（2026-09-27）。
    ///
    /// 与 `probeCachedSessionIfStale` 共用同一个探测原语（`fetchUDIDDetailed`）与同一份
    /// 有界预算，区别只在**用途**：那个只记日志（R16 明文要求「没有直接证据之前不动行为」），
    /// 这个**决定 `start()` 要不要复用缓存**。
    ///
    /// 直接证据已经有了：2026-09-27 真机日志里，每一轮后台批量续签都以
    /// `SEAL-PROFILE-363`（「设备端描述文件枚举不可用（通道未就绪或解析失败）」）开场、
    /// 随后整项以 `Minimuxer.MinimuxerError 1`（`NoConnection`）失败，而同一进程里
    /// 几分钟前的前台续签成功 —— 就是「TCP 通、RSD 会话死」。
    ///
    /// 只复用最近 5 秒内同一会话的身份核验。每次启动仍检查服务就绪状态。
    /// age 仅用于报告会话总时长。
    /// ⚠️ 探测**自己也不能卡住**：它要验证的正是「死连接会阻塞」，所以走
    /// `offThread` 的有界包装（`cachedSessionProbeTimeoutSeconds`）。
    private func cachedSessionIsAlive(expectedDeviceIdentifier: String, age: TimeInterval) async -> Bool {
        if let lastIdentityProbeAt, DeviceStartPriority.freshIdentity(age: Date().timeIntervalSince(lastIdentityProbeAt)) {
            return true
        }
        let revision = diagnosticSessionRevision
        let outcome = await offThread(seconds: Self.cachedSessionProbeTimeoutSeconds) {
            try Minimuxer.fetchUDIDDetailed()
        }
        switch outcome {
        case .some(.success(let udid)):
            guard revision == diagnosticSessionRevision, cachedDeviceIdentifier == expectedDeviceIdentifier,
                  PairingDeviceIdentity.matches(udid, expectedDeviceIdentifier) else { return false }
            lastIdentityProbeAt = Date()
            return true
        case .some(.failure(let error)):
            await log(
                "通道缓存复用前探测：会话已启动 \(Int(age)) 秒，查询报错"
                + "（判定为死会话，改为重建连接）—— \(Self.diagnostic(error))",
                level: .warning
            )
            return false
        case .none:
            await log(
                "通道缓存复用前探测：会话已启动 \(Int(age)) 秒，"
                + "\(Int(Self.cachedSessionProbeTimeoutSeconds)) 秒无响应"
                + "（判定为死会话，改为重建连接）",
                level: .warning
            )
            return false
        }
    }

    init(
        pairingStore: PairingStore,
        logDirectory: URL,
        onDemandActivator: any VPNOnDemandActivating = SealVPNOnDemandActivator(),
        logStore: SealLogStore? = nil,
        operationCoordinator: OperationCoordinator? = nil
    ) {
        self.pairingStore = pairingStore
        self.logDirectory = logDirectory
        self.onDemandActivator = onDemandActivator
        self.logStore = logStore
        self.operationCoordinator = operationCoordinator
    }

    func start() async throws -> String {
        try await start(routePreference: .automatic)
    }

    func startForLocalInstallation() async throws -> String {
        await clearFailureCooldown()
        return try await start(routePreference: .automatic)
    }

    func checkExistingConnection(prefersCellularLoopback: Bool) async throws -> String {
        let hasLegacyFallback = !prefersCellularLoopback && Self.usesDesktopPairing
            && DeviceTunnelLink.isInterfacePresent
            ? (try? await pairingStore.lockdownFallbackContents()) != nil : false
        return try await start(routePreference: prefersCellularLoopback ? .cellularOffline : .automatic,
                               timeout: hasLegacyFallback ? 25 : 15, allowsTunnelRecovery: false)
    }

    /// Overlap the existing tunnel reachability check with PIN entry. Never
    /// start the muxer or touch the old pairing while the prompt is open.
    func preparePhonePairingRoute() async {
        phoneRouteHint = nil
        guard DeviceTunnelLink.isInterfacePresent else { return }
        let signature = DeviceTunnelLink.connectionSignature
        let port = tunnelRemotePairingPort ?? Minimuxer.remotePairingPort
        let hosts = await onDemandActivator.reachableDeviceHosts(port: port)
        guard !Task.isCancelled, signature == DeviceTunnelLink.connectionSignature else { return }
        phoneRouteHint = .init(signature: signature, port: port, hosts: hosts, checkedAt: .now)
    }

    func verifyPhonePairing() async throws -> String {
        if let pending = inFlightPhonePairing { return try await pending.value }
        startPriority.enter()
        defer { startPriority.leave() }
        let previousStart = inFlightStart
        let previousDiagnosis = inFlightManualDiagnosis
        let previousDeveloperStart = inFlightDeveloperServiceStart
        let task = Task {
            _ = try? await previousStart?.value
            _ = await previousDiagnosis?.value
            _ = try? await previousDeveloperStart?.value
            try Task.checkCancellation()
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            let attempt = try await withHardTimeout(seconds: 15) {
                try await Self.$phoneVerificationDeadline.withValue(deadline) {
                    let first = try await self.phonePairingAttempt()
                    guard let failure = first.diagnostics.failure,
                          DeviceChannelTransientPolicy.isTransientChannelFailure(failure),
                          ContinuousClock.now.duration(to: deadline) > .milliseconds(700) else { return first }
                    try await Task.sleep(for: .milliseconds(200))
                    return try await self.phonePairingAttempt()
                }
            }
            try Task.checkCancellation()
            if let failure = attempt.diagnostics.failure { throw failure }
            guard let identifier = attempt.verifiedPhoneIdentifier else { throw Self.channelNotReadyFailure }
            if let signature = attempt.verifiedRouteSignature {
                phoneIdentity = (identifier, attempt.routeKind, signature, .now)
                lastAttemptedRouteSignature = signature
            }
            return identifier
        }
        inFlightPhonePairing = task
        defer {
            inFlightPhonePairing = nil
            phoneRouteHint = nil
        }
        return try await task.value
    }

    private func phonePairingAttempt() async throws -> InstallChannelDiagnosisAttempt {
        // HardTimeout 在独立任务中运行，在这里设置作用域，避免每个探测步骤重写完整日志。
        try await DeviceConnectionLogContext.$batchesPairingLogs.withValue(true) {
            try await diagnoseWithRouteRecovery(
                routePreference: .automatic, requiresInstallationService: false, allowsTunnelRecovery: false
            )
        }
    }

    func startForJIT(reconnect: Bool) async throws -> String {
        let pairing = try await pairingStore.current()
        if pairing?.isRemotePairing == true {
            return try await startForDeveloperService(reconnect: reconnect)
        }
        if reconnect { await resetConnection(reason: #function) }
        await clearFailureCooldown()
        return try await start()
    }

    func startForLocationSimulation() async throws -> String {
        try await startForDeveloperService(reconnect: false)
    }

    func startForLocationRestoration() async throws -> String {
        try await startForDeveloperService(reconnect: true)
    }

    // DVT location and JIT share a verified RemotePairing route. Their callers
    // separately check the developer service they need after the handshake.
    private func startForDeveloperService(reconnect: Bool) async throws -> String {
        await SealPacketTunnelController.shared.prepareForDeviceWork()
        if let pending = inFlightPhonePairing { _ = try? await pending.value }
        if let pending = inFlightDeveloperServiceStart { return try await pending.value }
        if let pending = inFlightStart { _ = try? await pending.value }
        if let pending = inFlightManualDiagnosis { _ = await pending.value }
        if let pending = inFlightDeveloperServiceStart { return try await pending.value }
        try Task.checkCancellation()

        let task = Task {
            if reconnect {
                #if !targetEnvironment(simulator)
                Minimuxer.invalidateRemotePairingConnection()
                #endif
                self.invalidateCachedSession()
            }
            #if !targetEnvironment(simulator)
            if !reconnect, self.cachedDeviceIdentifier != nil, !Minimuxer.isRemotePairing {
                // The developer service uses RemotePairing and can replace the legacy installation session.
                self.invalidateCachedSession()
            }
            #endif
            let route: DeviceRoutePreference = await DeviceTunnelLink.hasUsableWiFi() ? .automatic : .cellularDeveloperService
            let attempt = try await withHardTimeout(seconds: Self.startHardTimeoutSeconds) {
                let attempt = try await self.diagnoseWithRouteRecovery(
                    routePreference: route, requiresInstallationService: false
                )
                #if !targetEnvironment(simulator)
                if route == .automatic, let failure = attempt.diagnostics.failure,
                   DeviceChannelTransientPolicy.isTransientChannelFailure(failure),
                   let local = try await self.diagnoseDeveloperServiceLoopbackCandidates() {
                    return local
                }
                #endif
                return attempt
            }
            if let failure = attempt.diagnostics.failure { throw failure }
            guard let udid = attempt.diagnostics.deviceIdentifier else { throw Self.channelNotReadyFailure }
            return udid
        }
        inFlightDeveloperServiceStart = task
        defer { inFlightDeveloperServiceStart = nil }
        return try await task.value
    }

    func startForCellularInstallation(briefly: Bool) async throws -> String {
        recordConnectionStep("开始连接设备（蜂窝签名或续签）")
        do {
            let identifier = try await establishCellularInstallationConnection(briefly: briefly)
            recordConnectionStep("设备连接已验证（蜂窝签名或续签）")
            return identifier
        } catch {
            let code = (error as? ImportFailure)?.code
            let reason = code.map { "（\($0)）" } ?? ""
            recordConnectionStep("设备连接未完成（蜂窝签名或续签）\(reason)")
            throw error
        }
    }

    private func establishCellularInstallationConnection(briefly: Bool) async throws -> String {
        if let pending = inFlightStart, briefly, !inFlightStartIsPassive, inFlightStartRoute == .cellularOffline {
            let identifier = try await withHardTimeout(seconds: 5) { try await pending.value }
            guard hasCurrentCachedRoute else { throw Self.channelNotReadyFailure }
            return identifier
        }
        await clearFailureCooldown()
        return try await start(routePreference: .cellularOffline, timeout: briefly ? 5 : 30)
    }

    func startForCellularRenewal() async throws -> String {
        try await startForCellularInstallation(briefly: false)
    }

    func startForStagedCellularRenewal() async throws -> String {
        try await startForCellularInstallation(briefly: false)
    }

    private func start(
        routePreference: DeviceRoutePreference,
        timeout: Double = startHardTimeoutSeconds,
        allowsTunnelRecovery: Bool = true
    ) async throws -> String {
        if allowsTunnelRecovery { await SealPacketTunnelController.shared.prepareForDeviceWork() }
        if let pending = inFlightPhonePairing { _ = try? await pending.value }
        if let pending = inFlightDeveloperServiceStart {
            _ = try? await pending.value
            try Task.checkCancellation()
        }
        // Passive probes cooperate at the next safe boundary. Keep waiting for the owner
        // to return, including any synchronous native work already in progress.
        if allowsTunnelRecovery {
            startPriority.enter()
        } else if startPriority.activeRequests > 0 && (inFlightStart == nil || inFlightStartIsPassive) {
            throw CancellationError()
        }
        defer { if allowsTunnelRecovery { startPriority.leave() } }
        // 在检查缓存前建立单飞任务：start() 的调用方可能来自启动预热、签名进度和安装协调器，
        // 不能只合并完整诊断，否则缓存命中时这些并发入口仍会各自探测同一条 RSD 会话。
        // The offline step cannot use the result of a concurrent automatic
        // prewarm or manual diagnosis. Let those native operations release the
        // shared transport, then establish the required route.
        if routePreference == .cellularOffline {
            waitingForOfflineStart += 1
            defer { waitingForOfflineStart -= 1 }
            var queueDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            if allowsTunnelRecovery, inFlightStartIsPassive, let inFlightStartDeadline {
                // Give a passive check its remaining time and let its task release the channel.
                queueDeadline = max(queueDeadline, inFlightStartDeadline.advanced(by: .seconds(1)))
            }
            while (inFlightStart != nil && inFlightStartRoute != .cellularOffline) || inFlightManualDiagnosis != nil {
                try Task.checkCancellation()
                guard ContinuousClock.now < queueDeadline else { throw Self.channelTimeoutFailure }
                try await Task.sleep(for: .milliseconds(50))
            }
        } else if waitingForOfflineStart > 0, inFlightStart == nil {
            throw Self.channelNotReadyFailure
        }
        if let inFlightStart {
            if allowsTunnelRecovery && inFlightStartIsPassive {
                // A failed observational check must not consume an active operation's recovery attempt.
                while self.inFlightStart != nil && inFlightStartIsPassive {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(50))
                }
                return try await start(routePreference: routePreference, timeout: timeout)
            }
            let identifier = try await inFlightStart.value
            guard hasCurrentCachedRoute else { throw Self.channelNotReadyFailure }
            return identifier
        }
        if let inFlightManualDiagnosis {
            let diagnostics = await inFlightManualDiagnosis.value
            try Task.checkCancellation()
            if let failure = diagnostics.failure { throw failure }
            guard let identifier = diagnostics.deviceIdentifier, hasCurrentCachedRoute else {
                throw Self.channelNotReadyFailure
            }
            return identifier
        }
        // HardTimeout detaches work. Preserve the caller's request for a
        // bounded VPN check across the detached diagnostic.
        let handlesVPN = DeviceConnectionLogContext.handlesExternalVPN
        let task = Task { () -> String in
            try await withHardTimeout(seconds: timeout) {
                try await DeviceConnectionLogContext.$handlesExternalVPN.withValue(handlesVPN) {
                    try await self.startOnceOrReuseCachedSession(routePreference: routePreference, allowsTunnelRecovery: allowsTunnelRecovery)
                }
            }
        }
        inFlightStartRoute = routePreference
        inFlightStartDeadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        inFlightStart = task
        inFlightStartIsPassive = !allowsTunnelRecovery
        defer {
            inFlightStart = nil
            inFlightStartRoute = nil
            inFlightStartDeadline = nil
            inFlightStartIsPassive = false
        }
        do {
            let deviceIdentifier = try await task.value
            guard hasCurrentCachedRoute else { throw Self.channelNotReadyFailure }
            lastFailureAt = nil
            lastFailure = nil
            return deviceIdentifier
        } catch {
            // Reading a cached failure must not extend its lifetime.
            if allowsTunnelRecovery, lastFailureAt == nil, !(error is CancellationError) {
                lastFailureAt = Date()
                lastFailure = error
            }
            throw error
        }
    }

    private func startOnceOrReuseCachedSession(routePreference: DeviceRoutePreference, allowsTunnelRecovery: Bool) async throws -> String {
        NetworkObserver.shared.start(automaticallySelectsEndpoint: false)
        let routeSignature = DeviceTunnelLink.connectionSignature
        if let previous = cachedTunnelRouteSignature ?? lastAttemptedRouteSignature, previous != routeSignature {
            await resetConnection(reason: #function)
            await log("网络路径变化，已关闭旧设备会话，使用原配对重新连接")
        }
        lastAttemptedRouteSignature = routeSignature
        if routePreference == .cellularOffline, cachedStartRoute != .cellularOffline {
            if cachedDeviceIdentifier != nil { await invalidateProfileServiceConnection() }
            await clearFailureCooldown()
        }
        if recentStartFailure == nil {
            lastFailureAt = nil
            lastFailure = nil
        }
        // 优化：如果最近一次成功启动仍在缓存窗口内且设备仍就绪，直接返回缓存的 UDID，
        // 避免批量签名/续签对每个 App 都重跑完整诊断（reset + RSD 握手 + 轮询）卡在「连设备」。
        //
        // 🔴 **「设备仍就绪」不能只看 `isReady()`（裸 TCP）**（2026-09-27 真机日志）。
        // 每一轮后台批量续签都先报 `SEAL-PROFILE-363`（「设备端描述文件枚举不可用
        // （通道未就绪或解析失败）」），随后整项以 `Minimuxer.MinimuxerError 1`
        //（`NoConnection`）失败；而同一进程里几分钟前的前台续签是成功的。
        // 成因：隧道端口（`isReady()` 探的 `rsdPort` / `lockdowndPort`）一直通着，
        // 但 `connect_to_rsd_services` 缓存的 **RSD 会话早已死掉** —— 保活让进程跨轮
        // 存活，900 秒缓存就把这个死会话一轮一轮地发出去，重试也拿到同一个死会话。
        // ⇒ 复用缓存前同时通过 `readinessVerdict()`（安装服务就绪）与
        // **RSD 级**活性探测（`cachedSessionIsAlive`）。
        if routePreference != .tunnelOnly,
           let cached = cachedDeviceIdentifier,
           let lastStart = lastSuccessfulStart {
            let age = Date().timeIntervalSince(lastStart)
            let revision = diagnosticSessionRevision
            if age >= 0, age < Self.cacheWindowSeconds,
               await readinessVerdict()?.isReady == true,
               revision == diagnosticSessionRevision,
               await cachedSessionIsAlive(expectedDeviceIdentifier: cached, age: age),
               revision == diagnosticSessionRevision, cachedDeviceIdentifier == cached,
               lastSuccessfulStart == lastStart, routeSignature == DeviceTunnelLink.connectionSignature {
                if allowsTunnelRecovery || (pairingHealthAge ?? .infinity) < Self.pairingHealthRefreshSeconds {
                    return cached
                }
                try checkProbePriority(requiresInstallationService: true)
                let serviceIsReady = await pairingInstallationServiceIsReady()
                try Task.checkCancellation()
                if serviceIsReady, revision == diagnosticSessionRevision, routeSignature == DeviceTunnelLink.connectionSignature,
                   cachedDeviceIdentifier == cached, lastSuccessfulStart == lastStart {
                    lastPairingHealthProbeAt = Date()
                    return cached
                }
            }
            try checkProbePriority(requiresInstallationService: true)
            guard revision == diagnosticSessionRevision else { throw Self.channelNotReadyFailure }
            // 走到这里说明缓存不可信：已过期、隧道不可达、或 RSD 会话已死。
            // **必须清掉**：否则下一次 `start()`（含重试）会拿同一个死会话再探一遍、
            // 再还回去，重试就永远自愈不了。
            if !allowsTunnelRecovery, await operationCoordinator?.hasDeviceSessionConflict == true {
                // The foreground recheck may have started just before a user operation.
                // Withdraw its display result without resetting the shared device session.
                lastPairingHealthProbeAt = .distantPast
                throw Self.channelNotReadyFailure
            }
            await invalidateProfileServiceConnection()
        }
        // 失败熔断：刚诊断失败过就不再来一遍，直接把同一个错误还回去。
        // 这是批量续签能安全去掉前置等待的前提 —— 否则 N 个 App 各跑一遍 75s 诊断。
        if allowsTunnelRecovery, let lastFailure { throw lastFailure }
        return try await startOnce(routePreference: routePreference, allowsTunnelRecovery: allowsTunnelRecovery)
    }

    private var recentStartFailure: Error? {
        guard let lastFailureAt, let lastFailure else { return nil }
        let code = (lastFailure as? ImportFailure)?.code
        let cooldown: TimeInterval = ["SEAL-INSTALL-701"].contains(code ?? "")
            ? 2 : Self.failureCooldownSeconds
        return Date().timeIntervalSince(lastFailureAt) < cooldown ? lastFailure : nil
    }

    /// 用户主动刷新时清除熔断，让下一次 `start()` 真正重跑诊断。
    /// 见 `InstallChannel.clearFailureCooldown()` 的说明。
    func clearFailureCooldown() async {
        lastFailureAt = nil
        lastFailure = nil
    }

    /// 启动点火（SideStore 模型，2026-10-24）：进程一起来就在后台把通道建好
    /// 并常驻，签名/安装时 `start()` 命中缓存直接返回，不再临场付完整诊断的钱。
    ///
    /// 没有配对记录时静默跳过；有配对记录时由 `start()` 统一发现设备地址并诊断。
    /// 启动点火本就是尽力而为，失败不影响用户随后发起的签名和续签。
    ///
    /// 预热只检查现有连接，也不会为用户之后主动发起的操作写入失败熔断。
    func prewarmAtLaunch() async -> Bool {
        // 点火三个静默出口各留一句人话日志：否则导出日志里无法区分
        // 「点火成功」与「点火被跳过/失败」，可观测性缺口（2026-10-24）。
        // 点火只在启动时跑一次，日志不会刷屏。
        guard await verifiedDeviceIdentifier() != nil else {
            await log("启动点火跳过：暂无已验证的设备配对，等完成配对后再建立常驻通道")
            return false
        }
        // 与前台签名共用同一套设备地址发现和连接检查。
        do {
            _ = try await checkExistingConnection(prefersCellularLoopback: false)
            await log("启动点火完成：设备通道已建立并常驻，后续签名/安装直接复用")
            return true
        } catch {
            await log("启动点火未完成：现有设备连接未就绪，下次操作时重试")
            return false
        }
    }

    func invalidateProfileServiceConnection() async {
        diagnosticSessionRevision &+= 1
        let revision = diagnosticSessionRevision
        #if !targetEnvironment(simulator)
        Minimuxer.invalidateRemotePairingConnection()
        #endif
        // 仅拆 Rust RSD 会话，保留配对/provider 状态；下一次写入直接重建服务连接。
        invalidateCachedSession()
        await log("已作废 Rust RemotePairing 会话缓存，触发=\(DeviceConnectionLogContext.resetSource ?? "MinimuxerInstallChannel 内部恢复")，保留配对及 provider，会话代次=\(revision)，活动探测=\(activeDiagnosticAttempts.sorted().joined(separator: ","))")
        await log(
            "描述文件服务连接已作废，下一次操作将重建 RSD/misagent 会话",
            level: .warning,
            code: "SEAL-PROFILE-355a"
        )
    }

    /// 一次完整的隧道诊断流程；作为 actor 隔离方法，可直接读写自身缓存状态。
    private func startOnce(routePreference: DeviceRoutePreference, allowsTunnelRecovery: Bool) async throws -> String {
        let pairingContents = try? await pairingStore.contents()
        try checkProbePriority(requiresInstallationService: true)
        let attempt = try await diagnoseWithRouteRecovery(
            routePreference: routePreference, allowsTunnelRecovery: allowsTunnelRecovery,
            matchingCredentials: pairingContents
        )
        let diagnostics = attempt.diagnostics
        await recordPairingResult(attempt, for: pairingContents, remembersTransport: routePreference == .automatic)
        try Task.checkCancellation()
        if let failure = diagnostics.failure {
            lastDiagnosis = diagnostics
            await log(
                "设备通道诊断结束：路径=\(attempt.routeKind.rawValue)，错误=\(failure.code)；\(failure.reason)",
                level: .warning,
                code: "SEAL-VPN-008"
            )
            // A stale tunnel can pass the port probe and then lose the device
            // service. Exhaust direct and alternate routes before asking to reconnect.
            if allowsTunnelRecovery, routePreference == .automatic,
               DeviceConnectionLogContext.handlesExternalVPN,
               !SealVPNRoutePolicy.usesBuiltInTunnel, !SealVPNRoutePolicy.promptsToEnableBuiltInVPN,
               DeviceChannelTransientPolicy.needsExternalVPN(failure),
               await DeviceTunnelLink.hasUsableWiFi() {
                throw Self.externalVPNRequired
            }
            throw failure
        }
        guard let deviceIdentifier = diagnostics.deviceIdentifier else {
            throw Self.channelNotReadyFailure
        }
        guard attempt.hasCurrentRoute else { throw Self.channelNotReadyFailure }
        lastDiagnosis = diagnostics
        cachedDeviceIdentifier = deviceIdentifier
        cachedDeviceRouteKind = attempt.routeKind
        cachedStartRoute = routePreference
        cachedTunnelRouteSignature = attempt.verifiedRouteSignature
        lastSuccessfulStart = Date()
        lastIdentityProbeAt = lastSuccessfulStart
        return deviceIdentifier
    }

    #if !targetEnvironment(simulator)
    /// Bonjour can be absent on a cellular/offline path even while the local daemon
    /// is listening. Probe only this iPhone's loopback at the known pairing port;
    /// never infer that another interface or an open TCP port is already paired.
    private func reachableLocalRemotePairingEndpoints() async throws -> [RemotePairingServiceEndpoint] {
        let port = tunnelRemotePairingPort ?? Minimuxer.remotePairingPort
        async let knownHosts = LocalDevVPNOnDemandActivator.reachableHosts(["127.0.0.1", "::1"], port: port)
        let advertised = try await RemotePairingPortDiscovery.discoverReachableDeviceEndpoints(requireLoopback: true)
        let reachable = await knownHosts
        let loopbackIsReachable = reachable.contains("127.0.0.1")
        let ipv6LoopbackIsReachable = reachable.contains("::1")
        try Task.checkCancellation()
        let endpoints = RemotePairingServiceEndpoint.localFallbackCandidates(
            advertised: advertised, knownPort: port, loopbackIsReachable: loopbackIsReachable,
            ipv6LoopbackIsReachable: ipv6LoopbackIsReachable
        )
        await log("本机备用路径：Bonjour 可用端点=\(advertised.count)，固定端口=\(port)，IPv4 本机可达=\(loopbackIsReachable)，IPv6 本机可达=\(ipv6LoopbackIsReachable)，候选=\(endpoints.map(\.diagnosticAddress).joined(separator: ","))；仍需配对握手及设备身份核验")
        return endpoints
    }

    private func diagnoseDeveloperServiceLoopbackCandidates() async throws -> InstallChannelDiagnosisAttempt? {
        for endpoint in try await reachableLocalRemotePairingEndpoints() {
            try Task.checkCancellation()
            let attempt = await diagnoseAttempt(routePreference: .cellularDeveloperService, localEndpoints: [endpoint],
                                                requiresInstallationService: false)
            try Task.checkCancellation()
            if attempt.diagnostics.failure == nil, attempt.diagnostics.deviceIdentifier != nil { return attempt }
        }
        return nil
    }
    #endif

    private func diagnoseWithRouteRecovery(
        routePreference: DeviceRoutePreference,
        requiresInstallationService: Bool = true,
        allowsTunnelRecovery: Bool = true,
        matchingCredentials: String? = nil
    ) async throws -> InstallChannelDiagnosisAttempt {
        let traceID = DeviceConnectionLogContext.id ?? "c" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        return try await DeviceConnectionLogContext.$id.withValue(traceID) {
            let started = Date()
            await log("连接恢复开始，选路=\(routePreference.rawValue)，验证安装服务=\(requiresInstallationService)，允许主动恢复=\(allowsTunnelRecovery)")
            do {
                let result = try await performDiagnosisWithRouteRecovery(
                    routePreference: routePreference, requiresInstallationService: requiresInstallationService,
                    allowsTunnelRecovery: allowsTunnelRecovery, matchingCredentials: matchingCredentials
                )
                try checkProbePriority(requiresInstallationService: requiresInstallationService)
                await log("连接恢复结束，成功=\(result.diagnostics.failure == nil && result.diagnostics.deviceIdentifier != nil)，路径=\(result.routeKind.rawValue)，错误码=\(result.diagnostics.failure?.code ?? "无")，耗时=\(Self.elapsedText(since: started))")
                if !DeviceConnectionLogContext.batchesPairingLogs { await logStore?.flush() }
                return result
            } catch {
                if error is CancellationError, !Task.isCancelled, inFlightStartIsPassive {
                    await log("后台连接检查已让出设备通道，耗时=\(Self.elapsedText(since: started))")
                    throw error
                }
                await log("连接恢复中断，取消=\(Task.isCancelled)，耗时=\(Self.elapsedText(since: started))，底层=\(Self.diagnostic(error))", level: .warning)
                if !DeviceConnectionLogContext.batchesPairingLogs { await logStore?.flush() }
                throw error
            }
        }
    }

    private func performDiagnosisWithRouteRecovery(
        routePreference: DeviceRoutePreference,
        requiresInstallationService: Bool,
        allowsTunnelRecovery: Bool,
        matchingCredentials: String?
    ) async throws -> InstallChannelDiagnosisAttempt {
        let lockdown: (contents: String, preferred: Bool)? = if requiresInstallationService,
            routePreference == .automatic, Self.usesDesktopPairing,
            DeviceTunnelLink.isInterfacePresent, let matchingCredentials {
            try? await pairingStore.installationLockdownFallback(matchingCredentials: matchingCredentials)
        } else {
            nil
        }
        #if !targetEnvironment(simulator)
        if routePreference == .cellularDeveloperService,
           let local = try await diagnoseDeveloperServiceLoopbackCandidates() {
            return local
        }
        #endif
        var lockdownAttempt: InstallChannelDiagnosisAttempt?
        if let lockdown, lockdown.preferred {
            await log("优先使用上次已验证的 Lockdown 凭据")
            let preferred = await diagnoseLockdownFallback(pairing: lockdown.contents)
            try Task.checkCancellation()
            if preferred.diagnostics.isReady { return preferred }
            lockdownAttempt = preferred
            await resetConnection(reason: #function)
        }

        var attempt = await diagnoseAttempt(routePreference: routePreference,
                                           requiresInstallationService: requiresInstallationService,
                                           allowsTunnelRecovery: allowsTunnelRecovery)
        let diagnostics = attempt.diagnostics
        try checkProbePriority(requiresInstallationService: requiresInstallationService)
        if let lockdown, lockdownAttempt == nil,
           let failure = diagnostics.failure,
           DeviceChannelTransientPolicy.isTransientChannelFailure(failure) || failure.action == .repairPairing {
            await log("远程配对验证未通过（\(failure.code)），尝试同一配对文件中的 Lockdown 凭据")
            let fallback = await diagnoseLockdownFallback(pairing: lockdown.contents)
            try Task.checkCancellation()
            if fallback.diagnostics.isReady { return fallback }
            lockdownAttempt = fallback
            await resetConnection(reason: #function)
        }
        if routePreference == .cellularOffline {
            guard let failure = diagnostics.failure,
                  DeviceChannelTransientPolicy.isTransientChannelFailure(failure)
                      || (!allowsTunnelRecovery && failure.code == "SEAL-PAIR-212") else { return attempt }
            let purpose = allowsTunnelRecovery ? "主动连接" : "当前路径检查"
            await log("\(purpose)未能验证本机设备服务（\(failure.code)），检查可用的本机路径。", level: .warning)
            #if !targetEnvironment(simulator)
            if attempt.routeKind != .directRemotePairing,
               (try? await pairingStore.current())?.isRemotePairing == true {
                let endpoints = try await reachableLocalRemotePairingEndpoints()
                if !endpoints.isEmpty {
                    let local = await diagnoseAttempt(
                        routePreference: routePreference, localEndpoints: endpoints,
                        requiresInstallationService: requiresInstallationService, allowsTunnelRecovery: allowsTunnelRecovery
                    )
                    try Task.checkCancellation()
                    if local.diagnostics.isReady || local.diagnostics.failure.map({
                        !DeviceChannelTransientPolicy.isTransientChannelFailure($0)
                    }) == true { return local }
                }
            }
            #endif
            guard allowsTunnelRecovery else { return attempt }
            let portChanged: Bool
            if failure.code == "SEAL-INSTALL-708", failure.reason.contains("missing port in createListener response") {
                portChanged = await adoptDiscoveredRemotePairingPort(reason: "设备未返回监听端口")
            } else {
                portChanged = await reprobeRemotePairingPortIfNeeded(afterFailure: failure)
            }
            if !portChanged {
                try Task.checkCancellation()
                if SealVPNRoutePolicy.usesBuiltInTunnel {
                    _ = await onDemandActivator.reconnectTunnel()
                } else {
                    // An external VPN is controlled by its owner. The long ensureTunnel loop
                    // can consume the entire cellular window before a second identity check.
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            await log("蜂窝连接恢复：保留当前配对，重新验证回环隧道和本机服务")
            try Task.checkCancellation()
            await resetConnection(reason: #function)
            let recovered = await diagnoseAttempt(routePreference: routePreference, requiresInstallationService: requiresInstallationService)
            try Task.checkCancellation()
            return recovered
        }

        if routePreference == .cellularDeveloperService {
            guard allowsTunnelRecovery else { return attempt }
            if let failure = diagnostics.failure,
               ["SEAL-INSTALL-701", "SEAL-INSTALL-710", "SEAL-INSTALL-709"].contains(failure.code)
                   || (!requiresInstallationService && DeviceChannelTransientPolicy.isTransientChannelFailure(failure)) {
                await log("无 Wi-Fi 开发服务：设备服务未就绪（\(failure.code)），正在检查本机设备服务和回环隧道。", level: .warning)
                let portChanged = await reprobeRemotePairingPortIfNeeded(afterFailure: failure)
                if !portChanged { _ = await onDemandActivator.reconnectTunnel() }
                try Task.checkCancellation()
                await resetConnection(reason: #function)
                #if !targetEnvironment(simulator)
                if let local = try await diagnoseDeveloperServiceLoopbackCandidates() { return local }
                #endif
                attempt = await diagnoseAttempt(routePreference: routePreference, requiresInstallationService: requiresInstallationService)
                try Task.checkCancellation()
            }
            return attempt
        }

        if diagnostics.failure != nil || diagnostics.deviceIdentifier == nil {
            let pairingRecord = try? await pairingStore.current()
            let nextRoutePreference: DeviceRoutePreference?
            switch attempt.routeKind {
            case .directRemotePairing, .directLockdown:
                // Bonjour 直连端点虽通过了 TCP 探测，但只有 RSD/UDID 握手才能确认
                // 身份。握手失败时改走隧道，避免错误设备地址挡住原有可用通路。
                nextRoutePreference = .tunnelOnly
            case .externalTunnel, .builtInTunnel:
                if routePreference == .tunnelOnly {
                    nextRoutePreference = allowsTunnelRecovery ? .tunnelOnly : nil
                } else if pairingRecord != nil {
                    // 隧道地址可达但认证未完成时，按配对类型尝试对应的直连。
                    nextRoutePreference = .directFirst
                } else {
                    nextRoutePreference = .automatic
                }
            case .unavailable, .simulator:
                nextRoutePreference = nil
            }

            if let nextRoutePreference {
                await log(
                    "设备连接检查未通过（路径：\(attempt.routeKind.rawValue)，\(diagnostics.failure?.code ?? "无错误码")），改用“\(nextRoutePreference.rawValue)”重试",
                    level: .warning,
                    code: "SEAL-VPN-007"
                )
                // 先重查动态端口，再重置会话；第二次诊断直接尝试另一条可用路由。
                if allowsTunnelRecovery, pairingRecord?.isRemotePairing == true, attempt.routeKind != .directRemotePairing {
                    await reprobeRemotePairingPortIfNeeded(afterFailure: diagnostics.failure)
                }
                try checkProbePriority(requiresInstallationService: requiresInstallationService)
                await resetConnection(reason: #function)
                try await Task.sleep(for: .milliseconds(500))
                try checkProbePriority(requiresInstallationService: requiresInstallationService)
                let fallback = await diagnoseAttempt(
                    routePreference: nextRoutePreference, requiresInstallationService: requiresInstallationService,
                    allowsTunnelRecovery: allowsTunnelRecovery
                )
                // Keep a definitive credential rejection if the alternate route only timed out.
                let fallbackVerified = requiresInstallationService
                    ? fallback.diagnostics.isReady : fallback.verifiedPhoneIdentifier != nil
                if allowsTunnelRecovery || fallbackVerified
                    || diagnostics.failure?.code != "SEAL-PAIR-211" {
                    attempt = fallback
                }
                try Task.checkCancellation()
            }
            // 两条路由都 710：更可能是缓存的 RSD 端口已失效（设备 remoted 轮换端口，
            // 典型场景是同一台设备配对了第二个 Seal 后端口变化），而不是路由选择问题。
            // 首次重查可能读到设备尚未刷新的旧 mDNS 记录（仍是旧端口），这里隔一次
            // 路由切换后再重查一次；端口真变了就最后重试一次，避免用户只能重新配对。
            if allowsTunnelRecovery, pairingRecord?.isRemotePairing == true,
               diagnostics.failure?.code == "SEAL-INSTALL-710",
               attempt.diagnostics.failure?.code == "SEAL-INSTALL-710",
               await reprobeRemotePairingPortIfNeeded(afterFailure: attempt.diagnostics.failure) {
                try Task.checkCancellation()
                await resetConnection(reason: #function)
                try await Task.sleep(for: .milliseconds(500))
                attempt = await diagnoseAttempt(routePreference: routePreference, requiresInstallationService: requiresInstallationService)
                try Task.checkCancellation()
            }
        }
        if allowsTunnelRecovery, let failure = attempt.diagnostics.failure,
           ["SEAL-INSTALL-701", "SEAL-INSTALL-710", "SEAL-INSTALL-709"].contains(failure.code),
           SealVPNRoutePolicy.usesBuiltInTunnel,
           await onDemandActivator.reconnectTunnel() {
            try Task.checkCancellation()
            await resetConnection(reason: #function)
            attempt = await diagnoseAttempt(routePreference: routePreference, requiresInstallationService: requiresInstallationService)
            try Task.checkCancellation()
        }
        if let lockdownAttempt, let lockdownFailure = lockdownAttempt.diagnostics.failure,
           DeviceChannelTransientPolicy.isTransientChannelFailure(lockdownFailure),
           let failure = attempt.diagnostics.failure {
            // A rejection of RemotePairing does not invalidate separate Lockdown credentials.
            let reachedLockdown = lockdownAttempt.diagnostics.steps.contains { $0.kind == .vpnTunnel && $0.status == .passed }
            if ["SEAL-PAIR-211", "SEAL-INSTALL-703"].contains(failure.code)
                || (reachedLockdown && ["SEAL-INSTALL-701", "SEAL-INSTALL-709", "SEAL-INSTALL-710"].contains(failure.code)) {
                return lockdownAttempt
            }
        }
        return attempt
    }

    private func diagnoseLockdownFallback(pairing: String) async -> InstallChannelDiagnosisAttempt {
        await resetConnection(reason: #function)
        var attempt = await diagnoseAttempt(
            routePreference: .automatic, allowsTunnelRecovery: false, lockdownFallback: pairing
        )
        attempt.usedLockdownFallback = true
        if attempt.diagnostics.isReady {
            await log("Lockdown 已通过设备身份和安装服务验证")
        } else {
            await log("Lockdown 验证未通过（\(attempt.diagnostics.failure?.code ?? "未知")），继续检查远程配对路径")
        }
        return attempt
    }

    func diagnose() async -> InstallChannelDiagnostics {
        if let pending = inFlightPhonePairing { _ = try? await pending.value }
        if let pending = inFlightDeveloperServiceStart { _ = try? await pending.value }
        if let inFlightManualDiagnosis { return await inFlightManualDiagnosis.value }
        if let inFlightStart {
            do {
                _ = try await inFlightStart.value
                if let lastDiagnosis, lastDiagnosis.isReady, hasCurrentCachedRoute {
                    return lastDiagnosis
                }
            } catch let failure as ImportFailure {
                if let lastDiagnosis, lastDiagnosis.failure == failure { return lastDiagnosis }
                return InstallChannelDiagnostics(
                    steps: InstallChannelDiagnostics.empty.steps,
                    deviceIdentifier: nil,
                    failure: failure
                )
            } catch {
                return InstallChannelDiagnostics(
                    steps: InstallChannelDiagnostics.empty.steps,
                    deviceIdentifier: nil,
                    failure: Self.channelNotReadyFailure
                )
            }
            if let inFlightManualDiagnosis { return await inFlightManualDiagnosis.value }
        }
        let task = Task { await self.runManualDiagnosis() }
        inFlightManualDiagnosis = task
        defer { inFlightManualDiagnosis = nil }
        return await task.value
    }

    private func runManualDiagnosis() async -> InstallChannelDiagnostics {
        await resetConnection(reason: #function)
        let pairingContents = try? await pairingStore.contents()
        do {
            let attempt = try await withHardTimeout(seconds: Self.startHardTimeoutSeconds) {
                try await self.diagnoseWithRouteRecovery(routePreference: .automatic, matchingCredentials: pairingContents)
            }
            await recordPairingResult(attempt, for: pairingContents, remembersTransport: true)
            if attempt.diagnostics.isReady, !attempt.hasCurrentRoute {
                return InstallChannelDiagnostics(
                    steps: InstallChannelDiagnostics.empty.steps,
                    deviceIdentifier: nil,
                    failure: Self.channelNotReadyFailure
                )
            }
            lastDiagnosis = attempt.diagnostics
            if attempt.diagnostics.isReady, let identifier = attempt.diagnostics.deviceIdentifier {
                cachedDeviceIdentifier = identifier
                cachedDeviceRouteKind = attempt.routeKind
                lastSuccessfulStart = Date()
                lastIdentityProbeAt = lastSuccessfulStart
                cachedTunnelRouteSignature = attempt.verifiedRouteSignature
            }
            return attempt.diagnostics
        } catch {
            return InstallChannelDiagnostics(
                steps: InstallChannelDiagnostics.empty.steps,
                deviceIdentifier: nil,
                failure: Self.channelNotReadyFailure
            )
        }
    }

    private func recordPairingResult(
        _ attempt: InstallChannelDiagnosisAttempt, for pairingContents: String?, remembersTransport: Bool
    ) async {
        guard let pairingContents, !Task.isCancelled else { return }
        let diagnostics = attempt.diagnostics
        do {
            if let code = diagnostics.failure?.code, code == "SEAL-PAIR-211" || code == "SEAL-INSTALL-703" {
                try await pairingStore.recordExplicitRejection(for: pairingContents)
            } else if diagnostics.isReady, attempt.hasCurrentRoute, let deviceIdentifier = diagnostics.deviceIdentifier {
                try await pairingStore.restoreVerificationIfRejected(for: pairingContents, deviceIdentifier: deviceIdentifier)
                if remembersTransport, Self.usesDesktopPairing, attempt.routeKind != .simulator {
                    try await pairingStore.rememberInstallationTransport(
                        usedLockdownFallback: attempt.usedLockdownFallback, matchingCredentials: pairingContents
                    )
                }
            }
        } catch {
            await log("无法更新本机配对验证状态", level: .warning)
        }
    }

    private static var usesDesktopPairing: Bool {
        PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).showsDesktopAssistant
    }

    private func diagnoseAttempt(
        routePreference: DeviceRoutePreference,
        localEndpoints: [RemotePairingServiceEndpoint] = [],
        requiresInstallationService: Bool = true,
        allowsTunnelRecovery: Bool = true,
        lockdownFallback: String? = nil
    ) async -> InstallChannelDiagnosisAttempt {
        let isStandalone = DeviceConnectionLogContext.id == nil
        let traceID = DeviceConnectionLogContext.id ?? "c" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        return await DeviceConnectionLogContext.$id.withValue(traceID) {
            let attemptID = "b" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            activeDiagnosticAttempts.insert(attemptID)
            defer { activeDiagnosticAttempts.remove(attemptID) }
            let started = Date()
            await log("探测开始，分支=\(attemptID)，选路=\(routePreference.rawValue)，会话代次=\(diagnosticSessionRevision)，并发探测=\(activeDiagnosticAttempts.count)")
            let result = await performDiagnosisAttempt(
                routePreference: routePreference, localEndpoints: localEndpoints,
                requiresInstallationService: requiresInstallationService,
                allowsTunnelRecovery: allowsTunnelRecovery, lockdownFallback: lockdownFallback
            )
            let failedStep = result.diagnostics.steps.first { step in
                if case .failed = step.status { return true }
                return false
            }?.title ?? "无"
            await log("探测结束，分支=\(attemptID)，成功=\(result.diagnostics.failure == nil && result.diagnostics.deviceIdentifier != nil)，失败步骤=\(failedStep)，错误码=\(result.diagnostics.failure?.code ?? "无")，取消=\(Task.isCancelled)，耗时=\(Self.elapsedText(since: started))")
            if isStandalone { await logStore?.flush() }
            return result
        }
    }

    private func performDiagnosisAttempt(
        routePreference: DeviceRoutePreference,
        localEndpoints: [RemotePairingServiceEndpoint],
        requiresInstallationService: Bool,
        allowsTunnelRecovery: Bool,
        lockdownFallback: String?
    ) async -> InstallChannelDiagnosisAttempt {
        var steps = InstallChannelDiagnostics.empty.steps
        var deviceIdentifier: String?
        var routeKind: DeviceRouteKind = .unavailable
        // 上一轮（`startOnce` 会跑两轮）的就绪原因不能带到本轮：本轮若在就绪探测**之前**
        // 就失败，陈旧的 `.tunnelUnreachable` 会把失败误判成端口问题。
        lastReadinessIssueRaw = nil
        lastDiscoveryDetail = nil
        // 追踪当前正进行到哪一步，顶层 catch 据此归因，避免配对/目录/设备断开等
        // 无关异常被一律误报成「配对文件损坏」。
        var currentKind: InstallDiagnosticStepKind = .pairingFile

        func pass(_ kind: InstallDiagnosticStepKind) {
            if let index = steps.firstIndex(where: { $0.kind == kind }) {
                steps[index].status = .passed
            }
        }

        func finish(_ diagnostics: InstallChannelDiagnostics, verifiedRouteSignature: String? = nil) -> InstallChannelDiagnosisAttempt {
            InstallChannelDiagnosisAttempt(diagnostics: diagnostics, routeKind: routeKind, verifiedRouteSignature: verifiedRouteSignature)
        }

        func fail(
            _ kind: InstallDiagnosticStepKind,
            _ failure: ImportFailure
        ) -> InstallChannelDiagnosisAttempt {
            if let index = steps.firstIndex(where: { $0.kind == kind }) {
                steps[index].status = .failed(failure)
            }
            return finish(InstallChannelDiagnostics(
                steps: steps,
                deviceIdentifier: deviceIdentifier,
                failure: failure
            ))
        }

        func run(_ kind: InstallDiagnosticStepKind) {
            currentKind = kind
            if let index = steps.firstIndex(where: { $0.kind == kind }) {
                steps[index].status = .running
            }
        }

        do {
            run(.pairingFile)
            guard let pairingRecord = try await pairingStore.current() else {
                return fail(.pairingFile, Self.missingPairingFailure)
            }
            let pairingContents = if let lockdownFallback { lockdownFallback } else { try await pairingStore.contents() }
            let usesRemotePairing = pairingRecord.isRemotePairing && lockdownFallback == nil
            let discoversImportedPairingPort = localEndpoints.isEmpty && usesRemotePairing && !pairingRecord.isPaired
                && Self.usesDesktopPairing && routePreference == .automatic
            pass(.pairingFile)

            run(.vpnTunnel)

            #if targetEnvironment(simulator)
            deviceIdentifier = pairingRecord.deviceIdentifier ?? "SIMULATOR"
            routeKind = .simulator
            pass(.vpnTunnel)
            pass(.minimuxer)
            pass(.deviceIdentifier)
            pass(.pairingMatch)
            pass(.installationService)
            return finish(InstallChannelDiagnostics(
                steps: steps,
                deviceIdentifier: deviceIdentifier,
                failure: nil
            ))
            #else
            try FileManager.default.createDirectory(
                at: logDirectory,
                withIntermediateDirectories: true
            )
            let credentialDigest = SHA256.hash(data: Data(pairingContents.utf8))
            let credentialID = credentialDigest.map { String(format: "%02x", $0) }.joined().prefix(12)
            await log("读取配对凭据，类型=\(usesRemotePairing ? "RemotePairing" : "Lockdown")，凭据指纹=\(credentialID)，与已选远程凭据一致=\(pairingRouteCredential == credentialDigest)，会话代次=\(diagnosticSessionRevision)")
            NetworkObserver.shared.start(automaticallySelectsEndpoint: false)
            bindTunnelConfiguration()
            // reset() clears the in-memory pairing mode. Restore the persisted
            // RemotePairing identity before any probe chooses its service port.
            if usesRemotePairing {
                let credential = SHA256.hash(data: Data(pairingContents.utf8))
                if let pairingRouteCredential, pairingRouteCredential != credential {
                    tunnelRemotePairingPort = nil
                    lastDirectProbe = nil
                    verifiedTunnelHost = nil
                    Minimuxer.resetRemotePairingPort()
                }
                pairingRouteCredential = credential
                if let failure = await initializeMinimuxer(pairing: pairingContents) {
                    return fail(.minimuxer, failure)
                }
            }

            if PairingValidationStartPolicy.needsNetworkSettling(
                identityOnly: !requiresInstallationService && !allowsTunnelRecovery,
                remote: usesRemotePairing, hasTunnel: DeviceTunnelLink.isInterfacePresent
            ) {
                await waitForNetworkRefresh(rounds: 2, delay: .milliseconds(250))
            } else {
                NetworkObserver.shared.refreshEndpoint()
            }
            try Task.checkCancellation()
            if usesRemotePairing {
                if tunnelRemotePairingPort == nil { tunnelRemotePairingPort = Minimuxer.remotePairingPort }
                if let tunnelRemotePairingPort {
                    Minimuxer.setRemotePairingPort(tunnelRemotePairingPort, persist: false)
                }
                if discoversImportedPairingPort {
                    // The default port can accept TCP without serving this pairing.
                    // Prefer the port advertised by this iPhone before probing the tunnel.
                    await adoptDiscoveredRemotePairingPort(reason: "首次验证已导入的配对文件")
                    try Task.checkCancellation()
                }
            }
            let servicePort = usesRemotePairing ? Minimuxer.remotePairingPort : UInt16(62078)
            let candidateHosts = DeviceTunnelLink.deviceHostCandidates()
            await log(
                "设备路由探测：策略=\(routePreference.rawValue)，传输=\(Minimuxer.isRemotePairing ? "RemotePairing" : "Lockdown")，服务端口=\(servicePort)，接口=\(DeviceTunnelLink.interfaceSummary)，设备对端=\(DeviceTunnelLink.peerSummary)，全部候选 IP=\(candidateHosts.isEmpty ? "无" : candidateHosts.joined(separator: ","))"
            )
            // 先复用已可达的设备地址。没有地址时 RemotePairing 才查 Bonjour；
            // 每个候选最终都必须通过 RSD 配对握手和 UDID 校验。
            var deviceRouteReachable = false
            var tunnelHosts: [String] = []
            var directEndpoints: [RemotePairingServiceEndpoint] = []

            if usesRemotePairing {
                if !localEndpoints.isEmpty {
                    directEndpoints = localEndpoints
                } else if routePreference == .directFirst {
                    directEndpoints = try await RemotePairingPortDiscovery.discoverReachableDeviceEndpoints()
                }
            }

            if directEndpoints.isEmpty {
                let port = usesRemotePairing ? (tunnelRemotePairingPort ?? servicePort) : UInt16(62078)
                if !requiresInstallationService, !allowsTunnelRecovery, usesRemotePairing,
                   routePreference == .automatic, DeviceTunnelLink.isInterfacePresent,
                   let hosts = phoneRouteHint?.candidates(signature: DeviceTunnelLink.connectionSignature, port: port) {
                    tunnelHosts = hosts
                    phoneRouteHint = nil
                    await log("复用输入配对码期间检查的回环路径，开始真实设备验证")
                } else {
                    tunnelHosts = await onDemandActivator.reachableDeviceHosts(port: port)
                }
                if tunnelHosts.isEmpty, routePreference == .cellularOffline, usesRemotePairing {
                    directEndpoints = try await reachableLocalRemotePairingEndpoints()
                }
            }
            try checkProbePriority(requiresInstallationService: requiresInstallationService)
            if !directEndpoints.isEmpty {
                routeKind = .directRemotePairing
                deviceRouteReachable = true
            } else if !tunnelHosts.isEmpty {
                routeKind = .externalTunnel
                deviceRouteReachable = true
            }
            if !usesRemotePairing, DeviceTunnelLink.isInterfacePresent,
               routePreference == .directFirst || (routePreference == .automatic && !deviceRouteReachable) {
                let localHosts = await DeviceTunnelLink.localLockdownHostCandidates()
                let reachableLocalHosts = await LocalDevVPNOnDemandActivator.reachableHosts(localHosts, port: 62078)
                try Task.checkCancellation()
                if !reachableLocalHosts.isEmpty {
                    tunnelHosts = reachableLocalHosts
                    routeKind = .directLockdown
                    deviceRouteReachable = true
                }
            }

            if !deviceRouteReachable,
               routePreference == .automatic,
               usesRemotePairing {
                directEndpoints = try await RemotePairingPortDiscovery.discoverReachableDeviceEndpoints()
                if !directEndpoints.isEmpty {
                    routeKind = .directRemotePairing
                    deviceRouteReachable = true
                }
            }

            if !deviceRouteReachable, usesRemotePairing, !discoversImportedPairingPort,
               routePreference != .cellularOffline || DeviceTunnelLink.isInterfacePresent {
                await adoptDiscoveredRemotePairingPort(
                    reason: "当前网络路径上的 RemotePairing 端口不可达"
                )
                try Task.checkCancellation()
                tunnelHosts = await onDemandActivator.reachableDeviceHosts(port: usesRemotePairing ? (tunnelRemotePairingPort ?? servicePort) : UInt16(62078))
                if !tunnelHosts.isEmpty {
                    routeKind = .externalTunnel
                    deviceRouteReachable = true
                }
            }

            if !deviceRouteReachable, SealVPNRoutePolicy.promptsToEnableBuiltInVPN {
                return fail(.vpnTunnel, Self.vpnTunnelUnavailableFailure)
            }

            // Direct Wi-Fi routes and the current tunnel have already been tried.
            // The signing owner or an already running shortcut handles the VPN.
            if !deviceRouteReachable, allowsTunnelRecovery, requiresInstallationService,
               routePreference == .automatic, !SealVPNRoutePolicy.usesBuiltInTunnel,
               (await DeviceTunnelLink.shortcutTunnelSnapshot())?.isEmpty == true
                   || DeviceConnectionLogContext.handlesExternalVPN,
               await DeviceTunnelLink.hasUsableWiFi() {
                return fail(.vpnTunnel, Self.externalVPNRequired)
            }

            if !deviceRouteReachable, allowsTunnelRecovery {
                await log(
                    "设备端点暂不可达；接口=\(DeviceTunnelLink.interfaceSummary)，候选地址=\(candidateHosts.count)，服务端口=\(Minimuxer.isRemotePairing ? Minimuxer.remotePairingPort : UInt16(62078))，正在恢复回环隧道",
                    level: .warning,
                    code: "SEAL-VPN-010"
                )
                // Only the built-in tunnel has a known peer before the interface is visible.
                // External providers must expose their reachable peer before route adoption.
                if SealVPNRoutePolicy.usesBuiltInTunnel {
                    try await adoptDeviceRoute(host: "10.7.0.1")
                    if usesRemotePairing,
                       !Minimuxer.isRemotePairing,
                       let failure = await initializeMinimuxer(pairing: pairingContents) {
                        return fail(.minimuxer, failure)
                    }
                }
                // In the cellular workflow the shortcut has already requested its VPN.
                // Use the short probes below while data is paused, including on recovery.
                if routePreference != .cellularOffline || SealVPNRoutePolicy.usesBuiltInTunnel {
                    _ = await onDemandActivator.ensureTunnel()
                }
                if routePreference == .cellularDeveloperService, DeviceTunnelLink.isInterfacePresent {
                    // The iPhone may advertise a new local port only after the tunnel comes up.
                    await adoptDiscoveredRemotePairingPort(reason: "无 Wi-Fi 定位：回环隧道已出现")
                    try Task.checkCancellation()
                }
                for delay in [0, 500, 1_000] {
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                    try Task.checkCancellation()
                    tunnelHosts = await onDemandActivator.reachableDeviceHosts(port: usesRemotePairing ? (tunnelRemotePairingPort ?? servicePort) : UInt16(62078))
                    if !tunnelHosts.isEmpty {
                        routeKind = .externalTunnel
                        deviceRouteReachable = true
                        break
                    }
                }
            }
            try Task.checkCancellation()
            if deviceRouteReachable {
                pass(.vpnTunnel)
            } else {
                // 没有已验证可达的设备地址，不进入昂贵的完整 RSD 轮询。
                let verdict = requiresInstallationService ? await readinessVerdict() : nil
                if let verdict, verdict.isReady == false {
                    return fail(
                        .vpnTunnel,
                        Self.readinessFailure(for: verdict.issue?.rawValue)
                    )
                }
                return fail(.vpnTunnel, Self.vpnTunnelUnavailableFailure)
            }

            let routeSignature = DeviceTunnelLink.connectionSignature
            if let verifiedTunnelHost, verifiedTunnelHost.routeSignature == routeSignature,
               let index = tunnelHosts.firstIndex(of: verifiedTunnelHost.host) {
                tunnelHosts.remove(at: index)
                tunnelHosts.insert(verifiedTunnelHost.host, at: 0)
            }

            let isDirect = routeKind == .directRemotePairing
            let mostRecentEndpoint = lastDirectProbe?.routeSignature == routeSignature ? lastDirectProbe?.endpoint : nil
            let candidates: [(host: String, port: UInt16?)] = isDirect
                ? RemotePairingServiceEndpoint.orderedForRetry(directEndpoints, after: mostRecentEndpoint)
                    .map { ($0.host, $0.port) }
                : tunnelHosts.map { ($0, nil) }
            var lastAttempt: InstallChannelDiagnosisAttempt?
            var reprobedPort = false
            endpointProbe: for (index, candidate) in candidates.enumerated() {
                let host = candidate.host
                try checkProbePriority(requiresInstallationService: requiresInstallationService)
                steps = InstallChannelDiagnostics.empty.steps
                pass(.pairingFile)
                pass(.vpnTunnel)
                deviceIdentifier = nil
                if usesRemotePairing, let port = candidate.port {
                    lastDirectProbe = (routeSignature, RemotePairingServiceEndpoint(host: host, port: port))
                    try await adoptDeviceRoute(host: host, remotePairingPort: port)
                    await log("验证设备端点 \(host):\(port)", code: "SEAL-VPN-006")
                } else {
                    try await adoptDeviceRoute(host: host,
                        remotePairingPort: usesRemotePairing ? tunnelRemotePairingPort : nil)
                    if routeKind != .directLockdown {
                        routeKind = SealVPNRoutePolicy.usesBuiltInTunnel && host == "10.7.0.1" ? .builtInTunnel : .externalTunnel
                    }
                    let port = usesRemotePairing ? Minimuxer.remotePairingPort : Minimuxer.lockdownPort
                    await log("正在验证设备隧道端点 \(host):\(port)", code: "SEAL-VPN-009")
                }

                let selectedPort = candidate.port ?? (usesRemotePairing ? Minimuxer.remotePairingPort : UInt16(62078))
                await log("端点探测 \(index + 1)/\(candidates.count)，地址=\(host):\(selectedPort)，路径=\(routeKind.rawValue)，会话代次=\(diagnosticSessionRevision)")
                run(.minimuxer)
                if let failure = await initializeMinimuxer(pairing: pairingContents) {
                    await log("端点初始化失败，地址=\(host):\(selectedPort)，错误=\(failure.code)，详情=\(failure.reason)", level: .warning)
                    if !isDirect { return fail(.minimuxer, failure) }
                    lastAttempt = fail(.minimuxer, failure)
                    continue
                }
                var identityRevision = diagnosticSessionRevision
                pass(.minimuxer)
                run(.deviceIdentifier)
                lastDiscoveryDetail = nil
                lastReadinessIssueRaw = nil
                var recoveredConnection = false
                var resolvedUDID: String?
                var lastLoggedProbeFailure: String?
                let isLastHost = index == candidates.count - 1
                let clock = ContinuousClock()
                // The legacy muxer starts its heartbeat asynchronously after opening a reachable endpoint.
                let hostProbeSeconds: Int64 = switch (isLastHost && allowsTunnelRecovery, lockdownFallback != nil && index == 0) {
                case (true, _): 18
                case (_, true): 7
                default: 3
                }
                await log("设备身份查询开始，地址=\(host):\(selectedPort)，端点轮询窗口=\(hostProbeSeconds) 秒，验证安装服务=\(requiresInstallationService)")
                var deadline = clock.now.advanced(by: .seconds(hostProbeSeconds))
                repeat {
                    try checkProbePriority(requiresInstallationService: requiresInstallationService)
                    guard identityRevision == diagnosticSessionRevision else {
                        await log("身份查询前连接代次已变化，停止本轮旧连接检查", level: .warning)
                        return fail(.minimuxer, Self.channelNotReadyFailure)
                    }
                    let phoneBudget = Self.phoneVerificationDeadline.flatMap {
                        PairingValidationStartPolicy.phoneProbeMilliseconds(
                            remaining: clock.now.duration(to: $0), remote: usesRemotePairing,
                            direct: isDirect, requiresInstallationService: requiresInstallationService
                        )
                    }
                    if phoneBudget == 0 { throw Self.channelTimeoutFailure }
                    resolvedUDID = try await readyDeviceIdentifier(
                        requiresInstallationService: requiresInstallationService, phoneProbeMilliseconds: phoneBudget
                    )
                    guard identityRevision == diagnosticSessionRevision else {
                        await log("本轮身份查询已作废：共享连接代次变化，原代次=\(identityRevision)，当前代次=\(diagnosticSessionRevision)", level: .warning)
                        return fail(.minimuxer, Self.channelNotReadyFailure)
                    }
                    try checkProbePriority(requiresInstallationService: requiresInstallationService)
                    if resolvedUDID != nil { break }
                    let probeFailure = "就绪=\(lastReadinessIssueRaw ?? "无结果")，底层=\(lastDiscoveryDetail ?? "无返回或超时")"
                    if probeFailure != lastLoggedProbeFailure {
                        lastLoggedProbeFailure = probeFailure
                        await log("设备身份查询失败，地址=\(host):\(selectedPort)，会话代次=\(diagnosticSessionRevision)，\(probeFailure)", level: .warning)
                    }
                    if !isDirect, !reprobedPort, usesRemotePairing {
                        let failure = lastDiscoveryDetail.map { Self.discoveryFailure(tunnelReachable: true, detail: $0) }
                            ?? lastReadinessIssueRaw.map { Self.readinessFailure(for: $0) }
                        if RemotePairingPortPolicy.shouldReprobe(failureCode: failure?.code) {
                            reprobedPort = true
                            if await reprobeRemotePairingPortIfNeeded(afterFailure: failure) {
                                try Task.checkCancellation()
                                identityRevision = diagnosticSessionRevision
                                recoveredConnection = false
                                if allowsTunnelRecovery {
                                    deadline = clock.now.advanced(by: .seconds(hostProbeSeconds))
                                }
                                continue
                            }
                        }
                    }
                    if let detail = lastDiscoveryDetail {
                        guard Self.classifyDiscoveryFailure(detail) == .tunnel else { break }
                        if usesRemotePairing, DeviceChannelVPNDropPolicy.isVPNDrop(detail: detail) {
                            // One fresh connection handles a transient close. A second close
                            // should advance discovery instead of polling the same socket.
                            if recoveredConnection { break }
                            recoveredConnection = true
                            await invalidateProfileServiceConnection()
                            identityRevision = diagnosticSessionRevision
                            // Retry the freshly invalidated session once. A second close advances the endpoint.
                            continue
                        }
                    }
                    try await Task.sleep(for: .milliseconds(500))
                } while clock.now < deadline
                guard let udid = resolvedUDID else {
                    let discoveryFailure = lastDiscoveryDetail.map { Self.discoveryFailure(tunnelReachable: true, detail: $0) }
                        ?? lastReadinessIssueRaw.map { Self.readinessFailure(for: $0) }
                        ?? Self.deviceNotRespondingFailure
                    // A discovered Wi-Fi peer can reject Pair Verify before identifying itself.
                    // Only report a credential rejection from the local device path.
                    let unconfirmedPeer = isDirect && !RemotePairingServiceEndpoint.isLoopbackHost(host)
                    let failure = unconfirmedPeer && discoveryFailure.code == "SEAL-PAIR-211"
                        ? Self.deviceNotRespondingFailure : discoveryFailure
                    lastAttempt = fail(.deviceIdentifier, failure)
                    await log("端点 \(host) 未完成设备身份查询：\(failure.code)；\(failure.reason)", level: .warning)
                    continue
                }
                pass(.deviceIdentifier)
                run(.pairingMatch)
                if let mismatch = Self.pairingMismatchFailure(expected: pairingRecord.effectiveDeviceIdentifier, actual: udid) {
                    lastAttempt = fail(.pairingMatch, mismatch)
                    await log("端点 \(host) 返回了另一台设备，继续使用已保存的配对寻找正确的设备", level: .warning)
                    continue
                }
                deviceIdentifier = udid
                pass(.pairingMatch)
                var verifiedRouteSignature = routeSignature
                routeCheck: for check in 0...1 {
                    if check == 1 {
                        try Task.checkCancellation()
                        guard identityRevision == diagnosticSessionRevision,
                              let recheckedUDID = try await readyDeviceIdentifier(requiresInstallationService: requiresInstallationService),
                              identityRevision == diagnosticSessionRevision else {
                            await log("同一端点复查未能确认设备身份或会话已变更", level: .warning)
                            deviceIdentifier = nil
                            return fail(.deviceIdentifier, Self.channelNotReadyFailure)
                        }
                        if let mismatch = Self.pairingMismatchFailure(expected: udid, actual: recheckedUDID) {
                            deviceIdentifier = nil
                            return fail(.pairingMatch, mismatch)
                        }
                    }
                    if requiresInstallationService {
                        run(.installationService)
                        if let readiness = await readinessVerdict() {
                            if !readiness.isReady {
                                lastAttempt = fail(.installationService, Self.readinessFailure(for: readiness.issue?.rawValue))
                                continue endpointProbe
                            }
                        } else if await isReady() == false {
                            lastAttempt = fail(.installationService, Self.channelNotReadyFailure)
                            continue endpointProbe
                        }
                        if !allowsTunnelRecovery || !pairingRecord.isPaired {
                            // A read-only lookup verifies the installation service on this session.
                            guard await pairingInstallationServiceIsReady() else {
                                await log("设备身份已核验，但安装服务的只读检查未通过", level: .warning)
                                lastAttempt = fail(.installationService, Self.channelNotReadyFailure)
                                continue endpointProbe
                            }
                        }
                    }
                    try Task.checkCancellation()
                    let currentRouteSignature = DeviceTunnelLink.connectionSignature
                    let sameSession = identityRevision == diagnosticSessionRevision
                    switch Self.diagnosticRouteDecision(
                        sameSession: sameSession,
                        sameRoute: currentRouteSignature == verifiedRouteSignature,
                        canRecheck: usesRemotePairing && check == 0
                    ) {
                    case .accept:
                        break routeCheck
                    case .recheck:
                        // The local RSD tunnel can itself change the visible network routes.
                        // Check the same device again without discarding the current session.
                        verifiedRouteSignature = currentRouteSignature
                        await log("设备核验期间网络路径变化，在同一端点复查身份和所需服务")
                    case .reject:
                        await log(sameSession ? "设备核验期间网络路径变化，未取得稳定结果" : "设备核验期间会话已变更，丢弃本轮结果", level: .warning)
                        deviceIdentifier = nil
                        return fail(.vpnTunnel, Self.channelNotReadyFailure)
                    }
                }
                if isDirect {
                    lastDirectProbe = nil
                } else if routeKind != .directLockdown {
                    verifiedTunnelHost = (host, verifiedRouteSignature)
                    if let port = tunnelRemotePairingPort, usesRemotePairing {
                        Minimuxer.setRemotePairingPort(port)
                    }
                }
                if requiresInstallationService { pass(.installationService) }
                if allowsTunnelRecovery {
                    let port = candidate.port ?? (Minimuxer.isRemotePairing ? Minimuxer.remotePairingPort : 62078)
                    recordConnectionStep("设备地址已验证 \(host):\(port)（\(routeKind.rawValue)）")
                }
                return finish(
                    InstallChannelDiagnostics(steps: steps, deviceIdentifier: udid, failure: nil),
                    verifiedRouteSignature: verifiedRouteSignature
                )
            }
            return lastAttempt ?? fail(.deviceIdentifier, Self.deviceNotRespondingFailure)
            #endif
        } catch is CancellationError {
            return fail(currentKind, Self.channelNotReadyFailure)
        } catch let failure as ImportFailure {
            return fail(currentKind, failure)
        } catch {
            #if !targetEnvironment(simulator)
            lastDiscoveryDetail = Self.diagnostic(error)
            return fail(currentKind, Self.connectionFailure(error))
            #else
            // 模拟器下 diagnose 走 simulator 分支（直接 return），不会真的抛真机错误；
            // 此处兜底仅保证编译合法，复用块外始终可用的通用失败，避免引用被
            // #if !targetEnvironment(simulator) 排除的 diagnostic/connectionFailure。
            return fail(currentKind, Self.channelNotReadyFailure)
            #endif
        }
    }

    func isReady() async -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        let outcome = await offThread(seconds: Self.blockingCallTimeoutSeconds) {
            Minimuxer.ready()
        }
        guard case .some(.success(let ready)) = outcome else { return false }
        return ready
        #endif
    }

    enum DiagnosticRouteDecision {
        case accept, recheck, reject
    }

    static func diagnosticRouteDecision(sameSession: Bool, sameRoute: Bool, canRecheck: Bool) -> DiagnosticRouteDecision {
        guard sameSession else { return .reject }
        if sameRoute { return .accept }
        return canRecheck ? .recheck : .reject
    }

    #if !targetEnvironment(simulator)
    private func initializeMinimuxer(pairing: String) async -> ImportFailure? {
        let logPath = logDirectory.path
        let result = await offThread(seconds: 4.0) {
            try Minimuxer.start(pairingFile: pairing, logPath: logPath)
        }
        switch result {
        case .some(.success):
            return nil
        case .some(.failure(let error)):
            lastDiscoveryDetail = Self.diagnostic(error)
            return Self.connectionFailure(error)
        case .none:
            return Self.channelTimeoutFailure
        }
    }
    #endif

    /// 带**原因**的就绪判据（对齐上游 minimuxer 的 `isReady(...) -> Result`）。
    ///
    /// 判定与 `isReady()` **完全等价**（`readyVerdict().isReady == ready()`），
    /// 区别只在失败时能给出具体原因，供 `ChannelReadinessPolicy` 分类。
    /// 返回 `nil` = 探测本身超时（同步 FFI 卡住）⇒ 原因未知，调用方退回通用失败。
    /// ⚠️ 类型是**嵌套**的（`public struct Minimuxer` 里）⇒ 必须写限定名
    /// `Minimuxer.MinimuxerReadyVerdict`，裸名 `MinimuxerReadyVerdict` 编译不过
    /// （2026-09-27 CI `swift-regression` 实测：`cannot find type in scope`）。
    /// 守卫 R94① 已把「必须限定」钉住。
    func readinessVerdict() async -> Minimuxer.MinimuxerReadyVerdict? {
        #if targetEnvironment(simulator)
        return .ready
        #else
        let outcome = await offThread(seconds: Self.blockingCallTimeoutSeconds) {
            Minimuxer.readyVerdict()
        }
        guard case .some(.success(let verdict)) = outcome else { return nil }
        return verdict
        #endif
    }

    /// 通道就绪的**带原因**门禁：不就绪时抛出精确的 `ImportFailure`。
    ///
    /// 「LocalDevVPN 没开」与「设备没响应」需要完全不同的下一步动作，
    /// 而过去这里一律抛 `channelNotReadyFailure`（一句「超时 / 网络不可达 / 无设备」）。
    private func requireReady() async throws {
        guard let verdict = await readinessVerdict() else {
            // 探测超时：原因未知 ⇒ 退回原来的通用失败。
            throw Self.channelNotReadyFailure
        }
        guard verdict.isReady else {
            throw Self.readinessFailure(for: verdict.issue?.rawValue)
        }
    }

    /// Signing must not consume Apple-side signing resources until the install channel is usable.
    func requireReadyForSigning() async throws {
        try await requireReady()
    }

    /// 不就绪原因 → 可操作的失败。**分类只在 `ChannelReadinessPolicy` 里做**，
    /// 这里只负责把类别翻成文案与码（避免出现第二份判据表 —— 本仓反复踩过的坑）。
    static func readinessFailure(for issueRawValue: String?) -> ImportFailure {
        switch ChannelReadinessPolicy.cause(fromIssueRawValue: issueRawValue) {
        case .vpnNotConnected:
            return vpnTunnelUnavailableFailure
        case .tunnelUnreachable:
            return SealVPNRoutePolicy.unreachableFailure
        case .deviceMissing:
            return deviceNotRespondingFailure
        case .heartbeatStale:
            return ImportFailure(
                title: channelNotReadyFailure.title,
                reason: "请检查回环连接后重试。",
                recovery: channelNotReadyFailure.recovery,
                code: channelNotReadyFailure.code
            )
        case .notStarted, .unknown:
            return channelNotReadyFailure
        }
    }

    func verifiedConnectionSnapshot() async -> VerifiedDeviceConnection? {
        if cachedDeviceIdentifier == nil, let identity = phoneIdentity,
           identity.route != .simulator, identity.route != .unavailable,
           identity.signature == DeviceTunnelLink.connectionSignature,
           recentStartFailure == nil {
            let age = identity.checkedAt.duration(to: .now)
            let tunnel = identity.route == .externalTunnel || identity.route == .builtInTunnel
            guard age < .seconds(Self.pairingHealthWindowSeconds),
                  !tunnel || DeviceTunnelLink.isInterfacePresent else { return nil }
            return VerifiedDeviceConnection(
                deviceIdentifier: identity.identifier, usesTunnel: tunnel, usesLocalLoopback: false,
                usedCellularRoute: false, needsRecheck: age >= .seconds(Self.pairingHealthRefreshSeconds)
            )
        }
        guard let identifier = cachedDeviceIdentifier, let route = cachedDeviceRouteKind,
              route != .simulator, route != .unavailable,
              let healthAge = pairingHealthAge, healthAge < Self.pairingHealthWindowSeconds,
              hasCurrentCachedRoute,
              recentStartFailure == nil else { return nil }
        let usesTunnel = route == .externalTunnel || route == .builtInTunnel
        guard !usesTunnel || DeviceTunnelLink.isInterfacePresent else { return nil }
        // The cellular route only accepts local loopback for its direct fallback.
        let usedCellularRoute = cachedStartRoute == .cellularOffline
        return VerifiedDeviceConnection(
            deviceIdentifier: identifier,
            usesTunnel: usesTunnel,
            usesLocalLoopback: route == .directRemotePairing && usedCellularRoute,
            usedCellularRoute: usedCellularRoute,
            needsRecheck: healthAge >= Self.pairingHealthRefreshSeconds
        )
    }

    private func pairingInstallationServiceIsReady() async -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let outcome = await offThread(seconds: Self.cachedSessionProbeTimeoutSeconds) {
            let isInstalled = try Minimuxer.isAppInstalled(bundleId: bundleID)
            // Remote Pairing reports a failed lookup as an error. The legacy
            // proxy can also return nil on failure, so require its positive result.
            return isInstalled || Minimuxer.isRemotePairing
        }
        if case .some(.success(true)) = outcome { return true }
        return false
        #endif
    }

    private var pairingHealthAge: TimeInterval? {
        guard let verifiedAt = lastPairingHealthProbeAt ?? lastSuccessfulStart else { return nil }
        return Date().timeIntervalSince(verifiedAt)
    }

    private var hasCurrentCachedRoute: Bool {
        cachedDeviceRouteKind == .simulator || cachedTunnelRouteSignature == DeviceTunnelLink.connectionSignature
    }

    func verifiedDeviceIdentifier() async -> String? {
        guard let pairing = try? await pairingStore.current(), pairing.isPaired else { return nil }
        return pairing.effectiveDeviceIdentifier
    }

    func storedDeviceIdentifier() async -> String? {
        do {
            return try await pairingStore.current()?.effectiveDeviceIdentifier
        } catch {
            return nil
        }
    }

    func reset() async {
        await onDemandActivator.releaseLocalService()
        await resetConnection(reason: DeviceConnectionLogContext.resetSource ?? "外部调用 InstallChannel.reset")
    }

    private func resetConnection(reason: String) async {
        diagnosticSessionRevision &+= 1
        let revision = diagnosticSessionRevision
        // Capture before awaiting the log store, since actor calls can interleave.
        let active = activeDiagnosticAttempts.sorted().joined(separator: ",")
        let wasRemotePairing = Minimuxer.isRemotePairing
        #if !targetEnvironment(simulator)
        Minimuxer.reset()
        #endif
        // 🔴 **必须连 Swift 侧缓存一起清**（2026-09-27）。`Minimuxer.reset()` 拆的是
        // Rust 侧的会话（`invalidateConnection()`），但 `start()` 复用的是**本 actor 的**
        // `cachedDeviceIdentifier` / `lastSuccessfulStart` —— 只拆 Rust 会话、留着 Swift 缓存，
        // 下一次 `start()` 仍会在 900 秒窗口内直接返回那个「已经作废」的 UDID，
        // 于是 `reset()` 之后的第一笔操作继续用死连接（这正是「导入配对文件后仍连不上」的形态）。
        // 一并清熔断：`reset()` 的调用方（导入配对文件 / 恢复连接）期待的是**真实重跑诊断**，
        // 留着 60 秒熔断会把刚修好的通道直接搪塞成一个旧错误。
        invalidateCachedSession()
        lastFailureAt = nil
        lastFailure = nil
        await log("连接已重置，触发=\(reason)，会话代次=\(revision)，原类型=\(wasRemotePairing ? "RemotePairing" : "Lockdown/未初始化")，当时活动探测=\(active.isEmpty ? "无" : active)")
    }

    /// 选择本轮设备地址。更换 host 或 RemotePairing 端口时先拆掉旧 Minmuxer 会话，
    /// 再写入新路由，避免 Swift 缓存仍把旧 UDID/RSD 会话当成当前连接。
    private func adoptDeviceRoute(
        host: String,
        remotePairingPort: UInt16? = nil,
        lockdownPort: UInt16 = 62078
    ) async throws {
        let hostChanged = Minimuxer.tunnelHost != host
        let portChanged = (remotePairingPort.map { $0 != Minimuxer.remotePairingPort } ?? false)
            || Minimuxer.lockdownPort != lockdownPort
        if hostChanged || portChanged {
            await resetConnection(reason: #function)
        }
        if let remotePairingPort {
            Minimuxer.setRemotePairingPort(remotePairingPort, persist: false)
        }
        Minimuxer.setLockdownPort(lockdownPort)
        guard Minimuxer.setTunnelHost(host) else {
            await log("设备地址未被底层接受：\(host)，没有缓存为可用路径", level: .warning)
            throw Self.channelNotReadyFailure
        }
    }

    /// 只作废**会话缓存**（`cachedDeviceIdentifier` / `lastSuccessfulStart`）、
    /// **不动熔断**：用于「安装 / 上传失败后重试前」——那时 `start()` 本是成功的、
    /// 熔断为空，要清的是**已被拆掉或已掉线**的会话所对应的 Swift 侧缓存。
    ///
    /// ⚠️ 不清它就会「重试三次都撞同一个死会话」：`Minimuxer.reset()` 拆的是 Rust 会话，
    /// 而 `start()` 复用的是本 actor 的 Swift 缓存 ⇒ 900 秒窗口内直接还回那个作废的 UDID。
    private func invalidateCachedSession() {
        phoneIdentity = nil
        cachedStartRoute = nil
        cachedDeviceIdentifier = nil
        cachedDeviceRouteKind = nil
        lastSuccessfulStart = nil
        lastIdentityProbeAt = nil
        lastPairingHealthProbeAt = nil
        cachedTunnelRouteSignature = nil
        lastDiagnosis = nil
    }

    /// 把「本地隧道掉线」这一类错误变成**可自愈**的信号：立刻作废 Swift 侧会话缓存。
    ///
    /// 与 `DeviceChannelVPNDropPolicy` 同源；只有判定为掉线才动作 ——
    /// 其它通道抖动时会话可能还活着，无谓作废只会让下一次 `start()` 多跑一遍诊断。
    private func noteVPNDropIfNeeded(_ error: Error) async {
        guard DeviceChannelVPNDropPolicy.isVPNDrop(error) else { return }
        invalidateCachedSession()
        await log(
            "观测到本地隧道掉线（\(Self.diagnostic(error))），已作废通道会话缓存，"
            + "下一次操作将重建连接",
            level: .warning,
            code: "SEAL-VPN-003"
        )
    }

    /// 通道诊断失败后试一次 **RemotePairing 端口自愈**（对齐上游 `MinimuxerWrapper`）。
    ///
    /// iOS 不保证 `_remotepairing._tcp` 挂在固定端口上，而 Seal 过去硬编码 49152 ⇒
    /// 设备换端口后表现为「隧道通、这个端口不通」（就绪判据报 `.tunnelUnreachable`）。
    /// 只在**端口不对同义**的那一类失败码上试（判据在 `RemotePairingPortPolicy`）。
    ///
    /// - Returns: 是否真的换了端口。
    @discardableResult
    private func reprobeRemotePairingPortIfNeeded(afterFailure failure: ImportFailure?) async -> Bool {
        guard RemotePairingPortPolicy.shouldReprobe(failureCode: failure?.code) else { return false }
        return await adoptDiscoveredRemotePairingPort(reason: "通道诊断失败（\(failure?.code ?? "未知")）")
    }

    /// 经 Bonjour 重查 RemotePairing 端口；**发现到不同的端口才采纳**。
    ///
    /// 采纳即调 `Minimuxer.setRemotePairingPort(_:)` —— 它会把新端口同步给 Rust 侧，
    /// 并连带作废**按旧端口建的** RSD 连接缓存（Rust 侧按配对代次校验）。
    /// 端口没变则什么都不做：不无谓拆掉一条已经好的连接。
    ///
    /// - Returns: 是否真的换了端口。
    @discardableResult
    private func adoptDiscoveredRemotePairingPort(reason: String) async -> Bool {
        let current = tunnelRemotePairingPort ?? Minimuxer.remotePairingPort
        guard let discovered = await RemotePairingPortDiscovery.discoverPort(requireLoopback: true) else {
            await log("端口重新发现未找到结果，触发=\(reason)，当前端口=\(current)", level: .warning)
            return false
        }
        guard let newPort = RemotePairingPortPolicy.resolve(current: current, discovered: discovered) else {
            await log("端口重新发现未变更，触发=\(reason)，当前端口=\(current)，发现端口=\(discovered)")
            return false
        }
        tunnelRemotePairingPort = newPort
        Minimuxer.setRemotePairingPort(newPort, persist: false)
        await log(
            "RemotePairing 端口自愈：\(reason)，Bonjour 重查到端口 \(discovered)"
            + "（原 \(current)），已换端口并作废按旧端口建的 RSD 连接缓存",
            level: .warning,
            code: "SEAL-VPN-004"
        )
        return true
    }

    /// 整体硬超时：超时先到直接抛出；同步阻塞 FFI 无法被真正中断，
    /// 会在后台自行结束（结果被遗弃丢弃），不再阻塞用户流程。
    private func withHardTimeout<T: Sendable>(
        seconds: Double,
        _ work: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        do {
            return try await HardTimeout.run(seconds: seconds, work)
        } catch is HardTimeout.TimeoutError {
            throw Self.channelTimeoutFailure
        }
    }

    /// 在后台线程执行可能长时间阻塞的同步 Minimuxer FFI；
    /// 超过 `seconds` 未返回则返回 nil（本次放弃），FFI 在后台自行结束后结果被丢弃，
    /// 避免同步调用把整个通道拖成“假死”。
    ///
    /// ⚠️ 实现已抽到 `BlockingCall.bounded` —— 本仓还有另外几处同步 FFI
    /// （`isAppInstalled` 等）也需要同一个有界语义，**不要在这里再抄一份**
    /// （「同一条规则两份实现」已经踩过五次）。
    private func offThread<T: Sendable>(
        seconds: Double,
        cancelsWorkOnTimeout: Bool = true,
        onLateCompletion: (@Sendable (Result<T, HardTimeout.LateCompletionError>) async -> Void)? = nil,
        _ work: @Sendable @escaping () throws -> T
    ) async -> Result<T, Error>? {
        await BlockingCall.bounded(
            seconds: seconds,
            cancelsWorkOnTimeout: cancelsWorkOnTimeout,
            onLateCompletion: onLateCompletion,
            work
        )
    }

    // MARK: - 安装等待预算与日志

    /// 纯上传预算：含同连接全量回读校验，总量约为单向上传的 2 倍（封顶 30 分钟）。
    private static func uploadBudgetSeconds(ipaMB: Double) -> Double {
        min(1800.0, 180.0 + ipaMB * 5.0)
    }

    /// 上传 + 安装的合并预算：上传预算 + 安装 600 秒。
    private static func mergedInstallBudgetSeconds(ipaMB: Double) -> Double {
        uploadBudgetSeconds(ipaMB: ipaMB) + 600.0
    }

    /// 安装链路日志：**最佳努力**，写不进去也绝不阻断安装。
    ///
    /// 诊断按轮落盘，安装提交和返回仍逐条立即 `flush()`：自替换的终点是**当前进程被新包替换掉**，
    /// 还留在缓冲里的最后几行（恰好是「安装调用已返回」这种最关键的一行）
    /// 会随进程一起消失，而用户导出的 `Documents/Seal-log.txt` 正是 `flush()` 镜像的。
    private func recordConnectionStep(_ step: String) {
        guard let logStore else { return }
        let route = DeviceTunnelLink.routeSignature
        let timestamp = Date()
        Task {
            let summary = await DeviceTunnelLink.currentNetworkLogSummary(route: route)
            await logStore.appendConnectionStep(step, summary: summary, timestamp: timestamp)
        }
    }

    private func log(
        _ message: String,
        level: SealLogEntry.Level = .info,
        code: String? = nil
    ) async {
        guard let logStore else { return }
        if let native = Minimuxer.drainConnectionDiagnostics() {
            // Events carry their capture time and may originate from other tasks.
            for line in native.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let milliseconds = Double(parts[0]) else { continue }
                let capturedAt = Date(timeIntervalSince1970: milliseconds / 1_000)
                try? await logStore.append(category: .installation,
                    level: parts[1].hasPrefix("INFO ") ? .info : .warning,
                    message: "[底层 RSD] " + parts[1], timestamp: capturedAt)
            }
        }
        try? await logStore.append(
            category: .installation,
            level: level,
            message: "[连接任务 \(DeviceConnectionLogContext.id ?? "独立事件")] \(message)",
            code: code
        )
        // A diagnosis emits many probe events. Persist them together at the boundary.
        if DeviceConnectionLogContext.id == nil && !DeviceConnectionLogContext.batchesPairingLogs {
            await logStore.flush()
        }
    }

    private static func megabyteText(_ ipaMB: Double) -> String {
        String(format: "%.1f MB", ipaMB)
    }

    private static func elapsedText(since start: Date) -> String {
        String(format: "%.1f 秒", Date().timeIntervalSince(start))
    }

    /// 底层错误 → 可读文本（Rust FFI 的 MinimuxerError 优先，其余退回 NSError 描述）。
    ///
    /// 刻意放在 `#if !targetEnvironment(simulator)` **之外**：自替换看门狗要在
    /// 模拟器上也能编译（它只负责等待与写日志，不碰 Minimuxer 的安装 API），
    /// 而它的「抛错」日志需要这段文本。`MinimuxerError` / `describeError` 来自
    /// `Vendor/Minimuxer/Sources` 的纯 Swift 层，全平台可用。
    static func diagnostic(_ error: Error) -> String {
        if let minimuxerError = error as? MinimuxerError {
            return Minimuxer.describeError(minimuxerError)
        }
        let nsError = error as NSError
        return "\(nsError.domain) (\(nsError.code)): \(nsError.localizedDescription)"
    }

    /// 从 Rust FFI NSError / ImportFailure 提取底层错误文本，用于设备错误分类。
    /// ImportFailure.errorDescription 返回 title（如"安装失败"），原始设备错误在 reason 里。
    ///
    /// 非 `ImportFailure` 必须复用 `diagnostic`：生产安装路径抛的是
    /// `MinimuxerError.InstallApp(deviceError)`，该枚举只遵循 `Error` +
    /// `CustomStringConvertible`，桥接成 `NSError` 后关联值里的
    /// `ApplicationVerificationFailed` / `No space left` 会全部丢失，于是
    /// `isTerminalInstallError` 恒判「可重试」⇒ 500MB 整包被空推 3 轮。
    /// `isTerminalInstallError`（经本函数取词）与 `installationFailure` **都**走这里，
    /// 两者同源才不会「一张表认得、另一张表喂错文本」。
    ///
    /// ⚠️ 2026-09-28 修正：`installationFailure` 原先用 `diagnostic`，而
    /// `diagnostic` 对 `ImportFailure` 只会经 `NSError` 桥接拿到 `title`
    ///（如「安装失败」），原始设备错误其实在 `reason` 里 ⇒ 两个判据对**同一个**
    /// `ImportFailure` 会看到不同文本，终端拒绝（`No space left` 等）会被归入泛化
    /// `SEAL-INSTALL-702`。现在两处统一走本函数。
    static func errorDetail(_ error: Error) -> String {
        if let failure = error as? ImportFailure {
            return failure.reason
        }
        return diagnostic(error)
    }

    /// 确定性安装拒绝（空间不足 / 完整性校验失败 / 免费账号 3 应用上限）：
    /// 这类 installd 拒绝重传重试无意义，应首次即失败，避免把大包空推 3 轮。
    ///
    /// 与 `installationFailure` 共用 `errorDetail`/`diagnostic` 取词；新增错误名时
    /// 两处必须同步。刻意放在 `#if !targetEnvironment(simulator)` **之外**：
    /// 纯文本判定只有这样才可能被单测覆盖（`@testable import Seal` 跑在模拟器上）。
    ///
    /// 注意「安装超时 **不等于** 安装失败」这条判据在 `isTimeoutInstallError`
    /// —— 超时必须走那条路，不能用这里的文本匹配。
    static func coordinatedInstallConflict(_ detail: String) -> ImportFailure? {
        let lower = detail.lowercased()
        guard lower.contains("a coordinated app install already exists")
                || lower.contains("a coordinated install exists but its process scoping differs") else { return nil }
        let appStore = lower.contains("creator app store")
        return ImportFailure(
            title: "安装冲突",
            reason: appStore ? "App Store 正在安装或更新这个应用。" : "系统已有这个应用的安装任务。",
            recovery: appStore ? "等 App Store 完成或取消对应任务后，再回 Seal 安装。"
                : "等当前安装任务结束后，再回 Seal 安装。",
            code: "SEAL-INSTALL-702c",
            condition: .installationStillRunning,
            action: .waitThenRetry,
            retryDisposition: .manual,
            operation: .install,
            origin: .installer
        )
    }

    static func hasInstalledIdentityConflict(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("mismatchedapplicationidentifier")
            || (lower.contains("application-identifier")
                && lower.contains("installed application")
                && (lower.contains("does not match") || lower.contains("mismatch")))
    }

    static var installedBundleIDConflict: ImportFailure {
        ImportFailure(
            title: "Bundle ID 冲突",
            reason: "与已安装应用重复，请修改 Bundle ID 后重新签名安装。",
            recovery: "知道了",
            code: "SEAL-INSTALL-702i",
            condition: .unexpected,
            action: .waitThenRetry,
            retryDisposition: .manual,
            operation: .install,
            origin: .installer
        )
    }

    // A connection can be re-established before staging. Once AFC starts touching
    // the filesystem, an ambiguous error must not trigger another upload.
    static func isStagingFileFailure(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        if lower.contains("rwafc") || lower.contains("afcunsafestaging") { return true }
        if lower.contains("yeet/") && !lower.contains("yeet/连接afc") { return true }
        return lower.contains("afc(") && !lower.contains("afc(servicenotconnected)")
            && !lower.contains("afc(optimeout)") && !lower.contains("afc(muxerror)")
    }

    private static func requireUploadCapacity(_ size: Int) throws {
        let required = SealStorageBudget.required(expanded: 0, package: UInt64(size))
        try SealStorageBudget.check(available: SealStorageBudget.available(at: FileManager.default.temporaryDirectory),
                                    required: required, code: "SEAL-INSTALL-702s")
    }

    static func isTerminalInstallError(_ detail: String) -> Bool {
        if isStagingFileFailure(detail) { return true }
        let lower = detail.lowercased()
        if coordinatedInstallConflict(detail) != nil || hasInstalledIdentityConflict(detail) || isDeviceStorageExhaustion(detail)
            || lower.contains("invalidcompanionappbundleidentifier")
            || lower.contains("devicenotsupportedbythinning")
            || lower.contains("device not supported by thinning")
            || lower.contains("integrity")
            || lower.contains("could not be verified")
            || lower.contains("cannot be verified")
            || lower.contains("applicationverificationfailed")
            || lower.contains("verificationfailed")
            || lower.contains("failed to verify")
            || lower.contains("code signature")
            || lower.contains("signed resource")
            || lower.contains("invalidsignature")
            || lower.contains("profileexpired")
            || lower.contains("untrusted")
            || lower.contains("maximum")
            || lower.contains("limit") {
            return true
        }
        return detail.contains("空间不足")
            || detail.contains("储存空间")
            || detail.contains("存储空间")
            || detail.contains("无法验证")
            || detail.contains("无法安装")
            || detail.contains("完整性")
            || detail.contains("上限")
            || detail.contains("已达")
    }

    /// Called only after the native submit boundary has been checked.
    static func isRecoverableBeforeInstallSubmission(_ error: Error, detail: String) -> Bool {
        if isTerminalInstallError(detail) { return false }
        if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }
        let lower = detail.lowercased()
        return lower.contains("deviceendpointerror")
            || lower.contains("nodevice")
            || lower.contains("createafc")
            || lower.contains("createinstproxy")
            || lower.contains("afc(servicenotconnected)")
            || lower.contains("afc(optimeout)")
            || lower.contains("afc(muxerror)")
            || DeviceChannelVPNDropPolicy.isVPNDrop(detail: lower)
    }

    static func isUncertainInstallReply(_ detail: String) -> Bool {
        !isTerminalInstallError(detail)
            && !detail.contains("MissingPackagePath")
            && !detail.contains("OperationFailed(")
    }

    /// 设备存储耗尽只能由安装服务明确给出的 ENOSPC 证据确认。
    ///
    /// 不能把裸 `code 28`、泛泛的 `space left` 或任意“空间不足”文字算进来：这些内容
    /// 也可能来自 HTTP、重试预算或别的组件。误报会让用户无端清理手机，却无法修复安装。
    static func isDeviceStorageExhaustion(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        if lower.contains("no space left on device") || lower.contains("enospc")
            || lower.contains("afc(nospaceleft)") {
            return true
        }
        if lower.contains("errno 28") {
            return lower.contains("write")
                || lower.contains("copy")
                || lower.contains("package")
                || lower.contains("device")
                || lower.contains("install")
        }
        return detail.contains("设备存储空间不足")
            || detail.contains("设备储存空间不足")
    }

    /// 安装超时 **不等于** 安装失败（R05 的核心判据）。
    ///
    /// `Minimuxer.stageAndInstall` 是同步阻塞 FFI，没有取消机制：`offThread` 的
    /// 「超时」只是**上层不再等待**，底下这次安装**很可能还在跑**。因此超时后一旦重试，
    /// 就会在同一个 Bundle ID 上出现两个并发的 installd（旧的还在装、新的已经开始传包）
    /// —— 这正是 R05 要防的「第二次安装」，表现为 `ApplicationVerificationFailed`、
    /// 白图标、或装到一半的应用。
    ///
    /// 判定不依赖错误文本（文案会漂移），而是看错误本身是不是超时：
    /// - `HardTimeout.TimeoutError`：直接来自竞速包装；
    /// - `installTimeoutFailure`：`offThread` 返回 nil 后由调用方抛出的那种。
    ///
    /// 放在 `#if !targetEnvironment(simulator)` **之外**：自替换看门狗（同样在 `#if` 之外）
    /// 要用它决定超时后是否解锁单飞闸门，而这段逻辑与平台无关。
    /// ⚠️ 这是本轮实际踩到的编译错误 —— `build-package` 绿、`swift-regression` 红。
    private static func isTimeoutInstallError(_ error: Error) -> Bool {
        if error is HardTimeout.TimeoutError { return true }
        if let failure = error as? ImportFailure,
           failure.code == installTimeoutFailure.code {
            return true
        }
        return false
    }

    /// 自替换等待结束时，是否必须**保持单飞闸门置位**。
    ///
    /// 与「超时」同义的失败模式有**两种**，都不是「安装已经结束」：
    /// - `HardTimeout.TimeoutError` / `installTimeoutFailure`：超时，见上；
    /// - `CancellationError`（2026-09-28 补）：父任务被取消时由
    ///   `HardTimeout.RaceState.cancelByParent` 抛出，**只代表上层不再等待**。
    ///   承载安装的是 `Task.detached`（不继承父任务的取消），
    ///   `Minimuxer.stageAndInstall` 又是同步 FFI ⇒ 底下那笔安装很可能仍在设备端执行。
    ///
    /// 两种情况下解锁，下一笔安装就会在同一个 Bundle ID 上并发提交 ——
    /// 正是 R05 / R10 要防的「第二次安装」（`ApplicationVerificationFailed`、白图标、
    /// 装到一半的应用）。只有安装真的返回、或真的抛错（非这两种）才解锁。
    ///
    /// 放在 `#if !targetEnvironment(simulator)` **之外**：与 `isTimeoutInstallError`
    /// 同理 —— 模拟器切片要能编译，且这条判据必须有单测（守卫 R10 钉住）。
    static func mustKeepSelfReplacementGateLocked(_ error: Error) -> Bool {
        isTimeoutInstallError(error) || error is CancellationError
    }

    /// 自替换被「上一笔仍在进行中」拒绝（见 `SelfReplacementInstallGate`）。
    ///
    /// 与超时一样按终态处理：重试只会被同一个闸门再拒一次，而两条重试路径里的
    /// `Minimuxer.reset()` / `Install.resetProvider()` 还会把**可能仍在跑的安装连接**
    /// 拆掉 —— 那会让第一笔安装彻底失败，比不重试更糟。
    ///
    /// 判定同样不依赖错误文本，只看错误码。同样放在 `#if` 之外（理由同上）。
    private static func isSelfReplacementBusyError(_ error: Error) -> Bool {
        guard let failure = error as? ImportFailure else { return false }
        return failure.code == selfReplacementAlreadyRunningFailure.code
    }

    // MARK: - 自替换安装

    /// 提交一笔自替换安装（Seal 覆盖运行中的自己）。**同一时刻只允许一笔**。
    ///
    /// 闸门见 `SelfReplacementInstallGate`；等待与日志见 `waitForSelfReplacement`。
    private func runSelfReplacementInstall(
        bundleID: String,
        context: String,
        budget: Double,
        start: @Sendable @escaping () throws -> Void
    ) async throws {
        guard selfReplacementGate.acquire() else {
            await log(
                "自替换安装被拒绝：上一笔仍在进行中，本次未提交（避免同一 Bundle ID 上出现两次并发安装）",
                level: .warning,
                code: Self.selfReplacementAlreadyRunningFailure.code
            )
            throw Self.selfReplacementAlreadyRunningFailure
        }
        let installation = Task.detached(priority: .userInitiated) {
            try await BlockingCall.run(start).get()
        }
        do {
            try await waitForSelfReplacement(
                bundleID: bundleID,
                context: context,
                budget: budget,
                installation: installation
            )
        } catch {
            // 🔴 取消（`CancellationError`）与超时**同义**，都必须保持闸门置位
            //（2026-09-28）：取消只代表上层不再等待，`Task.detached` 不继承取消、
            // 同步 FFI 取消不掉 ⇒ 底下那笔安装很可能仍在跑。旧写法只判超时
            // ⇒ 用户一取消（或上层 Task 被取消）就解锁，下一笔安装立刻在同一
            // Bundle ID 上并发提交，正是闸门要防的形态。判据见
            // `mustKeepSelfReplacementGateLocked(_:)`。
            selfReplacementGate.release(timedOut: Self.mustKeepSelfReplacementGateLocked(error))
            throw error
        }
        selfReplacementGate.release(timedOut: false)
    }

    /// 自替换安装的等待看门狗。
    ///
    /// 与 `offThread` 的差别是**要害**：`offThread` 走 `HardTimeout.run` 的默认
    /// `cancelsWorkOnTimeout: true`，超时会把承载 `stageAndInstall` 的任务 cancel 掉。
    /// 同步 FFI 本身响应不了取消，但 Rust 侧一旦把取消信号当作「调用方放弃」来清理，
    /// 就会撤销已经下发的 installation_proxy 命令 —— 那是把「可能还在装」变成
    /// 「确定装不上」。自替换只能**停止等待**，绝不能取消工作，所以这里显式传 `false`。
    ///
    /// 超时后**不重试**（R05）：底下那次安装很可能还在跑。
    ///
    /// 旧实现是裸的 `try await installation.value`，安装前后一行日志都没有 ——
    /// 真机上卡住时日志里只剩「签名产物核验通过」，无法归因。现在等待期间每 15 秒心跳。
    private func waitForSelfReplacement(
        bundleID: String,
        context: String,
        budget: Double,
        installation: Task<Void, Error>
    ) async throws {
        let startedAt = Date()
        await log("开始自替换安装：\(bundleID)，\(context)，等待上限 \(Int(budget)) 秒")
        let heartbeat = beginInstallHeartbeat("自替换安装", budget: budget)
        defer { heartbeat.cancel() }
        do {
            // 返回值刻意用 Bool 而不是 Void：`HardTimeout.run` 的 T 需要 Sendable，
            // 写成 Void 会让「Void 是否满足 Sendable」变成编译期的不确定项。
            _ = try await HardTimeout.run(seconds: budget, cancelsWorkOnTimeout: false) {
                try await installation.value
                return true
            }
        } catch is HardTimeout.TimeoutError {
            await log(
                "自替换安装等待超时：已等待 \(Int(budget)) 秒仍未返回，已停止等待。"
                + "底层 installation_proxy 调用不会被取消（同步 FFI 无取消机制），也不会重试",
                level: .warning,
                code: Self.installTimeoutFailure.code
            )
            throw Self.installTimeoutFailure
        } catch {
            await log(
                "自替换安装调用抛错：\(bundleID)，耗时 \(Self.elapsedText(since: startedAt))，"
                + "原因：\(Self.diagnostic(error))",
                level: .error
            )
            throw error
        }
        await log("自替换安装调用已返回：\(bundleID)，耗时 \(Self.elapsedText(since: startedAt))")
    }

    /// 仅上传暂存（两阶段诊断路径；主链路走 install() 的合并调用）。
    /// 走缓存隧道会话，含同连接回读校验（大小不一致立即抛错，不把截断包留给 installd）。
    func pushIpa(ipaData: Data, bundleID: String) async throws {
        #if !targetEnvironment(simulator)
        try await requireReady()
        let ipaMB = Double(ipaData.count) / 1_000_000
        // 上传含全量回读校验，总量约为单向上传的 2 倍（封顶 30 分钟）
        let pushTimeout = Self.uploadBudgetSeconds(ipaMB: ipaMB)
        let maxAttempts = ipaMB > 100 ? 2 : 4
        var lastError: Error?
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            try Self.requireUploadCapacity(ipaData.count)
            do {
                let pushOutcome = await offThread(seconds: pushTimeout) {
                    try Minimuxer.yeetAppAfc(bundleId: bundleID, ipaBytes: ipaData)
                }
                if case .some(.failure(let pushError)) = pushOutcome { throw pushError }
                guard pushOutcome != nil else { throw Self.installTimeoutFailure }
                return
            } catch {
                lastError = error
                await noteVPNDropIfNeeded(error)
                guard !Self.isTerminalInstallError(Self.errorDetail(error)),
                      !Self.isTimeoutInstallError(error), attempt < maxAttempts else { break }
                if attempt == 1 {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                } else {
                    Minimuxer.reset()
                    // ⚠️ 必须连 Swift 侧会话缓存一起作废：`Minimuxer.reset()` 只拆 Rust 会话，
                    // 留着缓存会让下一次 `start()` 在 900 秒窗口内还回这个已作废的 UDID。
                    invalidateCachedSession()
                    await waitForNetworkRefresh(rounds: 4, delay: .milliseconds(600))
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                }
                var readyWait = 0
                while await isReady() == false && readyWait < 15 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    readyWait += 1
                }
                continue
            }
        }
        throw Self.installationFailure(lastError!)
        #endif
    }

    /// 仅触发安装（两阶段诊断路径；主链路走 install() 的合并调用）。
    /// 与 pushIpa 共用缓存隧道会话；若会话在两段之间被重建，installd 报
    /// MissingPackagePath，由 install() 的整体重跑恢复。
    func installPushedIpa(bundleID: String, isSelfReplacement: Bool) async throws {
        #if !targetEnvironment(simulator)
        try await requireReady()
        let installTimeout = 600.0
        var lastError: Error?
        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                // ⚠️ 原来这里有一句「每次安装前重置 Install 提供者，避免使用已断开的 RSD
                // 缓存连接」，2026-09-25 删除。理由：`Install.resetProvider()` **只清 Swift
                // 侧的 provider 对象、清不掉 Rust 的 RSD 会话缓存** ⇒ 对「死连接」这个场景
                // **不是杠杆**（完整理由见本文件 `probeCachedSessionIfStale` 的注释；真正的补救
                // 是 `Minimuxer.reset()` 里的 `RustIdevice.invalidateConnection()`）。
                // 而且本函数的文档注释指出「若会话在两段之间被重建，installd 报
                // MissingPackagePath」—— 重置**可能正是那个重建的来源**，留着反而有害。
                if isSelfReplacement {
                    try await runSelfReplacementInstall(
                        bundleID: bundleID,
                        context: "使用已暂存包，第 \(attempt)/3 次",
                        budget: installTimeout,
                        start: { try Minimuxer.installIpa(bundleId: bundleID) }
                    )
                } else {
                    let installOutcome = await offThread(seconds: installTimeout) {
                        try Minimuxer.installIpa(bundleId: bundleID)
                    }
                    if case .some(.failure(let installError)) = installOutcome { throw installError }
                    guard installOutcome != nil else {
                        // 取消同样会返回 nil（理由见另一条安装路径的说明）。
                        // 混成超时会让「我点了取消」在签名历史里留下一条失败。
                        if Task.isCancelled { throw CancellationError() }
                        throw Self.installTimeoutFailure
                    }
                }
                return
            } catch {
                lastError = error
                await noteVPNDropIfNeeded(error)
                guard !Self.isTerminalInstallError(Self.errorDetail(error)),
                      !Self.isTimeoutInstallError(error), attempt < 3 else { break }
                // 自替换被闸门拒绝：重试只会被同一个闸门再拒一次，
                // 且重试前的 reset 会把可能仍在跑的安装连接拆掉 —— 原样抛出。
                if Self.isSelfReplacementBusyError(error) {
                    throw error
                }
                // 重试前**不再重置 provider**（2026-09-25 删，理由同上）：它不是「死连接」
                // 的杠杆，重试的价值在于给通道留出恢复时间。
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                continue
            }
        }
        throw Self.installationFailure(lastError!)
        #endif
    }

    /// 完整安装：**合并调用主链路** —— 上传 + 安装在同一条缓存隧道会话内完成。
    ///
    /// 会话不变量（官方 jas / SideStore IdeviceGateway 真机验证的形态）：
    /// shim afcd 的暂存视图绑定隧道会话，上传与安装跨会话时暂存包对 installd
    /// 不可见 → MissingPackagePath。合并调用把窗口归零；若两段之间会话因
    /// socket 错误被重建，整体重跑（重新上传）即恢复，不做局部补丁。
    ///
    /// 无进度回调的版本**转发**到带进度的实现，不再各写一份：
    /// 两个重载各自维护「自替换必须带看门狗、必须记日志、必须单飞」这套规则，
    /// 迟早会漂移成「修了一个、漏了另一个」—— 本仓库反复踩过这个坑
    ///（`InstallStageBridge` 的注释里也记着同一类教训）。
    func install(ipaData: Data, bundleID: String, isSelfReplacement: Bool) async throws {
        try await install(
            ipaData: ipaData,
            bundleID: bundleID,
            isSelfReplacement: isSelfReplacement,
            onProgress: { _ in }
        )
    }

    /// 带 AFC 上传进度（0-1）的合并安装覆写。Rust 上传线程回传的百分比经
    /// `offThread` 阻塞调用链转成异步进度回调；仅上传阶段（0-100%）有真实数值，
    /// 安装/验证仍为阶段驱动。
    func install(
        ipaData: Data,
        bundleID: String,
        isSelfReplacement: Bool,
        onProgress: @escaping @Sendable (Double) async -> Void
    ) async throws {
        try await install(
            ipaData: ipaData,
            bundleID: bundleID,
            isSelfReplacement: isSelfReplacement,
            onProgress: onProgress,
            onLateCompletion: { _ in }
        )
    }

    func install(
        ipaData: Data,
        bundleID: String,
        isSelfReplacement: Bool,
        onProgress: @escaping @Sendable (Double) async -> Void,
        onLateCompletion: @escaping @Sendable (Result<Void, HardTimeout.LateCompletionError>) async -> Void
    ) async throws {
        #if !targetEnvironment(simulator)
        let ipaMB = Double(ipaData.count) / 1_000_000
        // 合并调用 = 上传（对齐原 push 预算，封顶 30 分钟）+ 安装（600 秒）
        let mergedTimeout = Self.mergedInstallBudgetSeconds(ipaMB: ipaMB)
        let maxAttempts = 3
        let installRoute = cachedStartRoute ?? .automatic
        let expectedDevice: String?
        if let cachedDeviceIdentifier {
            expectedDevice = cachedDeviceIdentifier
        } else {
            expectedDevice = await storedDeviceIdentifier()
        }
        var firstError: Error?
        var lastError: Error?
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            try Self.requireUploadCapacity(ipaData.count)
            let submittedAt = OSAllocatedUnfairLock(initialState: Optional<ContinuousClock.Instant>.none)
            do {
                try await requireReady()
                // 第一次尝试前做一次**有界**的缓存会话活性探测。
                // 只记日志、不改行为 —— 理由见 `probeCachedSessionIfStale()` 的说明。
                if attempt == 1 { await probeCachedSessionIfStale() }
                let syncProgress: @Sendable (Double) -> Void = { [onProgress] p in
                    if p >= nativeInstallSubmissionProgress {
                        submittedAt.withLock { if $0 == nil { $0 = .now } }
                    }
                    // 上传进度 0→100% 逐值透传；到达 100%（p == 1.0）即视为上传结束、立即
                    // 发 1.01 把阶段切到「正在安装」，而不是等 Rust 在预检（连 instproxy +
                    // lookup + afcd 快照）之后才发的 101 哨兵——预检在无线配对 + 大文件 +
                    // 设备 IO 繁忙时可长达数十秒，进度条会假停在 100% 干等。后续 101 哨兵
                    // 到达时 stage 已是 .installing，切阶段逻辑幂等无副作用。
                    // 自更新同样只更新阶段，不再主动挂起承载安装连接的进程。
                    if p >= 1.0 {
                        Task { await onProgress(1.01) }
                        return
                    }
                    Task { await onProgress(p) }
                }
                if isSelfReplacement {
                    // 自替换也必须让 installation_proxy 完整返回；iOS 成功替换应用时会自然
                    // 终止旧进程。提前 suspend 会冻结当前连接并留下旧 profile。
                    try await runSelfReplacementInstall(
                        bundleID: bundleID,
                        context: "包 \(Self.megabyteText(ipaMB))，第 \(attempt)/\(maxAttempts) 次",
                        budget: mergedTimeout,
                        start: {
                            try installIPAUsingActivePairingTransport(
                                bundleID: bundleID,
                                ipaData: ipaData,
                                progress: syncProgress
                            )
                        }
                    )
                } else {
                    await log(
                        "开始安装：\(bundleID)，包 \(Self.megabyteText(ipaMB))，"
                        + "第 \(attempt)/\(maxAttempts) 次，等待上限 \(Int(mergedTimeout)) 秒"
                    )
                    let startedAt = Date()
                    // 与自替换共用同一个心跳：安装阶段 installd 不回报进度，
                    // 没有它，一次卡住的普通安装在日志上就是一段**完全空白**
                    // （2026-09-17 真机卡了 9 分多钟，导出的日志里一行都没有）。
                    let heartbeat = beginInstallHeartbeat("安装", budget: mergedTimeout)
                    // The UI also displays "installing" at 100% upload. Only the native
                    // 101 marker above can start the cellular recovery grace period.
                    let submissionID = UUID()
                    if installRoute == .cellularOffline {
                        // Reuse the identity checked by this channel. Do not open another
                        // device service or change the session while installd is running.
                        let verified = cachedDeviceRouteKind == .externalTunnel && expectedDevice != nil
                            && cachedDeviceIdentifier == expectedDevice && verifiedTunnelHost != nil
                            && verifiedTunnelHost?.routeSignature == cachedTunnelRouteSignature
                        cellularSubmission = CellularSubmission(
                            attempt: submissionID, bundleID: bundleID, started: submittedAt,
                            revision: diagnosticSessionRevision, verifiedHost: verified ? verifiedTunnelHost?.host : nil
                        )
                    }
                    defer {
                        if cellularSubmission?.attempt == submissionID { cellularSubmission = nil }
                        heartbeat.cancel()
                    }
                    let outcome = await offThread(
                        seconds: mergedTimeout,
                        cancelsWorkOnTimeout: false,
                        onLateCompletion: { result in
                            if case .failure(let error) = result,
                               submittedAt.withLock({ $0 != nil }),
                               Self.isUncertainInstallReply(error.description) {
                                await onLateCompletion(.failure(.init(
                                    description: error.description, installReplyUnavailable: true
                                )))
                            } else {
                                await onLateCompletion(result)
                            }
                        }
                    ) {
                        try installIPAUsingActivePairingTransport(
                            bundleID: bundleID,
                            ipaData: ipaData,
                            progress: syncProgress
                        )
                    }
                    if case .some(.failure(let installError)) = outcome {
                        await log(
                            "安装调用抛错：\(bundleID)，耗时 \(Self.elapsedText(since: startedAt))，"
                            + "原因：\(Self.diagnostic(installError))",
                            level: .error
                        )
                        throw installError
                    }
                    guard outcome != nil else {
                        // 「已等待」必须报**实际**等待，不能报预算上限：2026-09-25 真机
                        // （构建 40）同一条日志里心跳写着「已等待 46 秒」、这一行却写
                        // 「已等待 803 秒」，两个数字互相矛盾 —— 把「是不是真等了 803 秒」
                        // 变成了必须再查一遍的问题，而它本来只是一条日志。
                        let waited = Int(Date().timeIntervalSince(startedAt))
                        // 用户主动取消也会让 `offThread` 返回 nil：`HardTimeout.run` 的
                        // 父任务取消分支 resume 的是 `CancellationError`，而
                        // `BlockingCall.bounded` 把它折叠成了 nil。不区分就会把「我点了取消」
                        // 记成「安装超时」（真机 14:10:49：取消与 702t 出现在同一秒）。
                        // 两种情况底层那次安装都还在跑 ⇒ 都不重试，但成因必须分开写，
                        // 并且取消要原样抛 `CancellationError`（见下方 catch 的说明）。
                        if Task.isCancelled {
                            await log(
                                "安装等待被取消：\(bundleID)，已等待 \(waited) 秒"
                                + "（未到上限 \(Int(mergedTimeout)) 秒）；"
                                + "底层安装调用不会被取消，仍可能完成安装",
                                level: .warning
                            )
                            throw CancellationError()
                        }
                        await log(
                            "安装等待超时：\(bundleID)，已等待 \(waited) 秒"
                            + "（上限 \(Int(mergedTimeout)) 秒）",
                            level: .warning,
                            code: Self.installTimeoutFailure.code
                        )
                        throw Self.installTimeoutFailure
                    }
                    await log("安装调用已返回：\(bundleID)，耗时 \(Self.elapsedText(since: startedAt))")
                }
                return
            } catch {
                // 用户取消：既不重试、也不做重试前的 `Minimuxer.reset()`（那会把可能仍在
                // 跑着的那次安装连接拆掉）—— 原样抛出。`runSigning` 的
                // `catch is CancellationError` 才是取消该走的出口：不弹窗、不记失败历史
                // （旧行为把它折成 702t，于是「我点了取消」在签名历史里留下一条失败）。
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                if firstError == nil { firstError = error }
                lastError = error
                await noteVPNDropIfNeeded(error)
                // 超时必须按「确定性拒绝」处理 —— 立即终止，不再重传重试（R05）。
                // 原因见 isTimeoutInstallError 的注释：底下那次安装很可能还在跑。
                // 原样抛出而不是走末尾的 installationFailure 归类：超时文案本身就是
                // 给用户看的解释（含「已停止等待、不会重试」），归类会把它改写成
                // 泛泛的「安装失败」并丢掉恢复指引。
                if Self.isTimeoutInstallError(error) {
                    throw error
                }
                // 自替换被闸门拒绝：重试只会被同一个闸门再拒一次，
                // 而重试路径里的 Minimuxer.reset() 还会把可能仍在跑的安装连接拆掉。
                if Self.isSelfReplacementBusyError(error) {
                    guard !isSelfReplacement, await SigningCoordinator.canContinueCurrentRound() else { throw error }
                    // The other native command is still running. Reset would sever its connection.
                    try await Task.sleep(for: .seconds(2))
                    continue
                }
                let detail = Self.errorDetail(error)
                if Self.isTerminalInstallError(detail) {
                    break
                }
                let packageMissing = detail.contains("MissingPackagePath")
                if submittedAt.withLock({ $0 != nil }), !packageMissing {
                    // OperationFailed is a device reply. A lost transport reply
                    // leaves installd free to complete after our connection ended.
                    if !Self.isUncertainInstallReply(detail) { break }
                    await log(
                        "安装提交后未收到结果：\(bundleID)；\(Self.diagnostic(error))",
                        level: .warning,
                        code: Self.installReplyUnavailableFailure.code
                    )
                    throw Self.installReplyUnavailableFailure
                }
                let recoverableStagingFailure = packageMissing
                    || Self.isRecoverableBeforeInstallSubmission(error, detail: detail)
                if attempt >= maxAttempts {
                    guard !isSelfReplacement, recoverableStagingFailure,
                          await SigningCoordinator.canContinueCurrentRound() else { break }
                }
                if attempt > 1 {
                    try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
                }
                do {
                    if !packageMissing || attempt.isMultiple(of: maxAttempts) {
                        // A second app can be signing concurrently. Its submitted install owns the connection.
                        while Self.nativeInstallCommandIsActive() {
                            guard await SigningCoordinator.canContinueCurrentRound() else { throw error }
                            try await Task.sleep(for: .seconds(2))
                        }
                        // A stale staging view gets a fresh session only between complete upload/install attempts.
                        // Rebuild the verified route after reset clears the native endpoint.
                        // Refreshing the network observer alone does not initialize the muxer.
                        if RemotePairingPortPolicy.shouldReprobe(detail: detail) {
                            await adoptDiscoveredRemotePairingPort(reason: "安装失败后")
                        }
                        await resetConnection(reason: #function)
                        let device = try await start(
                            routePreference: installRoute,
                            timeout: installRoute == .cellularOffline ? 30 : Self.startHardTimeoutSeconds
                        )
                        if let mismatch = Self.pairingMismatchFailure(expected: expectedDevice, actual: device) {
                            await resetConnection(reason: #function)
                            throw mismatch
                        }
                    }
                } catch let recoveryError {
                    if recoveryError is CancellationError || Task.isCancelled { throw CancellationError() }
                    await log(
                        "安装重试未提交：\(bundleID)；首次错误：\(Self.diagnostic(firstError ?? error))；"
                        + "设备连接检查失败：\(Self.diagnostic(recoveryError))",
                        level: .warning
                    )
                    guard !isSelfReplacement,
                          Self.isRecoverableBeforeInstallSubmission(recoveryError, detail: Self.errorDetail(recoveryError)),
                          await SigningCoordinator.canContinueCurrentRound() else { throw recoveryError }
                    try await Task.sleep(for: .seconds(min(attempt, 5) * 2))
                }
            }
        }
        if let firstError, let lastError,
           Self.errorDetail(firstError) != Self.errorDetail(lastError) {
            await log(
                "安装重试结束：\(bundleID)；首次错误：\(Self.diagnostic(firstError))；"
                + "最终错误：\(Self.diagnostic(lastError))",
                level: .warning
            )
        }
        throw Self.installationFailure(lastError ?? Self.channelNotReadyFailure)
        #endif
    }

    func installedAppPresence(bundleID: String) async -> ProfileReclaimPolicy.InstallProbe {
        #if targetEnvironment(simulator)
        return .notInstalled
        #else
        return await probeInstalled(bundleID: bundleID)
        #endif
    }

    func verifyInstalled(bundleID: String) async throws {
        #if targetEnvironment(simulator)
        return
        #else
        try await requireReady()
        // ⚠️ 这里**刻意不调** `Install.resetProvider()`（2026-09-24 删）。
        //
        // 原来那句注释写的是「验证前重置连接，避免用死连接查询」，但那个杠杆**是无效的**：
        // 它只清 Swift 侧的 provider 对象，清不掉 Rust 的 RSD 会话缓存
        //（真正的补救是 `Minimuxer.reset()` 里的 `RustIdevice.invalidateConnection()`，
        // 见本文件 `resetProvider` 那段的注释）。而 `Minimuxer.reset()` 会拆掉
        // **可能仍在服务**的连接（R05）—— 这里刚装完、通道刚被证明活跃，不值得冒这个险。
        // ⇒ 保留它只会造成「死连接场景已经处理过」的错觉；「通道不可信」交给下面的阳性对照。
        var unavailableCount = 0
        var lastProbe: ProfileReclaimPolicy.InstallProbe = .unavailable
        for attempt in 0..<8 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .milliseconds(650)) }
            lastProbe = await probeInstalled(bundleID: bundleID)
            if lastProbe == .installed { return }
            unavailableCount = lastProbe == .unavailable ? unavailableCount + 1 : 0
            if unavailableCount >= 2 { break }
        }
        // A transport failure cannot establish that the app is absent.
        try Task.checkCancellation()
        guard lastProbe == .notInstalled else {
            throw Self.verificationFailure(bundleID: bundleID, positiveControl: .unavailable)
        }
        // 阳性对照拿 Seal 自己问：这段代码正在它里面运行，它必然装着。
        // - 对照答 `.installed` ⇒ 通道可信 ⇒ 确实没装上（707a，去重装）；
        // - 对照答别的（没装 / 查询失败 / 超时）⇒ 通道不可信 ⇒ 只能说「无法验证」（707b）。
        // 折叠成一个结论会让用户去重装一个其实已经装好的 App（原来的形态）。
        let positiveControl = await probeInstalled(
            bundleID: Bundle.main.bundleIdentifier ?? ""
        )
        throw Self.verificationFailure(bundleID: bundleID, positiveControl: positiveControl)
        #endif
    }

    /// 「安装后验证」失败的归类（**纯函数**，便于单测）。
    ///
    /// 两种结论的**下一步动作完全不同**，不能折叠成一个：
    /// - `SEAL-INSTALL-707a`（阳性对照通过 ⇒ 通道可信）：确实没装上 ⇒ 重新安装。
    /// - `SEAL-INSTALL-707b`（对照也没通过 ⇒ 通道不可信）：**结论不成立** ⇒ 先去查通道
    ///   （LocalDevVPN / 配对），而不是白重装一遍。
    ///
    /// 原来只有 `707a` 一种，且判据是折叠 `nil` 的 `lookupApp`
    /// ⇒ 隧道一抖，装好的 App 会被报成「安装后验证失败」。
    static func verificationFailure(
        bundleID: String,
        positiveControl: ProfileReclaimPolicy.InstallProbe
    ) -> ImportFailure {
        guard positiveControl == .installed else {
            return ImportFailure(
                title: "无法确认安装结果",
                reason: "iOS 安装服务查不到 \(bundleID)，但连 Seal 自己也查不到 —— 这是设备通道不可信，不能据此判定这个 App 没装上。",
                recovery: "暂不重新安装；稍后在「已安装」列表刷新确认结果",
                code: "SEAL-INSTALL-707b",
                condition: .deviceServiceUnavailable,
                action: .checkInstallationResult,
                retryDisposition: .manual,
                operation: .install,
                origin: .deviceChannel
            )
        }
        return ImportFailure(
            title: "安装后验证失败",
            reason: "iOS 安装服务未返回已安装的 Bundle ID（\(bundleID)）。",
            recovery: "重新安装已签名的应用",
            code: "SEAL-INSTALL-707a",
            condition: .installationVerificationFailed,
            action: .reinstallFromSignedArtifact,
            retryDisposition: .manual,
            operation: .install,
            origin: .deviceChannel
        )
    }

    #if !targetEnvironment(simulator)
    /// 一次有界的「装了没」探测，**三态**。
    ///
    /// ⚠️ **必须用会抛错的 `Minimuxer.isAppInstalled`，不能用 `Minimuxer.lookupApp`**：
    /// 后者的 `nil` 同时表示「没装」与「查询失败」（`try?` 吞错 +
    /// `Device.getFirstDevice()` 失败也返回 nil）⇒ 拿它当判据会在隧道抖动时
    /// 把「装好了」读成「没装」。
    ///
    /// `BlockingCall.bounded` 超时只结束等待，不会停止同步 FFI；共享执行器会保留闸门
    /// 与设备租约直到原生调用真正返回。单次等待仍沿用 `BlockingCall.deviceServiceTimeoutSeconds`。
    ///
    /// 与设备清单、描述文件操作共用单飞闸门；超时后底层 FFI 仍运行，
    /// 由 `DeviceProfileNativeCall` 保留设备租约直到它真正返回。
    private func probeInstalled(bundleID: String) async -> ProfileReclaimPolicy.InstallProbe {
        let outcome = await DeviceProfileNativeCall.perform(
            operationCoordinator: operationCoordinator,
            seconds: BlockingCall.deviceServiceTimeoutSeconds,
            waitForAvailability: true
        ) {
            try Minimuxer.isAppInstalled(bundleId: bundleID)
        }
        switch outcome {
        case .completed(let result):
            switch result {
            case .success(true): return .installed
            case .success(false): return .notInstalled
            case .failure: return .unavailable
            }
        case .unavailable, .nativeCallMayStillBeRunning:
            return .unavailable
        }
    }
    #endif


    #if !targetEnvironment(simulator)
    private func bindTunnelConfiguration() {
        Minimuxer.bindTunnelConfig(
            TunnelConfigBinding(
                setDeviceIP: { _ in },
                setFakeIP: { _ in },
                setSubnetMask: { _ in },
                getOverrideFakeIP: { Minimuxer.tunnelHost },
                setOverrideEffective: { _ in }
            )
        )
    }

    private func waitForNetworkRefresh(
        rounds: Int,
        delay: Duration
    ) async {
        for _ in 0..<rounds {
            NetworkObserver.shared.refreshEndpoint()
            try? await Task.sleep(for: delay)
        }
    }

    private func readyDeviceIdentifier(
        requiresInstallationService: Bool = true, phoneProbeMilliseconds: UInt32? = nil
    ) async throws -> String? {
        lastDiscoveryDetail = nil
        lastReadinessIssueRaw = nil
        // 用**带原因**的就绪判据替换裸 `isReady()`：判定完全等价
        //（`readyVerdict().isReady == ready()`），区别只在失败时能拿到原因 ——
        // RemotePairing 模式下端口不对必然报 `.tunnelUnreachable`，记进
        // `lastReadinessIssueRaw` 后，`diagnose()` 才归得成 710 并触发端口自愈。
        // 返回 `nil`（探测超时）与过去 `isReady() == false` 同义：原因未知。
        if requiresInstallationService {
            guard let verdict = await readinessVerdict() else { return nil }
            guard verdict.isReady else {
                lastReadinessIssueRaw = verdict.issue?.rawValue
                return nil
            }
        }
        // Rust keeps the 5 s fast path, extending only a verified listener still in flight.
        let wait = phoneProbeMilliseconds.map { Double($0) / 1_000 + 0.25 } ?? Self.blockingCallTimeoutSeconds
        let outcome = await offThread(seconds: wait) {
            () -> DeviceIdentifierFetch in
            do {
                if let phoneProbeMilliseconds {
                    return .identified(try Minimuxer.verifyPhoneIdentity(budgetMilliseconds: phoneProbeMilliseconds))
                }
                return .identified(try Minimuxer.fetchUDIDDetailed())
            } catch {
                let nsError = error as NSError
                return .rejected("\(nsError.domain) (\(nsError.code)): \(Self.errorDetail(error))")
            }
        }
        // offThread 会把闭包结果再包一层 Result，这里需要两层解包：
        // 外层区分“后台执行是否超时/抛错”，内层区分“取 UDID 成功还是设备给出了具体拒绝原因”。
        guard case .some(.success(let inner)) = outcome else { return nil }
        switch inner {
        case .identified(let udid):
            return udid.isEmpty ? nil : udid
        case .rejected(let detail):
            // 保留 Rust 真实拒绝原因（PairVerifyFailed / Socket / TLS-RSD handshake…），
            // 供最终失败精准分类，不再把一切吞成“设备未响应/连接失败”。
            lastDiscoveryDetail = detail
            NSLog("[Seal] device identifier fetch failed: \(detail)")
            return nil
        }
    }

    private static func connectionFailure(_ error: Error) -> ImportFailure {
        let message = diagnostic(error)
        let normalized = message.lowercased()
        if DeviceChannelVPNDropPolicy.isVPNDrop(detail: message) {
            return discoveryFailure(tunnelReachable: true, detail: message)
        }
        if classifyDiscoveryFailure(normalized) == .pairingNotTrusted {
            return ImportFailure(
                title: "设备配对不可用",
                reason: "当前 iPhone 的配对信息不可用或已失效，无法用于安装。",
                recovery: "重新配对当前设备",
                code: "SEAL-INSTALL-703",
                condition: .pairingRequired,
                action: .repairPairing,
                route: .pairing,
                retryDisposition: .manual,
                operation: .install,
                origin: .deviceChannel
            )
        }
        if normalized.contains("trust") || normalized.contains("trusted") {
            return ImportFailure(
                title: "设备尚未信任",
                reason: "当前设备尚未完成信任确认。",
                recovery: "在 iPhone 上信任此设备后重试",
                code: "SEAL-INSTALL-704",
                condition: .deviceTrustRequired,
                action: .trustDevice,
                retryDisposition: .manual,
                operation: .install,
                origin: .deviceChannel
            )
        }
        if normalized.contains("timeout")
            || normalized.contains("timed out")
            || normalized.contains("connection")
            || normalized.contains("network")
            || normalized.contains("refused")
            || normalized.contains("unreachable")
            || normalized.contains("no connection")
            || normalized.contains("nodevice")
            || normalized.contains("no device") {
            return channelNotReadyFailure
        }
        return ImportFailure(
            title: "无法连接到设备",
            reason: "请检查回环连接后重试。",
            recovery: SealVPNRoutePolicy.tunnelUnavailableRecovery,
            code: "SEAL-INSTALL-705"
        )
    }

    private static func installationFailure(_ error: Error) -> ImportFailure {
        // 与 `isTerminalInstallError` **同源**取词（`errorDetail` 对 `ImportFailure`
        // 取 `reason`、其余走 `diagnostic`）—— 用 `diagnostic` 会在 `ImportFailure`
        // 上只拿到 `title`，两张表对同一错误看到不同文本。
        let detail = errorDetail(error)
        if hasInstalledIdentityConflict(detail) { return installedBundleIDConflict }
        if let conflict = coordinatedInstallConflict(detail) { return conflict }
        let lower = detail.lowercased()

        // 确定性失败优先于连接类判断；错误文本里往往同时含 "device"（如
        // "No space left on device"），必须先识别具体根因，否则会被误判成"设备断开"。

        if lower.contains("invalidcompanionappbundleidentifier") {
            return ImportFailure(
                title: "手表组件信息不匹配",
                reason: "系统拒绝安装：应用中的手表关联标识与主应用不一致。",
                recovery: "请重新签名后安装；若仍失败，请导出日志反馈。",
                code: "SEAL-INSTALL-702w",
                condition: .unexpected, action: .copyDiagnostics,
                retryDisposition: .none, operation: .install, origin: .installer
            )
        }

        // 系统明确表示该设备没有可安装的 thinning 变体时，重传不会改变结果。
        if lower.contains("devicenotsupportedbythinning")
            || lower.contains("device not supported by thinning") {
            return ImportFailure(
                title: "此应用不兼容当前设备",
                reason: "Apple 安装服务未找到适用于这台设备的应用变体。\(detail)",
                recovery: "获取支持当前设备型号与 iOS 版本的 IPA 后重试",
                code: "SEAL-INSTALL-702u",
                condition: .unexpected,
                action: .copyDiagnostics,
                retryDisposition: .none,
                operation: .install,
                origin: .installer
            )
        }

        // 1) 存储空间不足（installd copyfile 阶段的内核 errno 28 / ENOSPC）
        if Self.isDeviceStorageExhaustion(detail) {
            return ImportFailure(
                title: "设备存储空间不足",
                reason: "设备在解压并复制应用时空间不足。\(detail)",
                recovery: "删除一个或多个 App 或在系统设置中清理存储空间后重试",
                code: "SEAL-INSTALL-702s",
                condition: .deviceStorageFull,
                action: .freeDeviceStorage,
                retryDisposition: .manual,
                operation: .install,
                origin: .installer
            )
        }

        if isStagingFileFailure(detail) {
            return ImportFailure(
                title: "已停止安装",
                reason: "请重新连接设备后再安装。",
                recovery: "知道了",
                code: "SEAL-INSTALL-702a",
                condition: .unexpected,
                action: .waitThenRetry,
                retryDisposition: .manual,
                operation: .install,
                origin: .installer
            )
        }

        // 2) 免费账号设备级应用上限。只有上限词才给“卸载一个应用”的动作；
        // `ApplicationVerificationFailed` 本身并不等于上限，不能借它猜用户该卸载什么。
        if (lower.contains("maximum") || lower.contains("limit"))
            && (lower.contains("installed app") || lower.contains("apps installed") || lower.contains("free developer"))
            || detail.contains("应用上限") || detail.contains("应用数量已达上限") {
            return ImportFailure(
                title: "达到已安装应用上限",
                reason: "iOS 拒绝安装，因为这台设备的自签应用数量已达上限。",
                recovery: "从手机卸载一个不再使用的自签 App 后重试。",
                code: "SEAL-INSTALL-702l",
                condition: .deviceAppLimitReached,
                action: .removeInstalledApp,
                retryDisposition: .manual,
                operation: .install,
                origin: .installer
            )
        }

        // 3) 签名产物完整性有明确证据时，完整重签才有意义。
        if lower.contains("integrity")
            || lower.contains("code signature")
            || lower.contains("signed resource")
            || lower.contains("invalidsignature")
            || lower.contains("profileexpired")
            || lower.contains("untrusted")
            || detail.contains("完整性") {
            return ImportFailure(
                title: "签名包未通过系统校验",
                reason: "iOS 拒绝了当前签名包的完整性校验。\(detail)",
                recovery: "重新签名后再安装",
                code: "SEAL-INSTALL-702v",
                condition: .signedArtifactInvalid,
                action: .fullResign,
                retryDisposition: .none,
                operation: .install,
                origin: .installer
            )
        }

        // 4) `ApplicationVerificationFailed` / “无法验证”没有足够信息区分上限、签名
        // 或系统临时状态。保留底层文本，绝不伪造具体处置动作。
        if lower.contains("could not be verified")
            || lower.contains("cannot be verified")
            || lower.contains("applicationverificationfailed")
            || lower.contains("verificationfailed")
            || lower.contains("failed to verify")
            || detail.contains("无法验证")
            || detail.contains("无法安装") {
            return ImportFailure(
                title: "iOS 未接受此次安装",
                reason: "系统没有返回足以确认具体原因的信息。\(detail)",
                recovery: ImportFailure.sendLogToAuthor,
                code: "SEAL-INSTALL-702u",
                condition: .unexpected,
                action: .copyDiagnostics,
                retryDisposition: .none,
                operation: .install,
                origin: .installer
            )
        }

        // 5) 设备未连接/断开（精确匹配，不再用宽松的 "device" 子串，避免误伤上文）
        if detail.contains("NoDevice") || detail.contains("no device") {
            return ImportFailure(
                title: "与设备连接断开",
                reason: "设备返回：\(detail)",
                recovery: "检查网络或 VPN 连接后重试；大文件安装请保持 Seal 在前台",
                code: "SEAL-INSTALL-702d"
            )
        }

        return ImportFailure(
            title: "安装失败",
            reason: "设备返回：\(detail)",
            recovery: "确认设备已信任、存储空间充足后重试",
            code: "SEAL-INSTALL-702"
        )
    }

    #endif

    /// offThread 后台取 UDID 的结果：跨 @Sendable 线程只能携带 Sendable 值，
    /// 故用枚举同时表达成功标识与设备给出的具体拒绝原因（Result 的 Failure 必须遵循 Error，String 不行）。
    private enum DeviceIdentifierFetch: Sendable {
        case identified(String)
        case rejected(String)
    }

    /// 底层错误文本 → 拿不到设备标识的根因类别。纯字符串判定，可在模拟器单测。
    enum DeviceDiscoveryCause: Equatable { case pairingNotTrusted, handshake, tunnel, unknown }
    static func classifyDiscoveryFailure(_ detail: String) -> DeviceDiscoveryCause {
        let n = detail.lowercased()
        let pairingMarkers = [
            "pairingrejected", "userdeniedpairing",
            "invalidhostid", "invalid host id", "not paired"
        ]
        let handshakeMarkers = [
            "pairverifyfailed", "pair_verify_failed", "tls", "handshake", "rsd", "opack", "cipher", "psk", "encrypt", "certificate"
        ]
        let tunnelMarkers = [
            "socket", "refused", "timed out", "timeout", "unreachable", "reset by peer",
            "broken pipe", "econn", "network", "not started", "no route", "host is down"
        ]
        if pairingMarkers.contains(where: { n.contains($0) }) { return .pairingNotTrusted }
        if DeviceChannelVPNDropPolicy.isVPNDrop(detail: n) { return .tunnel }
        if handshakeMarkers.contains(where: { n.contains($0) }) { return .handshake }
        if tunnelMarkers.contains(where: { n.contains($0) }) { return .tunnel }
        return .unknown
    }

    /// “设备标识拿不到”的最终失败：结合隧道可达性与底层错误，给出可操作、可区分的引导，
    /// 而不是用一句“请确认 Wi-Fi/LocalDevVPN”掩盖配对未认可、握手失败、隧道不可达等不同根因。
    static func discoveryFailure(tunnelReachable: Bool, detail: String?) -> ImportFailure {
        let suffix = detail.map { "（底层返回：\($0)）" } ?? ""
        if let detail, tunnelReachable {
            switch classifyDiscoveryFailure(detail) {
            case .pairingNotTrusted:
                return ImportFailure(
                    title: "这台 iPhone 尚未信任当前配对",
                    reason: "请在设备页重新配对。使用电脑配对时，请重新导入配对文件。\(suffix)",
                    recovery: "请在设备页重新配对",
                    code: "SEAL-PAIR-211",
                    condition: .pairingRequired,
                    action: .repairPairing,
                    route: .pairing,
                    retryDisposition: .manual,
                    operation: .install,
                    origin: .deviceChannel
                )
            case .handshake:
                return ImportFailure(
                    title: "与设备的安全握手未完成",
                    reason: "\(SealVPNRoutePolicy.activeTunnelName) 已连通，但远程配对的加密/RSD 握手失败。请保持 Seal 在前台、确认已开启开发者模式后重试。\(suffix)",
                    recovery: "保持前台后重试",
                    code: "SEAL-INSTALL-709"
                )
            case .tunnel:
                return ImportFailure(
                    title: "设备服务未建立连接",
                    reason: "请检查回环连接后重试。仍无法连接时，请在设备页重新检测。",
                    recovery: "检查设备连接后重试",
                    code: "SEAL-INSTALL-710",
                    condition: .tunnelUnavailable,
                    action: .retry,
                    retryDisposition: .manual,
                    operation: .install,
                    origin: .deviceChannel
                )
            case .unknown:
                break
            }
        }
        if tunnelReachable == false {
            return failureWithDiagnosticSuffix(vpnTunnelUnavailableFailure, suffix: suffix)
        }
        return failureWithDiagnosticSuffix(deviceNotRespondingFailure, suffix: suffix)
    }

    /// 诊断路径需要把底层详情附到面向用户的原因中，但不能因此把恢复语义退回默认的
    /// `.unexpected` / `.copyDiagnostics`。复制合同字段让“为什么失败”和“下一步做什么”
    /// 仍来自同一个失败模板。
    private static func failureWithDiagnosticSuffix(
        _ failure: ImportFailure,
        suffix: String
    ) -> ImportFailure {
        ImportFailure(
            title: failure.title,
            reason: failure.reason + suffix,
            recovery: failure.recovery,
            code: failure.code,
            condition: failure.condition,
            action: failure.action,
            route: failure.route,
            retryDisposition: failure.retryDisposition,
            operation: failure.operation,
            origin: failure.origin
        )
    }

    private static func pairingMismatchFailure(
        expected: String?,
        actual: String
    ) -> ImportFailure? {
        guard let expected,
              expected.isEmpty == false,
              !PairingDeviceIdentity.matches(expected, actual) else {
            return nil
        }
        return ImportFailure(
            title: "连接到了另一台设备",
            reason: "连接返回的设备与当前配对记录不符。Seal 已保留原配对。",
            recovery: "检查当前设备连接后重试",
            code: "SEAL-PAIR-212",
            condition: .tunnelUnavailable,
            action: .retry,
            route: .pairing,
            retryDisposition: .manual,
            operation: .install,
            origin: .deviceChannel
        )
    }

    private static let missingPairingFailure = ImportFailure(
        title: "设备未配对",
        reason: "当前设备还没有完成配对。",
        recovery: "使用配对助手连接 iPhone 后重试",
        code: "SEAL-PAIR-203b",
        condition: .pairingRequired,
        action: .repairPairing,
        route: .pairing,
        retryDisposition: .manual,
        operation: .install,
        origin: .deviceChannel
    )

    private static var externalVPNRequired: ImportFailure {
        ImportFailure(
            title: "请开启回环 VPN",
            reason: "请在「Seal 自动续签」中选择回环 VPN，或手动开启后重试。",
            recovery: "开启回环 VPN 后重试",
            code: "SEAL-VPN-011",
            condition: .tunnelUnavailable, action: .retry, retryDisposition: .manual,
            operation: .install, origin: .deviceChannel
        )
    }

    private static var vpnTunnelUnavailableFailure: ImportFailure {
        SealVPNRoutePolicy.unavailableFailure
    }

    private static var deviceNotRespondingFailure: ImportFailure {
        ImportFailure(
        title: "设备暂未响应",
        reason: "网络通道已建立，但设备暂时没有回应。",
        recovery: "重新连接设备后重试",
        code: "SEAL-INSTALL-708",
        condition: .unexpected,
        action: .retry,
        retryDisposition: .manual,
        operation: .install,
        origin: .deviceChannel
        )
    }

    private static var channelNotReadyFailure: ImportFailure {
        ImportFailure(
        title: "设备连接失败",
        reason: "请检查网络和回环连接后重试。",
        recovery: "检查设备连接后重试",
        code: "SEAL-INSTALL-706b",
        condition: .tunnelUnavailable,
        action: .retry,
        retryDisposition: .manual,
        operation: .install,
        origin: .deviceChannel
        )
    }

    private static var channelTimeoutFailure: ImportFailure {
        ImportFailure(
        title: "本地通道连接超时",
        reason: "在限定时间内没有建立到配对设备的连接。",
        recovery: "检查设备连接后重试",
        code: "SEAL-INSTALL-706t",
        condition: .tunnelUnavailable,
        action: .retry,
        retryDisposition: .manual,
        operation: .install,
        origin: .deviceChannel
        )
    }

    /// 安装等待超时的用户提示。
    ///
    /// ## ⚠️ 文案必须与**实际行为**一致
    ///
    /// 2026-09-17 发现这里写着「**系统已自动重试**」，而超时路径其实是
    /// **原样抛出、不重试**的（`isTimeoutInstallError` 在重试循环里直接 `throw`，
    /// 理由见 R05：底下那次安装很可能还在跑，重试会在同一个 Bundle ID 上
    /// 造出第二个 installd 命令）。用户读到「已自动重试」会**继续等一个并不存在的重试**。
    ///
    /// 「超过 10 分钟」也是错的：等待上限按包大小算
    /// （`mergedInstallBudgetSeconds` = 上传预算 + 600，小包约 804 秒、大包可到 2400 秒）。
    ///
    /// 这类「文案把用户引向错误预期」的错法与 3018 那次同族：不崩、不编译失败，
    /// 只在真机上让人做出错误判断。
    private static let installTimeoutFailure = ImportFailure(
        title: "安装超时",
        reason: "向设备传输并安装应用超过等待上限仍未完成，已停止等待。"
            + "底层安装调用不会被取消（同步调用没有取消机制），也不会自动重试 —— "
            + "所以它可能在你看到这条提示之后仍然完成安装。"
            + "若多次出现，请检查\(SealVPNRoutePolicy.activeTunnelName)连接是否稳定后再试。",
        recovery: "先等 1–2 分钟，回列表确认这个 App 是否其实已经装上；确认没装上再重试",
        code: "SEAL-INSTALL-702t",
        condition: .installationStillRunning,
        action: .checkInstallationResult,
        retryDisposition: .waitForInFlightWork,
        operation: .install,
        origin: .installer
    )

    static func nativeInstallCommandIsActive() -> Bool {
        guard nativeInstallCommandGate.wait(timeout: .now()) == .success else { return true }
        nativeInstallCommandGate.signal()
        return false
    }

    static func isWaitingForInstallResult(_ failure: ImportFailure) -> Bool {
        failure.code == installReplyUnavailableFailure.code || failure.code == installTimeoutFailure.code
    }

    static let installReplyUnavailableFailure = ImportFailure(
        title: "正在确认安装结果",
        reason: "系统还未确认这次安装。",
        recovery: "稍后在「已安装」列表刷新查看结果",
        code: "SEAL-INSTALL-702p",
        condition: .installationStillRunning,
        action: .checkInstallationResult,
        retryDisposition: .waitForInFlightWork,
        operation: .install,
        origin: .installer
    )

    /// 上一笔自替换安装还没结束就来了第二笔。
    ///
    /// `Minimuxer.stageAndInstall` 是同步阻塞 FFI，没有取消机制：一旦卡住，
    /// 上层既等不到它返回、也取消不掉它，于是同一 Bundle ID 上会同时存在两个
    /// installd 安装命令（R05 要防的「第二次安装」）。真机日志里确实出现过
    /// 91 秒内两次提交，所以这里宁可拒绝，也不制造并发安装。
    private static let selfReplacementAlreadyRunningFailure = ImportFailure(
        title: "上一次安装仍在进行中",
        reason: "设备端上一条安装命令尚未返回，本次没有重复下发。",
        recovery: "等待设备完成安装后刷新列表，再决定是否重试",
        code: "SEAL-INSTALL-738",
        condition: .installationStillRunning,
        action: .restartSeal,
        retryDisposition: .waitForInFlightWork,
        operation: .install,
        origin: .installer
    )
}
