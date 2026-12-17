import CryptoKit
import Darwin
import Foundation

/// The exported client configuration and the local peer are created together.
/// Only the caller exporting the profile receives the client private key.
struct EMProxyPeer: Sendable {
    static let device = "10.7.0.1"
    static let client = "10.7.0.10"
    let port: UInt16
    let serverKey: Curve25519.KeyAgreement.PrivateKey
    let clientKey: Curve25519.KeyAgreement.PublicKey

    static func provision(port: UInt16 = 51820) throws -> (peer: Self, configuration: Data) {
        guard port >= 1024 else { throw EMProxyFailure.invalidPort }
        let server = Curve25519.KeyAgreement.PrivateKey()
        let clientKey = Curve25519.KeyAgreement.PrivateKey()
        let text = """
        [Interface]
        PrivateKey = \(clientKey.rawRepresentation.base64EncodedString())
        Address = \(client)/32

        [Peer]
        PublicKey = \(server.publicKey.rawRepresentation.base64EncodedString())
        Endpoint = 127.0.0.1:\(port)
        AllowedIPs = \(device)/32

        """
        return (Self(port: port, serverKey: server, clientKey: clientKey.publicKey), Data(text.utf8))
    }
}

enum EMProxyFailure: Error, Equatable {
    case invalidPort, portOccupied, socketError(Int32), engineStopped
}

/// A native engine must authenticate the peer before processing packets.
/// It borrows the exclusive UDP socket. stop() must finish all IO before returning.
protocol EMProxyWorker: AnyObject, Sendable {
    var isRunning: Bool { get }
    func stop()
}

private final class EMProxySession {
    let descriptor: Int32
    let worker: any EMProxyWorker

    init(peer: EMProxyPeer, launch: EMProxyService.Launch) throws {
        guard peer.port >= 1024 else { throw EMProxyFailure.invalidPort }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw EMProxyFailure.socketError(errno) }
        do {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = peer.port.bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else {
                let code = errno
                throw code == EADDRINUSE ? EMProxyFailure.portOccupied : EMProxyFailure.socketError(code)
            }
            let worker = try launch(fd, peer)
            guard worker.isRunning else {
                worker.stop()
                throw EMProxyFailure.engineStopped
            }
            self.worker = worker
            descriptor = fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    deinit {
        worker.stop()
        Darwin.close(descriptor)
    }
}

/// One owner per configured tunnel. Running means only that the local worker
/// started. The device channel still verifies identity and installation services.
actor EMProxyService {
    typealias Launch = @Sendable (Int32, EMProxyPeer) throws -> any EMProxyWorker
    private let peer: EMProxyPeer
    private let launch: Launch
    private var session: EMProxySession?

    init(peer: EMProxyPeer, launch: @escaping Launch) {
        self.peer = peer
        self.launch = launch
    }

    func prepare(clientPresent: Bool) throws {
        try Task.checkCancellation()
        guard clientPresent else { stop(); return }
        if session?.worker.isRunning == true { return }
        stop()
        let newSession = try EMProxySession(peer: peer, launch: launch)
        try Task.checkCancellation()
        session = newSession
    }

    func stop() { session = nil }
}
