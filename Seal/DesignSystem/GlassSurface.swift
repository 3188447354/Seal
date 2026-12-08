import SwiftUI

enum SealLayout {
    static let screenHorizontalInset: CGFloat = 20
    static let rootPageTitleSize: CGFloat = 38
    static let rootPageTopInset: CGFloat = 18
    static let rootPageSpacing: CGFloat = 18
    static let rootListBottomInset: CGFloat = 30
    static let rootSearchHeight: CGFloat = 46
    static let rootSearchRowHeight: CGFloat = 35
    static let rootSearchRadius: CGFloat = 16
    static let rootSearchHorizontalInset: CGFloat = 14
    static let drawerActionVerticalInset: CGFloat = 12
    static let drawerContentFooterGap: CGFloat = 16
    static let drawerHorizontalInset: CGFloat = 22
    static let appListSectionSpacing: CGFloat = 14
    static let appListHeaderHeight: CGFloat = 38
    static let appListCardRadius: CGFloat = 20
    static let appListRowHorizontalInset: CGFloat = 16
    static let appListRowVerticalInset: CGFloat = 10
    static let appListRowSpacing: CGFloat = 14
    static let appListIconSize: CGFloat = 52
    static let appListIconRadius: CGFloat = 13
    static let appListDividerLeading: CGFloat = 84
    static let appListDividerTrailing: CGFloat = 18
    static let sectionSpacing: CGFloat = 12
    static let cardContentInset: CGFloat = 16
    static let compactCardCornerRadius: CGFloat = 14
    static let standardCardCornerRadius: CGFloat = 18
    static let prominentCardCornerRadius: CGFloat = 24
    static let drawerCornerRadius: CGFloat = 29
    static let primaryActionHeight: CGFloat = 54
    static let primaryActionCornerRadius: CGFloat = 14
}

struct SealAppListRow<Icon: View, Content: View, Accessory: View>: View {
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let content: () -> Content
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(spacing: SealLayout.appListRowSpacing) {
            icon()
                .frame(width: SealLayout.appListIconSize, height: SealLayout.appListIconSize)
                .clipShape(RoundedRectangle(cornerRadius: SealLayout.appListIconRadius, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5, content: content)
            Spacer(minLength: 8)
            accessory()
        }
        .frame(minHeight: 72)
        .padding(.horizontal, SealLayout.appListRowHorizontalInset)
        .padding(.vertical, SealLayout.appListRowVerticalInset)
        .contentShape(Rectangle())
    }
}

struct SealAppListRowTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }
}

struct SealAppListCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0, content: content)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
    }
}

struct SealAppListDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, SealLayout.appListDividerLeading)
            .padding(.trailing, SealLayout.appListDividerTrailing)
    }
}

enum SealContentCardStyle {
    case compact
    case standard
    case prominent

    var cornerRadius: CGFloat {
        switch self {
        case .compact: SealLayout.compactCardCornerRadius
        case .standard: SealLayout.standardCardCornerRadius
        case .prominent: SealLayout.prominentCardCornerRadius
        }
    }
}

struct GlassSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(.secondary.opacity(0.18), lineWidth: 0.5)
                }
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(Color.sealHairline.opacity(0.72), lineWidth: 0.7)
                }
        } else {
            content
                .background(
                    Color.sealSurface,
                    in: RoundedRectangle(cornerRadius: cornerRadius)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .stroke(Color.sealHairline.opacity(0.72), lineWidth: 0.7)
                }
        }
    }
}


struct SealSheetBackground: ViewModifier {
    let level: SealScreenLevel

    func body(content: Content) -> some View {
        content
            .background(SealBackdrop(level: level).ignoresSafeArea())
            .presentationDragIndicator(.hidden)
            .compatibleClearPresentationBackground()
            .compatiblePresentationCornerRadius(SealLayout.drawerCornerRadius)
    }
}

extension View {
    /// 系统 Liquid Glass 仅用于浮在内容上方的导航或操作层。
    /// 内容列表和信息卡应使用 `sealContentCard`，避免 iOS 26 上透出底层内容。
    func glassSurface(cornerRadius: CGFloat = 8) -> some View {
        modifier(GlassSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Seal 的内容卡片：不使用 Liquid Glass，始终保持稳定的实色层级和描边。
    func sealContentCard(_ style: SealContentCardStyle = .standard) -> some View {
        sealContentCard(cornerRadius: style.cornerRadius)
    }

    func sealContentCard(cornerRadius: CGFloat) -> some View {
        background(
            Color.sealSurface,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.sealHairline.opacity(0.58), lineWidth: 0.8)
        }
    }

    @ViewBuilder
    func compatibleClearPresentationBackground() -> some View {
        if #available(iOS 16.4, *) {
            presentationBackground(.clear)
        } else {
            self
        }
    }

    @ViewBuilder
    func compatiblePresentationCornerRadius(_ radius: CGFloat) -> some View {
        if #available(iOS 16.4, *) {
            presentationCornerRadius(radius)
        } else {
            self
        }
    }

    func sealSheetBackground(_ level: SealScreenLevel = .tertiary) -> some View {
        modifier(SealSheetBackground(level: level))
    }

    func sealPrimaryAction() -> some View {
        buttonStyle(SealPrimaryActionStyle(cornerRadius: SealLayout.primaryActionCornerRadius))
    }

    func sealPrimaryAction(cornerRadius: CGFloat) -> some View {
        buttonStyle(SealPrimaryActionStyle(cornerRadius: cornerRadius))
    }

    func sealOutlineAction(cornerRadius: CGFloat) -> some View {
        buttonStyle(SealOutlineActionStyle(cornerRadius: cornerRadius))
    }

    func sealSecondaryDisabledAction(cornerRadius: CGFloat) -> some View {
        buttonStyle(SealSecondaryDisabledActionStyle(cornerRadius: cornerRadius))
    }
}

struct SealPrimaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    let cornerRadius: CGFloat
    var minimumHeight: CGFloat = SealLayout.primaryActionHeight
    var showsShadow = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: minimumHeight)
            .foregroundStyle(.white)
            .background(
                Color.sealAccent.opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.38),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(.white.opacity(0.28), lineWidth: 0.5)
            }
            .shadow(color: Color.sealAccent.opacity(showsShadow && isEnabled ? (configuration.isPressed ? 0.14 : 0.28) : 0.0), radius: 14, y: 7)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

struct SealOutlineActionStyle: ButtonStyle {
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: SealLayout.primaryActionHeight)
            .foregroundStyle(Color.sealAccent)
            .background(Color.clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.sealAccent, lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

struct SealSecondaryDisabledActionStyle: ButtonStyle {
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: SealLayout.primaryActionHeight)
            .foregroundStyle(Color.sealTextSecondary.opacity(0.75))
            .background(
                Color.secondary.opacity(0.12),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
    }
}

/// Shared solid list-card appearance used by the Apps and Sources tabs.
struct SealListCardModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.sealSurface)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.sealHairline.opacity(0.55), lineWidth: 0.8)
            }
    }
}

extension View {
    func sealListCard(cornerRadius: CGFloat) -> some View {
        modifier(SealListCardModifier(cornerRadius: cornerRadius))
    }
}

/// 隐私遮罩只随前后台切换，不影响账号或设备标识的实际值。
private struct SealBackgroundPrivacy: ViewModifier {
    let sensitive: Bool
    @Environment(\.scenePhase) private var phase
    private var hidden: Bool { sensitive && phase != .active }
    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .overlay {
                if hidden {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.secondary.opacity(0.22))
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHidden(hidden)
            .animation(nil, value: hidden)
    }
}

extension View {
    func sealBackgroundPrivacy(_ sensitive: Bool = true) -> some View {
        modifier(SealBackgroundPrivacy(sensitive: sensitive))
    }
}

 
/// Shared root search layout: visual height and row allocation match the app tab strip.
struct SealRootSearchField: View {
    let prompt: String
    @Binding var query: String
    var identifier: String = "root-search"
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var height = SealLayout.rootSearchHeight
    @ScaledMetric(relativeTo: .body) private var rowHeight = SealLayout.rootSearchRowHeight

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17))
                .foregroundStyle(Color.sealTextSecondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $query)
                .font(.callout)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier(identifier)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.sealTextSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, SealLayout.rootSearchHorizontalInset)
        .frame(height: height)
        .sealListCard(cornerRadius: SealLayout.rootSearchRadius)
        .overlay {
            RoundedRectangle(cornerRadius: SealLayout.rootSearchRadius, style: .continuous)
                .inset(by: 1)
                .strokeBorder(
                    LinearGradient(colors: [.white.opacity(colorScheme == .dark ? 0.12 : 0.8), .clear],
                                   startPoint: .top, endPoint: .center),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(height: rowHeight)
        .tint(.sealAccent)
    }
}
