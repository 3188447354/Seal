import Foundation

enum BoxScenePhase: Equatable, Sendable {
    case idle
    case connecting
    case active
    case disconnected
    case failed(String)
}

enum BoxSceneError: LocalizedError, Equatable {
    case guestNotStarted
    case invalidProcess
    case invalidScene

    var errorDescription: String? {
        switch self {
        case .guestNotStarted: "Guest 尚未实际启动，不能承载其界面。"
        case .invalidProcess: "界面连接与已验证的独立运行进程不一致。"
        case .invalidScene: "运行扩展界面身份不匹配。"
        }
    }
}

/// The scene may only attach to an independently authenticated running session.
struct BoxSceneSession: Equatable, Sendable {
    let requestID: UUID
    let appID: UUID
    let containerID: UUID
    let processID: Int32

    init(request: BoxLiveProcessRequest, reply: BoxLiveProcessReply,
         expectedPID: Int32, hostPID: Int32) throws {
        try BoxLiveProcess.validate(reply, for: request, expectedPID: expectedPID, hostPID: hostPID)
        guard reply.accepted, reply.guestStarted else { throw BoxSceneError.guestNotStarted }
        requestID = request.requestID
        appID = request.appID
        containerID = request.containerID
        processID = expectedPID
    }

    func validateSceneProcess(_ pid: Int32) throws {
        guard pid == processID, pid > 0 else { throw BoxSceneError.invalidProcess }
    }
}

#if canImport(ExtensionKit) && canImport(ExtensionFoundation)
import ExtensionKit
import ExtensionFoundation
import SwiftUI
import UIKit

/// NOT WIRED (see BoxLiveProcess.swift): production guest scenes are
/// hosted by BoxGuestSceneViewController. Retained as a protocol sketch.
///
/// Host a scene supplied by an authorized, dedicated embedded app extension.
/// The system owns its remote view and input routing. Never loads Guest code
/// into Seal itself, and never substitutes a local mock for a remote scene.
@available(iOS 26.0, *)
@MainActor
struct BoxSceneHost: UIViewControllerRepresentable {
    static let sceneIdentifier = "BoxGuestScene"

    let identity: AppExtensionIdentity
    let session: BoxSceneSession
    let onPhase: @MainActor (BoxScenePhase) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, onPhase: onPhase)
    }

    func makeUIViewController(context: Context) -> EXHostViewController {
        let controller = EXHostViewController()
        let coordinator = context.coordinator
        controller.delegate = coordinator
        guard Self.isTrusted(identity) else {
            coordinator.terminate(.failed(BoxSceneError.invalidScene.localizedDescription), controller: controller)
            return controller
        }
        coordinator.report(.connecting)
        controller.configuration = .init(appExtension: identity, sceneID: Self.sceneIdentifier)
        return controller
    }

    func updateUIViewController(_ controller: EXHostViewController, context: Context) {
        // Each mount belongs to one request. Never silently retarget a live scene.
        guard context.coordinator.session == session, Self.isTrusted(identity) else {
            context.coordinator.terminate(.failed(BoxSceneError.invalidScene.localizedDescription), controller: controller)
            return
        }
    }

    static func dismantleUIViewController(_ controller: EXHostViewController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.terminate(.disconnected, controller: controller)
    }

    private static func isTrusted(_ identity: AppExtensionIdentity) -> Bool {
        BoxEmbeddedRuntime.matches(identity)
    }

    @MainActor
    final class Coordinator: NSObject, EXHostViewControllerDelegate {
        let session: BoxSceneSession
        private let onPhase: @MainActor (BoxScenePhase) -> Void
        private var channel: NSXPCConnection?
        private var generation: UUID?
        private var terminated = false

        init(session: BoxSceneSession, onPhase: @escaping @MainActor (BoxScenePhase) -> Void) {
            self.session = session
            self.onPhase = onPhase
        }

        func report(_ phase: BoxScenePhase) {
            onPhase(phase)
        }

        func hostViewControllerDidActivate(_ viewController: EXHostViewController) {
            guard !terminated else { return }
            stopChannel()
            do {
                let connection = try viewController.makeXPCConnection()
                do {
                    try session.validateSceneProcess(connection.processIdentifier)
                } catch {
                    connection.invalidate()
                    throw error
                }
                let token = UUID()
                generation = token
                connection.invalidationHandler = { [weak self, weak viewController] in
                    Task { @MainActor in
                        guard let viewController else { return }
                        self?.disconnected(token, controller: viewController)
                    }
                }
                connection.interruptionHandler = { [weak self, weak viewController] in
                    Task { @MainActor in
                        guard let viewController else { return }
                        self?.disconnected(token, controller: viewController)
                    }
                }
                channel = connection
                connection.resume()
                report(.active)
            } catch {
                terminate(.failed(error.localizedDescription), controller: viewController)
            }
        }

        func hostViewControllerWillDeactivate(_ viewController: EXHostViewController, error: (any Error)?) {
            terminate(error.map { .failed($0.localizedDescription) } ?? .disconnected, controller: viewController)
        }

        private func disconnected(_ token: UUID, controller: EXHostViewController) {
            guard generation == token else { return }
            terminate(.disconnected, controller: controller)
        }

        /// A lost authenticated process ends this mount permanently. Clear the
        /// remote scene as well as its channel, before accepting any new mount.
        func terminate(_ phase: BoxScenePhase, controller: EXHostViewController) {
            guard !terminated else { return }
            terminated = true
            stopChannel()
            controller.configuration = nil
            report(phase)
        }

        private func stopChannel() {
            generation = nil
            channel?.invalidationHandler = nil
            channel?.interruptionHandler = nil
            channel?.invalidate()
            channel = nil
        }
    }
}
#endif
