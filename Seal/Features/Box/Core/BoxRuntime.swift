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

    func launch(appID: UUID, library: BoxImportLibrary, hostBundle: URL, hostExecutable: URL) async throws {
        try await attempt(appID: appID) { report in
            try await self.bootstrap.prepare(
                appID: appID,
                guest: { try await library.preflightGuest($0) },
                host: { try await library.inspectHostSigning(bundleURL: hostBundle, executableURL: hostExecutable) },
                environment: { try await library.initializeLaunchEnvironment($0) },
                report: report
            )
        }
    }

    func attempt(appID: UUID, prepare: Preparation) async throws {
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
            // Build and validate the future process's versioned request now.
            // No installed BoxRuntime extension or Guest execution backend exists yet.
            let processRequest = BoxLiveProcessRequest(preparation: result, requestID: request)
            try BoxLiveProcess.validate(processRequest)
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
