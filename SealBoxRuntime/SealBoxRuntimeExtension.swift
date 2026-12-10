import Foundation
import ExtensionFoundation

/// Separately installed and system-launched code. No Seal account/keychain
/// services, shared App Groups, file paths or imported code are linked here.
@main
struct SealBoxRuntimeExtension: AppExtension {
    @AppExtensionPoint.Bind
    var extensionPoint: AppExtensionPoint {
        AppExtensionPoint.Identifier(host: "com.mjorb.seal", name: "BoxRuntime")
    }

    var configuration: some AppExtensionConfiguration {
        BoxRuntimeExtensionConfiguration()
    }
}

struct BoxRuntimeExtensionConfiguration: AppExtensionConfiguration {
    func accept(connection: NSXPCConnection) -> Bool {
        // The host defines an embedded-only extension point. The endpoint
        // accepts only a bounded, versioned metadata message.
        connection.exportedInterface = NSXPCInterface(with: BoxLiveProcessRemote.self)
        connection.exportedObject = BoxRuntimeEndpoint()
        connection.resume()
        return true
    }
}

final class BoxRuntimeEndpoint: NSObject, BoxLiveProcessRemote {
    private let lock = NSLock()
    private var received = false

    func prepareSession(_ request: Data, reply: @escaping (Data) -> Void) {
        guard request.count <= 65_536,
              let decoded = try? JSONDecoder().decode(BoxLiveProcessRequest.self, from: request),
              (try? BoxLiveProcess.validate(decoded)) != nil else {
            reply(Data())
            return
        }
        let first = lock.withLock {
            guard !received else { return false }
            received = true
            return true
        }
        // A successful reply proves that this separately running extension
        // received the request. It must not claim a third-party app was launched.
        let response = BoxLiveProcessReply(version: decoded.version, requestID: decoded.requestID,
            appID: decoded.appID, containerID: decoded.containerID,
            processID: ProcessInfo.processInfo.processIdentifier,
            accepted: first, guestStarted: false)
        reply((try? JSONEncoder().encode(response)) ?? Data())
    }
}
