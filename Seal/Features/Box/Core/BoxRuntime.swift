import Foundation
import Combine

/// Actual outcomes of a classic-mode launch attempt. `.running` means the
/// relaunch request was accepted; this process is then replaced by a new
/// Seal process that enters the Guest before UIKit setup.
enum BoxRuntimePhase: Equatable, Sendable {
    case idle
    case preparing(UUID, BoxBootstrapStage)
    case running(UUID)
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
    case launchRequestFailed
    case liveProcessFailed

    var code: String {
        switch self {
        case .busy: "SEAL-BOX-510"
        case .launchRequestFailed: "SEAL-BOX-503"
        case .liveProcessFailed: "SEAL-BOX-512"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .busy: message = "已有应用正在准备启动，请等它完成后再试。"
        case .launchRequestFailed: message = "启动请求未被系统接受，应用没有启动。请重试；仍失败时重启 Seal 后再试。"
        case .liveProcessFailed: message = "多任务客进程启动失败，已回退经典模式。"
        }
        return message + "（" + code + "）"
    }
}

/// Main-actor session owner for classic-mode launches: prepare the resident
/// Guest through the library actor, then ask the runtime bootstrap to
/// relaunch Seal into the Guest.
@MainActor
final class BoxRuntime: ObservableObject {
    @Published private(set) var phase: BoxRuntimePhase = .idle
    private var activeRequest: UUID?

    typealias Prepare = @MainActor () async throws -> BoxLaunchTicket
    typealias Launch = @MainActor (BoxLaunchTicket) -> Bool

    func launch(appID: UUID, library: BoxImportLibrary, hostBundle: URL, hostExecutable: URL) async throws {
        try await attempt(appID: appID, prepare: { [weak self] in
            try await library.prepareGuestForLaunch(
                appID: appID, hostBundle: hostBundle, hostExecutable: hostExecutable
            ) { stage in
                self?.phase = .preparing(appID, stage)
            }
        }, launch: { ticket in
            // Phase 2 multitask first: guest runs in the LiveProcess
            // extension, Seal stays alive. Classic mode is the fallback
            // when the extension cannot start.
            Task { @MainActor in
                BoxLog.write("launch app=\(ticket.appID) container=\(ticket.containerID), trying multitask")
                let started = await BoxMultitaskManager.shared.launch(
                    appID: ticket.appID, containerID: ticket.containerID)
                if !started {
                    BoxLog.write("multitask unavailable, classic launch")
                    let ok = BoxLaunchGuestApp(ticket.appID.uuidString,
                                               ticket.containerID.uuidString, nil)
                    BoxLog.write("classic launch requested ok=\(ok)")
                }
            }
            return true
        })
    }

    func attempt(appID: UUID, prepare: Prepare, launch: Launch) async throws {
        guard activeRequest == nil else { throw BoxRuntimeError.busy }
        let request = UUID()
        activeRequest = request
        defer { activeRequest = nil }
        phase = .preparing(appID, .preparingGuest)

        do {
            try Task.checkCancellation()
            let ticket = try await prepare()
            try Task.checkCancellation()
            guard ticket.appID == appID else { throw BoxBootstrapError.unsafeContainer }
            phase = .preparing(appID, .launchingGuest)
            guard launch(ticket) else { throw BoxRuntimeError.launchRequestFailed }
            phase = .running(appID)
        } catch is CancellationError {
            phase = .cancelled(appID)
            throw CancellationError()
        } catch {
            BoxLog.write("launch preparation failed app=\(appID): \(error.localizedDescription)")
            phase = .failed(appID, error.localizedDescription)
            throw error
        }
    }
}

// Box 1.1.4 test package.
