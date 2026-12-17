import SwiftUI

struct AppIconFallbackView: View {
    let title: String

    var body: some View {
        Color.sealTextSecondary.opacity(0.10)
            .accessibilityLabel("\(title) 无图标")
    }
}

/// 微信/QQ 指定名单行的品牌图标：仓库内已有 BrandWechat/BrandQQ 资源
/// （社群页在用），App Store 版行没有已装记录图标时用它，不许空白占位。
struct SealGlassBrandIconView: View {
    let kind: SealGlassAppKind

    var body: some View {
        Image(kind == .weChat ? "BrandWechat" : "BrandQQ")
            .resizable()
            .scaledToFill()
            .accessibilityLabel("\(kind.displayName) 图标")
    }
}
