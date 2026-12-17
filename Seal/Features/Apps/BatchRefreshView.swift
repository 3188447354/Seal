import SwiftUI
import UIKit

struct BatchRefreshView: View {
    @ObservedObject var viewModel: AppsViewModel
    let settingsViewModel: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var isCertificatePickerPresented = false
    @State private var deviceRecovery: SigningDeviceRecovery?
    @State private var recoveryRoundID: UUID?
    @State private var verifiedRecoveryRoundID: UUID?
    @State private var isCheckingRecovery = false
    @State private var showsAccountVerification = false

    private var verificationRoundID: UUID? {
        guard let session = viewModel.batchRefreshSession, session.needsCredentialVerification else { return nil }
        return session.id
    }

    private func openAccounts() {
        dismiss()
        viewModel.openSettings(route: .account)
    }

    var body: some View {
        // footer 常显：运行中要给出「取消续签」退出通道，不能因为「没有主操作」就整段隐藏。
        SealDrawer(title: drawerTitle, showsFooter: true, heightTier: .standard) {
            VStack(alignment: .leading, spacing: 16) {
                if showsQueue {
                    SealAdaptivePair(minimum: 280) {
                        headlineBlock
                    } secondary: {
                        queueBlock
                    }
                } else {
                    headlineBlock
                }
                if let footerTip { tipText(footerTip) }
            }
            .padding(.bottom, 24)
        } footer: {
            action
        }
        .interactiveDismissDisabled(isRunning)
        .fullScreenCover(item: $deviceRecovery, onDismiss: finishDeviceRecovery) { recovery in
            SigningDeviceRecoveryPage(viewModel: settingsViewModel, recovery: recovery)
        }
        .task(id: scenePhase == .active ? verifiedRecoveryRoundID : nil) {
            guard scenePhase == .active, let roundID = verifiedRecoveryRoundID else { return }
            while !Task.isCancelled, verifiedRecoveryRoundID == roundID {
                let connected = await settingsViewModel.verifiedDeviceConnectionSnapshot() != nil
                guard !Task.isCancelled, verifiedRecoveryRoundID == roundID else { return }
                guard connected, viewModel.batchRefreshSession?.id == roundID else {
                    verifiedRecoveryRoundID = nil
                    return
                }
                do { try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(300)) }
                catch { return }
            }
        }
        .sheet(isPresented: $isCertificatePickerPresented) {
            if let recovery = viewModel.batchCertificateRecovery {
                CertificateSacrificePickerView(viewModel: viewModel, batchRecovery: recovery)
            }
        }
        .onChange(of: verificationRoundID, initial: true) { _, roundID in
            showsAccountVerification = roundID != nil
        }
        .alert("重新验证 Apple ID", isPresented: $showsAccountVerification) {
            Button("去验证") { openAccounts() }
            Button("稍后", role: .cancel) {}
        } message: {
            Text(CredentialRecoveryPolicy.unavailableKeyFailure(operation: .batchRenew).userMessage)
        }
        .onChange(of: viewModel.batchRefreshSession?.status) { _, status in
            if case .completed = status, verificationRoundID == nil, viewModel.batchCertificateRecovery != nil {
                isCertificatePickerPresented = true
            }
        }
        // 终态轻反馈（批量续签震动通道补齐）：全部成功一下、部分失败一下、
        // 整轮失败一下；运行中各阶段流转不触发，与单签页同一套语义。
        // 批量页常驻到用户点「完成」才关闭，终态翻转时视图仍在前台，反馈能正常发出。
        .sensoryFeedback(trigger: viewModel.batchRefreshSession?.status) { _, new in
            switch new {
            case .completed(let result): return result.failed == 0 && result.needsAction == 0 ? .success : .warning
            case .failed: return .error
            default: return nil
            }
        }
    }

    private var drawerTitle: String {
        switch viewModel.batchRefreshSession?.status {
        case .preparing, .running, .preparingSealUpdate:
            return "批量续签"
        case .completed:
            return "批量续签完成"
        case .failed:
            return "批量续签失败"
        case nil:
            return "批量续签"
        }
    }

    @ViewBuilder private var headlineBlock: some View {
        switch viewModel.batchRefreshSession?.status {
        case .preparing, nil:
            VStack(alignment: .leading, spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("正在准备续签队列")
                    .font(.system(size: 18, weight: .semibold))
                    .singleLine()
                Text("正在检查需要续签的 App")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .sealContentCard(.standard)
        case .running:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(progressText)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    Text("已完成")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                    Spacer()
                    ProgressView().controlSize(.small)
                }
                // 总进度条：并行时不再假装只有一个"当前 App"。
                ProgressView(value: totalProgress)
                    .progressViewStyle(.linear)
                    .tint(Color.sealAccent)
                    .animation(.easeInOut(duration: 0.3), value: totalProgress)
                uploadProgressBlock
                installWaitBlock
            }
            .padding(16)
            .sealContentCard(.standard)
        case .preparingSealUpdate:
            VStack(alignment: .leading, spacing: 8) {
                Text("其他 App 已完成")
                    .font(.system(size: 18, weight: .semibold))
                    .singleLine()
                Text("即将更新 Seal")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.sealAccent)
                    .singleLine()
            }
            .padding(16)
            .sealContentCard(.standard)
        case .completed(let result):
            VStack(alignment: .leading, spacing: 8) {
                Text(result.needsAction == result.total ? "本轮未续签" : "续签结果")
                    .font(.system(size: 18, weight: .semibold))
                Text(result.needsAction > 0
                     ? "\(result.succeeded) 个成功，\(result.failed) 个失败，\(result.needsAction) 个未续签"
                     : "\(result.succeeded) 个成功，\(result.failed) 个失败")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                if let recovery = connectionRecovery, verifiedRecoveryRoundID != viewModel.batchRefreshSession?.id {
                    Text(recoverySteps(recovery))
                        .font(.system(size: 14))
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .sealContentCard(.standard)
        case .failed(let failure):
            VStack(alignment: .leading, spacing: 8) {
                Text(failure.title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.sealDanger)
                Text(connectionRecovery.map(recoverySteps) ?? failure.userMessage)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .sealContentCard(.standard)
        }
    }

    /// 上传阶段显示真实百分比。
    ///
    /// 旧实现只有一句「传输中」：一个大包（几十到几百 MB）经隧道上传要几分钟，
    /// 期间没有任何数字，用户无从判断是在传还是断了（2026-09-16 真机反馈
    /// 「续签抽屉卡在传输那没反应」）。进度来自安装通道 AFC 回调，是真实值。
    @ViewBuilder
    private var uploadProgressBlock: some View {
        if let progress = viewModel.batchRefreshSession?.currentInstallProgress,
           viewModel.batchRefreshSession?.currentStage == .pushing {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("正在传输到设备")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                    Spacer()
                    Text(progress.sealPercentText)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.sealAccent)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.25), value: progress)
                }
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(Color.sealAccent)
                    .animation(.easeInOut(duration: 0.3), value: progress)
            }
            .padding(.top, 2)
        }
    }

    /// 安装阶段（installd 不回进度）用计时说明替代空白。
    @ViewBuilder
    private var installWaitBlock: some View {
        if viewModel.batchRefreshSession?.currentStage == .installing
            || viewModel.batchRefreshSession?.currentStage == .verifying {
            InstallWaitNote(startedAt: viewModel.batchRefreshSession?.installStartedAt)
                .padding(.top, 2)
        }
    }

    private var queueBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("续签队列")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        queueRow(item)
                        if index < items.count - 1 { Divider().padding(.leading, 16) }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(16)
        .sealContentCard(.standard)
    }

    /// 队列行：App 图标 + 名称 + 状态文字 + 右侧状态图标。
    /// 去掉之前的小环百分比设计（用户反馈看不懂），状态用文字直接说清楚。
    private func queueRow(_ item: BatchRefreshSession.Item) -> some View {
        // Seal 的描述文件与其他应用并行准备，最终写入仍排在最后。仅统一行内展示。
        let displayState: BatchRefreshSession.Item.State =
            item.isSeal && item.state == .waiting && item.failure == nil && isRunning ? .running : item.state
        return HStack(spacing: 12) {
            AppIconThumbnail(primary: viewModel.iconData[item.id], size: 40) {
                AppIconFallbackView(title: item.name)
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 16, weight: .medium))
                    .singleLine()
                if item.failure?.code == CredentialRecoveryPolicy.unavailableKeyCode {
                    Text("重新验证 Apple ID").font(.subheadline).foregroundStyle(Color.sealTextSecondary)
                } else if let failure = item.failure {
                    Text(SigningDeviceRecovery(failure).map(recoverySteps) ?? failure.userMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(queueStatusText(displayState))
                        .font(.system(size: 13))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                }
            }

            Spacer(minLength: 10)
            if item.state == .waiting, item.failure != nil {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Color.sealTextSecondary)
                    .padding(.trailing, 4)
            } else {
                queueStatusIcon(displayState)
                    .padding(.trailing, 4)
            }
        }
        .frame(minHeight: 54)
    }

    private func queueStatusText(_ state: BatchRefreshSession.Item.State) -> String {
        switch state {
        case .waiting:
            return "等待中"
        case .running, .preparingSealUpdate:
            return "续签中…"
        case .completed:
            return "续签操作已完成"
        case .failed:
            return "续签失败"
        case .awaitingSealConfirmation:
            return "等待 Seal 确认"
        case .awaitingInstallationConfirmation:
            return "等待安装确认"
        }
    }

    @ViewBuilder
    private func queueStatusIcon(_ state: BatchRefreshSession.Item.State) -> some View {
        switch state {
        case .waiting:
            Image(systemName: "circle")
                .font(.system(size: 20))
                .foregroundStyle(Color.sealTextSecondary.opacity(0.4))
                .symbolEffect(.pulse)
        case .running, .preparingSealUpdate:
            ProgressView()
                .scaleEffect(0.9)
        case .awaitingInstallationConfirmation:
            Image(systemName: "clock")
                .font(.system(size: 20))
                .foregroundStyle(Color.sealTextSecondary)
        case .completed, .awaitingSealConfirmation:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.sealSuccess)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.sealDanger)
        }
    }

    private func tipText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.sealTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    @ViewBuilder private var action: some View {
        switch viewModel.batchRefreshSession?.status {
        case .completed(let result):
            VStack(spacing: 10) {
                if viewModel.batchCertificateRecovery != nil {
                    Button("恢复签名") {
                        isCertificatePickerPresented = true
                    }
                    .sealPrimaryAction(cornerRadius: 14)
                }
                if verificationRoundID != nil {
                    Button("去验证") { openAccounts() }
                        .sealOutlineAction(cornerRadius: 14)
                } else if let recovery = connectionRecovery {
                    connectionRecoveryButton(recovery)
                } else if result.failed > 0 {
                    Button("重试失败项") { viewModel.refreshFailedItems() }
                        .sealOutlineAction(cornerRadius: 14)
                }
                Button("完成") { dismiss() }
                    .sealPrimaryAction(cornerRadius: 14)
            }
        case .failed(let failure):
            VStack(spacing: 10) {
                if verificationRoundID != nil {
                    Button("去验证") { openAccounts() }
                        .sealPrimaryAction(cornerRadius: 14)
                } else if let recovery = SigningDeviceRecovery(failure) {
                    connectionRecoveryButton(recovery)
                } else {
                    Button("重试本轮") { viewModel.retryCurrentBatch() }
                        .sealPrimaryAction(cornerRadius: 14)
                }
                Button("完成") { dismiss() }
                    .sealOutlineAction(cornerRadius: 14)
            }
        case .preparing, .running, .preparingSealUpdate:
            // 运行中必须有退出通道。旧实现把 footer 整段隐藏（`showsFooter` 直接绑到
            // `!isRunning`）且禁用了下滑关闭，于是「卡住」时用户被关在一个没有任何
            // 操作的弹窗里 —— 这正是真机反馈「怎么都没反应」里最难受的一半（2026-09-16）。
            // 取消是**软取消**：立即关闭界面，正在进行的安装会让 installd 自己跑完，
            // 结果以下一次列表刷新为准（见 cancelBatchRefresh 的说明）。
            Button("取消续签") { viewModel.cancelBatchRefresh() }
                .sealOutlineAction(cornerRadius: 14)
        case nil:
            EmptyView()
        }
    }

    private var connectionRecovery: SigningDeviceRecovery? {
        guard let session = viewModel.batchRefreshSession else { return nil }
        switch session.status {
        case .failed(let failure):
            return SigningDeviceRecovery(failure)
        case .completed:
            let recoveries = session.items.filter { $0.state == .failed }.compactMap {
                $0.failure.flatMap(SigningDeviceRecovery.init)
            }
            return [.firstPairing, .repairPairing, .checkLoopback, .checkConnection].first(where: recoveries.contains)
        default:
            return nil
        }
    }

    private func recoverySteps(_ recovery: SigningDeviceRecovery) -> String {
        let policy = PhonePairingPresentationPolicy(majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        return recovery.steps(usesPhonePairing: policy.usesPhonePairing)
    }

    private func connectionRecoveryButton(_ recovery: SigningDeviceRecovery) -> some View {
        let roundID = viewModel.batchRefreshSession?.id
        let isVerified = roundID != nil && verifiedRecoveryRoundID == roundID
        return Button(isVerified ? "继续续签" : "前往设备页") {
            guard let roundID, !isCheckingRecovery else { return }
            if !isVerified {
                openDeviceRecovery(recovery, roundID: roundID)
                return
            }
            isCheckingRecovery = true
            Task {
                defer { isCheckingRecovery = false }
                let route = DeviceTunnelLink.connectionSignature
                let connected = await settingsViewModel.verifiedDeviceConnectionSnapshot() != nil
                guard scenePhase == .active, viewModel.batchRefreshSession?.id == roundID else { return }
                if connected, verifiedRecoveryRoundID == roundID, route == DeviceTunnelLink.connectionSignature {
                    verifiedRecoveryRoundID = nil
                    viewModel.retryBatchAfterDeviceRecovery(roundID: roundID)
                } else {
                    openDeviceRecovery(recovery, roundID: roundID)
                }
            }
        }
        .sealPrimaryAction(cornerRadius: 14)
        .disabled(isCheckingRecovery)
    }

    private func openDeviceRecovery(_ recovery: SigningDeviceRecovery, roundID: UUID) {
        verifiedRecoveryRoundID = nil
        recoveryRoundID = roundID
        viewModel.isSigningDeviceRecoveryPresented = true
        deviceRecovery = recovery
    }

    private func finishDeviceRecovery() {
        viewModel.isSigningDeviceRecoveryPresented = false
        guard let roundID = recoveryRoundID else { return }
        recoveryRoundID = nil
        Task {
            guard await settingsViewModel.verifiedDeviceConnectionSnapshot() != nil,
                  deviceRecovery == nil, viewModel.batchRefreshSession?.id == roundID else { return }
            verifiedRecoveryRoundID = roundID
        }
    }

    private var items: [BatchRefreshSession.Item] {
        viewModel.batchRefreshSession?.items ?? []
    }

    private var showsQueue: Bool {
        items.isEmpty == false
    }

    private var progressText: String {
        let session = viewModel.batchRefreshSession
        return "\(completedCount) / \(session?.total ?? 0)"
    }

    /// 已终态的项数（完成 / 失败 / 等 Seal 新进程确认都算本轮已定）。
    /// 不用 `session.currentIndex`：它是最后完成项的队列下标，并行时完成顺序
    /// 是乱的（日志里出现过 2/3 → 3/3 → 跳回 1/3），拿它当进度会倒退。
    /// 注意：`.waiting` 不算完成（之前误算进去，导致 3/3 显示但圆圈还是空的）。
    private var completedCount: Int {
        guard let session = viewModel.batchRefreshSession else { return 0 }
        return session.items.filter { item in
            switch item.state {
            case .completed, .failed, .awaitingSealConfirmation, .awaitingInstallationConfirmation:
                return true
            case .waiting, .running, .preparingSealUpdate:
                return false
            }
        }.count
    }

    /// 总进度（0-1）：已完成项 / 总项。并行时不再用"当前第几个"冒充进度。
    private var totalProgress: Double {
        guard let session = viewModel.batchRefreshSession, session.total > 0 else { return 0 }
        return Double(completedCount) / Double(session.total)
    }

    private var footerTip: String? {
        switch viewModel.batchRefreshSession?.status {
        case .preparing, .running:
            return AppSigningPresentationHelpers.keepSealOpenTip
        case .preparingSealUpdate:
            return "更新 Seal 时会暂时回到主屏幕，安装完成后请重新打开。"
        case .failed(let failure):
            return failure.recovery
        case .completed, nil:
            return nil
        }
    }

    private var currentStageTitle: String {
        guard let session = viewModel.batchRefreshSession,
              let stage = session.currentStage else {
            return "正在续签"
        }
        return session.currentRenewalExecutionPath?.stageTitle(for: stage)
            ?? stage.stageTitle(isRenewal: true)
    }

    private var isRunning: Bool {
        switch viewModel.batchRefreshSession?.status {
        case .preparing, .running, .preparingSealUpdate:
            return true
        case .completed, .failed, nil:
            return false
        }
    }
}
