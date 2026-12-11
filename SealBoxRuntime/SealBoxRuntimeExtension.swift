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
        let endpoint = BoxRuntimeEndpoint()
        connection.exportedObject = endpoint
        connection.invalidationHandler = { [weak endpoint] in endpoint?.close() }
        connection.interruptionHandler = { [weak endpoint] in endpoint?.close() }
        connection.resume()
        return true
    }
}

final class BoxRuntimeEndpoint: NSObject, BoxLiveProcessRemote {
    private let lock = NSLock()
    private var request: BoxLiveProcessRequest?
    private var staged: BoxStagedArchive?
    private var staging = false
    private var closed = false

    func prepareSession(_ request: Data, reply: @escaping (Data) -> Void) {
        guard request.count <= 65_536,
              let decoded = try? JSONDecoder().decode(BoxLiveProcessRequest.self, from: request),
              (try? BoxLiveProcess.validate(decoded)) != nil else {
            reply(Data())
            return
        }
        let first = lock.withLock {
            guard self.request == nil, !closed else { return false }
            self.request = decoded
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

    func prepareArchive(_ manifest: Data, archive: FileHandle, reply: @escaping (Data) -> Void) {
        defer { try? archive.close() }
        guard manifest.count <= 65_536,
              let decoded = try? JSONDecoder().decode(BoxGuestArchiveManifest.self, from: manifest),
              lock.withLock({
                  guard request == decoded.request, !closed, !staging, staged == nil else { return false }
                  staging = true
                  return true
              }) else { reply(Data()); return }

        let prepared = try? BoxStagedArchive.receive(archive, manifest: decoded, cancelled: { [self] in
            lock.withLock { closed }
        })
        let inspected = prepared.flatMap { try? BoxGuestImageInspector.inspect($0.executableURL, verifySystemSignature: true, convertedExecutable: true) }
        let names = inspected.map { Array(Set($0.map(\.architecture))).sorted() }
        let graph: [BoxGuestDependencySummary]? = prepared.flatMap { archive in
            inspected.flatMap { images in
                try? BoxGuestDependencyGraph.inspect(bundle: archive.bundleURL, executable: archive.executableURL,
                    images: images, cancelled: { [self] in lock.withLock { closed } })
            }
        }
        let accepted = lock.withLock {
            staging = false
            guard !closed, let prepared, let names, !names.isEmpty, let graph, !graph.isEmpty,
                  Set(names) == Set(decoded.request.architectures) else { return false }
            staged = prepared
            return true
        }
        let request = decoded.request
        let response = BoxLiveProcessReply(version: request.version, requestID: request.requestID,
            appID: request.appID, containerID: request.containerID,
            processID: ProcessInfo.processInfo.processIdentifier,
            accepted: accepted, guestStarted: false, archivePrepared: accepted,
            inspectedArchitectures: accepted ? names : nil, dependencySummary: accepted ? graph : nil)
        reply((try? JSONEncoder().encode(response)) ?? Data())
    }

    func close() {
        lock.withLock {
            closed = true
            staged = nil
        }
    }
}
