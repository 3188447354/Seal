import SwiftUI
import UIKit

struct CertificatesRootView: View {
    @ObservedObject var viewModel: SettingsViewModel
    let relatedApps: [AppRecord]

    @State private var isAddingAccount = false
    @State private var accountPendingReverification: AppleAccountRecord?
    @State private var detailAccount: AppleAccountRecord?
    @State private var accountPendingDeletion: AppleAccountRecord?
    /// 删除账号成功震动触发器（计数递增即震一次）。
    @State private var deleteSuccessTrigger = 0

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                if viewModel.accounts.isEmpty {
                    emptyState
                } else {
                    accountsList
                }
            }
            .padding(20)
            .sealReadableWidth()
        }
        .navigationTitle("Apple ID 证书")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: deleteSuccessTrigger)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { isAddingAccount = true } label: {
                    Image(systemName: "plus")
                        .sealNavigationActionLabel(primary: true)
                        .foregroundStyle(Color.sealAccent)
                }
                .accessibilityLabel("添加 ID")
            }
        }
        .fullScreenCover(isPresented: $isAddingAccount) {
            AddAccountView(viewModel: viewModel)
        }
        .fullScreenCover(item: $accountPendingReverification) { account in
            AddAccountView(viewModel: viewModel, replacingAccount: account)
        }
        .confirmationDialog(
            "删除 Apple ID？",
            isPresented: Binding(
                get: { accountPendingDeletion != nil },
                set: { if !$0 { accountPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: accountPendingDeletion
        ) { account in
            Button("删除账号", role: .destructive) {
                accountPendingDeletion = nil
                Task {
                    await viewModel.deleteAccount(account)
                    // 账号已不在库＝删除成功，给一下轻反馈；失败走失败提示，不震。
                    if viewModel.accounts.contains(where: { $0.id == account.id }) == false {
                        deleteSuccessTrigger += 1
                    }
                }
            }
            Button("取消", role: .cancel) { accountPendingDeletion = nil }
        } message: { account in
            // 悬空 accountID 陷阱家族（见仓库 AGENTS.md）：`deleteAccount` 刻意保留
            // 应用绑定，删过再重新添加同一 Apple ID 会新建账号记录（新 UUID），
            // 旧 UUID 不是 `nil`、裸相等恒为假 ⇒ 只按 UUID 数关联应用会算成 0，
            // 删除确认文案会误报「没有关联应用」。绑定账号已不在账号库时改按
            // 签名 Team 判据（与 `SigningCertificateSelectionPolicy` 的悬空放行
            // 口径一致）：同 Team 才算关联，换 Team 不算；绑定账号仍在时不放行。
            let knownAccountIDs = Set(viewModel.accounts.map(\.id))
            let count = relatedApps.filter { app in
                if app.accountID == account.id { return true }
                guard let boundAccountID = app.accountID,
                      knownAccountIDs.contains(boundAccountID) == false,
                      account.teamID.isEmpty == false else { return false }
                return app.signingTeamID?.caseInsensitiveCompare(account.teamID) == .orderedSame
                    || app.signingTargets.contains {
                        $0.teamIdentifier.caseInsensitiveCompare(account.teamID) == .orderedSame
                    }
            }.count
            // 删除账号会移除它的本地签名材料。用户可事先导出，再用同一账号导入。
            Text(
                count == 0
                    ? "将清除本机保存的账号密码和签名私钥。如需保留私钥，请先导出开发证书。"
                    : "关联的 \(count) 个应用不会卸载。将清除本机保存的账号密码和签名私钥。如需继续使用原证书，请先导出开发证书。"
            )
        }
        .navigationDestination(
            isPresented: Binding(
                get: { detailAccount != nil },
                set: { if !$0 { detailAccount = nil } }
            )
        ) {
            if let account = detailAccount {
                AppleAccountDetailView(
                    account: account,
                    relatedApps: relatedApps,
                    viewModel: viewModel
                )
            }
        }
        .alert(item: $viewModel.alertFailure) { failure in
            Alert(
                title: Text(failure.title),
                message: Text(failure.userMessage),
                dismissButton: .default(Text(failure.recovery))
            )
        }
        .task {
            await viewModel.load(force: true)
            guard !Task.isCancelled else { return }
            await viewModel.refreshApplePortalInventories()
        }
        .refreshable {
            await viewModel.load(force: true)
            guard !Task.isCancelled else { return }
            await viewModel.refreshApplePortalInventories(force: true)
        }
        .onChange(of: viewModel.requestedRoute) { route in
            guard route == .addAccount else { return }
            viewModel.requestedRoute = nil
            isAddingAccount = true
        }
        .sealScreenBackground()
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .font(.title2)
                .foregroundStyle(Color.sealAccent)
            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.accounts.isEmpty ? "添加 Apple ID" : "当前签名账号")
                    .font(.title3.weight(.semibold))
                Text(activeAccountSubtitle).sealBackgroundPrivacy()
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
            Spacer()
            Button { isAddingAccount = true } label: {
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(Color.sealAccent.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .sealContentCard(.prominent)
    }

    private var activeAccountSubtitle: String {
        guard let account = viewModel.activeAccount else {
            return "选择一个已验证账号用于新的 IPA 签名"
        }
        return viewModel.fullEmail(for: account)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有 Apple ID", systemImage: "person.crop.circle.badge.plus")
        } description: {
            Text("添加并验证 Apple ID 后即可签名、续签。")
                .font(.subheadline)
                .singleLine()
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .sealContentCard(.prominent)
    }

    private var accountsList: some View {
        VStack(spacing: 0) {
            ForEach(Array(viewModel.accounts.enumerated()), id: \.element.id) { index, account in
                accountRow(account)
                if index < viewModel.accounts.count - 1 {
                    Divider().padding(.leading, 52)
                }
            }
        }
        .padding(.horizontal, 16)
        .sealContentCard(.prominent)
    }

    private func accountRow(_ account: AppleAccountRecord) -> some View {
        Button {
            if !viewModel.needsAccountVerification(account) {
                detailAccount = account
            } else {
                accountPendingReverification = account
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(viewModel.fullEmail(for: account)).sealBackgroundPrivacy()
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .singleLine()
                    Spacer(minLength: 12)
                    // 列表显示 Apple ID 验证状态，具体证书状态在详情页展示。
                    // 具体原因与处理建议都在详情页。
                    Text(certificateStatusTitle(account))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(certificateStatusColor(account))
                        .lineLimit(1)
                }

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(accountDisplayName(account))
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                    Spacer(minLength: 12)
                    Text(appIDQuotaTitle(account))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.sealTextSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        // 「暂未统计」→真值同位替换：数字滚动＋短淡入，不跳变。
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.25), value: appIDQuotaTitle(account))
                }
            }
            .frame(minHeight: 62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = viewModel.fullEmail(for: account)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } label: {
                Label("复制邮箱", systemImage: "doc.on.doc")
            }
            Button("重新验证 Apple ID") { accountPendingReverification = account }
            Button("删除账号", role: .destructive) {
                accountPendingDeletion = account
            }
        }
    }

    private func isActive(_ account: AppleAccountRecord) -> Bool {
        viewModel.activeAccountID == account.id
    }

    private func accountDisplayName(_ account: AppleAccountRecord) -> String {
        let name = TeamNameDisplayFormatter.string(from: account.teamName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "名称未记录" : name
    }

    private func certificateStatusTitle(_ account: AppleAccountRecord) -> String {
        viewModel.needsAccountVerification(account) ? "去验证" : "可用"
    }

    private func certificateStatusColor(_ account: AppleAccountRecord) -> Color {
        viewModel.needsAccountVerification(account) ? Color.sealAccent : Color.sealSuccess
    }

    private func appIDQuotaTitle(_ account: AppleAccountRecord) -> String {
        let loading = viewModel.appIDInventoryLoadingIDs.contains(account.id)
        if !loading, !viewModel.needsAccountVerification(account),
           viewModel.appIDInventoryFailures[account.id] != nil {
            return "刷新失败，下拉重试"
        }
        if let inventory = viewModel.appIDInventory(for: account.id) {
            if let available = inventory.appIDQuota?.availableQuantity, available >= 0 {
                return "已签名 \(inventory.usedBundleIDCount) · 可签名 \(available)"
            }
            return "已签名 \(inventory.usedBundleIDCount) · 可签名 —"
        }
        return loading ? "正在同步" : "暂未统计"
    }
}
