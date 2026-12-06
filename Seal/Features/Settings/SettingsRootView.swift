import Combine
import SwiftUI
import UIKit

struct SettingsRootView: View {
    @ObservedObject var viewModel: SettingsViewModel
    let relatedApps: [AppRecord]
    let relatedAppIcons: [UUID: Data]
    let certificateExportHandler: CertificateExportHandler
    let onAppearanceThemeRequested: () -> Void
    @ObservedObject var updateCoordinator: UpdatePresentationCoordinator
    let onFirstRunAccountDismissed: () -> Void
    let onResumeFirstRun: () -> Void
    let onPauseFirstRun: () -> Void
    /// 首次设置最后一步（阅读使用指南）完成 / 跳过的结算回调；两者最终状态一致。
    var onFirstRunGuideFinished: (() -> Void)? = nil
    var onFirstRunGuideSkipped: (() -> Void)? = nil
    @Environment(\.sealFirstRunFocus) private var firstRunFocus

    @State private var navigationPath = NavigationPath()
    @State private var isAddingAccount = false
    @State private var isOpeningStorage = false
    @State private var clientConfiguration: SealClientConfiguration?

    @AppStorage("appearance.mode") private var appearanceRawValue = SealAppearance.system.rawValue
    @AppStorage("appearance.accent") private var accentRawValue = SealAccentTheme.system.rawValue
    @AppStorage(SealAccentTheme.customHexStorageKey) private var customAccentHex = SealAccentTheme.defaultCustomHex

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    if let focus = firstRunFocus {
                        firstRunBanner(focus)
                    }

                    settingsSection("签名") {
                        settingsLink(value: SettingsRoute.pairing) {
                            settingsRow(
                                title: "设备",
                                value: devicePairingSummary,
                                icon: "iphone",
                                showsChevron: true
                            )
                        }
                        sectionDivider

                        settingsLink(value: SettingsRoute.account) {
                            settingsRow(
                                title: "Apple ID",
                                value: nil,
                                icon: "person.crop.circle",
                                showsChevron: true
                            )
                        }
                        sectionDivider

                        settingsLink(value: SettingsRoute.certificates) {
                            settingsRow(
                                title: "签名证书",
                                value: nil,
                                icon: "rectangle.stack.person.crop",
                                showsChevron: true
                            )
                        }
                    }

                    settingsSection("到期提醒") {
                        Toggle(isOn: Binding(
                            get: { viewModel.notificationsEnabled },
                            set: { enabled in
                                Task { await viewModel.setNotificationsEnabled(enabled) }
                            }
                        )) {
                            settingsRow(
                                title: "提前 24 小时提醒",
                                value: nil,
                                icon: "bell.badge",
                                showsChevron: false,
                                iconColor: .orange
                            )
                        }
                        .tint(.sealAccent)

                        if viewModel.notificationsEnabled {
                            sectionDivider
                            settingsRow(
                                title: "下次提醒",
                                value: notificationReminderText,
                                icon: "clock",
                                showsChevron: false,
                                iconColor: .orange
                            )
                        }
                    }

                    settingsSection("管理") {
                        Button(action: onAppearanceThemeRequested) {
                            settingsRow(
                                title: "外观与主题",
                                value: "\(currentAppearanceTitle) · \(currentAccentTitle)",
                                icon: "circle.lefthalf.filled",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        sectionDivider

                        NavigationLink { WidgetBackgroundSettingsView() } label: {
                            settingsRow(
                                title: "小组件背景",
                                value: nil,
                                icon: "rectangle.on.rectangle",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        sectionDivider

                        Button {
                            guard !isOpeningStorage else { return }
                            if viewModel.hasStorageUsageSnapshot {
                                navigationPath.append(SettingsRoute.storage)
                            } else {
                                isOpeningStorage = true
                                Task {
                                    defer { isOpeningStorage = false }
                                    await viewModel.refreshStorageUsage()
                                    navigationPath.append(SettingsRoute.storage)
                                }
                            }
                        } label: {
                            settingsRow(
                                title: "存储与清理",
                                value: viewModel.hasStorageUsageSnapshot
                                    ? viewModel.storageUsage.total.sealFormattedByteCount
                                    : nil,
                                icon: "internaldrive",
                                showsChevron: true,
                                iconColor: Color.sealAccent
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isOpeningStorage)
                        if let simulation = viewModel.locationSimulation {
                            sectionDivider
                            LocationSettingsLink(simulation: simulation) { status in
                                settingsLink(value: SettingsRoute.location) {
                                    settingsRow(title: "虚拟定位", value: status, icon: "location.circle", showsChevron: true)
                                }
                            }
                        }
                    }

                    settingsSection("帮助与支持") {
                        NavigationLink {
                            firstRunGuideDestination
                        } label: {
                            settingsRow(
                                title: "使用指南",
                                value: nil,
                                icon: "book.pages",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        sectionDivider

                        if let helpURL = clientConfiguration?.helpURL {
                            Link(destination: helpURL) {
                                settingsRow(title: "帮助中心", value: nil, icon: "questionmark.circle", showsChevron: true)
                            }
                            .buttonStyle(.plain)
                            sectionDivider
                        }
                        if let statusURL = clientConfiguration?.statusURL {
                            Link(destination: statusURL) {
                                settingsRow(title: "服务状态", value: nil, icon: "waveform.path", showsChevron: true)
                            }
                            .buttonStyle(.plain)
                            sectionDivider
                        }

                        NavigationLink { SealCommunityView() } label: {
                            settingsRow(
                                title: "加入社群",
                                value: nil,
                                icon: "person.3",
                                showsChevron: true,
                                iconColor: Color.sealAccent,
                                iconImage: "SealCommunityIcon"
                            )
                        }
                        .buttonStyle(.plain)
                        sectionDivider

                        NavigationLink { SupportSealView() } label: {
                            settingsRow(
                                title: "赞赏作者",
                                value: nil,
                                icon: "heart",
                                showsChevron: true,
                                iconColor: .red
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    settingsSection("诊断") {
                        NavigationLink { LogViewerView(viewModel: viewModel) } label: {
                            settingsRow(
                                title: "诊断日志",
                                value: nil,
                                icon: "doc.text",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    settingsSection("关于") {
                        NavigationLink { AboutView(updateCoordinator: updateCoordinator) } label: {
                            settingsRow(
                                title: "关于 Seal",
                                value: "版本 \(appVersion)",
                                icon: "info.circle",
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 34)
                .sealReadableWidth()
            }
            .navigationTitle("我的")
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .account:
                    CertificatesRootView(viewModel: viewModel, relatedApps: relatedApps)
                case .addAccount:
                    EmptyView()
                case .certificates:
                    SigningCertificateSettingsView(
                        viewModel: viewModel, relatedApps: relatedApps, relatedAppIcons: relatedAppIcons,
                        certificateExportHandler: certificateExportHandler
                    )
                case .accountDetail(let id):
                    if let account = viewModel.accounts.first(where: { $0.id == id }) {
                        AppleAccountDetailView(
                            account: account,
                            relatedApps: relatedApps,
                            viewModel: viewModel
                        )
                    }
                case .pairing:
                    PairingSettingsView(viewModel: viewModel, onPauseFirstRun: onPauseFirstRun)
                case .pairingDiagnostic:
                    PairingSettingsView(viewModel: viewModel, runsConnectionDiagnosticOnAppear: true)
                case .guide:
                    firstRunGuideDestination
                case .storage:
                    StorageMaintenanceView(viewModel: viewModel)
                case .location:
                    if let simulation = viewModel.locationSimulation {
                        LocationSimulationView(simulation: simulation, pairing: viewModel.pairingRecord) {
                            navigationPath.append(SettingsRoute.pairingDiagnostic)
                        }
                    }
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
                clientConfiguration = await SealClientConfigurationStore.shared.configuration()
            }
            .task {
                await viewModel.load()
            }
            .task {
                if !viewModel.hasStorageUsageSnapshot {
                    await viewModel.refreshStorageUsage()
                }
            }
            .onAppear {
                // 每次进页面都刷新通知状态（load 有 hasLoaded 守卫，二次进入不刷新）
                Task { await viewModel.refreshNotificationStatus() }
            }
            .refreshable {
                async let config = SealClientConfigurationStore.shared.configuration(force: true)
                await viewModel.load(force: true)
                clientConfiguration = await config
                await viewModel.refreshStorageUsage()
            }
            .onChange(of: viewModel.requestedRoute, initial: true) { _, route in
                guard let route else { return }
                viewModel.requestedRoute = nil
                if route == .addAccount {
                    isAddingAccount = true
                    return
                }
                if route == .pairing && firstRunFocus?.step == .pairing {
                    navigationPath = NavigationPath()
                }
                navigationPath.append(route)
            }
            .fullScreenCover(isPresented: $isAddingAccount, onDismiss: onFirstRunAccountDismissed) {
                AddAccountView(viewModel: viewModel)
            }
        }
        .sealScreenBackground()
    }

    /// 「使用指南」页的统一构造：首次设置走到 `.guide` 这步时，
    /// 从横幅 / 路由两条入口进来都带引导态与完成回调。
    private var firstRunGuideDestination: some View {
        SigningAndRenewalGuideView(
            isGuideActive: firstRunFocus?.step == .guide,
            onGuideComplete: onFirstRunGuideFinished,
            onGuideSkip: onFirstRunGuideSkipped
        )
    }

    /// 首次设置进行中，「我的」页顶部跟随显示当前步骤与操作提示；
    /// 提示与高亮徽标序号对应，点击回到该步骤。
    private func firstRunBanner(_ focus: SealFirstRunFocus) -> some View {
        let usesPhonePairing = PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).usesPhonePairing
        return Button(action: onResumeFirstRun) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("首次设置 · \(focus.step.number)/\(SealFirstRunStep.allCases.count) · \(focus.step.title)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.sealAccent)
                    Text(focus.step.hint(usesPhonePairing: usesPhonePairing))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .sealContentCard(.prominent)
        }
        .buttonStyle(.plain)
    }

    private var currentAppearanceTitle: String {
        (SealAppearance(rawValue: appearanceRawValue) ?? .system).title
    }

    private var currentAccentTitle: String {
        return (SealAccentTheme(rawValue: accentRawValue) ?? .system).title
    }

    private func appearanceIcon(_ appearance: SealAppearance) -> String {
        switch appearance {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
                .padding(.leading, 8)
            VStack(spacing: 0, content: content)
                .padding(.horizontal, 16)
                .sealContentCard(.standard)
        }
    }

    private func settingsLink<Label: View>(
        value: SettingsRoute,
        @ViewBuilder label: () -> Label
    ) -> some View {
        NavigationLink(value: value, label: label)
            .buttonStyle(.plain)
    }

    private func settingsRow(
        title: String,
        value: String?,
        icon: String,
        showsChevron: Bool,
        iconColor: Color = Color.sealAccent,
        iconImage: String? = nil,
        preservesIconImageColors: Bool = false
    ) -> some View {
        HStack(spacing: 16) {
            if let iconImage {
                Image(iconImage)
                    .resizable()
                    .renderingMode(preservesIconImageColors ? .original : .template)
                    .aspectRatio(contentMode: preservesIconImageColors ? .fill : .fit)
                    .frame(
                        width: preservesIconImageColors ? 28 : 20,
                        height: preservesIconImageColors ? 28 : 20
                    )
                    .clipShape(RoundedRectangle(cornerRadius: preservesIconImageColors ? 8 : 0))
                    .foregroundStyle(iconColor)
                    .frame(width: 34)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 34)
            }
            Text(title)
                .foregroundStyle(.primary)
                .singleLine()
                .font(.system(size: 16, weight: .medium))
            Spacer(minLength: 12)
            if let value {
                Text(value)
                    .foregroundStyle(Color.sealTextSecondary)
                    .font(.system(size: 16, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    // 「计算中」→真值同位替换：数字滚动＋短淡入，不跳变。
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.25), value: value)
                    .allowsTightening(true)
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 0, alignment: .trailing)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var sectionDivider: some View {
        Divider().padding(.leading, 50)
    }

    private var accountSummary: String {
        if let account = viewModel.activeAccount { return viewModel.fullEmail(for: account) }
        if viewModel.accounts.isEmpty { return "未添加" }
        return "请选择"
    }

    private var certificateSummary: String {
        guard let account = viewModel.activeAccount else { return "不可用" }
        let serial = account.selectedCertificateSerialNumber
            ?? account.certificateSerialNumber
        guard serial != nil else { return "签名时创建" }
        return "本机可用"
    }

    private var devicePairingSummary: String {
        guard let pairing = viewModel.pairingRecord else { return "未导入" }
        return pairing.validationStatus.title
    }

    private var notificationReminderText: String {
        guard viewModel.notificationsEnabled else { return "关" }
        let status = viewModel.notificationStatus
        if let failure = status.schedulingFailure, failure.isEmpty == false {
            return "设置失败"
        }
        guard status.authorization == .allowed else {
            return status.authorization == .denied ? "权限关闭" : "等待授权"
        }
        guard status.soundEnabled else {
            return "声音关闭"
        }
        guard let nextDate = status.nextReminderDate else {
            return "暂无提醒"
        }
        return SealSettingsDateFormatter.string(from: nextDate)
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }
}

@MainActor
private func sectionTitle(_ title: String) -> some View {
    Text(title)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Color.sealTextSecondary)
        .singleLine()
}


struct AppearanceThemeSheet: View {
    @Binding var appearanceRawValue: String
    @Binding var accentRawValue: String
    @Binding var customAccentHex: String
    let onCustomColorRequested: () -> Void

    var body: some View {
        SealDrawer(title: "\u{5916}\u{89C2}\u{4E0E}\u{4E3B}\u{9898}", heightTier: .compact) {
            VStack(spacing: 14) {
                appearanceCard
                accentCard
            }
            .padding(.bottom, 12)
        }
    }

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            drawerSectionTitle("\u{5916}\u{89C2}")
            appearanceSegment
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .sealContentCard(.compact)
    }

    private var accentCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            drawerSectionTitle("\u{4E3B}\u{9898}\u{8272}")
            accentThemeGrid
            customAccentButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .sealContentCard(.compact)
    }

    private var appearanceSegment: some View {
        HStack(spacing: 4) {
            ForEach(SealAppearance.allCases) { item in
                Button {
                    appearanceRawValue = item.rawValue
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appearanceIcon(item))
                            .font(.system(size: 13, weight: .semibold))
                        Text(appearanceDisplayTitle(item))
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(
                        appearanceRawValue == item.rawValue
                            ? Color.sealAccent
                            : Color.sealTextSecondary
                    )
                    .background {
                        if appearanceRawValue == item.rawValue {
                            Capsule(style: .continuous)
                                .fill(Color.sealAccent.opacity(0.12))
                                .overlay {
                                    Capsule(style: .continuous)
                                        .stroke(Color.sealAccent.opacity(0.24), lineWidth: 0.8)
                                }
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Color.sealSurfaceElevated, in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .stroke(Color.sealHairline.opacity(0.55), lineWidth: 0.8)
        }
    }

    private var accentThemeGrid: some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: 10),
                count: 3
            ),
            spacing: 10
        ) {
            ForEach(SealAccentTheme.presetThemes) { item in
                Button {
                    accentRawValue = item.rawValue
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(item.color)
                            .frame(width: 12, height: 12)

                        Text(accentDisplayTitle(item))
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.76)
                            .layoutPriority(1)

                        Spacer(minLength: 0)

                        if accentRawValue == item.rawValue {
                            ViewThatFits(in: .horizontal) {
                                accentSelectionMark(size: 16)
                                accentSelectionMark(size: 12)
                                accentSelectionMark(size: 8)
                                EmptyView()
                            }
                            .layoutPriority(-1)
                            .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .foregroundStyle(
                        accentRawValue == item.rawValue
                            ? item.color
                            : Color.sealTextSecondary
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(
                                accentRawValue == item.rawValue
                                    ? item.color.opacity(0.12)
                                    : Color.sealSurfaceElevated
                            )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                accentRawValue == item.rawValue
                                    ? item.color.opacity(0.34)
                                    : Color.sealHairline.opacity(0.45),
                                lineWidth: 0.8
                            )
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func accentSelectionMark(size: CGFloat) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .frame(width: size, height: size)
    }

    private var customAccentButton: some View {
        Button {
            onCustomColorRequested()
        } label: {
            HStack(spacing: 10) {
                SpectrumRing()
                    .frame(width: 18, height: 18)
                Text("自定义颜色")
                    .font(.system(size: 15, weight: .semibold))
                    .singleLine()
                Spacer()
                if accentRawValue == SealAccentTheme.custom.rawValue {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(SealAccentTheme.custom.color)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.sealHairline.opacity(0.45), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
    }
    private func appearanceDisplayTitle(_ appearance: SealAppearance) -> String {
        switch appearance {
        case .system: return "\u{81EA}\u{52A8}"
        case .light: return "\u{6D45}\u{8272}"
        case .dark: return "\u{6DF1}\u{8272}"
        }
    }

    private func accentDisplayTitle(_ theme: SealAccentTheme) -> String {
        switch theme {
        case .system: return "\u{5B9D}\u{77F3}\u{84DD}"
        case .red: return "\u{6731}\u{7802}\u{7EA2}"
        case .yellow: return "\u{91D1}\u{76CF}\u{9EC4}"
        case .green: return "\u{7FE1}\u{7FE0}\u{7EFF}"
        case .amber: return "\u{7425}\u{73C0}\u{6A59}"
        case .purple: return "\u{7D2B}\u{7F57}\u{5170}"
        case .custom: return "\u{81EA}\u{5B9A}\u{4E49}"
        }
    }
    private func drawerSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.sealTextSecondary)
            .singleLine()
    }

    private func appearanceIcon(_ appearance: SealAppearance) -> String {
        switch appearance {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}



private struct LocationSettingsLink<Content: View>: View {
    let simulation: LocationSimulationCoordinator
    @ViewBuilder let content: (String) -> Content
    @State private var status: String?

    var body: some View {
        content(status ?? simulation.phase.title)
            .onReceive(simulation.$phase.map(\.title).removeDuplicates()) { status = $0 }
    }
}
