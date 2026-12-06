import Darwin
import Foundation
@preconcurrency import Minimuxer
import Network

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
        await !availableInterfaces(.wifi).isEmpty
    }

    static func hasUsableCellular() async -> Bool {
        await !availableInterfaces(.cellular).isEmpty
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
        var peer: String?
        var routedPeers: [String] = []
    }

    /// 是否存在可用的隧道接口。
    /// 判据：系统当前存在已启用且带 IPv4 的 `utun*` 接口；不按隧道用途或提供方筛选。
    /// 是否能连到设备由后续服务端口探测及配对握手决定。
    static var isInterfacePresent: Bool {
        records().contains { !$0.addresses.isEmpty }
    }

    /// 当前所有活动 utun 的接口名、本机 IPv4、子网掩码和点对点对端。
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
        let tunnelStatus = route.isEmpty ? "未检测到接口" : "已检测到接口"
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
            return "\(record.name)(IPv4 \(record.addresses.count)，\(peer))"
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

    /// 返回某个候选地址对应的隧道接口，供路由日志定位地址来自哪条 utun。
    static func interfaceName(for candidate: String) -> String? {
        records(includingRoutes: true).first { record in
            record.peer == candidate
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
            guard value != "0.0.0.0",
                  value != "255.255.255.255",
                  value.hasPrefix("127.") == false,
                  value.hasPrefix("224.") == false,
                  value.hasPrefix("239.") == false,
                  // 198.18.0.0/15 是 IANA 基准测试保留段，也是 Clash / sing-box / Surge
                  // 等代理 App 默认的 fake-ip 网段：这些地址指向代理本机而不是 iOS 设备。
                  // 把它当设备候选会让通道选到 198.18.0.1/198.18.0.2，随后 RSD/Lockdown
                  // 握手必然 ConnectionReset；真实设备 IP 不会是这段保留地址。
                  value.hasPrefix("198.18.") == false,
                  value.hasPrefix("198.19.") == false,
                  candidates.contains(value) == false else { return }
            candidates.append(value)
        }

        // 明确公布的隧道对端优先。这里不检查 VPN 名称、私有 IP 段或实现品牌。
        for record in all {
            add(record.peer)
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

    private static func records(includingRoutes: Bool = false) -> [InterfaceRecord] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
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
                  address.pointee.sa_family == sa_family_t(AF_INET),
                  let host = ipv4String(address) else { continue }

            if records[name] == nil {
                records[name] = InterfaceRecord(name: name, index: name.withCString { if_nametoindex($0) })
                order.append(name)
            }
            let mask = interface.ifa_netmask.flatMap { ipv4String($0) } ?? "255.255.255.255"
            records[name]?.addresses.append((host: host, mask: mask))

            // 虚拟接口的目的地址通常是设备 peer。不同 VPN 对接口标志的设置不完全一致，
            // 只要系统提供了 IPv4 目的地址就纳入候选，最终交给服务端口与 UDID 握手确认。
            if let destination = interface.ifa_dstaddr,
               destination.pointee.sa_family == sa_family_t(AF_INET),
               let peer = ipv4String(destination),
               peer != host {
                records[name]?.peer = peer
            }
        }
        let interfaces = order.compactMap { records[$0] }
        guard includingRoutes, !interfaces.isEmpty else { return interfaces }
        let routes = TunnelHostRoutes.read(interfaceIndices: Set(interfaces.map(\.index)).subtracting([0]))
        return interfaces.map { interface in
            var interface = interface
            let ownAddresses = Set(interface.addresses.map(\.host))
            interface.routedPeers = (routes[interface.index] ?? []).filter { !ownAddresses.contains($0) }
            return interface
        }
    }

    // MARK: - IPv4 helpers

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

/// Read-only IPv4 host routes. iOS exposes NET_RT_DUMP2 in <sys/socket.h>, but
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

    static func read(interfaceIndices: Set<UInt32>) -> [UInt32: [String]] {
        guard !interfaceIndices.isEmpty else { return [:] }
        var mib = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP2, 0]
        for _ in 0..<2 {
            var length = 0
            guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0,
                  (headerSize...1_048_576).contains(length) else { return [:] }
            var snapshot = Data(count: length)
            let result = snapshot.withUnsafeMutableBytes {
                sysctl(&mib, u_int(mib.count), $0.baseAddress, &length, nil, 0)
            }
            if result == 0 {
                guard (0...snapshot.count).contains(length) else { return [:] }
                return snapshot.withUnsafeBytes {
                    parse(UnsafeRawBufferPointer(rebasing: $0[..<length]), interfaceIndices: interfaceIndices)
                }
            }
            guard errno == ENOMEM else { return [:] }
        }
        return [:]
    }

    static func parse(_ bytes: UnsafeRawBufferPointer, interfaceIndices: Set<UInt32>) -> [UInt32: [String]] {
        var routes: [UInt32: Set<String>] = [:]
        var cursor = 0
        while bytes.count - cursor >= 4 {
            let size = Int(bytes.loadUnaligned(fromByteOffset: cursor, as: UInt16.self))
            guard size >= 4, size <= bytes.count - cursor else { break }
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
            guard addressLength >= 8, addressLength <= cursor - destination,
                  bytes[destination + 1] == UInt8(AF_INET),
                  flags & hostRoute != 0 || hasHostMask(bytes, after: destination, end: cursor, addresses: addresses)
            else { continue }
            let address = bytes[(destination + 4)..<(destination + 8)].map(String.init).joined(separator: ".")
            routes[index, default: []].insert(address)
        }
        return routes.mapValues { $0.sorted() }
    }

    /// Darwin routing sockaddrs are four-byte aligned. A /32 route may use a
    /// compact netmask sockaddr; the four IPv4 bytes still start at offset four.
    private static func hasHostMask(
        _ bytes: UnsafeRawBufferPointer, after destination: Int, end: Int, addresses: UInt32
    ) -> Bool {
        guard addresses & netmaskAddress != 0 else { return false }
        var mask = destination + alignedLength(bytes[destination])
        if addresses & gatewayAddress != 0 {
            guard mask < end else { return false }
            mask += alignedLength(bytes[mask])
        }
        guard end - mask >= 8, bytes[mask] >= 8, Int(bytes[mask]) <= end - mask else { return false }
        return bytes[(mask + 4)..<(mask + 8)].allSatisfy { $0 == 255 }
    }

    private static func alignedLength(_ length: UInt8) -> Int {
        max(4, (Int(length) + 3) & ~3)
    }
}
