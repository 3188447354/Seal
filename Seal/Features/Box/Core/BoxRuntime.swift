import Foundation
import Combine

/// Actual outcomes of the current runtime attempt, not synthetic guest activity.
/// A running state must be introduced only with a verified execution backend.
enum BoxRuntimePhase: Equatable, Sendable {
    case idle
    case preparing(UUID, BoxBootstrapStage)
    case blocked(UUID, String)
    case cancelled(UUID)
    case failed(UUID, String)

    var progressTitle: String? {
        if case let .preparing(_, stage) = self { return stage.rawValue }
        return nil
    }

    var isPreparing: Bool { progressTitle != nil }
}

enum BoxRuntimeError: LocalizedError, Equatable {
    case busy
    case engineUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .busy: "已有应用正在准备启动。"
        case .engineUnavailable(let reason): reason
        }
    }
}

/// Main-actor session owner. Never runs foreign executable code in Seal's
/// credential-bearing process. Preparation is delegated to the library actor.
@MainActor
final class BoxRuntime: ObservableObject {
    @Published private(set) var phase: BoxRuntimePhase = .idle
    private let bootstrap = BoxBootstrap()
    private var activeRequest: UUID?

    typealias Preparation = @MainActor (BoxBootstrap.Report) async throws -> BoxBootstrapResult
    typealias ProcessCheck = @MainActor (BoxLiveProcessRequest) async throws -> BoxLiveProcessReply

    func launch(appID: UUID, library: BoxImportLibrary, hostBundle: URL, hostExecutable: URL) async throws {
        let check: ProcessCheck?
        #if BOX_RUNTIME_EXTENSION && canImport(ExtensionFoundation)
        if #available(iOS 26.0, *) {
            check = { request in
                let connection = BoxLiveProcessConnection()
                let signed = try await library.prepareAuthorizedGuestArchive(request,
                    hostBundle: hostBundle, hostExecutable: hostExecutable)
                do {
                    let reply = try await connection.checkEmbeddedProcess(request, source: signed.source)
                    await library.discardAuthorizedGuestArchive(signed)
                    return reply
                } catch {
                    await library.discardAuthorizedGuestArchive(signed)
                    throw error
                }
            }
        } else {
            check = nil
        }
        #else
        check = nil
        #endif
        try await attempt(appID: appID, processCheck: check) { report in
            try await self.bootstrap.prepare(
                appID: appID,
                guest: { try await library.preflightGuest($0) },
                host: { try await library.inspectHostSigning(bundleURL: hostBundle, executableURL: hostExecutable) },
                environment: { try await library.initializeLaunchEnvironment($0) },
                report: report
            )
        }
    }

    func attempt(appID: UUID, processCheck: ProcessCheck? = nil, prepare: Preparation) async throws {
        guard activeRequest == nil else { throw BoxRuntimeError.busy }
        let request = UUID()
        activeRequest = request
        defer { activeRequest = nil }
        phase = .preparing(appID, .preparingGuest)

        do {
            try Task.checkCancellation()
            let result = try await prepare { [weak self] stage in
                guard let self, self.activeRequest == request else { return }
                self.phase = .preparing(appID, stage)
            }
            try Task.checkCancellation()
            guard result.environment.appID == appID else { throw BoxBootstrapError.unsafeContainer }
            let processRequest = BoxLiveProcessRequest(preparation: result, requestID: request)
            try BoxLiveProcess.validate(processRequest)
            if let processCheck {
                phase = .preparing(appID, .signingGuest)
                let reply = try await processCheck(processRequest)
                try Task.checkCancellation()
                // The connection has already validated the system-reported PID.
                // Acknowledged IPC is not a Guest execution acknowledgement.
                guard reply.accepted, !reply.guestStarted,
                      reply.requestID == processRequest.requestID,
                      reply.appID == processRequest.appID,
                      reply.containerID == processRequest.containerID else {
                    throw BoxLiveProcessError.invalidReply
                }
                guard reply.archivePrepared == true,
                      let architectures = reply.inspectedArchitectures,
                      Set(architectures) == Set(processRequest.architectures) else { throw BoxLiveProcessError.archiveRejected }
                guard let graph = reply.dependencySummary, !graph.isEmpty, graph.count <= 64,
                      Set(graph.map(\.architecture)) == Set(architectures),
                      graph.allSatisfy({ [ $0.bundledImages, $0.systemReferences, $0.missingRequired, $0.missingWeak ].allSatisfy { (0...8192).contains($0) } }) else {
                    throw BoxLiveProcessError.invalidReply
                }
                let missing = graph.reduce(0) { $0 + $1.missingRequired }
                let detail = missing > 0 ? "发现 \(missing) 项未解析的强依赖（按架构统计）。" : "包内依赖检查完成，系统库尚未验证。"
                throw BoxRuntimeError.engineUnavailable("独立运行扩展已检查 IPA、主程序及依赖（PID \(reply.processID)）。" + detail + "Guest 执行引擎尚未接入，应用没有启动。")
            }
            throw BoxRuntimeError.engineUnavailable(result.statusMessage)
        } catch is CancellationError {
            phase = .cancelled(appID)
            throw CancellationError()
        } catch let error as BoxRuntimeError {
            if case .engineUnavailable(let reason) = error {
                phase = .blocked(appID, reason)
            } else {
                phase = .failed(appID, error.localizedDescription)
            }
            throw error
        } catch {
            phase = .failed(appID, error.localizedDescription)
            throw error
        }
    }
}
