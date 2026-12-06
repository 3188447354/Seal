import Foundation
import Network
import UIKit

/// Opens LiveContainer's documented install URL with a short-lived, on-device copy
/// of the selected file served over loopback. The original download stays in Seal.
@MainActor
enum LiveContainerIPAExport {
    enum Failure: LocalizedError {
        case unavailable, transferInProgress, noBackgroundTime, fileMissing, listenerUnavailable, receiverDidNotStart, deliveryIncomplete

        var errorDescription: String? {
            switch self {
            case .unavailable: "无法打开 LiveContainer，请确认已安装支持链接导入的版本。"
            case .transferInProgress: "正在交付另一份 IPA，请等当前导出完成。"
            case .noBackgroundTime: "系统暂时不能在后台交付文件，请保持 Seal 在前台并重试。"
            case .fileMissing: "下载文件已不可用，请重新下载。"
            case .listenerUnavailable: "无法建立本机文件交付，请稍后重试。"
            case .receiverDidNotStart: "LiveContainer 尚未开始接收这份 IPA。等上一项导入完成后，返回 Seal 点「继续导出」。"
            case .deliveryIncomplete: "LiveContainer 未完整接收这份 IPA，返回后可继续重试本项。"
            }
        }
    }

    private static var active: Session?
    private struct Session {
        let id: UUID
        let host: LiveContainerLoopbackFile
        let backgroundTask: UIBackgroundTaskIdentifier
    }

    static func open(_ file: URL) async throws {
        guard active == nil else { throw Failure.transferInProgress }
        let id = UUID()
        let host = LiveContainerLoopbackFile()
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Seal LiveContainer export") {
            Task { @MainActor in await stop(id) }
        }
        guard backgroundTask != .invalid else { throw Failure.noBackgroundTime }
        active = Session(id: id, host: host, backgroundTask: backgroundTask)
        do {
            let source = try await host.publish(file)
            guard active?.id == id else { throw Failure.listenerUnavailable }
            try await openInstallURL(source)
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                await stop(id)
            }
            let startTimeout = Task {
                do { try await Task.sleep(for: .seconds(12)) }
                catch { return }
                if await host.hasStartedDownload == false { await stop(id) }
            }
            defer {
                timeout.cancel()
                startTimeout.cancel()
            }
            let delivered = await host.waitUntilDelivered()
            let started = await host.hasStartedDownload
            await stop(id)
            guard delivered else {
                throw started ? Failure.deliveryIncomplete : Failure.receiverDidNotStart
            }
        } catch {
            await stop(id)
            throw error
        }
    }

    static func openInstallURL(_ source: URL) async throws {
        var request = URLComponents()
        request.scheme = "livecontainer"
        request.host = "install"
        request.queryItems = [URLQueryItem(name: "url", value: source.absoluteString)]
        guard let url = request.url, await UIApplication.shared.open(url) else {
            throw Failure.unavailable
        }
    }

    private static func stop(_ id: UUID) async {
        guard let session = active, session.id == id else { return }
        active = nil
        await session.host.stop()
        UIApplication.shared.endBackgroundTask(session.backgroundTask)
    }
}

/// Serves one allowlisted file and token. Actor isolation protects the listener
/// and owns all file reads; no directory listing or arbitrary path resolution.
actor LiveContainerLoopbackFile {
    private let token = UUID().uuidString
    private var requestPath: String { "/\(token)/Seal-\(token).ipa" }
    private(set) var hasStartedDownload = false
    private let queue = DispatchQueue(label: "seal.livecontainer-export")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var file: URL?
    private var size = 0
    private var delivered = false
    private var sent: [ClosedRange<Int>] = []
    private var deliveryWaiter: CheckedContinuation<Bool, Never>?

    func publish(_ file: URL) async throws -> URL {
        let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard file.isFileURL, attributes?.isRegularFile == true, let size = attributes?.fileSize, size > 0 else {
            throw LiveContainerIPAExport.Failure.fileMissing
        }
        self.file = file
        self.size = size
        let configuration = NWParameters.tcp
        configuration.requiredInterfaceType = .loopback
        configuration.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let socket = try NWListener(using: configuration)
        self.listener = socket
        let (states, status) = AsyncStream<NWListener.State>.makeStream(bufferingPolicy: .bufferingNewest(4))
        socket.stateUpdateHandler = { status.yield($0) }
        socket.newConnectionHandler = { [weak self] connection in
            Task {
                guard let self else { connection.cancel(); return }
                await self.accept(connection)
            }
        }
        socket.start(queue: queue)
        let startupDeadline = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self.stop() }
        }
        defer { startupDeadline.cancel(); status.finish() }

        for await state in states {
            if case .ready = state, listener === socket,
               let port = socket.port?.rawValue,
               let url = URL(string: "http://127.0.0.1:\(port)\(requestPath)") {
                return url
            }
            if case .failed = state { break }
            if case .cancelled = state { break }
        }
        throw LiveContainerIPAExport.Failure.listenerUnavailable
    }

    func waitUntilDelivered() async -> Bool {
        if delivered { return true }
        guard listener != nil else { return false }
        return await withCheckedContinuation { deliveryWaiter = $0 }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        file = nil
        deliveryWaiter?.resume(returning: delivered)
        deliveryWaiter = nil
    }

    private func accept(_ connection: NWConnection) async {
        guard listener != nil, !delivered, connections.count < 4, let file else {
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.start(queue: queue)
        defer { connections.removeValue(forKey: key); connection.cancel() }

        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        while buffer.count <= 16_384 && buffer.range(of: delimiter) == nil {
            guard let bytes = await receive(connection), !bytes.isEmpty else { return }
            buffer.append(bytes)
        }
        guard let end = buffer.range(of: delimiter), end.lowerBound <= 16_384 else { return }
        let headers = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = headers.first?.split(separator: " ") ?? []
        guard first.count == 3, first[1] == requestPath else {
            _ = await send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection, final: true)
            return
        }
        guard first[0] == "GET" || first[0] == "HEAD" else { return }
        var range = 0...(size - 1)
        var status = "200 OK"
        var extra = ""
        if let requested = headers.dropFirst().first(where: { $0.lowercased().hasPrefix("range:") }) {
            guard let parsed = SealLoopbackOTAHost.byteRange(requested, size: size), parsed.lowerBound >= 0 else {
                _ = await send(Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: connection, final: true)
                return
            }
            range = parsed
            status = "206 Partial Content"
            extra = "Content-Range: bytes \(range.lowerBound)-\(range.upperBound)/\(size)\r\n"
        }
        let head = Data("HTTP/1.1 \(status)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(range.count)\r\nAccept-Ranges: bytes\r\n\(extra)Connection: close\r\n\r\n".utf8)
        if first[0] == "HEAD" {
            _ = await send(head, to: connection, final: true)
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        hasStartedDownload = true
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            guard await send(head, to: connection) else { return }
            var remaining = range.count
            while remaining > 0, connections[key] != nil {
                guard let data = try handle.read(upToCount: min(256 * 1024, remaining)),
                      !data.isEmpty, await send(data, to: connection, final: data.count == remaining) else { return }
                remaining -= data.count
            }
            if remaining == 0 {
                sent = SealLoopbackOTAHost.merged(sent, adding: range)
                if sent == [0...(size - 1)] {
                    delivered = true
                    deliveryWaiter?.resume(returning: true)
                    deliveryWaiter = nil
                }
            }
        } catch {
            return
        }
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func send(_ data: Data, to connection: NWConnection, final: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed {
                continuation.resume(returning: $0 == nil)
            })
        }
    }
}
