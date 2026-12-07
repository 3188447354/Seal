import Darwin
import ExtensionFoundation
import Foundation

/// Non-UI extension: the system starts its XPC listener without creating an
/// ExtensionKit UI scene. The Guest owns its original UIApplicationMain.
@main
struct BoxLiveProcessExtension: AppExtension {
    @Bind var extensionPoint: AppExtensionPoint {
        Identifier(host: "com.mjorb.seal", name: "BoxLiveProcess")
    }

    var configuration: some AppExtensionConfiguration {
        ConnectionHandler(onConnection: { (connection: NSXPCConnection) in
            connection.exportedInterface = NSXPCInterface(with: BoxLiveProcessRPC.self)
            connection.exportedObject = BoxLiveProcessReceiver()
            connection.resume()
            return true
        })
    }
}

private final class BoxLiveProcessReceiver: NSObject, BoxLiveProcessRPC {
    @MainActor private static var started = false

    func launch(_ requestID: String, reply: @escaping @Sendable (Int32, String?) -> Void) {
        guard let id = UUID(uuidString: requestID) else {
            reply(0, "无效启动 UUID。")
            return
        }
        Task { @MainActor in
            guard !Self.started, let root = BoxSandbox.root else {
                reply(0, "Guest 进程已使用或缺少共享容器权限。")
                return
            }
            do {
                _ = try BoxLiveProcess.pendingRequest(root: root, preparedMain: true, expectedID: id)
                guard BoxCanStartGuestMain() != 0 else {
                    throw BoxSandbox.failure("UIKit 已初始化，无法进入 Guest 原始主入口。")
                }
                Self.started = true
                reply(getpid(), nil)
                // Consume under the existing runtime lease; the UUID is
                // checked again after acquiring it. Never accept a path from XPC.
                BoxEarlyRunner.start(requestID: id)
            } catch {
                reply(0, (error as? ImportFailure)?.reason ?? error.localizedDescription)
            }
        }
    }
}
