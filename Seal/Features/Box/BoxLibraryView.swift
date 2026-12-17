import SwiftUI

/// wd 入口适配层（移植时新增，非参考树文件）。
///
/// wd 的导航入口在 Box 目录外，本次移植不改那些文件：
/// `AppSection.box`（无条件显示）+ `RootTabView` 里
/// `NavigationStack { BoxLibraryView(isActive: selection == .box) }`。
/// 这里保留桩的同名同签名，内部直接呈现移植进来的生产 Box 根视图
/// `BoxLibraryHomeView`（参考树 RootTabView 也是裸放它；
/// `BoxHomeView` 自带 `.toolbar(.hidden, for: .navigationBar)`，
/// 外层 NavigationStack 不会多出一根导航栏，LegacyContainerRoute
/// 的 navigationDestination 也不受影响）。
///
/// `isActive` 只用来在切回 Box 页签时发刷新通知：wd 可从应用页/源页
/// DEBUG 导入进 Box，TabView 又保活页面，不刷新会看到旧列表。
/// 本文件不加 `#if DEBUG`：Box 页签无条件显示（与参考树一致）。
struct BoxLibraryView: View {
    let isActive: Bool

    var body: some View {
        BoxLibraryHomeView()
            .onChange(of: isActive) { _, active in
                guard active else { return }
                NotificationCenter.default.post(
                    name: BoxLibraryRefreshNotice.notification, object: nil)
            }
    }
}
