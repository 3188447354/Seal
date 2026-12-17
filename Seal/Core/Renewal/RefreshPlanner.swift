import Foundation

struct RefreshPlanner: Sendable {
    /// 「没进本轮」的原因必须是可执行的引导，不能只说「跳过」。
    static let missingAccountReason = "没有可用于续签的 Apple 账号：请到「我的」添加并完成验证，或先为该应用指定账号"

    func makeQueue(
        apps: [AppRecord],
        fallbackAccountID: UUID? = nil,
        accounts: [AppleAccountRecord] = [],
        now: Date = Date(),
        includeSeal: Bool = true,
        /// 预测式窗口（秒）：非 nil 时只保留「窗口内会过期」的（后台自动续签用，
        /// 见 `PredictiveRenewalPolicy`）；nil = 不过滤（手动「续签全部」照旧全量）。
        predictiveWindow: TimeInterval? = nil
    ) -> [RefreshQueueItem] {
        apps
            .filter { Self.isCandidate($0) && (includeSeal || !$0.isSeal) }
            .filter { app in
                predictiveWindow.map {
                    PredictiveRenewalPolicy.needsBackgroundRenewal(app: app, now: now, window: $0)
                } ?? true
            }
            .sorted { lhs, rhs in
                priority(for: lhs, now: now) < priority(for: rhs, now: now)
            }
            .map { app -> RefreshQueueItem in
                // 与单项续签、`beginSigning` **共用同一份判据**（`RenewalAccountResolver`）：
                // 记录里的 `accountID` 可能是**悬空引用**（删过 Apple ID 再重新添加之后），
                // 旧写法 `app.accountID ?? fallbackAccountID` 会把它原样带进队列 ⇒
                // 批量续签里这个应用必然失败。旧实现还**只给 `isSeal` 开了同 Team 匹配的口子**，
                // 而判据与风险对所有应用完全相同。
                let resolution = RenewalAccountResolver.resolve(
                    recordedAccountID: app.accountID,
                    recordedTeamID: app.effectiveSigningTeamID,
                    accounts: accounts,
                    fallbackAccountID: fallbackAccountID
                )
                guard case .resolved(let accountID) = resolution else {
                    // 关键：**不要静默丢弃**。旧实现在这里 `return nil`，
                    // 于是「批量续签完成」看起来一切正常，实际有应用根本没被处理，
                    // 用户既看不到它、也不知道为什么。改为显式 requiresAction，
                    // 让它在队列与结果计数里都留下痕迹。
                    // ⚠️ 原因必须**分情况**：几种「没账号」的下一步动作完全不同，
                    // 共用一个文案等于没说。
                    return RefreshQueueItem(
                        appID: app.id,
                        accountID: nil,
                        state: .requiresAction,
                        requiresActionReason: Self.reason(for: resolution, hasAddedAccounts: !accounts.isEmpty)
                    )
                }
                return RefreshQueueItem(appID: app.id, accountID: accountID)
            }
    }

    /// nil selects the full eligible queue. An empty or stale selection must never expand.
    static func cellularCandidates(_ apps: [AppRecord], appIDs: [UUID]?) -> [AppRecord] {
        let selected = appIDs.map { Set($0) }
        return apps.filter { (selected?.contains($0.id) ?? true) && isCandidate($0) }
            .sorted { !$0.isSeal && $1.isSeal }
    }

    /// Keep mixed batches intact. A single Seal can present certificate recovery in the app.
    static func soleSealForCellularRenewal(_ apps: [AppRecord], appIDs: [UUID]?) -> AppRecord? {
        let candidates = cellularCandidates(apps, appIDs: appIDs)
        guard candidates.count == 1, let only = candidates.first, only.isSeal else { return nil }
        return only
    }

    static func isCandidate(_ app: AppRecord) -> Bool {
        guard app.belongsInInstalledList, !app.usesImportedSigningCertificate,
              app.isSealManagedRenewalCandidate else { return false }
        // 恢复记录可能已有预留路径和完整描述文件，但还没有原包。单项续签另行判断。
        // Seal 自身由正在运行的应用注册，不要求用户导入自己的 IPA。
        return app.isSeal || (!app.needsIPAImport && !app.ipaRelativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// `requiresAction` 的原因文案 —— **一种原因一条文案**，都要能直接照着做。
    static func reason(
        for resolution: RenewalAccountResolver.Resolution,
        hasAddedAccounts: Bool
    ) -> String {
        switch resolution {
        case .resolved:
            return missingAccountReason
        case .recordedAccountNeedsVerification:
            return "前往「我的」重新验证原签名账号，然后再续签。"
        case .recordedAccountMissing:
            return "前往「我的」添加原签名团队的 Apple ID，然后再续签。"
        case .noSelectableAccount:
            return hasAddedAccounts
                ? "前往「我的」重新验证 Apple ID，然后再续签。"
                : "前往「我的」添加 Apple ID，然后再续签。"
        }
    }

    /// 本轮不会执行、需要用户先处理的项。
    static func needsAction(in queue: [RefreshQueueItem]) -> [RefreshQueueItem] {
        queue.filter { $0.state == .requiresAction }
    }

    private func priority(for app: AppRecord, now: Date) -> Priority {
        let expiry = app.expiryDate ?? .distantPast
        let isUrgent = expiry.timeIntervalSince(now) < 86_400
        return Priority(
            group: app.isSeal ? 2 : (isUrgent ? 0 : 1),
            expiry: expiry,
            importedAt: app.importedAt
        )
    }
}

private struct Priority: Comparable {
    let group: Int
    let expiry: Date
    let importedAt: Date

    static func < (lhs: Priority, rhs: Priority) -> Bool {
        if lhs.group != rhs.group { return lhs.group < rhs.group }
        if lhs.expiry != rhs.expiry { return lhs.expiry < rhs.expiry }
        return lhs.importedAt < rhs.importedAt
    }
}
