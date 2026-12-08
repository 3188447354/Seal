#if BOX_RUNTIME_TEST
import ExtensionFoundation
import SwiftUI
import UIKit

/// Retains the system-managed process and authenticated XPC channel for the
/// entire lifetime of the remote native scene. A successful XPC reply is not
/// a claim that the Guest's application finished launching.
@MainActor
final class BoxNativeGuestSession: ObservableObject {
    @Published private(set) var controller: UIViewController?
    @Published private(set) var message = ""
    @Published private(set) var running = false
    private var process: AppExtensionProcess?
    private var connection: NSXPCConnection?
    private var scene: BoxGuestSceneHandle?
    private var generation: UUID?

    func start(identity: AppExtensionIdentity, requestID: UUID) async throws {
        guard !running else { throw BoxSandbox.failure("已有 Guest 启动会话。") }
        running = true
        generation = requestID
        message = "正在创建独立 Guest 进程。"
        do {
            let process = try await Self.makeProcess(identity: identity, onInterruption: { [weak self] in
                Task { @MainActor in self?.fail("Guest 进程连接中断。", id: requestID) }
            })
            guard generation == requestID else { process.invalidate(); return }
            self.process = process
            let connection = try process.makeXPCConnection()
            self.connection = connection
            connection.remoteObjectInterface = NSXPCInterface(with: BoxLiveProcessRPC.self)
            connection.interruptionHandler = { [weak self] in
                Task { @MainActor in self?.fail("Guest XPC 连接中断。", id: requestID) }
            }
            connection.invalidationHandler = { [weak self] in
                Task { @MainActor in self?.fail("Guest XPC 连接已失效。", id: requestID) }
            }
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in
                let message = error.localizedDescription
                Task { @MainActor in self?.fail(message, id: requestID) }
            }) as? BoxLiveProcessRPC else {
                throw BoxSandbox.failure("无法建立 Guest 启动接口。")
            }
            message = "已创建独立进程，正在交付启动请求。"
            proxy.launch(requestID.uuidString) { [weak self] pid, error in
                Task { @MainActor in
                    self?.attach(pid: pid, error: error, id: requestID)
                }
            }
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.generation == requestID, self.controller == nil else { return }
                self.fail("Guest 原生 Scene 激活超时。", id: requestID)
            }
        } catch {
            fail((error as? ImportFailure)?.reason ?? error.localizedDescription, id: requestID)
            throw error
        }
    }

    // Construct the SDK's non-Sendable configuration outside the main actor.
    // Only the interruption callback hops back to the session's actor.
    nonisolated private static func makeProcess(
        identity: AppExtensionIdentity,
        onInterruption: @escaping @Sendable () -> Void
    ) async throws -> AppExtensionProcess {
        try await AppExtensionProcess(configuration: .init(
            appExtensionIdentity: identity, onInterruption: onInterruption))
    }

    private func attach(pid: Int32, error: String?, id: UUID) {
        guard generation == id, let connection else { return }
        if pid > 0, connection.processIdentifier != pid {
            fail("Guest PID 与系统 XPC 连接身份不匹配。", id: id)
            return
        }
        guard error == nil, pid > 0 else {
            fail(error ?? "Guest PID 无效。", id: id)
            return
        }
        let scene = BoxOpenGuestScene(pid)
        guard let controller = scene.viewController else {
            scene.invalidate()
            fail(scene.errorMessage ?? "系统拒绝连接 Guest Scene。", id: id)
            return
        }
        self.scene = scene
        self.controller = controller
        message = "原生远程 Scene 控制器已连接，等待 Guest 应用启动状态。"
    }

    private func fail(_ reason: String, id: UUID) {
        guard generation == id else { return }
        stop()
        message = reason
    }

    func stop() {
        let stoppedID = generation
        generation = nil
        controller = nil
        scene?.invalidate()
        scene = nil
        connection?.invalidate()
        connection = nil
        process?.invalidate()
        process = nil
        running = false
        // A failed XPC connection can leave a signed request published but
        // never consumed. Revoke only this request if the runtime lease is free.
        if let id = stoppedID, let root = BoxSandbox.root {
            do {
                let lease = try BoxRuntimeLease(root: root)
                defer { withExtendedLifetime(lease) {} }
                _ = try BoxLiveProcess.abandonPendingMain(root: root, id: id)
            } catch {
                NSLog("[Box] Pending Guest cancellation unavailable; runtime may hold the lease.")
            }
        }
    }
}

/// The displayed controller is the system's actual native remote controller,
/// not a screenshot, mirror view or synthetic touch-forwarding layer.
struct BoxNativeGuestSceneView: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
#endif
