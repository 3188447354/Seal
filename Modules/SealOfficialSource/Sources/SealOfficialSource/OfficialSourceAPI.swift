import Foundation

public protocol OfficialSourceServing: Sendable {
    func plans() async throws -> OfficialSourcePlans
    func create(days: Int, type: String) async throws -> OfficialSourceOrder
    func create(days: Int, type: String, device: String) async throws -> OfficialSourceOrder
    func retry(order: String) async throws -> OfficialSourceOrder
    func status(order: String) async throws -> OfficialSourceOrder
    func cancel(order: String) async throws -> OfficialSourceOrder
    func orders(device: String) async throws -> [OfficialSourceOrder]
    func hideOrder(order: String, device: String) async throws
    func redeem(code: String, device: String) async throws -> OfficialSourceRedemption
    func redeemOrder(order: String, device: String) async throws -> OfficialSourceRedemption
    func entitlement(device: String) async throws -> OfficialSourceEntitlement
}

public extension OfficialSourceServing {
    func create(days: Int, type: String, device: String) async throws -> OfficialSourceOrder {
        try await create(days: days, type: type)
    }
    func orders(device: String) async throws -> [OfficialSourceOrder] { [] }
    func hideOrder(order: String, device: String) async throws {}
    func redeemOrder(order: String, device: String) async throws -> OfficialSourceRedemption {
        throw OfficialSourceError("此订单暂不支持恢复兑换，请刷新订单后重试。")
    }
}

private struct OfficialSourceOrdersResponse: Decodable {
    let ok: Bool
    let orders: [OfficialSourceOrder]
}
/// Immutable delegate: credential-bearing requests never follow redirects.
private final class OfficialSourceNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
public struct OfficialSourceAPI: OfficialSourceServing {
    public let baseURL: URL
    public let useQueryRoutes: Bool
    private let diagnostic: @Sendable (String) async -> Void
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public init(baseURL: URL, useQueryRoutes: Bool = false, session: URLSession = .shared,
                diagnostic: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.baseURL = baseURL
        self.useQueryRoutes = useQueryRoutes
        self.diagnostic = diagnostic
        transport = { request in try await session.data(for: request, delegate: OfficialSourceNoRedirects()) }
    }
    init(baseURL: URL, useQueryRoutes: Bool = false, transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.baseURL = baseURL; self.useQueryRoutes = useQueryRoutes; self.transport = transport; self.diagnostic = { _ in }
    }
    public func plans() async throws -> OfficialSourcePlans { try await request(path: "payment") }
    public func create(days: Int, type: String) async throws -> OfficialSourceOrder {
        // Amount is deliberately absent: pricing is fixed by the server.
        try await request(path: "payment", body: ["action": "create", "days": days, "type": type], recoverOrder: true)
    }
    public func create(days: Int, type: String, device: String) async throws -> OfficialSourceOrder {
        // The server stores only a one-way device hash to restore this order after reinstall.
        try await request(path: "payment", body: ["action": "create", "days": days, "type": type, "udid": device], recoverOrder: true)
    }
    public func retry(order: String) async throws -> OfficialSourceOrder {
        try await request(path: "payment", body: ["action": "qr", "order": order], recoverOrder: true)
    }
    public func status(order: String) async throws -> OfficialSourceOrder {
        try await request(path: "payment", query: ["action": "status", "order": order])
    }
    public func cancel(order: String) async throws -> OfficialSourceOrder {
        try await request(path: "payment", body: ["action": "cancel", "order": order])
    }
    public func orders(device: String) async throws -> [OfficialSourceOrder] {
        let response: OfficialSourceOrdersResponse = try await request(
            path: "payment", body: ["action": "orders", "udid": device], timeout: 12)
        return response.orders
    }
    public func hideOrder(order: String, device: String) async throws {
        let _: OfficialSourceOrder = try await request(
            path: "payment", body: ["action": "hideOrder", "order": order, "udid": device])
    }
    public func redeem(code: String, device: String) async throws -> OfficialSourceRedemption {
        try await request(path: "appstore", body: ["action": "redeem", "code": code, "udid": device])
    }
    public func redeemOrder(order: String, device: String) async throws -> OfficialSourceRedemption {
        try await request(path: "payment", body: ["action": "redeemOrder", "order": order, "udid": device])
    }
    public func entitlement(device: String) async throws -> OfficialSourceEntitlement {
        try await request(path: "payment", body: ["action": "entitlement", "udid": device])
    }
    private func request<T: Decodable>(path: String, query: [String: String] = [:],
                                       body: [String: any Sendable]? = nil, recoverOrder: Bool = false,
                                       timeout: TimeInterval = 25) async throws -> T {
        guard baseURL.scheme == "https", baseURL.host != nil, baseURL.user == nil, baseURL.password == nil else {
            throw OfficialSourceError("暂时无法打开官方源，请稍后重试。")
        }
        var components = URLComponents(url: useQueryRoutes ? baseURL : baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        var items = useQueryRoutes ? [URLQueryItem(name: path, value: nil)] : []
        items += query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        if useQueryRoutes && components.path.isEmpty { components.path = "/" }
        components.queryItems = items.isEmpty ? nil : items
        var request = URLRequest(url: components.url!)
        request.cachePolicy = .reloadIgnoringLocalCacheData; request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Seal", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let started = Date()
        let requestedAction = body?["action"] as? String ?? query["action"] ?? (path == "appstore" ? "redeem" : "plans")
        let action = ["plans", "create", "qr", "status", "cancel", "orders", "hideOrder", "redeemOrder", "entitlement", "redeem"].contains(requestedAction) ? requestedAction : "other"
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                await diagnostic("官方源 API 取消：route=\(path)，action=\(action)")
                throw CancellationError()
            }
            let failure = error as NSError
            await diagnostic("官方源 API 连接失败：route=\(path)，action=\(action)，domain=\(failure.domain)，code=\(failure.code)")
            throw error
        }
        try Task.checkCancellation()
        await diagnostic("官方源 API 响应：route=\(path)，action=\(action)，HTTP=\((response as? HTTPURLResponse)?.statusCode ?? 0)，bytes=\(data.count)，耗时=\(Int(Date().timeIntervalSince(started) * 1000))ms")
        guard let http = response as? HTTPURLResponse, data.count <= 1_048_576 else {
            throw OfficialSourceError("暂时无法加载，请稍后重试。", code: "UNCONFIRMED_RESPONSE")
        }
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if recoverOrder, http.statusCode == 502, let order = payload?["order"] as? String, !order.isEmpty {
            // Preserve the existing order on gateway failure, never auto-create another.
            return try JSONDecoder().decode(T.self, from: data)
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 404 {
                throw OfficialSourceError("官方源暂时无法连接，请稍后重试或联系管理员。",
                                          code: payload?["code"] as? String ?? "HTTP_404")
            }
            throw OfficialSourceError((payload?["message"] as? String) ?? "官方源请求失败，请稍后重试。",
                                      code: payload?["code"] as? String
                                        ?? ((500..<600).contains(http.statusCode) ? "UNCONFIRMED_RESPONSE" : nil))
        }
        if let ok = payload?["ok"] as? Bool, !ok, T.self != OfficialSourceRedemption.self {
            throw OfficialSourceError((payload?["message"] as? String) ?? "官方源暂不可用，请稍后重试。")
        }
        // Before the receipt-only action, the appstore route returned the catalog
        // only after a successful redemption. Rejections always included an explicit ok:false.
        if action == "redeem", path == "appstore", payload?["ok"] == nil,
           let identifier = payload?["identifier"] as? String, !identifier.isEmpty,
           payload?["name"] is String, payload?["apps"] is [[String: Any]],
           let confirmation = OfficialSourceRedemption(ok: true) as? T {
            await diagnostic("官方源兑换：已收到旧版目录式成功确认")
            return confirmation
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw OfficialSourceError("暂时无法加载官方源，请稍后重试。", code: "UNCONFIRMED_RESPONSE") }
    }
}
