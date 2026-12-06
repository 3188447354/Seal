import SwiftUI
import UIKit

/// 协议版本号：文档有实质更新时 +1，触发用户重新同意。
enum AgreementVersion {
    // 更新个人开发测试定位及当前功能的数据说明。
    static let current = 4
    static let storageKey = "seal.agreedAgreementVersion"

    static let typedConsentVersionKey = "seal.agreement.typedConsentVersion"

    static let privacyReadVersionKey = "seal.agreement.privacyReadVersion"

    static func signature(for document: AgreementPolicyDocument, in defaults: UserDefaults = .standard, version: Int = current) -> AgreementSignature? {
        defaults.data(forKey: document.signatureKey).flatMap { AgreementSignature.read($0, version: version) }
    }

    static func hasReadPrivacy(in defaults: UserDefaults = .standard, version: Int = current) -> Bool {
        defaults.integer(forKey: privacyReadVersionKey) == version
            || signature(for: .privacy, in: defaults, version: version) != nil
    }

}

/// 首次协议页与签名抽屉保持同一组几何尺度，避免两个入口出现不同的抽屉语言。
enum AgreementOnboardingLayout {
    /// 真机首屏品牌区采用实际 point 尺寸，不随预览稿放大。
    static let iconSize: CGFloat = 92
    static let iconCornerRadius: CGFloat = 22
    static let drawerCornerRadius: CGFloat = 29
    static let horizontalInset: CGFloat = 22
    /// 保持协议页完整而不过度占据品牌区；实际内容约 250pt，余量用于系统 sheet 的圆角过渡。
    static let initialDrawerFraction: CGFloat = 0.35
    static let compactContentSpacing: CGFloat = 16
    static let brandNamePointSize: CGFloat = 46
    static let brandTaglinePointSize: CGFloat = 20
    static let brandTagline = "为你的应用保持可用"
    static let consentTitle = "欢迎使用"
}

/// 首次启动（或协议更新后）的协议同意页。
///
/// 视觉（2026-10-10）：白色背景 + 极低饱和蓝色光斑 → 品牌区（92pt 官方图标）
/// → 系统原生确认抽屉 → "欢迎使用" → 协议说明 → "同意并继续" / "暂不使用"。
///
/// "暂不使用" 实际是留在协议页并提示必须同意，不写"不同意并退出"。
struct AgreementOnboardingView: View {
    var onAgreed: () -> Void
    var onDeclined: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var appeared = false
    @State private var showDeclineHint = false
    @State private var didConfirmAgreement = false
    @State private var presentationState = AgreementOnboardingPresentationState(
        privacyRead: AgreementVersion.hasReadPrivacy(),
        termsSignature: AgreementVersion.signature(for: .terms)
    )

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                background(size: geo.size)

                // 品牌区相对较短的抽屉下移，避免顶部与底部各自独立而显得割裂。
                VStack(spacing: 0) {
                    Spacer().frame(height: min(240, geo.size.height * 0.25))
                    brandSection
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $presentationState.isConsentSheetPresented, onDismiss: {
            guard didConfirmAgreement else { return }
            UserDefaults.standard.set(AgreementVersion.current, forKey: AgreementVersion.typedConsentVersionKey)
            onAgreed()
        }) {
            AgreementConsentSheet(
                onAgreed: {
                    didConfirmAgreement = true
                    presentationState.isConsentSheetPresented = false
                },
                onOpenPolicy: { presentationState.openPolicy($0) },
                onDeclined: {
                    presentationState.decline()
                    showDeclineHint = true
                    onDeclined()
                }
            )
            .presentationDetents([.custom(AgreementConsentDetent.self)])
            .presentationDragIndicator(.hidden)
            .presentationBackground(Color.sealSurface)
            // 协议门控不允许通过向下拖动绕过。
            .interactiveDismissDisabled()
            // 正文不改变这张 sheet 的 detent；它以独立阅读层覆盖，返回后欢迎抽屉仍在原位。
            .fullScreenCover(item: Binding<AgreementPolicyDocument?>(
                get: { presentationState.presentedPolicy },
                set: { document in
                    if document == nil {
                        presentationState.closePolicy()
                    }
                }
            )) { document in
                PolicyDocumentView(
                    document: document,
                    onClose: { presentationState.closePolicy() }
                )
            }
        }
        .onAppear {
            guard !reduceMotion else {
                appeared = true
                return
            }
            withAnimation(.spring(response: 0.7, dampingFraction: 0.82)) {
                appeared = true
            }
        }
        .alert("需要您的同意", isPresented: $showDeclineHint) {
            Button("好的", role: .cancel) {}
        } message: {
            Text("Seal 需要您同意《隐私政策》与《用户协议》才能继续使用。")
        }
        .onChange(of: showDeclineHint) { isPresented in
            // `alert` 按钮的回调仍处于 sheet 关闭动画的事务中；等 alert 实际消失后
            // 再恢复受同意门控的 sheet，避免状态写入被前一次 dismissal 吞掉。
            guard !isPresented else { return }
            presentationState.acknowledgeDecline()
        }
    }

    private func background(size: CGSize) -> some View {
        let firstGlow = min(370, size.width * 0.96)
        let secondGlow = min(290, size.width * 0.76)
        let thirdGlow = min(260, size.width * 0.68)
        let dark = colorScheme == .dark
        return ZStack {
            if dark { Color.sealBackground } else { Color.white }

            Circle()
                .fill(Color(red: 0.57, green: 0.83, blue: 1.0).opacity(dark ? 0.10 : 0.18))
                .frame(width: firstGlow, height: firstGlow)
                .blur(radius: 70)
                .offset(y: -125)

            Circle()
                .fill(dark ? Color.blue.opacity(0.12) : Color(red: 0.82, green: 0.94, blue: 1.0).opacity(0.35))
                .frame(width: secondGlow, height: secondGlow)
                .blur(radius: 60)
                .offset(x: size.width * 0.29, y: 170)

            Circle()
                .fill(dark ? Color.clear : Color.white.opacity(0.95))
                .frame(width: thirdGlow, height: thirdGlow)
                .blur(radius: 65)
                .offset(x: -size.width * 0.34, y: 260)
        }
    }

    private var brandSection: some View {
        VStack(spacing: 12) {
            sealIcon

            Text("Seal")
                .font(.system(size: AgreementOnboardingLayout.brandNamePointSize, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .foregroundStyle(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [Color.white, Color(red: 0.70, green: 0.84, blue: 1.0)]
                            : [Color(red: 0.05, green: 0.17, blue: 0.39),
                               Color(red: 0.10, green: 0.30, blue: 0.63)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            Text(AgreementOnboardingLayout.brandTagline)
                .font(.system(size: AgreementOnboardingLayout.brandTaglinePointSize, weight: .regular))
                .foregroundStyle(colorScheme == .dark ? Color.sealTextSecondary : Color(red: 0.22, green: 0.29, blue: 0.46))

        }
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : 0.94)
    }

    private var sealIcon: some View {
        Group {
            if let image = UIImage(named: "SealBrandIcon") {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(red: 0.23, green: 0.80, blue: 0.96),
                            Color(red: 0.00, green: 0.34, blue: 0.98)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    Image(systemName: "feather")
                        .font(.system(size: 48, weight: .medium))
                        .foregroundStyle(.white)
                        .rotationEffect(.degrees(-20))
                }
            }
        }
        .frame(width: AgreementOnboardingLayout.iconSize, height: AgreementOnboardingLayout.iconSize)
        .clipShape(RoundedRectangle(cornerRadius: AgreementOnboardingLayout.iconCornerRadius, style: .continuous))
        .shadow(color: Color.blue.opacity(0.14), radius: 16, y: 8)
    }

}

/// 原生 sheet 的内容。协议门控由外层禁用交互式关闭，内容只负责明确的同意/暂不使用动作。
private struct AgreementConsentDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        min(context.maxDetentValue, max(300, context.maxDetentValue * AgreementOnboardingLayout.initialDrawerFraction))
    }
}

private struct AgreementConsentSheet: View {
    private static let confirmationPhrase = "我已阅读并同意"

    let onAgreed: () -> Void
    let onOpenPolicy: (AgreementPolicyDocument) -> Void
    let onDeclined: () -> Void

    private var drawerHorizontalInset: CGFloat { AgreementOnboardingLayout.horizontalInset }

    var body: some View {
        ScrollView {
            consentContent.sealReadableWidth()
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func showConfirmation() {
        let activeWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .compactMap(\.keyWindow)
            .first
        var presenter = activeWindow?.rootViewController
        while let presented = presenter?.presentedViewController { presenter = presented }
        guard let presenter, !(presenter is UIAlertController), !presenter.isBeingDismissed else { return }

        let alert = UIAlertController(title: "请输入「\(Self.confirmationPhrase)」", message: nil, preferredStyle: .alert)
        let confirm = UIAlertAction(title: "确认并进入", style: .default) { [weak alert] _ in
            guard Self.matchesConfirmation(alert?.textFields?.first) else { return }
            Task { @MainActor in onAgreed() }
        }
        confirm.isEnabled = false
        alert.addTextField { field in
            field.accessibilityLabel = "确认文字"
            field.accessibilityIdentifier = "agreement-confirmation-input"
            field.autocorrectionType = .no
            field.addAction(UIAction { [weak field, weak confirm] _ in
                confirm?.isEnabled = Self.matchesConfirmation(field)
            }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(confirm)
        presenter.present(alert, animated: true)
    }

    private static func matchesConfirmation(_ field: UITextField?) -> Bool {
        field?.text?.trimmingCharacters(in: .whitespacesAndNewlines) == confirmationPhrase
    }

    private var consentContent: some View {
        VStack(spacing: 0) {
            Text(AgreementOnboardingLayout.consentTitle)
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)
                .padding(.top, 28)
                .minimumScaleFactor(0.8)

            agreementDescription
                .padding(.top, 24)
                .padding(.horizontal, drawerHorizontalInset)

            Button(action: showConfirmation) {
                Text("同意并继续").singleLine()
            }
            // 首启协议页主按钮改走主题按钮（2026-10-24）：不再写死蓝渐变，
            // 跟随用户选的主题色；按钮形态（圆角 14）与原版一致。
            .sealPrimaryAction(cornerRadius: 14)
            .padding(.horizontal, drawerHorizontalInset)
            .padding(.top, 24)

            Button("暂不使用") {
                onDeclined()
            }
            .font(.body)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .padding(.top, 10)
            .padding(.bottom, AgreementOnboardingLayout.compactContentSpacing)
        }
        .frame(maxWidth: .infinity)
    }

    private var agreementDescription: some View {
        HStack(spacing: 0) {
            Text("请先阅读并同意")
                .singleLine()
            Button("《隐私政策》") { onOpenPolicy(.privacy) }
                .foregroundStyle(Color(uiColor: .link))
                .accessibilityIdentifier("agreement-privacy-link")
            Text("与")
                .singleLine()
            Button("《用户协议》") { onOpenPolicy(.terms) }
                .foregroundStyle(Color(uiColor: .link))
                .accessibilityIdentifier("agreement-terms-link")
        }
        .lineLimit(1)
        .minimumScaleFactor(0.76)
        .foregroundStyle(.secondary)
        .font(.subheadline)
    }
}

private struct PolicyDocumentView: View {
    let document: AgreementPolicyDocument
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch document {
                case .privacy: PrivacyNoticeView()
                case .terms: UserAgreementView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel("返回欢迎页")
                }
            }
        }
    }
}

struct AgreementSignedMark: View {
    let signature: AgreementSignature

    var body: some View {
        HStack(spacing: 7) {
            Text("已签署").font(.footnote.weight(.medium))
                .foregroundStyle(Color.sealTextSecondary)
            Canvas { context, size in
                let points = signature.strokes.joined()
                guard let minX = points.lazy.map(\.x).min(), let maxX = points.lazy.map(\.x).max(),
                      let minY = points.lazy.map(\.y).min(), let maxY = points.lazy.map(\.y).max() else { return }
                let width = (maxX - minX) * signature.aspectRatio
                let height = maxY - minY
                let scale = min((size.width - 4) / max(0.001, width), (size.height - 4) / max(0.001, height))
                func project(_ point: CGPoint) -> CGPoint {
                    CGPoint(x: (size.width - width * scale) / 2 + (point.x - minX) * signature.aspectRatio * scale,
                            y: (size.height - height * scale) / 2 + (point.y - minY) * scale)
                }
                let line = StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
                for stroke in signature.strokes {
                    guard let first = stroke.first else { continue }
                    let start = project(first)
                    if stroke.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: start.x - 0.7, y: start.y - 0.7, width: 1.4, height: 1.4)), with: .foreground)
                    } else {
                        var path = Path()
                        path.move(to: start)
                        for point in stroke.dropFirst() { path.addLine(to: project(point)) }
                        context.stroke(path, with: .foreground, style: line)
                    }
                }
            }
            .frame(width: 48, height: 19)
            .accessibilityHidden(true)
        }
        .fixedSize()
        .accessibilityLabel("已签署，手写同意笔迹")
    }
}

/// UI 测试用的启动参数：声明「本次启动视为已同意协议」。
let uiTestingAgreementAcceptedArgument = "--ui-testing-agreement-accepted"

/// 检查是否需要展示协议页：没同意过，或协议版本更新了。
func needsAgreementOnboarding(
    arguments: [String] = ProcessInfo.processInfo.arguments,
    defaults: UserDefaults = .standard
) -> Bool {
    if arguments.contains(uiTestingAgreementAcceptedArgument) {
        return false
    }
    let acceptedVersion = defaults.integer(forKey: AgreementVersion.storageKey)
    guard acceptedVersion >= AgreementVersion.current else { return true }
    if defaults.integer(forKey: AgreementVersion.typedConsentVersionKey) == acceptedVersion { return false }
    return !AgreementVersion.hasReadPrivacy(in: defaults, version: acceptedVersion)
        || AgreementVersion.signature(for: .terms, in: defaults, version: acceptedVersion) == nil
}


