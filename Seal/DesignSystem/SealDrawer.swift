import SwiftUI
import UIKit

struct SealSheetGrabber: View {
    var body: some View {
        Capsule()
            .fill(Color.sealHairline.opacity(0.95))
            .frame(width: 40, height: 5)
            .accessibilityHidden(true)
    }
}

/// Seal 抽屉提供通知、紧凑、常规、扩展、流程展示与全屏档位。
enum SealDrawerHeightTier: Equatable {
    case notice, compact, reward, standard, expanded, operation, updateShort, updateMedium, updateLong, fullScreen

    var height: CGFloat {
        switch self {
        case .notice: 340
        case .compact: 440
        case .reward: 450
        case .standard: 560
        case .expanded: 640
        case .operation: 560
        case .updateShort: 360
        case .updateMedium: 520
        case .updateLong, .fullScreen: .greatestFiniteMagnitude
        }
    }

    var fillsAvailableHeight: Bool { self == .fullScreen }
}

/// Unified bottom-sheet container used throughout Seal.
/// The header and footer stay fixed; callers may opt out of body scrolling for short, fully visible flows.
struct SealDrawer<Content: View, Footer: View>: View {
    let title: String?
    let closeTitle: String?
    let closeButtonHeight: CGFloat
    let level: SealScreenLevel
    let showsFooter: Bool
    let scrollsContent: Bool
    let onClose: (() -> Void)?
    let heightTier: SealDrawerHeightTier
    let animatesHeightChanges: Bool
    /// 是否由本抽屉自己声明系统档位高度。
    /// 同一个 sheet 里在多个抽屉之间切换内容时（如签名配置 → 正在签名），
    /// 分支切换会重建这个 modifier 的状态，系统不会把旧高度收回来；
    /// 这种情况交给 sheet 外层统一声明高度。
    let appliesFixedHeight: Bool
    let showsGrabber: Bool
    let horizontalPadding: CGFloat
    let fixedHeader: AnyView?
    let headerAccessory: AnyView?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Store the built views so SwiftUI can diff their changing inputs while the sheet is open.
    private let content: Content
    private let footer: Footer

    init(
        title: String? = nil,
        closeTitle: String? = nil,
        closeButtonHeight: CGFloat = 32,
        level: SealScreenLevel = .tertiary,
        showsFooter: Bool = true,
        scrollsContent: Bool = true,
        onClose: (() -> Void)? = nil,
        heightTier: SealDrawerHeightTier = .standard,
        animatesHeightChanges: Bool = true,
        appliesFixedHeight: Bool = true,
        showsGrabber: Bool = true,
        horizontalPadding: CGFloat = SealLayout.drawerHorizontalInset,
        fixedHeader: AnyView? = nil,
        headerAccessory: AnyView? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.title = title
        self.closeTitle = closeTitle
        self.closeButtonHeight = max(32, closeButtonHeight)
        self.level = level
        self.showsFooter = showsFooter
        self.scrollsContent = scrollsContent
        self.onClose = onClose
        self.heightTier = heightTier
        self.animatesHeightChanges = animatesHeightChanges
        self.appliesFixedHeight = appliesFixedHeight
        self.showsGrabber = showsGrabber
        self.horizontalPadding = horizontalPadding
        self.fixedHeader = fixedHeader
        self.headerAccessory = headerAccessory
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        Group {
            if appliesFixedHeight {
                drawerBody
                    .sealFixedDrawerHeight(
                        heightTier,
                        animatesChanges: animatesHeightChanges && !reduceMotion,
                        scrollsContent: scrollsContent
                    )
            } else {
                drawerBody
            }
        }
    }

    @Environment(\.verticalSizeClass) private var verticalSize
    private var short: Bool { verticalSize == .compact }

    private var drawerBody: some View {
        VStack(spacing: 0) {
            VStack(spacing: short ? 4 : 12) {
                if showsGrabber { SealSheetGrabber().padding(.top, short ? 4 : 10) }
                if let fixedHeader {
                    fixedHeader.padding(.horizontal, horizontalInset).sealReadableWidth()
                        .padding(.top, showsGrabber ? 0 : 16)
                }
                if let title {
                    HStack(spacing: 12) {
                        Text(title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let headerAccessory {
                            headerAccessory
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        if let onClose {
                            closeButton(onClose)
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .sealReadableWidth()
                }
            }
            .padding(.bottom, short ? 4 : (title == nil ? 10 : 14))

            Group {
                if scrollsContent {
                    ScrollView {
                        drawerContent
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    drawerContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, showsFooter ? SealLayout.drawerContentFooterGap : 0)

            if showsFooter {
                VStack(spacing: 0) {
                    Divider().overlay(Color.sealHairline.opacity(0.65))
                    footer
                        .padding(.horizontal, horizontalInset)
                        .padding(.vertical, short ? 6 : SealLayout.drawerActionVerticalInset)
                        .sealReadableWidth()
                }
                .background(SealBackdrop(level: level))
            }
        }
        .background(SealBackdrop(level: level).ignoresSafeArea())
        .presentationDragIndicator(.hidden)
        .compatibleClearPresentationBackground()
        .compatiblePresentationCornerRadius(SealLayout.drawerCornerRadius)
    }

    private var horizontalInset: CGFloat {
        horizontalPadding
    }

    private var drawerContent: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalInset)
            .padding(.top, 2)
            .padding(.bottom, 2)
            .sealReadableWidth()
    }

    @ViewBuilder
    private func closeButton(_ action: @escaping () -> Void) -> some View {
        let shape: AnyShape = closeTitle == nil ? AnyShape(Circle()) : AnyShape(Capsule())
        let button = Button(action: action) {
            Group {
                if let closeTitle {
                    Text(closeTitle)
                        .font(closeButtonHeight >= 44 ? .body.weight(.medium) : .footnote.weight(.medium))
                        .foregroundStyle(Color.sealAccent)
                        .padding(.horizontal, closeButtonHeight >= 44 ? 18 : 12)
                        .frame(minWidth: closeButtonHeight >= 44 ? 64 : 0, minHeight: closeButtonHeight)
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
        if #available(iOS 26.0, *) {
            button.glassEffect(.regular.interactive(), in: shape)
        } else {
            button
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.stroke(Color.sealHairline.opacity(0.6), lineWidth: 0.6) }
        }
    }
}

/// SwiftUI owns both the allowed height and its selection. Do not mutate its
/// UISheetPresentationController from a second controller during presentation.
private struct SealFixedDrawerHeight: ViewModifier {
    let tier: SealDrawerHeightTier
    let animatesChanges: Bool
    let scrollsContent: Bool
    @State private var selection: PresentationDetent
    /// 过渡期间临时放宽的可选档位集合。
    /// 只把 `presentationDetents` 从旧档位换成新档位时，UIKit 不会把
    /// 已经呈现的 sheet 从旧高度收回来，要等用户手动拖一下才吸附到新档位。
    /// 所以先把新旧档位一起放进去，等 selection 迁移完成后再收成单档。
    @State private var detents: Set<PresentationDetent>
    /// 丢弃较早档位切换留下的延迟收尾，避免快速切换时旧回调把新档位收掉。
    @State private var transitionGeneration = 0

    init(tier: SealDrawerHeightTier, animatesChanges: Bool, scrollsContent: Bool) {
        self.tier = tier
        self.animatesChanges = animatesChanges
        self.scrollsContent = scrollsContent
        _selection = State(initialValue: tier.presentationDetent)
        _detents = State(initialValue: [tier.presentationDetent])
    }

    func body(content: Content) -> some View {
        content
            .presentationDetents(detents, selection: $selection)
            .presentationContentInteraction(scrollsContent ? .scrolls : .resizes)
            .onChange(of: tier, initial: true) { _, value in
                reconcile(to: value.presentationDetent)
            }
    }

    private func reconcile(to target: PresentationDetent) {
        transitionGeneration &+= 1
        let generation = transitionGeneration

        guard selection != target else {
            detents = [target]
            return
        }

        detents.formUnion([selection, target])
        // 等 SwiftUI 把新的 detents 集提交给 UISheetPresentationController
        // 之后再迁 selection；同一次布局里改高度会被忽略。
        DispatchQueue.main.async {
            guard transitionGeneration == generation else { return }
            if animatesChanges {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) { selection = target }
            } else {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { selection = target }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (animatesChanges ? 0.58 : 0.02)) {
                guard transitionGeneration == generation, selection == target else { return }
                detents = [target]
            }
        }
    }
}

private enum SealCompactDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(440, floor(context.maxDetentValue * 0.92)) }
}
private enum SealNoticeDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(340, floor(context.maxDetentValue * 0.92)) }
}
private enum SealRewardDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(450, floor(context.maxDetentValue * 0.92)) }
}
private enum SealStandardDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(560, floor(context.maxDetentValue * 0.92)) }
}
private enum SealExpandedDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(660, floor(context.maxDetentValue * 0.92)) }
}
/// 单项签名/更新进度抽屉收至 560pt；短屏按可用高度等比例收紧，保持内容完整可见。
private enum SealOperationDrawerDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(560, floor(context.maxDetentValue * 0.92)) }
}
private enum SealShortUpdateDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(360, floor(context.maxDetentValue * 0.90)) }
}

private enum SealMediumUpdateDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? { min(520, floor(context.maxDetentValue * 0.90)) }
}

private extension SealDrawerHeightTier {
    var presentationDetent: PresentationDetent {
        switch self {
        case .notice: .custom(SealNoticeDrawerDetent.self)
        case .compact: .custom(SealCompactDrawerDetent.self)
        case .reward: .custom(SealRewardDrawerDetent.self)
        case .standard: .custom(SealStandardDrawerDetent.self)
        case .expanded: .custom(SealExpandedDrawerDetent.self)
        case .operation: .custom(SealOperationDrawerDetent.self)
        case .updateShort: .custom(SealShortUpdateDetent.self)
        case .updateMedium: .custom(SealMediumUpdateDetent.self)
        case .updateLong: .fraction(0.9)
        case .fullScreen: .large
        }
    }
}

extension View {
    func sealFixedDrawerHeight(
        _ tier: SealDrawerHeightTier,
        animatesChanges: Bool = false,
        scrollsContent: Bool = true
    ) -> some View {
        modifier(SealFixedDrawerHeight(tier: tier, animatesChanges: animatesChanges, scrollsContent: scrollsContent))
    }
}

extension SealDrawer where Footer == EmptyView {
    init(
        title: String? = nil,
        level: SealScreenLevel = .tertiary,
        heightTier: SealDrawerHeightTier = .standard,
        appliesFixedHeight: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, level: level, showsFooter: false,
                  heightTier: heightTier,
                  appliesFixedHeight: appliesFixedHeight,
                  content: content) { EmptyView() }
    }
}
