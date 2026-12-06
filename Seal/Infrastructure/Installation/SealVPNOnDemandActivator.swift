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

    init(logStore: SealLogStore? = nil) {
        self.logStore = logStore
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mjorb.seal",
        category: "DeviceTunnel"
    )

    func probeTunnel() async -> Bool {
        // 被动探测只检查当前系统路由，不要求存在 Seal 自己的 VPN 配置。
        await reachableDeviceHost() != nil
    }

    func reachableDeviceHost() async -> String? {
        // 内置隧道和其他 VPN 都通过系统 utun 暴露接口。统一探测实际可达的配对服务，
        // 不因当前 Seal 的签名类型或隧道提供方隐藏一个已经可用的设备 IP。
        return await LocalDevVPNOnDemandActivator().reachableDeviceHost()
    }

    func reachableDeviceHosts() async -> [String] {
        await LocalDevVPNOnDemandActivator().reachableDeviceHosts()
    }

    func ensureTunnel() async -> Bool {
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
        } catch {
            Self.logger.error("SealTunnel activation failed: \(error.localizedDescription, privacy: .public)")
            return await fallBackToLocalDevVPN(error)
        }
    }

    func reconnectTunnel() async -> Bool {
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
    static let enableTunnelTitle = "开启隧道 VPN"

    static var supportsBuiltInTunnel: Bool {
        ProvisioningProfileReader.runningSealDistribution != nil && packagedPacketTunnel != false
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
                reason: "请开启隧道 VPN 后重试。",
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
                reason: "Seal 已尝试启动内置 VPN，但 iOS 未授权或设备服务端口不可达。主 App 与 SealTunnel 必须分别使用 Bundle ID 匹配、且都授权 packet-tunnel-provider 的签名描述文件；缺少授权时 iOS 不会显示 VPN 确认，也无法由应用绕过。",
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
            reason: "没有发现可访问的设备地址。请确认配对设备已解锁，并检查网络或设备通道后重试。",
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
            reason: "已发现设备地址，但设备服务暂时没有响应。请确认配对设备已解锁、网络可用后重试。",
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

@MainActor
final class SealPacketTunnelController: ObservableObject {
    static let shared = SealPacketTunnelController()

    @Published private(set) var isEnabled = SealVPNRoutePolicy.builtInVPNEnabled
    @Published private(set) var status: NEVPNStatus = .disconnected
    @Published private(set) var isWaitingToDisconnect = false
    @Published private(set) var connectionMessage: String?

    private var preferenceTask: Task<Void, Never>?
    private var pendingConnection: (id: UUID, task: Task<Void, Error>)?
    private var lastAutomaticRestart: ContinuousClock.Instant?
    private var managerLoadTask: Task<Void, Error>?
    private var managerWasLoaded = false
    private var managedTunnel: NETunnelProviderManager?
    private var managedConnection: NEVPNConnection?
    private weak var startRequestedConnection: NEVPNConnection?
    private var statusObservation: AnyCancellable?
    private var statusObservationID = UUID()

    var statusText: String {
        if isWaitingToDisconnect { return "任务完成后关闭" }
        if let connectionMessage { return connectionMessage }
        switch status {
        case .connected: return "已连接"
        case .connecting, .reasserting: return "正在连接…"
        case .disconnecting: return "正在断开…"
        case .disconnected, .invalid: return "未连接"
        @unknown default: return "未连接"
        }
    }

    func setEnabled(_ enabled: Bool, deviceOperationInProgress: @escaping @MainActor () -> Bool) {
        guard SealVPNRoutePolicy.supportsBuiltInTunnel, enabled != isEnabled else { return }
        UserDefaults.standard.set(enabled, forKey: SealVPNRoutePolicy.builtInVPNPreferenceKey)
        isEnabled = enabled
        connectionMessage = nil
        preferenceTask?.cancel()
        preferenceTask = nil
        if enabled {
            startRequestedConnection = nil
            isWaitingToDisconnect = false
            status = .connecting
            preferenceTask = Task {
                defer { if !Task.isCancelled { preferenceTask = nil } }
                do {
                    try await ensureConnected()
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, isEnabled else { return }
                    // A rejected authorization should return the switch to off so it
                    // can be retried explicitly on this device.
                    UserDefaults.standard.set(false, forKey: SealVPNRoutePolicy.builtInVPNPreferenceKey)
                    isEnabled = false
                    connectionMessage = "连接失败，可重新开启"
                    if let startRequestedConnection {
                        await stopIfDisabled(expectedConnection: startRequestedConnection)
                    }
                }
            }
        } else {
            let connectionBeingStarted = pendingConnection?.task
            connectionBeingStarted?.cancel()
            isWaitingToDisconnect = deviceOperationInProgress()
            preferenceTask = Task {
                defer {
                    if !Task.isCancelled {
                        preferenceTask = nil
                        isWaitingToDisconnect = false
                    }
                }
                while deviceOperationInProgress() && !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                _ = await connectionBeingStarted?.result
                guard !Task.isCancelled, !isEnabled else { return }
                isWaitingToDisconnect = false
                await stopIfDisabled()
            }
        }
    }

    func refreshStatus() async {
        guard SealVPNRoutePolicy.supportsBuiltInTunnel else { return }
        do {
            _ = try await existingManager()
            publishConnectionStatus()
        } catch {
            // A transient preferences error should not replace the last observed status.
        }
    }

    private func stopIfDisabled(expectedConnection: NEVPNConnection? = nil) async {
        guard !isEnabled else { return }
        do {
            _ = try await existingManager()
            guard !isEnabled, !Task.isCancelled else { return }
            guard let connection = try ownedTunnelSession(),
                  expectedConnection == nil || expectedConnection === connection else {
                status = .disconnected
                return
            }
            switch connection.status {
            case .connected, .connecting, .reasserting:
                status = .disconnecting
                connection.stopVPNTunnel()
            default:
                status = connection.status
            }
        } catch {
            if !isEnabled, !Task.isCancelled {
                connectionMessage = "暂时无法确认回环状态"
            }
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
        guard SealVPNRoutePolicy.usesBuiltInTunnel else { return false }
        _ = try await existingManager()
        guard SealVPNRoutePolicy.usesBuiltInTunnel, let session = try ownedTunnelSession(),
              session.status == .connected || session.status == .reasserting else { return false }
        try Task.checkCancellation()
        let now = ContinuousClock.now
        if let lastAutomaticRestart, now < lastAutomaticRestart.advanced(by: .seconds(45)) { return false }
        lastAutomaticRestart = now
        session.stopVPNTunnel()
        for _ in 0..<20 {
            try Task.checkCancellation()
            if session.status == .disconnected {
                guard SealVPNRoutePolicy.usesBuiltInTunnel else { return false }
                try session.startVPNTunnel()
                try await waitUntilConnected(session)
                return true
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        return false
    }

    func ensureConnected() async throws {
        guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
        while let pendingConnection {
            let result = await pendingConnection.task.result
            try Task.checkCancellation()
            guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
            if !pendingConnection.task.isCancelled { return try result.get() }
            if self.pendingConnection?.id == pendingConnection.id { self.pendingConnection = nil }
        }
        let id = UUID()
        let task = Task { try await connect() }
        pendingConnection = (id, task)
        defer { if pendingConnection?.id == id { pendingConnection = nil } }
        try await task.value
    }

    private func connect() async throws {
        try Task.checkCancellation()
        let connection = try await configuredConnection()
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
            guard let session = connection as? NETunnelProviderSession else {
                throw ActivationError.invalidSession
            }
            try session.startVPNTunnel()
            startRequestedConnection = session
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
        if current == .disconnected, isEnabled && preferenceTask != nil { return }
        if status != current { status = current }
        if current == .connected, connectionMessage != nil { connectionMessage = nil }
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
        guard SealVPNRoutePolicy.usesBuiltInTunnel else { throw CancellationError() }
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
