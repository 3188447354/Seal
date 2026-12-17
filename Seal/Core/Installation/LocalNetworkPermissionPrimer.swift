import Foundation
import Network

/// The probe only initiates the request. RootTabView waits for foreground activity
/// again before requesting another permission, regardless of the probe outcome.
enum LocalNetworkPermissionPrimer {
    private static let probeTimeout: TimeInterval = 2
    static var needsRequest: Bool { !UserDefaults.standard.bool(forKey: requestedKey) }
    private static let requestedKey = "SealLocalNetworkPermissionRequested"

    @MainActor static func requestIfNeeded() async {
        guard needsRequest else { return }
        UserDefaults.standard.set(true, forKey: requestedKey)

        await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(DeviceTunnelLink.deviceHostCandidates().first ?? "10.7.0.1"),
                port: NWEndpoint.Port(integerLiteral: 62078),
                using: .tcp
            )
            let queue = DispatchQueue(label: "com.mjorb.seal.local-network-permission")
            let probe = LocalNetworkPermissionProbe(
                connection: connection,
                continuation: continuation
            )
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed, .cancelled:
                    probe.finish()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + probeTimeout) {
                probe.finish()
            }
        }

    }
}

private final class LocalNetworkPermissionProbe: @unchecked Sendable {
    private let connection: NWConnection
    private let continuation: CheckedContinuation<Void, Never>
    private let lock = NSLock()
    private var isFinished = false

    init(connection: NWConnection, continuation: CheckedContinuation<Void, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish() {
        lock.lock()
        let shouldFinish = isFinished == false
        if shouldFinish { isFinished = true }
        lock.unlock()
        guard shouldFinish else { return }
        connection.cancel()
        continuation.resume()
    }
}
