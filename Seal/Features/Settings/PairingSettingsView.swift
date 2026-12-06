import Foundation
import Network
import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

struct PairingSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject private var tunnel = SealPacketTunnelController.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sealFirstRunFocus) private var firstRunFocus
    /// 仅在安装或续签的恢复入口显示独立的诊断卡片。
    let runsConnectionDiagnosticOnAppear: Bool
    let onPauseFirstRun: (() -> Void)?
    @State private var isCheckingPairingConditions = false
    @State private var manualCheckRequest: UUID?
    @State private var isSuppressingOfflineHint = false
    @State private var isFileImporterPresented = false
    @State private var isPairingExportWarningPresented = false
    @State private var isPairingFileExporterPresented = false
    @State private var pairingExportDocument: PairingExportDocument?
    @State private var wifiAvailable: Bool?
    @State private var cellularAvailable: Bool?
    @State private var networkRevision = 0
    @State private var observedTunnelInterface: Bool?
    private var verifiedConnection: VerifiedDeviceConnection? {
        viewModel.pairingRecord?.isPaired == true ? viewModel.foregroundDeviceConnection : nil
    }
    @State private var lastAutomaticConnectionHint: String?
    @State private var presentedConnectionHint: (message: String, deadline: ContinuousClock.Instant)?

    init(
        viewModel: SettingsViewModel,
        runsConnectionDiagnosticOnAppear: Bool = false,
        onPauseFirstRun: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.runsConnectionDiagnosticOnAppear = runsConnectionDiagnosticOnAppear
        self.onPauseFirstRun = onPauseFirstRun
    }

    var body: some View {
        pairingFilePresentation
            .sealScreenBackground()
            .task(id: automaticConnectionHint) { await presentAutomaticConnectionHint() }
            .task(id: scenePhase == .active && wifiAvailable == false && cellularAvailable == false) {
                await monitorOfflineHintSuppression()
            }
            .onChange(of: automaticConnectionHint) { _, message in
                if presentedConnectionHint?.message == lastAutomaticConnectionHint,
                   presentedConnectionHint?.message != message { presentedConnectionHint = nil }
                if message == nil { lastAutomaticConnectionHint = nil }
            }
            .onDisappear {
                lastAutomaticConnectionHint = nil
                presentedConnectionHint = nil
            }
            .task { await tunnel.refreshStatus() }
            .task { await observeNetworkInterface(.wifi) }
            .task { await observeNetworkInterface(.cellular) }
            .task(id: networkRevision) { await checkAfterNetworkChange() }
            .task(id: manualCheckRequest) {
                guard manualCheckRequest != nil else { return }
                let result = await viewModel.testLocalDevVPN()
                guard !Task.isCancelled else { return }
                manualCheckRequest = nil
                switch result {
                case .ready:
                    presentConnectionHint("设备连接正常")
                case .failed(let failure):
                    presentConnectionHint(manualCheckFailureHint(failure))
                default:
                    break
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await monitorTunnelInterface()
            }
            .onReceive(NotificationCenter.default.publisher(for: .sealDeviceSessionWriterReleased)) { _ in
                guard scenePhase == .active else { return }
                networkRevision += 1
            }
            .task(id: scenePhase == .active ? viewModel.phonePairingConnectionRevision : nil) {
                await refreshPairingOnReturn()
            }
    }

    private var pairingScreen: some View {
        ScrollView(showsIndicators: false) {
            if firstRunFocus?.step == .pairing {
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentationPolicy.usesPhonePairing
                         ? "首次设置 · 点「开始设备配对」，按系统提示完成配对。"
                         : "首次设置 · 先在电脑上用 iLoader 导出配对文件，再回到这里导入。")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.sealAccent)
                    Text(SealPairingGuide.connectionRequirements)
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 12)
            }
            pairingContent
        }
        .navigationTitle("设备")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if firstRunFocus?.step == .pairing, let onPauseFirstRun {
                    Button("稍后配对", action: onPauseFirstRun)
                }
            }
        }
        // 配对终态轻反馈（2026-10-24 全 App 震动通道）：配对完成一下、失败一下。
        .sensoryFeedback(trigger: viewModel.phonePairingState) { _, new in
            if new == .completed { return .success }
            if case .failed = new { return .error }
            return nil
        }
    }

    private var pairingFilePresentation: some View {
        pairingScreen
            .background {
                SealLocalFilePicker(isPresented: isFileImporterPresented, contentTypes: [.item],
                                    stagesPickedFiles: false) { result in
                    isFileImporterPresented = false
                    switch result {
                    case .success(let selectedURL):
                        Task { await viewModel.importPairingFile(at: selectedURL) }
                    case .failure:
                        viewModel.alertFailure = ImportFailure(
                            title: "无法打开配对文件",
                            reason: "文件 App 未能交付所选文件。",
                            recovery: "在「我的 iPhone」中重新选择配对文件",
                            code: "SEAL-PAIR-208a"
                        )
                    case nil:
                        break
                    }
                }
            }
            .fileExporter(
                isPresented: $isPairingFileExporterPresented,
                document: pairingExportDocument,
                contentType: PairingExportDocument.contentType,
                defaultFilename: "Seal-Pairing.mobiledevicepairing"
            ) { result in
                pairingExportDocument = nil
                if case .failure(let error) = result,
                   (error as NSError).code != NSUserCancelledError {
                    viewModel.alertFailure = ImportFailure(
                        title: "无法导出配对文件",
                        reason: "文件没有保存成功：\(error.localizedDescription)",
                        recovery: "请更换保存位置后重试",
                        code: "SEAL-PAIR-306"
                    )
                }
            }
            .confirmationDialog(
                "导出设备配对凭据？",
                isPresented: $isPairingExportWarningPresented,
                titleVisibility: .visible
            ) {
                Button("导出配对文件") {
                    preparePairingFileExport()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("配对文件含设备连接密钥，请妥善保存，勿发给他人或上传公共网盘。")
            }
            .alert(item: $viewModel.alertFailure) { failure in
                Alert(
                    title: Text(failure.title),
                    message: Text(failure.userMessage),
                    dismissButton: .default(Text(failure.recovery))
                )
            }
    }

    private func checkAfterNetworkChange() async {
        guard networkRevision > 0 else { return }
        do { try await Task.sleep(for: .milliseconds(400)) }
        catch { return }
        guard !Task.isCancelled, scenePhase == .active,
              let pairing = viewModel.pairingRecord, !canUseCurrentConnection else { return }
        let hasWiFiAndLoopback = wifiAvailable == true && tunnelInterfacePresent == true
        // The shared foreground monitor already checks paired devices.
        guard !pairing.isPaired, pairing.validationStatus == .unverified, hasWiFiAndLoopback else { return }
        await viewModel.automaticallyCheckSavedDeviceConnection()
    }

    private func monitorTunnelInterface() async {
        while !Task.isCancelled {
            readTunnelInterface()
            do { try await Task.sleep(for: .seconds(3), tolerance: .seconds(1)) }
            catch { return }
        }
    }

    private func refreshPairingOnReturn() async {
        guard scenePhase == .active else { return }
        // The root handles newly completed phone pairing across view and scene changes.
        if viewModel.phonePairingState == .waitingForLocalDevVPN { return }
        if presentationPolicy.showsDesktopAssistant,
           await viewModel.importPairingAssistantInboxIfPresent() {
            return
        }
        if viewModel.pairingRecord == nil { await viewModel.refreshStoredPairing() }
        if viewModel.pairingRecord?.isPaired != true {
            await viewModel.automaticallyCheckSavedDeviceConnection()
        }
    }

    private var connectionDiagnostic: some View {
        let presentation = connectionDiagnosticPresentation
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: presentation.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(presentation.color)
                    .frame(width: 28, height: 28)
                    // 诊断运行中：运行箭头轻呼吸，停住即不再是「正在跑」。
                    .symbolEffect(.pulse, isActive: viewModel.diagnosticState == .running)
                VStack(alignment: .leading, spacing: 4) {
                    Text("设备连接诊断")
                        .font(.headline)
                        .singleLine()
                    Text(presentation.detail)
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                }
            }
            .accessibilityElement(children: .combine)

            if viewModel.pairingRecord?.isPaired == true, connectionRecovery == nil,
               viewModel.diagnosticState != .running {
                Button(viewModel.isWaitingForManualConnectionCheck ? "正在检查设备连接…" : "检查设备连接") {
                    manualCheckRequest = UUID()
                }
                .sealOutlineAction(cornerRadius: 12)
                .disabled(viewModel.isWaitingForManualConnectionCheck)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .sealContentCard(.standard)
    }

    private var connectionDiagnosticPresentation: (detail: String, icon: String, color: Color) {
        if manualCheckRequest != nil || viewModel.diagnosticState == .running {
            return ("正在检查设备连接…", "arrow.triangle.2.circlepath", .sealAccent)
        }
        switch viewModel.diagnosticState {
        case .ready:
            if canUseCurrentConnection {
                return ("设备连接正常", "checkmark.circle.fill", .sealSuccess)
            }
            return (connectionHintGuidance, "network", .sealAccent)
        case .failed(let failure):
            return (manualCheckFailureHint(failure), "exclamationmark.triangle.fill", .sealDanger)
        case .idle, .running:
            return (connectionHintGuidance, "network", .sealAccent)
        }
    }

    private enum ConnectionRecovery: Equatable {
        case retry, openTunnel, externalVPN, repair
    }

    private var connectionRecovery: ConnectionRecovery? {
        guard viewModel.pairingRecord != nil,
              viewModel.diagnosticState != .running,
              viewModel.phoneTunnelStatus != .checking else { return nil }
        if let status = viewModel.pairingRecord?.validationStatus,
           [.fileUnreadable, .deviceMismatch, .credentialsRejected].contains(status) {
            return .repair
        }
        if shouldSuggestPairingRecovery { return .repair }
        if case .failed(let failure) = viewModel.diagnosticState, failure.action == .repairPairing {
            return .repair
        }
        if canUseCurrentConnection || (canStartCellularWorkflow && !runsConnectionDiagnosticOnAppear) {
            return nil
        }
        if case .failed(let failure) = viewModel.diagnosticState {
            if tunnelInterfacePresent == true && (wifiAvailable == true || canStartCellularWorkflow) { return .retry }
            if !tunnel.isEnabled, SealVPNRoutePolicy.isEnableTunnelPrompt(failure) { return .openTunnel }
            if !SealVPNRoutePolicy.usesBuiltInTunnel,
               failure.action == .openLocalDevVPN || failure.code == "SEAL-INSTALL-701"
                || viewModel.phoneTunnelStatus == .unavailable {
                return .externalVPN
            }
            return .retry
        }
        guard viewModel.phoneTunnelStatus.needsConnectionCheck else { return nil }
        if !SealVPNRoutePolicy.usesBuiltInTunnel, viewModel.phoneTunnelStatus == .unavailable {
            return SealVPNRoutePolicy.promptsToEnableBuiltInVPN ? .openTunnel : .externalVPN
        }
        return .retry
    }

    @ViewBuilder
    private var connectionRecoveryAction: some View {
        switch connectionRecovery {
        case .retry:
            Button(viewModel.isWaitingForManualConnectionCheck ? "正在检查设备连接…" : (runsConnectionDiagnosticOnAppear ? "检查设备连接" : "重试连接")) {
                manualCheckRequest = UUID()
            }
            .sealPrimaryAction(cornerRadius: 12)
            .disabled(viewModel.isWaitingForManualConnectionCheck)
        case .openTunnel:
            Button(SealVPNRoutePolicy.enableTunnelTitle) {
                viewModel.setBuiltInVPNEnabled(true)
            }
            .sealPrimaryAction(cornerRadius: 12)
        case .externalVPN:
            VStack(spacing: 10) {
                Text("连接可用的设备隧道后，切回 Seal 会自动检查。")
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .multilineTextAlignment(.center)
                Button("打开 LocalDevVPN（可选）") {
                    openURL(LocalDevVPNLink.enableAndReturn) { opened in
                        if !opened { openURL(LocalDevVPNLink.appStore) }
                    }
                }
                .sealOutlineAction(cornerRadius: 12)
            }
        case .repair, nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var builtInVPNSetting: some View {
        if SealVPNRoutePolicy.supportsBuiltInTunnel {
            Toggle(isOn: Binding(get: { tunnel.isEnabled }, set: { viewModel.setBuiltInVPNEnabled($0) })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Seal 内置回环")
                        .font(.body.weight(.medium))
                    Text(tunnel.statusText)
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
            .tint(Color.sealAccent)
            .padding(16)
            .sealContentCard(.standard)
            .onChange(of: tunnel.connectionMessage) { _, message in
                guard let message else { return }
                Task {
                    await viewModel.recordNetworkStep("Seal 内置回环 · \(message)",
                        wifi: wifiAvailable, cellular: cellularAvailable)
                }
            }
            .onChange(of: tunnel.status) { _, status in
                if let statusText = Self.builtInTunnelLogStatus(status) {
                    Task {
                        await viewModel.recordNetworkStep("Seal 内置回环 · \(statusText)",
                            wifi: wifiAvailable, cellular: cellularAvailable)
                    }
                }
                guard status == .connected, tunnel.isEnabled,
                      viewModel.pairingRecord?.validationStatus == .unverified else { return }
                Task {
                    await viewModel.automaticallyCheckSavedDeviceConnection(prefersCellularLoopback: prefersCellularLoopback)
                }
            }
        }
    }

    private static func builtInTunnelLogStatus(_ status: NEVPNStatus) -> String? {
        switch status {
        case .connecting: "正在连接"
        case .connected: "已连接"
        case .reasserting: "正在重连"
        case .disconnecting: "正在断开"
        case .disconnected: "已断开"
        case .invalid: "配置不可用"
        @unknown default: nil
        }
    }

    private var presentationPolicy: PhonePairingPresentationPolicy {
        PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
    }

    private var pairingContent: some View {
        VStack(spacing: 20) {
            pairingHero
            pairingProgress
            if runsConnectionDiagnosticOnAppear {
                connectionDiagnostic
            }
            connectionDetails
            builtInVPNSetting
            if presentationPolicy.usesPhonePairing {
                if case let .showingCode(code) = viewModel.phonePairingState {
                    pairingCode(code)
                }
                phonePairingAction
            } else {
                switch viewModel.pairingRecord?.validationStatus {
                case nil, .fileUnreadable, .deviceMismatch, .credentialsRejected:
                    acquisitionGuide
                default:
                    EmptyView()
                }
                pairingFileActions
            }
        }
        .padding(20)
        .sealReadableWidth()
    }

    private var pairingHero: some View {
        let usesPhonePairing = presentationPolicy.usesPhonePairing
        let presentation: (title: String, detail: String, icon: String, color: Color)
        if usesPhonePairing {
            let status = phonePresentation
            presentation = (status.title, status.detail, status.icon, status.color)
        } else {
            presentation = (heroTitle, heroSubtitle, heroIcon, heroColor)
        }
        let isWaiting = usesPhonePairing ? isPhonePairingWaiting
            : viewModel.pairingRecord?.validationStatus == .validating
        return VStack(spacing: 10) {
            Group {
                if presentation.icon == "custom.pairingCode" {
                    Image("PairingCodeIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 42, height: 42)
                } else {
                    Image(systemName: presentation.icon)
                        .font(.system(size: 42, weight: .medium))
                        // 配对等待态（准备／系统确认／验证中）：图标轻呼吸。
                        .symbolEffect(.pulse, isActive: isWaiting)
                }
            }
            .foregroundStyle(presentation.color)
            Text(presentation.title)
                .font(.title2.weight(.semibold))
            Text(presentation.detail)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.center)
                .singleLine()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .sealContentCard(.prominent)
        .overlay(alignment: .topTrailing) {
            SealConnectionHint(
                guidance: automaticConnectionHint ?? connectionHintGuidance,
                warning: connectionWarning ?? missingConnectionHint,
                entryDeadline: presentedConnectionHint?.deadline,
                entryMessage: presentedConnectionHint?.message,
                onDismissEntry: { presentedConnectionHint = nil },
                automaticallyShowsWarning: false
            )
            .disabled(automaticConnectionHint == nil && presentedConnectionHint == nil)
            .padding(.top, 4)
            .padding(.trailing, 14)
        }
    }

    private var pairingProgress: some View {
        let usesPhonePairing = presentationPolicy.usesPhonePairing
        let current = usesPhonePairing ? phoneProgressIndex : pairingFileProgressIndex
        return HStack(spacing: 8) {
            pairingStep(usesPhonePairing ? "开发者模式" : "准备文件", index: 0, current: current)
            pairingStep(usesPhonePairing ? "设备配对" : "导入文件", index: 1, current: current)
            pairingStep(usesPhonePairing ? SealVPNRoutePolicy.activeTunnelName : "验证连接", index: 2, current: current)
            pairingStep("完成", index: 3, current: current)
        }
    }

    private var pairingFileProgressIndex: Int {
        guard let pairing = viewModel.pairingRecord else { return 0 }
        switch pairing.validationStatus {
        case .verified: return pairing.isPaired ? 4 : 2
        case .unverified, .validating: return 2
        case .deviceMismatch, .fileUnreadable, .credentialsRejected: return 1
        }
    }

    private func pairingStep(_ title: String, index: Int, current: Int) -> some View {
        VStack(spacing: 8) {
            Capsule()
                .fill(index < current ? Color.sealSuccess : index == current ? Color.sealAccent : Color.sealHairline)
                .frame(height: 6)
            Text(title)
                .font(.caption.weight(index == current ? .semibold : .regular))
                .foregroundStyle(index <= current ? Color.primary : Color.sealTextSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .frame(maxWidth: .infinity)
    }

    private func phoneDetailRow(_ title: String, _ value: String, isIdentifier: Bool = false, verified: Bool = false) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .sealBackgroundPrivacy(isIdentifier)
                .foregroundStyle(verified ? Color.sealSuccess : Color.sealTextSecondary)
                .monospaced(isIdentifier)
                .multilineTextAlignment(.trailing)
                .singleLine()
                .truncationMode(.middle)
        }
        .font(.subheadline)
        .frame(minHeight: 50)
    }

    private func pairingCode(_ code: String) -> some View {
        VStack(spacing: 8) {
            Text("配对码")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
            Text(code)
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .tracking(5)
            Text("在系统设置中确认此配对码")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .sealContentCard(.standard)
    }

    @ViewBuilder
    private var phonePairingAction: some View {
        if viewModel.phonePairingState == .preparing || viewModel.phonePairingState == .requestingLocalNetwork {
            cancelPhonePairingButton
        } else if showsRejectedPairing || (connectionRecovery == .repair && !isPhonePairingWaiting) {
            Button("重新配对") {
                Task { await startPhonePairingAfterCheckingConditions() }
            }
            .sealPrimaryAction(cornerRadius: 12)
        } else if hasStablePairing {
            connectionRecoveryAction
            Button("重新配对") {
                Task { await startPhonePairingAfterCheckingConditions() }
            }
            .sealOutlineAction(cornerRadius: 12)
        } else {
            switch viewModel.phonePairingState {
            case .idle:
                Button("开始设备配对") {
                    Task { await startPhonePairingAfterCheckingConditions() }
                }
                .sealPrimaryAction(cornerRadius: 12)
                .sealFirstRunHighlight(firstRunFocus?.step == .pairing, step: .pairing)
            case .waitingForLocalDevVPN:
                if viewModel.diagnosticState == .running {
                    Button("正在检查设备连接…") {}
                        .sealPrimaryAction(cornerRadius: 12)
                        .disabled(true)
                } else {
                    connectionRecoveryAction
                }
            case .completed:
                Button("重新配对") {
                    Task { await startPhonePairingAfterCheckingConditions() }
                }
                .sealOutlineAction(cornerRadius: 12)
            case .failed:
                if connectionRecovery != nil {
                    connectionRecoveryAction
                } else {
                    Button("重新配对") {
                        Task { await startPhonePairingAfterCheckingConditions() }
                    }
                    .sealPrimaryAction(cornerRadius: 12)
                }
            case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode:
                cancelPhonePairingButton
            case .validating:
                Button(phonePresentation.actionTitle) {}
                    .sealPrimaryAction(cornerRadius: 12)
                    .disabled(true)
            }
        }
    }

    private var cancelPhonePairingButton: some View {
        Button(viewModel.isCancellingPhonePairing ? "正在取消…" : "取消配对") {
            viewModel.cancelPhonePairing()
        }
        .sealOutlineAction(cornerRadius: 12)
        .disabled(viewModel.isCancellingPhonePairing)
    }

    private func startPhonePairingAfterCheckingConditions() async {
        guard !isCheckingPairingConditions else { return }
        isCheckingPairingConditions = true
        defer { isCheckingPairingConditions = false }
        let hasWiFi = await DeviceTunnelLink.hasUsableWiFi()
        let hasLoopback = DeviceTunnelLink.isInterfacePresent
        guard !Task.isCancelled else { return }
        if let hint = SettingsViewModel.missingFirstPairingConditions(wifi: hasWiFi, loopback: hasLoopback) {
            await viewModel.recordNetworkStep("暂不能开始配对，\(hint)",
                wifi: hasWiFi, cellular: cellularAvailable)
            showPairingConditionHint(hint)
            return
        }
        await viewModel.startPhonePairing(onMissingConnection: showPairingConditionHint)
    }

    private func showPairingConditionHint(_ message: String) {
        presentedConnectionHint = (message, .now.advanced(by: .seconds(5)))
        lastAutomaticConnectionHint = message
    }

    private var phonePresentation: (title: String, detail: String, icon: String, color: Color, actionTitle: String) {
        if showsRejectedPairing || (connectionRecovery == .repair && !isPhonePairingWaiting) {
            let detail = connectionWarning ?? "请重新配对这台 iPhone"
            if shouldSuggestPairingRecovery {
                return ("设备连接未就绪", detail, "exclamationmark.triangle.fill", .sealWarning, "重新配对")
            }
            return ("需要重新配对", detail, "exclamationmark.triangle.fill", .sealDanger, "重新配对")
        }
        if hasStablePairing {
            return ("已配对", connectionHintGuidance,
                    canUseCurrentConnection ? "checkmark.circle.fill" : "network",
                    canUseCurrentConnection ? .sealSuccess : .sealAccent, "重新配对")
        }
        switch viewModel.phonePairingState {
        case .idle:
            return ("准备配对", connectionHintGuidance, "iphone.and.arrow.forward", .sealAccent, "开始设备配对")
        case .preparing:
            return ("正在准备配对", "请稍候", "iphone.and.arrow.forward", .sealAccent, "取消配对")
        case .requestingLocalNetwork:
            return ("等待本地网络权限", "如有系统提示，请允许 Seal 访问本地网络", "network", .sealAccent, "取消配对")
        case .waitingForSystemConfirmation:
            return ("在系统中配对", "请在系统设置中选择「Pair with Seal」", "gearshape.2", .sealAccent, "等待系统确认")
        case .showingCode:
            return ("确认配对码", "请核对系统设置中的配对码并确认", "custom.pairingCode", .sealAccent, "等待系统确认")
        case .validating:
            return ("验证连接", "正在检查设备连接…", "arrow.triangle.2.circlepath", .sealAccent, "正在检查连接…")
        case .waitingForLocalDevVPN:
            let detail = connectionResultHint ?? "配对信息已保存，正在检查设备连接"
            return ("配对信息已保存", detail,
                    "arrow.triangle.2.circlepath", .sealAccent, "重试连接")
        case .completed:
            return ("配对完成", connectionWarning ?? connectionHintGuidance, "checkmark.circle.fill", .sealSuccess, "重新配对")
        case .failed(let failure):
            if connectionRecovery == .externalVPN || connectionRecovery == .retry || connectionRecovery == .openTunnel {
                return ("设备连接未就绪", failure.title, "network", .sealWarning, "重试连接")
            }
            return ("需要重新配对", failure.title, "exclamationmark.triangle.fill", .sealDanger, "重新配对")
        }
    }

    private var phoneProgressIndex: Int {
        // 配对一旦成功，后续 VPN 连接检查只反映在明细状态，不回退配对进度。
        if hasStablePairing {
            return 4
        }
        switch viewModel.phonePairingState {
        case .idle, .preparing, .requestingLocalNetwork: return 0
        case .waitingForSystemConfirmation, .showingCode: return 1
        case .validating, .waitingForLocalDevVPN: return 2
        case .completed: return 4
        case .failed: return 1
        }
    }

    private var phonePairingStatusText: String {
        switch viewModel.pairingRecord?.validationStatus {
        case .verified: return "已配对"
        case .unverified, .validating: return "配对信息已保存"
        case .credentialsRejected, .deviceMismatch, .fileUnreadable: return "需重新配对"
        case nil:
            return isPhonePairingWaiting ? "配对中" : "待配对"
        }
    }

    /// 手机配对是否处于等待态（配对码确认／验证／等隧道期间图标呼吸）。
    private var isPhonePairingWaiting: Bool {
        guard hasStablePairing == false else { return false }
        switch viewModel.phonePairingState {
        case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode,
             .validating, .waitingForLocalDevVPN:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }

    private var showsRejectedPairing: Bool {
        viewModel.pairingRecord?.validationStatus == .credentialsRejected && !isPhonePairingWaiting
    }

    /// 正在重新配对时显示配对流程；其余状态保留已配对横幅。
    private var hasStablePairing: Bool {
        guard viewModel.pairingRecord?.isPaired == true else { return false }
        switch viewModel.phonePairingState {
        case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode:
            return false
        case .idle, .validating, .waitingForLocalDevVPN, .completed, .failed:
            return true
        }
    }

    private var connectionDetails: some View {
        VStack(spacing: 0) {
            let paired = viewModel.pairingRecord?.isPaired == true
            let pairingText = phonePairingStatusText
            phoneDetailRow("设备配对", pairingText, verified: paired)
            Divider()
            phoneDetailRow("回环隧道", tunnelStatusText, verified: tunnelInterfacePresent == true || hasVerifiedLoopback)
            Divider()
            phoneDetailRow("Wi‑Fi", networkStatusText(wifiAvailable), verified: wifiAvailable == true)
            Divider()
            phoneDetailRow("蜂窝", networkStatusText(cellularAvailable), verified: cellularAvailable == true)
            Divider()
            let identifier = viewModel.pairingRecord?.effectiveDeviceIdentifier ?? ""
            phoneDetailRow("UDID", identifier.isEmpty ? "—" : identifier, isIdentifier: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sealContentCard(.standard)
    }

    private var tunnelInterfacePresent: Bool? {
        if tunnel.status == .connected { return true }
        return observedTunnelInterface
    }

    private var isTunnelVerified: Bool {
        tunnelInterfacePresent == true && verifiedConnection?.usesTunnel == true
    }

    private var hasVerifiedLoopback: Bool {
        isTunnelVerified || verifiedConnection?.usesLocalLoopback == true
    }

    private var isWiFiVerified: Bool {
        wifiAvailable == true && tunnelInterfacePresent == true && verifiedConnection?.usedCellularRoute == false
    }

    private var isCellularVerified: Bool {
        wifiAvailable == false && cellularAvailable == true
            && verifiedConnection?.usedCellularRoute == true && hasVerifiedLoopback
    }

    private var canUseCurrentConnection: Bool {
        isWiFiVerified || isCellularVerified
    }

    private var prefersCellularLoopback: Bool {
        wifiAvailable == false && cellularAvailable == true
    }

    private var canStartCellularWorkflow: Bool {
        // The workflow verifies the device after temporarily pausing cellular data.
        // A probe on the online route cannot decide whether that later step works.
        hasStablePairing && prefersCellularLoopback && (tunnelInterfacePresent == true || hasVerifiedLoopback)
    }

    private var shouldSuggestPairingRecovery: Bool {
        let isCheckingImportedFile = presentationPolicy.showsDesktopAssistant
            && viewModel.pairingRecord?.validationStatus == .unverified
        return (hasStablePairing || isCheckingImportedFile) && !canUseCurrentConnection
            && wifiAvailable == true && tunnelInterfacePresent == true && viewModel.suggestsPairingRecovery
    }

    private func networkStatusText(_ available: Bool?) -> String {
        guard let available else { return "检查中" }
        return available ? "已连接" : "未连接"
    }

    private var tunnelStatusText: String {
        if verifiedConnection?.usesLocalLoopback == true, tunnelInterfacePresent != true {
            return "已连接"
        }
        return networkStatusText(tunnelInterfacePresent)
    }

    private var connectionHintGuidance: String {
        connectionResultHint ?? "等待验证设备连接"
    }

    private var connectionResultHint: String? {
        if let warning = connectionWarning { return warning }
        guard let wifi = wifiAvailable, let loopback = tunnelInterfacePresent else { return nil }
        if viewModel.pairingRecord?.isPaired != true {
            if let hint = SettingsViewModel.missingFirstPairingConditions(wifi: wifi, loopback: loopback) {
                return hint
            }
            if viewModel.pairingRecord != nil {
                if presentationPolicy.showsDesktopAssistant,
                   case let .failed(failure) = viewModel.diagnosticState {
                    return manualCheckFailureHint(failure)
                }
                return "配对信息已保存，正在检查设备连接"
            }
            return presentationPolicy.usesPhonePairing
                ? "请点「开始设备配对」"
                : "请用电脑上的 iLoader 导出配对文件，再回到这里导入"
        }
        if let missingConnectionHint { return missingConnectionHint }
        if isWiFiVerified { return "可启动 Wi‑Fi 签名与续签" }
        if case let .failed(failure) = viewModel.diagnosticState,
           (wifi && loopback) || (runsConnectionDiagnosticOnAppear && canStartCellularWorkflow && !isCellularVerified) {
            return manualCheckFailureHint(failure)
        }
        if canStartCellularWorkflow { return "可启动蜂窝签名与续签" }
        if wifi && loopback {
            return "正在检查设备连接…"
        }
        return nil
    }

    private var missingConnectionHint: String? {
        guard viewModel.pairingRecord?.isPaired == true,
              let wifi = wifiAvailable, let loopback = tunnelInterfacePresent else { return nil }
        if wifi {
            return loopback ? nil : "Wi‑Fi 已连接，请开启回环工具"
        }
        guard let cellular = cellularAvailable else { return nil }
        if cellular {
            return loopback || hasVerifiedLoopback ? nil : "蜂窝已连接，请开启回环工具"
        }
        guard !isSuppressingOfflineHint else { return nil }
        return loopback
            ? "请连接 Wi‑Fi 或开启蜂窝数据"
            : "请连接 Wi‑Fi 或开启蜂窝数据，再开启回环工具"
    }

    private var automaticConnectionHint: String? {
        guard scenePhase == .active, viewModel.alertFailure == nil,
              manualCheckRequest == nil, !isCheckingPairingConditions, !viewModel.isWaitingForManualConnectionCheck,
              !isFileImporterPresented, !viewModel.isImportingPairingFile, !isPairingExportWarningPresented,
              !isPairingFileExporterPresented else { return nil }
        if isPhonePairingWaiting {
            switch viewModel.phonePairingState {
            case .waitingForSystemConfirmation, .showingCode: return phonePresentation.detail
            case .preparing, .requestingLocalNetwork: return nil
            default: break
            }
        }
        return connectionResultHint
    }

    private func monitorOfflineHintSuppression() async {
        guard scenePhase == .active, wifiAvailable == false, cellularAvailable == false else {
            isSuppressingOfflineHint = false
            return
        }
        while !Task.isCancelled {
            let switching = await SealAppEnvironment.container?.appsViewModel.isTemporarilySwitchingCellularForDeviceWork() == true
            guard !Task.isCancelled else { return }
            isSuppressingOfflineHint = switching
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }

    private func presentAutomaticConnectionHint() async {
        guard let message = automaticConnectionHint, message != lastAutomaticConnectionHint,
              presentedConnectionHint == nil else { return }
        do { try await Task.sleep(for: .milliseconds(550)) }
        catch { return }
        if wifiAvailable == false, cellularAvailable == false,
           await SealAppEnvironment.container?.appsViewModel.isTemporarilySwitchingCellularForDeviceWork() == true { return }
        guard !Task.isCancelled, automaticConnectionHint == message,
              message != lastAutomaticConnectionHint, presentedConnectionHint == nil else { return }
        lastAutomaticConnectionHint = message
        presentConnectionHint(message)
    }

    private func presentConnectionHint(_ message: String) {
        presentedConnectionHint = (message, .now.advanced(by: .seconds(5)))
    }

    private var connectionWarning: String? {
        let pairingInstruction = presentationPolicy.usesPhonePairing
            ? "请重新配对这台 iPhone" : "请重新导入这台 iPhone 的配对文件"
        if shouldSuggestPairingRecovery { return pairingInstruction }
        switch viewModel.pairingRecord?.validationStatus {
        case .credentialsRejected, .fileUnreadable, .deviceMismatch:
            return pairingInstruction
        default:
            if case let .failed(failure) = viewModel.diagnosticState, failure.action == .repairPairing {
                return pairingInstruction
            }
            return nil
        }
    }

    private func manualCheckFailureHint(_ failure: ImportFailure) -> String {
        if let connectionWarning { return connectionWarning }
        if let missingConnectionHint { return missingConnectionHint }
        if tunnelInterfacePresent == true, presentationPolicy.showsDesktopAssistant,
           DeviceChannelTransientPolicy.isTransientChannelFailure(failure) {
            return "请解锁 iPhone，重连回环工具并检查隧道 IP 后重试"
        }
        if tunnelInterfacePresent == true, failure.condition == .tunnelUnavailable {
            return "回环已连接，请解锁 iPhone 后重试"
        }
        return failure.userReason
    }

    private func readTunnelInterface() {
        let present = DeviceTunnelLink.isInterfacePresent
        if present != observedTunnelInterface { observedTunnelInterface = present }
    }

    private func observeNetworkInterface(_ interface: NWInterface.InterfaceType) async {
        let monitor = NWPathMonitor(requiredInterfaceType: interface)
        defer { monitor.cancel() }
        let updates = AsyncStream<Bool>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied && path.usesInterfaceType(interface))
            }
            monitor.start(queue: DispatchQueue(label: "Seal.DeviceSettingsNetwork"))
        }
        for await available in updates {
            guard !Task.isCancelled else { break }
            let changed: Bool
            switch interface {
            case .wifi:
                changed = wifiAvailable != available
                wifiAvailable = available
            case .cellular:
                changed = cellularAvailable != available
                cellularAvailable = available
            default: continue
            }
            readTunnelInterface()
            if changed {
                networkRevision += 1
                let name = interface == .wifi ? "Wi‑Fi" : "蜂窝"
                await viewModel.recordNetworkStep("设备页已读取\(name)状态",
                    wifi: wifiAvailable, cellular: cellularAvailable)
            }
        }
    }

    private var acquisitionGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接设备")
                .font(.headline)
                .singleLine()
            if firstRunFocus?.step == .pairing {
                ForEach(Array(SealPairingGuide.computerSteps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("电脑端生成配对文件后，可在此导入或由助手自动写入。")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
            Text("Seal 仅支持 iOS 17.4 及以上。")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .sealContentCard(.standard)
    }

    private var pairingFileActions: some View {
        VStack(spacing: 12) {
            connectionRecoveryAction
            Button {
                isFileImporterPresented = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                    if viewModel.isImportingPairingFile {
                        Text("正在导入配对文件…").singleLine()
                    } else {
                        Text(connectionRecovery == .repair ? "重新导入配对文件" : "导入配对文件").singleLine()
                    }
                }
            }
            .sealPrimaryAction(cornerRadius: 12)
            .disabled(viewModel.isImportingPairingFile)
            .sealFirstRunHighlight(
                firstRunFocus?.step == .pairing && viewModel.pairingRecord?.isPaired != true,
                step: .pairing
            )

            if viewModel.pairingRecord != nil {
                Button {
                    isPairingExportWarningPresented = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.up")
                        Text("导出配对文件").singleLine()
                    }
                }
                .sealOutlineAction(cornerRadius: 12)
            }
        }
    }

    private func preparePairingFileExport() {
        Task {
            guard let data = await viewModel.pairingFileDataForExport() else { return }
            pairingExportDocument = PairingExportDocument(data: data)
            isPairingFileExporterPresented = true
        }
    }

    private var heroIcon: String {
        if shouldSuggestPairingRecovery { return "exclamationmark.triangle.fill" }
        guard let status = viewModel.pairingRecord?.validationStatus else {
            return "iphone.badge.exclamationmark"
        }
        switch status {
        case .verified:
            return canUseCurrentConnection ? "checkmark.circle.fill" : "network"
        case .validating: return "arrow.triangle.2.circlepath"
        case .unverified: return "clock.badge.checkmark"
        case .deviceMismatch, .fileUnreadable, .credentialsRejected: return "exclamationmark.triangle.fill"
        }
    }

    private var heroColor: Color {
        if shouldSuggestPairingRecovery { return .sealWarning }
        guard let status = viewModel.pairingRecord?.validationStatus else { return .sealWarning }
        switch status {
        case .verified:
            return canUseCurrentConnection ? .sealSuccess : .sealAccent
        case .validating: return .sealAccent
        case .unverified: return .sealWarning
        case .deviceMismatch, .fileUnreadable, .credentialsRejected: return .sealDanger
        }
    }

    private var heroTitle: String {
        shouldSuggestPairingRecovery ? "设备连接未就绪" : phonePairingStatusText
    }

    private var heroSubtitle: String { connectionHintGuidance }

}

private struct PairingExportDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "mobiledevicepairing") ?? .propertyList
    static var readableContentTypes: [UTType] { [contentType, .propertyList] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
