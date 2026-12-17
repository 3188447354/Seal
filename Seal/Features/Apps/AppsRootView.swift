import CryptoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AppsRootView: View {
    private enum ListMode: String, Identifiable, CaseIterable {
        case unsigned = "待安装"
        case installed = "已安装"

        var id: Self { self }
    }

    @ObservedObject var viewModel: AppsViewModel
    @ObservedObject var settingsViewModel: SettingsViewModel
    /// 全局抽屉仲裁器由 `RootTabView` 持有并注入：应用页抽屉与根层的
    /// 更新抽屉 / 外观抽屉共用同一个仲裁域（2026-10-23 统一）。
    @Binding var sheetArbiter: SheetArbiter
    /// 续签结果抽屉只挂在应用页；通知回跳切 tab 完成前不能消费呈现请求。
    let isActiveTab: Bool
    /// 导入确认、账号选择等独立系统抽屉真正退场后，通知根层呈现暂缓的更新提示。
    let onPageModalDismissed: () -> Void
    let firstRunCard: AnyView
    let firstRunShowsInstalled: Bool
    @Environment(\.sealFirstRunFocus) private var firstRunFocus
    @Environment(\.scenePhase) private var scenePhase
    @State private var isAddingRenewalShortcut = false
    @State private var isLinkImporterPresented = false
    @State private var importLinkText = ""
    @State private var hasCopiedImportLink = false
    @State private var linkPasteboardRevision: Int?
    @FocusState private var isImportLinkFocused: Bool
    @State private var pendingLinkImport: URL?
    @State private var linkImportTask: Task<Void, Never>?
    @AppStorage(BackgroundRenewalNotificationRoute.pendingTapKey)
    private var hasPendingBackgroundRenewalNotificationTap = false
    @AppStorage(BackgroundRenewalNotificationRoute.pendingTapRevisionKey)
    private var backgroundRenewalNotificationTapRevision = 0
    @ScaledMetric(relativeTo: .largeTitle) private var sealTitleSize = SealLayout.rootPageTitleSize
    /// 每次打开先落在设备已安装列表；空列表也留在此处，由状态卡解释，不自动切到待安装。
    @State private var mode: ListMode = .installed
    @State private var hasStartedInitialAppLoad = false
    /// 分页连续进度只刷新标签，不让每一帧手势都重建两个应用列表。
    @State private var pagerProgress = CaterpillarTabsProgress(value: 1)
    @State private var detailApp: AppRecord?
    @State private var pendingDeleteApp: AppRecord?
    /// 液态玻璃（仅微信/QQ 指定名单）：App Store 版探测行、已知开关状态缓存、
    /// 待确认的开关动作。状态未知时菜单先显示「开启液态玻璃」，点后 inspect
    /// 再在确认框里报真实状态，不卡长按菜单。
    @State private var glassAppStoreTargets: [SealGlassTarget] = []
    @State private var glassEnabledByBundleIdentifier: [String: Bool] = [:]
    @State private var pendingGlassToggle: PendingGlassToggle?
    @State private var isGlassOperationInFlight = false
    @State private var isGlassRefreshInFlight = false
    @State private var glassSuccessMessage: String?
    @Binding var isSelectingPendingApps: Bool
    @Binding var opensPendingApps: Bool
    @Binding var signingWidgetAppID: String?
    @State private var selectedPendingAppIDs = Set<UUID>()
    @State private var isShowingPendingDeleteConfirmation = false
    @State private var isDeletingPendingApps = false
    @State private var pendingShareTask: Task<Void, Never>?
    @State private var pendingShareStatus = ""
    @State private var isCancellingPendingShare = false
    private var isPreparingPendingShare: Bool { pendingShareTask != nil }
    @State private var pendingShareBatch: PendingIPAActivityShare?
    @State private var pendingShareCleanupURLs: [URL] = []
    /// 删除成功震动触发器（计数递增即震一次，见删除确认按钮）。
    @State private var deleteSuccessTrigger = 0
    @State private var installedActionApp: AppRecord?
    @State private var operationAppID: UUID?
    /// 系统通知点进来时，SwiftUI 的 sheet host 可能尚未挂载。先等根视图出现，
    /// 再在下一次主循环请求结果抽屉，避免状态已锁住列表而系统 sheet 没有呈现。
    @State private var isResultPresentationHostReady = false
    @State private var hasPendingBackgroundResultPresentation = false
    /// 启动、前台恢复、续签完成和通知点击可能在同一时间窗重复请求同一张结果抽屉。
    /// 只允许一个排队请求和一次 flush 在途，避免并发写 sheet 状态触发 UIKit 崩溃。
    @State private var isSchedulingBackgroundResultPresentation = false
    @State private var isFlushingBackgroundResultPresentation = false
    /// 业务抽屉呈现仲裁：同一时刻只许一张在场，交接串行「关完再开」。
    /// 所有抽屉的呈现/关闭都先过它（判据本体在 `SheetArbiter`，可单测），
    /// 不再靠关后硬等延时或事后强清其他抽屉状态来防抢层。
    /// 仲裁器本体在 `RootTabView`（见上方注入的属性），本页只消费。
    /// 已安装操作抽屉点「续签」后、等操作抽屉关闭完成才点火的续签目标。
    /// 载荷先存这里，`installedActionSheetDismissed` 收到关闭完成事件后才消费。
    @State private var deferredRenewalApp: AppRecord?
    /// 首次使用 Seal 且缺少可续签账号时，等应用操作抽屉完整退场再跳转添加账号。
    @State private var deferredAddAccount = false
    @State private var deferredInstalledIPAImport = false

    // 以下三段原为一条修饰符链（启动 task + 6 个 onChange），拆成多个
    // computed property 让编译器分段类型检查，防同类 unable to type-check
    // expression in reasonable time 超时；修饰符顺序与闭包不变。
    private var pageWithLaunchTask: some View {
        pageWithSheets
        .task {
            // 先启动路由监听，避免冷启动建通道期间切换 Wi-Fi/VPN 时漏掉变化；监听和首屏读取互不等待。
            viewModel.startDeviceChannelPathMonitoring()
            Task {
                if await SealVPNOnDemandActivator().probeTunnel() {
                    await viewModel.prewarmSigningChannelAtLaunch()
                }
            }
            // 后台续签已经得到终态时，通知进入必须先展示结果；不能被启动维护、
            // 设备核验或列表加载拖住，造成用户得点几次应用才看到抽屉。
            requestSettledBackgroundBatchResultPresentation()

            let isInitialLoad = !hasStartedInitialAppLoad
            hasStartedInitialAppLoad = true
            await viewModel.load(force: !isInitialLoad)
            openSigningWidgetApp()
            guard !Task.isCancelled else { return }
            viewModel.scheduleAutomaticStorageCleanup()

            // The local list is already visible. Reconcile startup state once,
            // then publish a fresh snapshot if recovery or self-registration changed it.
            await viewModel.syncSelfRecordOnLaunch(postNotification: false)
            let restoredApps = await viewModel.runEssentialMaintenanceIfIdle()
            if isInitialLoad || restoredApps {
                await viewModel.reloadSelfRecordSnapshot()
            }
            openSigningWidgetApp()
            await viewModel.recoverInterruptedQueueIfNeeded()
            await settingsViewModel.load()
            // ── 非关键路径（后台，不阻塞首屏）──
            Task {
                await viewModel.runDeferredMaintenanceIfIdle()
                await viewModel.refreshInstalledApps(userInitiated: false)
                viewModel.resumeInterruptedInstallations()
            }
        }
    }

    private var pageWithLifecycleStage1: some View {
        pageWithLaunchTask
        .onChange(of: isActiveTab ? firstRunFocus?.step : nil, initial: true) { _, step in
            switch step {
            case .renewSeal: mode = .installed
            case .importIPA, .install: mode = .unsigned
            default: break
            }
        }
        .onChange(of: firstRunShowsInstalled) { _, show in
            if show { mode = .installed }
        }
        .onChange(of: signingWidgetAppID, initial: true) { _, _ in openSigningWidgetApp() }
    }

    private var pageWithLifecycle: some View {
        pageWithLifecycleStage1
        .onChange(of: isActiveTab) { _, _ in openSigningWidgetApp() }
        .onChange(of: sheetArbiter.isIdle) { _, _ in openSigningWidgetApp() }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            requestSettledBackgroundBatchResultPresentation()
            refreshGlassTargets()
            guard hasStartedInitialAppLoad else { return }
            viewModel.recheckLocalOTAInstallations()
            viewModel.scheduleAutomaticStorageCleanup()
            Task {
                if await SealVPNOnDemandActivator().probeTunnel() {
                    await viewModel.prewarmSigningChannelAtLaunch()
                } else {
                    viewModel.markSigningChannelUnavailableIfIdle()
                }
                await viewModel.syncSelfRecordOnLaunch()
                await viewModel.reloadSelfRecordSnapshot()
                await viewModel.refreshInstalledApps(
                    userInitiated: false,
                    retryDeviceRecordRecovery: true
                )
                viewModel.resumeInterruptedInstallations()
                if mode == .unsigned {
                    await viewModel.refreshUnsignedApps()
                }
            }
        }
    }

    private func openSigningWidgetApp() {
        guard isActiveTab, sheetArbiter.isIdle, let id = signingWidgetAppID,
              let app = viewModel.apps.first(where: {
                  $0.belongsInInstalledList && SealWidgetPublisher.applicationID($0) == id
              }) else { return }
        signingWidgetAppID = nil
        isSelectingPendingApps = false
        mode = .installed
        if sheetArbiter.request(.detail) == .present(.detail) {
            detailApp = app
        }
    }

    var body: some View {
        NavigationStack {
            pageWithObservers
        }
        .sealScreenBackground()
    }

    // 以下六段原为 body 里 pageWithLifecycle 后的 24 个 onChange/onReceive/
    // onAppear/task 单表达式修饰符链，整链触发编译器类型检查超时
    // （unable to type-check expression in reasonable time）。按原顺序每段
    // 4 个拆成 computed property，顺序与闭包内容不变；新增观察者加到
    // 最后一段，超过 4 个再拆新段，不要把链重新接长。
    private var pageWithObserversStage1: some View {
        pageWithLifecycle
        .onChange(of: viewModel.isBatchRefreshSheetPresented) { isPresented in
            guard isPresented else { return }
            // 普通结果不打断更新提示；通知点击是明确的“打开这轮结果”请求，
            // 由根层主动收起更新提示后再交接。
            guard (sheetArbiter.current != .appUpdate && sheetArbiter.current != .announcement)
                    || BackgroundRenewalNotificationRoute.hasPendingTap else { return }
            // 批量抽屉（进行中或结果）请求呈现：先过仲裁。台上无人直接上台；
            // 有别的抽屉在场时只关那一张、登记待呈现，等它的关闭完成事件
            // 再上台 —— 不再无条件强清全部抽屉状态（旧补丁会把无关状态一起清掉，
            // 且关与开同帧发生仍可能抢层）。
            if sheetArbiter.request(.batchResult) == .dismissCurrentThenPresentPending {
                switch sheetArbiter.current {
                case .operation, .appUpdate, .announcement, .appearance:
                    // 不取消正在运行的签名/续签；根层会处理更新和外观抽屉。
                    break
                default:
                    dismissCurrentArbitratedSheet()
                }
            }
        }
        .onChange(of: viewModel.hasPendingBatchResultAwaitingPresentation) { isAwaiting in
            // 持久化结果已被登记待呈现（冷/暖启动的 load、Seal 结算改写载荷
            // 都会走到这里）：若宿主已就绪且 App 在前台，立即经呈现层 flush，
            // 不必等下一次 scenePhase / 通知事件。
            guard isAwaiting else { return }
            requestSettledBackgroundBatchResultPresentation()
        }
        .onChange(of: viewModel.selectedOperationApp) { app in
            // 操作抽屉的呈现请求来自 ViewModel 多个入口（列表点按、续签点火、
            // 自动续跑）：统一在这里向仲裁登记。台上是批量结果时它只登记为
            // 待呈现 —— 绑定层门禁挡住它抢层，等结果抽屉关闭完成后再上台；
            // 刻意不去关结果抽屉：关它等于把未被用户看过的结果按「已关闭」
            // 结算（清载荷），新操作不配替用户消费结果。
            guard app != nil else {
                sheetArbiter.cancelPending(.operation)
                return
            }
            // 更新提示在前台时不在它后面排入操作抽屉；自动化结果仍由业务状态保存，
            // 取消更新后不会出现第二张抽屉紧接着弹出的情况。
            guard sheetArbiter.current != .appUpdate else { return }
            if sheetArbiter.request(.operation) == .dismissCurrentThenPresentPending,
               sheetArbiter.current != .batchResult {
                dismissCurrentArbitratedSheet()
            }
        }
        .onChange(of: sheetArbiter.pending) { pending in
            // 根层抽屉（更新 / 外观）在仲裁里登记待呈现且台上是本页抽屉时，
            // 由本页负责关掉自己那张，等关闭完成事件把台面让给根层。
            // 只认根层两种待呈现：本页内部的交接（续签点火、批量结果）
            // 各有自己的关抽屉路径，不在这里重复触发。批量结果在场时
            // 根层请求在认领侧就已被拦下（不会登记为待呈现），这里再
            // 兜一层：绝不替用户关掉还没看过的结果抽屉。
            guard pending == .appUpdate || pending == .appearance,
                  sheetArbiter.current != .batchResult else { return }
            switch sheetArbiter.current {
            case .operation, .installedAction, .detail:
                dismissCurrentArbitratedSheet()
            default:
                break
            }
        }
    }

    private var pageWithObserversStage2: some View {
        pageWithObserversStage1
        .onChange(of: hasPendingBackgroundRenewalNotificationTap) { hasPendingTap in
            // 通知 delegate 只写持久化标记、不触碰 UIKit/SwiftUI；由前台场景观察
            // 标记，再在 scenePhase 稳定后呈现结果，避免通知回调重入场景恢复事务。
            guard hasPendingTap else { return }
            requestSettledBackgroundBatchResultPresentation()
        }
        .onChange(of: backgroundRenewalNotificationTapRevision) { _, _ in
            requestSettledBackgroundBatchResultPresentation()
        }
        .onChange(of: sheetArbiter.current) { current in
            if current == nil || current == .batchResult {
                requestSettledBackgroundBatchResultPresentation()
            }
        }
        .onChange(of: isActiveTab) { _, isActive in
            // 根层从“我的”切回“应用”后重试；前一次若在后台或 tab 不可见时到达，
            // 通知标记仍保留，直到结果抽屉实际出现才清除。
            guard isActive else {
                cancelPendingIPAShare()
                if !isDeletingPendingApps { endPendingAppSelection() }
                return
            }
            requestSettledBackgroundBatchResultPresentation()
        }
    }

    private var pageWithObserversStage3: some View {
        pageWithObserversStage2
        .onChange(of: mode) { _, newMode in
            if newMode != .unsigned {
                cancelPendingIPAShare()
                if !isDeletingPendingApps { endPendingAppSelection() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { @MainActor in
                // The shortcut can finish in another process. Re-read its
                // persisted result after SwiftUI has resumed this scene.
                await Task.yield()
                requestSettledBackgroundBatchResultPresentation()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealRenewalCompleted)) { _ in
            requestSettledBackgroundBatchResultPresentation()
        }
        // 真正要导入时才切到待签名页：
        // 2026-10-09 重设计：覆盖更新（含 Seal 自更新）也进待签名页，不再留在已安装页。
        .onChange(of: viewModel.isImportSheetPresented) { isPresented in
            if isPresented {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { mode = .unsigned }
            } else {
                requestSettledBackgroundBatchResultPresentation()
            }
        }
    }

    private var pageWithObserversStage4: some View {
        pageWithObserversStage3
        .onChange(of: viewModel.isImporterPresented) { isPresented in
            if isPresented == false { requestSettledBackgroundBatchResultPresentation() }
        }
        .onChange(of: viewModel.hasImportTransfer) { _, inProgress in
            if !inProgress { requestSettledBackgroundBatchResultPresentation() }
        }
        .onChange(of: viewModel.accountSelectionApp) { app in
            if app == nil { requestSettledBackgroundBatchResultPresentation() }
        }
        .onChange(of: viewModel.alertFailure) { failure in
            if failure == nil { requestSettledBackgroundBatchResultPresentation() }
        }
    }

    private var pageWithObserversStage5: some View {
        pageWithObserversStage4
        .onChange(of: isActiveTab && opensPendingApps, initial: true) { _, shouldOpen in
            guard shouldOpen else { return }
            mode = .unsigned
            opensPendingApps = false
        }
        .onChange(of: viewModel.importCompletionCount) { _ in
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                mode = viewModel.lastImportCompletedInstalledApp ? .installed : .unsigned
            }
        }
        .onAppear {
            isResultPresentationHostReady = true
            requestSettledBackgroundBatchResultPresentation()
            refreshGlassTargets()
        }
        .onChange(of: viewModel.installedApps.map(\.id)) { _, _ in
            refreshGlassTargets()
        }
    }

    private var pageWithObservers: some View {
        pageWithObserversStage5
        .task(id: scenePhase == .active && isActiveTab) {
            restoreLinkDownloadOnForeground()
            await observeForegroundRenewalResult()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealSelfRecordUpdated)) { _ in
            // 自安装重启后，记录与证书派生状态必须同一轮发布。
            // 首屏对账期间的通知由启动流程统一处理，避免并发 load 抢先展示旧记录。
            guard hasStartedInitialAppLoad else { return }
            Task {
                await viewModel.reloadSelfRecordSnapshot()
                await viewModel.load(force: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealLocalOTADeliveryFinished)) { _ in
            viewModel.recheckLocalOTAInstallations()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealInstalledRecordRecoveryRequested)) { _ in
            Task { await viewModel.requestInstalledRecordRecoveryAfterInstallSettlement() }
        }
    }

    // 以下五段原为一条修饰符链（布局修饰符 + 9 个 sheet + 4 个 alert），整链
    // 触发编译器类型检查超时（unable to type-check expression in
    // reasonable time）。按原顺序拆成 computed property，顺序与闭包
    // 内容不变；新增 sheet/alert 加到最后一段，每段保持不超过 4 个。
    private var pageContent: some View {
        VStack(alignment: .leading, spacing: SealLayout.rootPageSpacing) {
            header
            pendingShareBanner
            firstRunCard
            modeTabs
                .allowsHitTesting(!isSelectingPendingApps)
                .accessibilityHidden(isSelectingPendingApps)
            appPager
        }
        .padding(.horizontal, SealLayout.screenHorizontalInset)
        .padding(.top, SealLayout.rootPageTopInset)
        .sealReadableWidth()
        .overlay(alignment: .bottom) {
            if isSelectingPendingApps {
                pendingSelectionActions
                    .padding(.bottom, 4)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .background { importerPresentation }
    }

    @ViewBuilder
    private var pendingShareBanner: some View {
        if isPreparingPendingShare {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(isCancellingPendingShare ? "正在取消" : pendingShareStatus)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Color.sealTextSecondary)
                Spacer()
                Button("取消", action: cancelPendingIPAShare)
                    .font(.footnote.weight(.semibold))
                    .disabled(isCancellingPendingShare)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        }
    }

    private var pageWithSheetsStage1: some View {
        pageContent
        .sheet(isPresented: $isAddingRenewalShortcut, onDismiss: onPageModalDismissed) {
            AutomaticRenewalShortcutImportView()
                .ignoresSafeArea()
        }
        .sheet(isPresented: $isLinkImporterPresented, onDismiss: startPendingLinkImport) {
            linkImportDrawer
        }
        .sheet(item: $pendingShareBatch, onDismiss: finishPendingIPAShare) { batch in
            ShareSheet(activityItems: batch.urls.map { $0 as Any })
        }
        .sheet(isPresented: $viewModel.isImportSheetPresented, onDismiss: {
            Task {
                if viewModel.phase != .committing, viewModel.sheetDraft != nil {
                    await viewModel.cancelImport()
                }
                await viewModel.pickedImportSheetDidDismiss()
                onPageModalDismissed()
            }
        }) {
            importSheetContent
        }
    }

    private var pageWithSheetsStage2: some View {
        pageWithSheetsStage1
        .alert("该版本已安装", isPresented: Binding(
            get: { viewModel.alreadyInstalledDraft != nil },
            set: { if !$0 { viewModel.alreadyInstalledDraft = nil } }
        ), presenting: viewModel.alreadyInstalledDraft) { draft in
            Button("取消", role: .cancel) {
                Task { await viewModel.cancelImport() }
            }
            Button("导入并覆盖安装") {
                Task { await viewModel.continueInstalledVersionImport(draft) }
            }
            Button("作为新应用导入") {
                Task { await viewModel.continueInstalledVersionImport(draft, asNewRecord: true) }
            }
        } message: { draft in
            Text("\(draft.parsedIPA.name) v\(draft.parsedIPA.version) 已安装。请选择这次 IPA 的导入方式。")
        }
        .sheet(item: operationSheetItem, onDismiss: operationSheetDismissed) { app in
            operationSheetContent(app)
        }
        .sheet(item: installedActionSheet, onDismiss: installedActionSheetDismissed) { app in
            installedActionSheetContent(app)
        }
        .sheet(item: $viewModel.accountSelectionApp, onDismiss: onPageModalDismissed) { app in
            AccountSelectionView(
                app: app,
                accounts: viewModel.availableAccounts,
                fullEmail: { viewModel.fullEmail(for: $0) },
                onSelect: { viewModel.selectAccount($0, for: app) }
            )
        }
    }

    private var pageWithSheetsStage3: some View {
        pageWithSheetsStage2
        .sheet(item: batchRefreshSheet, onDismiss: batchSheetDismissed) { _ in
            BatchRefreshView(viewModel: viewModel, settingsViewModel: settingsViewModel)
                .onAppear {
                    // 只在结果抽屉真正进入呈现树后消费通知路由。
                    // 设置 isBatchRefreshSheetPresented 仅代表请求已提交，仲裁器仍可能
                    // 正在等待另一张抽屉退场；若那时清标记，回跳意图就会丢失。
                    guard BackgroundRenewalNotificationRoute.hasPendingTap,
                          let resultRoundID = viewModel.batchRefreshSession?.id,
                          BackgroundRenewalNotificationRoute.pendingRoundID == nil
                            || BackgroundRenewalNotificationRoute.pendingRoundID == resultRoundID else {
                        return
                    }
                    BackgroundRenewalNotificationRoute.clearPendingTap(matching: resultRoundID)
                    hasPendingBackgroundRenewalNotificationTap = false
                    viewModel.noteBackgroundRenewalResultPresentation(
                        "后台续签结果抽屉已实际呈现，通知回跳标记已消费"
                    )
                }
        }
        .sheet(item: $detailApp, onDismiss: {
            _ = sheetArbiter.sheetDidDismiss(.detail)
        }) { app in
            AppDetailView(appID: app.id, viewModel: viewModel)
        }
        .alert(deleteAlertTitle, isPresented: Binding(
            get: { pendingDeleteApp != nil || isShowingPendingDeleteConfirmation },
            set: { if !$0 { pendingDeleteApp = nil; isShowingPendingDeleteConfirmation = false } }
        )) {
            Button("取消", role: .cancel) {
                pendingDeleteApp = nil
                isShowingPendingDeleteConfirmation = false
            }
            Button(isShowingPendingDeleteConfirmation || pendingDeleteApp?.belongsInInstalledList == true ? "删除" : "移除", role: .destructive) {
                if isShowingPendingDeleteConfirmation {
                    deleteSelectedPendingApps()
                } else if let app = pendingDeleteApp {
                    pendingDeleteApp = nil
                    Task { if await viewModel.delete(app) { deleteSuccessTrigger += 1 } }
                }
            }
        } message: {
            Text(deleteAlertMessage)
        }
        .sensoryFeedback(.success, trigger: deleteSuccessTrigger)
    }

    private var pageWithSheets: some View {
        pageWithSheetsStage3
        .alert("液态玻璃", isPresented: Binding(
            get: { pendingGlassToggle != nil },
            set: { if !$0 { pendingGlassToggle = nil } }
        ), presenting: pendingGlassToggle) { pending in
            Button(pending.currentlyEnabled == true ? "关闭液态玻璃" : "开启液态玻璃") {
                pendingGlassToggle = nil
                performGlassToggle(pending)
            }
            Button("取消", role: .cancel) {
                pendingGlassToggle = nil
            }
        } message: { pending in
            Text(glassConfirmationMessage(pending))
        }
        .alert(item: rootAlertFailure) { failure in
            standardAlert(failure)
        }
        .alert("液态玻璃", isPresented: Binding(
            get: { glassSuccessMessage != nil },
            set: { if !$0 { glassSuccessMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { glassSuccessMessage = nil }
        } message: {
            Text(glassSuccessMessage ?? "")
        }
    }

    @ViewBuilder
    private var importSheetContent: some View {
            if let draft = viewModel.sheetDraft {
                ImportConfirmationView(
                    draft: draft,
                    replacementCandidate: viewModel.importReplacementCandidate,
                    inheritedIconData: viewModel.importReplacementCandidate.flatMap { candidate in
                        candidate.preferredIconRelativePath == nil ? nil : viewModel.iconData[candidate.id]
                    },
                    isCommitting: viewModel.phase == .committing,
                    failure: viewModel.sheetFailure,
                    onCancel: { viewModel.isImportSheetPresented = false },
                    onDismissProgress: { viewModel.dismissImportProgress() },
                    onPrimaryAction: {
                        Task {
                            await viewModel.performImportPrimaryAction()
                        }
                    },
                    onCreateCopy: { Task { await viewModel.confirmImportAsNewRecord() } },
                    onIconSelected: { data in viewModel.selectImportIcon(data) },
                    onNameSelected: { name in viewModel.pendingImportDisplayName = name }
                )
                .presentationDragIndicator(.hidden)
                .onAppear { viewModel.pickedImportSheetDidAppear() }
            }
    }

    @ViewBuilder
    private func operationSheetContent(_ app: AppRecord) -> some View {
            AppSigningSheet(
                app: app,
                viewModel: viewModel,
                settingsViewModel: settingsViewModel,
                onFinish: { _ in
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { mode = .installed }
                },
                onDelete: {
                    if app.replacesInstalledAppID != nil {
                        Task { _ = await viewModel.delete(app) }
                    } else {
                        pendingDeleteApp = app
                    }
                }
            )
            .presentationContentInteraction(.scrolls)
            .presentationDragIndicator(.hidden)
        
    }

    @ViewBuilder
    private func installedActionSheetContent(_ app: AppRecord) -> some View {
            InstalledAppActionSheet(
                app: app,
                viewModel: viewModel,
                settingsViewModel: settingsViewModel,
                onRenew: {
                    // 交接走仲裁：登记「操作抽屉待呈现」后只关当前抽屉，
                    // 等它的关闭完成事件（installedActionSheetDismissed）
                    // 才点火续签。不再硬等 250ms 猜关闭动画是否结束 ——
                    // 旧写法既可能等不够（旧 item 重呈现一帧），也白慢一截。
                    deferredRenewalApp = app
                    _ = sheetArbiter.request(.operation)
                    installedActionApp = nil
                    detailApp = nil
                },
                onAddAccount: {
                    deferredAddAccount = true
                    installedActionApp = nil
                    detailApp = nil
                },
                onImport: {
                    deferredInstalledIPAImport = true
                    installedActionApp = nil
                }
            )
            .presentationContentInteraction(.scrolls)
            .presentationDragIndicator(.hidden)
        
    }

    private var importerPresentation: some View {
        SealLocalFilePicker(
            isPresented: viewModel.isImporterPresented,
            contentTypes: [UTType("com.apple.itunes.ipa") ?? .archive, .zip, .data],
            allowsMultipleSelection: true
        ) { result in
            viewModel.isImporterPresented = false
            switch result {
            case .success(let urls):
                mode = .unsigned
                Task {
                    await viewModel.importPickedFiles(urls)
                    onPageModalDismissed()
                }
            case .failure(let error):
                viewModel.alertFailure = ImportFailure(
                    title: "无法读取选中的 IPA",
                    reason: error.localizedDescription,
                    recovery: "重新选择文件",
                    code: "SEAL-IPA-206"
                )
            case nil:
                onPageModalDismissed()
            }
        }
        .frame(width: 0, height: 0)
    }

    private enum ImportLinkInput {
        case empty
        case url(URL)
        case invalid(String)

        static func resolve(_ rawValue: String) -> Self {
            let input = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty else { return .empty }

            if input.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
               let url = URL(string: input), url.scheme != nil {
                return classify(url)
            }

            let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
            let links = detector?.matches(in: input, range: NSRange(input.startIndex..., in: input))
                .compactMap(\.url)
                .filter { ["https", "http", "itms-services", "itms-apps"].contains($0.scheme?.lowercased() ?? "") } ?? []
            let uniqueLinks = Set(links)
            if uniqueLinks.count > 1 { return .invalid("检测到多个链接，请单独粘贴要导入的链接。") }
            if let link = uniqueLinks.first { return classify(link) }
            return .invalid("请输入 IPA 的 HTTPS 下载链接。")
        }

        private static func classify(_ url: URL) -> Self {
            switch url.scheme?.lowercased() {
            case "itms-services":
                return .invalid("这是系统安装链接，请粘贴 IPA 的 HTTPS 下载链接。")
            case "itms-apps":
                return .invalid("这是 App Store 链接，请粘贴 IPA 的下载链接。")
            case "http":
                return .invalid("这是 HTTP 链接，请使用 HTTPS 下载链接。")
            case "https":
                let host = url.host?.lowercased()
                if host == "apps.apple.com" || (host == "itunes.apple.com" && url.path.contains("/app/")) {
                    return .invalid("这是 App Store 链接，请粘贴 IPA 的下载链接。")
                }
                guard host?.isEmpty == false, url.user == nil, url.password == nil else {
                    return .invalid("请输入不含登录凭据的 HTTPS 下载链接。")
                }
                return .url(url)
            default:
                return .invalid("请输入 IPA 的 HTTPS 下载链接。")
            }
        }
    }

    private var linkImportDrawer: some View {
        let input = ImportLinkInput.resolve(importLinkText)
        let url: URL?
        if case .url(let validURL) = input { url = validURL } else { url = nil }
        return SealDrawer(title: "从链接导入", onClose: { isLinkImporterPresented = false }, heightTier: .notice) {
            VStack(alignment: .leading, spacing: 8) {
                Text("链接")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                HStack(spacing: 12) {
                    TextField("请输入 IPA 下载链接", text: $importLinkText)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isImportLinkFocused)
                        .accessibilityLabel("IPA 下载链接")
                        .submitLabel(.go)
                        .onSubmit(submitImportLink)
                    if case .empty = input {
                        if hasCopiedImportLink {
                            PasteButton(payloadType: String.self) { values in
                                importLinkText = values.joined(separator: "\n")
                            }
                            .labelStyle(.titleOnly)
                            .controlSize(.small)
                            .buttonBorderShape(.capsule)
                            .tint(Color.sealAccent)
                            .accessibilityLabel("粘贴链接")
                        }
                    } else {
                        Button {
                            importLinkText = ""
                            isImportLinkFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.sealTextSecondary)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除链接")
                    }
                }
                .frame(minHeight: 52)
                .padding(.horizontal, 14)
                .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 14))
                if case .invalid(let reason) = input {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(Color.sealDanger)
                }
            }
        } footer: {
            Button("导入", action: submitImportLink)
                .sealPrimaryAction()
                .disabled(url == nil)
        }
        .onAppear(perform: refreshImportLinkPasteAvailability)
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
            refreshImportLinkPasteAvailability()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshImportLinkPasteAvailability() }
        }
    }

    private func refreshImportLinkPasteAvailability() {
        guard isLinkImporterPresented, scenePhase == .active else { return }
        let pasteboard = UIPasteboard.general
        let revision = pasteboard.changeCount
        guard linkPasteboardRevision != revision else { return }
        linkPasteboardRevision = revision
        hasCopiedImportLink = pasteboard.hasURLs
        guard !hasCopiedImportLink, pasteboard.hasStrings else { return }

        // Ask the system about the pattern only. PasteButton reads the value
        // when the user chooses to paste.
        pasteboard.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { @Sendable result in
            let containsLink = (try? result.get().contains(.probableWebURL)) ?? false
            Task { @MainActor in
                guard isLinkImporterPresented, UIPasteboard.general.changeCount == revision else { return }
                hasCopiedImportLink = containsLink
            }
        }
    }

    private func submitImportLink() {
        guard case .url(let url) = ImportLinkInput.resolve(importLinkText) else { return }
        isImportLinkFocused = false
        pendingLinkImport = url
        isLinkImporterPresented = false
    }

    private func startPendingLinkImport() {
        guard let url = pendingLinkImport else {
            onPageModalDismissed()
            requestSettledBackgroundBatchResultPresentation()
            return
        }
        pendingLinkImport = nil
        mode = .unsigned
        startLinkImportTask { await viewModel.importLinkedIPA(url) }
    }

    private func restoreLinkDownloadOnForeground() {
        guard scenePhase == .active, isActiveTab, linkImportTask == nil else { return }
        startLinkImportTask {
            await viewModel.restoreLinkedIPADownloadIfNeeded()
        }
    }

    private func startLinkImportTask(_ operation: @escaping @MainActor () async -> Void) {
        linkImportTask = Task {
            await operation()
            linkImportTask = nil
            onPageModalDismissed()
        }
    }

    private var header: some View {
        SealRootPageHeader(
            title: "Seal",
            titleSize: sealTitleSize,
            buttonLabel: "导入应用",
            buttonIdentifier: "import-toolbar-button",
            highlightsAddButton: firstRunFocus?.step == .importIPA,
            highlightStep: firstRunFocus?.step,
            isButtonEnabled: viewModel.phase == .idle && viewModel.sheetDraft == nil && !viewModel.hasImportTransfer,
            onImportLink: {
                importLinkText = ""
                hasCopiedImportLink = false
                linkPasteboardRevision = nil
                isLinkImporterPresented = true
            },
            action: { viewModel.presentImporter() }
        )
    }

    private var modeTabs: some View {
        CaterpillarSegmentedTabs(
            items: ListMode.allCases,
            title: { $0.rawValue },
            count: { mode in
                switch mode {
                case .unsigned: return viewModel.unsignedApps.count
                case .installed: return viewModel.installedApps.count
                }
            },
            selection: selectionBinding,
            progress: pagerProgress
        )
        .accessibilityIdentifier("apps-stage-tabs")
    }

    /// 标签点击只改变目标页；连续滚动偏移由分页器几何测量统一驱动下划线。
    private var selectionBinding: Binding<ListMode> {
        Binding(
            get: { mode },
            set: { newValue in
                mode = newValue
            }
        )
    }

    private var appPager: some View {
        GeometryReader { proxy in
            NativeAppsPager(
                selection: pagerSelectionBinding,
                progress: pagerProgress,
                pages: [
                    appPage(.unsigned, apps: viewModel.unsignedApps),
                    appPage(.installed, apps: viewModel.installedApps)
                ]
            )
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea(.container, edges: isSelectingPendingApps ? [] : .bottom)
    }

    private var pagerSelectionBinding: Binding<Int> {
        Binding(
            get: { ListMode.allCases.firstIndex(of: mode) ?? 0 },
            set: { index in
                guard ListMode.allCases.indices.contains(index) else { return }
                mode = ListMode.allCases[index]
            }
        )
    }

    private func appPage(_ pageMode: ListMode, apps: [AppRecord]) -> some View {
        let targetID = apps.first(where: { isFirstRunTarget($0, in: pageMode) })?.id
        return ScrollViewReader { scroll in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: SealLayout.appListSectionSpacing) {
                    pageHeader(pageMode)
                        .frame(height: SealLayout.appListHeaderHeight)
                    if pageMode == .unsigned { importTransferStatus(hasExistingApps: !apps.isEmpty) }
                    appList(pageMode, apps: apps)
                }
                // Keep clearance after the last card, while rows can scroll behind the
                // floating controls. Reserving a safe-area inset clips them at the capsule.
                .padding(.bottom, pageMode == .unsigned && isSelectingPendingApps
                         ? SealHeaderAction.diameter + 24 : 30)
            }
            .refreshable {
                await refreshAppsPage(pageMode)
            }
            .task(id: targetID) {
                guard let targetID else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(targetID, anchor: .center)
            }
        }
    }

    private func isFirstRunTarget(_ app: AppRecord, in pageMode: ListMode) -> Bool {
        guard let firstRunFocus, firstRunFocus.appID == app.id else { return false }
        return (pageMode == .installed && firstRunFocus.step == .renewSeal)
            || (pageMode == .unsigned && firstRunFocus.step == .install)
    }

    @ViewBuilder
    private func importTransferStatus(hasExistingApps: Bool) -> some View {
        if let picked = viewModel.pickedImportProgress {
            VStack(alignment: .leading, spacing: 8) {
                Text("正在导入 \(picked.position)/\(picked.total)")
                    .font(.subheadline.weight(.semibold))
                Text(picked.filename)
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: Double(picked.position - 1), total: Double(picked.total))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else if let link = viewModel.linkImportProgress {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(viewModel.phase == .idle ? "正在下载 IPA" : "正在导入 IPA")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("取消") { linkImportTask?.cancel() }
                        .font(.subheadline)
                }
                if let fraction = link.fractionCompleted {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
            }
            .padding(14)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else if hasExistingApps, viewModel.phase == .preparing || viewModel.phase == .committing {
            Label { Text("正在读取 IPA") } icon: { ProgressView().controlSize(.small) }
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pageHeader(_ pageMode: ListMode) -> some View {
        HStack(alignment: .center) {
            Text(sectionTitle(for: pageMode))
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if pageMode == .unsigned && isSelectingPendingApps {
                pendingSelectionHeader
            } else if pageMode == .installed {
                HStack(spacing: 8) {
                    if viewModel.installedApps.isEmpty == false {
                        batchRefreshMenu
                    }
                }
            }
        }
    }

    private var pendingDeletableIDs: Set<UUID> {
        Set(viewModel.unsignedApps.lazy.filter(\.canBatchDeletePendingIPA).map(\.id))
    }

    private var effectivePendingSelection: Set<UUID> {
        selectedPendingAppIDs.intersection(pendingDeletableIDs)
    }

    private var pendingSelectionHeader: some View {
        let available = pendingDeletableIDs
        let allSelected = !available.isEmpty && available == effectivePendingSelection
        return SealIPASelectionHeader(
            title: nil,
            allSelected: allSelected,
            canSelect: !available.isEmpty && !isDeletingPendingApps,
            onToggleAll: { selectedPendingAppIDs = allSelected ? [] : available },
            onDone: endPendingAppSelection
        )
    }

    private var pendingSelectionActions: some View {
        let selected = effectivePendingSelection
        let exports = viewModel.unsignedApps.compactMap { app -> EditableIPAShare? in
            guard selected.contains(app.id), let url = shareableOriginalIPAURL(for: app) else { return nil }
            return EditableIPAShare(app: app, originalURL: url)
        }
        return SealIPASelectionActions(
            canDelete: !selected.isEmpty && !isDeletingPendingApps && !isPreparingPendingShare,
            onDelete: { isShowingPendingDeleteConfirmation = true }
        ) {
            if !exports.isEmpty && exports.count == selected.count && !isDeletingPendingApps {
                Button {
                    startPendingIPAShare(exports)
                } label: {
                    if isPreparingPendingShare {
                        ProgressView().frame(width: SealHeaderAction.diameter, height: SealHeaderAction.diameter)
                    } else {
                        SealIPAActionIcon("square.and.arrow.up")
                    }
                }
                .accessibilityLabel(isPreparingPendingShare ? "正在准备分享" : "分享")
                .disabled(isPreparingPendingShare)
            } else {
                Button {} label: { SealIPAActionIcon("square.and.arrow.up") }
                    .accessibilityLabel("分享")
                    .disabled(true)
            }
        }
    }

    private func startPendingIPAShare(_ items: [EditableIPAShare]) {
        guard !items.isEmpty, !isPreparingPendingShare, !isDeletingPendingApps,
              pendingShareBatch == nil, sheetArbiter.isIdle else { return }
        pendingShareStatus = "正在准备分享"
        pendingShareTask = Task { @MainActor in
            var preparedURLs: [URL] = []
            var preparingApp = items.first?.app.displayName ?? ""
            defer {
                pendingShareTask = nil
                pendingShareStatus = ""
                isCancellingPendingShare = false
                if pendingShareBatch == nil { requestSettledBackgroundBatchResultPresentation() }
            }
            do {
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    guard let latest = viewModel.unsignedApps.first(where: { $0.id == item.app.id }),
                          let original = shareableOriginalIPAURL(for: latest) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    preparingApp = latest.displayName
                    pendingShareStatus = items.count == 1
                        ? "正在准备分享"
                        : "正在准备分享（\(index + 1)/\(items.count)）"
                    preparedURLs.append(try await EditableIPAShare(app: latest, originalURL: original).prepareForSharing())
                }
                try Task.checkCancellation()
                guard isActiveTab, mode == .unsigned, sheetArbiter.isIdle else {
                    throw CancellationError()
                }
                pendingShareCleanupURLs = preparedURLs
                pendingShareBatch = PendingIPAActivityShare(urls: preparedURLs)
            } catch {
                removePreparedIPAShareFiles(preparedURLs)
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let failure = error as? ImportFailure
                viewModel.alertFailure = ImportFailure(
                    title: "无法分享 IPA",
                    reason: "「\(preparingApp)」：\(failure?.reason ?? error.localizedDescription)",
                    recovery: "知道了",
                    code: failure?.code ?? "SEAL-SHARE-001"
                )
            }
        }
    }

    private func cancelPendingIPAShare() {
        guard let pendingShareTask else { return }
        isCancellingPendingShare = true
        pendingShareTask.cancel()
    }

    private func finishPendingIPAShare() {
        removePreparedIPAShareFiles(pendingShareCleanupURLs)
        pendingShareCleanupURLs.removeAll()
        requestSettledBackgroundBatchResultPresentation()
    }

    private func removePreparedIPAShareFiles(_ urls: [URL]) {
        let fileManager = FileManager.default
        let exportsRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "Seal/Exports", directoryHint: .isDirectory)
            .standardizedFileURL
        for url in urls {
            let file = url.standardizedFileURL
            guard file.path.hasPrefix(exportsRoot.path + "/"),
                  file.pathExtension.lowercased() == "ipa" else { continue }
            try? fileManager.removeItem(at: file.deletingLastPathComponent())
        }
    }

    private func endPendingAppSelection() {
        isSelectingPendingApps = false
        selectedPendingAppIDs.removeAll()
        isShowingPendingDeleteConfirmation = false
    }

    private func deleteSelectedPendingApps() {
        let requested = effectivePendingSelection
        isShowingPendingDeleteConfirmation = false
        guard !requested.isEmpty, !isDeletingPendingApps, !isPreparingPendingShare else { return }
        isDeletingPendingApps = true
        Task {
            let removed = await viewModel.deletePendingApps(ids: requested)
            isDeletingPendingApps = false
            if !removed.isEmpty { deleteSuccessTrigger += 1 }
            selectedPendingAppIDs = requested.subtracting(removed).intersection(pendingDeletableIDs)
            if selectedPendingAppIDs.isEmpty || mode != .unsigned || !isActiveTab {
                endPendingAppSelection()
            }
        }
    }

    @ViewBuilder
    private func appList(_ pageMode: ListMode, apps: [AppRecord]) -> some View {
        if apps.isEmpty, viewModel.appListLoadState == .loading {
            loadingAppListCard
        } else if apps.isEmpty, viewModel.appListLoadState == .failed {
            VStack(spacing: 10) {
                Label("无法读取应用列表", systemImage: "exclamationmark.triangle")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .singleLine()
                Text(viewModel.canRetryAppListLoad ? "读取失败，可重新读取" : "请重新打开 Seal 后再试")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .singleLine()
                if viewModel.canRetryAppListLoad {
                    Button("重新读取") {
                        Task { await viewModel.load(force: true) }
                    }
                    .font(.subheadline.weight(.semibold))
                    .tint(.sealAccent)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 160)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else if apps.isEmpty, pageMode == .unsigned, !viewModel.hasImportTransfer,
                  viewModel.phase == .preparing || viewModel.phase == .committing {
            HStack(spacing: 12) {
                ProgressView()
                Text("正在读取 IPA")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .singleLine()
            }
            .frame(maxWidth: .infinity, minHeight: 116)
            .sealListCard(cornerRadius: 18)
        } else if apps.isEmpty, pageMode != .installed || glassAppStoreTargets.isEmpty {
            emptyState(pageMode)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(apps) { app in
                    VStack(spacing: 0) {
                        Button {
                            guard pageMode != .unsigned || !isPreparingPendingShare else { return }
                            if pageMode == .unsigned && isSelectingPendingApps {
                                guard app.canBatchDeletePendingIPA, !isDeletingPendingApps else { return }
                                if selectedPendingAppIDs.remove(app.id) == nil { selectedPendingAppIDs.insert(app.id) }
                            } else {
                                openApp(app, in: pageMode)
                            }
                        } label: {
                            if pageMode == .unsigned && isSelectingPendingApps {
                                HStack(spacing: 0) {
                                    if app.canBatchDeletePendingIPA {
                                        SealIPASelectionMark(selected: selectedPendingAppIDs.contains(app.id))
                                    } else {
                                        Color.clear.frame(width: 22)
                                    }
                                    appRow(app)
                                }
                                .padding(.leading, 12)
                                .contentShape(Rectangle())
                            } else {
                                appRow(app)
                            }
                        }
                        .buttonStyle(.plain)
                        .sealFirstRunHighlight(isFirstRunTarget(app, in: pageMode), step: firstRunFocus?.step)
                        .accessibilityHint(isFirstRunTarget(app, in: pageMode) ? "首次设置：打开此应用继续" : "")
                        .accessibilityAddTraits(
                            pageMode == .unsigned && isSelectingPendingApps && selectedPendingAppIDs.contains(app.id)
                                ? .isSelected : []
                        )
                        .contextMenu {
                            if pageMode == .installed, let glassTarget = SealGlassPolicy.target(forRecord: app) {
                                Button(glassMenuTitle(for: glassTarget)) {
                                    requestGlassToggle(glassTarget)
                                }
                            }
                            if pageMode == .installed {
                                Button("查看详情") {
                                    if sheetArbiter.request(.detail) == .present(.detail) {
                                        detailApp = app
                                    }
                                }
                            }
                            if pageMode == .unsigned && !isSelectingPendingApps && !isPreparingPendingShare {
                                if app.canBatchDeletePendingIPA {
                                    Button {
                                        selectedPendingAppIDs = [app.id]
                                        isSelectingPendingApps = true
                                    } label: {
                                        Label("选择应用", systemImage: "checkmark.circle")
                                    }
                                }
                                if let ipaURL = shareableOriginalIPAURL(for: app) {
                                    Button {
                                        startPendingIPAShare([EditableIPAShare(app: app, originalURL: ipaURL)])
                                    } label: {
                                        Label("分享 IPA", systemImage: "square.and.arrow.up")
                                    }
                                }
                                Button(role: .destructive) {
                                    pendingDeleteApp = app
                                } label: {
                                    Label {
                                        Text("移除 IPA")
                                    } icon: {
                                        if let symbol = UIImage(systemName: "minus.circle") {
                                            Image(uiImage: symbol.withTintColor(.systemRed, renderingMode: .alwaysOriginal))
                                        }
                                    }
                                }
                            } else if pageMode == .installed, !app.isSeal {
                                if isExpired(app) {
                                    Button("删除记录", role: .destructive) { pendingDeleteApp = app }
                                }
                            }
                        }

                        if app.id != apps.last?.id || (pageMode == .installed && glassAppStoreTargets.isEmpty == false) {
                            SealAppListDivider()
                        }
                    }
                }
                if pageMode == .installed {
                    ForEach(Array(glassAppStoreTargets.enumerated()), id: \.element.id) { index, target in
                        VStack(spacing: 0) {
                            Button {
                                requestGlassToggle(target)
                            } label: {
                                glassAppStoreRow(target)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(glassMenuTitle(for: target)) {
                                    requestGlassToggle(target)
                                }
                            }
                            if index != glassAppStoreTargets.count - 1 {
                                SealAppListDivider()
                            }
                        }
                    }
                }
            }
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        }
    }


    private var loadingAppListCard: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在读取应用列表")
                .font(.body)
                .foregroundStyle(.secondary)
                .singleLine()
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .sealListCard(cornerRadius: SealLayout.appListCardRadius)
    }

    private func emptyState(_ pageMode: ListMode) -> some View {
        ContentUnavailableView {
            Label(emptyTitle(for: pageMode), systemImage: emptyIcon(for: pageMode))
        } description: {
            if pageMode == .unsigned {
                Text("点击右上角 + 导入 IPA")
                    .singleLine()
            } else {
                Text("安装完成后，应用会显示在这里")
                    .singleLine()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .sealListCard(cornerRadius: SealLayout.appListCardRadius)
    }

    private func openApp(_ app: AppRecord, in pageMode: ListMode) {
        switch pageMode {
        case .unsigned:
            operationAppID = app.id
            viewModel.presentOperation(for: app)
        case .installed:
            if let pending = viewModel.unsignedReplacement(for: app) {
                operationAppID = pending.id
                viewModel.presentOperation(for: pending)
                return
            }
            // 通知进入时可能恰好还没有完成启动任务；先恢复已结算结果，不能让一次
            // 列表点击把应用操作抽屉与结果抽屉并发打开。
            if viewModel.hasSettledBackgroundBatchResultReadyForPresentation() {
                requestSettledBackgroundBatchResultPresentation()
                return
            }
            guard BatchResultPresentationPolicy.allowsInstalledAppAction(
                hasBatchResultSheet: viewModel.isBatchRefreshSheetPresented
            ) else {
                return
            }
            // 先向仲裁登记，台上已有抽屉时不硬开第二张。
            guard sheetArbiter.request(.installedAction) == .present(.installedAction) else {
                return
            }
            installedActionApp = app
        }
    }

    /// `task` 与通知 delegate 都可能早于 sheet presenter 建立，且通知唤醒会先经历
    /// inactive。先等 UIKit 完成场景恢复，再记住用户的打开意图；根 host 已挂载且 App
    /// 回到 active 后才转成唯一的业务抽屉状态，避免状态恢复期间触发 UIKit 断言闪退。
    private func observeForegroundRenewalResult() async {
        guard scenePhase == .active, isActiveTab else { return }
        // App Intents can publish a result from another process after activation.
        for _ in 0..<60 {
            guard !Task.isCancelled, scenePhase == .active, isActiveTab else { return }
            if viewModel.isBatchRefreshSheetPresented { return }
            await viewModel.reloadPendingBatchResult()
            guard !Task.isCancelled, scenePhase == .active, isActiveTab else { return }
            requestSettledBackgroundBatchResultPresentation()
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
        }
    }

    private func requestSettledBackgroundBatchResultPresentation() {
        guard hasBackgroundBatchResultToPresent else { return }
        hasPendingBackgroundResultPresentation = true
        guard !isSchedulingBackgroundResultPresentation,
              !isFlushingBackgroundResultPresentation,
              isActiveTab,
              scenePhase == .active,
              isResultPresentationHostReady else { return }
        isSchedulingBackgroundResultPresentation = true
        Task { @MainActor in
            defer { isSchedulingBackgroundResultPresentation = false }
            // Let SwiftUI finish the scene/tab restoration transaction. The result is
            // then presented on its first safe update turn, with no fixed half-second wait.
            await Task.yield()
            flushSettledBackgroundBatchResultPresentationIfPossible()
        }
    }

    private var hasBackgroundBatchResultToPresent: Bool {
        BackgroundRenewalNotificationRoute.hasPendingTap
            || viewModel.hasPendingBatchResultAwaitingPresentation
            || viewModel.hasSettledBackgroundBatchResultReadyForPresentation()
    }

    private func flushSettledBackgroundBatchResultPresentationIfPossible() {
        guard !isFlushingBackgroundResultPresentation else { return }
        guard BatchResultPresentationPolicy.shouldFlushPendingResultPresentation(
            hasPendingRequest: hasPendingBackgroundResultPresentation,
            isHostReady: isResultPresentationHostReady,
            isAppActive: scenePhase == .active
        ), hasNoBlockingModalForBackgroundResult else { return }
        let requestedRoundID = BackgroundRenewalNotificationRoute.hasPendingTap
            ? BackgroundRenewalNotificationRoute.pendingRoundID
            : nil
        guard viewModel.hasSettledBackgroundBatchResultReadyForPresentation(
            roundID: requestedRoundID
        ) else { return }
        if sheetArbiter.current != .batchResult {
            let action = sheetArbiter.request(.batchResult)
            guard action == .present(.batchResult) else {
                switch sheetArbiter.current {
                case .operation, .appUpdate, .announcement, .appearance:
                    // Keep the result queued. Never cancel an operation to show it.
                    break
                default:
                    dismissCurrentArbitratedSheet()
                }
                return
            }
        }
        isFlushingBackgroundResultPresentation = true
        Task { @MainActor in
            defer { isFlushingBackgroundResultPresentation = false }
            await Task.yield()
            guard BatchResultPresentationPolicy.shouldFlushPendingResultPresentation(
                hasPendingRequest: hasPendingBackgroundResultPresentation,
                isHostReady: isResultPresentationHostReady,
                isAppActive: scenePhase == .active
            ),
                  sheetArbiter.current == .batchResult,
                  hasNoBlockingModalForBackgroundResult else { return }
            guard viewModel.presentSettledBackgroundBatchResultIfNeeded(
                roundID: requestedRoundID
            ) else { return }
            hasPendingBackgroundResultPresentation = false
            viewModel.noteBackgroundRenewalResultPresentation("后台续签结果抽屉呈现请求已提交")
        }
    }

    private var hasNoBlockingModalForBackgroundResult: Bool {
        viewModel.isImporterPresented == false
            && !isLinkImporterPresented && pendingLinkImport == nil
            && !viewModel.hasImportTransfer
            && viewModel.isImportSheetPresented == false
            && viewModel.accountSelectionApp == nil
            && viewModel.alertFailure == nil
            && !isPreparingPendingShare && pendingShareBatch == nil
    }

    /// 批量结果（尤其是通知进入后的已结算结果）拥有抽屉优先级。
    /// 这里在绑定读取侧再做一次门禁，而不只依赖点击时的 guard：SwiftUI 在同一轮
    /// 状态更新里可能已经开始呈现旧的 `installedActionApp`，否则会出现“应用操作一闪，
    /// 随后才显示续签结果”的错序。门禁条件 = 既有结果优先政策 + 仲裁在场资格。
    private var installedActionSheet: Binding<AppRecord?> {
        Binding(
            get: {
                BatchResultPresentationPolicy.shouldPresentInstalledAppAction(
                    hasBatchResultSheet: viewModel.isBatchRefreshSheetPresented,
                    hasInstalledAppAction: installedActionApp != nil
                ) && sheetArbiter.allowsPresentation(of: .installedAction)
                    ? installedActionApp : nil
            },
            set: { newValue in
                if newValue == nil || viewModel.isBatchRefreshSheetPresented == false {
                    installedActionApp = newValue
                }
            }
        )
    }

    /// 操作抽屉绑定：仲裁不在场时不呈现（例如批量结果抽屉在场时
    /// ViewModel 侧刚置了 `selectedOperationApp`，它只登记为待呈现，
    /// 等结果抽屉关闭完成、仲裁把它转正后才真正上台）。
    private var operationSheetItem: Binding<AppRecord?> {
        Binding(
            get: {
                sheetArbiter.allowsPresentation(of: .operation)
                    ? viewModel.selectedOperationApp
                    : nil
            },
            set: { newValue in
                viewModel.selectedOperationApp = newValue
            }
        )
    }

    /// 已安装操作抽屉关闭完成：向仲裁报到，并消费等待中的交接。
    /// - 待呈现是操作抽屉（点「续签」的交接）：此刻才点火续签，续签抽屉
    ///   随后经 `selectedOperationApp` 的仲裁登记上台。
    /// - 待呈现是批量结果：什么都不用做，仲裁已把它转正，
    ///   `batchRefreshSheet` 绑定随状态变化自然呈现。
    private func installedActionSheetDismissed() {
        installedActionApp = nil
        _ = sheetArbiter.sheetDidDismiss(.installedAction)
        if consumeDeferredInstalledIPAImport() { return }
        if deferredAddAccount {
            deferredAddAccount = false
            viewModel.openSettings(route: .addAccount)
            return
        }
        consumeDeferredRenewalIfArbitrationAllows()
    }

    /// 批量抽屉关闭完成：向仲裁报到。若有操作抽屉在待呈现，
    /// 仲裁已把它转正，`operationSheetItem` 绑定随状态变化自然呈现。
    private func batchSheetDismissed() {
        // 结果数据保留到退场动画完成，避免 sheet 仍在场时内容先切成空态。
        viewModel.finalizeBatchRefreshDismissal()
        _ = sheetArbiter.sheetDidDismiss(.batchResult)
        if consumeDeferredInstalledIPAImport() { return }
        consumeDeferredRenewalIfArbitrationAllows()
    }

    private func consumeDeferredInstalledIPAImport() -> Bool {
        guard deferredInstalledIPAImport, sheetArbiter.isIdle else { return false }
        deferredInstalledIPAImport = false
        viewModel.presentImporter(reportConflict: true)
        return true
    }

    /// 消费「等交接的续签点火」：只有仲裁台上是操作抽屉（或空台可立即认领）
    /// 时才点火；被批量结果抢先时保留到那张抽屉关闭后再消费，不静默丢掉。
    private func consumeDeferredRenewalIfArbitrationAllows() {
        guard let app = deferredRenewalApp else { return }
        if sheetArbiter.current == nil {
            _ = sheetArbiter.request(.operation)
        }
        guard sheetArbiter.allowsPresentation(of: .operation) else { return }
        deferredRenewalApp = nil
        operationAppID = app.id
        Task { @MainActor in
            await viewModel.beginRenewalDirectly(for: app, overrideAccountID: nil)
            // 点火没能产生操作抽屉（例如账号解析失败提前返回）时释放台面，
            // 否则仲裁会把一个从未出现的抽屉当成在场，后续请求全被排队堵死。
            if viewModel.selectedOperationApp == nil,
               sheetArbiter.current == .operation {
                _ = sheetArbiter.sheetDidDismiss(.operation)
            }
        }
    }

    /// 按仲裁裁决关掉当前在场的那一张抽屉（只关它，不连带清其他状态）。
    private func dismissCurrentArbitratedSheet() {
        switch sheetArbiter.current {
        case .installedAction:
            installedActionApp = nil
        case .detail:
            detailApp = nil
        case .operation:
            viewModel.dismissOperation()
        case .batchResult:
            viewModel.dismissBatchRefresh()
        case .appUpdate, .announcement, .appearance, nil:
            // 根层抽屉不在本页的关闭职责内（由 RootTabView 处理）。
            break
        }
    }

    /// `.sheet(item:)` 不能直接观察后台批次的临时会话，否则它会把后台“安装中”
    /// 当作前台抽屉。显式呈现开关只在用户回到 Seal、结果已结算后打开。
    private var batchRefreshSheet: Binding<BatchRefreshSession?> {
        Binding(
            get: {
                BatchResultPresentationPolicy.shouldPresentBatchResultSheet(
                    isPresentationRequested: viewModel.isBatchRefreshSheetPresented,
                    hasBatchRefreshSession: viewModel.batchRefreshSession != nil
                ) && sheetArbiter.allowsPresentation(of: .batchResult)
                    ? viewModel.batchRefreshSession : nil
            },
            set: { session in
                if session == nil {
                    viewModel.dismissBatchRefresh()
                }
            }
        )
    }

    private func operationSheetDismissed() {
        // 交接纪律归仲裁：操作抽屉关闭完成后才向仲裁报到，待呈现的抽屉
        // （如批量结果）随之转正。不再在这里强清其他抽屉状态 —— 仲裁保证
        // 同一时刻只有一张在场，能被清的本来就不该同时存在。
        // 先清理已经退场的操作会话，再释放台面；等待中的抽屉不会与旧操作状态同帧交接。
        viewModel.finalizeOperationDismissal()
        _ = sheetArbiter.sheetDidDismiss(.operation)
        consumeDeferredRenewalIfArbitrationAllows()
        guard let operationAppID else { return }
        self.operationAppID = nil
        Task { @MainActor in
            await viewModel.load(force: true)
            if viewModel.installedApps.contains(where: { $0.id == operationAppID }) {
                withAnimation { mode = .installed }
            }
        }
    }

    private func refreshAppsPage(_ pageMode: ListMode) async {
        switch pageMode {
        case .unsigned:
            await viewModel.refreshUnsignedApps()
        case .installed:
            // 下拉刷新是尽力读取设备状态；设备暂不可达时保留当前列表并静默结束，
            // 不能把每一次手势都升级成阻断式弹窗。
            await viewModel.refreshInstalledApps(
                userInitiated: false,
                retryDeviceRecordRecovery: true
            )
        }
    }
    private func sectionTitle(for pageMode: ListMode) -> String {
        switch pageMode {
        case .unsigned: "待安装应用"
        case .installed: "已安装应用"
        }
    }

    private func emptyTitle(for pageMode: ListMode) -> String {
        switch pageMode {
        case .unsigned: "暂无待安装应用"
        case .installed: "暂无已安装应用"
        }
    }

    private func emptyIcon(for pageMode: ListMode) -> String {
        switch pageMode {
        case .unsigned: "square.and.arrow.down"
        case .installed: "app.badge.checkmark"
        }
    }

    private func appRow(_ app: AppRecord) -> some View {
        let data = viewModel.iconData[app.id]
        return AsyncImportedAppRow(
            app: app,
            iconData: data,
            loadIcon: { await viewModel.loadListIcon(for: app.id, data: $0) },
            hasUnsignedReplacement: viewModel.hasUnsignedReplacement(for: app),
            certificateExpiryFallback: viewModel.importedCertificateExpiryFallbacks[app.id]
        )
    }

    // MARK: - 液态玻璃（仅微信/QQ 指定名单）

    private func glassMenuTitle(for target: SealGlassTarget) -> String {
        glassEnabledByBundleIdentifier[target.bundleIdentifier] == true
            ? "关闭液态玻璃"
            : "开启液态玻璃"
    }

    private func glassConfirmationMessage(_ pending: PendingGlassToggle) -> String {
        let name = pending.target.displayName
        let stateLine: String
        switch pending.currentlyEnabled {
        case .some(true): stateLine = "\(name)当前已开启液态玻璃。"
        case .some(false): stateLine = "\(name)当前未开启液态玻璃。"
        case .none: stateLine = "未能确认\(name)当前的液态玻璃状态。"
        }
        let action = pending.currentlyEnabled == true ? "关闭" : "开启"
        let requirement = pending.currentlyEnabled == true
            ? ""
            : "\n开启需要 \(name) \(pending.target.kind.minimumAppVersion) 或更高版本、iOS \(SealGlassPolicy.minimumSystemMajorVersion) 或更高版本。"
        return "\(stateLine)\(requirement)\n\(action)前请完全退出\(name)（上滑关闭，不要只切到后台）。写入前会备份原设置，关闭即写回关闭状态，可反复开关。"
    }

    /// 长按菜单点选后先 inspect 报真实状态，再弹确认框；
    /// inspect 失败直接走失败弹窗，不弹一个注定失败的确认框。
    private func requestGlassToggle(_ target: SealGlassTarget) {
        guard isGlassOperationInFlight == false, pendingGlassToggle == nil else { return }
        isGlassOperationInFlight = true
        Task { @MainActor in
            defer { isGlassOperationInFlight = false }
            switch await SealGlassService.inspect(target: target, logStore: viewModel.glassLogStore) {
            case .success(let enabled):
                if let enabled {
                    glassEnabledByBundleIdentifier[target.bundleIdentifier] = enabled
                }
                pendingGlassToggle = PendingGlassToggle(
                    target: target,
                    currentlyEnabled: enabled
                        ?? glassEnabledByBundleIdentifier[target.bundleIdentifier]
                )
            case .failure(let failure):
                viewModel.alertFailure = failure
            }
        }
    }

    private func performGlassToggle(_ pending: PendingGlassToggle) {
        guard isGlassOperationInFlight == false else { return }
        let enabling = pending.currentlyEnabled != true
        isGlassOperationInFlight = true
        Task { @MainActor in
            defer { isGlassOperationInFlight = false }
            switch await SealGlassService.setEnabled(enabling, target: pending.target, logStore: viewModel.glassLogStore) {
            case .success:
                glassEnabledByBundleIdentifier[pending.target.bundleIdentifier] = enabling
                glassSuccessMessage = enabling
                    ? "\(pending.target.displayName)液态玻璃已开启，重新打开\(pending.target.displayName)即可看到效果。"
                    : "\(pending.target.displayName)液态玻璃已关闭并还原原设置，重新打开\(pending.target.displayName)生效。"
            case .failure(let failure):
                viewModel.alertFailure = failure
            }
        }
    }

    /// 探测 App Store 版微信/QQ 并刷新已知开关状态。只碰指定名单；
    /// inspect 在后台跑，失败只当状态未知，不打扰用户。
    private func refreshGlassTargets() {
        let probedKinds = Set(SealGlassPolicy.designatedKinds.filter { kind in
            guard let url = URL(string: "\(kind.probeScheme)://") else { return false }
            return UIApplication.shared.canOpenURL(url)
        })
        glassAppStoreTargets = SealGlassPolicy.appStoreTargets(
            probedKinds: probedKinds,
            installedRecords: viewModel.installedApps
        )
        let targets = viewModel.installedApps.compactMap { SealGlassPolicy.target(forRecord: $0) }
            + glassAppStoreTargets
        // 系统低于 iOS 27 时不做后台状态刷新：通道大概率不可用，
        // 每次进列表都 grant 只会攒失败日志；用户长按时 inspect 仍可查，
        // 关闭也仍可走（服务层只拦开启）。
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion
                >= SealGlassPolicy.minimumSystemMajorVersion,
              targets.isEmpty == false, isGlassRefreshInFlight == false else { return }
        isGlassRefreshInFlight = true
        Task { @MainActor in
            defer { isGlassRefreshInFlight = false }
            for target in targets {
                if case .success(let enabled) = await SealGlassService.inspect(target: target, logStore: viewModel.glassLogStore),
                   let enabled {
                    glassEnabledByBundleIdentifier[target.bundleIdentifier] = enabled
                }
            }
        }
    }

    /// App Store 版行图标来源：同类已装记录（多开）的真实图标优先，
    /// 没有再用内置品牌图标（子视图内兜底），不许空白。
    private func glassRecordIconData(for target: SealGlassTarget) -> Data? {
        for record in viewModel.installedApps {
            guard SealGlassPolicy.kind(forRecord: record) == target.kind,
                  let data = viewModel.iconData[record.id]
            else { continue }
            return data
        }
        return nil
    }

    private func glassAppStoreRow(_ target: SealGlassTarget) -> some View {
        let recordIconData = glassRecordIconData(for: target)
        return SealAppListRow {
            GlassAppStoreIconView(target: target, recordIconData: recordIconData)
        } content: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SealAppListRowTitle(title: target.displayName)
                Text("App Store")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Text(target.bundleIdentifier)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.middle)
        } accessory: {
            Text("App Store 来源")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
                .frame(minWidth: 70, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(target.displayName)，App Store 来源，\(target.bundleIdentifier)")
        .accessibilityIdentifier("glass-app-store-row")
    }

    private var deleteAlertTitle: String {
        if isShowingPendingDeleteConfirmation { return "删除所选的 \(effectivePendingSelection.count) 项？" }
        return pendingDeleteApp?.belongsInInstalledList == true ? "删除记录？" : "移除 IPA？"
    }

    private var deleteAlertMessage: String {
        guard pendingDeleteApp?.belongsInInstalledList == true else {
            return "删除后将从 Seal 的待安装列表中移除，并删除 Seal 保存的导入 IPA，不会影响手机上已安装的应用。"
        }
        return "删除后将从 Seal 的已安装列表中移除，不会卸载手机上的应用。"
    }

    private var batchRefreshMenu: some View {
        let title = viewModel.isLaunchingRenewalShortcut ? "正在启动续签"
            : (viewModel.isBatchRestartQueued ? "等待重新续签" : "续签全部")
        return Button {
            viewModel.requestRenewAllFromUI()
        } label: {
            HStack(spacing: 6) {
                if viewModel.isBatchRestartQueued || viewModel.isLaunchingRenewalShortcut {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                Text(title).singleLine()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.sealAccent)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.sealAccent.opacity(0.10), in: Capsule())
        }
        .accessibilityLabel(title)
        .disabled(viewModel.isLaunchingRenewalShortcut)
        .confirmationDialog(
            "未能启动 Seal 自动续签",
            isPresented: $viewModel.showsRenewalShortcutSetup,
            titleVisibility: .visible
        ) {
            Button("添加 Seal 自动续签") {
                isAddingRenewalShortcut = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请添加名为「Seal 自动续签」的快捷指令，再返回 Seal 重试。")
        }
    }

    private func isExpired(_ app: AppRecord, now: Date = Date()) -> Bool {
        guard let expiryDate = app.expiryDate else { return false }
        return expiryDate <= now
    }

    /// 分享的输入只允许 Seal 保存的原始 IPA；实际输出由 EditableIPAShare 应用编辑。
    /// 先解析符号链接并确认文件仍在 Apps 目录内，
    /// 避免损坏的记录路径把分享入口指向应用容器之外。
    private func shareableOriginalIPAURL(for app: AppRecord) -> URL? {
        guard !app.needsIPAImport, !app.ipaRelativePath.isEmpty else { return nil }
        let documents = URL.documentsDirectory
        let url = documents.appending(path: app.ipaRelativePath).standardizedFileURL
        guard url.path.hasPrefix(documents.appending(path: "Apps").path + "/"),
              url.lastPathComponent == "Original.ipa" else { return nil }
        return url
    }

    private func standardAlert(_ failure: ImportFailure) -> Alert {
        return Alert(
            title: Text(failure.title),
            message: Text(failure.userMessage),
            dismissButton: .default(Text(failure.recovery)) {
                viewModel.performAlertRecovery(for: failure)
            }
        )
    }

    private var rootAlertFailure: Binding<ImportFailure?> {
        Binding(
            get: {
                viewModel.selectedOperationApp == nil && installedActionApp == nil
                    ? viewModel.alertFailure
                    : nil
            },
            set: { viewModel.alertFailure = $0 }
        )
    }


}

/// App Store 版微信/QQ 行图标：已装记录图标优先，内置品牌图标兜底。
private struct GlassAppStoreIconView: View {
    let target: SealGlassTarget
    let recordIconData: Data?

    var body: some View {
        AppIconThumbnail(primary: recordIconData, size: SealLayout.appListIconSize) {
            SealGlassBrandIconView(kind: target.kind)
        }
    }
}

/// 待确认的液态玻璃开关动作：目标 + inspect 到的当前状态（nil 为未知）。
private struct PendingGlassToggle: Identifiable {
    let target: SealGlassTarget
    let currentlyEnabled: Bool?

    var id: String { target.bundleIdentifier }
}

struct SealLocalFilePicker: UIViewControllerRepresentable {
    let isPresented: Bool
    var contentTypes: [UTType] = [UTType("com.apple.itunes.ipa") ?? .archive, .zip, .data]
    let allowsMultipleSelection: Bool
    let stagesPickedFiles: Bool
    let onFinish: @MainActor (Result<[URL], Error>?) -> Void

    init(
        isPresented: Bool,
        contentTypes: [UTType] = [UTType("com.apple.itunes.ipa") ?? .archive, .zip, .data],
        stagesPickedFiles: Bool = true,
        onFinish: @escaping @MainActor (Result<URL, Error>?) -> Void
    ) {
        self.init(isPresented: isPresented, contentTypes: contentTypes, allowsMultipleSelection: false,
                  stagesPickedFiles: stagesPickedFiles) { result in
            onFinish(result?.flatMap { urls in
                guard let url = urls.first else { return .failure(CocoaError(.fileReadNoSuchFile)) }
                return .success(url)
            })
        }
    }

    init(
        isPresented: Bool,
        contentTypes: [UTType],
        allowsMultipleSelection: Bool,
        stagesPickedFiles: Bool = true,
        onFinish: @escaping @MainActor (Result<[URL], Error>?) -> Void
    ) {
        self.isPresented = isPresented
        self.contentTypes = contentTypes
        self.allowsMultipleSelection = allowsMultipleSelection
        self.stagesPickedFiles = stagesPickedFiles
        self.onFinish = onFinish
    }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFinish = onFinish
        coordinator.wantsPresentation = isPresented
        guard isPresented, coordinator.picker == nil, !coordinator.isPresentationScheduled else { return }
        coordinator.isPresentationScheduled = true
        Task { @MainActor in
            defer { coordinator.isPresentationScheduled = false }
            guard coordinator.wantsPresentation else { return }
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: contentTypes,
                asCopy: true
            )
            picker.allowsMultipleSelection = allowsMultipleSelection
            picker.delegate = coordinator
            coordinator.picker = picker
            guard host.viewIfLoaded?.window != nil, host.presentedViewController == nil else {
                coordinator.finish(nil)
                return
            }
            host.present(picker, animated: true)
            picker.presentationController?.delegate = coordinator
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(stagesPickedFiles: stagesPickedFiles, onFinish: onFinish) }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var onFinish: @MainActor (Result<[URL], Error>?) -> Void
        var picker: UIDocumentPickerViewController?
        var wantsPresentation = false
        var isPresentationScheduled = false
        private let stagesPickedFiles: Bool
        private var isFinishing = false
        init(stagesPickedFiles: Bool, onFinish: @escaping @MainActor (Result<[URL], Error>?) -> Void) {
            self.stagesPickedFiles = stagesPickedFiles
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard picker === controller, !isFinishing else { return }
            guard !urls.isEmpty else { finish(nil); return }
            finish(Result { stagesPickedFiles ? try SealPickedFileCopy.stage(urls) : urls })
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            if picker === controller { finish(nil) }
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if picker === presentationController.presentedViewController { finish(nil) }
        }

        func finish(_ result: Result<[URL], Error>?) {
            guard let picker, !isFinishing else { return }
            isFinishing = true
            if picker.presentingViewController != nil, !picker.isBeingDismissed {
                picker.dismiss(animated: true) { self.complete(result) }
            } else if let transition = picker.transitionCoordinator,
                      transition.animate(alongsideTransition: nil, completion: { _ in self.complete(result) }) {
                return
            } else {
                complete(result)
            }
        }

        private func complete(_ result: Result<[URL], Error>?) {
            onFinish(result)
            picker = nil
            isFinishing = false
        }
    }
}

/// 为系统分享面板准备独立文件。原样分享复用 IPA 字节；有编辑时后台生成新包。
private struct EditableIPAShare: Sendable {
    let app: AppRecord
    let originalURL: URL

    func prepareForSharing() async throws -> URL {
        let request = self
        let extractionProgress = Progress(totalUnitCount: 0)
        let task = Task.detached(priority: .userInitiated) {
            try Self.prepareFile(for: request, extractionProgress: extractionProgress)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            extractionProgress.cancel()
            task.cancel()
        }
    }

    private static func prepareFile(for item: EditableIPAShare, extractionProgress: Progress) throws -> URL {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appsRoot = documents.appendingPathComponent("Apps").resolvingSymlinksInPath().standardizedFileURL
        let source = item.originalURL.resolvingSymlinksInPath().standardizedFileURL
        guard source.path.hasPrefix(appsRoot.path + "/"), source.lastPathComponent == "Original.ipa",
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw CocoaError(.fileReadNoPermission)
        }

        // The common case has no edited metadata or plugin draft. Avoid unpacking and
        // recompressing the entire IPA just to share an identical copy.
        let exportBundleIdentifier = item.app.isSeal ? nil : item.app.preferredBundleIdentifier
        let pluginPlan = try IPAPluginPlan.read(for: source)
        let needsEditedExport = item.app.preferredDisplayName != nil
            || exportBundleIdentifier != nil
            || item.app.preferredIconRelativePath != nil
            || !pluginPlan.isEmpty
        let root = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seal/Exports/\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\?%*|\"<>"))
        let name = item.app.displayName.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let output = root.appendingPathComponent((name.isEmpty ? "应用" : String(name.prefix(50))) + ".ipa")
        do {
            if !needsEditedExport {
                do { try fileManager.linkItem(at: source, to: output) }
                catch { try fileManager.copyItem(at: source, to: output) }
                return output
            }
            let icon: Data?
            if let path = item.app.preferredIconRelativePath {
                let url = documents.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
                guard url.path.hasPrefix(appsRoot.path + "/") else { throw CocoaError(.fileReadNoPermission) }
                icon = try Data(contentsOf: url)
            } else { icon = nil }
            let cacheRoot = root.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("EditedShareCache", isDirectory: true)
            let key = try editedCacheKey(source: source, app: item.app, identifier: exportBundleIdentifier,
                                         icon: icon, plan: pluginPlan)
            let cached = cacheRoot.appendingPathComponent(key + ".ipa")
            if ((try? cached.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0,
               (try? fileManager.linkItem(at: cached, to: output)) != nil {
                return output
            }
            try SigningWorkspace().exportEditedIPA(
                ipaURL: source,
                workspaceRoot: root.appendingPathComponent("Workspace", isDirectory: true),
                outputURL: output,
                displayName: item.app.preferredDisplayName,
                bundleIdentifier: exportBundleIdentifier,
                iconData: icon,
                extractionProgress: extractionProgress,
                savedPluginPlan: pluginPlan
            )
            try Task.checkCancellation()
            retainEditedExport(output, as: cached, in: cacheRoot)
            return output
        } catch {
            try? fileManager.removeItem(at: root)
            throw error
        }
    }

    private static func editedCacheKey(
        source: URL, app: AppRecord, identifier: String?, icon: Data?, plan: IPAPluginPlan
    ) throws -> String {
        let pluginDirectory = try IPAPluginPlan.directory(for: source)
        let pluginInputs = try plan.additions.flatMap { addition in
            guard ArchivePathValidator.isSafe(addition.name), !addition.name.contains("/") else {
                throw IPAPluginEdit.failure("插件文件名无效。")
            }
            let file = pluginDirectory.appendingPathComponent(addition.id.uuidString).appendingPathComponent(addition.name)
            return [addition.id.uuidString, addition.name, try AppFileStore.streamingSHA256(url: file)]
        }
        let fields: [[String]] = [
            ["v2", pluginDirectory.path],
            [app.preferredDisplayName ?? "", identifier ?? ""],
            icon.map { [SHA256.hash(data: $0).description] } ?? [],
            plan.removals.sorted(),
            pluginInputs
        ]
        let data = try JSONEncoder().encode(fields)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func retainEditedExport(_ output: URL, as cached: URL, in cacheRoot: URL) {
        let files = FileManager.default
        do {
            try files.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
            for item in try files.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
                where item != cached && item.pathExtension == "ipa" {
                try? files.removeItem(at: item)
            }
            let attributes = try files.attributesOfFileSystem(forPath: cacheRoot.path)
            guard ((attributes[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0) > 1_073_741_824 else { return }
            try files.linkItem(at: output, to: cached)
        } catch {
            // Sharing already owns the completed IPA. Caching is optional.
        }
    }

}

private struct PendingIPAActivityShare: Identifiable {
    let id = UUID()
    let urls: [URL]
}
