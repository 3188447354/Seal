import SwiftUI

enum SealFirstRunEntry {
    static let storageKey = "firstRun.status"
    static let welcome = "welcome"
    static let returningUser = "returningUser"

    static func shouldOfferAfterConsent(previousAgreementVersion: Int, status: String) -> Bool {
        previousAgreementVersion == 0 && status.isEmpty
    }
}

enum SealFirstRunStep: String, CaseIterable {
    case account, pairing, renewSeal, importIPA, install, guide

    var title: String {
        switch self {
        case .account: "添加 Apple ID"
        case .pairing: "设备配对"
        case .renewSeal: "首次续签 Seal"
        case .importIPA: "导入 IPA"
        case .install: "签名并安装"
        case .guide: "添加续签快捷指令"
        }
    }

    var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// 每步的操作提示。文案与真实控件一一对应（按钮标题、菜单一律用界面原文），
    /// 应用页卡片与「我的」页横幅共用，避免两处说法不一致。
    func hint(usesPhonePairing: Bool) -> String {
        switch self {
        case .account:
            "已打开「添加账号」页：填写 Apple ID 与密码，点「添加账号」完成验证。"
        case .pairing:
            SealPairingGuide.connectionRequirements + (usesPhonePairing
                ? "点击高亮的「开始设备配对」，在系统弹窗中核对配对码并确认。"
                : "在「设备」页按电脑配对步骤导入文件，再确认连接。")
        case .renewSeal:
            "点击高亮的 Seal，再点「续签 Seal」。若提示证书名额已满，按提示点「撤销并继续」。覆盖安装完成后重新打开 Seal。"
        case .importIPA:
            "点击右上角高亮的「导入应用」按钮，选「从文件导入」，选中要安装的 IPA。"
        case .install:
            "在「待安装」中点击高亮的应用，在签名面板底部点「签名并安装」，等待安装完成。"
        case .guide:
            "点击「点我添加续签快捷指令」，添加后先手动运行一次，按提示允许权限。"
        }
    }
}

struct SealFirstRunFocus: Equatable {
    let step: SealFirstRunStep
    let appID: UUID?
}

private struct SealFirstRunFocusKey: EnvironmentKey {
    static let defaultValue: SealFirstRunFocus? = nil
}

extension EnvironmentValues {
    var sealFirstRunFocus: SealFirstRunFocus? {
        get { self[SealFirstRunFocusKey.self] }
        set { self[SealFirstRunFocusKey.self] = newValue }
    }
}

extension View {
    /// 首次设置高亮：主题色描边 + 右上角步骤序号徽标，让「高亮」与「第几步」一一对应。
    /// 描边与徽标都画在**框内**：应用列表的分页容器（NativeAppsPager）每页是独立的
    /// UIHostingController，默认裁剪越界内容 —— 原先 `.padding(-3)` 外扩的描边
    /// 在待安装 / 已安装列表的左右两侧被整段裁掉（「两边描边线看不到」）。
    func sealFirstRunHighlight(
        _ enabled: Bool,
        step: SealFirstRunStep? = nil,
        radius: CGFloat = 14
    ) -> some View {
        overlay {
            if enabled {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Color.sealAccent, lineWidth: 2)
                    .padding(2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let step {
                    Text("\(step.number)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(Circle().fill(Color.sealAccent))
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                        .padding(2)
                        .offset(x: -2, y: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

enum SealPairingGuide {
    static let connectionRequirements = "配对前，请连接 Wi-Fi 并开启回环工具。"

    static let computerSteps = [
        "用数据线连接 iPhone 和电脑。如果手机提示「信任此电脑」，点「信任」。",
        "在电脑上打开 iLoader，进入「管理配对文件」，点击「导出」。",
        "将配对文件存到 iPhone 的「文件」→「我的 iPhone」。",
        "回到 Seal 的「设备」页，点击「导入配对文件」，选中刚保存的文件。",
        "导入后，在「设备」页确认设备连接已验证。"
    ]
}

struct SigningAndRenewalGuideView: View {
    /// 首次设置最后一步（`.guide`）进入本页时的引导态：顶部显示最后一步横幅，
    /// 「点我添加续签快捷指令」行高亮徽标；点添加即回调完成。
    var isGuideActive: Bool = false
    var onGuideComplete: (() -> Void)? = nil
    var onGuideSkip: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedSection: SigningGuideSection? = .requirements

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if isGuideActive {
                    guideBanner
                }
                ForEach(isGuideActive ? [SigningGuideSection.automaticRenewal] : SigningGuideSection.allCases) { section in
                    SigningGuideAccordionCard(
                        section: section,
                        isExpanded: expandedSection == section,
                        showsGuideCompletion: isGuideActive && section == .automaticRenewal,
                        onShortcutAdd: isGuideActive ? onGuideComplete : nil,
                        onTap: { toggle(section) }
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 34)
        }
        .onChange(of: isGuideActive, initial: true) { _, active in
            if active { expandedSection = .automaticRenewal }
        }
        .navigationTitle(isGuideActive ? "快捷指令签名/续签" : "使用指南")
        .navigationBarTitleDisplayMode(.inline)
        .sealScreenBackground(.secondary)
    }

    /// 最后一步直接展示快捷指令，提供首次运行提示和跳过入口。
    private var guideBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("首次设置 · 最后一步 · 添加快捷指令")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.sealAccent)
                Text("点击下方「点我添加续签快捷指令」。添加后先手动运行一次，按提示允许权限；自动化可以稍后设置。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("跳过这一步") { onGuideSkip?() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.sealAccent)
                    .padding(.top, 2)
            }
            Spacer(minLength: 8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sealContentCard(.prominent)
    }

    private func toggle(_ section: SigningGuideSection) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
            expandedSection = expandedSection == section ? nil : section
        }
    }
}

private enum SigningGuideSection: String, CaseIterable, Identifiable {
    case requirements
    case pairing
    case signingIPA
    case renewal
    case batchRenewal
    case automaticRenewal
    case jitEnable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .requirements: return "准备条件"
        case .pairing: return "设备配对"
        case .signingIPA: return "签名 IPA"
        case .renewal: return "续签 App"
        case .batchRenewal: return "批量续签"
        case .automaticRenewal: return "快捷指令签名/续签"
        case .jitEnable: return "JIT 启用"
        }
    }

    var icon: String {
        switch self {
        case .requirements: return "checkmark.shield"
        case .pairing: return "cable.connector"
        case .signingIPA: return "app.badge"
        case .renewal: return "arrow.clockwise"
        case .batchRenewal: return "square.stack.3d.up"
        case .automaticRenewal: return "command"
        case .jitEnable: return "bolt.fill"
        }
    }

    var steps: [String] {
        switch self {
        case .requirements:
            return [
                "iOS 17.4 及以上、arm64 设备（iPhone / iPad）",
                "网络可用（Wi-Fi）",
                "连接能向 Seal 提供设备对端 IP 的隧道（不限定 VPN 应用）",
                "添加 Apple ID",
                "完成设备配对后再签名"
            ]
        case .pairing:
            return [
                "打开 Seal 的「设备」页，点击「开始设备配对」。",
                PairingActivityAttributes.developerModePairingInstruction,
                "核对配对码后确认。",
                "回到「设备」页，确认设备连接已验证。"
            ]
        case .signingIPA:
            return [
                "导入 IPA",
                "点开待签名 App",
                "确认名称、图标和包名是否需要修改",
                "点击“签名并安装”",
                "首次签名会自动准备好证书和应用信息",
                "免费账号一台设备最多装 3 个自签 App；证书 7 天到期，到期前续签即可"
            ]
        case .renewal:
            return [
                "打开“应用”页",
                "点开需要续签的 App",
                "证书状态显示“可用”或“需重新签名”时，点击“立即续签”",
                "显示“待核验”时，先确认账号已验证、设备隧道已连接",
                "证书等信息没变时只快速更新签名；对不上时自动完整重签并安装"
            ]
        case .batchRenewal:
            return [
                "打开“应用”页",
                "点击“续签全部”",
                "多个 App 同时续签，不必逐个操作；期间不要关闭 App 或断开设备隧道",
                "确认本次续签结果",
                "仅当 Seal 自身需要完整重签时，才会最后处理并覆盖安装（App 会重启一次）"
            ]
        case .automaticRenewal:
            return [
                "点上方「点我添加续签快捷指令」，添加到快捷指令 App",
                "打开快捷指令编辑，把里面的「VPN」操作改选为你常用且带回环隧道的 VPN",
                "手动运行一次，完成首次授权",
                "需要定时的：在「快捷指令 → 自动化 → 特定时间」添加定时运行，并关闭「运行前询问」",
                "运行前确保 Seal 可正常打开、设备隧道可用",
                "续签结果通过系统通知返回"
            ]
        case .jitEnable:
            return [
                "JIT（即时编译）供模拟器等应用运行时使用；启用过程通过调试器完成",
                "目标应用需使用允许开发调试的描述文件签名安装",
                "打开“应用”页，点开需要 JIT 的已安装应用",
                "点应用名右侧的 ⚡️（闪电）图标才会开始启用 JIT；其他按钮都不启动",
                "启用期间保持 Seal 在前台、设备隧道已验证，等待闪电图标变为进行中/完成",
                "启用成功后切回目标应用即可开始使用",
                "目标应用被重新打开后 JIT 会失效，需要时再次点 ⚡️ 图标即可",
                "提示「未授权调试」时，用允许开发调试的描述文件重签并安装后再试"
            ]
        }
    }

    /// 仅快捷指令续签展示的底部注意事项。
    var shortcutNotes: [String] {
        guard self == .automaticRenewal else { return [] }
        return [
            "首次授权：首次运行会依次弹出「运行 Seal 操作」「本地网络」「通知」三个权限，全部点允许；「运行 Seal 操作」选「始终允许」，定时自动化才能免确认后台运行",
            "首次失败：第一次运行可能因权限没给全而失败，授权完成后重新运行一次即可",
            "工具冲突：其他带有自动续签的侧载工具会造成 Seal 快捷指令冲突导致续签失败，按个人需求只保留一个签名工具即可"
        ]
    }
}

private struct SigningGuideAccordionCard: View {
    let section: SigningGuideSection
    let isExpanded: Bool
    /// 首次设置最后一步：快捷指令板块的「添加」行高亮，点击即完成最后一步。
    var showsGuideCompletion: Bool = false
    var onShortcutAdd: (() -> Void)? = nil
    let onTap: () -> Void
    @State private var isAddingRenewalShortcut = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onTap) {
                SigningGuideHeader(section: section, isExpanded: isExpanded)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    Divider()
                        .padding(.leading, 44)
                    if section == .automaticRenewal {
                        SigningGuideShortcutLinkRow {
                            isAddingRenewalShortcut = true
                            // 引导态：点「添加」即视为完成最后一步（弹层照常展示）。
                            onShortcutAdd?()
                        }
                        .sealFirstRunHighlight(showsGuideCompletion, step: .guide)

                        Text("低版本系统若无法添加，请前往 QQ 群文件或网盘获取兼容版。")
                            .font(.footnote)
                            .foregroundStyle(Color.sealTextSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 4)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("网络自动判断")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            networkRoute("wifi", "Wi-Fi 可用", "Wi-Fi 续签")
                            networkRoute("cellularbars", "仅蜂窝可用", "蜂窝签名/续签")
                            networkRoute("exclamationmark.circle", "网络未就绪", "提示后结束", resultColor: .sealWarning)
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                        Divider()
                            .padding(.horizontal, 16)

                        Text("使用步骤")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                    }

                    if section == .pairing {
                        Text(SealPairingGuide.connectionRequirements)
                            .font(.subheadline)
                            .foregroundStyle(Color.sealTextSecondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                        pairingSteps("iOS 27 及以上 · 在手机上配对", steps: section.steps)
                        Divider()
                            .padding(.horizontal, 16)
                        pairingSteps("iOS 17.4 至 26 · 使用电脑配对", steps: SealPairingGuide.computerSteps)
                    } else {
                        ForEach(Array(section.steps.enumerated()), id: \.offset) { index, step in
                            SigningGuideStepRow(index: index, text: step)
                        }
                        if section.shortcutNotes.isEmpty == false {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("注：")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.sealTextSecondary)
                                ForEach(Array(section.shortcutNotes.enumerated()), id: \.offset) { _, note in
                                    HStack(alignment: .top, spacing: 6) {
                                        Circle()
                                            .fill(Color.sealTextSecondary.opacity(0.55))
                                            .frame(width: 3, height: 3)
                                            .padding(.top, 7)
                                        Text(note)
                                            .font(.footnote)
                                            .foregroundStyle(Color.sealTextSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 14)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .background(cardBackground)
        .overlay(cardBorder)
        .sheet(isPresented: $isAddingRenewalShortcut) {
            AutomaticRenewalShortcutImportView()
                .ignoresSafeArea()
        }
    }

    private func pairingSteps(_ title: String, steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
                .padding(.top, 14)

            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                SigningGuideStepRow(index: index, text: step)
            }
        }
    }

    private func networkRoute(
        _ icon: String,
        _ condition: String,
        _ result: String,
        resultColor: Color = .sealAccent
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(condition)
            Image(systemName: "arrow.right")
                .font(.caption)
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            Text(result)
                .fontWeight(.medium)
                .foregroundStyle(resultColor)
        }
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(isExpanded ? Color.sealSurfaceElevated : Color.sealSurface)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(isExpanded ? Color.sealAccent.opacity(0.24) : Color.sealHairline.opacity(0.58), lineWidth: 0.8)
    }
}

private struct SigningGuideShortcutLinkRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text("点我添加续签快捷指令")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.sealAccent)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.sealTextSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .background(Color.sealAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityLabel("添加续签快捷指令")
        .accessibilityHint("打开 iCloud 快捷指令并添加")
    }
}

private struct SigningGuideHeader: View {
    let section: SigningGuideSection
    let isExpanded: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: section.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.sealAccent)
                .frame(width: 30, height: 30)
                .background(Color.sealAccent.opacity(isExpanded ? 0.16 : 0.10), in: Circle())

            Text(section.title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer(minLength: 12)

            Image(systemName: "chevron.down")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .rotationEffect(.degrees(isExpanded ? 0 : -90))
        }
        .frame(minHeight: 58)
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }
}

private struct SigningGuideStepRow: View {
    let index: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(index + 1)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(Color.sealAccent)
                .frame(width: 24, height: 24)
                .background(Color.sealAccent.opacity(0.12), in: Circle())

            Text(text)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
