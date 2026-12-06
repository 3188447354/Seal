#if os(iOS)
import SwiftUI

public enum OfficialSourceDecoration: Sendable {
    case readableWidth, screen, sheet, primaryAction, navigationActionLabel
    case card(cornerRadius: CGFloat)
}

/// 官方源公告条目。字段保持与普通应用源的源公告一致，渲染交给宿主。
public struct OfficialSourceNewsItem: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let caption: String?
    public let dateText: String?
    public let imageURL: URL?

    public init(id: String, title: String, caption: String? = nil,
                dateText: String? = nil, imageURL: URL? = nil) {
        self.id = id
        self.title = title
        self.caption = caption
        self.dateText = dateText
        self.imageURL = imageURL
    }
}

/// A narrow rendering bridge keeps Seal's shared design system in the host.
/// The host renders shared app rows and drawers without coupling the package to Seal.
@MainActor
public struct OfficialSourceStyle {
    public let brandImage: Image
    public let accent: Color
    public let surface: Color
    /// 页面底色：用于吸顶分类标签时遮挡下方滚过的公告与列表内容。
    public let pageBackground: Color
    public let elevatedSurface: Color
    public let secondaryText: Color
    public let hairline: Color
    /// 设备已识别等正向状态文字颜色。
    public let successText: Color
    /// 待支付、即将到期等提醒文字颜色。
    public let warningText: Color
    /// 官方源公告，与普通应用源的源公告展示保持一致。
    public let sourceNoticeText: String?
    public let decorate: (AnyView, OfficialSourceDecoration) -> AnyView
    public let makeSourceNotice: ((String) -> AnyView)?
    public let makeNewsSection: (([OfficialSourceNewsItem]) -> AnyView)?
    public let makeDrawer: (OfficialSourceDrawerContent) -> AnyView
    public let makeApplicationRow: ((OfficialSourceApplication, OfficialSourceApplicationActions) -> AnyView)?

    public init(
        brandImage: Image,
        accent: Color,
        surface: Color,
        pageBackground: Color? = nil,
        elevatedSurface: Color? = nil,
        secondaryText: Color,
        hairline: Color,
        successText: Color = .green,
        warningText: Color = .orange,
        sourceNoticeText: String? = nil,
        makeSourceNotice: ((String) -> AnyView)? = nil,
        makeNewsSection: (([OfficialSourceNewsItem]) -> AnyView)? = nil,
        decorate: @escaping (AnyView, OfficialSourceDecoration) -> AnyView,
        makeDrawer: @escaping (OfficialSourceDrawerContent) -> AnyView,
        makeApplicationRow: ((OfficialSourceApplication, OfficialSourceApplicationActions) -> AnyView)? = nil
    ) {
        self.brandImage = brandImage
        self.accent = accent
        self.surface = surface
        self.pageBackground = pageBackground ?? surface
        self.elevatedSurface = elevatedSurface ?? surface
        self.secondaryText = secondaryText
        self.hairline = hairline
        self.successText = successText
        self.warningText = warningText
        self.sourceNoticeText = sourceNoticeText
        self.makeSourceNotice = makeSourceNotice
        self.makeNewsSection = makeNewsSection
        self.decorate = decorate
        self.makeDrawer = makeDrawer
        self.makeApplicationRow = makeApplicationRow
    }
}

@MainActor
public struct OfficialSourceApplicationActions {
    public let onGet: () -> Void
    public let onUnlock: () -> Void
    public init(onGet: @escaping () -> Void, onUnlock: @escaping () -> Void) {
        self.onGet = onGet; self.onUnlock = onUnlock
    }
}

@MainActor
public enum OfficialSourceDrawerHeightTier: Sendable {
    case compact, standard, expanded
}

@MainActor
public struct OfficialSourceDrawerContent {
    public let title: String
    public let onClose: () -> Void
    public let content: AnyView
    public let footer: AnyView
    public let heightTier: OfficialSourceDrawerHeightTier

    public init(title: String, onClose: @escaping () -> Void, content: AnyView, footer: AnyView, heightTier: OfficialSourceDrawerHeightTier = .standard) {
        self.title = title
        self.onClose = onClose
        self.content = content
        self.footer = footer
        self.heightTier = heightTier
    }
}

private struct OfficialSourceStyleModifier: ViewModifier {
    let style: OfficialSourceStyle
    let decoration: OfficialSourceDecoration

    func body(content: Content) -> some View {
        style.decorate(AnyView(content), decoration)
    }
}

extension View {
    func officialSourceStyled(_ style: OfficialSourceStyle, _ decoration: OfficialSourceDecoration) -> some View {
        modifier(OfficialSourceStyleModifier(style: style, decoration: decoration))
    }
}
#endif
