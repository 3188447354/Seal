import Foundation
import Minimuxer

protocol VPNOnDemandActivating: Sendable {
    /// Release only services owned by this process. Never disconnect a system VPN here.
    func releaseLocalService() async
    func probeTunnel() async -> Bool
    /// For an operation that needs the route now. The default keeps test and
    /// alternate activators source-compatible; Seal's router overrides it for
    /// the enterprise-only packet tunnel.
    func ensureTunnel() async -> Bool
    /// 主动请求隧道实现**重新连接**。`ensureTunnel()` 在「接口在位」时只等待、
    /// 不跳 App（避免来回弹），但网络切换后常见的失败恰恰是「接口还在、数据面已死」，
    /// 等多久都不会自己恢复 —— 这种僵尸隧道只能由 VPN App 自己重连。
    func reconnectTunnel() async -> Bool
    /// 返回当前隧道上可达的设备地址。候选覆盖所有系统可见的隧道对端及接口 IP，
    /// 不限定 VPN App 名称；最终设备身份由 Minimuxer 配对和 UDID 握手核验。
    func reachableDeviceHost() async -> String?
    func reachableDeviceHosts() async -> [String]
    func reachableDeviceHosts(port: UInt16) async -> [String]
}

extension VPNOnDemandActivating {
    func releaseLocalService() async {}

    func reachableDeviceHosts(port: UInt16) async -> [String] {
        await reachableDeviceHosts()
    }

    func ensureTunnel() async -> Bool {
        await probeTunnel()
    }

    func reconnectTunnel() async -> Bool {
        await ensureTunnel()
    }

    func reachableDeviceHost() async -> String? { nil }

    func reachableDeviceHosts() async -> [String] {
        if let host = await reachableDeviceHost() { return [host] }
        return []
    }
}

struct LocalDevVPNOnDemandActivator: VPNOnDemandActivating {
    // 探测系统可见的设备隧道端点。是否能用于设备连接由真实配对服务端口和后续
    // UDID 握手判定；这里不按隧道提供方、VPN 品牌或地址段预先排除。
    // 签名身份需要启动哪类隧道由 SealVPNOnDemandActivator 处理。

    func probeTunnel() async -> Bool {
        await reachableDeviceHost() != nil
    }

    /// 对系统当前活动 utun 的全部候选 IP 并行探测，不按 VPN App 名称或地址前缀限制；
    /// 只探测当前配对模式实际使用的服务端口。TCP 端口必须与后续 Minimuxer
    /// 握手端口一致，否则普通 VPN 主机上的其他开放端口会造成错误选路。
    func reachableDeviceHost() async -> String? {
        await reachableDeviceHosts().first
    }

    func reachableDeviceHosts() async -> [String] {
        // 没有可用的隧道接口时，TCP 探测必然失败：先短路，省掉无谓连接。
        guard DeviceTunnelLink.isInterfacePresent else { return [] }
        return await Self.reachableHosts(DeviceTunnelLink.deviceHostCandidates())
    }

    func reachableDeviceHosts(port: UInt16) async -> [String] {
        guard DeviceTunnelLink.isInterfacePresent else { return [] }
        return await Self.reachableHosts(DeviceTunnelLink.deviceHostCandidates(), port: port)
    }

    static func reachableHosts(_ hosts: [String], port: UInt16? = nil) async -> [String] {
        let servicePort = port ?? (Minimuxer.isRemotePairing ? Minimuxer.remotePairingPort : UInt16(62078))
        guard hosts.isEmpty == false else { return [] }
        // Use the same bounded BSD socket probe as Minimuxer readiness. The
        // local tunnel must remain testable while the default network is offline.
        let reachable = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask {
                    let result = await BlockingCall.run {
                        Minimuxer.testDeviceConnection(ifaddr: host, port: servicePort)
                    }
                    return (index, (try? result.get()) == true)
                }
            }
            var found = Set<Int>()
            for await (index, available) in group where available { found.insert(index) }
            return found
        }
        return hosts.indices.compactMap { reachable.contains($0) ? hosts[$0] : nil }
    }

    /// 等待设备回环隧道建立。**不强制拉起 LocalDevVPN**：
    /// 任何 VPN 只有在提供可达的设备对端地址时才能用于设备通道。
    ///
    /// ⚠️ 轮询窗口统一 12 秒（24 × 500ms）。网络切换后回环 VPN 常被系统杀掉，
    /// 冷启动 + 建立隧道可能超过 6 秒 ⇒ 统一给足 12 秒。
    func ensureTunnel() async -> Bool {
        if await probeTunnel() { return true }
        for _ in 0..<24 {
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return false
            }
            if await probeTunnel() { return true }
        }
        return false
    }

    /// 僵尸隧道恢复：没有指定的兼容 VPN 时无法替用户重连，只能重新探测并等待
    /// 用户在设备回环隧道客户端里重新连接。
    func reconnectTunnel() async -> Bool {
        await ensureTunnel()
    }

}
