import Foundation

/// Versioned IPC payload; only identifiers and architecture names are sent.
/// No host paths, credentials, arbitrary commands or signing keys cross this interface.
struct BoxLiveProcessRequest: Codable, Equatable, Sendable {
    let version: Int
    let requestID: UUID
    let appID: UUID
    let containerID: UUID
    let architectures: [String]

    init(preparation: BoxBootstrapResult, requestID: UUID = UUID()) {
        version = 1
        self.requestID = requestID
        appID = preparation.environment.appID
        containerID = preparation.environment.containerID
        architectures = preparation.architectures
    }
}

struct BoxLiveProcessReply: Codable, Equatable, Sendable {
    let version: Int
    let requestID: UUID
    let appID: UUID
    let containerID: UUID
    let processID: Int32
    let accepted: Bool
    let guestStarted: Bool
}

enum BoxLiveProcessError: LocalizedError, Equatable {
    case invalidRequest, invalidReply, untrustedExtension, connectionLost, timeout

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "独立进程启动请求无效。"
        case .invalidReply: "独立进程返回了不匹配的会话。"
        case .untrustedExtension: "未找到受信任且已安装的 Box 运行扩展。"
        case .connectionLost: "独立进程连接已断开。"
        case .timeout: "独立进程响应超时。"
        }
    }
}

enum BoxLiveProcess {
    static func validate(_ request: BoxLiveProcessRequest) throws {
        guard request.version == 1, !request.architectures.isEmpty,
              request.architectures.count <= 64,
              request.architectures.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else {
            throw BoxLiveProcessError.invalidRequest
        }
    }

    static func validate(_ reply: BoxLiveProcessReply, for request: BoxLiveProcessRequest,
                         expectedPID: Int32, hostPID: Int32) throws {
        try validate(request)
        guard reply.version == request.version, reply.requestID == request.requestID,
              reply.appID == request.appID, reply.containerID == request.containerID,
              expectedPID > 0, reply.processID == expectedPID, expectedPID != hostPID,
              !reply.guestStarted || reply.accepted else {
            throw BoxLiveProcessError.invalidReply
        }
    }
}

#if canImport(ExtensionFoundation)
import ExtensionFoundation

/// The protocol is deliberately limited to a versioned request and response.
/// The future signed extension implements this interface in its own process.
@available(iOS 26.0, *)
@objc protocol BoxLiveProcessRemote {
    func prepareSession(_ request: Data, reply: @escaping (Data) -> Void)
}

/// Public iOS 26+ process connection. Only a system-resolved identity matching
/// the installed, dedicated embedded extension can be used.
/// This is a transport, not a loader for an imported IPA.
@available(iOS 26.0, *)
@MainActor
final class BoxLiveProcessConnection {
    private var process: AppExtensionProcess?
    private var connection: NSXPCConnection?
    private var generation: UUID?
    private var pending: CheckedContinuation<BoxLiveProcessReply, Error>?
    private var deadline: Task<Void, Never>?

    func connect(identity: AppExtensionIdentity, host: Bundle = .main) async throws {
        disconnect()
        guard let hostID = host.bundleIdentifier,
              let plugins = host.builtInPlugInsURL else { throw BoxLiveProcessError.untrustedExtension }
        let expectedID = hostID + ".box-runtime"
        let embeddedURL = plugins.appendingPathComponent("SealBoxRuntime.appex", isDirectory: true)
        guard identity.bundleIdentifier == expectedID,
              identity.extensionPointIdentifier == hostID + ".BoxRuntime",
              Bundle(url: embeddedURL)?.bundleIdentifier == expectedID else {
            throw BoxLiveProcessError.untrustedExtension
        }
        let token = UUID()
        generation = token
        do {
            let config = AppExtensionProcess.Configuration(appExtensionIdentity: identity) { [weak self] in
                Task { @MainActor in self?.interrupted(token) }
            }
            let launched = try Self.startProcess(configuration: config)
            guard generation == token, !Task.isCancelled else {
                launched.invalidate()
                throw CancellationError()
            }
            process = launched
            let channel = try launched.makeXPCConnection()
            channel.remoteObjectInterface = NSXPCInterface(with: BoxLiveProcessRemote.self)
            channel.invalidationHandler = { [weak self] in
                Task { @MainActor in self?.interrupted(token) }
            }
            channel.interruptionHandler = { [weak self] in
                Task { @MainActor in self?.interrupted(token) }
            }
            connection = channel
            channel.resume()
        } catch {
            if generation == token { disconnect() }
            throw error
        }
    }

    // The SDK configuration is not Sendable. Use its synchronous initializer
    // on the owning actor instead of crossing an actor boundary with config.
    private static func startProcess(configuration: AppExtensionProcess.Configuration) throws -> AppExtensionProcess {
        try AppExtensionProcess(configuration: configuration)
    }

    func prepare(_ request: BoxLiveProcessRequest) async throws -> BoxLiveProcessReply {
        try BoxLiveProcess.validate(request)
        try Task.checkCancellation()
        guard let channel = connection, let token = generation, pending == nil else {
            throw BoxLiveProcessError.connectionLost
        }
        let data = try JSONEncoder().encode(request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                deadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard let self, self.generation == token else { return }
                    self.close(with: BoxLiveProcessError.timeout)
                }
                guard let remote = channel.remoteObjectProxyWithErrorHandler({ [weak self] _ in
                    Task { @MainActor in self?.interrupted(token) }
                }) as? BoxLiveProcessRemote else {
                    close(with: BoxLiveProcessError.connectionLost)
                    return
                }
                remote.prepareSession(data) { [weak self] replyData in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.pending != nil else { return }
                        do {
                            guard replyData.count <= 65_536 else { throw BoxLiveProcessError.invalidReply }
                            let reply = try JSONDecoder().decode(BoxLiveProcessReply.self, from: replyData)
                            // PID must agree with the process authenticated by XPC.
                            try BoxLiveProcess.validate(reply, for: request,
                                expectedPID: channel.processIdentifier, hostPID: ProcessInfo.processInfo.processIdentifier)
                            self.finish(.success(reply))
                        } catch { self.close(with: error) }
                    }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.close(with: CancellationError())
            }
        }
    }

    func disconnect() { close(with: BoxLiveProcessError.connectionLost) }

    private func interrupted(_ token: UUID) {
        guard generation == token else { return }
        close(with: BoxLiveProcessError.connectionLost)
    }

    private func finish(_ result: Result<BoxLiveProcessReply, Error>) {
        deadline?.cancel()
        deadline = nil
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }

    private func close(with error: Error) {
        generation = nil
        finish(.failure(error))
        connection?.invalidationHandler = nil
        connection?.interruptionHandler = nil
        connection?.invalidate()
        connection = nil
        process?.invalidate()
        process = nil
    }
}
#endif
