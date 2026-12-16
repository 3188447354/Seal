import Foundation

extension BoxLiveProcessRequest {
    init(preparation: BoxBootstrapResult, requestID: UUID = UUID()) {
        self.init(version: 1, requestID: requestID,
                  appID: preparation.environment.appID,
                  containerID: preparation.environment.containerID,
                  architectures: preparation.architectures)
    }
}

#if canImport(ExtensionFoundation)
import ExtensionFoundation

/// NOT WIRED: the production multitask guest runs in the BoxLiveProcess
/// NSExtension (BoxMultitaskManager/BoxGuestSceneViewController), not in
/// an ExtensionFoundation process. This connection type and BoxSceneHost
/// are retained only as a validated protocol sketch; nothing in the
/// production launch path constructs them. Identity checks below are
/// aligned with the real embedded extension so a future wiring attempt
/// fails loudly instead of trusting a nonexistent bundle.
///
/// ExtensionKit embeds generic extensions under Extensions rather than the
/// traditional PlugIns directory. Require the actual embedded bundle and
/// the system-discovered identifier; never accept an external extension.
@available(iOS 26.0, *)
enum BoxEmbeddedRuntime {
    static func matches(_ identity: AppExtensionIdentity, host: Bundle = .main) -> Bool {
        guard let hostID = host.bundleIdentifier,
              identity.bundleIdentifier == hostID + ".BoxLiveProcess",
              (identity.extensionPointIdentifier == hostID + ".BoxRuntime"
                  || identity.extensionPointIdentifier == "BoxRuntime") else { return false }
        let locations = [
            host.bundleURL.appendingPathComponent("Extensions", isDirectory: true),
            host.builtInPlugInsURL
        ].compactMap { $0 }
        return locations.contains { location in
            let embedded = location.appendingPathComponent("BoxLiveProcess.appex", isDirectory: true)
            return Bundle(url: embedded)?.bundleIdentifier == identity.bundleIdentifier
        }
    }
}
#if BOX_RUNTIME_EXTENSION
@available(iOS 26.0, *)
extension AppExtensionPoint {
    @Definition
    static var sealBoxRuntime: AppExtensionPoint {
        Name("BoxRuntime")
        UserInterface(false)
        // Default scope permits only extensions embedded in the host.
    }
}
#endif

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
    private var pendingToken: UUID?
    private var deadline: Task<Void, Never>?

    func connect(identity: AppExtensionIdentity, host: Bundle = .main) async throws {
        disconnect()
        guard BoxEmbeddedRuntime.matches(identity, host: host) else {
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

    #if BOX_RUNTIME_EXTENSION
    /// The system monitor supplies only installed and enabled identities.
    func checkEmbeddedProcess(_ request: BoxLiveProcessRequest, source: BoxGuestArchiveSource, host: Bundle = .main) async throws -> BoxLiveProcessReply {
        try Task.checkCancellation()
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .sealBoxRuntime)
        let candidates = monitor.identities.filter { BoxEmbeddedRuntime.matches($0, host: host) }
        guard candidates.count == 1, let identity = candidates.first else {
            throw BoxLiveProcessError.untrustedExtension
        }
        defer { disconnect() }
        try await connect(identity: identity, host: host)
        let reply = try await prepare(request)
        guard reply.accepted, !reply.guestStarted, reply.archivePrepared != true else {
            throw BoxLiveProcessError.invalidReply
        }
        return try await stageArchive(source, request: request)
    }
    #endif

    func prepare(_ request: BoxLiveProcessRequest) async throws -> BoxLiveProcessReply {
        let data = try JSONEncoder().encode(request)
        return try await exchange(request, seconds: 10) { remote, reply in
            remote.prepareSession(data, reply: reply)
        }
    }

    private func stageArchive(_ source: BoxGuestArchiveSource, request: BoxLiveProcessRequest) async throws -> BoxLiveProcessReply {
        let manifest = BoxGuestArchiveManifest(request: request, bundleIdentifier: source.bundleIdentifier,
                                               byteCount: source.byteCount, sha256: source.sha256)
        try manifest.validate()
        let file = try FileHandle(forReadingFrom: source.url)
        defer { try? file.close() }
        let data = try JSONEncoder().encode(manifest)
        return try await exchange(request, seconds: 180) { remote, reply in
            remote.prepareArchive(data, archive: file, reply: reply)
        }
    }

    private func exchange(_ request: BoxLiveProcessRequest, seconds: Int,
                          send: (BoxLiveProcessRemote, @escaping (Data) -> Void) -> Void) async throws -> BoxLiveProcessReply {
        try BoxLiveProcess.validate(request)
        try Task.checkCancellation()
        guard let channel = connection, let token = generation, pending == nil else {
            throw BoxLiveProcessError.connectionLost
        }
        let operation = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                pendingToken = operation
                deadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    guard let self, self.generation == token, self.pendingToken == operation else { return }
                    self.close(with: BoxLiveProcessError.timeout)
                }
                guard let remote = channel.remoteObjectProxyWithErrorHandler({ [weak self] _ in
                    Task { @MainActor in self?.interrupted(token) }
                }) as? BoxLiveProcessRemote else {
                    close(with: BoxLiveProcessError.connectionLost)
                    return
                }
                send(remote) { [weak self] replyData in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.pendingToken == operation else { return }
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
                guard let self, self.generation == token, self.pendingToken == operation else { return }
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
        pendingToken = nil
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
