import Foundation
import UIKit

enum SealPublicOTAInstaller {
    private static let endpoint = URL(string: "https://zs.mjorb.eu.cc/ota.php")!
    private static let chunkSize = 8 * 1024 * 1024
    private static let packageLimit = 1024 * 1024 * 1024

    static let uploadStage = "正在上传签名包"
    static let failureCode = "SEAL-OTA-PUBLIC-001"

    private struct Ticket: Decodable { let ticket: String }
    private struct Upload: Decodable { let uploadID: String }
    private struct Chunk: Decodable {
        let received: Int
        let manifestURL: URL?
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    @MainActor
    static func open(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }

    static func prepare(
        ipa: URL, bundleID: String, build: String, title: String, sha256: String,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        do {
            return try await upload(ipa: ipa, bundleID: bundleID, build: build,
                                    title: title, sha256: sha256, progress: progress)
        } catch {
            try Task.checkCancellation()
            if let failure = error as? ImportFailure { throw failure }
            throw failure("公网安装服务连接中断或返回无效数据。")
        }
    }

    private static func upload(
        ipa: URL, bundleID: String, build: String, title: String, sha256: String,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let size = try ipa.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= packageLimit else {
            throw failure("公网安装支持最大 1 GB 的 IPA。")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 90
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let decoder = JSONDecoder()
        let ticketRequest = request("ticket")
        let ticket = try decoder.decode(Ticket.self, from: await data(for: ticketRequest, in: session))
        guard isHex(ticket.ticket, count: 64) else { throw failure("上传授权无效。") }

        var begin = request("begin")
        begin.setValue("Bearer \(ticket.ticket)", forHTTPHeaderField: "Authorization")
        begin.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let shortTitle = String(decoding: title.utf8.prefix(252), as: UTF8.self)
        begin.httpBody = try JSONSerialization.data(withJSONObject: [
            "bundle_id": bundleID, "version": build, "title": shortTitle, "bytes": size, "sha256": sha256
        ])
        let upload = try decoder.decode(Upload.self, from: await data(for: begin, in: session))
        guard isHex(upload.uploadID, count: 48) else { throw failure("上传会话无效。") }
        let file = try FileHandle(forReadingFrom: ipa)
        defer { try? file.close() }

        var offset = 0
        while offset < size {
            try Task.checkCancellation()
            let count = min(chunkSize, size - offset)
            guard let bytes = try file.read(upToCount: count), bytes.count == count else {
                throw failure("读取签名包时文件发生变化。")
            }
            var part = request("chunk", query: [URLQueryItem(name: "offset", value: String(offset))])
            part.setValue("Bearer \(upload.uploadID)", forHTTPHeaderField: "Authorization")
            part.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let payload: Data
            do {
                payload = try await data(for: part, in: session, upload: bytes)
            } catch let error as URLError where error.code == .networkConnectionLost || error.code == .timedOut {
                // The server accepts an exact replay at the same offset.
                try Task.checkCancellation()
                payload = try await data(for: part, in: session, upload: bytes)
            }
            let reply = try decoder.decode(Chunk.self, from: payload)
            offset += count
            guard reply.received == offset else { throw failure("服务器确认的上传进度不一致。") }
            await progress(Double(offset) / Double(size))
            if offset == size,
               let manifest = reply.manifestURL, isExpectedManifest(manifest, uploadID: upload.uploadID) {
                var check = URLRequest(url: manifest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
                check.httpMethod = "HEAD"
                _ = try await data(for: check, in: session)
                var handoff = URLComponents()
                handoff.scheme = "itms-services"
                handoff.host = ""
                handoff.queryItems = [
                    URLQueryItem(name: "action", value: "download-manifest"),
                    URLQueryItem(name: "url", value: manifest.absoluteString)
                ]
                if let url = handoff.url { return url }
            }
        }
        throw failure("服务器未提供有效的安装清单。")
    }

    private static func request(_ type: String, query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "type", value: type)] + query
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        return request
    }

    private static func data(for request: URLRequest, in session: URLSession, upload: Data? = nil) async throws -> Data {
        let result = if let upload {
            try await session.upload(for: request, from: upload)
        } else {
            try await session.data(for: request)
        }
        guard let response = result.1 as? HTTPURLResponse else { throw failure("服务器未返回有效响应。") }
        guard (200..<300).contains(response.statusCode) else {
            let reason = switch response.statusCode {
            case 401: "上传授权已失效。"
            case 413: "安装服务器拒收上传分块。"
            case 429: "安装服务器繁忙或临时存储已满。"
            case 422: "服务器校验签名包失败。"
            default: "安装服务暂不可用（HTTP \(response.statusCode)）。"
            }
            throw failure(reason)
        }
        return result.0
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isExpectedManifest(_ url: URL, uploadID: String) -> Bool {
        var expected = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        expected?.queryItems = [URLQueryItem(name: "type", value: "manifest"),
                                URLQueryItem(name: "id", value: uploadID)]
        return expected?.url == url
    }

    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "公网安装未提交", reason: reason, recovery: "重新选择安装方式",
                      code: failureCode, action: .reinstallFromSignedArtifact)
    }
}
