import Darwin
import ExtensionFoundation
import Foundation

/// Extension-safe independent process and request preflight. A non-UI
/// extension is not an authorized UIApplication host.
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
    func launch(_ requestID: String, reply: @escaping @Sendable (Int32, String?) -> Void) {
        guard let id = UUID(uuidString: requestID) else {
            reply(0, "无效启动 UUID。")
            return
        }
        Task { @MainActor in
            guard let root = BoxSandbox.root else {
                reply(0, "缺少共享容器权限。")
                return
            }
            do {
                let lease = try BoxRuntimeLease(root: root)
                defer { withExtendedLifetime(lease) {} }
                let request = try BoxLiveProcess.pendingRequest(root: root, preparedMain: true, expectedID: id)
                let paths = try BoxLiveProcess.paths(for: request, root: root)
                _ = try BoxLiveProcess.consume(root: root, preparedMain: true, expectedID: id)
                defer { BoxLiveProcess.report(root: root, id: id, stage: .failed) }
                // The request is a one-use signed copy, never the original IPA.
                guard paths.ipa == BoxLiveProcess.signedArtifact(id, root: root) else {
                    throw BoxSandbox.failure("普通 IPA 请求缺少专用重签产物。")
                }
                try FileManager.default.removeItem(at: paths.ipa)
                reply(getpid(), "独立扩展已响应并校验启动请求，但非 UI 扩展没有启动普通 UIApplication 的受支持路径。")
            } catch {
                reply(0, (error as? ImportFailure)?.reason ?? error.localizedDescription)
            }
        }
    }
}
