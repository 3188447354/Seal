import Foundation
import Darwin
import Network

struct RemotePairingServiceEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16

    var diagnosticAddress: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    static func isLoopbackHost(_ host: String) -> Bool {
        let literal = String(host.split(separator: "%", maxSplits: 1).first ?? "")
        if let ipv6 = IPv6Address(literal) {
            if ipv6.isLoopback { return true }
            if let mapped = ipv6.asIPv4 { return mapped.rawValue.first == 127 }
            return false
        }
        let octets = literal.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127"
            && octets.allSatisfy { UInt8($0) != nil }
    }

    /// A reachable TCP socket is a candidate only; pairing and UDID checks remain mandatory.
    static func localFallbackCandidates(
        advertised: [Self], knownPort: UInt16, loopbackIsReachable: Bool, ipv6LoopbackIsReachable: Bool = false
    ) -> [Self] {
        var endpoints: [Self] = []
        for endpoint in advertised where isLoopbackHost(endpoint.host) && endpoint.port != 0 {
            if !endpoints.contains(endpoint) { endpoints.append(endpoint) }
        }
        let fallback = Self(host: "127.0.0.1", port: knownPort)
        if loopbackIsReachable, knownPort != 0, !endpoints.contains(fallback) {
            endpoints.append(fallback)
        }
        let ipv6 = Self(host: "::1", port: knownPort)
        if ipv6LoopbackIsReachable, knownPort != 0, !endpoints.contains(ipv6) {
            endpoints.append(ipv6)
        }
        return endpoints
    }

    static func orderedForRetry(
        _ endpoints: [Self],
        after lastAttempt: Self?
    ) -> [Self] {
        guard endpoints.count > 1, let lastAttempt,
              let index = endpoints.firstIndex(of: lastAttempt) else { return endpoints }
        let next = endpoints.index(after: index)
        return Array(endpoints[next...]) + endpoints[..<next]
    }
}

/// 经 Bonjour 发现设备 RemotePairing 服务的地址和端口（对齐上游 SideStore
/// `BonjourDiscoveryManager.resolveFirstService` 的一次性解析路径）。
///
/// 地址由 Bonjour 解析得到，端口与地址作为同一条候选路由使用；不能把 Bonjour
/// 找到的端口和另一来源的 IP 拼在一起，否则探测和后续 RSD 握手可能指向不同主机。
///
/// ## 前提：`NSBonjourServices`
///
/// 浏览 Bonjour 服务需要在 `Info.plist` 声明服务类型（见 `project.yml`）；
/// 缺了它 `NWBrowser` **不报错、只是永远没有结果** —— 静默失效，日志上也看不出来。
/// 守卫 R95 会钉住这三个声明与 `RemotePairingPortPolicy.serviceTypes` 一致。
///
/// ## 为什么套一层 `ConnectionHolder`
///
/// `NWConnection` 在 Swift 6 严格并发下不适合直接进 `@Sendable` 回调（本仓
/// `SWIFT_STRICT_CONCURRENCY = complete`）。`LocalNetworkPermissionPrimer`
/// 已有同样形态的先例（`LocalNetworkPermissionProbe` 持有 connection）；
/// 这里复用同一做法，并且**复用现成的 `ContinuationBox`** 做「只恢复一次」，
/// 不再新造第二个锁盒。
enum RemotePairingPortDiscovery {

    /// Collect advertisements before resolving addresses. Reachability only
    /// selects candidates; the caller must verify the paired device's identity.
    static func discoverReachableDeviceEndpoints(
        browseTimeout: TimeInterval = 1.8,
        resolveTimeout: TimeInterval = 1.2,
        requireLoopback: Bool = false
    ) async throws -> [RemotePairingServiceEndpoint] {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = !requireLoopback
        if requireLoopback { parameters.requiredInterfaceType = .loopback }
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: parameters)
        browser.start(queue: .global(qos: .userInitiated))
        defer { browser.cancel() }
        try await Task.sleep(for: .seconds(browseTimeout))
        let candidates = browser.browseResults.compactMap { result -> (endpoint: NWEndpoint, loopback: Bool)? in
            guard case .service = result.endpoint else { return nil }
            let loopback = result.interfaces.contains { $0.type == .loopback }
            guard !requireLoopback || loopback else { return nil }
            return (result.endpoint, loopback)
        }.sorted { first, second in
            if first.loopback != second.loopback { return first.loopback }
            return String(describing: first.endpoint) < String(describing: second.endpoint)
        }

        let endpoints = await withTaskGroup(of: (Int, [RemotePairingServiceEndpoint]).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, []) }
                    let resolved = await resolveReachableEndpoints(
                        of: candidate.endpoint, timeout: resolveTimeout, requireLoopback: requireLoopback
                    )
                    return (index, resolved)
                }
            }
            var resolved: [(Int, [RemotePairingServiceEndpoint])] = []
            for await result in group { resolved.append(result) }
            var unique: [RemotePairingServiceEndpoint] = []
            for (_, endpoints) in resolved.sorted(by: { $0.0 < $1.0 }) {
                for endpoint in endpoints where !unique.contains(endpoint) { unique.append(endpoint) }
            }
            return unique
        }
        try Task.checkCancellation()
        return endpoints
    }

    /// 一次性解析出的端口；`nil` = 没发现 / 超时 / 解析失败。
    ///
    /// - Parameters:
    ///   - browseTimeout: 浏览已配对设备服务的时间预算。
    ///   - resolveTimeout: 解析（服务实例 → 端口）预算。
    static func discoverPort(
        browseTimeout: TimeInterval = 1.8,
        resolveTimeout: TimeInterval = 1.2,
        requireLoopback: Bool = false
    ) async -> UInt16? {
        guard let endpoint = await firstServiceEndpoint(
            browseTimeout: browseTimeout, requireLoopback: requireLoopback
        ) else {
            return nil
        }
        return await resolvePort(of: endpoint, timeout: resolveTimeout)
    }

    // MARK: - 找服务实例

    /// 已配对连接只发现正常服务。配对向导广播的登记端口不能替换设备会话的端口。
    private static func firstServiceEndpoint(
        browseTimeout: TimeInterval, requireLoopback: Bool = false
    ) async -> NWEndpoint? {
        await browseFirstEndpoint(
            ofType: "_remotepairing._tcp", timeout: browseTimeout, requireLoopback: requireLoopback
        )
    }

    private static func browseFirstEndpoint(
        ofType rawType: String,
        timeout: TimeInterval,
        requireLoopback: Bool
    ) async -> NWEndpoint? {
        let serviceType = rawType.hasSuffix(".") ? String(rawType.dropLast()) : rawType
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: parameters)

        // ⚠️ 必须用 `withCheckedThrowingContinuation`：`ContinuationBox` 只收
        //    `CheckedContinuation<Value, any Error>`，非 throwing 的 `Never` 版编译不过。
        //    这里从不 `resume(throwing:)`，所以 `try?` 只为满足类型，不会吞掉任何错误。
        let endpoint: NWEndpoint? = try? await withCheckedThrowingContinuation { continuation in
            let box = ContinuationBox<NWEndpoint?>(continuation)
            browser.browseResultsChangedHandler = { results, _ in
                // 优先 loopback：设备自身的 RemotePairing 守护进程经 lo0 广播
                //（对齐上游 `isPreferredCandidate` 的 lo0 判据）。
                let candidates: [(isLoopback: Bool, endpoint: NWEndpoint)] = results.compactMap { result in
                    guard case .service = result.endpoint else { return nil }
                    let isLoopback = result.interfaces.contains { $0.type == .loopback }
                    return (isLoopback, result.endpoint)
                }
                let loopback = candidates.first(where: { $0.isLoopback })
                guard let match = loopback ?? (requireLoopback ? nil : candidates.first) else {
                    return
                }
                box.resume(returning: match.endpoint)
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { box.resume(returning: nil) }
            }
            browser.start(queue: .global(qos: .userInitiated))
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                box.resume(returning: nil)
            }
        }
        // 清回调再取消：断开 `browser → handler → box` 的引用，避免留下悬挂回调。
        browser.browseResultsChangedHandler = nil
        browser.stateUpdateHandler = nil
        browser.cancel()
        return endpoint
    }

    // MARK: - 端点 → 端口

    /// 解析服务端点的真实端口。
    ///
    /// `.waiting` 也算成功：`NWConnection` 解析出远端 `host:port` 之后，即便暂时连不上
    ///（设备那个端口本来就没起），**端口也已经拿到了** —— 而我们要的正是端口。
    private static func resolvePort(of endpoint: NWEndpoint, timeout: TimeInterval) async -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: parameters)
        let holder = ConnectionHolder(connection)

        // 同 `browseFirstEndpoint`：`ContinuationBox` 要求 throwing 版 continuation。
        let port: UInt16? = try? await withCheckedThrowingContinuation { continuation in
            let box = ContinuationBox<UInt16?>(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready, .waiting:
                    guard let remote = holder.connection.currentPath?.remoteEndpoint,
                          case .hostPort(_, let port) = remote else { return }
                    box.resume(returning: port.rawValue)
                case .failed:
                    box.resume(returning: nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                box.resume(returning: nil)
            }
        }
        connection.stateUpdateHandler = nil
        connection.cancel()
        return port
    }

    /// Resolve the service's full sockaddr list before probing. A connection to
    /// only the first address cannot tell us whether another family can handshake.
    private static func resolveReachableEndpoints(
        of endpoint: NWEndpoint, timeout: TimeInterval, requireLoopback: Bool
    ) async -> [RemotePairingServiceEndpoint] {
        guard case .service(let name, let type, let domain, let interface) = endpoint else { return [] }
        let resolver = await DeviceServiceAddressResolver(name: name, type: type, domain: domain,
                                                         interfaceIndex: interface.map { UInt32($0.index) })
        let endpoints = await resolver.resolve(timeout: timeout, requireLoopback: requireLoopback)
        let reachable = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, candidate) in endpoints.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, false) }
                    let hosts = await LocalDevVPNOnDemandActivator.reachableHosts([candidate.host], port: candidate.port)
                    return (index, !hosts.isEmpty)
                }
            }
            var indices = Set<Int>()
            for await (index, isReachable) in group where isReachable { indices.insert(index) }
            return indices
        }
        return endpoints.indices.compactMap { reachable.contains($0) ? endpoints[$0] : nil }
    }

    static func endpoints(
        from addresses: [Data], servicePort: Int, interfaceIndex: UInt32?, requireLoopback: Bool
    ) -> [RemotePairingServiceEndpoint] {
        guard let port = UInt16(exactly: servicePort), port != 0 else { return [] }
        var endpoints: [RemotePairingServiceEndpoint] = []
        for data in addresses {
            guard data.count >= 2, data.count <= MemoryLayout<sockaddr_storage>.size else { continue }
            var storage = sockaddr_storage()
            _ = withUnsafeMutableBytes(of: &storage) { data.copyBytes(to: $0) }
            let family = Int32(storage.ss_family)
            let minimum = family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
            guard family == AF_INET || family == AF_INET6,
                  data.count >= minimum, Int(storage.ss_len) >= minimum, Int(storage.ss_len) <= data.count else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let addressLength = socklen_t(storage.ss_len)
            let status = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, addressLength, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
                }
            }
            guard status == 0 else { continue }
            var host = String(cString: buffer)
            if family == AF_INET6, !host.contains("%"), IPv6Address(host)?.isLinkLocal == true {
                guard let interfaceIndex, interfaceIndex != 0 else { continue }
                host += "%" + String(interfaceIndex)
            }
            guard !requireLoopback || RemotePairingServiceEndpoint.isLoopbackHost(host) else { continue }
            let endpoint = RemotePairingServiceEndpoint(host: host, port: port)
            if !endpoints.contains(endpoint) { endpoints.append(endpoint) }
        }
        return endpoints
    }

}

/// 只为在 `@Sendable` 回调里读 `currentPath` 而持有 `NWConnection`。
///
/// `NWConnection` 本身是线程安全的（Network 框架的并发模型），这里只是把
/// 「非 Sendable 类型进 `@Sendable` 闭包」这件事显式收口到一个点上 ——
/// 与 `LocalNetworkPermissionPrimer.LocalNetworkPermissionProbe` 同一形态。
private final class ConnectionHolder: @unchecked Sendable {
    let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }
}

/// NetService enumerates the resolved service addresses. Its delegate and lifetime
/// are confined to the main actor; continuation completion uses the existing box.
@MainActor
private final class DeviceServiceAddressResolver: NSObject, @preconcurrency NetServiceDelegate {
    private let service: NetService
    private let interfaceIndex: UInt32?
    private var pending: ContinuationBox<[RemotePairingServiceEndpoint]>?
    private var timer: Task<Void, Never>?
    private var requireLoopback = false

    init(name: String, type: String, domain: String, interfaceIndex: UInt32?) {
        service = NetService(domain: domain, type: type, name: name)
        self.interfaceIndex = interfaceIndex
        super.init()
    }

    func resolve(timeout: TimeInterval, requireLoopback: Bool) async -> [RemotePairingServiceEndpoint] {
        guard !Task.isCancelled else { return [] }
        self.requireLoopback = requireLoopback
        return await withTaskCancellationHandler {
            (try? await withCheckedThrowingContinuation { continuation in
                pending = ContinuationBox(continuation)
                service.delegate = self
                service.includesPeerToPeer = !requireLoopback
                service.schedule(in: .main, forMode: .common)
                service.resolve(withTimeout: timeout)
                timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    self?.finish([])
                }
            }) ?? []
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish([]) }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        finish(RemotePairingPortDiscovery.endpoints(from: sender.addresses ?? [], servicePort: sender.port,
            interfaceIndex: interfaceIndex, requireLoopback: requireLoopback))
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) { finish([]) }

    private func finish(_ endpoints: [RemotePairingServiceEndpoint]) {
        guard let pending else { return }
        self.pending = nil
        timer?.cancel()
        timer = nil
        service.delegate = nil
        service.stop()
        service.remove(from: .main, forMode: .common)
        pending.resume(returning: endpoints)
    }
}
