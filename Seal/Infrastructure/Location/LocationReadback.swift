import CoreLocation
import Foundation

@MainActor
final class LocationReadback: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum Purpose {
        case realPosition, beforeSimulation, confirmRestore, confirmSimulation

        var timeout: Int {
            switch self {
            case .realPosition: 18
            case .beforeSimulation: 5
            case .confirmRestore: 22
            case .confirmSimulation: 5
            }
        }

    }

    private let manager = CLLocationManager()
    private var earliest = Date.distantPast
    private var newestRestoreSimulationAt: Date?
    private var purpose = Purpose.realPosition
    private var lastSimulated: SimulationCoordinate?
    private var completesOnRealSource = false
    private(set) var simulatedFixDuringRestore: SimulationCoordinate?
    private(set) var verifiedRealSourceDuringRestore = false
    private var restoreFixes = 0
    private var sourceUnknownFixes = 0
    private var bestAccuracyDuringRestore = Double.infinity

    var restoreEvidenceSummary: String {
        let permission = hasPreciseAuthorization ? "精确" : (hasLocationAuthorization ? "大致" : "未授权")
        let accuracy = bestAccuracyDuringRestore.isFinite
            ? bestAccuracyDuringRestore.formatted(.number.precision(.fractionLength(0))) + " 米"
            : "无"
        return "定位权限=\(permission)，新回调=\(restoreFixes)，来源未标明=\(sourceUnknownFixes)，最佳读数精度=\(accuracy)"
    }
    private var unclassifiedFix: CLLocation?
    private var expectedCoordinate: SimulationCoordinate?
    private var latestCandidate: SimulationCoordinate?
    private var bestRealFix: CLLocation?
    private var authorizationWaiters: [CheckedContinuation<Bool, Never>] = []
    private var authorizationTimeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<SimulationCoordinate?, Never>?
    private var timeout: Task<Void, Never>?
    private var restoreQuietRetry: Task<Void, Never>?
    private var settleRealFix: Task<Void, Never>?
    private var requestID: UUID?
    private(set) var isMonitoringSimulationInBackground = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
    }

    func requestPreciseAuthorization() async -> Bool {
        guard manager.authorizationStatus == .notDetermined else { return hasPreciseAuthorization }
        return await withCheckedContinuation { continuation in
            authorizationWaiters.append(continuation)
            guard authorizationWaiters.count == 1 else { return }
            authorizationTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                if !Task.isCancelled { self?.finishAuthorization(granted: false) }
            }
            manager.requestWhenInUseAuthorization()
        }
    }

    var hasLocationAuthorization: Bool {
        manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
    }

    var hasPreciseAuthorization: Bool {
        hasLocationAuthorization && manager.accuracyAuthorization == .fullAccuracy
    }

    var needsPreciseLocationSettings: Bool {
        manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted
            || (hasLocationAuthorization && !hasPreciseAuthorization)
    }

    func setSimulationMonitoring(_ enabled: Bool) {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        let shouldMonitor = enabled && hasPreciseAuthorization && modes?.contains("location") == true
        guard shouldMonitor != isMonitoringSimulationInBackground else { return }
        isMonitoringSimulationInBackground = shouldMonitor
        manager.allowsBackgroundLocationUpdates = shouldMonitor
        manager.showsBackgroundLocationIndicator = shouldMonitor
        manager.pausesLocationUpdatesAutomatically = !shouldMonitor
        if shouldMonitor {
            manager.startUpdatingLocation()
        } else if continuation == nil {
            manager.stopUpdatingLocation()
        }
    }

    func cancelSimulationConfirmation() {
        if purpose == .confirmSimulation, continuation != nil { finish(nil) }
    }

    func freshPosition(
        after time: Date, purpose: Purpose, expected: SimulationCoordinate? = nil,
        excluding lastSimulated: SimulationCoordinate? = nil,
        completesOnRealSource: Bool = false
    ) async -> SimulationCoordinate? {
        if purpose != .realPosition, self.purpose == .realPosition, continuation != nil { finish(nil) }
        guard continuation == nil else { return nil }
        let hasPermission = if purpose == .confirmRestore {
            hasLocationAuthorization
        } else {
            await requestPreciseAuthorization()
        }
        guard continuation == nil else { return nil }
        if purpose == .confirmRestore {
            simulatedFixDuringRestore = nil
            verifiedRealSourceDuringRestore = false
            restoreFixes = 0
            sourceUnknownFixes = 0
            bestAccuracyDuringRestore = .infinity
        }
        guard hasPermission else { return nil }
        let identifier = UUID()
        if purpose != .confirmSimulation {
            return await withTaskCancellationHandler {
                guard !Task.isCancelled else { return nil }
                return await readPosition(
                    after: time, purpose: purpose, lastSimulated: lastSimulated,
                    completesOnRealSource: completesOnRealSource, id: identifier
                )
            } onCancel: {
                Task { @MainActor in
                    if self.requestID == identifier { self.finish(nil) }
                }
            }
        }
        // A route write that is already submitted still needs its device confirmation.
        return await readPosition(
            after: time, purpose: purpose, expected: expected,
            lastSimulated: lastSimulated, id: identifier
        )
    }

    private func readPosition(
        after time: Date, purpose: Purpose, expected: SimulationCoordinate? = nil,
        lastSimulated: SimulationCoordinate? = nil, completesOnRealSource: Bool = false, id: UUID
    ) async -> SimulationCoordinate? {
        guard continuation == nil else { return nil }
        requestID = id
        earliest = time
        newestRestoreSimulationAt = nil
        self.purpose = purpose
        self.lastSimulated = lastSimulated
        self.completesOnRealSource = completesOnRealSource
        unclassifiedFix = nil
        expectedCoordinate = expected
        latestCandidate = nil
        bestRealFix = nil
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(purpose.timeout))
                guard let self, !Task.isCancelled else { return }
                if purpose == .confirmSimulation {
                    finish(latestCandidate)
                } else {
                    finish(usableRealFix())
                }
            }
            if purpose == .confirmRestore {
                manager.pausesLocationUpdatesAutomatically = false
                manager.stopUpdatingLocation()
                restoreQuietRetry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(7)) } catch { return }
                    guard let self, self.requestID == id, self.restoreFixes == 0 else { return }
                    self.manager.stopUpdatingLocation()
                    self.manager.startUpdatingLocation()
                }
            }
            manager.startUpdatingLocation()
            if purpose == .confirmRestore, let recent = manager.location {
                locationManager(manager, didUpdateLocations: [recent])
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus != .notDetermined {
            finishAuthorization(granted: hasPreciseAuthorization)
        }
        if !hasPreciseAuthorization {
            setSimulationMonitoring(false)
            if continuation != nil, purpose != .confirmRestore || !hasLocationAuthorization { finish(nil) }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard continuation != nil else { return }
        if purpose == .confirmRestore,
           let latestSimulated = locations.lazy.filter({
               $0.timestamp >= self.earliest && $0.sourceInformation?.isSimulatedBySoftware == true
           }).map(\.timestamp).max() {
            newestRestoreSimulationAt = max(newestRestoreSimulationAt ?? .distantPast, latestSimulated)
        }
        for location in locations {
            guard location.timestamp >= earliest,
                  newestRestoreSimulationAt.map({ location.timestamp >= $0 }) ?? true, location.horizontalAccuracy.isFinite,
                  location.horizontalAccuracy >= 0,
                  let coordinate = SimulationCoordinate(latitude: location.coordinate.latitude,
                                                         longitude: location.coordinate.longitude) else { continue }
            let simulated = location.sourceInformation?.isSimulatedBySoftware
            switch purpose {
            case .confirmSimulation:
                guard simulated != false else { continue }
                if simulated == true { latestCandidate = coordinate }
                if expectedCoordinate?.matchesExactly(coordinate) == true {
                    finish(coordinate)
                    return
                }
            case .realPosition, .beforeSimulation:
                guard simulated != true else { continue }
                if recordRealFix(location, coordinate: coordinate) { return }
            case .confirmRestore:
                restoreFixes += 1
                if simulated == nil { sourceUnknownFixes += 1 }
                if simulated != true {
                    bestAccuracyDuringRestore = min(bestAccuracyDuringRestore, location.horizontalAccuracy)
                }
                if simulated == true {
                    simulatedFixDuringRestore = coordinate
                    verifiedRealSourceDuringRestore = false
                    lastSimulated = coordinate
                    unclassifiedFix = nil
                    bestRealFix = nil
                    settleRealFix?.cancel()
                    settleRealFix = nil
                    continue
                }
                guard newestRestoreSimulationAt.map({ location.timestamp > $0 }) ?? true else { continue }
                if simulated == false {
                    verifiedRealSourceDuringRestore = true
                    simulatedFixDuringRestore = nil
                    if !hasPreciseAuthorization || completesOnRealSource {
                        finish(hasPreciseAuthorization && location.horizontalAccuracy <= 35 ? coordinate : nil)
                        return
                    }
                }
                guard hasPreciseAuthorization,
                      acceptsRestoredFix(location, coordinate: coordinate, simulated: simulated) else { continue }
                if recordRealFix(location, coordinate: coordinate) { return }
            }
        }
    }

    private func recordRealFix(_ location: CLLocation, coordinate: SimulationCoordinate) -> Bool {
        if location.horizontalAccuracy <= 20 {
            finish(coordinate)
            return true
        }
        guard location.horizontalAccuracy <= 35 else { return false }
        if let bestRealFix, location.timestamp.timeIntervalSince(bestRealFix.timestamp) <= 3,
           location.horizontalAccuracy >= bestRealFix.horizontalAccuracy { return false }
        bestRealFix = location
        if purpose != .beforeSimulation, settleRealFix == nil, let id = requestID {
            // Return a usable fix before the longer verification timeout can age it out.
            settleRealFix = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.requestID == id else { return }
                self.settleRealFix = nil
                if let coordinate = self.usableRealFix() { self.finish(coordinate) }
            }
        }
        return false
    }

    private func usableRealFix() -> SimulationCoordinate? {
        guard hasPreciseAuthorization, let fix = bestRealFix,
              Date().timeIntervalSince(fix.timestamp) <= 8 else { return nil }
        return SimulationCoordinate(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
    }

    private func acceptsRestoredFix(
        _ location: CLLocation, coordinate: SimulationCoordinate, simulated: Bool?
    ) -> Bool {
        guard simulated != true, location.horizontalAccuracy <= 35 else { return false }
        // A fresh explicitly real fix can coincide with the simulated point.
        if simulated == false { return true }
        let radius = max(15, location.horizontalAccuracy * 2)
        if let lastSimulated, coordinate.distance(to: lastSimulated) <= radius { return false }
        guard lastSimulated != nil else { return false }

        // Unclassified fixes need two consistent readings with different timestamps.
        if let previous = unclassifiedFix, location.timestamp > previous.timestamp {
            let gap = location.timestamp.timeIntervalSince(previous.timestamp)
            if gap >= 0.5 && location.distance(from: previous) <= max(25, location.horizontalAccuracy + previous.horizontalAccuracy) {
                return true
            }
            if gap >= 0.5 { unclassifiedFix = location }
        } else if unclassifiedFix == nil {
            unclassifiedFix = location
        }
        return false
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        if (error as? CLError)?.code != .locationUnknown { finish(nil) }
    }

    private func finishAuthorization(granted: Bool) {
        authorizationTimeout?.cancel()
        authorizationTimeout = nil
        let pending = authorizationWaiters
        authorizationWaiters.removeAll()
        for waiter in pending { waiter.resume(returning: granted) }
    }

    private func finish(_ coordinate: SimulationCoordinate?) {
        if !isMonitoringSimulationInBackground {
            manager.stopUpdatingLocation()
            manager.pausesLocationUpdatesAutomatically = true
        }
        requestID = nil
        restoreQuietRetry?.cancel()
        restoreQuietRetry = nil
        settleRealFix?.cancel()
        settleRealFix = nil
        timeout?.cancel()
        timeout = nil
        let pending = continuation
        continuation = nil
        pending?.resume(returning: coordinate)
    }
}
