#if os(iOS)
import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

/// 在系统拍摄后台预览前遮住 UDID，保持布局不变。
private struct OfficialBackgroundPrivacy: ViewModifier {
    @Environment(\.scenePhase) private var phase
    private var hidden: Bool { phase != .active }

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

private struct OfficialSourceBottomAnchorPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat { .greatestFiniteMagnitude }

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct OfficialSourceSkeletonSweep: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                GeometryReader { geometry in
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                        let progress = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                        LinearGradient(
                            colors: [.clear, .white.opacity(colorScheme == .dark ? 0.24 : 0.62), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                            .frame(width: geometry.size.width * 0.6)
                            .offset(x: geometry.size.width * (progress * 1.6 - 0.6))
                    }
                }.mask(content)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct OfficialSourceRowInsertionModifier: ViewModifier {
    let delay: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasEntered = false

    func body(content: Content) -> some View {
        content
            .offset(y: delay != nil && hasEntered == false && reduceMotion == false ? 24 : 0)
            .opacity(delay != nil && hasEntered == false ? 0 : 1)
            .task(id: delay) {
                guard let delay else {
                    hasEntered = true
                    return
                }
                hasEntered = false
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                guard Task.isCancelled == false else { return }
                withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.45)) {
                    hasEntered = true
                }
            }
    }
}

private struct OfficialSourcePaginationDots: View {
    let color: Color
    @State private var activeDot = 0

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color.opacity(activeDot == index ? 0.9 : 0.35))
                    .frame(width: 7, height: 7)
                    .offset(y: activeDot == index ? -4 : 0)
                    .animation(.easeInOut(duration: 0.16), value: activeDot)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载更多应用")
        .task {
            while Task.isCancelled == false {
                try? await Task.sleep(nanoseconds: 170_000_000)
                guard Task.isCancelled == false else { return }
                activeDot = (activeDot + 1) % 3
            }
        }
    }
}

/// 与普通应用源相同的滚动观测方式，用于分页与回到顶部。
private struct OfficialSourceScrollObserver: UIViewRepresentable {
    var onChange: (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onAttach = { [weak coordinator = context.coordinator] view in
            coordinator?.attach(from: view)
        }
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        context.coordinator.onChange = onChange
        view.scheduleAttach()
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        var onAttach: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleAttach()
        }
        func scheduleAttach() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.onAttach?(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onChange: (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void
        private weak var scrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var sizeObservation: NSKeyValueObservation?

        init(onChange: @escaping (CGFloat, CGFloat, CGFloat, Bool, Bool, CGFloat) -> Void) {
            self.onChange = onChange
        }

        func attach(from view: UIView) {
            var ancestor = view.superview
            while let candidate = ancestor {
                if let scroll = candidate as? UIScrollView {
                    guard scrollView !== scroll else { return }
                    detach()
                    scrollView = scroll
                    offsetObservation = scroll.observe(\.contentOffset, options: [.initial, .new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.report() }
                    }
                    sizeObservation = scroll.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.report() }
                    }
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(panChanged))
                    return
                }
                ancestor = candidate.superview
            }
        }

        func detach() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(panChanged))
            offsetObservation = nil
            sizeObservation = nil
            scrollView = nil
        }

        @objc private func panChanged() { report() }

        private func report() {
            guard let scrollView, scrollView.bounds.height > 0 else { return }
            let offset = max(0, scrollView.contentOffset.y + scrollView.adjustedContentInset.top)
            let remaining = scrollView.contentSize.height - scrollView.contentOffset.y
                - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            let moving = scrollView.isDragging || scrollView.isDecelerating
            onChange(offset, scrollView.bounds.height, remaining, moving, scrollView.isDragging,
                     scrollView.panGestureRecognizer.velocity(in: scrollView).y)
        }
    }
}

@MainActor
public struct OfficialSourceView: View {
    private enum Page: String, Identifiable, Equatable { case plans, purchases, redeem, payment; var id: String { rawValue } }
    @StateObject private var model: OfficialSourceViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    private struct DrawerRoute: Identifiable {
        let id = UUID()
        var page: Page
    }
    @State private var drawerRoute: DrawerRoute?
    private var page: Page {
        get { drawerRoute?.page ?? .plans }
        nonmutating set {
            if newValue == .plans { planPreviewDate = Date() }
            drawerRoute?.page = newValue
        }
    }
    private var presented: Bool {
        get { drawerRoute != nil }
        nonmutating set { if !newValue { drawerRoute = nil } }
    }
    @State private var planPreviewDate = Date()
    @State private var search = ""
    @State private var cardCode = ""
    @State private var hasCopiedCardCode = false
    @State private var checkedCardPasteboardChange: Int?
    @State private var redemptionError: String?
    @FocusState private var isCardCodeFocused: Bool
    @State private var openDeviceAfterDismiss = false
    @State private var selectedCategory = "全部"
    @State private var categoryHeaderHeight: CGFloat = 50
    @State private var renderedCategory = "全部"
    @State private var filteredCatalog: [OfficialSourceApplication] = []
    @State private var isFilteringCatalog = true
    @State private var actionAfterDismiss: (() -> Void)?
    @State private var isSourceNoticeExpanded = false
    @State private var showAllPendingOrders = false
    @State private var paymentDetailsExpanded = false
    @State private var isHistoryExpanded = false
    @State private var expandedOrderIDs: Set<String> = []
    @State private var orderToCancel: OfficialSourceOrder?
    @State private var isCancellingOrder = false
    @State private var orderToDelete: OfficialSourceOrder?
    @State private var visibleAppCount = 20
    @State private var isLoadingMoreApps = false
    @State private var showBackToTop = false
    @State private var endHint = SourceListEndHintState()
    @State private var appListLoadGeneration = UUID()
    @State private var insertionDelayByAppID: [String: Double] = [:]
    private let appListPageSize = 20
    private let appListTopAnchor = "official-source-list-top"
    private let appListCoordinateSpace = "official-source-list-scroll"
    private let style: OfficialSourceStyle
    private let news: [OfficialSourceNewsItem]
    private let onOpenDevice: () -> Void
    private let onGetApp: (String) -> Void

    public init(dependencies: OfficialSourceDependencies, style: OfficialSourceStyle,
                news: [OfficialSourceNewsItem] = [],
                onOpenDevice: @escaping () -> Void, onGetApp: @escaping (String) -> Void = { _ in }) {
        _model = StateObject(wrappedValue: OfficialSourceViewModel(dependencies: dependencies))
        self.style = style; self.news = news
        self.onOpenDevice = onOpenDevice; self.onGetApp = onGetApp
    }
    private var catalogFilterRequestID: String {
        "\(model.catalogRevision)|\(selectedCategory)|\(search)"
    }
    private func rebuildFilteredCatalog() async {
        let catalog = model.catalog
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let category = selectedCategory
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let now = Date()
        isFilteringCatalog = true
        let worker = Task.detached(priority: .userInitiated) { () -> [OfficialSourceApplication] in
            if query.isEmpty, category == "全部" { return catalog }
            var result: [OfficialSourceApplication] = []
            result.reserveCapacity(min(catalog.count, 256))
            for (index, app) in catalog.enumerated() {
                if index.isMultiple(of: 128), Task.isCancelled { return [] }
                let categoryMatches: Bool
                switch category {
                case "最近更新":
                    if let date = app.updatedAt {
                        categoryMatches = date >= cutoff && date <= now
                    } else {
                        categoryMatches = false
                    }
                case "全部":
                    categoryMatches = true
                default:
                    categoryMatches = app.category == category
                }
                guard categoryMatches else { continue }
                guard query.isEmpty == false else {
                    result.append(app)
                    continue
                }
                if [app.name, app.version, app.detail, app.category ?? ""].contains(where: {
                    $0.localizedStandardContains(query)
                }) {
                    result.append(app)
                }
            }
            return result
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return }
        if renderedCategory != category {
            resetAppList()
            renderedCategory = category
        }
        filteredCatalog = result
        isFilteringCatalog = false
    }
    private var visibleApps: [OfficialSourceApplication] {
        Array(filteredCatalog.prefix(visibleAppCount))
    }
    private var categories: [String] {
        let available = Set(model.catalogCategories)
        var seen = Set(["最近更新", "全部"])
        return ["最近更新", "全部"] + (model.categoryOrder + model.catalogCategories).filter {
            $0 != "最近更新" && $0 != "免费" && $0 != "公告" && available.contains($0) && seen.insert($0).inserted
        }
    }
    private func isRecentlyUpdated(_ date: Date?, now: Date = Date()) -> Bool {
        guard let date else { return false }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age <= 7 * 24 * 60 * 60
    }
    private var emptyAppsMessage: String {
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { return "没有找到相关应用。" }
        if model.isRefreshing && model.catalog.isEmpty { return "正在加载官方源…" }
        if model.catalogError != nil { return "暂无可显示的应用。" }
        return model.catalog.isEmpty ? "点击右上角刷新应用列表。" : "这个分组暂无应用。"
    }
    private var showsCatalogSkeleton: Bool {
        model.catalog.isEmpty && model.catalogError == nil
            && (model.isInitialCatalogLoading || model.isRefreshing)
    }
    private var catalogSkeleton: some View {
        VStack(spacing: 10) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 14).frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 9) {
                        RoundedRectangle(cornerRadius: 5).frame(width: 120, height: 16)
                        RoundedRectangle(cornerRadius: 4).frame(width: 82, height: 12)
                    }
                    Spacer(minLength: 8)
                    Capsule().frame(width: 56, height: 30)
                }
                .foregroundStyle(style.secondaryText.opacity(0.14))
                .modifier(OfficialSourceSkeletonSweep())
                .padding(14)
                .officialSourceStyled(style, .card(cornerRadius: 20))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载应用列表")
        .allowsHitTesting(false)
    }
    private func title(for page: Page) -> String {
        switch page {
        case .plans: isRenewing ? "续费官方源" : (hasExpiredAccess ? "重新开通官方源" : "官方源访问权限")
        case .purchases: "订单与授权"
        case .redeem: model.redemptionResult == nil ? "卡密兑换" : "兑换成功"
        case .payment: model.currentOrder?.redeemed == true ? (model.currentOrder?.isRenewal == true ? "续费成功" : "开通成功") : "支付订单"
        }
    }
    private func pollID(for page: Page) -> String? {
        presented && page == .payment && scenePhase == .active
            && orderToCancel == nil && !isCancellingOrder ? model.currentOrder?.id : nil
    }
    public var body: some View {
        VStack(spacing: 0) {
            searchField.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 10)
                .officialSourceStyled(style, .readableWidth)
            ScrollViewReader { scrollProxy in
                GeometryReader { viewport in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                            Color.clear
                                .frame(height: 1)
                                .id(appListTopAnchor)

                            if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               let notice = style.sourceNoticeText, notice.isEmpty == false {
                                sourceNoticeCard(notice)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }

                            if model.hasReadFailure, model.catalog.isEmpty == false {
                                Label("部分内容暂未更新，已保留现有内容", systemImage: "clock.arrow.circlepath")
                                    .font(.footnote)
                                    .foregroundStyle(style.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                                    .accessibilityElement(children: .combine)
                                    .transition(.opacity)
                            }

                            // 源公告与导入源保持一致：位于分组标签上方，
                            // 随公告一起滚走，吸顶标签下方直达应用列表。
                            if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               news.isEmpty == false, let makeNewsSection = style.makeNewsSection {
                                makeNewsSection(news)
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                            }

                            // 分类标签作为 Section header：先随内容滚动，贴顶后吸附；
                            // 标签紧贴应用列表，公告内容全部在标签上方。
                            Section {
                            VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("应用").font(.system(size: 22, weight: .semibold))
                                Spacer()
                                if (showsCatalogSkeleton || isFilteringCatalog) && filteredCatalog.isEmpty {
                                    RoundedRectangle(cornerRadius: 5).fill(style.secondaryText.opacity(0.12))
                                        .frame(width: 62, height: 16)
                                        .modifier(OfficialSourceSkeletonSweep())
                                        .accessibilityHidden(true)
                                } else {
                                    Text("共 \(filteredCatalog.count) 个")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(style.secondaryText)
                                        .accessibilityLabel("共 \(filteredCatalog.count) 个应用")
                                }
                            }
                            .padding(.top, 8)

                            if (showsCatalogSkeleton || isFilteringCatalog) && filteredCatalog.isEmpty {
                                catalogSkeleton
                            } else if filteredCatalog.isEmpty {
                                Text(emptyAppsMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(style.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                                    .officialSourceStyled(style, .card(cornerRadius: 20))
                            } else {
                                LazyVStack(spacing: 10) {
                                    ForEach(visibleApps) { app in
                                        appRow(app)
                                            .modifier(OfficialSourceRowInsertionModifier(delay: insertionDelayByAppID[app.id]))
                                    }

                                    if isLoadingMoreApps {
                                        OfficialSourcePaginationDots(color: style.secondaryText)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 18)
                                            .transition(.opacity)
                                    } else if visibleAppCount >= filteredCatalog.count {
                                        Text("没有更多了")
                                            .font(.footnote)
                                            .foregroundStyle(style.secondaryText)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 18)
                                            .offset(y: -CGFloat(endHint.pullDistance) * 0.18)
                                            .opacity(endHint.isVisible ? 1 : 0)
                                            .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.78), value: endHint.pullDistance)
                                            .animation(.easeOut(duration: 0.12), value: endHint.isVisible)
                                            .accessibilityHidden(!endHint.isVisible)
                                    }

                                    Color.clear
                                        .frame(height: 1)
                                        .frame(maxWidth: .infinity)
                                        .background {
                                            GeometryReader { geometry in
                                                Color.clear.preference(
                                                    key: OfficialSourceBottomAnchorPreferenceKey.self,
                                                    value: geometry.frame(in: .named(appListCoordinateSpace)).minY
                                                )
                                            }
                                        }
                                }
                            }
                            }
                            // A short category still needs enough scrollable content to hold the pinned header.
                            .frame(minHeight: categories.count > 1 ? max(0, viewport.size.height - categoryHeaderHeight - 42) : 0, alignment: .topLeading)
                            } header: {
                                // 与导入源一致：只有存在多个分类时才显示吸顶标签栏。
                                if categories.count > 1 {
                                    categoryPicker
                                        .padding(.vertical, 6)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        // 吸顶时用不透明页面底色盖住下方滚过的
                                        // 公告与应用列表，两侧负 padding 补回外层缩进。
                                        .background(style.pageBackground.padding(.horizontal, -20))
                                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                            categoryHeaderHeight = $0
                                        }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                        .officialSourceStyled(style, .readableWidth)
                        .background(OfficialSourceScrollObserver { offset, height, remaining, moving, dragging, velocityY in
                            let shouldShow = showBackToTop ? offset > height : offset >= height * 2
                            if shouldShow != showBackToTop {
                                showBackToTop = shouldShow
                            }
                            if remaining <= height { loadMoreAppsIfNeeded() }
                            endHint.update(offset: Double(offset), remaining: Double(remaining),
                                dragging: dragging, velocityY: Double(velocityY),
                                reachedLastPage: !isLoadingMoreApps && visibleAppCount >= filteredCatalog.count && filteredCatalog.count > 0)
                        })
                    }
                    .coordinateSpace(name: appListCoordinateSpace)
                    .scrollBounceBehavior(.always)
                    .overlay(alignment: .bottomTrailing) {
                        SourceListBackToTopButton(isVisible: showBackToTop, scrollToTop: {
                            scrollProxy.scrollTo(appListTopAnchor, anchor: .top)
                        }) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(style.accent)
                                .frame(width: 48, height: 48)
                                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        }
                    }
                    .onChange(of: search) { _, _ in
                        resetAppListAndScrollToTop(using: scrollProxy)
                    }
                }
            }
        }
        .onChange(of: categories) { _, values in
            if !values.contains(selectedCategory) { selectedCategory = "全部" }
        }
        .navigationTitle("Seal 官方源").navigationBarTitleDisplayMode(.inline)
        .officialSourceStyled(style, .screen)
        .toolbar(.visible, for: .navigationBar).toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await model.refresh(forceCatalogRefresh: true, showProgress: true) }
                } label: {
                    Group {
                        if model.isManualRefreshing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .officialSourceStyled(style, .navigationActionLabel)
                }
                .disabled(model.isRefreshing)
                .accessibilityLabel("刷新应用源")

                Menu {
                    Button("购买与续费", systemImage: "creditcard") { show(.plans) }
                    Button("订单与授权", systemImage: "receipt") { show(.purchases) }
                    Button("卡密兑换", systemImage: "key") { show(.redeem) }
                } label: {
                    Label("更多", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .officialSourceStyled(style, .navigationActionLabel)
                }
            }
        }
        .task { await model.restoreCachedCatalog() }
        .task { await model.restoreCatalogAccess() }
        .task(id: catalogFilterRequestID) { await rebuildFilteredCatalog() }
        .task(id: model.entitlement) { await model.checkWhenEntitlementExpires() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                await model.refreshDevice()
                await model.checkOrder(silent: true)
            }
        }
        .onDisappear {
            endHint = SourceListEndHintState()
        }
        .alert("官方源", isPresented: Binding(get: { model.message != nil && !presented }, set: { if !$0 { model.message = nil } })) {
            Button("知道了", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
        .sheet(item: $drawerRoute, onDismiss: {
            if let action = actionAfterDismiss {
                actionAfterDismiss = nil
                action()
                return
            }
            if openDeviceAfterDismiss { openDeviceAfterDismiss = false; onOpenDevice() }
        }) { route in
            style.makeDrawer(OfficialSourceDrawerContent(
                title: title(for: route.page), onClose: { presented = false },
                content: AnyView(drawerContent(for: route.page).padding(.bottom, 14).officialSourceStyled(style, .readableWidth)),
                footer: AnyView(footer(for: route.page).officialSourceStyled(style, .readableWidth)),
                heightTier: drawerHeightTier(for: route.page)
            ))
            .officialSourceStyled(style, .sheet)
            .interactiveDismissDisabled(model.isBusy)
            .alert("官方源", isPresented: Binding(get: { model.message != nil && page != .redeem }, set: { if !$0 { model.message = nil } })) {
                Button("知道了", role: .cancel) { model.message = nil }
            } message: { Text(model.message ?? "") }
        .confirmationDialog("取消此订单？", isPresented: Binding(
            get: { orderToCancel != nil }, set: { if !$0 { orderToCancel = nil } }
        ), titleVisibility: .visible) {
            if let order = orderToCancel {
                Button("取消订单", role: .destructive) {
                    isCancellingOrder = true
                    Task {
                        await model.cancelOrder(order)
                        isCancellingOrder = false
                    }
                }
            }
            Button("返回", role: .cancel) {}
        } message: {
            Text("取消后请勿继续使用原二维码付款。")
        }
        .confirmationDialog("移除此订单记录？", isPresented: Binding(
            get: { orderToDelete != nil }, set: { if !$0 { orderToDelete = nil } }
        ), titleVisibility: .visible) {
            if let order = orderToDelete {
                Button("移除记录", role: .destructive) { Task { await model.deleteOrder(order) } }
            }
            Button("返回", role: .cancel) {}
        } message: {
            Text("仅从此设备的订单历史中移除，服务端保留对账记录。已付款订单不能删除。")
        }

            .task(id: pollID(for: route.page)) {
                guard pollID(for: route.page) != nil else { return }
                var recoverPayment = true
                while !Task.isCancelled {
                    let started = ContinuousClock.now
                    await model.checkOrder(recoverPayment: recoverPayment, silent: true)
                    let current = model.currentOrder
                    recoverPayment = current?.qrcode?.isEmpty != false && current?.qrImageURL?.isEmpty != false
                    if current?.redeemed == true || current?.status == "cancelled" { return }
                    // 起点到起点约 1 秒；请求耗时计入间隔，串行执行，不堆积查单。
                    let elapsed = started.duration(to: .now)
                    let delay = max(Duration.milliseconds(100), .seconds(1) - elapsed)
                    do { try await Task.sleep(for: delay) } catch { return }
                }
            }
        }
    }

    private func drawerHeightTier(for page: Page) -> OfficialSourceDrawerHeightTier {
        switch page {
        case .redeem: .compact
        case .plans, .purchases: .standard
        case .payment: .expanded
        }
    }
    private func show(_ next: Page) {
        if next == .plans {
            Task {
                guard await model.confirmPurchaseDevice() else {
                    if model.deviceStatus == .unavailable {
                        model.message = nil
                        onOpenDevice()
                    }
                    return
                }
                planPreviewDate = Date()
                drawerRoute = DrawerRoute(page: .plans)
                await model.loadAccountDetails()
            }
            return
        }
        if next == .redeem { prepareRedemption() }
        drawerRoute = DrawerRoute(page: next)
        if next == .purchases || next == .redeem {
            Task { await model.loadAccountDetails() }
        }
    }
    private func prepareRedemption() {
        model.resetRedemptionResult()
        redemptionError = nil
        cardCode = ""
        isCardCodeFocused = false
    }
    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .medium)).foregroundStyle(style.secondaryText)
            TextField("搜索应用", text: $search).font(.body).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(style.secondaryText.opacity(0.8)) }
                    .buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 14).frame(height: 48)
        .background(style.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    private var categoryPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories, id: \.self) { category in
                    Button { selectedCategory = category } label: {
                        Text(category).font(.subheadline.weight(.medium))
                            .foregroundStyle(selectedCategory == category ? style.accent : style.secondaryText)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                            .background(selectedCategory == category ? style.accent.opacity(0.12) : style.elevatedSurface, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    @ViewBuilder private func sourceNoticeCard(_ text: String) -> some View {
        if let makeNotice = style.makeSourceNotice { makeNotice(text) }
        else {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.smooth(duration: 0.22)) {
                    isSourceNoticeExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(style.accent)
                        .frame(width: 24)
                    Text("公告")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Image(systemName: isSourceNoticeExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(style.secondaryText)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSourceNoticeExpanded ? "收起公告" : "展开公告")

            Text(text)
                .font(.subheadline)
                .foregroundStyle(style.secondaryText)
                .lineSpacing(3)
                .lineLimit(isSourceNoticeExpanded ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .officialSourceStyled(style, .card(cornerRadius: 16))
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: isSourceNoticeExpanded)
        }
    }
    @ViewBuilder private func appRow(_ catalogApp: OfficialSourceApplication) -> some View {
        let app = model.catalogAvailability(for: catalogApp)
        if let makeRow = style.makeApplicationRow {
            makeRow(app, OfficialSourceApplicationActions(
                onGet: { onGetApp(app.id) },
                onUnlock: { show(.plans) }))
        } else {
            HStack(spacing: 12) {
                AsyncImage(url: app.iconURL) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { Image(systemName: "app.fill").font(.system(size: 22)).foregroundStyle(style.secondaryText) }
                }
                .frame(width: 48, height: 48)
                .background(style.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button {
                    if app.locked { show(.plans) } else { onGetApp(app.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                        Text(app.version.isEmpty ? app.detail : "v\(app.version)")
                            .font(.subheadline).foregroundStyle(style.secondaryText).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(app.locked ? "解锁" : "获取") {
                    if app.locked { show(.plans) } else { onGetApp(app.id) }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(style.accent)
                .padding(.horizontal, 15)
                .padding(.vertical, 8)
                .background(style.accent.opacity(0.11), in: Capsule())
                .buttonStyle(.plain)
                .disabled(!app.locked && !app.downloadable)
            }
            .padding(14)
            .officialSourceStyled(style, .card(cornerRadius: 20))
        }
    }
    @ViewBuilder private func drawerContent(for page: Page) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            switch page {
            case .plans where model.deviceStatus != .recognized, .payment where model.deviceStatus != .recognized:
                deviceInfoRow
            case .plans: plans
            case .redeem: redemptionContent
            case .purchases: purchases
            case .payment: payment
            }
        }
    }
    @ViewBuilder private var redemptionContent: some View {
        if let result = model.redemptionResult {
            VStack(spacing: 20) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48)).foregroundStyle(style.successText)
                paymentInfoRow(label: "有效期至", value: redemptionExpiryText(result))
                    .padding(.horizontal, 14)
                    .background(style.surface, in: RoundedRectangle(cornerRadius: 16))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 20)
        } else {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 12) {
                    style.brandImage.resizable().scaledToFill()
                        .frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Seal 官方源").font(.headline)
                    }
                }
                VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("卡密").font(.subheadline).foregroundStyle(style.secondaryText)
                    HStack(spacing: 12) {
                        TextField("请输入卡密", text: $cardCode)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($isCardCodeFocused).submitLabel(.done)
                            .onSubmit { Task { await submitRedemption() } }
                        if cardCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, hasCopiedCardCode {
                            PasteButton(payloadType: String.self) { values in
                                switch OfficialSourceCardCodeParser.recognize(values.joined(separator: "\n")) {
                                case .found(let code):
                                    cardCode = code
                                    redemptionError = nil
                                case .notFound:
                                    model.clearCardStatus()
                                    redemptionError = "未识别到卡密，请复制完整卡密后重试。"
                                case .multiple:
                                    model.clearCardStatus()
                                    redemptionError = "检测到多个卡密，请单独复制要兑换的卡密。"
                                }
                            }
                            .labelStyle(.titleOnly)
                            .controlSize(.small)
                            .buttonBorderShape(.capsule)
                            .tint(style.accent)
                            .accessibilityLabel("粘贴卡密")
                        } else if !cardCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                cardCode = ""
                                model.clearCardStatus()
                                redemptionError = nil
                                isCardCodeFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(style.secondaryText)
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除卡密")
                        }
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 14)
                    .background(style.surface, in: RoundedRectangle(cornerRadius: 14))
                    .disabled(model.isBusy)
                    .onChange(of: cardCode) { _, _ in
                        redemptionError = nil
                        model.clearCardStatus()
                    }
                    if let status = model.cardStatus {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(status.title, systemImage: "exclamationmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.red)
                            Text(status.guidance)
                                .font(.footnote)
                                .foregroundStyle(style.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(style.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityIdentifier("officialSourceCardStatus")
                    } else if let redemptionError {
                        Text(redemptionError).font(.subheadline).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("officialSourceRedemptionError")
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("当前设备").font(.footnote).foregroundStyle(style.secondaryText).fixedSize()
                    Spacer(minLength: 0)
                    if let identifier = model.deviceIdentifier {
                        Text(identifier)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(style.secondaryText)
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .textSelection(.enabled)
                            .modifier(OfficialBackgroundPrivacy())
                    } else if model.deviceStatus == .unavailable {
                        Button("绑定设备") { openDeviceAfterDismiss = true; presented = false }
                            .font(.footnote)
                    } else {
                        Text("正在识别").font(.footnote).foregroundStyle(style.secondaryText)
                    }
                }
                }
            }
            .onAppear(perform: refreshCardPasteAvailability)
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                refreshCardPasteAvailability()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshCardPasteAvailability() }
            }
        }
    }
    private func refreshCardPasteAvailability() {
        guard scenePhase == .active else { return }
        let pasteboard = UIPasteboard.general
        let revision = pasteboard.changeCount
        guard checkedCardPasteboardChange != revision else { return }
        checkedCardPasteboardChange = revision
        hasCopiedCardCode = false
        guard pasteboard.hasStrings, let strings = pasteboard.strings else { return }
        if case .found = OfficialSourceCardCodeParser.recognize(strings.joined(separator: "\n")) {
            hasCopiedCardCode = true
        }
    }

    private func redemptionExpiryText(_ result: OfficialSourceRedemption) -> String {
        guard let expires = result.expires else { return "暂无法查询有效期" }
        return expires == 0 ? "永久" : dateText(expires, format: "yyyy-MM-dd HH:mm:ss")
    }
    private var canRedeem: Bool {
        !model.isBusy && !model.isRefreshing && model.deviceStatus == .recognized
            && !cardCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private func submitRedemption() async {
        guard canRedeem else { return }
        isCardCodeFocused = false
        redemptionError = nil
        model.clearCardStatus()
        let success = await model.redeem(cardCode)
        if success {
            cardCode = ""
        } else if model.cardStatus == nil {
            redemptionError = model.message ?? "兑换未完成，请重试。"
        }
        // 手动兑换的失败展示在输入框下方，不再叠加错误弹窗。
        model.message = nil
    }
    private var plans: some View {
        VStack(alignment: .leading, spacing: 14) {
            sourceHeader
            planCards
            planInfoCard
        }
    }
    private var sourceHeader: some View {
        HStack(spacing: 12) {
            style.brandImage
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("Seal 官方源").font(.headline)
                Text("套餐有效期内可获取源内应用").font(.subheadline).foregroundStyle(style.secondaryText)
            }
            Spacer(minLength: 0)
        }
    }
    @ViewBuilder private var planCards: some View {
        let plans = model.configuration?.plans ?? []
        if plans.isEmpty {
            Text(model.isRefreshing ? "正在读取套餐…" : "暂时没有可购买套餐")
                .font(.subheadline)
                .foregroundStyle(style.secondaryText)
        } else {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                               count: min(max(plans.count, 1), 3)),
                spacing: 10
            ) {
                ForEach(plans) { plan in
                    planCard(plan)
                }
            }
        }
    }
    private func planCard(_ plan: OfficialSourcePlan) -> some View {
        let selected = model.selectedPlanID == plan.id
        return Button {
            planPreviewDate = Date()
            model.selectedPlanID = plan.id
        } label: {
            VStack(spacing: 6) {
                Text(planTitle(plan))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(plan.displayPrice)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(selected ? style.accent : .primary)
            .background(style.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? style.accent : style.hairline, lineWidth: selected ? 1.5 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
    private var planInfoCard: some View {
        VStack(spacing: 0) {
            deviceInfoRow
            infoRow(label: isRenewing ? "续费套餐" : "所选套餐", value: model.selectedPlan.map { planTitle($0) } ?? "—")
            infoRow(label: isRenewing ? "续费周期" : "套餐周期", value: model.selectedPlan?.duration ?? "—")
            infoRow(label: isRenewing ? "续费后有效期至" : "开通后有效期至", value: planExpiryPreviewText)
            paymentMethodRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .background(style.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(style.hairline, lineWidth: 1)
        }
    }
    @ViewBuilder private var deviceInfoRow: some View {
        if model.deviceStatus == .unavailable {
            Button {
                openDeviceAfterDismiss = true
                presented = false
            } label: {
                infoRow(label: "当前设备", value: model.deviceStatus.title, valueColor: style.secondaryText)
            }
            .buttonStyle(.plain)
        } else if let identifier = model.deviceIdentifier, !identifier.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("当前设备").font(.subheadline).foregroundStyle(style.secondaryText)
                Spacer(minLength: 8)
                Text(identifier)
                            .font(.system(.subheadline, design: .monospaced))
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                            .textSelection(.enabled)
                            .modifier(OfficialBackgroundPrivacy())
                    .layoutPriority(1)
            }
            .padding(.vertical, 11)
        } else {
            infoRow(label: "当前设备", value: model.deviceStatus.title)
        }
    }
    private func infoRow(label: String, value: String, valueColor: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.subheadline).foregroundStyle(style.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(valueColor ?? .primary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .layoutPriority(1)
        }
        .padding(.vertical, 11)
    }
    private var paymentMethodRow: some View {
        HStack(spacing: 12) {
            Text("支付方式").font(.subheadline).foregroundStyle(style.secondaryText)
            Spacer(minLength: 8)
            if let methods = model.configuration?.paymentMethods, methods.isEmpty == false {
                HStack(spacing: 6) {
                    ForEach(methods.sorted { ($0.type == "wxpay" ? 0 : 1) < ($1.type == "wxpay" ? 0 : 1) }) { method in
                        let selected = model.selectedMethod == method.type
                        Button {
                            model.selectedMethod = method.type
                        } label: {
                            Text(method.type == "wxpay" ? "微信" : method.name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(selected ? style.accent : style.secondaryText)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(selected ? style.accent.opacity(0.12) : style.elevatedSurface,
                                            in: Capsule())
                                .overlay {
                                    Capsule().stroke(selected ? style.accent : style.hairline, lineWidth: 1)
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                Text("—").font(.subheadline.weight(.medium)).foregroundStyle(style.secondaryText)
            }
        }
        .padding(.vertical, 9)
    }
    private var isPermanentAccess: Bool {
        model.entitlement?.active == true && model.entitlement?.expires == 0
    }
    private var isRenewing: Bool { model.entitlement?.active == true && !isPermanentAccess }
    private var isEntitlementActive: Bool { model.entitlement?.active == true && !hasExpiredAccess }
    private var entitlementStatusText: String {
        guard model.entitlement != nil else { return "未开通" }
        if isPermanentAccess { return "永久" }
        if hasExpiredAccess { return "已过期" }
        return isEntitlementActive ? "已开通" : "未开通"
    }
    private var entitlementStatusColor: Color {
        if isPermanentAccess { return style.successText }
        if hasExpiredAccess { return style.warningText }
        return isEntitlementActive ? style.successText : style.secondaryText
    }
    private var hasExpiredAccess: Bool {
        guard let expires = model.entitlement?.expires, expires > 0 else { return false }
        return Double(expires) <= Date().timeIntervalSince1970
    }
    private func planTitle(_ plan: OfficialSourcePlan) -> String {
        switch plan.days {
        case 30: return "月度"
        case 90: return "季度"
        case 365: return "年度"
        default: return plan.name
        }
    }
    private enum OrderState: Equatable {
        case pending, paid, redeemed, expired, cancelled
    }
    private var pendingOrders: [OfficialSourceOrder] {
        model.orders
            .filter { $0.removedFromHistory != true && (orderState($0) == .pending || orderState($0) == .paid) }
            .sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
    }
    private var visiblePendingOrders: [OfficialSourceOrder] {
        showAllPendingOrders ? pendingOrders : Array(pendingOrders.prefix(2))
    }
    /// 历史订单：一次性清空时间点之前的记录不再展示，之后新产生的订单正常保留。
    private var historyOrders: [OfficialSourceOrder] {
        model.orders
            .filter { order in
                guard order.removedFromHistory != true,
                      orderState(order) == .redeemed || orderState(order) == .expired || orderState(order) == .cancelled else {
                    return false
                }
                if let clearedBefore = model.historyClearedBefore,
                   (order.createdAt ?? 0) <= clearedBefore {
                    return false
                }
                return true
            }
            .sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
    }
    private var purchases: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 16) {
                entitlementCard(now: context.date)
                pendingSection(now: context.date)
                historySection
            }
        }

    }
    private func entitlementCard(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                style.brandImage.resizable().scaledToFit()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Seal 官方源").font(.headline)
                        Spacer(minLength: 8)
                        Text(entitlementStatusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(entitlementStatusColor)
                    }
                    if let expires = model.entitlement?.expires, expires > 0,
                       isEntitlementActive || hasExpiredAccess {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entitlementExpiryText).font(.subheadline)
                                .foregroundStyle(style.secondaryText).monospacedDigit()
                            Spacer(minLength: 8)
                            Text(entitlementRemainingText(now: now)).font(.subheadline.weight(.medium))
                                .foregroundStyle(hasExpiredAccess ? style.secondaryText : style.accent)
                                .monospacedDigit()
                        }
                    }
                }
            }
            if model.isEntitlementStale {
                Text("状态更新失败，显示上次确认结果")
                    .font(.caption)
                    .foregroundStyle(style.warningText)
                    .accessibilityIdentifier("officialSourceEntitlementStale")
            }
            if model.deviceStatus == .unavailable {
                Button("绑定设备") {
                    openDeviceAfterDismiss = true
                    presented = false
                }
                .font(.footnote.weight(.medium)).buttonStyle(.plain).foregroundStyle(style.accent)
            }
        }
        .padding(14)
        .officialSourceStyled(style, .card(cornerRadius: 16))
    }
    @ViewBuilder private func pendingSection(now: Date) -> some View {
        if !pendingOrders.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("待处理订单").font(.subheadline.weight(.semibold))
                    Text("\(pendingOrders.count)").font(.footnote).foregroundStyle(style.secondaryText)
                    Spacer(minLength: 8)
                    Button {
                        Task { await model.refreshPendingOrders() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.footnote.weight(.medium)).foregroundStyle(style.accent)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("刷新订单").buttonStyle(.plain)
                    .disabled(model.isBusy || model.isRefreshing)
                }
                VStack(spacing: 10) {
                    ForEach(visiblePendingOrders) { order in
                        pendingOrderCard(order, now: now)
                    }
                }
                if pendingOrders.count > 2 {
                    Button(showAllPendingOrders ? "收起" : "查看其余 \(pendingOrders.count - 2) 笔待处理") {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                            showAllPendingOrders.toggle()
                        }
                    }
                    .font(.footnote.weight(.medium)).buttonStyle(.plain)
                    .foregroundStyle(style.accent).frame(maxWidth: .infinity)
                }
            }
        }
    }
    @ViewBuilder private var historySection: some View {
        if historyOrders.isEmpty == false {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isHistoryExpanded.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Text("历史订单").font(.subheadline.weight(.semibold))
                            Text("\(historyOrders.count)")
                                .font(.subheadline)
                                .foregroundStyle(style.secondaryText)
                            Spacer(minLength: 8)
                            Image(systemName: isHistoryExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(style.secondaryText)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                }
                .frame(minHeight: 44)
                if isHistoryExpanded {
                    VStack(spacing: 10) {
                        ForEach(historyOrders) { order in
                            historyOrderCard(order)
                        }
                    }
                }
            }
        }
    }
    private func pendingOrderCard(_ order: OfficialSourceOrder, now: Date) -> some View {
        let state = orderState(order, now: now)
        return VStack(alignment: .leading, spacing: 5) {
            orderHeading(order, state: state)
            if state == .pending, let remaining = remainingText(order, now: now) {
                Text(remaining).font(.caption).monospacedDigit().foregroundStyle(style.secondaryText)
            }
            HStack(spacing: 8) {
                orderDetailsToggle(order)
                Spacer(minLength: 8)
                Button(state == .paid ? "查询并兑换" : "继续支付") {
                    continueOrder(order, state: state)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(style.accent, in: Capsule())
                .frame(minHeight: 44)
                .buttonStyle(.plain)
            }
            if expandedOrderIDs.contains(order.id) {
                orderDetails(order, state: state).transition(.opacity)
            }
        }
        .padding(14)
        .officialSourceStyled(style, .card(cornerRadius: 16))
    }
    private func historyOrderCard(_ order: OfficialSourceOrder) -> some View {
        let state = orderState(order)
        return VStack(alignment: .leading, spacing: 5) {
            orderHeading(order, state: state)
            orderDetailsToggle(order)
            if expandedOrderIDs.contains(order.id) {
                orderDetails(order, state: state).transition(.opacity)
            }
        }
        .padding(14)
        .officialSourceStyled(style, .card(cornerRadius: 16))
    }
    private func orderHeading(_ order: OfficialSourceOrder, state: OrderState) -> some View {
        let status = orderStatus(state)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(Text(orderPlanLabel(order))) · \(Text(status.title).foregroundStyle(status.color))")
                .font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.85)
                .layoutPriority(1)
            Spacer(minLength: 8)
            Text(orderAmount(order)).font(.subheadline.weight(.semibold)).monospacedDigit().fixedSize()
        }
    }
    private func orderDetailsToggle(_ order: OfficialSourceOrder) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                if expandedOrderIDs.contains(order.id) { expandedOrderIDs.remove(order.id) }
                else {
                    expandedOrderIDs.insert(order.id)
                    Task { await model.refreshOrderDetails(order) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text("订单详情")
                Image(systemName: expandedOrderIDs.contains(order.id) ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .medium))
            }
            .font(.footnote).foregroundStyle(style.secondaryText).frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expandedOrderIDs.contains(order.id) ? "已展开" : "已收起")
    }
    private func orderDetails(_ order: OfficialSourceOrder, state: OrderState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(style.hairline)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("订单号").font(.caption).foregroundStyle(style.secondaryText).fixedSize()
                Spacer(minLength: 8)
                Text(order.order).font(.caption.monospaced()).lineLimit(1)
                    .minimumScaleFactor(0.8).layoutPriority(1)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                    .contextMenu {
                        Button("复制订单号", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = order.order
                        }
                    }
                    .accessibilityAction(named: "复制订单号") {
                        UIPasteboard.general.string = order.order
                    }
            }
            .padding(.vertical, 5)
            orderDetailInfoRow(label: "支付方式", value: paymentMethodName(order))
            orderDetailInfoRow(label: "创建时间", value: orderCreatedText(order))
            if state == .redeemed {
                orderDetailInfoRow(label: "兑换时间", value: order.redeemedAt.map { dateText($0, format: "yyyy-MM-dd HH:mm:ss") } ?? "未记录")
            }
            if state == .pending, let expiry = orderExpiryTimestamp(order) {
                orderDetailInfoRow(label: "有效期至", value: dateText(expiry, format: "yyyy-MM-dd HH:mm:ss"))
            }
            if state == .pending {
                Button("取消订单", role: .destructive) { orderToCancel = order }
                    .font(.footnote).frame(minHeight: 44).buttonStyle(.plain)
            } else if state == .expired || state == .cancelled {
                Button("移除记录", role: .destructive) { orderToDelete = order }
                    .font(.footnote).frame(minHeight: 44).buttonStyle(.plain)
                    .disabled(model.isBusy || model.isRefreshing)
            }
        }
    }
    private func orderDetailInfoRow(label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label).foregroundStyle(style.secondaryText).fixedSize()
                Spacer(minLength: 8)
                Text(value).monospacedDigit().fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(style.secondaryText)
                Text(value).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.footnote)
        .padding(.vertical, 5)
    }
    private func orderStatusChip(_ state: OrderState) -> some View {
        let status = orderStatus(state)
        return Text(status.title)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(status.color.opacity(0.12), in: Capsule())
    }
    private func orderStatus(_ state: OrderState) -> (title: String, color: Color) {
        switch state {
        case .pending: return ("待支付", style.warningText)
        case .paid: return ("待兑换", style.successText)
        case .redeemed: return ("已兑换", style.successText)
        case .expired: return ("已超时", style.secondaryText)
        case .cancelled: return ("已取消", style.secondaryText)
        }
    }
    private func orderState(_ order: OfficialSourceOrder, now: Date = Date()) -> OrderState {
        if order.redeemed == true { return .redeemed }
        if order.status == "paid" { return .paid }
        if order.status == "cancelled" { return .cancelled }
        if isOrderExpired(order, now: now) { return .expired }
        return .pending
    }
    private func isOrderExpired(_ order: OfficialSourceOrder, now: Date) -> Bool {
        guard let expires = orderExpiryTimestamp(order) else { return false }
        return now.timeIntervalSince1970 >= Double(expires)
    }
    /// 旧订单可能没有 expiresAt；按创建时间加 5 分钟支付窗口兜底。
    private func orderExpiryTimestamp(_ order: OfficialSourceOrder) -> Int? {
        if let expires = order.expiresAt, expires > 0 { return expires }
        if let created = order.createdAt, created > 0 { return created + 300 }
        return nil
    }
    private func remainingText(_ order: OfficialSourceOrder, now: Date) -> String? {
        guard let expires = orderExpiryTimestamp(order) else { return nil }
        let remaining = Double(expires) - now.timeIntervalSince1970
        guard remaining > 0 else { return "已超时" }
        let totalSeconds = Int(remaining)
        return String(format: "剩余 %02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
    private func orderMeta(_ order: OfficialSourceOrder) -> String {
        let planLabel = orderPlanLabel(order)
        let method: String
        switch order.type {
        case "wxpay": method = "微信支付"
        case "alipay": method = "支付宝"
        default: method = "—"
        }
        return "\(planLabel) · \(method)"
    }
    private func orderPlanLabel(_ order: OfficialSourceOrder) -> String {
        if let days = order.days {
            if days == 0 {
                return "永久"
            } else if let plan = model.configuration?.plans.first(where: { $0.days == days }) {
                return "\(planTitle(plan)) · \(plan.duration)"
            }
            if let title = [30: "月度", 90: "季度", 365: "年度"][days] { return "\(title) · \(days) 天" }
            return "\(days) 天"
        }
        return "套餐"
    }
    private func paymentAccessLabel(_ order: OfficialSourceOrder) -> String {
        if order.days == 0 { return "套餐：永久 · 可获取源内应用" }
        if order.days == nil { return "官方源套餐 · 有效期内可获取源内应用" }
        return "套餐：\(orderPlanLabel(order)) · 有效期内可获取源内应用"
    }
    private func continueOrder(_ order: OfficialSourceOrder, state: OrderState) {
        Task {
            guard await model.confirmPurchaseDevice(), presented else { return }
            model.selectOrder(order)
            self.page = .payment
            if state == .paid { await model.checkOrder() }
        }
    }
    private var deviceStatusText: String {
        switch model.deviceStatus {
        case .checking: return "正在识别设备"
        case .recognized: return "已识别当前设备"
        case .unavailable: return "设备信息待确认"
        }
    }
    private var deviceStatusColor: Color {
        model.deviceStatus == .recognized ? style.successText : style.secondaryText
    }
    private func entitlementRemainingText(now: Date) -> String {
        guard let expires = model.entitlement?.expires, expires > 0 else { return "—" }
        let remaining = Double(expires) - now.timeIntervalSince1970
        guard remaining > 0 else { return "剩余 0 天" }
        if remaining < 86400 { return "剩余 \(max(1, Int(ceil(remaining / 3600)))) 小时" }
        return "剩余 \(Int(ceil(remaining / 86400))) 天"
    }
    private var planExpiryPreviewText: String {
        guard let plan = model.selectedPlan else { return "—" }
        guard let expiry = plan.previewExpiry(entitlement: model.entitlement,
                                              now: Int(planPreviewDate.timeIntervalSince1970)) else { return "永久" }
        return "预计 " + dateText(expiry, format: "yyyy-MM-dd HH:mm:ss")
    }
    private var entitlementExpiryText: String {
        guard let access = model.entitlement else { return "暂无法查询授权" }
        if access.active && access.expires == 0 { return "永久" }
        guard let expires = access.expires, expires > 0 else { return access.active ? "未记录" : "未开通" }
        return dateText(expires, format: "yyyy-MM-dd HH:mm:ss")
    }
    private func orderCreatedText(_ order: OfficialSourceOrder) -> String {
        guard let created = order.createdAt, created > 0 else { return "—" }
        return dateText(created, format: "yyyy-MM-dd HH:mm:ss")
    }
    private func dateText(_ timestamp: Int, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = format
        return formatter.string(from: Date(timeIntervalSince1970: Double(timestamp)))
    }
    @ViewBuilder private var payment: some View {
        if let order = model.currentOrder {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                paymentContent(order, now: context.date)
            }
        } else {
            Text("请先选择套餐创建订单")
        }
    }

    @ViewBuilder private func paymentContent(_ order: OfficialSourceOrder, now: Date) -> some View {
        let state = orderState(order, now: now)
        VStack(spacing: 16) {
            if state == .redeemed {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48)).foregroundStyle(style.successText)
                Text(order.isRenewal == true ? "有效期已延长" : "已开通 Seal 官方源")
                    .font(.title3.weight(.semibold))
                VStack(spacing: 0) {
                    paymentInfoRow(label: "套餐", value: paymentPlanText(order))
                    Divider().overlay(style.hairline)
                    paymentInfoRow(label: "有效期至", value: entitlementExpiryText)
                    Divider().overlay(style.hairline)
                    paymentInfoRow(label: "兑换时间", value: order.redeemedAt.map { dateText($0, format: "yyyy-MM-dd HH:mm:ss") } ?? "未记录")
                }
                .padding(.horizontal, 14)
                .background(style.surface, in: RoundedRectangle(cornerRadius: 16))
            } else {
                HStack(spacing: 12) {
                    style.brandImage.resizable().scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Seal 官方源").font(.headline)
                        Text(paymentPlanText(order)).font(.subheadline).foregroundStyle(style.secondaryText)
                    }
                    Spacer()
                    Menu {
                        Button("查看全部订单", systemImage: "list.bullet") { self.page = .purchases }
                        if state == .pending {
                            Button("取消订单", systemImage: "xmark.circle", role: .destructive) { orderToCancel = order }
                            Button("刷新支付信息", systemImage: "arrow.clockwise") {
                                Task { await model.retryPayment() }
                            }.disabled(model.isBusy)
                        }
                    } label: {
                        Image(systemName: "ellipsis").font(.title3)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.tint(style.accent).accessibilityLabel("订单操作")
                }
                VStack(spacing: 8) {
                    if state != .pending { orderStatusChip(state) }
                    Text(orderAmount(order))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    if let amount = order.paymentDisplayAmount,
                       let discount = OfficialSourceMoney.discount(original: order.price, payable: amount),
                       let price = order.price {
                        HStack(spacing: 8) {
                            Text("原价 \(OfficialSourceMoney.currency(price))")
                                .strikethrough().foregroundStyle(style.secondaryText)
                            Text("优惠 \(discount)").foregroundStyle(style.successText)
                        }.font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                if state == .pending {
                    if order.paymentDisplayAmount != nil {
                        paymentCodeArea(order, now: now)
                    } else {
                        Button(model.isBusy ? "正在获取付款金额" : "重新获取付款金额") {
                            Task { await model.retryPayment() }
                        }
                        .font(.subheadline).tint(style.accent).disabled(model.isBusy)
                    }
                } else if state == .paid {
                    Text("付款成功，正在兑换至当前设备")
                        .font(.headline).foregroundStyle(style.successText)
                } else if state == .cancelled {
                    Text("订单已取消").font(.headline).foregroundStyle(style.secondaryText)
                } else if state == .expired {
                    Text("订单已超时").font(.headline).foregroundStyle(style.warningText)
                }
                DisclosureGroup("订单详情", isExpanded: Binding(
                    get: { paymentDetailsExpanded },
                    set: { expanded in
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                            paymentDetailsExpanded = expanded
                        }
                    }
                )) {
                    VStack(spacing: 0) {
                        paymentInfoRow(label: "订单号", value: order.order, monospaced: true)
                        Divider().overlay(style.hairline)
                        paymentInfoRow(label: "支付方式", value: paymentMethodName(order))
                        Divider().overlay(style.hairline)
                        paymentInfoRow(label: "创建时间", value: order.createdAt.map { dateText($0, format: "yyyy-MM-dd HH:mm:ss") } ?? "—")
                        Divider().overlay(style.hairline)
                        paymentInfoRow(label: "订单有效期", value: orderExpiryTimestamp(order).map { dateText($0, format: "yyyy-MM-dd HH:mm:ss") } ?? "—")
                    }
                }
                .font(.subheadline).tint(style.accent).padding(14)
                .background(style.surface, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .onChange(of: order.id) { _, _ in paymentDetailsExpanded = false }
    }

    private func paymentPlanText(_ order: OfficialSourceOrder) -> String {
        guard let days = order.days else { return "官方源套餐" }
        if let plan = model.configuration?.plans.first(where: { $0.days == days }) {
            return "\(planTitle(plan)) · \(plan.duration)"
        }
        return days == 0 ? "永久" : "\(days) 天"
    }

    private func paymentInfoRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.subheadline).foregroundStyle(style.secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .font(monospaced ? .system(size: 14, weight: .regular, design: .monospaced) : .subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder private func paymentCodeArea(_ order: OfficialSourceOrder, now: Date) -> some View {
        VStack(spacing: 12) {
            if let imageURL = qrImageURL(order) {
                AsyncImage(url: imageURL) { phase in
                    if let image = phase.image { paymentQRCode(image, order: order, now: now) }
                    else if phase.error != nil { qrRetryView }
                    else { ProgressView("正在加载二维码").frame(maxWidth: 208).frame(minHeight: 100) }
                }
            } else if let payload = order.qrcode, !payload.isEmpty, let image = qrImage(payload) {
                paymentQRCode(Image(uiImage: image), order: order, now: now)
            } else if appPaymentURL(order) == nil {
                qrRetryView
            }
            if let url = appPaymentURL(order) {
                Button(paymentOpenTitle(for: url)) {
                    openURL(url) { accepted in
                        if !accepted { model.message = "暂时无法打开支付应用，请保存二维码后扫码付款。" }
                    }
                }
                .officialSourceStyled(style, .primaryAction)
            }
        }
    }

    private func paymentQRCode(_ image: Image, order: OfficialSourceOrder, now: Date) -> some View {
        VStack(spacing: 12) {
            image.interpolation(.none).resizable().scaledToFit()
                .frame(maxWidth: 184, maxHeight: 184).padding(12)
                .background(.white, in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).stroke(style.hairline, lineWidth: 1) }
                .contextMenu {
                    ShareLink(item: image, preview: SharePreview("支付二维码")) {
                        Label("保存或分享二维码", systemImage: "square.and.arrow.up")
                    }
                }
            Text("扫码输入 \(orderAmount(order))")
                .font(.subheadline.weight(.medium)).monospacedDigit()
            Text(remainingText(order, now: now) ?? "待支付")
                .font(.footnote).monospacedDigit()
                .foregroundStyle((orderExpiryTimestamp(order).map { Double($0) - now.timeIntervalSince1970 <= 60 } ?? false) ? style.warningText : style.secondaryText)
        }
    }

    private var qrRetryView: some View {
        VStack(spacing: 10) {
            Image(systemName: "qrcode").font(.system(size: 38)).foregroundStyle(.secondary)
            Text("二维码加载失败").font(.footnote).foregroundStyle(style.secondaryText)
            Button("重新获取二维码") { Task { await model.retryPayment() } }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(style.accent)
                .buttonStyle(.plain)
                .disabled(model.isBusy)
        }
    }
    @ViewBuilder private func footer(for page: Page) -> some View {
        VStack(spacing: 8) {
            switch page {
            case .plans where model.deviceStatus != .recognized, .payment where model.deviceStatus != .recognized:
                Button("绑定设备") { openDeviceAfterDismiss = true; presented = false }
                    .officialSourceStyled(style, .primaryAction)
            case .plans:
                if isPermanentAccess {
                    permanentAccessStatus
                } else if let pending = model.payableOrder {
                    Button(pending.paymentDisplayAmount == nil ? "继续支付" : "继续支付 \(orderAmount(pending))") {
                        continueOrder(pending, state: orderState(pending))
                    }.officialSourceStyled(style, .primaryAction)
                } else {
                    Button(model.isBusy ? (isRenewing ? "正在创建续费订单" : "正在创建订单") : plansBuyTitle) {
                        Task {
                            let previous = model.currentOrder?.id
                            let success = await model.purchase()
                            if let order = model.currentOrder, success || order.id != previous {
                                paymentDetailsExpanded = false
                                self.page = .payment
                            }
                        }
                    }.officialSourceStyled(style, .primaryAction).disabled(!model.canPurchase || isPermanentAccess)
                }
            case .redeem:
                if model.redemptionResult != nil {
                    Button("完成") { self.page = .purchases }
                        .officialSourceStyled(style, .primaryAction)
                } else {
                    Button(model.isBusy ? "正在兑换" : "兑换") { Task { await submitRedemption() } }
                        .officialSourceStyled(style, .primaryAction).disabled(!canRedeem)
                }
            case .payment:
                if model.currentOrder?.redeemed == true {
                    Button("浏览应用") { presented = false }
                        .officialSourceStyled(style, .primaryAction)
                } else if let order = model.currentOrder, (orderState(order) == .expired || orderState(order) == .cancelled) {
                    Button("重新下单") {
                        model.clearCurrentOrder()
                        show(.plans)
                    }.officialSourceStyled(style, .primaryAction)
                } else {
                    Button {
                        guard !model.isBusy else { return }
                        Task { await model.checkOrder() }
                    } label: {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                                .frame(width: 16, height: 16)
                                .accessibilityHidden(true)
                            Text("正在查询")
                        }
                    }
                    .officialSourceStyled(style, .primaryAction)
                    // 自动轮询间隔仍保持同一标签和可用样式，避免每秒变灰、变字。
                    .allowsHitTesting(!model.isBusy)
                    .accessibilityLabel("正在查询付款结果")
                }
            case .purchases:
                if isPermanentAccess {
                    permanentAccessStatus
                } else {
                    Button(isRenewing ? "续费官方源" : (hasExpiredAccess ? "重新开通" : "开通官方源")) { show(.plans) }
                        .officialSourceStyled(style, .primaryAction)
                }
            }
        }
    }
    private var permanentAccessStatus: some View {
        Label("官方源已永久开通", systemImage: "checkmark.circle.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(style.successText)
            .frame(maxWidth: .infinity, minHeight: 52)
    }
    private var plansBuyTitle: String {
        if isPermanentAccess { return "已永久开通" }
        guard let configuration = model.configuration else {
            return model.isRefreshing ? "正在读取套餐" : "暂无可购套餐"
        }
        guard configuration.enabled else { return "暂未开放购买" }
        guard configuration.plans.isEmpty == false else { return "暂无可购套餐" }
        guard model.deviceStatus == .recognized else { return "请先绑定设备或完成配对" }
        guard let plan = model.selectedPlan else { return "请选择套餐" }
        guard configuration.paymentMethods.contains(where: { $0.type == model.selectedMethod }) else {
            return "请选择支付方式"
        }
        return "\(isRenewing ? "续费" : (hasExpiredAccess ? "重新开通" : "支付")) \(OfficialSourceMoney.currency(plan.price))"
    }

    /// 不将套餐售价、提交金额或估算范围当作用户应填金额。
    private func orderAmount(_ order: OfficialSourceOrder) -> String {
        guard let amount = order.paymentDisplayAmount else { return "金额待确认" }
        return OfficialSourceMoney.currency(amount)
    }
    private func paymentMethodName(_ order: OfficialSourceOrder) -> String {
        switch order.type {
        case "wxpay": "微信支付"
        case "alipay": "支付宝"
        default: "支付方式"
        }
    }
    private func paymentOpenTitle(for url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "alipay", "alipays": "打开支付宝"
        default: "打开支付应用"
        }
    }
    /// 微信仅显示二维码，不再提供唤起按钮；支付宝仍允许手动打开。
    private func appPaymentURL(_ order: OfficialSourceOrder) -> URL? {
        guard let value = order.urlscheme, let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["alipays", "alipay"].contains(scheme),
              url.user == nil, url.password == nil else { return nil }
        return url
    }
    /// 网关直接返回二维码图片地址时使用；仅接受 http(s) 图片。
    private func qrImageURL(_ order: OfficialSourceOrder) -> URL? {
        guard let value = order.qrImageURL, let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.user == nil, url.password == nil else { return nil }
        return url
    }
    private func qrImage(_ payload: String) -> UIImage? {
        guard payload.utf8.count <= 8192 else { return nil }
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(payload.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output.transformed(by: CGAffineTransform(scaleX: 6, y: 6)),
                                                from: output.extent.applying(CGAffineTransform(scaleX: 6, y: 6))) else { return nil }
        return UIImage(cgImage: cg)
    }
    private func loadMoreAppsIfNeeded() {
        guard isLoadingMoreApps == false else { return }
        let items = filteredCatalog
        let startIndex = min(visibleAppCount, items.count)
        guard startIndex < items.count else { return }

        let endIndex = min(startIndex + appListPageSize, items.count)
        let nextPage = Array(items[startIndex..<endIndex])
        var delays: [String: Double] = [:]
        for (index, app) in nextPage.enumerated() {
            delays[app.id] = Double(index) * 0.05
        }

        let generation = UUID()
        appListLoadGeneration = generation
        isLoadingMoreApps = true
        let animationDuration = 0.45 + Double(max(0, nextPage.count - 1)) * 0.05
        Task { @MainActor in
            // Yield once so the bottom indicator can render before the next page appears.
            await Task.yield()
            guard appListLoadGeneration == generation else { return }
            insertionDelayByAppID = delays
            visibleAppCount = endIndex

            try? await Task.sleep(nanoseconds: UInt64(animationDuration * 1_000_000_000))
            guard appListLoadGeneration == generation else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                isLoadingMoreApps = false
            }
            insertionDelayByAppID = [:]
        }
    }

    private func resetAppList() {
        endHint = SourceListEndHintState()
        appListLoadGeneration = UUID()
        isLoadingMoreApps = false
        insertionDelayByAppID = [:]
        visibleAppCount = appListPageSize
    }

    private func resetAppListAndScrollToTop(using scrollProxy: ScrollViewProxy) {
        resetAppList()
        withAnimation(.smooth(duration: 0.32)) {
            scrollProxy.scrollTo(appListTopAnchor, anchor: .top)
        }
    }
}
#endif
