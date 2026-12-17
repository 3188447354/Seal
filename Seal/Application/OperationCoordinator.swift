import Foundation

extension Notification.Name {
    static let sealDeviceSessionWriterReleased = Notification.Name("SealDeviceSessionWriterReleased")
    static let sealInstalledRecordRecoveryRequested = Notification.Name("SealInstalledRecordRecoveryRequested")
    static let sealLocalOTADeliveryFinished = Notification.Name("SealLocalOTADeliveryFinished")
}

@MainActor
final class OperationCoordinator {
    enum Kind: String, Equatable, Hashable, Sendable {
        case importing
        case updatingApp
        case signing
        case installing
        case renewing
        case managingCertificate
        case managingAccount
        case maintainingStorage
        case resettingPairing
        case scanningDeviceInventory
        case managingDeviceProfiles
        case enablingJIT
        case simulatingLocation

        var title: String {
            switch self {
            case .importing: return "正在导入"
            case .updatingApp: return "正在更新应用资料"
            case .signing: return "正在签名"
            case .installing: return "正在安装"
            case .renewing: return "正在续签"
            case .managingCertificate: return "正在管理证书"
            case .managingAccount: return "正在管理 Apple ID"
            case .maintainingStorage: return "正在维护存储"
            case .resettingPairing: return "正在更新配对"
            case .scanningDeviceInventory: return "正在读取设备清单"
            case .managingDeviceProfiles: return "正在维护设备描述文件"
            case .enablingJIT: return "正在启用 JIT"
            case .simulatingLocation: return "正在发送定位请求"
            }
        }
    }

    struct Lease: Equatable, Sendable {
        fileprivate let id: UUID
        let kind: Kind
        let appID: UUID?
        let accountID: UUID?

        static func uncoordinated(_ kind: Kind, appID: UUID?, accountID: UUID?) -> Lease {
            Lease(id: UUID(), kind: kind, appID: appID, accountID: accountID)
        }
    }

    struct NativeDeviceCallLease: Equatable, Sendable {
        fileprivate let id: UUID
    }

    private(set) var activeLeases: [Lease] = []
    private var activeNativeDeviceCallIDs = Set<UUID>()
    var onLeaseReleased: (() -> Void)?
    var onLeasesChanged: (() -> Void)?
    var onSignedAppIDsChanged: ((UUID) -> Void)?
    private var pendingSignedAccounts = Set<UUID>()

    /// Compatibility view for existing status copy. Coordination decisions must use
    /// `hasConflict(for:appID:)` so an unrelated operation cannot appear globally busy.
    var activeLease: Lease? { activeLeases.first }

    var hasActiveLease: Bool { activeLeases.isEmpty == false }

    /// A deferred refresh may need both a fresh device list and a local record
    /// update. Wait for the last blocker to release before replaying it.
    var shouldDeferInstalledAppRefresh: Bool {
        hasDeviceSessionConflict
            || hasConflict(for: .scanningDeviceInventory)
            || hasConflict(for: .maintainingStorage)
    }

    /// Work that may continue while Seal is in the background and therefore needs
    /// the app's scoped audio keep-alive.
    var hasActiveBackgroundKeepAliveWork: Bool {
        activeLeases.contains { lease in
            switch lease.kind {
            case .updatingApp, .signing, .installing, .renewing:
                return true
            case .importing, .managingCertificate, .managingAccount, .maintainingStorage,
                 .resettingPairing, .scanningDeviceInventory, .managingDeviceProfiles, .enablingJIT, .simulatingLocation:
                return false
            }
        }
    }

    func begin(_ kind: Kind, appID: UUID? = nil, accountID: UUID? = nil) -> Lease? {
        guard kind != .resettingPairing || activeNativeDeviceCallIDs.isEmpty else { return nil }
        guard hasConflict(for: kind, appID: appID, accountID: accountID) == false else { return nil }
        let lease = Lease(id: UUID(), kind: kind, appID: appID, accountID: accountID)
        activeLeases.append(lease)
        onLeasesChanged?()
        return lease
    }

    func end(_ lease: Lease) {
        removeLease(id: lease.id)
    }

    /// 用户主动取消后强制释放指定类型的租约。
    /// 原生调用可能无法立即中断，但用户已经放弃；继续占着租约只会让下一个
    /// 操作静默等待，所以在协作取消的宽限期过后兜底清掉。
    func forceRelease(kinds: Set<Kind>) {
        let targets = activeLeases.filter { kinds.contains($0.kind) }
        for lease in targets {
            removeLease(id: lease.id)
        }
    }

    /// Track only the non-cancellable native call. It must not inherit an unrelated app's
    /// transaction lease; pairing reset waits for the actual FFI call to return.
    func acquireNativeDeviceSessionLease(waitTimeout: TimeInterval = 0) async -> NativeDeviceCallLease? {
        let deadline = waitTimeout.isFinite ? Date().addingTimeInterval(waitTimeout) : nil
        while activeLeases.contains(where: { $0.kind == .resettingPairing }) {
            guard waitTimeout > 0, Task.isCancelled == false else { return nil }
            if let deadline, Date() >= deadline { return nil }
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return nil
            }
        }
        guard Task.isCancelled == false else { return nil }
        let lease = NativeDeviceCallLease(id: UUID())
        activeNativeDeviceCallIDs.insert(lease.id)
        return lease
    }

    func releaseDeviceSessionLeaseAfterNativeCall(_ lease: NativeDeviceCallLease) {
        activeNativeDeviceCallIDs.remove(lease.id)
        if activeNativeDeviceCallIDs.isEmpty { onLeasesChanged?() }
    }

    func hasConflict(for kind: Kind, appID: UUID? = nil, accountID: UUID? = nil) -> Bool {
        activeLeases.contains { active in
            Self.conflicts(active, with: kind, appID: appID, accountID: accountID)
        }
    }

    func blockingLease(for kind: Kind, appID: UUID? = nil, accountID: UUID? = nil) -> Lease? {
        activeLeases.first {
            Self.conflicts($0, with: kind, appID: appID, accountID: accountID)
        }
    }

    var hasActiveDeviceWork: Bool {
        !activeNativeDeviceCallIDs.isEmpty || activeLeases.contains { lease in
            switch lease.kind {
            case .signing, .installing, .renewing, .resettingPairing, .scanningDeviceInventory,
                 .managingDeviceProfiles, .enablingJIT, .simulatingLocation:
                return true
            case .importing, .updatingApp, .managingCertificate, .managingAccount, .maintainingStorage:
                return false
            }
        }
    }

    /// Only operations that can replace or remove an installed app defer presence reconciliation.
    /// Pairing and profile maintenance do not change the app list; local inventory stays usable.
    var hasDeviceSessionConflict: Bool {
        activeLeases.contains { lease in
            switch lease.kind {
            case .signing, .installing, .renewing, .enablingJIT, .simulatingLocation:
                return true
            case .resettingPairing, .scanningDeviceInventory, .managingDeviceProfiles,
                 .importing, .updatingApp, .managingAccount, .managingCertificate, .maintainingStorage:
                return false
            }
        }
    }

    /// 异步等冲突操作结束；前台请求默认不设截止时间，可由所属任务取消。
    func beginWaiting(
        _ kind: Kind,
        appID: UUID? = nil,
        accountID: UUID? = nil,
        timeout: TimeInterval? = nil,
        stopWaitingWhenBlockedBy blockingKind: Kind? = nil
    ) async -> Lease? {
        let deadline = timeout.flatMap { $0.isFinite ? Date().addingTimeInterval($0) : nil }
        while true {
            guard Task.isCancelled == false else { return nil }
            if let deadline, Date() >= deadline { return nil }
            if let lease = begin(kind, appID: appID, accountID: accountID) {
                return lease
            }
            if let blockingKind, activeLeases.contains(where: {
                $0.kind == blockingKind && Self.conflicts($0, with: kind, appID: appID, accountID: accountID)
            }) { return nil }
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return nil
            }
        }
        return nil
    }

    func conflictFailure(requested: Kind) -> ImportFailure {
        if blockingLease(for: requested)?.kind == .enablingJIT {
            return ImportFailure(
                title: "JIT 仍在占用设备连接",
                reason: "上一轮调试尚未结束。",
                recovery: "等调试结束后再试。若一直没有恢复，退出并重新打开 Seal。",
                code: "SEAL-OP-001"
            )
        }
        let activeTitle = blockingLease(for: requested)?.kind.title ?? "其他操作"
        return ImportFailure(
            title: "暂时无法执行",
            reason: "\(activeTitle)，为避免签名、证书或文件状态互相覆盖，当前操作已阻止。",
            recovery: "等待当前操作完成后重试",
            code: "SEAL-OP-001"
        )
    }

    func didSignApp(accountID: UUID) {
        pendingSignedAccounts.insert(accountID)
        flushSignedAccounts()
    }

    // A batch renewal can commit several IPAs for the same account.
    private func flushSignedAccounts() {
        guard !pendingSignedAccounts.isEmpty else { return }
        let ready = pendingSignedAccounts.filter { id in
            !activeLeases.contains { lease in
                switch lease.kind {
                case .signing, .renewing, .managingAccount, .managingCertificate:
                    return lease.accountID == nil || lease.accountID == id
                default:
                    return false
                }
            }
        }
        pendingSignedAccounts.subtract(ready)
        for id in ready { onSignedAppIDsChanged?(id) }
    }

    private func removeLease(id: UUID) {
        let previousCount = activeLeases.count
        let releasedKind = activeLeases.first(where: { $0.id == id })?.kind
        activeLeases.removeAll { $0.id == id }
        if activeLeases.count != previousCount {
            onLeasesChanged?()
            onLeaseReleased?()
            flushSignedAccounts()
            if let releasedKind {
                switch releasedKind {
                case .signing, .installing, .renewing, .resettingPairing, .managingDeviceProfiles, .enablingJIT:
                    NotificationCenter.default.post(name: .sealDeviceSessionWriterReleased, object: nil)
                case .importing, .updatingApp, .managingCertificate, .managingAccount,
                     .maintainingStorage, .scanningDeviceInventory, .simulatingLocation:
                    break
                }
            }
        }
    }

    private static func conflicts(
        _ active: Lease,
        with requestedKind: Kind,
        appID requestedAppID: UUID?,
        accountID requestedAccountID: UUID?
    ) -> Bool {
        let activeKind = active.kind
        let deviceWork: Set<Kind> = [.signing, .installing, .renewing, .enablingJIT, .simulatingLocation]
        let profileWork: Set<Kind> = [.managingDeviceProfiles]
        let inventoryWork: Set<Kind> = [.scanningDeviceInventory]

        // The read-only inventory lease covers one native call, not a user transaction.
        // Shared profile calls have their own native-call gate, so background inventory must
        // never reject a signing, install, or renewal action at its entry point.
        if inventoryWork.contains(activeKind), inventoryWork.contains(requestedKind) {
            return true
        }
        let accountWork: Set<Kind> = [.managingAccount, .managingCertificate]

        if deviceWork.contains(activeKind), deviceWork.contains(requestedKind) {
            return appScopesConflict(active.appID, requestedAppID)
        }
        if profileWork.contains(activeKind), profileWork.contains(requestedKind) {
            return true
        }

        if activeKind == .resettingPairing || requestedKind == .resettingPairing {
            if activeKind == .resettingPairing, requestedKind == .resettingPairing { return true }
            let otherKind = activeKind == .resettingPairing ? requestedKind : activeKind
            return deviceWork.contains(otherKind)
                || profileWork.contains(otherKind)
                || inventoryWork.contains(otherKind)
        }

        if accountWork.contains(activeKind), accountWork.contains(requestedKind) {
            return scopesConflict(active.accountID, requestedAccountID)
        }

        if accountWork.contains(activeKind), deviceWork.contains(requestedKind) {
            return scopesConflict(active.accountID, requestedAccountID)
        }
        if deviceWork.contains(activeKind), accountWork.contains(requestedKind) {
            return scopesConflict(active.accountID, requestedAccountID)
        }

        if activeKind == .maintainingStorage || requestedKind == .maintainingStorage {
            let storageSensitive: Set<Kind> = [
                .importing, .updatingApp, .signing, .installing, .renewing, .maintainingStorage
            ]
            return storageSensitive.contains(activeKind) && storageSensitive.contains(requestedKind)
        }

        if activeKind == .importing, requestedKind == .importing { return true }

        if activeKind == .updatingApp || requestedKind == .updatingApp {
            let appScopedWork: Set<Kind> = [.updatingApp, .signing, .installing, .renewing]
            return appScopedWork.contains(activeKind)
                && appScopedWork.contains(requestedKind)
                && appScopesConflict(active.appID, requestedAppID)
        }

        return false
    }

    private static func scopesConflict(_ lhs: UUID?, _ rhs: UUID?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs == rhs
    }

    private static func appScopesConflict(_ lhs: UUID?, _ rhs: UUID?) -> Bool {
        guard let lhs, let rhs else { return true }
        return lhs == rhs
    }
}
