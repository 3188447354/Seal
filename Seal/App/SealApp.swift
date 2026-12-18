import SwiftUI
import UIKit

/// SwiftUI still owns the window and handles non-file deep links.
@MainActor
final class SealFileSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        receive(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        receive(contexts)
    }

    private func receive(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts where context.url.isFileURL {
            SealIncomingURLQueue.shared.enqueue(context.url, via: context.options.openInPlace ? "场景原位打开" : "场景副本")
        }
    }
}

final class SealAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if let url = launchOptions?[.url] as? URL, url.isFileURL {
            SealIncomingURLQueue.shared.enqueue(url, via: "启动参数")
        }
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication {
            configuration.delegateClass = SealFileSceneDelegate.self
            for context in options.urlContexts where context.url.isFileURL {
                SealIncomingURLQueue.shared.enqueue(context.url, via: "创建窗口")
            }
        }
        return configuration
    }

    func application(
        _ application: UIApplication, open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        SealIncomingURLQueue.shared.enqueue(url, via: "应用回调")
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
        let defaults = UserDefaults.standard
        // The removed manual loopback override must not survive an upgrade.
        defaults.removeObject(forKey: "seal.device.customEndpoint")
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
        // Install before the first view appears so a cold launch is observable too.
        SealIncomingURLQueue.shared.diagnostic = { [log = container.logStore] message in
            Task { try? await log?.append(category: .ipaImport, message: message) }
        }
        if let log = container.logStore {
            Task.detached(priority: .utility) {
                let summary = SealRuntimeCapabilities.summary()
                try? await log.append(category: .system, message: summary)
            }
        }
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
                        incomingURLQueue: incomingURLQueue,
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
                incomingURLQueue.enqueue(url, via: "SwiftUI")
            }
            .onAppear {
                incomingURLQueue.isPickingFile = { [weak apps = container.appsViewModel] in
                    apps?.isImporterPresented == true || apps?.hasImportTransfer == true
                }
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

/** Only report declarations and signed grants. A missing signature is unknown,
    and a declared capability is not proof that an iOS operation succeeded. */
enum SealRuntimeCapabilities {
    static func summary() -> String {
        let bundle = Bundle.main
        let root = bundle.bundleURL
        let info = bundle.infoDictionary ?? [:]
        let widget = root.appending(path: "PlugIns").appending(path: SealWidgetSnapshot.extensionBundleName)
        let host = SealSignedCapabilities.entitlements(in: root)
        let companion = SealSignedCapabilities.entitlements(in: widget)
        let packet = SealSignedCapabilities.packetTunnelAvailability(in: root)
        let id = bundle.bundleIdentifier ?? ""
        let marker = SealInstalledAppMarker.evidence(for: id, info: info)?.source.rawValue ?? "未标记"
        let profile = ProvisioningProfileReader.runningSealDistribution?.title ?? "开发或未识别"
        let types = (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? [])
            .flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        let appID = host?["application-identifier"] as? String
        let match = appID.map { $0.hasSuffix("." + id) }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "是" : "否" } ?? "未知" }
        let groupKey = "com.apple.security.application-groups"
        let shared: String
        if let host, let companion {
            let groups = Set(host[groupKey] as? [String] ?? []).intersection(companion[groupKey] as? [String] ?? [])
            let key = SealWidgetSnapshot.widgetKeychainEntitlementKey
            let commonKeys = SealWidgetSnapshot.sharedKeychainAccessGroups(
                hostApplicationID: appID, widgetApplicationID: companion["application-identifier"] as? String,
                hostGroups: host[key] as? [String] ?? [], widgetGroups: companion[key] as? [String] ?? [],
                appGroups: [], hostBundleID: id.lowercased()
            )
            shared = "共同应用组=\(flag(!groups.isEmpty))，共享钥匙串候选=\(flag(!commonKeys.isEmpty))"
        } else {
            shared = "共享授权未知"
        }
        return [
            "Seal 运行包核对，来源标记=\(marker)，描述文件=\(profile)，应用标识匹配=\(flag(match))",
            "IPA 声明=\(flag(types.contains("com.apple.itunes.ipa")))，原位打开=\(flag(info["LSSupportsOpeningDocumentsInPlace"] as? Bool))",
            "文件共享=\(flag(info["UIFileSharingEnabled"] as? Bool))，隧道双端授权=\(flag(packet))",
            "小组件扩展=\(flag(SealWidgetSnapshot.hasWidgetExtension))，\(shared)",
            "续签指令资源=\(flag(AutomaticRenewalShortcut.bundledFile() != nil))"
        ].joined(separator: "，")
    }
}

// wd-box 1.1.3 packaging

// wd-box build trigger 2
