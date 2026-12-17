import Combine
import Foundation
import NetworkExtension
import os

/// Routes device-channel work according to the signing identity of the running
/// Seal. Apple distribution-signed builds use SealTunnel regardless of whether
/// their profile is in-house or device-limited. Development-signed builds keep
/// using LocalDevVPN. iOS still requires the signed host and extension profiles
/// to authorize Packet Tunnel explicitly.
struct SealVPNOnDemandActivator: VPNOnDemandActivating {
    private let logStore: SealLogStore?

    private let emProxy: EMProxyService?

    init(logStore: SealLogStore? = nil, emProxy: EMProxyService? = nil) {
        self.emProxy = emProxy
        self.logStore = logStore
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mjorb.seal",
        category: "DeviceTunnel"
    )

    func releaseLocalService() async {
        await emProxy?.stop()
    }

    func probeTunnel() async -> Bool {
        // No system VPN configuration is started by this probe.
        await reachableDeviceHost() != nil
    }

    func reachableDeviceHost() async -> String? {
        await reachableDeviceHosts().first
    }

    func reachableDeviceHosts() async -> [String] {
        await probeHosts(port: nil)
    }

    func reachableDeviceHosts(port: UInt16) async -> [String] {
        await probeHosts(port: port)
    }

    private func probeHosts(port: UInt16?) async -> [String] {
        guard let emProxy else {
            let external = LocalDevVPNOnDemandActivator()
            if let port { return await external.reachableDeviceHosts(port: port) }
            return await external.reachableDeviceHosts()
        }
        guard let present = DeviceTunnelLink.emProxyClientPresent() else { return [] }
        do {
            try await emProxy.prepare(clientPresent: present)
        } catch is CancellationError {
            return []
        } catch {
            let occupied = error as? EMProxyFailure == .portOccupied
            await recordActivation(occupied ? "回环端口已占用，请关闭另一份回环服务后重试。" :
                "WireGuard 本机服务未启动，请重新连接后重试。", level: .warning)
            return []
        }
        guard present, !Task.isCancelled else { return [] }
        return await LocalDevVPNOnDemandActivator.reachableHosts([EMProxyPeer.device], port: port)
    }

    func ensureTunnel() async -> Bool {
        if emProxy != nil { return await probeTunnel() }
        guard SealVPNRoutePolicy.usesBuiltInTunnel else {
            // 外部隧道由各自客户端管理；检查当前系统是否已暴露可达的设备端点。
            return await LocalDevVPNOnDemandActivator().ensureTunnel()
        }
        if await reachableDeviceHost() != nil { return true }
        await recordActivation("检测到 Apple Distribution 证书签名，正在请求 iOS 启动内置 VPN。", level: .info)
        do {
            try await SealPacketTunnelController.shared.ensureConnected()
            var reachable = await LocalDevVPNOnDemandActivator().probeTunnel()
            if reachable == false {
                // 隧道会话自称已连接但设备端口不可达：常见于同一设备装了两个 Seal、
                // 另一个 Seal 的隧道接管系统 VPN 后本会话僵死。先重启本 Seal 隧道
                // 再探测一次，避免直接失败落到「重新配对」。
                if (try? await SealPacketTunnelController.shared.restartIfConnected()) == true {
                    await recordActivation("已重启 Seal 内置隧道，正在重新检查设备端口。", level: .info)
                    reachable = await LocalDevVPNOnDemandActivator().probeTunnel()
                }
            }
            guard reachable else {
                Self.logger.error("SealTunnel restart did not restore device service ports")
                await recordActivation("SealTunnel 已连接，但设备服务端口不可达。", level: .warning)
                return await LocalDevVPNOnDemandActivator().ensureTunnel()
            }
            await recordActivation("SealTunnel 已连接，设备服务端口可达。", level: .info)
            return true
        } catch is CancellationError {
            return await LocalDevVPNOnDemandActivator().probeTunnel()
        } catch {
            Self.logger.error("SealTunnel activation failed: \(error.localizedDescription, privacy: .public)")
            return await fallBackToLocalDevVPN(error)
        }
    }

    func reconnectTunnel() async -> Bool {
        if let emProxy {
            guard !Task.isCancelled else { return false }
            await emProxy.stop()
            return await probeTunnel()
        }
        guard SealVPNRoutePolicy.usesBuiltInTunnel else {
            return await LocalDevVPNOnDemandActivator().reconnectTunnel()
        }
        do {
            guard try await SealPacketTunnelController.shared.restartIfConnected() else { return false }
            await recordActivation("已重启 Seal 内置隧道，正在用原配对重新连接。", level: .info)
            return true
        } catch is CancellationError {
            return false
        } catch {
            await recordActivation("重启 Seal 内置隧道失败：\(error.localizedDescription)", level: .warning)
            return false
        }
    }

    /// 短暂启动失败只回退本次操作。缺少扩展属于当前安装包的固定状态。
    private func fallBackToLocalDevVPN(_ error: Error) async -> Bool {
        let reason = error.localizedDescription
        guard !Task.isCancelled else { return false }
        if error as? ActivationError == .tunnelExtensionMissing {
            SealVPNRoutePolicy.markBuiltInTunnelUnavailable(reason)
        }
        Self.logger.error("SealTunnel unavailable, falling back to external device tunnel: \(reason, privacy: .public)")
        await recordActivation("Seal 内置 VPN 无法启用（\(reason)），已改用外部设备隧道。", level: .warning)
        return await LocalDevVPNOnDemandActivator().ensureTunnel()
    }

    private func recordActivation(_ message: String, level: SealLogEntry.Level) async {
        try? await logStore?.append(category: .system, level: level, message: message, code: "SEAL-INSTALL-701")
    }
}

enum SealVPNRoutePolicy {
    private static let routeLock = NSLock()
    nonisolated(unsafe) private static var builtInUnavailableReasonValue: String?
    private static let packagedPacketTunnel = SealSignedCapabilities.packetTunnelAvailability(in: Bundle.main.bundleURL)

    /// 只有内置隧道真正启动失败后才调用：记录原因并把本进程后续设备操作切到
    /// 外部 LocalDevVPN。签名文件在运行期不可替换，同一次启动里不必反复重试。
    static func markBuiltInTunnelUnavailable(_ reason: String) {
        routeLock.lock()
        builtInUnavailableReasonValue = reason
        routeLock.unlock()
    }

    static var builtInTunnelUnavailableReason: String? {
        routeLock.lock()
        defer { routeLock.unlock() }
        return builtInUnavailableReasonValue
    }

    static let builtInVPNPreferenceKey = "seal.device.builtInVPNEnabled"
    static let enableTunnelTitle = "开启内置回环"

    static var supportsBuiltInTunnel: Bool {
        ProvisioningProfileReader.runningSealDistribution != nil && packagedPacketTunnel != false
    }

    static var canOfferBuiltInSetup: Bool {
        supportsBuiltInTunnel && packagedPacketTunnel == true && builtInTunnelUnavailableReason == nil
    }

    static var builtInVPNEnabled: Bool {
        UserDefaults.standard.bool(forKey: builtInVPNPreferenceKey)
    }

    static var promptsToEnableBuiltInVPN: Bool {
        supportsBuiltInTunnel && !builtInVPNEnabled && builtInTunnelUnavailableReason == nil
    }

    static var usesBuiltInTunnel: Bool {
        supportsBuiltInTunnel && builtInVPNEnabled && builtInTunnelUnavailableReason == nil
    }

    static func isEnableTunnelPrompt(_ failure: ImportFailure) -> Bool {
        failure.condition == .tunnelUnavailable && failure.recovery == enableTunnelTitle
    }

    static var activeTunnelName: String {
        usesBuiltInTunnel ? "Seal 内置 VPN" : "回环隧道"
    }

    static var tunnelUnavailableReason: String {
        usesBuiltInTunnel
            ? "Seal 内置 VPN 通道未连接，无法访问设备服务。"
            : "回环隧道未连接，无法访问设备服务。"
    }

    static var tunnelUnavailableRecovery: String {
        if promptsToEnableBuiltInVPN { return enableTunnelTitle }
        return usesBuiltInTunnel ? "检查设备连接后重试" : "连接能提供设备对端 IP 的隧道后重试"
    }

    static var tunnelUnavailableRoute: FailureRoute {
        usesBuiltInTunnel || promptsToEnableBuiltInVPN ? .pairing : .localDevVPN
    }

    static var unavailableFailure: ImportFailure {
        if promptsToEnableBuiltInVPN {
            return ImportFailure(
                title: "设备连接未就绪",
                reason: "请开启内置回环后重试。",
                recovery: enableTunnelTitle,
                code: "SEAL-INSTALL-701",
                condition: .tunnelUnavailable,
                action: .openLocalDevVPN,
                route: .pairing,
                retryDisposition: .manual,
                operation: .install,
                origin: .deviceChannel
            )
        }
        if usesBuiltInTunnel {
            return ImportFailure(
                title: "Seal 设备通道未就绪",
                reason: "请在「我的」→「设备」检查回环。若其他 VPN 无法连接设备，请先断开它，再开启内置回环。",
                recovery: tunnelUnavailableRecovery,
                code: "SEAL-INSTALL-701",
                condition: .tunnelUnavailable,
                action: .openLocalDevVPN,
                route: tunnelUnavailableRoute,
                retryDisposition: .manual,
                operation: .install,
                origin: .deviceChannel
            )
        }
        return ImportFailure(
            title: "设备连接未就绪",
            reason: "请检查网络和回环连接后重试。",
            recovery: "检查设备连接后重试",
            code: "SEAL-INSTALL-701",
            condition: .tunnelUnavailable,
            action: .retry,
            retryDisposition: .manual,
            operation: .install,
            origin: .deviceChannel
        )
    }

    static var unreachableFailure: ImportFailure {
        ImportFailure(
            title: "设备地址暂不可达",
            reason: "请检查回环连接后重试。仍无法连接时，请在设备页重新检测。",
            recovery: "检查设备连接后重试",
            code: "SEAL-INSTALL-710",
            condition: .tunnelUnavailable,
            action: .retry,
            retryDisposition: .manual,
            operation: .install,
            origin: .deviceChannel
        )
    }
}

/// Preference is permission to connect for a task. The switch reflects only the live session.
struct SealTunnelPolicy {
    enum Owner { case none, manual, automatic }
    var owner: Owner = .none

    private var shortcutStopDeadline: ContinuousClock.Instant?

    init(owner: Owner = .none) { self.owner = owner }

    mutating func expectShortcutStop(now: ContinuousClock.Instant = .now) {
        if owner != .none { shortcutStopDeadline = now.advanced(by: .seconds(15)) }
    }

    mutating func sessionEnded(requestedStop: Bool, shortcut: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        defer {
            owner = .none
            shortcutStopDeadline = nil
        }
        let expected = shortcutStopDeadline.map { now < $0 } ?? false
        return owner != .none && !requestedStop && !shortcut && !expected
    }

    static func mayStart(allowed: Bool, work: Bool, shortcut: Bool, otherVPN: Bool?) -> Bool {
        allowed && work && !shortcut && otherVPN == false
    }

    static func switchIsOn(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connected, .connecting, .reasserting: true
        default: false
        }
    }

    func shouldRelease(busy: Bool, requestedStop: Bool) -> Bool {
        !busy && (requestedStop || owner == .automatic)
    }
}

@MainActor
final class SealPacketTunnelController: ObservableObject {
    static let shared = SealPacketTunnelController()

    @Published private(set) var status: NEVPNStatus = .disconnected
    @Published private(set) var isWaitingToDisconnect = false
    @Published private(set) var connectionMessage: String?
    @Published private(set) var isConfigured = false
    @Published private(set) var changingConfiguration = false
    @Published var asksToSwitchVPN = false
    private var policy = SealTunnelPolicy()
    private weak var operations: OperationCoordinator?
    private weak var location: LocationSimulationCoordinator?
    private var locationObserver: AnyCancellable?
    private var releaseTask: Task<Void, Never>?
    private var pendingConnection: (id: UUID, task: Task<Void, Error>)?
    private var lastAutomaticRestart: ContinuousClock.Instant?
    private var managerLoadTask: Task<Void, Error>?
    private var managerWasLoaded = false
    private var managedTunnel: NETunnelProviderManager?
    private var managedConnection: NEVPNConnection?
    private var statusObservation: AnyCancellable?
    private var statusObservationID = UUID()
    private var restarting = false
    private var shortcutDepth = 0

    var isEnabled: Bool { SealTunnelPolicy.switchIsOn(status) }
    var isBusy: Bool {
        changingConfiguration || isWaitingToDisconnect || status == .connecting ||
            status == .reasserting || status == .disconnecting
    }

    var statusText: String {
        if isWaitingToDisconnect { return "任务完成后关闭" }
        if changingConfiguration && !isEnabled { return "正在配置…" }
        switch status {
        case .connected: return "已连接"
        case .connecting, .reasserting: return "正在连接…"
        case .disconnecting: return "正在断开…"
        default: return connectionMessage ?? (isConfigured ? "未连接" : "未配置")
        }
    }

    var shouldOfferSetup: Bool {
        SealVPNRoutePolicy.canOfferBuiltInSetup && !isConfigured &&
            UserDefaults.standard.object(forKey: SealVPNRoutePolicy.builtInVPNPreferenceKey) == nil
    }

    func bind(operations: OperationCoordinator, location: LocationSimulationCoordinator?) {
        self.operations = operations
        self.location = location
        locationObserver = location?.$phase.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.workDidChange() }
        }
    }

    private var needsConnection: Bool {
        operations?.activeLeases.contains {
            switch $0.kind {
            case .signing, .installing, .renewing, .resettingPairing, .enablingJIT, .simulatingLocation: true
            default: false
            }
        } == true
    }

    private var deviceBusy: Bool {
        if operations?.hasActiveDeviceWork == true || shortcutDepth > 0 { return true }
        switch location?.phase {
        case .some(.idle), .some(.uncertain), .none: return false
        default: return true
        }
    }

    func expectShortcutDisconnect() {
        policy.expectShortcutStop()
    }

    func enterShortcut() { shortcutDepth += 1 }
    func leaveShortcut() {
        shortcutDepth = max(0, shortcutDepth - 1)
        workDidChange()
    }

    private func allowAutomaticUse(_ allowed: Bool) {
        UserDefaults.standard.set(allowed, forKey: SealVPNRoutePolicy.builtInVPNPreferenceKey)
    }

    func setAutomaticUse(_ allowed: Bool) {
        guard isConfigured, !isBusy, !isEnabled else { return }
        connectionMessage = nil
        allowAutomaticUse(allowed)
    }

    /// Only save the profile here. The system asks for consent; connecting remains on demand.
    func configureForAutomaticUse() async {
        guard managerWasLoaded, shouldOfferSetup, !isBusy, !deviceBusy else { return }
        changingConfiguration = true
        defer { changingConfiguration = false }
        do {
            _ = try await configuredConnection()
            connectionMessage = nil
            allowAutomaticUse(true)
        } catch {
            allowAutomaticUse(false)
            connectionMessage = "配置失败，请重新开启"
        }
    }

    func setEnabled(_ enabled: Bool, confirmedSwitch: Bool = false) {
        guard SealVPNRoutePolicy.supportsBuiltInTunnel, !isBusy, enabled != isEnabled else { return }
        connectionMessage = nil
        if !enabled {
            allowAutomaticUse(false)
            isWaitingToDisconnect = true
            workDidChange()
            return
        }
        changingConfiguration = true
        Task {
            defer { changingConfiguration = false }
            if !confirmedSwitch, await DeviceTunnelLink.shortcutTunnelSnapshot()?.isEmpty != true {
                asksToSwitchVPN = true
                return
            }
            do {
                _ = try await configuredConnection()
                allowAutomaticUse(true)
                try await ensureConnected(manual: true)
            } catch {
                allowAutomaticUse(false)
                connectionMessage = "连接失败，请重新开启"
            }
        }
    }

    func refreshStatus(reload: Bool = false) async {
        guard SealVPNRoutePolicy.supportsBuiltInTunnel, !changingConfiguration,
              pendingConnection == nil, !restarting else { return }
        if reload || managedConnection?.status == .invalid { managerWasLoaded = false }
        do {
            _ = try await existingManager()
            publishConnectionStatus()
            if !isConfigured, SealVPNRoutePolicy.builtInVPNEnabled { allowAutomaticUse(false) }
        } catch {
            managerWasLoaded = false
            connectionMessage = "暂时无法确认回环状态"
        }
    }

    func workDidChange() {
        releaseTask?.cancel()
        releaseTask = nil
        guard policy.shouldRelease(busy: deviceBusy, requestedStop: isWaitingToDisconnect) else { return }
        // A subsequent lease may immediately take over the same channel.
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, !self.restarting, self.pendingConnection == nil,
                  self.policy.shouldRelease(busy: self.deviceBusy, requestedStop: self.isWaitingToDisconnect)
            else { return }
            self.isWaitingToDisconnect = false
            self.policy = SealTunnelPolicy()
            guard let session = try? self.ownedTunnelSession(),
                  SealTunnelPolicy.switchIsOn(session.status) else {
                self.publishConnectionStatus()
                return
            }
            self.status = .disconnecting
            session.stopVPNTunnel()
        }
    }

    func prepareForDeviceWork() async {
        guard SealVPNRoutePolicy.usesBuiltInTunnel, needsConnection, shortcutDepth == 0,
              !changingConfiguration, !isWaitingToDisconnect, !Task.isCancelled else { return }
        do {
            try await ensureConnected()
        } catch is CancellationError {
            return
        } catch {
            connectionMessage = "连接失败，请重新开启"
        }
    }

    private let routeModeKey = "seal.route-mode"
    private let routeMode = "device-loopback-v1"
    private let fakeDeviceAddress = "10.7.0.1"
    private let interfaceAddress = "10.7.0.2"

    private func ownedTunnelSession() throws -> NETunnelProviderSession? {
        guard let configuration = managedTunnel?.protocolConfiguration as? NETunnelProviderProtocol,
              configuration.providerBundleIdentifier == (try tunnelProviderBundleIdentifier()),
              configuration.providerConfiguration?[routeModeKey] as? String == routeMode else { return nil }
        return managedConnection as? NETunnelProviderSession
    }

    func restartIfConnected() async throws -> Bool {
        guard SealVPNRoutePolicy.usesBuiltInTunnel, needsConnection, shortcutDepth == 0,
              !restarting, policy.owner == .automatic else { return false }
        _ = try await existingManager()
        guard SealVPNRoutePolicy.usesBuiltInTunnel, let session = try ownedTunnelSession(),
              session.status == .connected || session.status == .reasserting else { return false }
        try Task.checkCancellation()
        let now = ContinuousClock.now
        if let lastAutomaticRestart, now < lastAutomaticRestart.advanced(by: .seconds(45)) { return false }
        restarting = true
        defer {
            restarting = false
            publishConnectionStatus()
            workDidChange()
        }
        lastAutomaticRestart = now
        session.stopVPNTunnel()
        for _ in 0..<20 {
            try Task.checkCancellation()
            if session.status == .disconnected {
                guard await DeviceTunnelLink.shortcutTunnelSnapshot()?.isEmpty == true,
                      SealVPNRoutePolicy.usesBuiltInTunnel, needsConnection, shortcutDepth == 0 else { return false }
                try session.startVPNTunnel()
                try await waitUntilConnected(session)
                return true
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        return false
    }

    func ensureConnected(manual: Bool = false) async throws {
        guard manual || (needsConnection && shortcutDepth == 0 && !changingConfiguration) else {
            throw CancellationError()
        }
        guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
        while let pendingConnection {
            let result = await pendingConnection.task.result
            try Task.checkCancellation()
            guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
            if !pendingConnection.task.isCancelled { return try result.get() }
            if self.pendingConnection?.id == pendingConnection.id { self.pendingConnection = nil }
        }
        let id = UUID()
        let task = Task { try await connect(manual: manual) }
        pendingConnection = (id, task)
        defer {
            if pendingConnection?.id == id {
                pendingConnection = nil
                publishConnectionStatus()
            }
            workDidChange()
        }
        do { try await task.value }
        catch {
            if policy.owner != .none, let session = try? ownedTunnelSession(), session.status == .connecting {
                session.stopVPNTunnel()
            }
            publishConnectionStatus()
            throw error
        }
    }

    private func connect(manual: Bool) async throws {
        try Task.checkCancellation()
        _ = try await existingManager()
        guard managedTunnel?.isEnabled == true, let connection = try ownedTunnelSession(),
              connection.status != .invalid else {
            managerWasLoaded = false
            allowAutomaticUse(false)
            throw ActivationError.invalidSession
        }
        let disconnectDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while connection.status == .disconnecting {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(150))
            if ContinuousClock.now >= disconnectDeadline { throw ActivationError.connectionTimedOut }
        }
        try Task.checkCancellation()
        guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
        switch connection.status {
        case .connected:
            status = .connected
            return
        case .invalid:
            throw ActivationError.invalidSession
        case .connecting, .reasserting:
            break
        default:
            if !manual {
                let otherVPN = await DeviceTunnelLink.shortcutTunnelSnapshot().map { !$0.isEmpty }
                try Task.checkCancellation()
                guard SealTunnelPolicy.mayStart(allowed: SealVPNRoutePolicy.usesBuiltInTunnel,
                        work: needsConnection, shortcut: shortcutDepth > 0, otherVPN: otherVPN),
                      connection.status == .disconnected, connection === managedConnection else {
                    throw CancellationError()
                }
            }
            try connection.startVPNTunnel()
            policy.owner = manual ? .manual : .automatic
            connectionMessage = nil
            status = .connecting
        }

        try await waitUntilConnected(connection)
        status = .connected
    }

    private func waitUntilConnected(_ connection: NEVPNConnection) async throws {
        for _ in 0..<80 {
            try Task.checkCancellation()
            switch connection.status {
            case .connected:
                return
            case .invalid:
                throw ActivationError.invalidSession
            default:
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw ActivationError.connectionTimedOut
    }

    private func existingManager() async throws -> NETunnelProviderManager? {
        if managerWasLoaded { return managedTunnel }
        if let managerLoadTask {
            try await managerLoadTask.value
            return managedTunnel
        }
        let task = Task {
            let providerBundleIdentifier = try tunnelProviderBundleIdentifier()
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            useManager(managers.first { manager in
                (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                    == providerBundleIdentifier
            })
            managerWasLoaded = true
        }
        managerLoadTask = task
        defer { managerLoadTask = nil }
        try await task.value
        return managedTunnel
    }

    private func useManager(_ manager: NETunnelProviderManager?) {
        managedTunnel = manager
        let connection = manager?.connection
        guard connection !== managedConnection else { return }
        managedConnection = connection
        let observationID = UUID()
        statusObservationID = observationID
        statusObservation?.cancel()
        statusObservation = nil
        if let connection {
            // Reloading managers in response to this notification can create
            // another session, which publishes another status notification.
            statusObservation = NotificationCenter.default.publisher(for: .NEVPNStatusDidChange, object: connection)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.statusObservationID == observationID else { return }
                    self.publishConnectionStatus()
                }
        }
        publishConnectionStatus()
    }

    private func publishConnectionStatus() {
        let current = managedConnection?.status ?? .disconnected
        let configured = managedTunnel?.isEnabled == true && current != .invalid && (try? ownedTunnelSession()) != nil
        if isConfigured != configured { isConfigured = configured }
        if current == .disconnected || current == .invalid {
            if !restarting && pendingConnection == nil {
                // A system stop or another VPN taking over cancels automatic reuse.
                if policy.sessionEnded(requestedStop: isWaitingToDisconnect, shortcut: shortcutDepth > 0) {
                    allowAutomaticUse(false)
                }
                isWaitingToDisconnect = false
            }
            if current == .invalid { managerWasLoaded = false }
        }
        if status != current { status = current }
        if current == .connected {
            if policy.owner == .none { policy.owner = .manual }
            if connectionMessage != nil { connectionMessage = nil }
        }
    }

    private func configuredConnection() async throws -> NEVPNConnection {
        let providerBundleIdentifier = try tunnelProviderBundleIdentifier()
        let existing = try await existingManager()
        // The user may have removed this configuration in Settings.
        let manager: NETunnelProviderManager
        if existing != nil, managedConnection?.status == .invalid {
            managerWasLoaded = false
            manager = try await existingManager() ?? NETunnelProviderManager()
        } else {
            manager = existing ?? NETunnelProviderManager()
        }
        try Task.checkCancellation()
        let tunnelProtocol = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        let providerConfiguration = [
            routeModeKey: routeMode,
            "seal.fake-device-address": fakeDeviceAddress,
            "seal.interface-address": interfaceAddress
        ]
        if manager.isEnabled, !manager.isOnDemandEnabled,
           tunnelProtocol.providerBundleIdentifier == providerBundleIdentifier,
           tunnelProtocol.providerConfiguration as? [String: String] == providerConfiguration,
           managedTunnel === manager, let managedConnection {
            return managedConnection
        }
        tunnelProtocol.providerBundleIdentifier = providerBundleIdentifier
        tunnelProtocol.serverAddress = "Seal local device loopback"
        tunnelProtocol.providerConfiguration = providerConfiguration
        manager.protocolConfiguration = tunnelProtocol
        manager.localizedDescription = "Seal 本地设备通道"
        manager.isEnabled = true
        // Seal starts the tunnel only when device services are needed. Never
        // install an always-on/default-route VPN profile.
        manager.isOnDemandEnabled = false
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        useManager(manager)
        guard let managedConnection else { throw ActivationError.invalidSession }
        return managedConnection
    }

    private func tunnelProviderBundleIdentifier() throws -> String {
        let extensionURL = Bundle.main.bundleURL
            .appending(path: "PlugIns/\(SealSignedCapabilities.packetTunnelBundleName)", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: extensionURL.path),
              let extensionBundle = Bundle(url: extensionURL),
              let bundleIdentifier = extensionBundle.bundleIdentifier else {
            throw ActivationError.tunnelExtensionMissing
        }
        return bundleIdentifier
    }

}

private enum ActivationError: LocalizedError, Equatable {
    case tunnelExtensionMissing
    case invalidSession
    case connectionTimedOut

    var errorDescription: String? {
        switch self {
        case .tunnelExtensionMissing:
            "安装包中未找到有效的 SealTunnel 扩展。"
        case .invalidSession:
            "iOS 未能建立 SealTunnel 会话。"
        case .connectionTimedOut:
            "等待 iOS 启动 SealTunnel 超时。"
        }
    }
}
