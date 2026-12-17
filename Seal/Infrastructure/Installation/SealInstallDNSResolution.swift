import Foundation
import Darwin

/// A resolver observation is independent of the user's DNS profile selection.
/// Never use it as an installation gate. The system installer may use another path.
enum SealInstallDNSResolution: Equatable, Sendable {
    case loopback, virtualRange, nonLoopback, mixed, timeout
    case lookupFailed(Int32)

    var summary: String {
        switch self {
        case .loopback: "安装域名指向本机"
        case .virtualRange: "安装域名返回虚拟地址段"
        case .nonLoopback: "安装域名未指向本机"
        case .mixed: "安装域名同时返回本机和其他地址"
        case .timeout: "安装域名查询超时"
        case .lookupFailed: "未查到安装域名地址"
        }
    }

    var diagnostic: String {
        switch self {
        case .lookupFailed(let code): "\(summary)（getaddrinfo=\(code)）"
        case .virtualRange: "\(summary)（198.18.0.0/15）"
        default: summary
        }
    }

    var guidance: String {
        switch self {
        case .loopback:
            "当前查询结果正常。"
        case .virtualRange:
            "当前网络返回了 198.18 或 198.19 开头的地址。若使用 VPN，请将 install-loop.mjorb.eu.cc 排除在虚拟 DNS 之外，或暂时关闭 VPN 后重新检测。"
        case .mixed, .nonLoopback:
            "当前网络未将安装域名完全指向本机。请检查 VPN 的 DNS 规则，或切换网络后重新检测。"
        case .timeout, .lookupFailed:
            "当前网络可能无法访问 DNS 服务。请切换网络后重新检测。"
        }
    }

    static func classify(ipv4: UInt32) -> Self {
        if ipv4 >> 24 == 127 { return .loopback }
        // Some VPNs use the benchmarking range for synthetic DNS responses.
        if ipv4 & 0xfffe0000 == 0xc6120000 { return .virtualRange }
        return .nonLoopback
    }

    static func combined(_ results: [Self]) -> Self {
        guard !results.isEmpty else { return .lookupFailed(EAI_NONAME) }
        if results.allSatisfy({ $0 == .loopback }) { return .loopback }
        if results.contains(.loopback) { return .mixed }
        return results.contains(.virtualRange) ? .virtualRange : .nonLoopback
    }

    static func lookup(_ host: String) -> Self {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(host, nil, &hints, &result)
        guard code == 0, let first = result else { return .lookupFailed(code) }
        defer { freeaddrinfo(first) }
        var values: [Self] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            guard let address = current.pointee.ai_addr else { return .lookupFailed(EAI_FAIL) }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                values.append(classify(ipv4: ip))
            case AF_INET6:
                let local = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { bytes in
                        bytes.last == 1 && bytes.dropLast().allSatisfy { $0 == 0 }
                    }
                }
                values.append(local ? .loopback : .nonLoopback)
            default: return .lookupFailed(EAI_FAMILY)
            }
            node = current.pointee.ai_next
        }
        return combined(values)
    }
}
