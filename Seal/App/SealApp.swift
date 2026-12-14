import SwiftUI
import UIKit

/// 只承接 SwiftUI 没有对应回调的系统事件：后台 URLSession 事件交付完毕的通知。
/// 更新下载的后台会话（`UpdateIPADownloader`）在进程被杀后由系统重新拉起交付
/// 事件，系统要求 App 在 `handleEventsForBackgroundURLSession` 里收下
/// completionHandler、并在事件全部处理完后调用它，否则后续唤醒会被推迟。
/// 下载器侧在 `urlSessionDidFinishEvents` 里取出并执行这个 handler（见
/// `UpdateIPADownloader.setBackgroundSessionCompletionHandler`）。
final class SealAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        SealIncomingURLQueue.shared.enqueue(url)
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        UpdateIPADownloader.setBackgroundSessionCompletionHandler(for: identifier, completionHandler)
    }
}

/// Retains access from the scene callback through foreground and onboarding transitions.
final class SealIncomingURL: Identifiable {
    let id = UUID()
    let url: URL
    private let hasSecurityScope: Bool

    init(_ url: URL) {
        self.url = url
        hasSecurityScope = url.isFileURL && url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
final class SealIncomingURLQueue: ObservableObject {
    static let shared = SealIncomingURLQueue()
    @Published var requests: [SealIncomingURL] = []
    private var importing = Set<URL>()
    private var recoveringInbox = false
    var logStore: SealLogStore?

    func enqueue(_ url: URL) {
        let key = url.standardizedFileURL
        guard !importing.contains(key),
              !requests.contains(where: { $0.url.standardizedFileURL == key }) else { return }
        requests.append(SealIncomingURL(url))
        if url.isFileURL {
            Task { try? await logStore?.append(category: .ipaImport, message: "系统收到外部分享文件：\(url.lastPathComponent)") }
        }
    }

    func begin(_ request: SealIncomingURL) {
        importing.insert(request.url.standardizedFileURL)
    }

    func finish(_ request: SealIncomingURL, accepted: Bool) {
        importing.remove(request.url.standardizedFileURL)
        let inbox = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory).resolvingSymlinksInPath()
        let source = request.url.resolvingSymlinksInPath()
        if accepted && source.deletingLastPathComponent() == inbox {
            try? FileManager.default.removeItem(at: source)
        }
    }

    func recoverInbox() {
        guard !recoveringInbox else { return }
        recoveringInbox = true
        Task {
            defer { recoveringInbox = false }
            let files = await Task.detached(priority: .utility) {
                let inbox = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)
                return ((try? FileManager.default.contentsOfDirectory(
                    at: inbox, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )) ?? []).filter { ["ipa", "zip"].contains($0.pathExtension.lowercased()) }
            }.value
            for file in files { enqueue(file) }
        }
    }
}

// 不再用 @main：进程入口已移到 Seal/App/main.m，先由 Box 运行时分流
// （进客 / 回宿主），回宿主时才经文件末尾的 SealSwiftMain 调到这里。
// 这样客进程不会先把 SwiftUI 生命周期与 init 副作用跑一遍再伪造身份。
@MainActor
struct SealApp: App {
    @UIApplicationDelegateAdaptor(SealAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    private let container: AppContainer
    private let notificationPresenter: SealNotificationPresenter
    private let pendingFirstLaunch: Bool
    private static let pendingFirstLaunchKey = "firstRun.pendingAgreement"

    init() {
        // Configure the native phone tab bar before SwiftUI creates it.
        // Four 72pt items plus three 4pt gaps target a 300pt item group.
        // UIKit remains responsible for the floating glass platter and safe area.
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone {
            let tabBar = UITabBar.appearance()
            tabBar.itemPositioning = .centered
            tabBar.itemWidth = 72
            tabBar.itemSpacing = 4
        }
        let defaults = UserDefaults.standard
        let firstLaunch = defaults.bool(forKey: Self.pendingFirstLaunchKey)
            || (!AppContainer.hasExistingAppStore()
                && defaults.integer(forKey: AgreementVersion.storageKey) == 0)
        pendingFirstLaunch = firstLaunch
        if firstLaunch {
            defaults.set(true, forKey: Self.pendingFirstLaunchKey)
        }
        let notificationPresenter = SealNotificationPresenter()
        notificationPresenter.install()
        self.notificationPresenter = notificationPresenter
        let container = AppContainer.live()
        self.container = container
        // App Intent / 后台回调不在 SwiftUI 的视图树里、拿不到 environment
        // ⇒ 把这份容器接出去给它们用（只读，见 `SealAppEnvironment`）。
        SealAppEnvironment.install(container)
        SealAppShortcuts.updateAppShortcutParameters()
        // 钥匙串可访问性迁移：**必须同步、且必须在任何钥匙串读取之前**。
        // 锁屏下的后台续签要现读账号密钥与 anisette，条目若还是 `WhenUnlocked` 就会失败
        // （真机表现：日志只剩一句 `Seal.KeychainError 1`）。见 `SealKeychainAccessibility`。
        container.migrateKeychainAccessibilityIfNeeded()
    }

    @StateObject private var incomingURLQueue = SealIncomingURLQueue.shared
    @State private var agreementAccepted = !needsAgreementOnboarding()

    private func acceptAgreement() {
        let defaults = UserDefaults.standard
        if pendingFirstLaunch, SealFirstRunEntry.shouldOfferAfterConsent(
            previousAgreementVersion: defaults.integer(forKey: AgreementVersion.storageKey),
            status: defaults.string(forKey: SealFirstRunEntry.storageKey) ?? ""
        ) {
            defaults.set(SealFirstRunEntry.welcome, forKey: SealFirstRunEntry.storageKey)
        }
        defaults.set(AgreementVersion.current, forKey: AgreementVersion.storageKey)
        defaults.removeObject(forKey: Self.pendingFirstLaunchKey)
        agreementAccepted = true
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if agreementAccepted {
                    RootTabView(
                        appsViewModel: container.appsViewModel,
                        settingsViewModel: container.settingsViewModel,
                        sourcesViewModel: container.sourcesViewModel,
                        certificateExportHandler: container.certificateExportHandler,
                        installChannel: container.installChannel,
                        incomingURLs: $incomingURLQueue.requests,
                        migrateKeychainAccessibility: {
                            container.migrateKeychainAccessibilityIfNeeded()
                        }
                    )
                } else {
                    NavigationStack {
                        AgreementOnboardingView(
                            onAgreed: acceptAgreement,
                            onDeclined: { /* 留在协议页，用户必须同意才能使用 */ }
                        )
                    }
                }
            }
            .onOpenURL { url in
                incomingURLQueue.enqueue(url)
            }
            .onAppear {
                incomingURLQueue.logStore = container.logStore
                Task.detached(priority: .utility) { UpdateIPADownloader.restoreBackgroundSessions() }
                incomingURLQueue.recoverInbox()
                let isForeground = scenePhase == .active
                if isForeground { SealLocalOTAInstaller.shared.prefetchIdentityIfNeeded() }
                container.backgroundKeepAlive.setApplicationForeground(isForeground)
                container.appsViewModel.setApplicationForeground(isForeground)
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    SealLocalOTAInstaller.shared.prefetchIdentityIfNeeded()
                    Task { await container.widgetAppStore?.scheduleWidgetRefresh() }
                    incomingURLQueue.recoverInbox()
                    container.backgroundKeepAlive.setApplicationForeground(true)
                    container.appsViewModel.setApplicationForeground(true)
                case .background:
                    container.backgroundKeepAlive.setApplicationForeground(false)
                    container.appsViewModel.setApplicationForeground(false)
                case .inactive:
                    break
                @unknown default:
                    break
                }
            }
        }
    }
}

/// main.m 分流回宿主后调用的 Swift 入口（C 符号 `SealSwiftMain`）。
/// argc/argv 不用转发：SwiftUI 的 `App.main()` 内部自己从
/// `CommandLine` 取参数调 UIApplicationMain，与原来 @main 时一致。
/// main() 在主线程执行，`assumeIsolated` 只是把这一事实告诉编译器，
/// 不做任何线程跳转。
@_cdecl("SealSwiftMain")
func SealSwiftMain(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    MainActor.assumeIsolated {
        SealApp.main()
    }
    return 0
}
