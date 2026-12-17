import Darwin
import Foundation
@preconcurrency import Minimuxer
import Network

enum DeviceNetworkPathPolicy {
    static func supportsInterface(
        status: NWPath.Status, usesInterface: Bool, listsInterface: Bool
    ) -> Bool {
        status == .satisfied && (usesInterface || listsInterface)
    }

    static func availability(unrestricted: Bool?, constrained: Bool?) -> Bool? {
        if unrestricted == true || constrained == true { return true }
        if unrestricted == false && constrained == false { return false }
        return nil
    }

    static func permitsPassiveCheck(wifiAvailable: Bool, expectedRoute: String, currentRoute: String) -> Bool {
        wifiAvailable && expectedRoute == currentRoute
    }
}

/// Session-local evidence only. Do not persist or log interface identities.
struct CellularTunnelEvidence: Equatable, Sendable {
    struct Link: Equatable, Sendable {
        let index: UInt32
        let name: String
        let address: String
        let mask: String
    }
    enum Kind: String, Sendable {
        case dedicated = "专用路由"
        case shared = "共享路由"
        case unknown = "未确定"
        case changed = "隧道变化"
    }
    let link: Link?
    let deviceRoutes: Set<String>
    let carriesDefaultIPv4: Bool
    let legacyMatch: Bool

    var hasStandardRoute: Bool { deviceRoutes.contains("10.7.0.1") }

    /// An offline transition can change the default route and path revision.
    /// Compare the tunnel itself and use the *online* default-route evidence.
    func classify(after current: Self, verifiedHost: String?) -> Kind {
        guard let link, let active = current.link else { return .unknown }
        guard link == active else { return .changed }
        guard let host = verifiedHost, !host.isEmpty else { return .unknown }
        if hasStandardRoute || current.hasStandardRoute ||
            deviceRoutes.contains(host) || current.deviceRoutes.contains(host) { return .dedicated }
        guard carriesDefaultIPv4, !host.contains(":"), host != link.address else { return .unknown }
        return .shared
    }
}

/// 发现 Seal 可用的所有隧道设备地址，不按 VPN App 名称或 IP 网段设置白名单。
///
/// 从活动的 `utun*` 接口及其单主机路由收集对端 IP、本机隧道 IP、已知设备回环 IP，
/// 并保留少量相邻地址兜底，覆盖不同 VPN 隧道的地址分配方式。调用方只探测配对
/// 当前实际使用的服务端口；后续仍必须通过配对握手和 UDID 核验，TCP 可达本身不
/// 代表设备身份已经确认。
enum DeviceTunnelLink {
    static var connectionSignature: String { connectionSignature(for: routeSignature) }

    static func connectionSignature(for route: String) -> String {
        "\(NetworkObserver.shared.pathRevision)|\(route)"
    }
    static func hasUsableWiFi() async -> Bool {
        await hasUsableNetwork(.wifi)
    }

    static func hasUsableCellular() async -> Bool {
        await hasUsableNetwork(.cellular)
    }

    struct PathUpdate: Sendable {
        let constrainedTo: NWInterface.InterfaceType?
        let path: NWPath

        func supports(_ type: NWInterface.InterfaceType) -> Bool {
            DeviceNetworkPathPolicy.supportsInterface(
                status: path.status,
                usesInterface: path.usesInterfaceType(type),
                listsInterface: path.availableInterfaces.contains { $0.type == type }
            )
        }
    }

    /// The default path can expose the underlying transport of a VPN. The
    /// dedicated paths also report transports that the system isn't preferring.
    static func pathUpdates(for types: [NWInterface.InterfaceType]) -> AsyncStream<PathUpdate> {
        let monitors = [NWPathMonitor()] + types.map { NWPathMonitor(requiredInterfaceType: $0) }
        let constraints: [NWInterface.InterfaceType?] = [nil] + types.map { $0 }
        let queue = DispatchQueue(label: "Seal.DeviceNetworkPaths")
        return AsyncStream { continuation in
            continuation.onTermination = { _ in monitors.forEach { $0.cancel() } }
            for (monitor, constraint) in zip(monitors, constraints) {
                monitor.pathUpdateHandler = { path in
                    continuation.yield(PathUpdate(constrainedTo: constraint, path: path))
                }
                monitor.start(queue: queue)
            }
        }
    }

    /// Only speculative checks require Wi-Fi. The shortcut's offline write
    /// and explicit diagnostics must still be able to open a local channel.
    static func permitsPassiveDeviceCheck(on signature: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        let wifi = await hasUsableWiFi()
        guard !Task.isCancelled else { return false }
        let current = await foregroundRouteSnapshot().signature
        return !Task.isCancelled && DeviceNetworkPathPolicy.permitsPassiveCheck(
            wifiAvailable: wifi, expectedRoute: signature, currentRoute: current
        )
    }

    private static func hasUsableNetwork(_ type: NWInterface.InterfaceType) async -> Bool {
        (try? await HardTimeout.run(seconds: 2) {
            var unrestricted: Bool?
            var constrained: Bool?
            for await update in pathUpdates(for: [type]) {
                if update.constrainedTo == nil {
                    unrestricted = update.supports(type)
                } else {
                    constrained = update.supports(type)
                }
                if let available = DeviceNetworkPathPolicy.availability(
                    unrestricted: unrestricted, constrained: constrained
                ) { return available }
            }
            return false
        }) ?? false
    }

    /// A direct fallback must target this iPhone, never another device on the LAN.
    static func localLockdownHostCandidates() async -> [String] {
        let wifi = await availableInterfaces(.wifi)
        var hosts = ["127.0.0.1"]
        guard !wifi.isEmpty else { return hosts }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return hosts }
        defer { freeifaddrs(head) }
        var cursor = head
        while let pointer = cursor {
            let interface = pointer.pointee
            cursor = interface.ifa_next
            guard let name = interface.ifa_name, wifi.contains(String(cString: name)),
                  let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                  let host = ipv4String(address), !hosts.contains(host) else { continue }
            hosts.append(host)
        }
        return hosts
    }

    private static func availableInterfaces(_ type: NWInterface.InterfaceType) async -> Set<String> {
        let monitor = NWPathMonitor(requiredInterfaceType: type)
        defer { monitor.cancel() }
        let paths = AsyncStream<Set<String>>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                let names = path.status == .satisfied && path.usesInterfaceType(type)
                    ? Set(path.availableInterfaces.filter { $0.type == type }.map(\.name))
                    : []
                continuation.yield(names)
            }
            monitor.start(queue: DispatchQueue(label: "Seal.CertificateInstallNetwork"))
        }
        return (try? await HardTimeout.run(seconds: 2) {
            var iterator = paths.makeAsyncIterator()
            return await iterator.next() ?? []
        }) ?? []
    }

    private struct InterfaceRecord {
        let name: String
        let index: UInt32
        var addresses: [(host: String, mask: String)] = []
        var peers: [String] = []
        var peer: String? { peers.isEmpty ? nil : peers.sorted().joined(separator: ",") }
        var routedPeers: [String] = []
        var carriesDefaultIPv4 = false
    }

    /// 是否存在可用的隧道接口。
    /// 判据：系统当前存在已启用且带 IPv4 或 IPv6 的 `utun*` 接口；不按隧道用途或提供方筛选。
    /// 是否能连到设备由后续服务端口探测及配对握手决定。
    static var isInterfacePresent: Bool {
        records().contains { !$0.addresses.isEmpty }
    }

    /// 当前所有活动 utun 的接口名、本机 IPv4/IPv6、子网掩码和点对点对端。
    /// VPN 客户端切换时，NWPath 有时仍显示相同的 utun 索引；设备通道缓存必须
    /// 用真实隧道端点判断是否还能复用，不能只看 Wi-Fi/蜂窝路径签名。
    static var routeSignature: String {
        records(includingRoutes: true).map { record in
            let addresses = record.addresses
                .map { "\($0.host)/\($0.mask)" }
                .sorted()
                .joined(separator: ",")
            let routedPeers = record.routedPeers.joined(separator: ",")
            return "\(record.name)|\(record.peer ?? "-")|\(addresses)|\(routedPeers)"
        }
        .sorted()
        .joined(separator: ";")
    }

    /// Interface enumeration and routing-table reads can block while the VPN is changing.
    static func foregroundRouteSnapshot() async -> (route: String, signature: String) {
        await Task.detached(priority: .utility) {
            let route = routeSignature
            return (route, connectionSignature(for: route))
        }.value
    }

    static func currentNetworkLogSummary(route: String) async -> String {
        async let wifi = hasUsableWiFi()
        async let cellular = hasUsableCellular()
        return await networkLogSummary(wifi: wifi, cellular: cellular, route: route)
    }

    static func networkLogSummary(wifi: Bool?, cellular: Bool?, route: String) -> String {
        func status(_ available: Bool?) -> String {
            guard let available else { return "待检测" }
            return available ? "已连接" : "未连接"
        }
        let hasCandidate = route.split(separator: ";").contains { record in
            let fields = record.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 4 else { return false }
            return fields[1] != "-" || !fields[3].isEmpty ||
                fields[2].split(separator: ",").contains { !$0.lowercased().hasPrefix("fe80:") }
        }
        let tunnelStatus = hasCandidate ? "检测到候选地址" : "未检测到有效地址"
        let interfaces = route.split(separator: ";").map { record in
            let fields = record.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 4 else { return String(record) }
            let endpoint = fields[1] == "-" ? "未公布" : String(fields[1])
            let addresses = fields[2].isEmpty ? "无" : fields[2].replacingOccurrences(of: ",", with: "、")
            let routes = fields[3].isEmpty ? "无" : fields[3].replacingOccurrences(of: ",", with: "、")
            return "\(fields[0])（对端 \(endpoint)，本机 \(addresses)，路由 \(routes)）"
        }
        let addresses = interfaces.isEmpty ? "无" : interfaces.joined(separator: "；")
        return "Wi‑Fi \(status(wifi)) · 蜂窝 \(status(cellular)) · 回环 VPN \(tunnelStatus) · 隧道地址 \(addresses)"
    }

    /// 给设备通道诊断用的接口摘要，不暴露接口地址；精确选中的设备端点会在通道日志单独记录。
    static var interfaceSummary: String {
        let active = records()
        guard active.isEmpty == false else { return "无活动 utun 接口" }
        return active.map { record in
            let peer = record.peer == nil ? "无对端" : "有对端"
            let ipv4 = record.addresses.filter { !$0.host.contains(":") }.count
            let ipv6 = record.addresses.count - ipv4
            return "\(record.name)(IPv4 \(ipv4)，IPv6 \(ipv6)，\(peer))"
        }.joined(separator: ", ")
    }

    /// 诊断日志用：显示每条活动接口公布的点对点对端，不记录接口私网地址。
    static var peerSummary: String {
        let active = records()
        guard active.isEmpty == false else { return "无活动 utun 接口" }
        return active.map { record in
            "\(record.name)(对端 \(record.peer ?? "未公布"))"
        }.joined(separator: ", ")
    }

    // Limit the workaround to the interface layout observed in the two
    // reports. A /30 mask alone does not identify a shared tunnel.
    static func matchesSharedCellularTunnel(
        _ addresses: [(host: String, mask: String)], dedicatedRoute: Bool
    ) -> Bool {
        guard !dedicatedRoute, addresses.count == 1, let address = addresses.first else { return false }
        return address.host == "172.19.0.1" && address.mask == "255.255.255.252"
    }

    /// Reuse the route dump used to check the loopback. Additional active IPv4
    /// tunnels are ambiguous. Ignore inactive, IPv6-only system interfaces.
    static func cellularTunnelEvidence() async -> CellularTunnelEvidence {
        await Task.detached(priority: .utility) {
            let interfaces = records(includingRoutes: true)
            let destinations = Set(interfaces.flatMap { $0.peers + $0.routedPeers })
            let links = interfaces.flatMap { record in
                record.addresses.compactMap { address -> CellularTunnelEvidence.Link? in
                    guard ipv4Value(address.host) != nil else { return nil }
                    return .init(index: record.index, name: record.name, address: address.host, mask: address.mask)
                }
            }
            let link = links.count == 1 && links[0].index != 0 ? links[0] : nil
            return CellularTunnelEvidence(
                link: link, deviceRoutes: destinations,
                carriesDefaultIPv4: interfaces.contains { $0.index == link?.index && $0.carriesDefaultIPv4 },
                legacyMatch: matchesSharedCellularTunnel(links.map { ($0.address, $0.mask) },
                                                       dedicatedRoute: destinations.contains("10.7.0.1"))
            )
        }.value
    }

    /// 返回某个候选地址对应的隧道接口，供路由日志定位地址来自哪条 utun。
    static func interfaceName(for candidate: String) -> String? {
        records(includingRoutes: true).first { record in
            record.peers.contains(candidate)
                || record.routedPeers.contains(candidate)
                || (candidate == "10.7.0.1"
                    && record.addresses.contains { $0.host.hasPrefix("10.7.") })
                || record.addresses.contains { address in
                    address.host == candidate
                        || subnetCandidates(host: address.host, mask: address.mask).contains(candidate)
                }
        }?.name
    }

    /// 返回所有系统可见的隧道对端和隧道地址候选，按可信度排序、去重。
    static func deviceHostCandidates() -> [String] {
        let all = records(includingRoutes: true)
        var candidates: [String] = []

        func add(_ value: String?) {
            guard let value, value.isEmpty == false else { return }
            if value.contains(":") {
                let literal = String(value.split(separator: "%", maxSplits: 1).first ?? "")
                guard let address = IPv6Address(literal), !address.isAny, !address.isLoopback,
                      !address.isMulticast, !candidates.contains(value) else { return }
                candidates.append(value)
                return
            }
            guard value != "0.0.0.0",
                  value != "255.255.255.255",
                  value.hasPrefix("127.") == false,
                  IPv4Address(value)?.rawValue.first.map({ $0 > 0 && $0 < 224 }) == true,
                  candidates.contains(value) == false else { return }
            candidates.append(value)
        }

        // 明确公布的隧道对端优先。这里不检查 VPN 名称、私有 IP 段或实现品牌。
        for record in all {
            for peer in record.peers { add(peer) }
        }
        for record in all {
            for peer in record.routedPeers { add(peer) }
        }

        // 有些 VPN 只把设备回环地址加到路由，本机 utun 地址会是另一个网段，
        // 系统也未必公布 peer。只要存在活动隧道，就试已知回环地址。
        if !all.isEmpty {
            add("10.7.0.1")
        }
        for record in all {
            for address in record.addresses {
                add(address.host)
            }
        }
        // 不同隧道实现可能只向 iOS 暴露本机 IP 与掩码，不提供点对点对端；保留
        // 常见的 +1/+2 设备端分配作为兜底，是否为真正设备由实际服务端口和 UDID 核验决定。
        for record in all {
            for address in record.addresses {
                for candidate in subnetCandidates(host: address.host, mask: address.mask) {
                    add(candidate)
                }
            }
        }
        return candidates
    }

    // MARK: - ifaddrs

    // An address is only a launch hint for an explicitly configured WireGuard peer.
    // A failed snapshot must not tear down an active transfer.
    static func emProxyClientPresent() -> Bool? {
        readRecords(includingRoutes: false)?.contains { interface in
            interface.addresses.contains { $0.host == EMProxyPeer.client }
        }
    }

    private static func records(includingRoutes: Bool = false) -> [InterfaceRecord] {
        readRecords(includingRoutes: includingRoutes) ?? []
    }

    // Link-local IPv6 addresses alone are common on idle system utuns. A failed
    // snapshot must never be interpreted as permission to replace a connection.
    static func shortcutTunnelSnapshot() async -> Set<String>? {
        await Task.detached(priority: .utility) { () -> Set<String>? in
            guard let interfaces = readRecords(includingRoutes: false) else { return nil }
            var result = Set<String>()
            for record in interfaces {
                let addresses = record.addresses.map(\.host).filter {
                    !$0.lowercased().hasPrefix("fe80:")
                }.sorted()
                guard !addresses.isEmpty else { continue }
                guard record.index != 0 else { return nil }
                result.insert("\(record.index)|\(record.name)|\(addresses.joined(separator: ","))")
            }
            return result
        }.value
    }

    private static func readRecords(includingRoutes: Bool) -> [InterfaceRecord]? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        var records: [String: InterfaceRecord] = [:]
        var order: [String] = []
        var cursor = head
        while let pointer = cursor {
            let interface = pointer.pointee
            cursor = interface.ifa_next
            guard let namePointer = interface.ifa_name else { continue }
            let name = String(cString: namePointer)
            guard name.hasPrefix("utun") else { continue }
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0 else { continue }
            guard let address = interface.ifa_addr,
                  [sa_family_t(AF_INET), sa_family_t(AF_INET6)].contains(address.pointee.sa_family),
                  let host = numericAddress(address, interfaceName: name) else { continue }

            if records[name] == nil {
                records[name] = InterfaceRecord(name: name, index: name.withCString { if_nametoindex($0) })
                order.append(name)
            }
            let isIPv6 = address.pointee.sa_family == sa_family_t(AF_INET6)
            let mask = interface.ifa_netmask.flatMap { numericAddress($0, interfaceName: nil) }
                ?? (isIPv6 ? "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" : "255.255.255.255")
            if records[name]?.addresses.contains(where: { $0.host == host && $0.mask == mask }) != true {
                records[name]?.addresses.append((host: host, mask: mask))
            }

            // 虚拟接口的目的地址通常是设备 peer。不同 VPN 对接口标志的设置不完全一致，
            // 只要系统提供了 IPv4/IPv6 目的地址就纳入候选，最终交给服务端口与 UDID 握手确认。
            if let destination = interface.ifa_dstaddr,
               destination.pointee.sa_family == address.pointee.sa_family,
               let peer = numericAddress(destination, interfaceName: name), peer != host,
               records[name]?.peers.contains(peer) != true {
                records[name]?.peers.append(peer)
            }
        }
        let interfaces = order.compactMap { records[$0] }
        guard includingRoutes, !interfaces.isEmpty else { return interfaces }
        let routes = TunnelHostRoutes.read(interfaceIndices: Set(interfaces.map(\.index)).subtracting([0]))
        return interfaces.map { interface in
            var interface = interface
            let ownAddresses = Set(interface.addresses.map(\.host))
            interface.carriesDefaultIPv4 = routes.defaults.contains(interface.index)
            interface.routedPeers = (routes.hosts[interface.index] ?? []).filter { !ownAddresses.contains($0) }
            return interface
        }
    }

    // MARK: - Numeric addresses

    /// getnameinfo retains Darwin's IPv6 zone. Add the known interface only if a
    /// link-local address is delivered without one; no DNS lookup is performed.
    private static func numericAddress(
        _ address: UnsafeMutablePointer<sockaddr>, interfaceName: String?
    ) -> String? {
        guard [sa_family_t(AF_INET), sa_family_t(AF_INET6)].contains(address.pointee.sa_family),
              let host = ipv4String(address) else { return nil }
        if address.pointee.sa_family == sa_family_t(AF_INET6),
           !host.contains("%"), let interfaceName,
           IPv6Address(host)?.isLinkLocal == true {
            return host + "%" + interfaceName
        }
        return host
    }


    private static func ipv4String(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = getnameinfo(
            address,
            socklen_t(address.pointee.sa_len),
            &host,
            socklen_t(host.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard result == 0 else { return nil }
        return String(cString: host)
    }

    private static func ipv4String(_ value: UInt32) -> String? {
        var address = in_addr(s_addr: value.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, UInt32(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    /// 只提供少量高概率端点兜底，避免对每个 VPN 网段做大范围扫描。
    private static func subnetCandidates(host: String, mask: String) -> [String] {
        guard let hostValue = ipv4Value(host),
              let maskValue = ipv4Value(mask),
              maskValue != 0xFFFFFFFF else { return [] }
        let base = hostValue & maskValue
        return [1, 2].compactMap { offset in
            ipv4String(base + UInt32(offset))
        }
    }

    private static func ipv4Value(_ host: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return address.s_addr.bigEndian
    }

}

/// Read-only host routes and IPv4 default-route evidence. iOS exposes NET_RT_DUMP2 in <sys/socket.h>, but
/// omits <net/route.h>; the RTM_GET2 field offsets below follow Darwin's rt_msghdr2 ABI.
enum TunnelHostRoutes {
    private static let headerSize = 92
    private static let routeMessageVersion: UInt8 = 5
    private static let routeGet2: UInt8 = 0x14
    private static let routeUp: UInt32 = 0x1
    private static let hostRoute: UInt32 = 0x4
    // REJECT, LLINFO, BLACKHOLE, WASCLONED, LOCAL/BROADCAST/MULTICAST, CONDEMNED, DEAD.
    private static let ignoredFlags: UInt32 = 0x8 | 0x400 | 0x1000 | 0x20000 | 0xE00000 | 0x2000000 | 0x20000000
    private static let destinationAddress: UInt32 = 1
    private static let gatewayAddress: UInt32 = 1 << 1
    private static let netmaskAddress: UInt32 = 1 << 2

    struct Snapshot {
        var hosts: [UInt32: [String]] = [:]
        var defaults: Set<UInt32> = []
    }

    static func read(interfaceIndices: Set<UInt32>) -> Snapshot {
        guard !interfaceIndices.isEmpty else { return Snapshot() }
        var combined = read(family: AF_INET, interfaceIndices: interfaceIndices)
        for (index, addresses) in read(family: AF_INET6, interfaceIndices: interfaceIndices).hosts {
            combined.hosts[index] = Array(Set(combined.hosts[index, default: []] + addresses)).sorted()
        }
        return combined
    }

    private static func read(family: Int32, interfaceIndices: Set<UInt32>) -> Snapshot {
        var mib = [CTL_NET, PF_ROUTE, 0, family, NET_RT_DUMP2, 0]
        for _ in 0..<2 {
            var length = 0
            guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0,
                  (headerSize...1_048_576).contains(length) else { return Snapshot() }
            var snapshot = Data(count: length)
            let result = snapshot.withUnsafeMutableBytes {
                sysctl(&mib, u_int(mib.count), $0.baseAddress, &length, nil, 0)
            }
            if result == 0 {
                guard (0...snapshot.count).contains(length) else { return Snapshot() }
                return snapshot.withUnsafeBytes {
                    snapshotRoutes(UnsafeRawBufferPointer(rebasing: $0[..<length]), interfaceIndices: interfaceIndices)
                }
            }
            guard errno == ENOMEM else { return Snapshot() }
        }
        return Snapshot()
    }

    static func parse(_ bytes: UnsafeRawBufferPointer, interfaceIndices: Set<UInt32>) -> [UInt32: [String]] {
        snapshotRoutes(bytes, interfaceIndices: interfaceIndices).hosts
    }

    static func snapshotRoutes(_ bytes: UnsafeRawBufferPointer, interfaceIndices: Set<UInt32>) -> Snapshot {
        var routes: [UInt32: Set<String>] = [:]
        var coverage: [UInt32: UInt8] = [:]
        var complete = true
        var cursor = 0
        while bytes.count - cursor >= 4 {
            let size = Int(bytes.loadUnaligned(fromByteOffset: cursor, as: UInt16.self))
            guard size >= 4, size <= bytes.count - cursor else { complete = false; break }
            let start = cursor
            cursor += size
            guard size >= headerSize + 8, bytes[start + 2] == routeMessageVersion,
                  bytes[start + 3] == routeGet2 else { continue }
            let index = UInt32(bytes.loadUnaligned(fromByteOffset: start + 4, as: UInt16.self))
            guard interfaceIndices.contains(index) else { continue }
            let flags = bytes.loadUnaligned(fromByteOffset: start + 8, as: UInt32.self)
            let addresses = bytes.loadUnaligned(fromByteOffset: start + 12, as: UInt32.self)
            guard flags & routeUp != 0, flags & ignoredFlags == 0,
                  addresses & destinationAddress != 0 else { continue }
            let destination = start + headerSize
            let addressLength = Int(bytes[destination])
            guard addressLength >= 8, addressLength <= cursor - destination else { continue }
            let family = Int32(bytes[destination + 1])
            let addressOffset: Int
            let addressSize: Int
            switch family {
            case AF_INET: addressOffset = 4; addressSize = 4
            case AF_INET6: addressOffset = 8; addressSize = 16
            default: continue
            }
            // Do not add default or split-default routes to peer candidates.
            // Scoped routes only apply when explicitly selecting an interface.
            if family == AF_INET, flags & (hostRoute | 0x01000000) == 0,
               let half = defaultIPv4Coverage(bytes, destination: destination, end: cursor, addresses: addresses) {
                coverage[index, default: 0] |= half
            }
            guard addressLength >= addressOffset + addressSize,
                  flags & hostRoute != 0 || hasHostMask(bytes, after: destination, end: cursor,
                    addresses: addresses, addressOffset: addressOffset, addressSize: addressSize)
            else { continue }
            let raw = Array(bytes[(destination + addressOffset)..<(destination + addressOffset + addressSize)])
            let address: String?
            if family == AF_INET {
                address = raw.map(String.init).joined(separator: ".")
            } else {
                let scope = addressLength >= 28
                    ? bytes.loadUnaligned(fromByteOffset: destination + 24, as: UInt32.self) : 0
                address = ipv6Host(raw, scope: scope, interfaceIndex: index)
            }
            if let address { routes[index, default: []].insert(address) }
        }
        let defaults = complete && cursor == bytes.count ? Set(coverage.compactMap { $0.value == 3 ? $0.key : nil }) : []
        return Snapshot(hosts: routes.mapValues { $0.sorted() }, defaults: defaults)
    }

    // Darwin may encode a /0 mask with sa_len=0. Compact masks omit trailing zeros.
    // Require either a default route or both matching /1s on the same interface.
    private static func defaultIPv4Coverage(
        _ bytes: UnsafeRawBufferPointer, destination: Int, end: Int, addresses: UInt32
    ) -> UInt8? {
        guard addresses & netmaskAddress != 0, bytes[destination] >= 8,
              bytes[(destination + 5)...(destination + 7)].allSatisfy({ $0 == 0 }) else { return nil }
        let first = bytes[destination + 4]
        guard first == 0 || first == 128 else { return nil }
        var offset = destination + alignedLength(bytes[destination])
        if addresses & gatewayAddress != 0 {
            guard offset < end, bytes[offset] >= 2 else { return nil }
            offset += alignedLength(bytes[offset])
        }
        guard offset < end, alignedLength(bytes[offset]) <= end - offset else { return nil }
        let length = Int(bytes[offset])
        if length == 0 { return first == 0 ? 3 : nil }
        guard (5...16).contains(length), bytes[offset + 1] == 0 || bytes[offset + 1] == UInt8(AF_INET),
              bytes[(offset + 5)..<(offset + min(length, 8))].allSatisfy({ $0 == 0 }) else { return nil }
        switch (first, bytes[offset + 4]) {
        case (0, 0): return 3
        case (0, 128): return 1
        case (128, 128): return 2
        default: return nil
        }
    }

    /// Darwin routing sockaddrs are four-byte aligned. Compact masks must contain
    /// the complete IPv4 /32 or IPv6 /128 bytes at their family-specific offset.
    private static func hasHostMask(
        _ bytes: UnsafeRawBufferPointer, after destination: Int, end: Int, addresses: UInt32,
        addressOffset: Int, addressSize: Int
    ) -> Bool {
        guard addresses & netmaskAddress != 0 else { return false }
        var mask = destination + alignedLength(bytes[destination])
        if addresses & gatewayAddress != 0 {
            guard mask < end else { return false }
            mask += alignedLength(bytes[mask])
        }
        let requiredLength = addressOffset + addressSize
        guard end - mask >= requiredLength, Int(bytes[mask]) >= requiredLength,
              Int(bytes[mask]) <= end - mask else { return false }
        return bytes[(mask + addressOffset)..<(mask + requiredLength)].allSatisfy { $0 == 255 }
    }

    private static func ipv6Host(_ raw: [UInt8], scope: UInt32, interfaceIndex: UInt32) -> String? {
        guard raw.count == 16 else { return nil }
        var normalized = raw
        let isLinkLocal = raw[0] == 0xfe && raw[1] & 0xc0 == 0x80
        // Darwin routing snapshots can embed the scope in bytes 2/3 (KAME).
        let embeddedScope = UInt32(raw[2]) << 8 | UInt32(raw[3])
        if isLinkLocal { normalized[2] = 0; normalized[3] = 0 }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let converted = normalized.withUnsafeBytes {
            inet_ntop(AF_INET6, $0.baseAddress, &buffer, socklen_t(buffer.count)) != nil
        }
        guard converted else { return nil }
        let host = String(cString: buffer)
        if isLinkLocal {
            let zone = scope != 0 ? scope : embeddedScope != 0 ? embeddedScope : interfaceIndex
            guard zone != 0 else { return nil }
            return host + "%" + String(zone)
        }
        return host
    }

    private static func alignedLength(_ length: UInt8) -> Int {
        max(4, (Int(length) + 3) & ~3)
    }
}
