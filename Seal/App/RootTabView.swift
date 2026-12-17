import SwiftUI
// `NSUserActivityTypeLiveActivity` 由 WidgetKit 定义（不是 ActivityKit），
// 只 import ActivityKit 会编译不过。
import WidgetKit
import UIKit

private struct ExternalJITRequest {
    let bundleIdentifier: String?
    let processID: Int32?
    let appName: String
    let script: VerifiedJITScript.Selection
    let sourceScheme: String
}

private struct AnnouncementNotice: Identifiable {
    let id = UUID()
    let announcements: [SealClientConfiguration.Announcement]
}

struct RootTabView: View {
    @ObservedObject var appsViewModel: AppsViewModel
    @ObservedObject var settingsViewModel: SettingsViewModel
    let sourcesViewModel: AppSourcesViewModel
    let certificateExportHandler: CertificateExportHandler
    let installChannel: (any InstallChannel)?
    @ObservedObject var incomingURLQueue: SealIncomingURLQueue
    @State private var isHandlingIncomingFile = false
    @State private var receivedFileID: UUID?
    @State private var liveJITMessage: String?
    @State private var activeExternalJITRequest: ExternalJITRequest?
    @State private var liveJITBannerID = UUID()
    @State private var liveJITBusyMessage: String?
    @State private var liveJITFailure: ImportFailure?
    /// 回到前台时补做钥匙串可访问性迁移（见 `AppContainer.migrateKeychainAccessibilityIfNeeded`）。
    ///
    /// 🔴 这个钩子不是锦上添花：进程若在**锁屏**时被快捷指令冷启动，那次迁移会被系统拒绝
    /// （`errSecInteractionNotAllowed`），而保活让这个进程活很久 —— 用户解锁后打开 Seal 时
    /// `SealApp.init()` 不会再跑。没有这个钩子，迁移就一直没有机会做，锁屏续签会继续失败。
    /// 迁移本身幂等（迁过就短路），所以每次回到前台调用都无所谓。
    let migrateKeychainAccessibility: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SealFirstRunEntry.storageKey) private var firstRunStatus = ""
    @AppStorage("firstRun.appID") private var firstRunAppID = ""
    @AppStorage("firstRun.active") private var firstRunIsActive = false
    @State private var isFirstRunWelcomePresented = false
    @State private var permissionInFlight = false
    @State private var checkedLaunchVPN = false
    @State private var resumedGuide = false
    @State private var permissionsFinished = false
    @AppStorage(SealUsageConsent.key) private var usageConsent = SealUsageConsent.undecided
    @State private var usageAvailable = false
    @State private var usageAlertPresented = false
    @State private var usageDetailsRequested = false
    @State private var firstRunIgnoredImportID: UUID?
    @State private var firstRunCompletedNow = false
    @State private var selection: AppSection = .apps
    #if DEBUG
    @State private var containerLaunchRequest: ContainerLaunchRequest?
    #endif
    @State private var isSelectingPendingApps = false
    @State private var opensPendingApps = false
    @State private var signingWidgetAppID: String?
    @State private var hidesSourceTabBar = false
    @State private var incomingSourceAddresses: String?
    @State private var isAppearanceThemePresented = false
    @State private var isCustomAccentColorPresented = false
    @State private var shouldPresentCustomAccentColorAfterThemeDismiss = false
    /// 外观抽屉已请求但还没拿到台面（被批量结果挡下或正等交接）时的意愿登记，
    /// 台面空出/转正时凭它补呈现，见 `claimRootSheet`。
    @State private var wantsAppearanceSheet = false
    /// 更新提示遇到签名、续签、导入或其他抽屉时只暂缓，不打断当前操作。
    @State private var updateSheetVisible = false
    @State private var launchCheckInProgress = false
    @State private var lastLaunchCheckAt: Date?
    @StateObject private var updateCoordinator = UpdatePresentationCoordinator()
    @State private var pendingAnnouncements: [SealClientConfiguration.Announcement] = []
    @State private var seenAnnouncements: Set<SealClientConfiguration.Announcement> = []
    @AppStorage("seal.announcements.hidden.v1") private var hiddenAnnouncementData = Data()
    @AppStorage("seal.appCollection.visible") private var showsAppCollection = true
    @AppStorage("seal.appCollection.maintenanceRecovery") private var cachedMaintenanceRecovery: TimeInterval = 0
    @State private var presentedAnnouncement: AnnouncementNotice?
    @State private var hidesPresentedAnnouncements = false
    /// 全局抽屉仲裁器：根层持有，注入应用页共用 —— 更新抽屉、外观抽屉与
    /// 应用页四张业务抽屉同一时刻只许一张在场（2026-10-23 统一仲裁域）。
    @State private var sheetArbiter = SheetArbiter()
    @AppStorage("appearance.accent") private var accentRawValue = SealAccentTheme.system.rawValue
    @AppStorage(SealAccentTheme.customHexStorageKey) private var customAccentHex = SealAccentTheme.defaultCustomHex
    @AppStorage(PairingCodeNotification.pendingOpenKey) private var hasPendingPairingNotificationTap = false
    @AppStorage(BackgroundRenewalNotificationRoute.pendingTapKey)
    private var hasPendingBackgroundRenewalNotificationTap = false
    @AppStorage(OfficialSourceNotificationRoute.pendingTapKey)
    private var hasPendingOfficialSourceNotificationTap = false
    @AppStorage(BackgroundRenewalNotificationRoute.pendingTapRevisionKey)
    private var backgroundRenewalNotificationTapRevision = 0
    private enum UpdateAction {
        case importPackage(URL)
        case importSharedPackage(SealIncomingURL)
        case renew
    }

    @State private var pendingUpdateAction: UpdateAction?
    @State private var isRunningUpdateAction = false
    /// 相同完整性问题组合只提示一次，正常更新后不重复弹窗。
    @AppStorage("integrityWarningDismissedSignature") private var integrityWarningDismissedSignature = ""
    /// 自检告警（2026-10-25）：启动时跑一次，只对尚未确认过的问题组合提示。
    @State private var tamperCheckDone = false
    @State private var tamperFindings: [AppIntegrityIssue] = []
    @State private var isTamperWarningPresented = false

    var body: some View {
        let update = remoteNoticePresentation(mainTabs
            .allowsHitTesting(!blocksRegularInteractionForUpdate && presentedAnnouncement == nil)
            .accessibilityHidden(blocksRegularInteractionForUpdate || presentedAnnouncement != nil))
        let lifecycle = lifecycleHandling(update)
        let operationRouting = operationRouting(lifecycle)
        let urls = urlHandling(operationRouting)
        let appearance = appearancePresentation(urls)
        return usageHandling(permissionHandling(firstRunHandling(integrityPresentation(appearance))))
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard phase == .active else { return }
                // A scene transition must not cancel receipt of a one-time result.
                Task { await DeviceBindingController.shared.refresh() }
            }
            .task { await sourcesViewModel.loadLocalCache() }
            .task { await sourcesViewModel.loadOfficialPublicCache() }
            .task { await sourcesViewModel.restoreSourceDownloadStatus() }
            .overlay(alignment: .bottom) {
                if let message = liveJITMessage {
                    HStack(spacing: 8) {
                        if activeExternalJITRequest != nil { ProgressView().tint(.sealAccent) }
                        else { Image(systemName: "checkmark.circle.fill") }
                        VStack(spacing: 4) {
                            Text(message)
                            if let liveJITBusyMessage {
                                Text(liveJITBusyMessage)
                                    .font(.footnote)
                            }
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .sealReadableWidth()
                    .padding(.bottom, 80)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .sheet(item: $liveJITFailure) { failure in
                SealDrawer(title: "JIT 启用失败", heightTier: .notice) {
                    VStack(alignment: .leading, spacing: 12) {
                        if failure.title != "无法启用 JIT" {
                            Text(failure.title)
                                .font(.headline)
                                .foregroundStyle(Color.sealWarning)
                        }
                        Text(failure.reason)
                            .font(.body)
                            .foregroundStyle(.primary)
                        if failure.recovery.isEmpty == false {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("处理建议")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(failure.recovery)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.sealTextSecondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .sealContentCard(.compact)
                } footer: {
                    Button("关闭") { liveJITFailure = nil }
                        .sealPrimaryAction(cornerRadius: 14)
                }
            }
    }

    private func remoteNoticePresentation<Content: View>(_ content: Content) -> some View {
        content
        .tint(.sealAccent)
        .modifier(SealAppearancePreference())
        .toolbar(sheetArbiter.current == .appUpdate || sheetArbiter.current == .announcement
                 || (selection == .sources && hidesSourceTabBar) ? .hidden : .automatic, for: .tabBar)
        .sealScreenBackground()
        .background {
            Color.clear
                .sheet(item: updateNoticeItem, onDismiss: updateSheetDidDismiss) { notice in
                    UpdateNoticeView(
                        notice: notice,
                        applications: appsViewModel.installedApps,
                        onDismiss: updateCoordinator.dismissNotice,
                        onImport: { pendingUpdateAction = .importPackage($0) },
                        onRenew: { pendingUpdateAction = .renew }
                    )
                    .onAppear {
                        updateSheetVisible = true
                        handleIncomingURL()
                        updateCoordinator.markNoticePresented(version: notice.version)
                    }
                }
        }
        .overlay {
            if let notice = presentedAnnouncement {
                AnnouncementsNoticeView(
                    announcements: notice.announcements,
                    hidesAnnouncements: $hidesPresentedAnnouncements,
                    onDismiss: dismissAnnouncement
                )
                    .onAppear {
                        seenAnnouncements.formUnion(notice.announcements)
                        pendingAnnouncements.removeAll { seenAnnouncements.contains($0) }
                    }
            }
        }
        .task(id: scenePhase) {
            usageAvailable = false
            guard scenePhase == .active else { return }
            appsViewModel.resumeCellularInstallationAfterLaunch()
            if settingsViewModel.pairingRecord == nil {
                await settingsViewModel.refreshStoredPairing()
            }
            guard let config = await SealClientConfigurationStore.shared.configuration(force: true),
                  !Task.isCancelled else { return }
            usageAvailable = config.usageStatistics == true
            if let shouldShow = config.showAppCollection, shouldShow != showsAppCollection {
                showsAppCollection = shouldShow
            }
            let recovery = config.appCollectionMaintenance?.activeRecoveryTimestamp ?? 0
            if cachedMaintenanceRecovery != recovery { cachedMaintenanceRecovery = recovery }
            let hidden = Set(hiddenAnnouncementKeys)
            pendingAnnouncements = config.announcements.filter {
                !seenAnnouncements.contains($0) && !hidden.contains($0.suppressionKey)
            }
        }
        .task(id: scenePhase == .active && settingsViewModel.pairingRecord != nil) {
            guard scenePhase == .active, settingsViewModel.pairingRecord != nil else { return }
            await settingsViewModel.monitorForegroundTunnelRoute()
        }
    }

    private func lifecycleHandling<Content: View>(_ content: Content) -> some View {
        content
        .onContinueUserActivity(NSUserActivityTypeLiveActivity) { _ in
            openPairingSettings()
        }
        .onChange(of: hasPendingPairingNotificationTap) { hasPendingTap in
            guard hasPendingTap else { return }
            schedulePendingPairingScreenRequest()
        }
        .onChange(of: backgroundRenewalNotificationTapRevision) { _, _ in
            routeToAppsForPendingBackgroundRenewalResult()
        }
        .task {
            updateCoordinator.sceneDidChange(isActive: scenePhase == .active)
            schedulePendingPairingScreenRequest()
            routeToAppsForPendingBackgroundRenewalResult()
            await performLaunchCheck(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            handleIncomingURL()
            schedulePendingPairingScreenRequest()
            routeToAppsForPendingBackgroundRenewalResult()
        }
    }

    private func operationRouting<Content: View>(_ content: Content) -> some View {
        content
        .onChange(of: appsViewModel.shouldOpenSettings) { shouldOpen in
            guard shouldOpen else { return }
            selection = .settings
            settingsViewModel.requestedRoute = appsViewModel.requestedSettingsRoute
                ?? settingsViewModel.environment.nextSetupStep.map(SettingsRoute.init)
                ?? .account
            appsViewModel.requestedSettingsRoute = nil
            appsViewModel.shouldOpenSettings = false
        }
        .onChange(of: appsViewModel.shouldOpenApps) { shouldOpen in
            guard shouldOpen else { return }
            // 被双重认证中断的签名自动续跑：切回「应用」页，
            // 签名抽屉由 `selectedOperationApp` 在那边呈现。
            selection = .apps
            appsViewModel.shouldOpenApps = false
        }
        .onChange(of: scenePhase) { phase in
            updateCoordinator.sceneDidChange(isActive: phase == .active)
            guard phase == .active else { return }
            schedulePendingPairingScreenRequest()
            routeToAppsForPendingBackgroundRenewalResult()
            routeToSourcesForPendingOfficialSourceNotification()
            // 只回收已过期的配对活动，不中断仍在系统设置中进行的配对。
            settingsViewModel.discardExpiredPairingPresentationIfNeeded()
            // 此刻设备必然已解锁 ⇒ 是补做钥匙串迁移最可靠的时机（锁屏冷启动那次会被系统拒绝）。
            migrateKeychainAccessibility()
            Task {
                await performLaunchCheck()
            }
        }
        .onChange(of: hasPendingOfficialSourceNotificationTap) { _, pending in
            if pending { routeToSourcesForPendingOfficialSourceNotification() }
        }
        .onChange(of: updateCoordinator.presentedNotice?.id) { _, noticeID in
            if noticeID == nil {
                sheetArbiter.cancelPending(.appUpdate)
                if sheetArbiter.current == .appUpdate && !updateSheetVisible && pendingUpdateAction == nil {
                    _ = sheetArbiter.sheetDidDismiss(.appUpdate)
                }
            }
        }
        .onChange(of: sheetArbiter.current) { current in
            // 外观抽屉经交接转正：此刻才真正置呈现状态。
            if current == .appearance, wantsAppearanceSheet {
                wantsAppearanceSheet = false
                isAppearanceThemePresented = true
            }
            // 台面空出来时补认领：认领时被批量结果挡下（不替用户消费未看过的
            // 结果）的根层抽屉，在结果抽屉关闭后于此重新认领。
            guard current == nil else { return }
            if wantsAppearanceSheet {
                claimRootSheet(.appearance)
            }
        }
        .onChange(of: sheetArbiter.pending) { pending in
            if pending == .operation, sheetArbiter.current == .announcement {
                dismissAnnouncement()
                return
            }
            guard pending == .batchResult else { return }
            if sheetArbiter.current == .appUpdate && !updateCoordinator.requiresUpdate {
                updateCoordinator.dismissNotice()
            } else if sheetArbiter.current == .announcement {
                dismissAnnouncement()
            } else if sheetArbiter.current == .appearance {
                wantsAppearanceSheet = false
                dismissRootArbitratedSheet()
            }
        }
        .onChange(of: isCustomAccentColorPresented) { isPresented in
            // 自定义颜色浮层关闭且主题抽屉没有接续打开时，外观认领释放。
            guard isPresented == false,
                  isAppearanceThemePresented == false,
                  sheetArbiter.current == .appearance else { return }
            _ = sheetArbiter.sheetDidDismiss(.appearance)
        }
    }

    private func urlHandling<Content: View>(_ content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if scenePhase == .active && selection == .apps && isHandlingIncomingFile && appsViewModel.phase == .idle
                    && appsViewModel.sheetDraft == nil && appsViewModel.alertFailure == nil && receivedFileID == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在接收 IPA").font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .allowsHitTesting(false)
                } else if scenePhase == .active && selection == .apps && !isHandlingIncomingFile,
                   let receivedFileID {
                    Text("IPA 已导入")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        .task(id: receivedFileID) {
                            try? await Task.sleep(for: .seconds(1.2))
                            if !Task.isCancelled { self.receivedFileID = nil }
                        }
                        .onDisappear {
                            if self.receivedFileID == receivedFileID { self.receivedFileID = nil }
                        }
                }
            }
            .onChange(of: appsViewModel.incomingCertificate?.id) { _, id in if id == nil { handleIncomingURL() } }
            .onChange(of: startupDialogOpen) { _, open in if !open { handleIncomingURL() } }
            .onChange(of: incomingURLQueue.requests.map(\.id), initial: true) { _, _ in handleIncomingURL() }
            .onChange(of: scenePhase) { _, _ in handleIncomingURL() }
            .onChange(of: appsViewModel.sheetDraft?.id) { _, _ in handleIncomingURL() }
            .onChange(of: appsViewModel.phase) { _, _ in handleIncomingURL() }
            .onChange(of: isRunningUpdateAction) { _, _ in handleIncomingURL() }
            .onChange(of: appsViewModel.hasImportTransfer) { _, _ in handleIncomingURL() }
            .onChange(of: updateCoordinator.requiresUpdate) { _, _ in handleIncomingURL() }
            .onChange(of: sheetArbiter.current) { _, _ in handleIncomingURL() }
    }

    private var startupDialogOpen: Bool {
        permissionInFlight || isFirstRunWelcomePresented || isTamperWarningPresented || usageAlertPresented
    }

    private func handleIncomingURL() {
        let canImport = !startupDialogOpen && !isHandlingIncomingFile && scenePhase == .active && appsViewModel.incomingCertificate == nil
            && sheetArbiter.current != .announcement
            && appsViewModel.sheetDraft == nil && appsViewModel.phase == .idle
            && !appsViewModel.hasImportTransfer
        let requiresUpdate = updateCoordinator.requiresUpdate
        guard let index = incomingURLQueue.requests.firstIndex(where: { request in
            #if DEBUG
            if ContainerLaunchLink.matches(request.url) {
                return !requiresUpdate && scenePhase == .active && sheetArbiter.isIdle
            }
            #endif
            if Self.isSourceSubscriptionURL(request.url) {
                return !requiresUpdate && scenePhase == .active && sheetArbiter.isIdle
            }
            if PairingDeepLink.matches(request.url) {
                return !requiresUpdate && scenePhase == .active
            }
            if BoxLaunchURLRequest.isBoxLaunchURL(request.url) {
                return scenePhase == .active
            }
            if Self.isExternalJITURL(request.url) { return !requiresUpdate && scenePhase == .active }
            if requiresUpdate {
                if request.url.isFileURL {
                    return canImport && pendingUpdateAction == nil && !isRunningUpdateAction
                        && updateSheetVisible && sheetArbiter.current == .appUpdate
                }
                return Self.isRenewalCallback(request.url) || LocalDevVPNLink.isCallback(request.url)
            }
            return !request.url.isFileURL || canImport
        }) else {
            if scenePhase == .active && incomingURLQueue.requests.contains(where: { $0.url.isFileURL }) {
                let waiting = [
                    (isHandlingIncomingFile, "上一份分享"), (appsViewModel.sheetDraft != nil, "导入确认"),
                    (appsViewModel.phase != .idle || appsViewModel.hasImportTransfer, "当前任务"),
                    (sheetArbiter.current == .announcement, "公告"), (requiresUpdate, "更新")
                ].compactMap { $0.0 ? $0.1 : nil }
                incomingURLQueue.diagnostic?("外部分享等待处理，等待项=\(waiting.joined(separator: "、"))")
            }
            return
        }
        let request = incomingURLQueue.take(at: index)
        let url = request.url
        #if DEBUG
        if ContainerLaunchLink.matches(url) {
            if let id = ContainerLaunchLink.appID(from: url) {
                containerLaunchRequest = ContainerLaunchRequest(appID: id)
                selection = .box
            }
            Task { handleIncomingURL() }
            return
        }
        #endif
        if url.isFileURL {
            if requiresUpdate {
                pendingUpdateAction = .importSharedPackage(request)
                return
            }
            opensPendingApps = true
            selection = .apps
            receivedFileID = nil
            isHandlingIncomingFile = true
            Task {
                let completion = appsViewModel.importCompletionCount
                let accepted = await incomingURLQueue.importOnce(request) { file in
                    await appsViewModel.importSharedFile(request, from: file)
                }
                if accepted && scenePhase == .active && selection == .apps && appsViewModel.importCompletionCount != completion {
                    receivedFileID = request.id
                }
                isHandlingIncomingFile = false
                handleIncomingURL()
            }
        } else if Self.isSourceSubscriptionURL(url) {
            let addresses = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .filter { $0.name == "url" }.compactMap(\.value).filter {
                    guard let components = URLComponents(string: $0),
                          ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
                          components.host?.isEmpty == false, components.user == nil, components.password == nil else { return false }
                    return !$0.contains(where: \.isNewline)
                } ?? []
            if !addresses.isEmpty {
                incomingSourceAddresses = ([incomingSourceAddresses].compactMap { $0 } + addresses).joined(separator: "\n")
                selection = .sources
            }
            Task { handleIncomingURL() }
        } else if BoxLaunchURLRequest.isBoxLaunchURL(url) {
            // seal://box-launch is a Box control URL (guest-to-guest jump
            // or return-to-host). It must be handled here, before the
            // LocalDevVPN callback branch below which matches any seal://
            // URL. app-id=ui only shows the Box tab; a guest UUID is
            // deposited for the Box library view to launch.
            selection = .box
            if let request = BoxLaunchURLRequest.parse(url) {
                if request.appID != nil {
                    BoxLaunchRequestInbox.deposit(request)
                } else {
                    // Return-to-host: hide the guest scene, Seal UI is
                    // underneath; the guest process stays alive.
                    BoxMultitaskManager.shared.handleReturnToHostRequest(
                        containerID: request.containerID)
                }
            } else if URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.contains(where: {
                    $0.name == "app-id" && $0.value == "ui"
                }) == true {
                // Return intent with a malformed container ID: still
                // hide the visible guest instead of leaving it on top
                // of the Seal UI with no landing.
                BoxLog.write("return url parse failed, hiding visible guest")
                BoxMultitaskManager.shared.handleReturnToHostRequest(
                    containerID: nil)
            } else {
                BoxLog.write("box-launch url parse failed, ignored")
            }
            Task { handleIncomingURL() }
        } else if url.host == "device-binding", url.scheme == "seal" || url.scheme == SealShortcutCallback.current {
            // A return link carries no identity and must never trigger the VPN callback.
            Task { await DeviceBindingController.shared.refresh() }
        } else if Self.isRenewalCallback(url) {
            selection = .apps
            appsViewModel.handleRenewalShortcutCallback(url)
        } else if url.scheme == "seal", url.host == SealWidgetSnapshot.routeHost {
            selection = .apps
            opensPendingApps = false
            signingWidgetAppID = url.lastPathComponent.isEmpty ? nil : url.lastPathComponent
        } else if Self.isRetiredRenewRequest(url) {
            // 旧版 seal://renew 入口已停用：旧快捷指令的这一回跳直接忽略，
            // 不再落到下面的 LocalDevVPN 回调分支。
            return
        } else if PairingDeepLink.matches(url) {
            openPairingSettings()
        } else if Self.isExternalJITURL(url) {
            handleExternalJITURL(url)
        } else if LocalDevVPNLink.isCallback(url) {
            if appsViewModel.hasPendingVPNRecovery {
                selection = .apps
            }
            Task {
                await settingsViewModel.testLocalDevVPN()
                await appsViewModel.resumePendingVPNAction()
                appsViewModel.resumeCellularInstallationAfterLaunch()
                await performLaunchCheck(force: true)
            }
        } else if certificateExportHandler.canHandle(url) {
            certificateExportHandler.handle(url)
        }
    }

    private static func isExternalJITURL(_ url: URL) -> Bool {
        guard url.host?.lowercased() == "enable-jit" else { return false }
        return ["seal", "sidestore", "stikjit", "stikdebug"].contains(url.scheme?.lowercased() ?? "")
    }

    private static func isSourceSubscriptionURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "seal" && url.host?.lowercased() == "add-source"
            && (url.path.isEmpty || url.path == "/")
    }

    /// 已下线的「无 Wi-Fi 续签」回跳地址：必须早于 `LocalDevVPNLink.isCallback`
    /// （后者认同任意 `seal://`），否则旧快捷指令会误触发 LocalDevVPN 回调。
    private static func isRetiredRenewRequest(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "seal" else { return false }
        return ["renew", "renew-all"].contains(url.host?.lowercased() ?? "")
    }

    private static func isLiveContainerBundleIdentifier(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["com.kdt.livecontainer", "com.kdt.livecontainer2", "com.kdt.livecontainer3"]
            .contains(where: { normalized == $0 || normalized.hasPrefix($0 + ".") })
    }

    /// 外部 JIT 请求只带 Bundle ID 时，把它映射成 Seal 记录里的应用显示名，
    /// 让横幅显示「正在为 MeloNX 启用 JIT」而不是一串 com.xxx 标识。
    private func resolvedJITTargetName(
        bundleIdentifier: String?,
        processID: Int32?
    ) -> String {
        guard let bundleIdentifier, bundleIdentifier.isEmpty == false else {
            return "进程 \(processID ?? 0)"
        }
        if Self.isLiveContainerBundleIdentifier(bundleIdentifier) { return "LiveContainer" }
        if let record = appsViewModel.apps.first(where: { record in
            [record.mappedBundleIdentifier, record.originalBundleIdentifier, record.preferredBundleIdentifier]
                .compactMap { $0 }
                .contains { $0.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }
        }) {
            let displayName = (record.preferredDisplayName ?? record.name).trimmingCharacters(in: .whitespacesAndNewlines)
            if displayName.isEmpty == false { return displayName }
        }
        return bundleIdentifier
    }

    private func queryValue(_ names: [String], in url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for name in names {
            if let value = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value,
               value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private func handleExternalJITURL(_ url: URL) {
        guard Self.isExternalJITURL(url) else { return }
        let bundleIdentifier = queryValue(["bundle-id", "bundleID", "bundle_id", "bundleId"], in: url)
        let rawPID = queryValue(["pid"], in: url)
        let processID: Int32?
        if let rawPID {
            guard let parsed = Int32(rawPID), parsed > 0 else {
                liveJITFailure = ImportFailure(
                    title: "无法启用 JIT",
                    reason: "请求中的进程 ID 无效。",
                    recovery: "返回发起请求的应用后重试",
                    code: "SEAL-JIT-016"
                )
                return
            }
            processID = parsed
        } else {
            processID = nil
        }
        guard bundleIdentifier != nil || processID != nil else {
            liveJITFailure = ImportFailure(
                title: "无法启用 JIT",
                reason: "请求没有目标应用或进程。",
                recovery: "返回发起请求的应用后重试",
                code: "SEAL-JIT-020"
            )
            return
        }
        if let bundleIdentifier,
           bundleIdentifier.rangeOfCharacter(from: .controlCharacters) != nil {
            liveJITFailure = ImportFailure(
                title: "无法启用 JIT",
                reason: "请求中的应用标识无效。",
                recovery: "返回发起请求的应用后重试",
                code: "SEAL-JIT-020"
            )
            return
        }

        let scriptName = queryValue(["script-name", "scriptName", "script_name"], in: url)
        let rawScript = queryValue(["script-data", "scriptData", "script_data"], in: url)
        let targetName = resolvedJITTargetName(
            bundleIdentifier: bundleIdentifier,
            processID: processID
        )
        // External requests can select a bundled script. Their payload is never executed.
        startExternalJIT(ExternalJITRequest(
            bundleIdentifier: bundleIdentifier,
            processID: processID,
            appName: targetName,
            script: VerifiedJITScript.selection(name: scriptName, payload: rawScript),
            sourceScheme: url.scheme?.lowercased() ?? "JIT"
        ))
    }

    private func startExternalJIT(_ request: ExternalJITRequest) {
        if let active = activeExternalJITRequest {
            guard active.bundleIdentifier?.lowercased() != request.bundleIdentifier?.lowercased()
                || active.processID != request.processID || active.script != request.script else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                liveJITBusyMessage = "另一个 JIT 任务正在进行，请完成后重试。"
            }
            return
        }
        let bannerID = UUID()
        liveJITBannerID = bannerID
        liveJITBusyMessage = nil
        let target = request.bundleIdentifier?.lowercased() ?? ""
        let isLiveContainer = Self.isLiveContainerBundleIdentifier(target)
            || appsViewModel.apps.contains {
                $0.belongsInInstalledList
                    && ($0.mappedBundleIdentifier ?? $0.originalBundleIdentifier).lowercased() == target
                    && Self.isLiveContainerBundleIdentifier($0.originalBundleIdentifier)
            }
        activeExternalJITRequest = request
        withAnimation(.easeOut(duration: 0.2)) {
            liveJITMessage = "正在为 \(request.appName) 启用 JIT"
        }
        Task { @MainActor in
            let failure = await appsViewModel.enableJIT(
                bundleIdentifier: request.bundleIdentifier ?? "",
                appName: request.appName,
                processID: request.processID,
                externalScript: request.script,
                sourceScheme: request.sourceScheme,
                keepLiveContainerInBackground: isLiveContainer
            )
            let wasBusy = liveJITBusyMessage != nil
            activeExternalJITRequest = nil
            liveJITBusyMessage = nil
            if let failure {
                withAnimation { liveJITMessage = nil }
                liveJITFailure = failure
                return
            }
            withAnimation {
                liveJITMessage = "调试已完成，请返回 \(request.appName)"
                if wasBusy { liveJITBusyMessage = "可以重新发起刚才的请求。" }
            }
            try? await Task.sleep(for: .seconds(3))
            guard liveJITBannerID == bannerID else { return }
            withAnimation {
                liveJITMessage = nil
                liveJITBusyMessage = nil
            }
        }
    }

    private func appearancePresentation<Content: View>(_ content: Content) -> some View {
        content
        .sheet(isPresented: $isAppearanceThemePresented, onDismiss: {
            if shouldPresentCustomAccentColorAfterThemeDismiss {
                // 接续打开自定义颜色浮层：同属外观认领，不释放台面，
                // 浮层关闭时才向仲裁报到（见 isCustomAccentColorPresented 的 onChange）。
                shouldPresentCustomAccentColorAfterThemeDismiss = false
                isCustomAccentColorPresented = true
            } else {
                _ = sheetArbiter.sheetDidDismiss(.appearance)
            }
        }) {
            AppearanceThemeSheet(
                accentRawValue: $accentRawValue,
                customAccentHex: $customAccentHex,
                onCustomColorRequested: {
                    shouldPresentCustomAccentColorAfterThemeDismiss = true
                    isAppearanceThemePresented = false
                }
            )
            .presentationDragIndicator(.hidden)
        }
        .overlay {
            if isCustomAccentColorPresented {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .transition(.opacity)
                CustomAccentColorEditor(
                    customHex: $customAccentHex,
                    accentRawValue: $accentRawValue,
                    isPresented: $isCustomAccentColorPresented,
                    onComplete: {},
                    onCancel: { isAppearanceThemePresented = true }
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
                .zIndex(1)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: isCustomAccentColorPresented)
        // 自检警告：只提示、不锁死；同一版本的问题组合确认后不重复打断。
    }

    private func integrityPresentation<Content: View>(_ content: Content) -> some View {
        content
        .alert("检测到未知代码组件", isPresented: $isTamperWarningPresented) {
            Button("知道了", role: .cancel) {
                integrityWarningDismissedSignature = currentIntegrityWarningSignature
            }
        } message: {
            Text(integrityWarningMessage)
        }
        .onAppear {
            // UI 测试期间不显示启动自检警告，避免挡住既有用例。
            let isUITesting = ProcessInfo.processInfo.arguments.contains(uiTestingAgreementAcceptedArgument)
            if !tamperCheckDone {
                tamperCheckDone = true
                Task { @MainActor in
                    let scan = Task.detached(priority: .utility) {
                        AppIntegrityCheck.liveFindings()
                    }
                    tamperFindings = await scan.value
                    if !isUITesting, !tamperFindings.isEmpty {
                        await settingsViewModel.recordIntegrityFindingPaths(tamperFindings.map(\.imagePath))
                    }
                }
            }
        }
    }


    private var mainTabs: some View {
        TabView(selection: $selection) {
            AppSourcesRootView(appsViewModel: appsViewModel, viewModel: sourcesViewModel, installChannel: installChannel,
                               showsAppCollection: showsAppCollection, hidesTabBar: $hidesSourceTabBar,
                               incomingSourceAddresses: $incomingSourceAddresses,
                               onShowPendingApps: {
                opensPendingApps = true
                selection = .apps
            }, onOpenDevice: openPairingSettings)
            .equatable()
            .toolbar(hidesSourceTabBar ? .hidden : .automatic, for: .tabBar)
            .toolbarBackground(.hidden, for: .tabBar)
            .tabItem {
                Label(AppSection.sources.title, image: "tab-sources")
                    .accessibilityIdentifier("root-tab-sources")
            }
            .tag(AppSection.sources)

            AppsRootView(
                viewModel: appsViewModel,
                settingsViewModel: settingsViewModel,
                sheetArbiter: $sheetArbiter,
                isActiveTab: selection == .apps,
                onPageModalDismissed: { handleIncomingURL() },
                firstRunCard: AnyView(firstRunCard),
                firstRunShowsInstalled: firstRunCompletedNow,
                isSelectingPendingApps: $isSelectingPendingApps,
                opensPendingApps: $opensPendingApps,
                signingWidgetAppID: $signingWidgetAppID
            )
            .environment(\.pairingTabActive, selection == .apps)
            .toolbar(isSelectingPendingApps ? .hidden : .automatic, for: .tabBar)
            .toolbarBackground(.hidden, for: .tabBar)
            .tabItem {
                Label(AppSection.apps.title, image: "tab-apps")
                    .accessibilityIdentifier("root-tab-apps")
            }
            .tag(AppSection.apps)

            NavigationStack {
                BoxLibraryView(isActive: selection == .box)
                    #if DEBUG
                    .navigationDestination(item: $containerLaunchRequest) { request in
                        LegacyContainerRoute(request: request)
                    }
                    #endif
            }
            .tabItem {
                Label(AppSection.box.title, systemImage: AppSection.box.systemImage)
                    .accessibilityIdentifier("root-tab-box")
            }
            .tag(AppSection.box)

            SettingsRootView(
                viewModel: settingsViewModel,
                relatedApps: appsViewModel.apps,
                relatedAppIcons: appsViewModel.iconData,
                certificateExportHandler: certificateExportHandler,
                onAppearanceThemeRequested: { claimRootSheet(.appearance) },
                updateCoordinator: updateCoordinator,
                onFirstRunAccountDismissed: firstRunAccountDismissed,
                onResumeFirstRun: resumeFirstRun,
                onPauseFirstRun: pauseFirstRunAndShowApps,
                onFirstRunGuideFinished: finishFirstRunGuide,
                onFirstRunGuideSkipped: finishFirstRunGuide
            )
            .environment(\.pairingTabActive, selection == .settings)
            .tabItem {
                Label(AppSection.settings.title, image: "tab-mine")
                    .accessibilityIdentifier("root-tab-settings")
            }
            .tag(AppSection.settings)
        }
        // Each column constrains its own content; the tab controller owns the whole window.
    }

    private static let notificationOfferKey = "seal.setup.offeredNotifications.v1"

    private var usageAction: SealUsageConsent.Action {
        guard usageAvailable, permissionsFinished, scenePhase == .active, appsViewModel.appListLoadState != .loading,
              !ProcessInfo.processInfo.arguments.contains(uiTestingAgreementAcceptedArgument) else { return .none }
        let idle = selection == .apps && firstRunStatus != SealFirstRunEntry.welcome && !firstRunIsActive
            && !isFirstRunWelcomePresented && !permissionInFlight && !isTamperWarningPresented
            && !shouldPresentIntegrityWarning && !updateCoordinator.isChecking && !launchCheckInProgress && !wantsAppearanceSheet
            && sheetArbiter.isIdle && launchPrompt == nil && presentedAnnouncement == nil
            && updateCoordinator.presentedNotice == nil && liveJITFailure == nil && activeExternalJITRequest == nil
            && incomingURLQueue.requests.isEmpty && canPresentDeferredUpdate
        return usageConsent.action(available: usageAvailable, foreground: scenePhase == .active,
                                   idle: idle, details: usageDetailsRequested)
    }

    private func usageHandling<Content: View>(_ content: Content) -> some View {
        let action = usageAction
        return content
            .alert(usageDetailsRequested ? SealUsageConsent.detailTitle : SealUsageConsent.title,
                   isPresented: $usageAlertPresented) {
                if !usageDetailsRequested {
                    Button(SealUsageConsent.detailLink) { usageDetailsRequested = true }
                }
                Button("允许共享") { usageConsent = .allowed }
                Button("不共享", role: .cancel) { usageConsent = .declined }
            } message: {
                Text(usageDetailsRequested ? SealUsageConsent.details : SealUsageConsent.invitation)
            }
            .task(id: action) {
                switch action {
                case .none: return
                case .ask, .details:
                    // Let previous UIKit alerts finish dismissing, including the first page of this alert.
                    do {
                        try await Task.sleep(for: .milliseconds(action == .details ? 350 : 1200))
                        while hasPresentedUIKitModal {
                            try await Task.sleep(for: .milliseconds(350))
                        }
                    } catch { return }
                    guard !Task.isCancelled, !usageAlertPresented, usageAction == action,
                          UIApplication.shared.applicationState == .active else { return }
                    usageAlertPresented = true
                case .report:
                    guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                          !Task.isCancelled else { return }
                    let current = Bundle.main.bundleIdentifier ?? ""
                    let record = appsViewModel.installedApps.first {
                        SelfAppRecordSelection.matchesSealBundleIdentifier(current, record: $0)
                    }
                    let kind: SealUsageStatistics.SigningKind = record?.usesImportedSigningCertificate == true
                        ? .certificate : (record?.accountID != nil ? .account : .unknown)
                    await SealUsageStatistics.shared.record(version: version,
                        system: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, signing: kind)
                }
            }
    }

    private var launchWindowAvailable: Bool {
        scenePhase == .active && sheetArbiter.isIdle && canPresentDeferredUpdate
            && !isFirstRunWelcomePresented && !isTamperWarningPresented && !usageAlertPresented
            && liveJITFailure == nil && activeExternalJITRequest == nil && !wantsAppearanceSheet
    }

    private var launchPrompt: SealLaunchPrompt? {
        let testing = ProcessInfo.processInfo.arguments.contains(uiTestingAgreementAcceptedArgument)
        if testing && !permissionsFinished { return .finish }
        guard launchWindowAvailable, !permissionInFlight else { return nil }
        let defaults = UserDefaults.standard
        return SealLaunchPrompt.next(
            mandatory: updateCoordinator.requiresUpdate && updateCoordinator.presentedNotice != nil,
            incoming: !incomingURLQueue.requests.isEmpty,
            finished: permissionsFinished,
            network: !permissionsFinished && LocalNetworkPermissionPrimer.needsRequest,
            vpn: !permissionsFinished && !checkedLaunchVPN &&
                defaults.object(forKey: SealVPNRoutePolicy.builtInVPNPreferenceKey) == nil &&
                SealVPNRoutePolicy.canOfferBuiltInSetup,
            notifications: !defaults.bool(forKey: Self.notificationOfferKey),
            welcome: firstRunStatus == SealFirstRunEntry.welcome,
            guiding: firstRunIsActive, resume: !resumedGuide,
            integrity: !testing && shouldPresentIntegrityWarning,
            update: updateCoordinator.presentedNotice != nil,
            announcement: !updateCoordinator.isChecking && !pendingAnnouncements.isEmpty
        )
    }

    private var presenterReady: Bool {
        UIApplication.shared.applicationState == .active && !hasPresentedUIKitModal && launchWindowAvailable
    }

    private func permissionHandling<Content: View>(_ content: Content) -> some View {
        let prompt = launchPrompt
        return content
            .task(id: scenePhase == .active && permissionsFinished) {
                if scenePhase == .active && permissionsFinished {
                    await SealPacketTunnelController.shared.refreshStatus(reload: true)
                }
            }
            .task(id: prompt) {
                guard let prompt else { return }
                if prompt == .finish { permissionsFinished = true; return }
                // A change of scene, queue or sheet cancels this wait, never an open system dialog.
                do {
                    repeat { try await Task.sleep(for: .milliseconds(350)) }
                    while !presenterReady
                } catch { return }
                guard !Task.isCancelled, launchPrompt == prompt else { return }
                switch prompt {
                case .network, .vpn, .notifications:
                    permissionInFlight = true
                    let request = Task { @MainActor in
                        defer { permissionInFlight = false }
                        guard presenterReady, !updateCoordinator.requiresUpdate, incomingURLQueue.requests.isEmpty else { return }
                        switch prompt {
                        case .network:
                            await LocalNetworkPermissionPrimer.requestIfNeeded()
                        case .vpn:
                            let controller = SealPacketTunnelController.shared
                            do {
                                try await HardTimeout.run(seconds: 5) {
                                    await SealPacketTunnelController.shared.refreshStatus(reload: true)
                                }
                            } catch {
                                // A late read may refresh the switch, but must never open an authorization dialog.
                                checkedLaunchVPN = true
                                return
                            }
                            guard presenterReady, !updateCoordinator.requiresUpdate, incomingURLQueue.requests.isEmpty else { return }
                            checkedLaunchVPN = true
                            await controller.configureForAutomaticUse()
                        case .notifications:
                            let handled = await settingsViewModel.requestWelcomeNotifications {
                                presenterReady && !updateCoordinator.requiresUpdate && incomingURLQueue.requests.isEmpty
                            }
                            if handled { UserDefaults.standard.set(true, forKey: Self.notificationOfferKey) }
                        default: break
                        }
                    }
                    await request.value
                case .welcome: isFirstRunWelcomePresented = true
                case .guide:
                    await settingsViewModel.load()
                    while !presenterReady {
                        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    }
                    guard !Task.isCancelled, launchPrompt == .guide else { return }
                    resumedGuide = true
                    resumeFirstRun()
                case .integrity: isTamperWarningPresented = true
                case .update, .announcement: presentDeferredUpdateIfPossible()
                case .finish: break
                }
            }
    }

    private func firstRunHandling<Content: View>(_ content: Content) -> some View {
        content
            .environment(\.sealFirstRunFocus, firstRunFocus)
            .alert("欢迎使用 Seal", isPresented: $isFirstRunWelcomePresented) {
                Button("我是新用户", action: startFirstRun)
                Button("我已用过 Seal") { dismissFirstRun(asReturningUser: true) }
            } message: {
                Text("首次使用？Seal 会带你添加 Apple ID、配对设备并安装第一个应用。")
            }
            .task(id: scenePhase == .active ? settingsViewModel.phonePairingConnectionRevision : nil) {
                guard scenePhase == .active, settingsViewModel.phonePairingState == .waitingForLocalDevVPN else { return }
                await settingsViewModel.automaticallyCheckSavedDeviceConnection()
            }
            .onChange(of: settingsViewModel.phoneTunnelStatus) { _, _ in advanceFirstRun() }
            .onChange(of: settingsViewModel.phonePairingState) { _, _ in advanceFirstRun() }
            .onChange(of: settingsViewModel.diagnosticState) { _, _ in advanceFirstRun() }
            .onReceive(NotificationCenter.default.publisher(for: .sealSelfRecordUpdated)) { _ in
                guard shouldRefreshFirstRunSelfManagement else { return }
                Task { await settingsViewModel.refreshSelfManagementState() }
            }
            .onChange(of: settingsViewModel.pairingRecord) { _, _ in advanceFirstRun() }
            .onChange(of: settingsViewModel.selfManagement) { _, _ in advanceFirstRun() }
            .onChange(of: appsViewModel.lastImportedAppID) { _, _ in advanceFirstRun() }
            .onChange(of: firstRunObservedApp) { _, _ in advanceFirstRun() }
            .onChange(of: sheetArbiter.isIdle) { _, idle in
                if idle { advanceFirstRun() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { advanceFirstRun() }
            }
            .task(id: shouldRefreshFirstRunSelfManagement) {
                guard shouldRefreshFirstRunSelfManagement else { return }
                await settingsViewModel.refreshSelfManagementState()
                advanceFirstRun()
            }
    }

    private var firstRunStep: SealFirstRunStep? { SealFirstRunStep(rawValue: firstRunStatus) }

    private var firstRunFocus: SealFirstRunFocus? {
        guard firstRunIsActive, let firstRunStep else { return nil }
        let targetID = firstRunStep == .renewSeal
            ? appsViewModel.installedApps.first(where: \.isSeal)?.id
            : UUID(uuidString: firstRunAppID)
        return SealFirstRunFocus(step: firstRunStep, appID: targetID)
    }

    private var firstRunObservedApp: AppRecord? {
        guard firstRunIsActive else { return nil }
        let id: UUID?
        switch firstRunStep {
        case .importIPA: id = appsViewModel.lastImportedAppID
        case .install: id = UUID(uuidString: firstRunAppID)
        default: return nil
        }
        guard let id else { return nil }
        return appsViewModel.apps.first { $0.id == id }
    }

    private var shouldRefreshFirstRunSelfManagement: Bool {
        firstRunIsActive && firstRunStep == .renewSeal && scenePhase == .active
    }

    @ViewBuilder
    private var firstRunCard: some View {
        if firstRunCompletedNow {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("第一个应用已安装", systemImage: "checkmark.circle.fill").font(.headline)
                    Text("在「已安装」查看应用和签名到期时间。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("关闭", systemImage: "xmark") { firstRunCompletedNow = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }
            .padding(16)
            .sealContentCard(.standard)
        } else if let step = firstRunStep {
            VStack(alignment: .leading, spacing: 8) {
                Text("首次设置 · \(step.number)/\(SealFirstRunStep.allCases.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.sealAccent)
                Text(step.title).font(.headline)
                if firstRunIsActive {
                    Text(step.hint(usesPhonePairing: usesPhonePairingGuide))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 16) {
                    Button(firstRunIsActive ? "前往这一步" : "继续设置") { resumeFirstRun() }
                        .font(.subheadline.weight(.semibold))
                    if firstRunIsActive {
                        Button("稍后") { firstRunIsActive = false }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("关闭指引") { dismissFirstRun() }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.sealAccent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .sealContentCard(.prominent)
        }
    }

    private var hasFirstRunAccount: Bool {
        settingsViewModel.accounts.contains { AccountAvailabilityPolicy.isSelectable($0) }
            || appsViewModel.accounts.contains { AccountAvailabilityPolicy.isSelectable($0) }
    }

    private func startFirstRun() {
        firstRunAppID = ""
        firstRunIgnoredImportID = appsViewModel.lastImportedAppID
        firstRunCompletedNow = false
        firstRunStatus = SealFirstRunStep.account.rawValue
        resumedGuide = false
        firstRunIsActive = true
    }

    private func pauseFirstRunAndShowApps() {
        firstRunIsActive = false
        selection = .apps
    }

    private func dismissFirstRun(asReturningUser: Bool = false) {
        firstRunIsActive = false
        firstRunAppID = ""
        firstRunStatus = asReturningUser ? SealFirstRunEntry.returningUser : "dismissed"
    }

    /// iOS 26+ 走手机直配，17.4–26 用电脑配对；两分支的操作提示不同。
    private var usesPhonePairingGuide: Bool {
        PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).usesPhonePairing
    }

    private func resumeFirstRun() {
        resumedGuide = true
        firstRunIsActive = true
        if firstRunStep == .account, hasFirstRunAccount {
            setFirstRunStep(settingsViewModel.pairingRecord?.isPaired == true ? stepAfterPairing : .pairing)
        } else if firstRunStep == .renewSeal && stepAfterPairing == .importIPA {
            setFirstRunStep(.importIPA)
        } else if firstRunStep == .install, appsViewModel.appListLoadState == .loaded,
                  let id = UUID(uuidString: firstRunAppID),
                  !appsViewModel.apps.contains(where: { $0.id == id }) {
            firstRunIgnoredImportID = id
            firstRunAppID = ""
            setFirstRunStep(.importIPA)
        } else {
            openFirstRunStep()
        }
        advanceFirstRun()
    }

    private var stepAfterPairing: SealFirstRunStep {
        if ProvisioningProfileReader.runningSealDistribution != nil || settingsViewModel.selfManagement.state == .selfManaged {
            return .importIPA
        }
        return .renewSeal
    }

    private func setFirstRunStep(_ step: SealFirstRunStep) {
        firstRunStatus = step.rawValue
        openFirstRunStep()
    }

    private func openFirstRunStep() {
        switch firstRunStep {
        case .account:
            selection = .settings
            settingsViewModel.requestedRoute = .addAccount
        case .pairing:
            openPairingSettings()
        case .renewSeal, .importIPA, .install:
            opensPendingApps = firstRunStep != .renewSeal
            selection = .apps
        case .guide:
            selection = .settings
            settingsViewModel.requestedRoute = .guide
        case nil:
            break
        }
    }

    private func firstRunAccountDismissed() {
        guard firstRunIsActive, firstRunStep == .account else { return }
        guard hasFirstRunAccount else {
            pauseFirstRunAndShowApps()
            return
        }
        setFirstRunStep(settingsViewModel.pairingRecord?.isPaired == true ? stepAfterPairing : .pairing)
    }

    private func advanceFirstRun() {
        guard permissionsFinished, resumedGuide, firstRunIsActive, scenePhase == .active else { return }
        switch firstRunStep {
        case .pairing:
            guard selection == .settings, settingsViewModel.pairingRecord?.isPaired == true else { return }
            let phonePairing = PhonePairingPresentationPolicy(
                majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            ).usesPhonePairing
            if settingsViewModel.phoneTunnelStatus != .ready {
                guard !phonePairing, case .ready = settingsViewModel.diagnosticState else { return }
            }
            setFirstRunStep(stepAfterPairing)
        case .renewSeal:
            guard selection == .apps, settingsViewModel.selfManagement.state == .selfManaged else { return }
            setFirstRunStep(.importIPA)
        case .importIPA:
            guard selection == .apps,
                  let id = appsViewModel.lastImportedAppID, id != firstRunIgnoredImportID,
                  appsViewModel.unsignedApps.contains(where: { $0.id == id && !$0.isSeal }) else { return }
            firstRunAppID = id.uuidString
            setFirstRunStep(.install)
        case .install:
            guard firstRunObservedApp?.belongsInInstalledList == true, sheetArbiter.isIdle else { return }
            // 安装完成后直接进入快捷指令引导，添加或跳过后结算首次设置。
            setFirstRunStep(.guide)
        case .guide:
            // 完成只由使用指南页的「点添加 / 跳过」触发，没有可自动观察的条件。
            break
        case .account, nil:
            break
        }
    }

    /// 首次设置全部结束（最后一步完成或跳过）：与旧的 install 直达完成一致，
    /// 结算后应用页显示「第一个应用已安装」，邀请卡不再出现。
    private func finishFirstRunGuide() {
        firstRunStatus = "completed"
        firstRunIsActive = false
        firstRunCompletedNow = true
    }

    private var currentIntegrityWarningSignature: String {
        let identifiers = tamperFindings.map(\.warningIdentifier).sorted().joined(separator: ",")
        return identifiers
    }

    private var integrityWarningMessage: String {
        let components = Array(Set(tamperFindings.map(\.componentName))).sorted()
        guard components.isEmpty == false else {
            return "Seal 发现未识别的动态库正在运行。请检查来源，必要时导出日志反馈。"
        }
        return "Seal 发现未识别的动态库：\(components.joined(separator: "、"))。请检查来源，必要时导出日志反馈。"
    }

    private var shouldPresentIntegrityWarning: Bool {
        permissionsFinished && firstRunStatus != SealFirstRunEntry.welcome
            && currentIntegrityWarningSignature.isEmpty == false
            && currentIntegrityWarningSignature != integrityWarningDismissedSignature
    }

    /// 从灵动岛 / 锁屏卡片跳回配对页。
    ///
    /// 复用 `requestedRoute` 而不是直接改 `navigationPath`：那条路径由
    /// `SettingsRootView` 持有，`requestedRoute` 是双方既有的约定（`.addAccount`
    /// 也走它），在这里自己推栈会因为视图还没出现而丢失。
    private func openPairingSettings() {
        if appsViewModel.isSigningDeviceRecoveryPresented {
            settingsViewModel.handlePairingPresentationOpen()
            return
        }
        selection = .settings
        settingsViewModel.requestedRoute = .pairing
        // 人已经回到 App：清掉通知回退；配对进行中保留码，成功或失败态立即收起。
        settingsViewModel.handlePairingPresentationOpen()
    }

    /// 通知点击回调可能赶在 UIKit 保存/恢复场景快照期间执行。
    /// 等应用稳定处于前台后再消费持久化路由，避免在状态恢复事务中改 SwiftUI 状态。
    private func schedulePendingPairingScreenRequest() {
        guard PairingCodeNotification.hasPendingPairingScreenRequest else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard scenePhase == .active,
                  PairingCodeNotification.consumePairingScreenRequest() else { return }
            openPairingSettings()
        }
    }

    /// 后台续签通知由应用页承接结果抽屉。通知可能从任意已选标签页打开 Seal，
    /// 因此在场景进入前台后先切回应用页，再由 AppsRootView 等宿主稳定后呈现结果。
    private func routeToAppsForPendingBackgroundRenewalResult() {
        guard scenePhase == .active,
              hasPendingBackgroundRenewalNotificationTap,
              BackgroundRenewalNotificationRoute.hasPendingTap else { return }
        // Do not mutate tab or sheet state from the notification delegate callback or
        // inside UIKit's scene-restoration transaction. The request is already durable;
        // one main-actor turn lets the restored scene settle without adding a timed delay.
        Task { @MainActor in
            await Task.yield()
            guard scenePhase == .active,
                  hasPendingBackgroundRenewalNotificationTap,
                  BackgroundRenewalNotificationRoute.hasPendingTap else { return }
            if selection != .apps {
                selection = .apps
                appsViewModel.noteBackgroundRenewalResultPresentation(
                    "续签通知点击后已切换到应用页，等待结果抽屉呈现"
                )
            }

            // A notification tap is an explicit request to see its result. Dismiss
            // passive root sheets; active signing / renewal work remains untouched.
            if sheetArbiter.current == .appUpdate && !updateCoordinator.requiresUpdate {
                updateCoordinator.dismissNotice()
            } else if sheetArbiter.current == .announcement {
                dismissAnnouncement()
            } else if sheetArbiter.current == .appearance {
                wantsAppearanceSheet = false
                dismissRootArbitratedSheet()
            }
        }
    }

    /// 官方源到期提醒：通知点击后回到软件源页，由用户继续进入官方源查看授权。
    private func routeToSourcesForPendingOfficialSourceNotification() {
        guard scenePhase == .active, hasPendingOfficialSourceNotificationTap else { return }
        Task { @MainActor in
            await Task.yield()
            guard scenePhase == .active, hasPendingOfficialSourceNotificationTap else { return }
            hasPendingOfficialSourceNotificationTap = false
            if selection != .sources { selection = .sources }
        }
    }

    private static func isRenewalCallback(_ url: URL) -> Bool {
        SealShortcutCallback.accepts(url)
    }

    private var blocksRegularInteractionForUpdate: Bool {
        updateSheetVisible && updateCoordinator.requiresUpdate && sheetArbiter.current == .appUpdate
    }

    private func updateSheetDidDismiss() {
        updateSheetVisible = false
        let shouldPromoteResult = pendingUpdateAction == nil && sheetArbiter.pending == .batchResult
            && (updateCoordinator.requiresUpdate || BackgroundRenewalNotificationRoute.hasPendingTap)
        _ = sheetArbiter.sheetDidDismiss(.appUpdate, promotingPending: shouldPromoteResult)
        guard let action = pendingUpdateAction else { return }
        isRunningUpdateAction = true
        pendingUpdateAction = nil
        selection = .apps
        switch action {
        case .renew:
            appsViewModel.requestRenewAllFromUI()
            isRunningUpdateAction = false
        case .importPackage(let url):
            Task {
                await appsViewModel.importSelfUpdateFile(url)
                isRunningUpdateAction = false
            }
        case .importSharedPackage(let request):
            Task {
                _ = await incomingURLQueue.importOnce(request) { file in
                    await appsViewModel.importSelfUpdateFile(file)
                }
                isRunningUpdateAction = false
                handleIncomingURL()
            }
        }
    }

    /// 更新抽屉的呈现绑定：协调器持有「有更新可提示」，仲裁决定「现在能不能上台」。
    /// 呈现前会先等业务抽屉和应用页系统呈现层结束，避免更新提示打断用户操作。
    private var updateNoticeItem: Binding<UpdateNotice?> {
        Binding(
            get: {
                sheetArbiter.allowsPresentation(of: .appUpdate)
                    && pendingUpdateAction == nil
                    && sheetArbiter.pending != .batchResult
                    ? updateCoordinator.presentedNotice
                    : nil
            },
            set: { newValue in
                if newValue == nil && pendingUpdateAction == nil {
                    updateCoordinator.dismissNotice()
                }
            }
        )
    }

    private var hiddenAnnouncementKeys: [String] {
        (try? JSONDecoder().decode([String].self, from: hiddenAnnouncementData)) ?? []
    }

    private func hideAnnouncements(_ announcements: [SealClientConfiguration.Announcement]) {
        let keys = announcements.map(\.suppressionKey)
        let newKeys = Array((hiddenAnnouncementKeys.filter { !keys.contains($0) } + keys).suffix(256))
        if let data = try? JSONEncoder().encode(newKeys) {
            hiddenAnnouncementData = data
        }
    }

    private func dismissAnnouncement() {
        if hidesPresentedAnnouncements, let notice = presentedAnnouncement {
            hideAnnouncements(notice.announcements)
        }
        hidesPresentedAnnouncements = false
        presentedAnnouncement = nil
        _ = sheetArbiter.sheetDidDismiss(.announcement)
    }

    private var hasPresentedUIKitModal: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .contains { $0.keyWindow?.rootViewController?.presentedViewController != nil }
    }

    /// 根层抽屉（更新 / 外观）向全局仲裁认领台面。
    ///
    /// 批量结果抽屉在场时一律排队：不登记待呈现、更不关它 —— 未被用户
    /// 看过的结果不能被新抽屉替他消费（与应用页既有纪律同源）；台面空出
    /// 后由 `sheetArbiter.current` 的 onChange 补认领。更新抽屉的排队凭
    /// `presentedNotice` 还在，外观的排队凭 `wantsAppearanceSheet`。
    private func claimRootSheet(_ sheet: ArbitratedSheet) {
        if sheet == .appUpdate {
            // 当前有抽屉或应用页自己的系统呈现层时，只记住提示意图。
            // 尤其不能为了更新提示关闭正在进行的签名/续签操作。
            guard launchPrompt == .update else { return }
        }
        if sheetArbiter.current == .batchResult {
            if sheet == .appearance { wantsAppearanceSheet = true }
            return
        }
        if sheet == .appearance { wantsAppearanceSheet = true }
        switch sheetArbiter.request(sheet) {
        case .present(let claimed):
            if claimed == .appearance {
                wantsAppearanceSheet = false
                isAppearanceThemePresented = true
            }
        case .dismissCurrentThenPresentPending:
            dismissRootArbitratedSheet()
        case .none:
            break
        }
    }

    private var canPresentDeferredUpdate: Bool {
        !isRunningUpdateAction
            && pendingUpdateAction == nil
            && !isHandlingIncomingFile
            && appsViewModel.sheetDraft == nil
            && !appsViewModel.isUpdateProtectedWorkActive
            && !appsViewModel.isLaunchingRenewalShortcut
            && !appsViewModel.showsRenewalShortcutSetup
            && !appsViewModel.isImporterPresented
            && appsViewModel.incomingCertificate == nil
            && !appsViewModel.hasImportTransfer
            && !appsViewModel.isImportSheetPresented
            && appsViewModel.accountSelectionApp == nil
            && appsViewModel.selectedOperationApp == nil
            && appsViewModel.alreadyInstalledDraft == nil
            && appsViewModel.alertFailure == nil
            && appsViewModel.phase == .idle
            && !appsViewModel.isBatchRefreshSheetPresented
    }

    private func presentDeferredUpdateIfPossible() {
        guard presenterReady else { return }
        if updateCoordinator.presentedNotice != nil {
            claimRootSheet(.appUpdate)
        } else if sheetArbiter.request(.announcement) == .present(.announcement) {
            presentedAnnouncement = AnnouncementNotice(announcements: pendingAnnouncements)
        }
    }

    /// 按仲裁裁决关掉根层自己在场的那张抽屉。应用页的抽屉由应用页的
    /// 待呈现观察者负责关，这里只处理外观；更新抽屉不被交接强关，
    /// 它的关闭只走自己的按钮与 onDismiss 报到。
    private func dismissRootArbitratedSheet() {
        guard sheetArbiter.current == .appearance else { return }
        shouldPresentCustomAccentColorAfterThemeDismiss = false
        isAppearanceThemePresented = false
        isCustomAccentColorPresented = false
    }

    @MainActor
    private func performLaunchCheck(force: Bool = false) async {
        guard launchCheckInProgress == false else { return }
        if force == false,
           let lastLaunchCheckAt,
           Date().timeIntervalSince(lastLaunchCheckAt) < 60 {
            return
        }
        launchCheckInProgress = true
        lastLaunchCheckAt = Date()
        defer { launchCheckInProgress = false }

        // AppsRootView 负责应用页启动的严格顺序：自替换身份对账 → 队列恢复 → 读取结果。
        // 这里若并行 load，会让旧的 awaiting 载荷先被展示，首次打开就与结算后的真实状态竞争。
        await settingsViewModel.performLightweightLaunchCheck()
    }

}

extension SettingsRoute {
    init(_ step: EnvironmentSetupStep) {
        switch step {
        case .account: self = .addAccount
        case .pairing: self = .pairing
        }
    }
}

#if DEBUG
private struct LegacyContainerRoute: View {
    @State private var pendingRequest: ContainerLaunchRequest?

    init(request: ContainerLaunchRequest) {
        _pendingRequest = State(initialValue: request)
    }

    var body: some View {
        ContainerPrototypeView(launchRequest: $pendingRequest)
    }
}
#endif

/// A required update owns incoming files. Other startup UI yields to external work.
enum SealLaunchPrompt: Equatable {
    case network, vpn, notifications, finish, welcome, guide, integrity, update, announcement

    static func next(mandatory: Bool, incoming: Bool, finished: Bool, network: Bool, vpn: Bool,
                     notifications: Bool, welcome: Bool, guiding: Bool, resume: Bool,
                     integrity: Bool, update: Bool, announcement: Bool) -> Self? {
        if mandatory { return .update }
        if incoming { return nil }
        if !finished {
            if network { return .network }
            if vpn { return .vpn }
            if notifications { return .notifications }
            return .finish
        }
        if welcome { return .welcome }
        if guiding { return resume ? .guide : nil }
        if integrity { return .integrity }
        if update { return .update }
        return announcement ? .announcement : nil
    }
}
