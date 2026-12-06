import Foundation
import UserNotifications
/// 配对码的**通知回退路径**。
///
/// 什么时候会用到它：
/// - 签名环节把 `PlugIns/SealLiveActivity.appex` 剥掉了（显式描述文件就是这样，
///   见 SideInstaller 的 `sign_with_all_certs.sh`：非通配符 profile 下它直接
///   `rm -rf PlugIns`）；
/// - 用户在系统设置里关掉了 Seal 的「实时活动」。
///
/// 两种情况下灵动岛都不会出现，但配对码仍然需要能浮在「设置」上方 ——
/// 通知横幅做到这一点，而且不额外消耗 App ID。
///
/// ⚠️ 代价：**会弹系统的通知授权框**（首次配对时）。若同一安装里灵动岛可用，
/// 就**不应该**再去请求通知权限 —— 否则用户会看到一个本该没有的权限框。
/// 只有 Live Activity 预创建失败，或系统在出码前回收活动时，才会请求通知权限。
enum PairingCodeNotification {

    /// 每次只保留一条配对通知，并能独立撤销迟到的投递。
    static let identifier = "seal.pairing.code"
    static let pendingOpenKey = "seal.pairing.notification.pendingOpen"
    @MainActor private static var activeRequestIdentifier: String? {
        get { UserDefaults.standard.string(forKey: "seal.pairing.notification.activeCode") }
        set { UserDefaults.standard.set(newValue, forKey: "seal.pairing.notification.activeCode") }
    }

    static func shouldOpenPairing(requestIdentifier: String) -> Bool {
        if requestIdentifier == identifier { return true }
        guard requestIdentifier.hasPrefix(identifier + ".") else { return false }
        return UUID(uuidString: String(requestIdentifier.dropFirst(identifier.count + 1))) != nil
    }

    /// 只保存一次性路由。通知 delegate 可能仍处在 UIKit 场景恢复事务中，
    /// 因此由前台视图稍后消费，不能在 delegate 回调里直接发 UI 通知。
    static func recordPairingScreenTap() {
        UserDefaults.standard.set(true, forKey: pendingOpenKey)
    }

    static var hasPendingPairingScreenRequest: Bool {
        UserDefaults.standard.bool(forKey: pendingOpenKey)
    }

    static func consumePairingScreenRequest() -> Bool {
        guard UserDefaults.standard.bool(forKey: pendingOpenKey) else { return false }
        UserDefaults.standard.removeObject(forKey: pendingOpenKey)
        return true
    }

    /// 请求通知权限。只在确定要走通知路径时调用。
    static func requestAuthorizationIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        @unknown default:
            return false
        }
    }

    /// 把配对码作为横幅推出，替换掉同 identifier 的上一条。
    @MainActor
    static func present(code: String) async {
        clear()
        let requestIdentifier = identifier + "." + UUID().uuidString
        activeRequestIdentifier = requestIdentifier
        let content = UNMutableNotificationContent()
        content.title = "配对码 \(code)"
        content.body = "在系统设置中核对此配对码"
        let center = UNUserNotificationCenter.current()
        try? await center.add(UNNotificationRequest(identifier: requestIdentifier, content: content, trigger: nil))
        // clear() can run before the notification daemon finishes adding this request.
        if activeRequestIdentifier != requestIdentifier { remove([requestIdentifier]) }
    }

    /// 流程结束时清掉残留通知（回到 App 前台时也该清）。
    @MainActor
    static func clear() {
        let identifiers = [identifier, activeRequestIdentifier].compactMap { $0 }
        activeRequestIdentifier = nil
        remove(identifiers)
    }

    private static func remove(_ identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}
