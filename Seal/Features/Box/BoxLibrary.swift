import Foundation

/// wd 入口适配层（移植时新增，非参考树文件）。
///
/// wd 原桩的调用点在 Box 目录外，本次移植不改那些文件：
/// `AppsRootView` / `AppSourcesRootView` 的 DEBUG「导入 Box」走
/// `BoxLibrary.shared.importIPA(url).name`。这里保留同名同签名，
/// 内部转调移植进来的 `BoxImportLibrary`（返回 `BoxImportedApp`，
/// 同样有 `name`），导入落进同一套 BoxV2 库，Box 页能直接看到。
///
/// 旧桩的其余 API（`BoxGuest`、`guests()`、容器增删/备份等）没有
/// Box 目录外的生产调用点，未保留；旧桩测试
/// `SealTests/Box/BoxLibraryTests` 已删除（参考树 Box 测试已移植）。
struct BoxLibrary: Sendable {
    static let shared = BoxLibrary()

    /// 与 `BoxLibraryHomeView` 各持一个 `BoxImportLibrary` actor 实例
    /// （参考树主页也是 `BoxImportLibrary.live()` 自建实例）；两者读写
    /// 同一 App Group 库目录，靠文件落盘对齐，导入后发刷新通知让
    /// 已在场的 Box 页重读列表。
    private static let library = BoxImportLibrary.live()

    @discardableResult
    func importIPA(_ source: URL) async throws -> BoxImportedApp {
        // importIPA 要求调用方明说哪些容器在运行：就地升级会删常驻
        // Guest 并替换 Original.ipa，绝不能在客运行时做（SEAL-BOX-522）。
        let running = await MainActor.run { BoxMultitaskManager.shared.runningContainerIDs }
        let app = try await Self.library.importIPA(source, runningContainerIDs: running)
        await MainActor.run {
            NotificationCenter.default.post(name: BoxLibraryRefreshNotice.notification, object: nil)
        }
        return app
    }
}

/// Box 库被 Box 页之外改动（wd 的应用页/源页 DEBUG 导入、切回 Box
/// 页签）时通知 `BoxLibraryHomeView` 重读列表。参考树没有这条路：
/// 它的导入只发生在 Box 页内，靠导入流程自己刷新。
enum BoxLibraryRefreshNotice {
    static let notification = Notification.Name("com.mjorb.seal.box.libraryRefresh")
}
