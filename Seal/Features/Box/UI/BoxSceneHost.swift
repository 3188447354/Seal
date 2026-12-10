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
            coordinator.report(.failed(BoxSceneError.invalidScene.localizedDescription))
            return controller
        }
        coordinator.report(.connecting)
        controller.configuration = .init(appExtension: identity, sceneID: Self.sceneIdentifier)
        return controller
    }

    func updateUIViewController(_ controller: EXHostViewController, context: Context) {
        // Each mount belongs to one request. Never silently retarget a live scene.
        guard context.coordinator.session == session, Self.isTrusted(identity) else {
            context.coordinator.stop()
            controller.configuration = nil
            context.coordinator.report(.failed(BoxSceneError.invalidScene.localizedDescription))
            return
        }
    }

    static func dismantleUIViewController(_ controller: EXHostViewController, coordinator: Coordinator) {
        controller.delegate = nil
        coordinator.stop()
        controller.configuration = nil
        coordinator.report(.disconnected)
    }

    private static func isTrusted(_ identity: AppExtensionIdentity) -> Bool {
        guard let hostID = Bundle.main.bundleIdentifier,
              let plugins = Bundle.main.builtInPlugInsURL else { return false }
        let extensionID = hostID + ".box-runtime"
        let embedded = plugins.appendingPathComponent("SealBoxRuntime.appex", isDirectory: true)
        return identity.bundleIdentifier == extensionID
            && identity.extensionPointIdentifier == hostID + ".BoxRuntime"
            && Bundle(url: embedded)?.bundleIdentifier == extensionID
    }

    @MainActor
    final class Coordinator: NSObject, EXHostViewControllerDelegate {
        let session: BoxSceneSession
        private let onPhase: @MainActor (BoxScenePhase) -> Void
        private var channel: NSXPCConnection?
        private var generation: UUID?

        init(session: BoxSceneSession, onPhase: @escaping @MainActor (BoxScenePhase) -> Void) {
            self.session = session
            self.onPhase = onPhase
        }

        func report(_ phase: BoxScenePhase) {
            onPhase(phase)
        }

        func hostViewControllerDidActivate(_ viewController: EXHostViewController) {
            stop()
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
                connection.invalidationHandler = { [weak self] in
                    Task { @MainActor in self?.disconnected(token) }
                }
                connection.interruptionHandler = { [weak self] in
                    Task { @MainActor in self?.disconnected(token) }
                }
                channel = connection
                connection.resume()
                report(.active)
            } catch {
                stop()
                viewController.configuration = nil
                report(.failed(error.localizedDescription))
            }
        }

        func hostViewControllerWillDeactivate(_ viewController: EXHostViewController, error: (any Error)?) {
            stop()
            report(error.map { .failed($0.localizedDescription) } ?? .disconnected)
        }

        private func disconnected(_ token: UUID) {
            guard generation == token else { return }
            stop()
            report(.disconnected)
        }

        func stop() {
            generation = nil
            channel?.invalidationHandler = nil
            channel?.interruptionHandler = nil
            channel?.invalidate()
            channel = nil
        }
    }
}
#endif
