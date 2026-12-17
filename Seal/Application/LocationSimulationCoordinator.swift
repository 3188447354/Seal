import Combine
import CryptoKit
import Foundation
import Minimuxer
import UIKit

@MainActor
final class LocationSimulationCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, singlePoint, updatingPoint, runningRoute, paused, arrived, restoring, restorePending, uncertain

        var hasSession: Bool {
            switch self {
            case .singlePoint, .updatingPoint, .runningRoute, .paused, .arrived, .restoring, .restorePending, .uncertain: true
            case .idle, .connecting: false
            }
        }

        var isBusy: Bool { self == .connecting || self == .updatingPoint || self == .restoring }

        var title: String {
            switch self {
            case .idle: "未启用"
            case .connecting: "正在连接设备"
            case .singlePoint: "正在模拟"
            case .updatingPoint: "正在切换位置"
            case .runningRoute: "路线模拟中"
            case .paused: "路线已暂停"
            case .arrived: "路线已完成"
            case .restoring: "正在恢复"
            case .restorePending: "待确认恢复"
            case .uncertain: "定位待核对"
            }
        }
    }

    @Published private(set) var phase: Phase
    @Published private(set) var applied: SimulationCoordinate?
    @Published private(set) var observed: SimulationCoordinate?
    @Published private(set) var activeRoute: LocationSimulationRoute?
    @Published private(set) var progress = 0.0
    @Published private(set) var routeKilometresPerHour = 0.0
    @Published private(set) var activeRouteTime: TimeInterval = 0
    @Published private(set) var message: String?
    @Published private(set) var hasDeviceConnectionFailure = false
    @Published private(set) var originalPosition: SimulationCoordinate?
    @Published private(set) var restoredPosition: SimulationCoordinate?
    var canReadPrecisePosition: Bool { readback.hasPreciseAuthorization }
    var needsPreciseLocationSettings: Bool { readback.needsPreciseLocationSettings }
    private(set) var activeMapDatum: LocationMapDatum = .unchanged

    private let pairingStore: PairingStore
    private let installChannel: any InstallChannel
    private let operations: OperationCoordinator?
    private let logStore: SealLogStore?
    private let readback = LocationReadback()
    private var recentRealFix: (position: SimulationCoordinate, capturedAt: ContinuousClock.Instant)?
    private let needsRecoveryKey = "seal.location.requiresRestore"
    private let recoveryDeviceKey = "seal.location.restoreDeviceFingerprint"
    private var playTask: Task<Void, Never>?
    private var stationaryMonitorTask: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var movementStarted: ContinuousClock.Instant?
    private let routeClock = ContinuousClock()
    private var metres = 0.0
    private var targetMetres = 0.0
    private var routeTick: ContinuousClock.Instant?
    private var boundDevice: String?
    private var lastSubmitted: SimulationCoordinate?
    @Published private(set) var awaitingRestoredPosition = false
    private var lastRestoredSimulationPoint: SimulationCoordinate?
    private var restoredPositionSince: Date?
    @Published private(set) var isReadingRestoredPosition = false

    init(pairingStore: PairingStore, installChannel: any InstallChannel,
         operations: OperationCoordinator?, logStore: SealLogStore? = nil) {
        self.pairingStore = pairingStore
        self.installChannel = installChannel
        self.operations = operations
        self.logStore = logStore
        phase = UserDefaults.standard.bool(forKey: needsRecoveryKey) ? .uncertain : .idle
    }

    func realPosition() async -> SimulationCoordinate? {
        if phase.hasSession { return originalPosition }
        if awaitingRestoredPosition { return await readRestoredPosition() }
        let coordinate = await readback.freshPosition(after: .now, purpose: .realPosition)
        guard phase == .idle, !Task.isCancelled else { return nil }
        if let coordinate { recentRealFix = (coordinate, .now) }
        return coordinate
    }

    func readRestoredPosition() async -> SimulationCoordinate? {
        guard phase == .idle, awaitingRestoredPosition, !isReadingRestoredPosition else { return nil }
        isReadingRestoredPosition = true
        defer { isReadingRestoredPosition = false }

        let earliest = max(restoredPositionSince ?? .now, Date().addingTimeInterval(-8))
        guard let coordinate = await readback.freshPosition(
            after: earliest, purpose: .confirmRestore, excluding: lastRestoredSimulationPoint
        ), phase == .idle, awaitingRestoredPosition, !Task.isCancelled else { return nil }

        recentRealFix = (coordinate, .now)
        restoredPosition = coordinate
        awaitingRestoredPosition = false
        lastRestoredSimulationPoint = nil
        restoredPositionSince = nil
        return coordinate
    }

    func start(
        at coordinate: SimulationCoordinate,
        route: LocationSimulationRoute? = nil,
        kilometresPerHour: Double = 0,
        mapDatum: LocationMapDatum = .unchanged
    ) async {
        guard phase == .idle, route == nil || LocationPlaybackSpeed.options.contains(kilometresPerHour) else { return }
        activeMapDatum = route?.mapDatum ?? mapDatum
        phase = .connecting
        awaitingRestoredPosition = false
        restoredPosition = nil
        lastRestoredSimulationPoint = nil
        restoredPositionSince = nil
        message = nil
        hasDeviceConnectionFailure = false
        var submitted = false
        do {
            guard await readback.requestPreciseAuthorization() else { throw LocationFailure.precisePermission }
            readback.setSimulationMonitoring(true)
            originalPosition = recentRealFix.flatMap {
                $0.capturedAt.duration(to: .now) <= .seconds(30) ? $0.position : nil
            }
            let originRead = originalPosition == nil ? Task { @MainActor in
                let point = await readback.freshPosition(after: .now, purpose: .beforeSimulation)
                guard !Task.isCancelled, phase == .connecting else { return }
                originalPosition = point
            } : nil
            defer { originRead?.cancel() }
            try Task.checkCancellation()
            var issuedAt = Date()
            try await withDeviceOperation {
                boundDevice = try await connect(expected: nil)
                originRead?.cancel()
                await originRead?.value
                try Task.checkCancellation()
                recentRealFix = nil
                submitted = true
                if let boundDevice {
                    UserDefaults.standard.set(Self.deviceFingerprint(boundDevice), forKey: recoveryDeviceKey)
                }
                UserDefaults.standard.set(true, forKey: needsRecoveryKey)
                issuedAt = Date()
                try await send(coordinate, start: true)
            }
            try await verify(coordinate, issuedAt: issuedAt)
            activeRoute = route
            routeKilometresPerHour = kilometresPerHour
            activeRouteTime = 0
            metres = 0
            progress = 0
            phase = route == nil ? .singlePoint : .runningRoute
            if route != nil { play() } else { monitorStationarySession() }
        } catch {
            readback.setSimulationMonitoring(false)
            phase = submitted ? .uncertain : .idle
            reportOperationFailure(error)
        }
    }

    @discardableResult
    func updatePoint(to coordinate: SimulationCoordinate, mapDatum: LocationMapDatum) async -> Bool {
        guard phase == .singlePoint, let expectedDevice = boundDevice,
              applied?.matchesExactly(coordinate) != true else { return false }
        phase = .updatingPoint
        message = nil
        hasDeviceConnectionFailure = false
        stationaryMonitorTask?.cancel()
        await stationaryMonitorTask?.value
        var attemptedWrite = false
        var issuedAt = Date()
        do {
            try Task.checkCancellation()
            try await withDeviceOperation {
                guard await stillPairedToSimulationDevice() else { throw LocationFailure.deviceChanged }
                try Task.checkCancellation()
                attemptedWrite = true
                issuedAt = .now
                do {
                    try await send(coordinate, start: false)
                } catch {
                    try Task.checkCancellation()
                    boundDevice = try await connect(expected: expectedDevice)
                    try Task.checkCancellation()
                    issuedAt = .now
                    try await send(coordinate, start: true)
                }
            }
            try await verify(coordinate, issuedAt: issuedAt)
            activeMapDatum = mapDatum
            phase = .singlePoint
            monitorStationarySession()
            return true
        } catch {
            let keepCurrentPoint = !attemptedWrite && (error as? LocationFailure) != .deviceChanged
            phase = keepCurrentPoint ? .singlePoint : .uncertain
            if keepCurrentPoint { monitorStationarySession() }
            else { readback.setSimulationMonitoring(false) }
            reportOperationFailure(error)
            return false
        }
    }

    var estimatedRemaining: TimeInterval {
        guard let activeRoute else { return 0 }
        return LocationPlaybackSpeed.estimatedSeconds(
            distance: activeRoute.distance - metres, kilometresPerHour: routeKilometresPerHour
        )
    }

    func changeRouteSpeed(to kilometresPerHour: Double) {
        guard phase == .runningRoute || phase == .paused,
              LocationPlaybackSpeed.options.contains(kilometresPerHour) else { return }
        guard routeKilometresPerHour != kilometresPerHour else { return }
        if phase == .runningRoute { advanceRouteTarget(to: routeClock.now) }
        routeKilometresPerHour = kilometresPerHour
    }

    func pauseRoute() {
        guard phase == .runningRoute else { return }
        phase = .paused
        stopRouteClock()
        playTask?.cancel()
        endBackgroundTask()
        monitorStationarySession()
    }

    func resumeRoute() async {
        guard phase == .paused, activeRoute != nil else { return }
        stationaryMonitorTask?.cancel()
        await stationaryMonitorTask?.value
        await playTask?.value
        guard phase == .paused else { return }
        message = nil
        hasDeviceConnectionFailure = false
        readback.setSimulationMonitoring(true)
        phase = .runningRoute
        play()
    }

    func restore() async {
        guard phase.hasSession && !phase.isBusy else { return }
        phase = .restoring
        stopRouteClock()
        message = nil
        hasDeviceConnectionFailure = false
        playTask?.cancel()
        stationaryMonitorTask?.cancel()
        readback.cancelSimulationConfirmation()
        endBackgroundTask()
        await playTask?.value
        await stationaryMonitorTask?.value
        // Complete the simulation's background subscription before opening a fresh real-location read.
        readback.setSimulationMonitoring(false)
        var connectionError: (any Error)?
        var stopSent = false
        var exclusion = lastSubmitted ?? applied

        for attempt in 1...2 {
            var verificationStart = Date()
            do {
                try Task.checkCancellation()
                verificationStart = try await stopSimulation(reconnect: attempt > 1)
                stopSent = true
                connectionError = nil
                message = nil
                await logRestore("已发出停止模拟指令，等待系统真实定位（第 \(attempt) 次）", code: "SEAL-LOC-021")
            } catch {
                connectionError = error
                let code = (error as? ImportFailure)?.code ?? ((error as? LocationFailure) == .deviceBusy ? "device-busy" : "device-error")
                await logRestore("停止模拟连接未完成（\(code)）", code: "SEAL-LOC-022", level: .warning)
                if (error as? LocationFailure) == .deviceChanged || Task.isCancelled { break }
                // Re-establish the transport promptly instead of spending a full GPS
                // readback window on an attempt that failed to send the stop command.
                if attempt == 1, DeviceChannelTransientPolicy.isTransientChannelFailure(error) { continue }
            }
            let position = await readback.freshPosition(
                after: verificationStart, purpose: .confirmRestore, excluding: exclusion,
                completesOnRealSource: true
            )
            if !Task.isCancelled, position != nil || readback.verifiedRealSourceDuringRestore {
                finishRestore(at: position, verifiedAfter: verificationStart, excluding: exclusion)
                let outcome = position == nil ? "系统已退出模拟，精确坐标尚未取得" : "恢复定位完成，已读到系统真实位置"
                await logRestore("\(outcome)；\(readback.restoreEvidenceSummary)", code: "SEAL-LOC-023")
                return
            }
            if let observed = readback.simulatedFixDuringRestore { exclusion = observed }
            guard attempt == 1, !Task.isCancelled else { break }
            let stillSimulated = readback.simulatedFixDuringRestore != nil
            guard stopSent && readback.hasLocationAuthorization else { break }
            let retryReason = stillSimulated ? "系统仍返回模拟位置" : "系统位置回读超时"
            await logRestore("\(retryReason)，重连并补发停止指令；\(readback.restoreEvidenceSummary)", code: "SEAL-LOC-024", level: .warning)
        }

        if readback.simulatedFixDuringRestore != nil {
            message = "设备仍在模拟定位，请重试。"
        } else if stopSent {
            message = readback.hasPreciseAuthorization
                ? "暂未确认恢复，请保持设备解锁后重试。"
                : "暂未确认恢复。请允许 Seal 使用精确位置后重试。"
        } else {
            if let connectionError {
                reportOperationFailure(connectionError)
            } else {
                message = "暂未确认恢复，请保持设备解锁后重试。"
            }
        }
        phase = .restorePending
        await logRestore("尚未核实真实定位；停止指令发送=\(stopSent ? "是" : "否")；\(readback.restoreEvidenceSummary)",
                         code: "SEAL-LOC-025", level: .warning)
    }

    private func stopSimulation(reconnect: Bool) async throws -> Date {
        try await withDeviceOperation {
            if !reconnect, await stillPairedToSimulationDevice(),
               try await BlockingCall.run({ Minimuxer.hasLocationSimulationSession() }).get() {
                do { return try await submitStopSimulation() }
                catch { try Task.checkCancellation() }
            }
            boundDevice = try await connect(expected: boundDevice, restoring: true)
            return try await submitStopSimulation()
        }
    }

    private func submitStopSimulation() async throws -> Date {
        try await BlockingCall.run {
            let submittedAt = Date()
            try Minimuxer.stopLocationSimulation()
            return submittedAt
        }.get()
    }

    private func finishRestore(
        at position: SimulationCoordinate?, verifiedAfter: Date, excluding simulatedPoint: SimulationCoordinate?
    ) {
        restoredPosition = position
        originalPosition = nil
        recentRealFix = position.map { ($0, .now) }
        lastRestoredSimulationPoint = position == nil ? simulatedPoint : nil
        restoredPositionSince = position == nil ? verifiedAfter : nil
        awaitingRestoredPosition = position == nil
        applied = nil
        observed = nil
        activeRoute = nil
        routeKilometresPerHour = 0
        activeRouteTime = 0
        progress = 0
        boundDevice = nil
        lastSubmitted = nil
        UserDefaults.standard.removeObject(forKey: needsRecoveryKey)
        UserDefaults.standard.removeObject(forKey: recoveryDeviceKey)
        message = nil
        phase = .idle
    }

    func recordGPXImportFailure(_ error: Error) async {
        await logRestore("GPX 导入失败：" + error.localizedDescription, code: "SEAL-LOC-041", level: .warning)
    }

    private func logRestore(_ message: String, code: String, level: SealLogEntry.Level = .info) async {
        try? await logStore?.append(category: .system, level: level, message: message, code: code)
    }

    private func play() {
        guard let route = activeRoute else { return }
        let started = routeClock.now
        movementStarted = started
        routeTick = started
        targetMetres = metres
        if !readback.isMonitoringSimulationInBackground && backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Seal location route") { [weak self] in
                Task { @MainActor in
                    guard let self, self.phase == .runningRoute else { return }
                    self.pauseRoute()
                    self.message = "系统已暂停路线。可以返回 Seal 继续。"
                }
            }
        }
        playTask = Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled && self?.phase == .runningRoute {
                do { try await clock.sleep(for: .milliseconds(750), tolerance: .milliseconds(50)) }
                catch { break }
                guard let self, phase == .runningRoute else { break }
                let thermalState = ProcessInfo.processInfo.thermalState
                if thermalState == .serious || thermalState == .critical {
                    pauseRoute()
                    readback.setSimulationMonitoring(false)
                    message = "设备温度较高，路线已暂停。降温后可继续。"
                    break
                }
                advanceRouteTarget(to: clock.now)
                let next = targetMetres
                let coordinate = route.coordinate(at: next)
                do {
                    let issuedAt = Date()
                    try await withDeviceOperation {
                        guard await stillPairedToSimulationDevice() else { throw LocationFailure.deviceChanged }
                        do {
                            try await send(coordinate, start: false)
                        } catch {
                            try Task.checkCancellation()
                            guard phase == .runningRoute, let expected = boundDevice else { throw error }
                            boundDevice = try await connect(expected: expected)
                            try Task.checkCancellation()
                            guard phase == .runningRoute else { throw CancellationError() }
                            try await send(coordinate, start: true)
                        }
                    }
                    guard phase != .restoring else { break }
                    try await verify(coordinate, issuedAt: issuedAt)
                    // A write in flight can finish while the user is pausing or stopping.
                    metres = next
                    progress = next / route.distance
                    if (phase == .runningRoute || phase == .paused) && next == route.distance {
                        phase = .arrived
                        stopRouteClock()
                        endBackgroundTask()
                        monitorStationarySession()
                    }
                } catch {
                    if phase == .runningRoute {
                        phase = (error as? LocationFailure) == .deviceBusy ? .paused : .uncertain
                        stopRouteClock()
                        reportOperationFailure(error)
                    } else if phase == .paused && !(error is CancellationError) && (error as? LocationFailure) != .deviceBusy {
                        phase = .uncertain
                        reportOperationFailure(error)
                    }
                    if phase == .uncertain { readback.setSimulationMonitoring(false) }
                    if phase == .paused { monitorStationarySession() }
                    endBackgroundTask()
                    break
                }
            }
        }
    }

    private func advanceRouteTarget(to now: ContinuousClock.Instant) {
        guard let previous = routeTick, let activeRoute else { return }
        routeTick = now
        let elapsed = previous.duration(to: now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        targetMetres = min(activeRoute.distance, targetMetres + routeKilometresPerHour / 3.6 * seconds)
    }

    private func stopRouteClock() {
        routeTick = nil
        guard let movementStarted else { return }
        let duration = movementStarted.duration(to: routeClock.now).components
        activeRouteTime += Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        self.movementStarted = nil
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func monitorStationarySession() {
        stationaryMonitorTask?.cancel()
        stationaryMonitorTask = Task { [weak self] in await self?.verifyStationarySession() }
    }

    private func verifyStationarySession() async {
        let monitoredPhase = phase
        guard [.singlePoint, .paused, .arrived].contains(monitoredPhase) else { return }
        while !Task.isCancelled && phase == monitoredPhase {
            let sameDevice = await stillPairedToSimulationDevice()
            let alive = sameDevice
                ? ((try? await BlockingCall.run { Minimuxer.hasLocationSimulationSession() }.get()) == true)
                : false
            guard !Task.isCancelled, phase == monitoredPhase else { return }
            let thermalState = ProcessInfo.processInfo.thermalState
            if !alive && thermalState != .serious && thermalState != .critical {
                do {
                    guard sameDevice, let expected = boundDevice, let coordinate = applied else {
                        throw LocationFailure.deviceChanged
                    }
                    var issuedAt = Date()
                    try await withDeviceOperation {
                        boundDevice = try await connect(expected: expected)
                        try Task.checkCancellation()
                        guard phase == monitoredPhase else { throw CancellationError() }
                        issuedAt = .now
                        try await send(coordinate, start: true)
                    }
                    guard !Task.isCancelled, phase == monitoredPhase else { return }
                    try await verify(coordinate, issuedAt: issuedAt)
                } catch {
                    guard !Task.isCancelled, phase == monitoredPhase else { return }
                    if (error as? LocationFailure) != .deviceBusy {
                        readback.setSimulationMonitoring(false)
                        phase = .uncertain
                        hasDeviceConnectionFailure = Self.isDeviceConnectionFailure(error)
                        message = "设备定位连接已断开。检查设备连接后，可以重试恢复真实定位。"
                        return
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(12), tolerance: .seconds(1)) }
            catch { return }
        }
    }

    private func connect(expected: String?, restoring: Bool = false) async throws -> String {
        guard let pairing = try await pairingStore.current(), pairing.isRemotePairing else {
            throw LocationFailure.pairing
        }
        if let expected, pairing.effectiveDeviceIdentifier?.caseInsensitiveCompare(expected) != .orderedSame {
            throw LocationFailure.deviceChanged
        }
        let recoveryFingerprint = restoring ? UserDefaults.standard.data(forKey: recoveryDeviceKey) : nil
        if let recoveryFingerprint {
            guard let identifier = pairing.effectiveDeviceIdentifier,
                  Self.deviceFingerprint(identifier) == recoveryFingerprint else { throw LocationFailure.deviceChanged }
        }
        let attached = if restoring {
            try await installChannel.startForLocationRestoration()
        } else {
            try await installChannel.startForLocationSimulation()
        }
        let current = try await pairingStore.current()
        guard current?.isRemotePairing == true,
              current?.effectiveDeviceIdentifier?.caseInsensitiveCompare(attached) == .orderedSame,
              expected == nil || expected?.caseInsensitiveCompare(attached) == .orderedSame,
              recoveryFingerprint == nil || Self.deviceFingerprint(attached) == recoveryFingerprint else {
            throw LocationFailure.deviceChanged
        }
        guard Minimuxer.supportsLocationSimulation else { throw LocationFailure.pairing }
        return attached
    }

    private static func deviceFingerprint(_ identifier: String) -> Data {
        Data(SHA256.hash(data: Data(identifier.lowercased().utf8)))
    }

    private func stillPairedToSimulationDevice() async -> Bool {
        guard let boundDevice, let pairing = try? await pairingStore.current(), pairing.isRemotePairing else {
            return false
        }
        return pairing.effectiveDeviceIdentifier?.caseInsensitiveCompare(boundDevice) == .orderedSame
    }

    private func withDeviceOperation<T>(_ work: @MainActor () async throws -> T) async throws -> T {
        guard let operations else { return try await work() }
        guard let lease = operations.begin(.simulatingLocation) else { throw LocationFailure.deviceBusy }
        defer { operations.end(lease) }
        guard let nativeLease = await operations.acquireNativeDeviceSessionLease() else {
            throw LocationFailure.deviceBusy
        }
        defer { operations.releaseDeviceSessionLeaseAfterNativeCall(nativeLease) }
        return try await work()
    }

    private func send(_ coordinate: SimulationCoordinate, start: Bool) async throws {
        lastSubmitted = coordinate
        try await BlockingCall.run {
            try Minimuxer.simulateLocation(latitude: coordinate.latitude, longitude: coordinate.longitude, start: start)
        }.get()
    }

    private func verify(_ coordinate: SimulationCoordinate, issuedAt: Date) async throws {
        let actual = await readback.freshPosition(after: issuedAt, purpose: .confirmSimulation, expected: coordinate)
        applied = coordinate
        observed = actual
        guard let observed else { throw LocationFailure.noReadback }
        guard observed.matchesExactly(coordinate) else { throw LocationFailure.coordinateMismatch }
    }

    private static func isDeviceConnectionFailure(_ error: any Error) -> Bool {
        if let failure = error as? ImportFailure, failure.condition == .tunnelUnavailable { return true }
        return DeviceChannelTransientPolicy.isTransientChannelFailure(error)
    }

    private func reportOperationFailure(_ error: any Error) {
        message = readable(error)
        hasDeviceConnectionFailure = Self.isDeviceConnectionFailure(error)
    }

    private func readable(_ error: any Error) -> String {
        if let error = error as? LocationFailure { return error.description }
        if let error = error as? ImportFailure {
            if error.code == "SEAL-INSTALL-710" {
                return "请检查回环连接后重试。仍无法连接时，请在设备页重新检测。"
            }
            return error.reason
        }
        return "设备未确认定位请求。请检查开发者模式和设备连接后重试。"
    }

    private enum LocationFailure: Error, Equatable {
        case pairing, deviceChanged, deviceBusy, precisePermission, noReadback, coordinateMismatch

        var description: String {
            switch self {
            case .pairing: "请先在设备页完成远程配对，再使用虚拟定位。"
            case .deviceChanged: "当前连接设备与定位会话不一致，请检查设备配对。"
            case .deviceBusy: "设备正在执行其他操作。结束后可以继续。"
            case .precisePermission: "请允许 Seal 使用精确位置。"
            case .noReadback: "设备已接收指令，但尚未读到新的模拟坐标。"
            case .coordinateMismatch: "设备读回的坐标与发送值不一致。"
            }
        }
    }
}
