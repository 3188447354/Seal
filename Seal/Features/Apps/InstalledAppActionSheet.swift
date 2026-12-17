import SwiftUI
import UIKit
import StikJIT

struct InstalledAppActionSheet: View {
    let app: AppRecord
    @ObservedObject var viewModel: AppsViewModel
    @ObservedObject var settingsViewModel: SettingsViewModel
    let onRenew: () -> Void
    let onAddAccount: () -> Void
    let onImport: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.sealFirstRunFocus) private var firstRunFocus

    private var highlightsSealRenewal: Bool {
        app.isSeal && firstRunFocus?.step == .renewSeal
    }
    @Environment(\.scenePhase) private var scenePhase

    @State private var jitPhase: JITPhase = .idle
    @State private var showJITScripts = false
    @State private var selectedScript: JITScriptLibrary.Choice = .automatic
    @State private var jitFailure: ImportFailure?
    @State private var pendingJITFailure: ImportFailure?
    /// 每次开启用一个新的 ID；取消后旧任务的结果不再回写界面。
    @State private var jitRunID = UUID()
    @State private var jitPhaseStartedAt = Date()
    /// 闪电本体的缩放；电弧与火花由 Canvas 绘制。
    @State private var boltScale: CGFloat = 1

    var body: some View {
        SealDrawer(title: isDistributionSignedSeal ? "签名状态" : "应用操作", heightTier: .standard) {
            VStack(alignment: .leading, spacing: 16) {
                appHeader
                signingSummaryCard
                if isSealBootstrap {
                    Text(viewModel.hasUsableRenewalAccount(for: app)
                         ? AppSigningPresentationHelpers.firstSealRenewalNote
                         : "请先添加签名 Seal 的 Apple ID，再续签 Seal 一次。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                if app.needsIPAImport && !isDistributionSignedSeal {
                    Text(app.usesImportedSigningCertificate
                         ? "请导入对应 IPA，再选择可为此应用签名的证书。"
                         : "请导入对应 IPA，再选择签名账号或证书。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                if !isDistributionSignedSeal, let note = AppSigningPresentationHelpers.pendingUpdateNote(
                    for: app,
                    runningVersion: Version.current
                ) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Color.sealTextSecondary)
                            .singleLine()
                    }
                    .padding(.horizontal, 4)
                }
            }
            .task {
                guard isRunningSeal, !isDistributionSignedSeal else { return }
                await settingsViewModel.refreshSelfManagementState()
            }
            .padding(.bottom, 12)
        } footer: {
            VStack(spacing: 10) {
                if isDistributionSignedSeal {
                    Button("关闭") { dismiss() }
                        .sealPrimaryAction(cornerRadius: 14)
                } else if isSealBootstrap {
                    if viewModel.hasUsableRenewalAccount(for: app) {
                        Button("续签 Seal") {
                            dismiss()
                            onRenew()
                        }
                        .sealPrimaryAction(cornerRadius: 14)
                        .sealFirstRunHighlight(highlightsSealRenewal, step: .renewSeal)
                    } else {
                        Button("添加 Apple ID") {
                            dismiss()
                            onAddAccount()
                        }
                        .sealPrimaryAction(cornerRadius: 14)
                    }
                } else if !app.needsIPAImport || viewModel.canRenewProfileOnlyWithoutIPA(app) {
                    Button(app.usesImportedSigningCertificate ? "重新签名" : AppSigningPresentationHelpers.renewNowAction) {
                        dismiss()
                        onRenew()
                    }
                    .sealPrimaryAction(cornerRadius: 14)
                    .sealFirstRunHighlight(highlightsSealRenewal, step: .renewSeal)
                }
                if !app.isSeal, !app.needsIPAImport, !app.usesImportedSigningCertificate,
                   !app.requiresExplicitRecoveredSigningAccount {
                    Button("重新签名并覆盖安装") {
                        dismiss()
                        Task { await viewModel.beginRenewalDirectly(for: app, requiresFullReinstall: true) }
                    }
                    .sealOutlineAction(cornerRadius: 14)
                }
                if app.needsIPAImport && !isDistributionSignedSeal {
                    Button("导入 IPA") {
                        onImport()
                    }
                    .sealPrimaryAction(cornerRadius: 14)
                }
            }
        }
        .task(id: JITEligibility.Install(app)) {
            selectedScript = JITScriptLibrary.assignment(for: jitBundleIdentifier)
            await viewModel.refreshLocalJITPermission(for: app)
        }
        .sheet(isPresented: $showJITScripts) {
            JITScriptManager(appName: app.displayName, bundleID: jitBundleIdentifier, selection: $selectedScript)
        }
        .alert(item: $jitFailure) { failure in
            Alert(
                title: Text(failure.title),
                message: Text([failure.reason, failure.recovery]
                    .filter { $0.isEmpty == false }
                    .joined(separator: "\n")),
                dismissButton: .default(Text("知道了"))
            )
        }
        .onDisappear {
            // 关掉抽屉等同放弃当前 JIT：立即释放租约，别让下一个功能被挡住。
            // 启动目标 App 会让 Seal 进入后台；不能把这次系统切换误判为用户关闭抽屉。
            if scenePhase == .active, (jitPhase == .working || jitPhase == .handoff) { cancelJIT() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if let failure = pendingJITFailure {
                pendingJITFailure = nil
                jitFailure = failure
            } else if jitPhase == .done {
                presentJITSuccess(runID: jitRunID)
            }
        }
    }

    private var isDistributionSignedSeal: Bool {
        app.isSeal && !app.usesImportedSigningCertificate && ProvisioningProfileReader.runningSealDistribution != nil
    }

    private var isRunningSeal: Bool {
        SelfAppRecordSelection.matchesSealBundleIdentifier(Bundle.main.bundleIdentifier ?? "", record: app)
    }

    private var isSealBootstrap: Bool {
        isRunningSeal && !app.usesImportedSigningCertificate && !isDistributionSignedSeal && !app.needsIPAImport &&
            settingsViewModel.hasResolvedSelfManagement && !settingsViewModel.isSelfManagementLoading &&
            settingsViewModel.selfManagement.state == .externalBootstrap
    }

    private var appHeader: some View {
        HStack(spacing: 14) {
            icon(size: 56)
            VStack(alignment: .leading, spacing: 5) {
                Text(app.displayName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(app.needsIPAImport ? "v\(app.version) · 设备已安装" : "v\(app.version) · \(app.size.sealFormattedByteCount)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
            Spacer(minLength: 0)
            if canEnableJIT {
                jitBoltButton
            }
        }
    }

    private var signingSummaryCard: some View {
        VStack(spacing: 0) {
            if isDistributionSignedSeal {
                metadataRow("签名方式", ProvisioningProfileReader.runningSealDistribution?.title ?? "分发签名")
                Divider().padding(.leading, 14)
            } else if app.usesImportedSigningCertificate {
                metadataRow("签名方式", "付费证书")
                Divider().padding(.leading, 14)
                ImportedCertificateNameRow(app: app) { name in
                    if let name {
                        metadataRow("证书名称", name)
                    } else if !isRunningSeal, let serial = app.certificateSerialNumber, !serial.isEmpty {
                        metadataRow("证书序列号", serial, usesMiddleTruncation: true)
                    } else {
                        metadataRow("证书名称", "未找回")
                    }
                }
                Divider().padding(.leading, 14)
            } else {
                metadataRow("签名账户", accountSummary)
                Divider().padding(.leading, 14)
                metadataRow("本机私钥", certificateStatus, valueColor: certificateStatusColor)
                Divider().padding(.leading, 14)
            }
            metadataRow("描述文件", profileStatusSummary, valueColor: profileStatusColor)
            Divider().padding(.leading, 14)
            metadataRow("有效期至", expirySummary, valueColor: expiryColor)
            Divider().padding(.leading, 14)
            metadataRow("Bundle ID", bundleIDSummary, usesMiddleTruncation: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .sealContentCard(.standard)
    }

    private func metadataRow(
        _ title: String,
        _ value: String,
        valueColor: Color = Color.sealTextSecondary,
        usesMiddleTruncation: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.primary)
                .layoutPriority(1)
            Spacer(minLength: 12)
            Text(value)
                .sealBackgroundPrivacy(title == "签名账户" || title == "Apple ID")
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(usesMiddleTruncation ? .middle : .tail)
                .minimumScaleFactor(0.68)
                .allowsTightening(true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func icon(size: CGFloat) -> some View {
        Group {
            if let image = viewModel.decodedIcon(for: app.id) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                AppIconFallbackView(
                    title: app.displayName
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityHidden(true)
    }

    private var accountSummary: String {
        viewModel.renewalAccountSummary(for: app)
    }

    private var certificateStatus: String {
        if isRunningSeal, let saved = settingsViewModel.sealSignerHasKey {
            return saved ? "已保存" : "未保存"
        }
        return switch viewModel.localCertificateAvailability(for: app) {
        case .ready: "可用"
        case .missingPrivateKey: "未保存"
        case .undetermined: "未知"
        }
    }

    private var certificateStatusColor: Color {
        if isRunningSeal, let saved = settingsViewModel.sealSignerHasKey {
            return saved ? .sealSuccess : .sealWarning
        }
        return switch viewModel.localCertificateAvailability(for: app) {
        case .ready: .sealSuccess
        case .missingPrivateKey: .sealWarning
        case .undetermined: .sealTextSecondary
        }
    }

    private var bundleIDSummary: String {
        app.mappedBundleIdentifier ?? app.preferredBundleIdentifier ?? app.originalBundleIdentifier
    }

    private var profileStatus: ProfileDisplayStatus {
        AppSigningPresentationHelpers.profileStatus(for: app)
    }

    private var profileStatusSummary: String {
        profileStatus == .available ? "有效" : profileStatus.title
    }

    private var profileStatusColor: Color {
        profileStatus.tone.color
    }

    private var expirySummary: String {
        guard let date = AppSigningPresentationHelpers.effectiveExpirationDate(for: app) else { return "未记录" }
        return SealSettingsDateFormatter.string(from: date)
    }

    private var expiryColor: Color {
        profileStatus.tone.color
    }

    // MARK: - JIT

    private var canEnableJIT: Bool {
        let selection = JITEligibility.Install(app)
        return !isRunningSeal && viewModel.canEnableJIT(for: selection, requestedID: selection.bundleID)
    }

    private var jitBundleIdentifier: String { JITEligibility.Install(app).bundleID }

    private func selectScript(_ choice: JITScriptLibrary.Choice) {
        JITScriptLibrary.assign(choice, to: jitBundleIdentifier)
        selectedScript = choice
        startJIT()
    }

    /// 应用名右侧的闪电：主题色待机；点击后聚能；成功变金色并释放。
    private var jitBoltButton: some View {
        Button {
            if jitPhase == .working || jitPhase == .handoff {
                cancelJIT()
            } else if jitPhase == .idle {
                startJIT()
            }
        } label: {
            Image(systemName: "bolt.fill")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(
                    jitPhase == .done || jitPhase == .handoff || jitPhase == .launching
                        ? jitActiveColor
                        : Color.sealAccent
                )
                .scaleEffect(boltScale)
                .background {
                    JITElectricEffect(phase: jitPhase, startedAt: jitPhaseStartedAt)
                        .frame(width: 82, height: 82)
                        .allowsHitTesting(false)
                }
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
                .animation(.easeInOut(duration: 0.18), value: jitPhase)
        }
        .buttonStyle(.plain)
        .disabled(jitPhase == .launching || jitPhase == .done)
        .contextMenu {
            if jitPhase == .idle, StikJIT.isTXMPresent != false {
                Button {
                    selectScript(.automatic)
                } label: {
                    if selectedScript == .automatic { Label("自动选择", systemImage: "checkmark") }
                    else { Text("自动选择") }
                }
                ForEach(JITScriptLibrary.builtins, id: \.self) { name in
                    Button {
                        selectScript(.bundled(name))
                    } label: {
                        if selectedScript == .bundled(name) {
                            Label(JITScriptLibrary.title(name), systemImage: "checkmark")
                        } else { Text(JITScriptLibrary.title(name)) }
                    }
                }
                if case .local(let name, _) = selectedScript {
                    Button { startJIT() } label: { Label(name, systemImage: "checkmark") }
                }
                Divider()
                Button("管理脚本") { showJITScripts = true }
            }
        }
        .accessibilityLabel(
            jitPhase == .working || jitPhase == .handoff
                ? "取消开启 JIT"
                : jitPhase == .launching
                    ? "正在为\(app.displayName)开启 JIT"
                    : jitPhase == .done ? "JIT 已启用" : "为\(app.displayName)开启 JIT"
        )
        .accessibilityHint(
            jitPhase == .launching ? "正在等待设备返回 JIT 结果"
                : jitPhase == .idle && StikJIT.isTXMPresent != false ? "长按可选择或管理脚本" : ""
        )
    }

    private var jitActiveColor: Color {
        Color(red: 0.96, green: 0.70, blue: 0.12)
    }

    private func setJITPhase(_ phase: JITPhase) {
        jitPhase = phase
        jitPhaseStartedAt = Date()
    }

    /// 充能先显示蓝白电弧；金色交接动画播完后才调用会启动目标 App 的 JIT 链路。
    private func beginChargeAnimation() {
        setJITPhase(.working)
        boltScale = 0.94
        withAnimation(.easeInOut(duration: 0.34).repeatForever(autoreverses: true)) {
            boltScale = 1.09
        }
    }

    /// 交接态是“即将切换到目标 App”，不是 JIT 成功回执。
    private func beginHandoffAnimation() {
        setJITPhase(.handoff)
        boltScale = 0.78
        withAnimation(.spring(response: 0.28, dampingFraction: 0.46)) {
            boltScale = 1.2
        }
    }

    private func resetJITAnimation() {
        withAnimation(.easeOut(duration: 0.2)) {
            boltScale = 1
        }
    }

    /// 隐藏进度并忽略本轮 UI 回调。底层调试会话完成后释放设备操作租约。
    private func cancelJIT() {
        jitRunID = UUID()
        setJITPhase(.idle)
        resetJITAnimation()
    }

    /// 成功结果若在目标 App 前台期间返回，延迟到用户回到 Seal 时展示完整金色释放。
    private func presentJITSuccess(runID: UUID) {
        guard scenePhase == .active, jitRunID == runID, jitPhase == .done else { return }
        setJITPhase(.done)
        boltScale = 0.78
        withAnimation(.spring(response: 0.3, dampingFraction: 0.48)) {
            boltScale = 1.12
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1450))
            guard scenePhase == .active, jitRunID == runID, jitPhase == .done else { return }
            setJITPhase(.idle)
            resetJITAnimation()
        }
    }

    private func startJIT() {
        guard canEnableJIT, jitPhase == .idle else { return }
        pendingJITFailure = nil
        beginChargeAnimation()
        let install = JITEligibility.Install(app)
        let displayName = app.displayName
        let runID = UUID()
        jitRunID = runID
        Task { @MainActor in
            // 先完整播放蓝白电弧与金色交接，再调用 JIT；底层会启动目标进程，
            // 因此在启动前切到持续金色的 launching 态，不能在调用前重置回蓝色。
            try? await Task.sleep(for: .milliseconds(560))
            guard jitPhase == .working, jitRunID == runID else { return }
            beginHandoffAnimation()
            try? await Task.sleep(for: .milliseconds(560))
            guard jitPhase == .handoff, jitRunID == runID else { return }
            setJITPhase(.launching)
            let failure = await viewModel.enableJIT(
                bundleIdentifier: install.bundleID,
                appName: displayName,
                expectedInstall: install
            )
            guard jitRunID == runID else { return }
            if let failure {
                setJITPhase(.idle)
                resetJITAnimation()
                if scenePhase == .active {
                    jitFailure = failure
                } else {
                    pendingJITFailure = failure
                }
            } else {
                setJITPhase(.done)
                if scenePhase == .active { presentJITSuccess(runID: runID) }
            }
        }
    }
}

private enum JITPhase: Equatable { case idle, working, handoff, launching, done }

/// 透明叠层，不画圆环；分叉电弧以蓝色辉光和白色亮芯绘制。
private struct JITElectricEffect: View {
    let phase: JITPhase
    let startedAt: Date

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: phase == .idle)) { timeline in
            Canvas { context, size in
                let elapsed = max(0, timeline.date.timeIntervalSince(startedAt))
                drawEffect(elapsed: elapsed, size: size, context: &context)
            }
        }
        .accessibilityHidden(true)
    }

    private func drawEffect(elapsed: TimeInterval, size: CGSize, context: inout GraphicsContext) {
        guard phase != .idle else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let blue = Color(red: 0.20, green: 0.63, blue: 1.0)
        let gold = Color(red: 1.0, green: 0.72, blue: 0.19)
        let frame = Int(elapsed * 32)

        switch phase {
        case .idle:
            return
        case .working:
            for index in 0..<5 {
                let angle = Double(index) * .pi * 2 / 5
                    + Double(noise(index + 80, 1) - 0.5) * 1.05
                    + sin(elapsed * 5 + Double(index)) * 0.14
                let startRadius = 8 + noise(index + 2, frame) * 7
                let endRadius = 27 + noise(index + 12, frame) * 18
                let start = point(center, angle: angle, radius: startRadius)
                let end = point(center, angle: angle, radius: endRadius)
                let bolt = lightning(from: start, to: end, seed: index, frame: frame)
                stroke(bolt, color: blue, alpha: 0.5 + noise(index + 20, frame) * 0.5, width: 1.0, context: &context)

                let branchCount = noise(index + 90, frame) > 0.5 ? 2 : 1
                for branch in 0..<branchCount {
                    let branchIndex = min(bolt.count - 2, max(1, Int(Double(bolt.count) * (0.34 + Double(noise(index + branch + 40, frame)) * 0.4))))
                    let origin = bolt[branchIndex]
                    let side = noise(index + branch + 55, frame) > 0.5 ? 1.0 : -1.0
                    let branchAngle = angle + side * (0.48 + Double(noise(index + branch + 70, frame)) * 0.62)
                    let branchEnd = point(origin, angle: branchAngle, radius: 7 + noise(index + branch + 100, frame) * 12)
                    let twig = lightning(from: origin, to: branchEnd, seed: index + branch + 30, frame: frame)
                    stroke(twig, color: blue, alpha: 0.46, width: 0.65, context: &context)
                }
                if noise(index + 50, frame) > 0.38 {
                    spark(at: end, angle: angle + .pi, color: blue, size: 2.0, context: &context)
                }
            }
        case .handoff:
            let fade = max(0.15, 1 - elapsed / 0.55)
            for index in 0..<9 {
                let angle = Double(index) * .pi * 2 / 9 + Double(noise(index + 12, 2) - 0.5) * 0.8
                let start = point(center, angle: angle, radius: 6 + noise(index + 22, 3) * 7)
                let end = point(center, angle: angle, radius: 24 + noise(index + 32, 4) * 18)
                let bolt = lightning(from: start, to: end, seed: index + 100, frame: frame)
                stroke(bolt, color: gold, alpha: fade, width: 0.9, context: &context)
                if index.isMultiple(of: 2), bolt.count > 4 {
                    let origin = bolt[bolt.count / 2]
                    let branchAngle = angle + (index.isMultiple(of: 4) ? 0.8 : -0.8)
                    let branchEnd = point(origin, angle: branchAngle, radius: 9 + noise(index + 50, frame) * 7)
                    let twig = lightning(from: origin, to: branchEnd, seed: index + 200, frame: frame)
                    stroke(twig, color: gold, alpha: fade * 0.75, width: 0.6, context: &context)
                }
                if index.isMultiple(of: 2) { spark(at: end, angle: angle, color: gold, size: 2.2, context: &context) }
            }
        case .launching:
            // 保持金色微电弧，直到 JIT 调用真实返回；系统切走时金色交接已经完整播完。
            for index in 0..<4 {
                let angle = Double(index) * .pi / 2 + sin(elapsed * 7 + Double(index)) * 0.12
                let start = point(center, angle: angle, radius: 9 + noise(index + 24, frame) * 4)
                let end = point(center, angle: angle, radius: 22 + noise(index + 34, frame) * 9)
                let bolt = lightning(from: start, to: end, seed: index + 400, frame: frame)
                let alpha = 0.36 + noise(index + 44, frame) * 0.34
                stroke(bolt, color: gold, alpha: alpha, width: 0.75, context: &context)
            }
        case .done:
            let progress = min(1, elapsed / 0.52)
            let fade = max(0, 1 - elapsed / 1.1)
            for index in 0..<10 {
                let angle = Double(noise(index + 300, 4)) * .pi * 2
                let distance = 8 + CGFloat(progress) * (18 + noise(index + 310, 7) * 24)
                let end = point(center, angle: angle, radius: distance)
                spark(at: end, angle: angle, color: gold, size: 1.7 + noise(index + 320, frame), context: &context, alpha: fade)
            }
        }
    }

    private func point(_ origin: CGPoint, angle: Double, radius: CGFloat) -> CGPoint {
        CGPoint(x: origin.x + CGFloat(cos(angle)) * radius, y: origin.y + CGFloat(sin(angle)) * radius)
    }

    private func noise(_ seed: Int, _ frame: Int) -> CGFloat {
        let value = sin(Double(seed) * 91.73 + Double(frame) * 0.037) * 43_758.5453
        return CGFloat(value - value.rounded(.down))
    }

    private func lightning(from start: CGPoint, to end: CGPoint, seed: Int, frame: Int) -> [CGPoint] {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        let segments = max(4, Int(distance / 6))
        var points = [start]
        for index in 1..<segments {
            let progress = CGFloat(index) / CGFloat(segments)
            let jitter = (noise(seed * 31 + index, frame) - 0.5) * min(13, distance * 0.3)
            points.append(CGPoint(
                x: start.x + dx * progress - dy / distance * jitter,
                y: start.y + dy * progress + dx / distance * jitter
            ))
        }
        points.append(end)
        return points
    }

    private func stroke(_ points: [CGPoint], color: Color, alpha: CGFloat, width: CGFloat, context: inout GraphicsContext) {
        guard points.count > 1 else { return }
        var path = Path()
        path.move(to: points[0])
        for point in points.dropFirst() { path.addLine(to: point) }
        context.stroke(path, with: .color(color.opacity(Double(alpha * 0.22))), style: StrokeStyle(lineWidth: width * 4.2, lineCap: .round, lineJoin: .round))
        context.stroke(path, with: .color(color.opacity(Double(alpha * 0.78))), style: StrokeStyle(lineWidth: width * 1.5, lineCap: .round, lineJoin: .round))
        context.stroke(path, with: .color(.white.opacity(Double(alpha * 0.95))), style: StrokeStyle(lineWidth: max(0.55, width * 0.42), lineCap: .round, lineJoin: .round))
    }

    private func spark(at point: CGPoint, angle: Double, color: Color, size: CGFloat, context: inout GraphicsContext, alpha: CGFloat = 1) {
        let tail = size * 2.7
        var streak = Path()
        streak.move(to: CGPoint(x: point.x - CGFloat(cos(angle)) * tail, y: point.y - CGFloat(sin(angle)) * tail))
        streak.addLine(to: point)
        context.stroke(streak, with: .color(.white.opacity(Double(alpha))), style: StrokeStyle(lineWidth: max(0.65, size * 0.55), lineCap: .round))
        var core = Path()
        core.addEllipse(in: CGRect(x: point.x - size * 0.35, y: point.y - size * 0.35, width: size * 0.7, height: size * 0.7))
        context.fill(core, with: .color(color.opacity(Double(alpha))))
    }
}
