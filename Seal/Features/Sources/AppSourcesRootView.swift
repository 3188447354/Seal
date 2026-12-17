import SwiftUI
import SealOfficialSource
import SafariServices
import WebKit
import UIKit

private enum AppSourceDestination: Hashable {
    case official
    case source(UUID)
    case application(UUID, AppSourceApp)
}

private struct CrossSourceSearchResult: Identifiable, Sendable {
    let id: String
    let sourceID: UUID
    let sourceName: String
    let icon: URL?
    let app: AppSourceApp
}

private enum AppSourcePresentation: Identifiable {
    case details(AppSourceApp, version: AppSourceVersion?)
    case unlock(AppSourceApp?)
    case news(AppSourceNewsItem)

    var id: String {
        switch self {
        case .details(let app, _): "details-\(app.id)"
        case .unlock(let app): "unlock-\(app?.id ?? "source")"
        case .news(let item): "news-\(item.id)"
        }
    }
}

extension AppSourcesViewModel {
    /// The catalog, product sheet and redirects from retrying an actual download all use this handoff.
    func openSourceDestination(_ item: AppSourceDownloadStatus, onFailure: @escaping @MainActor (String) -> Void) {
        guard UIApplication.shared.applicationState == .active, let action = item.externalAction else { return }
        switch action {
        case .website:
            Task { @MainActor in
                for url in action.browserDestinations {
                    guard UIApplication.shared.applicationState == .active else { return }
                    if await UIApplication.shared.open(url) { return }
                }
                onFailure("无法打开链接，请稍后重试。")
            }
        case .miniProgram(let url):
            let token = recordExternalDownloadOpened(app: item.app, version: item.version, source: item.source)
            UIApplication.shared.open(url) { accepted in
                guard !accepted else { return }
                self.cancelExternalDownloadReturn(token)
                onFailure("无法打开来源链接。请确认已安装对应应用。")
            }
        }
    }
}

struct AppSourcesRootView: View, Equatable {
    nonisolated let stableIdentity: ObjectIdentifier
    private nonisolated let showsAppCollection: Bool
    // The source list does not render AppsViewModel state. Observing the whole
    // object made every signing-stage / app-list publication invalidate this
    // tab, even while the source catalog itself had not changed.
    let appsViewModel: AppsViewModel
    let onShowPendingApps: () -> Void

    private let installChannel: (any InstallChannel)?
    private let onOpenDevice: () -> Void
    @ObservedObject private var viewModel: AppSourcesViewModel
    @State private var isAddSourcePresented = false
    @State private var showsDownloadCenter = false
    @State private var showPendingAfterDownloads = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var sourceSearchText = ""
    @State private var crossSourceResults: [CrossSourceSearchResult] = []
    @State private var sourceSearchIndexes: [UUID: AppSourceSearchIndex] = [:]
    @State private var displayedCrossSourceSearch = ""
    @ScaledMetric(relativeTo: .body) private var sourceSearchHeight: CGFloat = 46
    @ScaledMetric(relativeTo: .body) private var sourceSearchRowHeight: CGFloat = 35
    @State private var operationError: String?
    @State private var isRefreshingOfficialSource = false
    @State private var isRefreshingSourceList = false
    @State private var sourceListRefreshFailed = false
    @Binding var hidesTabBar: Bool
    @Binding private var incomingSourceAddresses: String?
    @State private var sourceAddressPrefill = ""
    @Environment(\.horizontalSizeClass) private var sourceSizeClass
    @State private var selectedSource: AppSourceDestination?
    @State private var sourceColumn: NavigationSplitViewColumn = .sidebar
    @ScaledMetric(relativeTo: .largeTitle) private var sealTitleSize = 34

    nonisolated static func == (lhs: AppSourcesRootView, rhs: AppSourcesRootView) -> Bool {
        // Parent tab selection and signing progress do not change the source screen's model.
        // Catalog updates are observed by this tab.
        lhs.stableIdentity == rhs.stableIdentity && lhs.showsAppCollection == rhs.showsAppCollection
    }

    init(
        appsViewModel: AppsViewModel,
        viewModel: AppSourcesViewModel,
        installChannel: (any InstallChannel)? = nil,
        showsAppCollection: Bool,
        hidesTabBar: Binding<Bool>,
        incomingSourceAddresses: Binding<String?> = .constant(nil),
        onShowPendingApps: @escaping () -> Void,
        onOpenDevice: @escaping () -> Void = {}
    ) {
        stableIdentity = ObjectIdentifier(viewModel)
        self.showsAppCollection = showsAppCollection
        self.appsViewModel = appsViewModel
        self.installChannel = installChannel
        _hidesTabBar = hidesTabBar
        _incomingSourceAddresses = incomingSourceAddresses
        self.onOpenDevice = onOpenDevice
        self.onShowPendingApps = onShowPendingApps
        self.viewModel = viewModel
    }

    private func selectSource(_ target: AppSourceDestination?) {
        selectedSource = target
        sourceColumn = target == nil ? .sidebar : .detail
    }

    @ViewBuilder private func detail(_ destination: AppSourceDestination) -> some View {
        switch destination {
        case .official, .source, .application:
            let id: UUID = switch destination {
            case .source(let id), .application(let id, _): id
            case .official: SealOfficialSourceEndpoint.sourceID
            }
            let initialApp: AppSourceApp? = switch destination {
            case .application(_, let app): app
            case .official, .source: nil
            }
            AppSourceDetailView(
                viewModel: viewModel,
                sourceID: id,
                initialApp: initialApp,
                onOpenDevice: onOpenDevice,
                onImportDownload: importSelectedDownload,
                onImportAccepted: {
                    guard !viewModel.hasReadySourceDownloads else { return }
                    selectSource(nil)
                    onShowPendingApps()
                }
            )
        }
    }

    var body: some View {
        SealAdaptiveNavigation(column: $sourceColumn) {
            sourceList
        } detail: {
            NavigationStack {
                if let selectedSource {
                    detail(selectedSource).id(selectedSource)
                } else {
                    Text("选择要查看的软件源").foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { viewModel.externalDownloadDidLeaveSeal() }
            if phase == .active {
                Task { await viewModel.resumeExternalDownloadOnReturn() }
                openDownloadedSourceForSigning()
            }
        }
        .onChange(of: showsDownloadCenter || (sourceSizeClass == .compact && sourceColumn == .detail), initial: true) { _, hidden in
            hidesTabBar = hidden
        }
        .sealScreenBackground()
        .task { await viewModel.loadLocalCache() }
        .task { await viewModel.restoreSourceDownloadStatus() }
        .task(id: crossSourceSearchRequest) { await searchAllSources() }
        .onChange(of: incomingSourceAddresses, initial: true) { _, _ in presentIncomingSources() }
        .onChange(of: viewModel.readySourceSigningDownloadID) { _, _ in openDownloadedSourceForSigning() }
        .sheet(isPresented: $isAddSourcePresented, onDismiss: {
            openDownloadedSourceForSigning()
            presentIncomingSources()
        }) {
            AddAppSourceSheet(viewModel: viewModel, prefill: sourceAddressPrefill)
                .presentationDragIndicator(.hidden)
                .sealSheetBackground()
        }
        .sheet(isPresented: $showsDownloadCenter, onDismiss: {
            openDownloadedSourceForSigning()
            guard showPendingAfterDownloads else { presentIncomingSources(); return }
            showPendingAfterDownloads = false
            onShowPendingApps()
        }) {
            SourceDownloadCenterView(viewModel: viewModel, appsViewModel: appsViewModel, onImport: importSelectedDownload) {
                showPendingAfterDownloads = true
                showsDownloadCenter = false
            }
        }
        .alert("无法完成操作", isPresented: Binding(
            get: { operationError != nil },
            set: { if !$0 { operationError = nil } }
        )) {
            Button("知道了") { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
        .tint(.sealAccent)
    }

    private func presentIncomingSources() {
        guard let incomingSourceAddresses, !isAddSourcePresented, !showsDownloadCenter else { return }
        sourceAddressPrefill = incomingSourceAddresses
        self.incomingSourceAddresses = nil
        selectSource(nil)
        isAddSourcePresented = true
    }

    private func importSelectedDownload(_ item: AppSourceDownloadStatus) async -> String? {
        await viewModel.importSourceDownload(id: item.id) { url in
            switch await appsViewModel.importSourceDownloadToPending(url) {
            case .success: return nil
            case .failure(let failure): return failure.userMessage
            }
        }
    }

    private func openDownloadedSourceForSigning() {
        guard scenePhase == .active, !showsDownloadCenter, !isAddSourcePresented,
              let (id, action) = viewModel.takeReadySourceSigningDownload() else { return }
        Task {
            let error = await viewModel.importSourceDownload(id: id) { url in
                switch await appsViewModel.importSourceDownloadToPending(url, signing: action) {
                case .success: return nil
                case .failure(let failure): return failure.userMessage
                }
            }
            if let error {
                operationError = error
            } else {
                selectSource(nil)
                onShowPendingApps()
            }
        }
    }

    private var sourceList: some View {
        VStack(alignment: .leading, spacing: 18) {
            SealRootPageHeader(
                title: "软件源",
                titleSize: sealTitleSize,
                buttonLabel: "添加源",
                secondaryButtonLabel: "下载中心",
                secondaryButtonSymbol: "tray.and.arrow.down",
                secondaryBadgeCount: viewModel.sourceDownloadCount,
                secondaryAction: { showsDownloadCenter = true },
                action: {
                    sourceAddressPrefill = ""
                    isAddSourcePresented = true
                }
            )

            // 搜索框保持 46pt 视觉高度；行占位与应用页 35pt 分组栏一致。
            sourceSearchField
                .frame(height: sourceSearchRowHeight)

            sourceRows
        }
        .padding(.horizontal, SealLayout.screenHorizontalInset)
        .padding(.top, 18)
        .sealReadableWidth()
        .toolbar(.hidden, for: .navigationBar)
    }

    private var sourceRows: some View {
        ScrollView(showsIndicators: false) {
            let entries = matchingSourceEntries
            LazyVStack(alignment: .leading, spacing: SealLayout.appListSectionSpacing) {
                if matchesOfficialSource || !entries.isEmpty {
                    Text("我的应用源")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(height: SealLayout.appListHeaderHeight)
                        .accessibilityAddTraits(.isHeader)

                    LazyVStack(spacing: 0) {
                        if matchesOfficialSource {
                            Button { selectSource(.official) } label: { officialSourceRow }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("刷新应用源", systemImage: "arrow.clockwise") {
                                        Task {
                                            do { try await refreshOfficialSource() }
                                            catch is CancellationError {}
                                            catch { operationError = error.localizedDescription }
                                        }
                                    }
                                    .disabled(isRefreshingOfficialSource)
                                }
                        }

                        if !entries.isEmpty {
                            if matchesOfficialSource { SealAppListDivider() }
                            ForEach(entries, id: \.element.id) { entry in
                                Button { selectSource(.source(entry.element.id)) } label: {
                                    sourceRow(entry.element, index: entry.offset)
                                }
                                .buttonStyle(.plain)

                                if entry.element.id != entries.last?.element.id {
                                    SealAppListDivider()
                                }
                            }
                        }
                    }
                    .sealListCard(cornerRadius: SealLayout.appListCardRadius)
                }
                if sourceListRefreshFailed {
                    Text("刷新失败，请稍后重试")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                }
                if !sourceSearchQuery.isEmpty {
                    crossSourceApplicationRows
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 30)
        }
        .scrollBounceBehavior(.always)
        .refreshable { await refreshSourceList() }
    }

    private var matchesOfficialSource: Bool {
        showsAppCollection && (sourceSearchQuery.isEmpty || ["应用集", "Seal 官方源"].contains {
            $0.localizedStandardContains(sourceSearchQuery)
        })
    }

    private var matchingSourceEntries: [(offset: Int, element: AppSourceListEntry)] {
        viewModel.sourceListEntries.enumerated().filter {
            sourceSearchQuery.isEmpty || $0.element.name.localizedStandardContains(sourceSearchQuery)
        }
    }

    private var sourceSearchQuery: String { sourceSearchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchableSources: [AppSourceSubscription] {
        [viewModel.officialSource].compactMap { $0 } + viewModel.sources
    }

    private var crossSourceSearchRequest: String {
        let query = sourceSearchQuery
        guard !query.isEmpty else { return "" }
        let generation = viewModel.officialCatalogGeneration
        return "\(query)|" + searchableSources.map {
            Self.searchRevision($0, officialGeneration: generation)
        }.joined(separator: ";")
    }

    private nonisolated static func searchRevision(_ source: AppSourceSubscription, officialGeneration: Int) -> String {
        let generation = source.id == SealOfficialSourceEndpoint.sourceID ? officialGeneration : 0
        return "\(source.id)|\(source.updatedAt.timeIntervalSince1970)|\(source.apps.count)|\(generation)"
    }

    private func searchAllSources() async {
        let query = sourceSearchQuery
        guard !query.isEmpty else {
            crossSourceResults = []
            displayedCrossSourceSearch = ""
            return
        }
        await viewModel.loadLocalCache()
        guard !Task.isCancelled else { return }
        let sources = searchableSources
        let request = crossSourceSearchRequest
        let officialGeneration = viewModel.officialCatalogGeneration
        let previous = sourceSearchIndexes
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        let worker = Task.detached(priority: .userInitiated) {
            var indexes: [UUID: AppSourceSearchIndex] = [:]
            var matches: [CrossSourceSearchResult] = []
            for source in sources {
                guard !Task.isCancelled else { break }
                let revision = Self.searchRevision(source, officialGeneration: officialGeneration)
                let index = previous[source.id].flatMap { $0.revision == revision ? $0 : nil }
                    ?? AppSourceSearchIndex(apps: source.apps, format: source.sourceFormat, revision: revision)
                guard let index else { continue }
                indexes[source.id] = index
                var seen = Set<String>()
                let icon = source.iconURL
                for app in index.matches(query) {
                    let key = app.id
                    guard seen.insert(key).inserted else { continue }
                    matches.append(CrossSourceSearchResult(id: "\(source.id)|\(key)", sourceID: source.id,
                                                           sourceName: source.name, icon: icon, app: app))
                }
            }
            return (indexes, matches)
        }
        let (indexes, matches) = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, request == crossSourceSearchRequest else { return }
        sourceSearchIndexes = indexes
        crossSourceResults = matches
        displayedCrossSourceSearch = request
    }

    @ViewBuilder
    private var crossSourceApplicationRows: some View {
        Text("相关应用")
            .font(.system(size: 22, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
        if displayedCrossSourceSearch != crossSourceSearchRequest {
            ProgressView().accessibilityLabel("正在搜索应用")
        } else if crossSourceResults.isEmpty {
            Text("没有找到相关应用").font(.subheadline).foregroundStyle(Color.sealTextSecondary)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(crossSourceResults) { result in
                    Button { selectSource(.application(result.sourceID, result.app)) } label: {
                        HStack(spacing: 12) {
                            SourceRemoteIcon(url: result.app.iconURL, fallbackURL: result.icon,
                                             size: SealLayout.appListIconSize, cornerRadius: SealLayout.appListIconRadius,
                                             fallback: SourceIcon(symbol: "square.grid.2x2", colors: [.sealAccent, .sealAccent]))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.app.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(result.sourceName).font(.caption).foregroundStyle(Color.sealTextSecondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(Color.sealTextSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        }
    }

    private var sourceSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 17))
                .foregroundStyle(Color.sealTextSecondary)
            TextField("搜索应用或软件源", text: $sourceSearchText)
                .font(.callout).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search)
            if !sourceSearchText.isEmpty {
                Button { sourceSearchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.sealTextSecondary)
                }.buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: sourceSearchHeight)
        .sourceSearchSurface(cornerRadius: 16, colorScheme: colorScheme)
    }

    @MainActor
    private func refreshSourceList() async {
        guard !isRefreshingSourceList else { return }
        isRefreshingSourceList = true
        sourceListRefreshFailed = false
        defer { isRefreshingSourceList = false }

        await viewModel.loadLocalCache()
        guard !Task.isCancelled else { return }
        let sourceIDs = viewModel.sources.map(\.id)
        var hasUsableResult = isRefreshingOfficialSource
        if !isRefreshingOfficialSource {
            do {
                try await refreshOfficialSource()
                hasUsableResult = true
            } catch is CancellationError {
                return
            } catch {}
        }

        for id in sourceIDs {
            guard !Task.isCancelled else { return }
            guard viewModel.sources.contains(where: { $0.id == id }) else { continue }
            if viewModel.refreshingSourceIDs.contains(id) {
                hasUsableResult = true
                continue
            }
            do {
                try await viewModel.refreshSource(id: id)
                hasUsableResult = true
            } catch is CancellationError {
                return
            } catch {}
        }

        if !Task.isCancelled {
            sourceListRefreshFailed = !hasUsableResult
        }
    }

    @MainActor
    private func refreshOfficialSource() async throws {
        guard !isRefreshingOfficialSource else { return }
        isRefreshingOfficialSource = true
        defer { isRefreshingOfficialSource = false }

        let deviceIdentifier = await viewModel.officialDeviceIdentifier()
        _ = try await viewModel.loadOfficialSource(deviceIdentifier: deviceIdentifier, forceRefresh: true)
    }

    private var officialSourceRow: some View {
        sourceRowLabel(
            selected: selectedSource == .official, title: "应用集",
            subtitle: viewModel.officialSource.map { "\($0.apps.count) 个应用" } ?? "浏览官方应用"
        ) {
            Image("SealBrandIcon")
                .resizable()
                .scaledToFill()
        }
    }

    private func sourceRowLabel<Icon: View>(
        selected: Bool, title: String, subtitle: String, warning: String? = nil, @ViewBuilder icon: @escaping () -> Icon
    ) -> some View {
        SealAppListRow {
            icon()
        } content: {
            SealAppListRowTitle(title: title)
            HStack(spacing: 6) {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
                if let warning {
                    Text(warning)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.sealWarning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.sealWarning.opacity(0.12), in: Capsule())
                        .lineLimit(1)
                }
            }
        } accessory: {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary.opacity(0.75))
        }
        .background(selected && sourceSizeClass == .regular ? Color.sealAccent.opacity(0.12) : Color.clear)
    }

    private func sourceRow(_ source: AppSourceListEntry, index: Int) -> some View {
        sourceRowLabel(
            selected: selectedSource == .source(source.id), title: source.name,
            subtitle: "\(source.applicationCount) 个应用",
            warning: source.applicationCount == 0 ? "未解析到内容" : nil
        ) {
            SourceRemoteIcon(
                url: source.iconURL,
                fallbackURL: source.fallbackIconURL,
                size: SealLayout.appListIconSize,
                cornerRadius: SealLayout.appListIconRadius,
                fallback: SourceIcon(symbol: "shippingbox", colors: sourceColors(for: index))
            )
        }
        .contextMenu {
            Button("复制源链接", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = source.sourceURL
            }
            if viewModel.sourceListEntries.count > 1 {
                Button("复制全部源地址", systemImage: "list.bullet.clipboard") {
                    UIPasteboard.general.string = viewModel.sourceListEntries.map(\.sourceURL).joined(separator: "\n")
                }
                Button("上移", systemImage: "arrow.up") { moveSource(source.id, offset: -1) }
                    .disabled(index == viewModel.sourceListEntries.startIndex)
                Button("下移", systemImage: "arrow.down") { moveSource(source.id, offset: 1) }
                    .disabled(index == viewModel.sourceListEntries.count - 1)
            }
            Button("刷新应用源", systemImage: "arrow.clockwise") {
                Task {
                    do { try await viewModel.refreshSource(id: source.id) }
                    catch { operationError = error.localizedDescription }
                }
            }
            Button(role: .destructive) {
                Task {
                    do { try await viewModel.removeSource(id: source.id) }
                    catch { operationError = error.localizedDescription }
                }
            } label: {
                Label {
                    Text("删除应用源")
                } icon: {
                    if let symbol = UIImage(systemName: "trash") {
                        Image(uiImage: symbol.withTintColor(.systemRed, renderingMode: .alwaysOriginal))
                    }
                }
            }
        }
        .swipeActions {
            Button("删除", systemImage: "trash", role: .destructive) {
                Task {
                    do { try await viewModel.removeSource(id: source.id) }
                    catch { operationError = error.localizedDescription }
                }
            }
        }
    }

    private func moveSource(_ id: UUID, offset: Int) {
        Task {
            do { try await viewModel.moveSource(id: id, offset: offset) }
            catch is CancellationError {}
            catch { operationError = error.localizedDescription }
        }
    }

    private func sourceColors(for index: Int) -> [Color] {
        switch index % 3 {
        case 0: [Color(red: 0.45, green: 0.86, blue: 0.68), Color(red: 0.28, green: 0.72, blue: 0.42)]
        case 1: [Color(red: 0.66, green: 0.62, blue: 1), Color(red: 0.49, green: 0.44, blue: 0.91)]
        default: [Color(red: 1, green: 0.72, blue: 0.39), Color(red: 0.94, green: 0.52, blue: 0.19)]
        }
    }

}

private extension View {
    func sourceSearchSurface(cornerRadius: CGFloat, colorScheme: ColorScheme) -> some View {
        sealListCard(cornerRadius: cornerRadius)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .inset(by: 1)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(colorScheme == .dark ? 0.12 : 0.8), .clear],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct SourceIcon: View {
    let symbol: String
    let colors: [Color]

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: SealLayout.appListIconSize, height: SealLayout.appListIconSize)
            .background(
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: SealLayout.appListIconRadius, style: .continuous)
            )
    }
}

private struct AddAppSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: AppSourcesViewModel
    @State private var sourceAddress: String
    @State private var errorMessage: String?
    @State private var addTask: Task<Void, Never>?
    @State private var editsGitHubToken = false
    @State private var gitHubToken = ""
    @State private var hasGitHubToken = false
    @State private var credentialError: String?
    @FocusState private var isAddressFocused: Bool

    private var isAdding: Bool { addTask != nil }

    init(viewModel: AppSourcesViewModel, prefill: String) {
        self.viewModel = viewModel
        _sourceAddress = State(initialValue: prefill)
    }

    private var addressInput: Binding<String> {
        Binding(get: { sourceAddress }, set: { value in
            guard sourceAddress != value else { return }
            sourceAddress = value
            errorMessage = nil
            addTask?.cancel()
        })
    }

    var body: some View {
        SealDrawer(title: editsGitHubToken ? "GitHub 访问令牌" : "添加应用源", onClose: {
            if editsGitHubToken { leaveGitHubTokenEditor() } else { dismiss() }
        }, heightTier: .compact) {
            if editsGitHubToken {
                gitHubTokenEditor
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("源地址")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .padding(.bottom, 8)

                    TextField("粘贴软件源地址", text: addressInput, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isAddressFocused)
                        .padding(.horizontal, 14)
                        .lineLimit(1...4)
                        .padding(.vertical, 13)
                        .frame(minHeight: 50)
                        .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 14))

                    Text(errorMessage ?? "支持 GitHub Releases，多个地址可分行粘贴。")
                        .font(.footnote)
                        .foregroundStyle(errorMessage == nil ? Color.sealTextSecondary : Color.sealDanger)
                        .padding(.top, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button("GitHub 访问令牌") {
                        do {
                            hasGitHubToken = try GitHubSourceCredential.load() != nil
                            credentialError = nil
                        } catch { credentialError = error.localizedDescription }
                        isAddressFocused = false
                        editsGitHubToken = true
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.top, 14)
                    .disabled(isAdding)
                }
            }
        } footer: {
            if editsGitHubToken {
                Button("保存") {
                    do { try GitHubSourceCredential.save(gitHubToken); leaveGitHubTokenEditor() }
                    catch { credentialError = error.localizedDescription }
                }
                .sealPrimaryAction()
                .disabled(gitHubToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button {
                    addTask = Task { await addSource() }
                } label: {
                    HStack(spacing: 8) {
                        if isAdding { ProgressView().tint(.white) }
                        Text(isAdding ? "正在读取" : "添加")
                    }
                }
                .sealPrimaryAction()
                .disabled(isAdding || sourceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .sealReadableWidth()
        .onAppear { isAddressFocused = true }
        .onDisappear { addTask?.cancel() }
    }

    private var gitHubTokenEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            SecureField(hasGitHubToken ? "输入新令牌以替换" : "粘贴访问令牌", text: $gitHubToken)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 14))
            Text(credentialError ?? "令牌保存在本机钥匙串。私有仓库需要 Contents 只读权限。")
                .font(.footnote)
                .foregroundStyle(credentialError == nil ? Color.sealTextSecondary : Color.sealDanger)
            if hasGitHubToken {
                Button("移除令牌", role: .destructive) {
                    do { try GitHubSourceCredential.remove(); leaveGitHubTokenEditor() }
                    catch { credentialError = error.localizedDescription }
                }
                .font(.footnote.weight(.semibold))
            }
        }
    }

    private func leaveGitHubTokenEditor() {
        gitHubToken = ""
        credentialError = nil
        editsGitHubToken = false
    }

    @MainActor
    private func addSource() async {
        errorMessage = nil
        defer { addTask = nil }
        let addresses = sourceAddress.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        var attempted = Set<String>()
        var failed: [(address: String, reason: String)] = []
        for address in addresses where attempted.insert(address).inserted {
            do {
                _ = try await viewModel.addSource(address)
            } catch is CancellationError {
                return
            } catch {
                if addresses.count == 1 || !viewModel.hasSubscribed(to: address) {
                    failed.append((address, error.localizedDescription))
                }
            }
            guard !Task.isCancelled else { return }
        }
        guard let first = failed.first else { dismiss(); return }
        sourceAddress = failed.map(\.address).joined(separator: "\n")
        errorMessage = failed.count == 1 ? first.reason : "有 \(failed.count) 个源未添加。\(first.reason)"
    }
}

private struct SealAppCollectionMaintenanceCountdown: View {
    let recoveryAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            Text(SealAppCollectionMaintenance.message(recoveryAt: recoveryAt, now: context.date))
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .monospacedDigit()
        }
    }
}

private struct SealAppCollectionMaintenanceNotice: View {
    let recoveryAt: Date
    let onDismiss: () -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.34).ignoresSafeArea()
                .accessibilityHidden(true)
            VStack(spacing: 14) {
                Text(SealAppCollectionMaintenance.title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                SealAppCollectionMaintenanceCountdown(recoveryAt: recoveryAt)
                Button("知道了", action: onDismiss)
                    .buttonStyle(SealPrimaryActionStyle(cornerRadius: 14, minimumHeight: 48, showsShadow: false))
            }
            .multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: 336)
            .sealListCard(cornerRadius: 26)
            .padding(.horizontal, 24)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, onDismiss)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { titleFocused = true }
    }
}

enum SourceAppCategory: Hashable, Identifiable, Sendable {
    case recent
    case all
    case source(String)

    var id: String {
        switch self {
        case .recent: return "seal:recent"
        case .all: return "seal:all"
        case .source(let value): return "source:\(value)"
        }
    }

    var title: String {
        switch self {
        case .recent: return "最近更新"
        case .all: return "全部"
        case .source(let value): return value
        }
    }
}

/// The category, its results and the page limit change together. Paging callbacks from
/// the previous category must not grow the new list before the first page is shown.
struct SourceAppListPage {
    static let pageSize = 20
    private(set) var category: SourceAppCategory = .all
    private(set) var apps: [AppSourceApp] = []
    private(set) var limit = pageSize
    private(set) var scrollGeneration = 0

    var visible: ArraySlice<AppSourceApp> { apps.prefix(limit) }
    var isLastPage: Bool { limit >= apps.count }

    mutating func apply(_ results: [AppSourceApp], category: SourceAppCategory) {
        if category != self.category { reset() }
        self.category = category
        apps = results
    }

    mutating func reset() {
        // A deep lazy grid keeps estimated heights in the enclosing ScrollView.
        // Invalidate that geometry only when going back to the first page.
        if limit > Self.pageSize { scrollGeneration &+= 1 }
        limit = Self.pageSize
    }

    mutating func loadMore(for selected: SourceAppCategory) {
        guard category == selected, !isLastPage else { return }
        // Keep the first pages small. Deep in a feed, avoid diffing thousands of
        // previously loaded indices again for every 20 rows scrolled.
        let batch = min(200, max(Self.pageSize, limit / 4))
        limit = min(limit + batch, apps.count)
    }
}

private struct AppSourceDetailView: View {
    @ObservedObject var viewModel: AppSourcesViewModel
    let sourceID: UUID
    let initialApp: AppSourceApp?
    let onOpenDevice: () -> Void
    let onImportDownload: (AppSourceDownloadStatus) async -> String?
    let onImportAccepted: () -> Void

    @Environment(\.colorScheme) private var sourceColorScheme
    @Environment(\.scenePhase) private var sourceScenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("appearance.accent") private var toolbarTheme = SealAccentTheme.system
    @AppStorage(SealAccentTheme.customHexStorageKey) private var toolbarCustomHex = SealAccentTheme.defaultCustomHex
    @State private var sourceImportError: String?
    @AppStorage("seal.appCollection.maintenanceRecovery") private var cachedMaintenanceRecovery: TimeInterval = 0
    @State private var didFinishInitialLoad = false
    @State private var didEvaluateEntryMaintenance = false
    @State private var showsMaintenanceNotice = false
    @State private var needsMaintenanceRecoveryRefresh = false
    @State private var openedInitialApp = false
    @State private var appPresentation: AppSourcePresentation?
    @State private var pendingDetailImport: (() -> Void)?
    @State private var ipaExport: SourceIPAExportRequest?
    @State private var pluginShare: SourcePluginShare?
    @State private var errorMessage: String?
    @State private var searchText = ""
    @FocusState private var sourceSearchFocused: Bool
    @State private var searchIndex: AppSourceSearchIndex?
    @State private var selectedCategory: SourceAppCategory = .all
    @State private var categoryHeaderHeight: CGFloat = 50
    @State private var announcementExpanded = true
    @State private var page = SourceAppListPage()
    // 按本次目录条目保留版本选择，切换分类重建网格时不回到默认版本。
    @State private var selectedVersions: [String: AppSourceVersion] = [:]
    @State private var sourceCategoryNames: [String] = []
    @State private var isFilteringApps = true
    @State private var showBackToTop = false
    @State private var endHint = SourceListEndHintState()

    private let appListTopAnchor = "app-source-list-top"
    /// 应用列表起点：切换分组时滚到这里，而不是滚回页面最顶部。
    private let appsSectionAnchor = "app-source-apps-section"

    private var isOfficial: Bool { sourceID == SealOfficialSourceEndpoint.sourceID }
    private var maintenanceRecovery: Date? {
        guard isOfficial, cachedMaintenanceRecovery > 0 else { return nil }
        return Date(timeIntervalSince1970: cachedMaintenanceRecovery)
    }
    private var isInMaintenance: Bool { maintenanceRecovery != nil }
    private var canOpenInitialApp: Bool {
        source != nil && !isInMaintenance && (!isOfficial || didEvaluateEntryMaintenance)
    }
    private var presentsMaintenanceNotice: Bool {
        showsMaintenanceNotice && maintenanceRecovery != nil && appPresentation == nil
    }
    private var announcementRecovery: Date? {
        didEvaluateEntryMaintenance && !showsMaintenanceNotice ? maintenanceRecovery : nil
    }
    private var source: AppSourceSubscription? { viewModel.source(id: sourceID) }
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var catalogRevision: String {
        let revision = source?.updatedAt.timeIntervalSince1970 ?? 0
        let generation = isOfficial ? viewModel.officialCatalogGeneration : 0
        return "\(sourceID.uuidString)|\(revision)|\(source?.apps.count ?? 0)|\(generation)"
    }
    private var filterRequestID: String {
        let usesIndex = !query.isEmpty && searchIndex?.revision == catalogRevision
        return "\(catalogRevision)|\(selectedCategory.id)|\(usesIndex)|\(query)"
    }
    private var categories: [SourceAppCategory] {
        [.recent, .all] + sourceCategoryNames.map(SourceAppCategory.source)
    }

    private func rebuildSearchIndex() async {
        guard let source else { return }
        let revision = catalogRevision
        guard searchIndex?.revision != revision else { return }
        let worker = Task.detached(priority: .utility) {
            AppSourceSearchIndex(apps: source.apps, format: source.sourceFormat, revision: revision)
        }
        let index = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, catalogRevision == revision else { return }
        searchIndex = index
    }

    /// Large source feeds are filtered away from the main thread. Date parsers are
    /// created once per pass instead of once per app and per SwiftUI body update.
    private func rebuildFilteredApps() async {
        guard let source else {
            page = SourceAppListPage()
            sourceCategoryNames = []
            isFilteringApps = false
            return
        }
        let sourceApps = source.apps
        let sourceFormat = source.sourceFormat
        let category = query.isEmpty ? selectedCategory : .all
        let query = self.query
        let revision = catalogRevision
        let searchIndex = searchIndex?.revision == revision ? searchIndex : nil
        let now = Date()
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        isFilteringApps = true

        if !query.isEmpty {
            // filterRequestID triggers a new pass when this catalog's index is ready.
            guard searchIndex != nil else {
                page.apply([], category: .all)
                return
            }
            do { try await Task.sleep(for: .milliseconds(70)) }
            catch { return }
        }

        let worker = Task.detached(priority: .userInitiated) { () -> ([AppSourceApp], [String]) in
            if !query.isEmpty, let searchIndex { return (searchIndex.matches(query), []) }
            let dateParser = category == .recent ? SourceFeedDateParser() : nil
            var matches: [AppSourceApp] = []
            if category != .all { matches.reserveCapacity(min(sourceApps.count, 256)) }
            var categories = Set<String>()
            var labels: [String: String] = [:]
            for (index, app) in sourceApps.enumerated() {
                if index.isMultiple(of: 128), Task.isCancelled { return ([], []) }
                var appCategory: String?
                if let raw = app.category {
                    if let cached = labels[raw] {
                        appCategory = cached
                    } else if let label = displayableSourceCategory(raw, sourceFormat: sourceFormat) {
                        labels[raw] = label
                        appCategory = label
                        if label != "全部", label != "最近更新" { categories.insert(label) }
                    }
                }
                let categoryMatches: Bool
                switch category {
                case .recent:
                    if let rawDate = app.selectedVersion?.date,
                       let date = dateParser?.date(from: rawDate) {
                        categoryMatches = date >= cutoff && date <= now
                    } else {
                        categoryMatches = false
                    }
                case .all:
                    continue
                case .source(let selected):
                    categoryMatches = appCategory == selected
                }
                if categoryMatches { matches.append(app) }
            }
            return (category == .all ? sourceApps : matches,
                    categories.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, catalogRevision == revision, self.query == query,
              (!query.isEmpty || selectedCategory == category) else { return }
        if query.isEmpty {
            sourceCategoryNames = result.1
            // 以本次目录为准。刷新删掉当前分类时，直接显示全部，避免短暂提交空列表。
            if case .source(let name) = category, !result.1.contains(name) {
                selectedCategory = .all
                return
            }
        }
        if page.category != category { endHint = SourceListEndHintState() }
        page.apply(result.0, category: category)
        isFilteringApps = false
    }

    private var emptyAppsMessage: String {
        if searchText.isEmpty == false { return "没有找到相关应用。" }
        if selectedCategory != .all { return "这个分组暂无应用。" }
        return "这个源没有解析到可显示的内容，可能是格式暂不支持或源方未提供数据。"
    }

    private var displayedNews: [AppSourceNewsItem] { source?.news ?? [] }

    /// 分组标签：吸顶在搜索框下方，不随内容滚动，任何时候都能切换。
    private func categoryFilterBar(onSelect: @escaping (SourceAppCategory) -> Void) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(categories) { category in
                    Button {
                        guard selectedCategory != category else { return }
                        onSelect(category)
                    } label: {
                        Text(category.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(selectedCategory == category ? Color.sealAccent : Color.sealTextSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                selectedCategory == category ? Color.sealAccent.opacity(0.12) : Color.sealSurfaceElevated,
                                in: Capsule()
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedCategory == category ? .isSelected : [])
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: selectedCategory)
                }
            }
        }
    }

    private var sourcePageBackground: Color {
        guard SealTabBackground.isDuo else { return SealTabBackground.apps }
        return sourceColorScheme == .dark
            ? Color(red: 14.0 / 255, green: 19.0 / 255, blue: 27.0 / 255)
            : Color(red: 245.0 / 255, green: 247.0 / 255, blue: 250.0 / 255)
    }

    var body: some View {
        VStack(spacing: 0) {
            sourceContent
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(isOfficial ? "应用集" : source?.name ?? "软件源")
        .navigationBarTitleDisplayMode(.inline)
        .background(sourcePageBackground.ignoresSafeArea())
        .toolbar(.visible, for: .navigationBar)
        .toolbar { sourceToolbar }
        .accessibilityHidden(presentsMaintenanceNotice)
        .overlay {
            if presentsMaintenanceNotice, let maintenanceRecovery {
                SealAppCollectionMaintenanceNotice(recoveryAt: maintenanceRecovery) {
                    showsMaintenanceNotice = false
                }
            }
        }
        .task(id: isInMaintenance ? nil : filterRequestID) {
            guard !isInMaintenance else { return }
            await rebuildFilteredApps()
        }
        .task(id: isInMaintenance ? nil : catalogRevision) {
            guard !isInMaintenance else { return }
            await rebuildSearchIndex()
        }
        .task {
            guard !isInMaintenance else { return }
            await refreshCatalogForDisplay()
        }
        .task(id: canOpenInitialApp) {
            guard canOpenInitialApp, let initialApp, let source, !openedInitialApp else { return }
            openedInitialApp = true
            let app = initialApp.matchingSourceEntry(in: source.apps) ?? initialApp
            appPresentation = .details(app, version: nil)
        }
        .task(id: sourceScenePhase == .active) {
            guard isOfficial, sourceScenePhase == .active else { return }
            await updateApplicationCollectionOnVisit()
        }
        .onChange(of: isInMaintenance) { _, active in
            guard active else { return }
            sourceSearchFocused = false
            switch appPresentation {
            case .details, .news: appPresentation = nil
            default: break
            }
        }
        .onDisappear { endHint = SourceListEndHintState() }
        .alert("无法导入 IPA", isPresented: Binding(
            get: { sourceImportError != nil },
            set: { if !$0 { sourceImportError = nil } }
        )) {
            Button("知道了") { sourceImportError = nil }
        } message: {
            Text(sourceImportError ?? "")
        }
        .sourcePluginShare($pluginShare)
        .modifier(SourceIPAExportPresenter(downloads: viewModel, request: $ipaExport))
        .sheet(item: $appPresentation, onDismiss: {
            let next = pendingDetailImport
            pendingDetailImport = nil
            next?()
        }) { presentation in
            switch presentation {
            case .details(let app, let version):
                if let source {
                    SourceCatalogAppDetailSheet(
                        viewModel: viewModel, source: source, initialApp: app,
                        displayedVersion: version,
                        isInMaintenance: isInMaintenance,
                        onOpenDevice: onOpenDevice,
                        onDownload: performDetailDownloadAction
                    )
                }

            case .unlock(let app):
                if let source {
                    SourceCardUnlockSheet(
                        app: app,
                        source: source,
                        viewModel: viewModel,
                        onOpenDevice: onOpenDevice
                    )
                    .presentationDragIndicator(.visible)
                    .sealSheetBackground()
                }

            case .news(let item):
                SourceNewsDetailDrawer(item: item)
                    .presentationDragIndicator(.hidden)
                    .sealSheetBackground()
            }
        }
        .alert("无法读取应用源", isPresented: Binding(
            get: { errorMessage != nil && (!isOfficial || (didEvaluateEntryMaintenance && maintenanceRecovery == nil)) },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func updateApplicationCollectionOnVisit() async {
        if maintenanceRecovery != nil { needsMaintenanceRecoveryRefresh = true }
        await readApplicationCollectionMaintenance()
        guard !Task.isCancelled else { return }

        if !didEvaluateEntryMaintenance {
            didEvaluateEntryMaintenance = true
            showsMaintenanceNotice = maintenanceRecovery != nil
        }

        if maintenanceRecovery != nil {
            needsMaintenanceRecoveryRefresh = true
            errorMessage = nil
            while maintenanceRecovery != nil {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
                await readApplicationCollectionMaintenance()
                guard !Task.isCancelled else { return }
            }
        }

        showsMaintenanceNotice = false
        if needsMaintenanceRecoveryRefresh {
            errorMessage = nil
            await refreshCatalogForDisplay(force: true)
            if !Task.isCancelled { needsMaintenanceRecoveryRefresh = false }
        }
    }

    private func readApplicationCollectionMaintenance() async {
        guard let config = await SealClientConfigurationStore.shared.configuration(force: true),
              !Task.isCancelled else { return }
        let recovery = config.appCollectionMaintenance?.activeRecoveryTimestamp ?? 0
        if cachedMaintenanceRecovery != recovery { cachedMaintenanceRecovery = recovery }
    }

    private func refreshCatalogForDisplay(force: Bool = false) async {
        defer {
            if !Task.isCancelled { didFinishInitialLoad = true }
        }
        do {
            if force {
                try await viewModel.refreshSource(id: sourceID)
            } else {
                try await viewModel.refreshCatalogOnVisit(id: sourceID)
            }
        } catch where !Task.isCancelled && source?.apps.isEmpty != false {
            errorMessage = error.localizedDescription
        } catch {}
    }

    private var sourceToolbar: some ToolbarContent {
        let accent = Color(uiColor: toolbarTheme.uiColor(customHex: toolbarCustomHex))
        let waitsForCatalog = !isInMaintenance && isOfficial && source == nil && !didFinishInitialLoad
        let canRefresh = isInMaintenance || source != nil || (isOfficial && didFinishInitialLoad)
        return ToolbarItemGroup(placement: .topBarTrailing) {
            Button(action: refreshSource) {
                Group {
                    if isRefreshingCurrentSource || waitsForCatalog { ProgressView().tint(accent) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .sealNavigationActionLabel()
                .foregroundStyle(accent)
            }
            .disabled(isRefreshingCurrentSource || !canRefresh)
            .accessibilityLabel("刷新应用源")

            Button {
                appPresentation = .unlock(nil)
            } label: {
                Image(systemName: "key").sealNavigationActionLabel().foregroundStyle(accent)
            }
            .disabled(source == nil)
            .accessibilityLabel("续费与兑换")
        }
    }

    @ViewBuilder
    private var sourceContent: some View {
        if isInMaintenance || source != nil {
            VStack(spacing: 0) {
                sourceSearchField
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                    .sealReadableWidth()

                if isInMaintenance {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 14) {
                            sourceSummaryCard(source: source)
                            sourceAnnouncement(source?.announcement)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 1)
                        .padding(.bottom, 28)
                        .sealReadableWidth()
                    }
                } else if let source {
                    ScrollViewReader { scrollProxy in
                        GeometryReader { viewport in
                            sourceListScrollView(
                                source: source,
                                scrollProxy: scrollProxy,
                                viewportHeight: viewport.size.height
                            )
                        }
                    }
                }
            }
        } else if isOfficial {
            VStack(spacing: 14) {
                sourceSummaryCard(source: nil)
                sourceAnnouncement(nil)
                if !didFinishInitialLoad || isRefreshingCurrentSource {
                    sourceAppsLoadingPlaceholder
                } else {
                    Button("重新加载", action: refreshSource)
                        .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .sealReadableWidth()
        } else if !didFinishInitialLoad {
            sourceAppsLoadingPlaceholder
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .sealReadableWidth()
        } else {
            ContentUnavailableView("找不到应用源", systemImage: "shippingbox")
        }
    }

    private func sourceListScrollView(
        source: AppSourceSubscription,
        scrollProxy: ScrollViewProxy,
        viewportHeight: CGFloat
    ) -> some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: viewportHeight < 620 ? 8 : 14, pinnedViews: [.sectionHeaders]) {
                Color.clear
                    .frame(height: 1)
                    .id(appListTopAnchor)

                if query.isEmpty { sourceIntroContent(source: source, compact: viewportHeight < 620) }

                Section {
                    // 锚点是外层懒加载栈的直接子项，不随分类的网格一起回收。
                    Color.clear.frame(height: 1).id(appsSectionAnchor)
                    sourceAppsSection(source: source, viewportHeight: viewportHeight)
                } header: {
                    categoryHeader { category in
                        if page.limit == SourceAppListPage.pageSize {
                            scrollToApps(using: scrollProxy, viewportHeight: viewportHeight)
                        }
                        selectedCategory = category
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
            .sealReadableWidth()
            .background(SourceScrollObserver { offset, height, remaining, _, dragging, velocityY in
                let shouldShow = showBackToTop ? offset > height : offset >= height * 2
                if shouldShow != showBackToTop {
                    showBackToTop = shouldShow
                }
                if remaining <= height { loadMoreAppsIfNeeded() }
                var nextEndHint = endHint
                nextEndHint.update(
                    offset: Double(offset),
                    remaining: Double(remaining),
                    dragging: dragging,
                    velocityY: Double(velocityY),
                    reachedLastPage: page.isLastPage && page.apps.isEmpty == false
                )
                if nextEndHint != endHint { endHint = nextEndHint }
            })
        }
        .id(page.scrollGeneration)
        .coordinateSpace(name: "app-source-list-scroll")
        .scrollBounceBehavior(.always)
        .overlay(alignment: .bottomTrailing) {
            SourceListBackToTopButton(isVisible: showBackToTop, scrollToTop: {
                scrollProxy.scrollTo(appListTopAnchor, anchor: .top)
            }) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.sealAccent)
                    .frame(width: 48, height: 48)
                    .glassSurface(cornerRadius: 24)
            }
        }
        .onChange(of: searchText) { _, _ in
            resetAppList()
            if query.isEmpty { scrollToApps(using: scrollProxy, viewportHeight: viewportHeight) }
            else { scrollProxy.scrollTo(appListTopAnchor, anchor: .top) }
        }
        .onChange(of: page.category) { _, category in
            guard query.isEmpty, selectedCategory == category else { return }
            scrollToApps(using: scrollProxy, viewportHeight: viewportHeight)
        }
    }

    private func sourceSummaryCard(source: AppSourceSubscription?, compact: Bool = false) -> some View {
        SourceSummaryCard(
            compact: compact, title: isOfficial ? "应用集" : source?.name ?? "应用源",
            isOfficial: isOfficial,
            sourceIconURL: source?.iconURL,
            applicationCount: isInMaintenance ? 0 : source?.apps.count,
            synchronizedAt: viewModel.lastSuccessfulSync(for: sourceID, catalogDate: source?.updatedAt),
            membership: source?.cardMembershipTerm == "已解锁" ? nil : source?.cardMembershipTerm,
            authorization: source?.deviceAuthorizationStatus
        )
    }

    @ViewBuilder
    private func sourceIntroContent(source: AppSourceSubscription, compact: Bool) -> some View {
        sourceSummaryCard(source: source, compact: compact)

        sourceAnnouncement(source.announcement)

        if let websiteURL = source.websiteURL {
            Link(destination: websiteURL) {
                Label("访问源网站", systemImage: "safari")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
            }
            .padding(.horizontal, 4)
        }

        if let fediURL = source.fediURL {
            Link(destination: fediURL) {
                Label("关注源作者", systemImage: "at")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
            }
            .padding(.horizontal, 4)
        }

        if displayedNews.isEmpty == false {
            VStack(alignment: .leading, spacing: 10) {
                Text("源公告")
                    .font(.system(size: 20, weight: .semibold))
                ForEach(Array(displayedNews.enumerated()), id: \.offset) { _, item in
                    newsLink(for: item, apps: source.apps)
                }
            }
            .padding(.top, 6)
        }
    }

    @ViewBuilder
    private func sourceAnnouncement(_ text: String?) -> some View {
        if text != nil || announcementRecovery != nil {
            SourceNoticeCard(text: text ?? "", maintenanceRecovery: announcementRecovery,
                             loadDeviceIdentifier: { await viewModel.sourceIdentifier(official: isOfficial) },
                             announcementExpanded: $announcementExpanded)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private func categoryHeader(onSelect: @escaping (SourceAppCategory) -> Void) -> some View {
        if query.isEmpty, categories.count > 1 {
            ScrollViewReader { categoryProxy in
                categoryFilterBar(onSelect: onSelect)
                    .onAppear {
                        if case .source = selectedCategory {
                            categoryProxy.scrollTo(selectedCategory.id, anchor: .center)
                        }
                    }
            }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(sourcePageBackground.padding(.horizontal, -20))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    categoryHeaderHeight = $0
                }
        }
    }

    private func sourceAppsSection(source: AppSourceSubscription, viewportHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(query.isEmpty ? "应用" : "搜索结果")
                    .font(.system(size: 22, weight: .semibold))
                Spacer()
                Text("共 \(page.apps.count) 个")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.sealTextSecondary)
                    .accessibilityLabel("共 \(page.apps.count) 个应用")
            }
            .padding(.top, 8)

            sourceAppListContent(source: source)
        }
        // Short categories need room to scroll past the pinned category header.
        .frame(
            minHeight: query.isEmpty && categories.count > 1 ? max(0, viewportHeight - categoryHeaderHeight) : 0,
            alignment: .topLeading
        )
    }

    @ViewBuilder
    private func sourceAppListContent(source: AppSourceSubscription) -> some View {
        if page.apps.isEmpty && (isFilteringApps || (!query.isEmpty && searchIndex?.revision != catalogRevision)) {
            sourceAppsLoadingPlaceholder
        } else if page.apps.isEmpty {
            Text(emptyAppsMessage)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .sealListCard(cornerRadius: 20)
        } else {
            sourceAppRows(source: source)
        }
    }

    private var sourceAppsLoadingPlaceholder: some View {
        VStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 12) {
                    SealSkeletonBar(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 8) {
                        SealSkeletonBar(width: 116, height: 15)
                        SealSkeletonBar(width: 80, height: 11)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .sealListCard(cornerRadius: 20)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载应用列表")
    }

    private func sourceAppRows(source: AppSourceSubscription) -> some View {
        // Capture the same immutable slice for both the indices and the lazy cell
        // factory. A delayed cell must never subscript a newer, shorter search result.
        let visible = page.visible
        return VStack(spacing: 10) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12)], spacing: 10) {
                ForEach(visible.indices, id: \.self) { index in
                    sourceAppRow(visible[index], source: source)
                }
            }
            // 同一位置在不同分类里对应不同的应用。
            .id(page.category)

            if page.isLastPage {
                Text("没有更多了")
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .offset(y: -CGFloat(endHint.pullDistance) * 0.18)
                    .opacity(endHint.isVisible ? 1 : 0)
                    .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.78), value: endHint.pullDistance)
                    .animation(.easeOut(duration: 0.12), value: endHint.isVisible)
                    .accessibilityHidden(!endHint.isVisible)
            }

        }
    }

    private func sourceAppRow(_ app: AppSourceApp, source: AppSourceSubscription) -> some View {
        return SourceAppRow(
            app: app,
            source: source,
            onShowDetails: { appPresentation = .details(app, version: $0) },
            onGet: { performSourceDownloadAction(app, source: source, version: $0) },
            onUnlock: { appPresentation = .unlock(app) },
            availability: viewModel.canRequestSourceDownload(for: app, from: source) ? (false, true) : nil,
            downloads: viewModel, ipaExport: $ipaExport,
            downloadID: AppSourceDownloadStatus.key(app: app, source: source),
            selectedVersion: $selectedVersions[app.id]
        )
    }

    private var sourceSearchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.sealTextSecondary)
            TextField("名称、拼音或首字母", text: isInMaintenance ? .constant("") : $searchText)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($sourceSearchFocused)
                .disabled(isInMaintenance)
            if !isInMaintenance && !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.sealTextSecondary.opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .sourceSearchSurface(cornerRadius: 14, colorScheme: sourceColorScheme)
    }

    private var isRefreshingCurrentSource: Bool {
        viewModel.refreshingSourceIDs.contains(sourceID)
    }

    private func refreshSource() {
        Task {
            if isInMaintenance {
                await readApplicationCollectionMaintenance()
                return
            }
            do { try await viewModel.refreshSource(id: sourceID) }
            catch is CancellationError { }
            catch where maintenanceRecovery == nil { errorMessage = error.localizedDescription }
            catch {}
        }
    }

    private func loadMoreAppsIfNeeded() {
        guard !isFilteringApps, !page.isLastPage else { return }
        page.loadMore(for: query.isEmpty ? selectedCategory : .all)
    }

    private func resetAppList() {
        endHint = SourceListEndHintState()
        page.reset()
    }

    private func scrollToApps(using scrollProxy: ScrollViewProxy, viewportHeight: CGFloat) {
        let topInset = query.isEmpty && categories.count > 1 ? categoryHeaderHeight : 0
        // Align the one-point marker below the pinned header instead of hiding it behind the header.
        let y = min(1, topInset / max(1, viewportHeight - 1))
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scrollProxy.scrollTo(appsSectionAnchor, anchor: UnitPoint(x: 0.5, y: y))
        }
    }

    @ViewBuilder
    private func newsLink(for item: AppSourceNewsItem, apps: [AppSourceApp]) -> some View {
        if let url = item.url {
            Link(destination: url) { SourceNewsCard(item: item) }
                .buttonStyle(.plain)
        } else if let appID = item.appID,
                  let app = apps.first(where: { $0.bundleIdentifier?.caseInsensitiveCompare(appID) == .orderedSame }) {
            Button {
                appPresentation = .details(app, version: nil)
            } label: {
                SourceNewsCard(item: item)
            }
                .buttonStyle(.plain)
        } else {
            Button {
                appPresentation = .news(item)
            } label: {
                SourceNewsCard(item: item)
            }
                .buttonStyle(.plain)
        }
    }

    private func performDetailDownloadAction(
        _ app: AppSourceApp, source: AppSourceSubscription, version: AppSourceVersion
    ) {
        guard maintenanceRecovery == nil else { return }
        if viewModel.sourceDownloadStatus(for: app, from: source)?.phase == .ready {
            pendingDetailImport = { performSourceDownloadAction(app, source: source, version: version) }
            appPresentation = nil
        } else {
            performSourceDownloadAction(app, source: source, version: version)
        }
    }

    private func performSourceDownloadAction(_ app: AppSourceApp, source: AppSourceSubscription, version: AppSourceVersion) {
        guard maintenanceRecovery == nil,
              let item = viewModel.performSourceDownloadAction(app: app, version: version, source: source,
                                                               onAccessRequired: openSourceDownloadAction) else { return }
        Task { @MainActor in
            if item.pluginKind != nil {
                do { pluginShare = try await SourcePluginShare.prepare([item]) }
                catch { errorMessage = error.localizedDescription }
                return
            }
            if let error = await onImportDownload(item) {
                sourceImportError = error
            } else {
                onImportAccepted()
            }
        }
    }

    private func openSourceDownloadAction(_ item: AppSourceDownloadStatus) {
        guard maintenanceRecovery == nil else { return }
        switch appPresentation {
        case nil: break
        case .details(let app, _) where item.matches(app: app, source: item.source): break
        default: return
        }
        viewModel.openSourceDestination(item) { errorMessage = $0 }
    }

}

private struct SourceRemoteIcon<Fallback: View>: View {
    let url: URL?
    let fallbackURL: URL?
    let size: CGFloat
    let cornerRadius: CGFloat
    let fallback: Fallback
    @State private var loadedImage: UIImage?
    @State private var loadedRequest: String?

    private var request: String { "\(url?.absoluteString ?? "")|\(fallbackURL?.absoluteString ?? "")" }

    @ViewBuilder
    var body: some View {
        Group {
            if let image = url.flatMap({ SourceAppIconCache.shared.cachedImage(for: $0) })
                ?? (loadedRequest == request ? loadedImage : nil)
                ?? fallbackURL.flatMap({ SourceAppIconCache.shared.cachedImage(for: $0) }) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: request) { [request] in
            guard let primaryURL = url ?? fallbackURL else { return }
            if loadedRequest == request, loadedImage != nil { return }
            // Avoid starting shared disk/network jobs for rows that fly past in one or two frames.
            if SourceAppIconCache.shared.cachedImage(for: primaryURL) == nil {
                do { try await Task.sleep(for: .milliseconds(55)) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            var image = await SourceAppIconCache.shared.image(for: primaryURL)
            guard Task.isCancelled == false else { return }

            if image == nil, primaryURL != fallbackURL, let fallbackURL {
                image = await SourceAppIconCache.shared.image(for: fallbackURL)
            }
            guard Task.isCancelled == false else { return }
            loadedImage = image
            loadedRequest = request
        }
    }
}

private func displayableSourceCategory(_ rawValue: String?, sourceFormat: AppSourceFormat? = nil) -> String? {
    appSourceCategoryDisplayName(rawValue, sourceFormat: sourceFormat)
}

private struct SourceVersionMenu: View {
    let versions: [AppSourceVersion]
    let selected: AppSourceVersion?
    var canSelect: (AppSourceVersion) -> Bool = { _ in true }
    let select: (AppSourceVersion) -> Void

    var body: some View {
        let title = selected?.pickerTitle ?? "版本未知"
        Menu {
            ForEach(Array(versions.enumerated()), id: \.offset) { _, option in
                Button { select(option) } label: {
                    Label(option.pickerTitle, systemImage: option == selected ? "checkmark" : "circle")
                }
                .disabled(!canSelect(option))
            }
        } label: {
            Label(title, systemImage: "chevron.up.chevron.down")
                .fontWeight(.medium)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.sealAccent)
        .accessibilityLabel("选择版本，当前\(title)")
    }
}

struct SourceAppRow: View {
    let app: AppSourceApp
    let source: AppSourceSubscription
    let onShowDetails: (AppSourceVersion?) -> Void
    let onGet: (AppSourceVersion) -> Void
    let onUnlock: () -> Void
    var availability: (locked: Bool, downloadable: Bool)? = nil
    let downloads: AppSourcesViewModel
    @Binding var ipaExport: SourceIPAExportRequest?
    let downloadID: String
    @Binding var selectedVersion: AppSourceVersion?

    private var downloadStatus: AppSourceDownloadStatus? { downloads.sourceDownloadStatus(id: downloadID) }
    private var isImporting: Bool { downloads.importingSourceDownloadID == downloadID }

    private var canFetchVersionLinks: Bool {
        availability?.downloadable == true
    }
    private func resolveVersion(_ versions: [AppSourceVersion], status: AppSourceDownloadStatus?,
                                baseURL: URL?) -> AppSourceVersion? {
        if let status, status.locksVersion { return status.version }
        if let selectedVersion {
            if versions.contains(selectedVersion) { return selectedVersion }
            if let current = versions.first(where: {
                $0.matchesSelectedDownload(selectedVersion) && (canFetchVersionLinks || $0.hasAcquisition(relativeTo: baseURL))
            }) {
                return current
            }
        }
        if let previous = status?.version, versions.contains(previous) { return previous }
        if !isLocked, versions.count > 1, let downloadable = versions.first(where: { $0.hasAcquisition(relativeTo: baseURL) }) {
            return downloadable
        }
        return versions.first
    }

    private var isLocked: Bool { availability?.locked ?? app.isLocked }

    private func exportVersion(_ version: AppSourceVersion?, status: AppSourceDownloadStatus?,
                               externalAction: AppSourceExternalAction?, canDownload: Bool) -> AppSourceVersion? {
        guard let version, status?.pluginKind == nil,
              !app.advertisesPlugin(version: version), isLocked || canDownload else { return nil }
        // Browser downloads retain the website action even after the IPA has been validated.
        guard externalAction == nil || status?.localIPA(for: version) != nil else { return nil }
        return version
    }

    private func versionDetails(_ version: AppSourceVersion?) -> String {
        let size = version?.size.flatMap { $0 > 0 ? $0.sealFormattedByteCount : nil }
        return [size, sourceVersionDateLabel(version?.date)].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private func versionLabel(_ version: AppSourceVersion?, versions: [AppSourceVersion], locked: Bool) -> some View {
        if let version {
            if versions.count > 1, !locked {
                SourceVersionMenu(versions: versions, selected: version, canSelect: {
                    isLocked || canFetchVersionLinks || $0.hasAcquisition(relativeTo: source.url)
                }) { selectedVersion = $0 }
            } else {
                Text(version.pickerTitle)
            }
        } else {
            Text(app.versions.isEmpty ? "暂无可下载版本" : "暂无兼容版本")
        }
    }

    var body: some View {
        let versions = app.compatibleVersions
        let baseURL = source.url
        let transfer = downloadStatus
        let version = resolveVersion(versions, status: transfer, baseURL: baseURL)
        let status = transfer?.displayed(for: version)
        let externalAction = version?.externalAction(relativeTo: baseURL) ?? status?.externalAction
        let canDownload = status != nil || externalAction != nil || canFetchVersionLinks
            || version?.hasAcquisition(relativeTo: baseURL) == true
        let canAct = isLocked || canDownload
        let details = versionDetails(version)
        HStack(spacing: 12) {
            Button { onShowDetails(version) } label: {
                SourceRemoteIcon(
                    url: app.iconURL,
                    fallbackURL: source.iconURL,
                    size: 48,
                    cornerRadius: 14,
                    fallback: fallbackIcon
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看 \(app.name) 详情")

            VStack(alignment: .leading, spacing: 4) {
                Button { onShowDetails(version) } label: {
                    Text(app.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                }
                .buttonStyle(.plain)

                HStack(spacing: 4) {
                    versionLabel(version, versions: versions, locked: transfer?.locksVersion == true).layoutPriority(1)
                    if !details.isEmpty { Text("· " + details) }
                }
                .font(.system(size: 12))
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .allowsTightening(true)

                if let status,
                   [.preparing, .downloading, .paused, .cancelling].contains(status.phase) {
                    SourceDownloadStateText(status: status)
                }
            }

            Spacer(minLength: 4)

            Button {
                if isLocked {
                    onUnlock()
                } else if let version {
                    onGet(version)
                }
            } label: {
                if isImporting {
                    ProgressView()
                        .frame(minWidth: 74, minHeight: 44)
                        .accessibilityLabel("正在导入")
                } else if isLocked || !canDownload {
                    SourceActionPill(title: isLocked ? "解锁" : "暂不可获取", isEnabled: canAct)
                } else {
                    SourceDownloadActionControl(status: status, idleTitle: externalAction?.title ?? "获取")
                }
            }
            .buttonStyle(.plain)
            .disabled(isImporting || !canAct || status?.phase == .preparing || status?.phase == .cancelling)
            .opacity(canAct ? 1 : 0.45)
        }
        .padding(14)
        .sealListCard(cornerRadius: 20)
        .contentShape(.interaction, RoundedRectangle(cornerRadius: 20))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20))
        .contextMenu {
            if let version = exportVersion(version, status: status, externalAction: externalAction, canDownload: canDownload) {
                Button("分享 IPA", systemImage: "square.and.arrow.up") {
                    export(version, to: .share)
                }
                .disabled(exportUnavailable)
                Button("导入到 LiveContainer", systemImage: "arrow.up.forward.app") {
                    export(version, to: .liveContainer)
                }
                .disabled(exportUnavailable)
            }
        }
    }

    private var exportUnavailable: Bool {
        isImporting || ipaExport != nil || downloadStatus?.phase == .cancelling
    }

    private func export(_ version: AppSourceVersion, to destination: SourceIPAExportRequest.Destination) {
        guard !exportUnavailable else { return }
        guard !isLocked else { onUnlock(); return }
        ipaExport = SourceIPAExportRequest(destination: destination, app: app, source: source, version: version)
    }

    private var fallbackIcon: some View {
        Image(systemName: "seal.fill")
            .font(.system(size: 22))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}


private struct SourceDownloadBytesLabel: View {
    let progress: AppSourceDownloadProgress
    var isPaused = false

    var body: some View {
        // 暂停优先于一切进度文案；还没收到字节时不下发 "0 KB"。
        if isPaused {
            Text("已暂停")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
        } else if progress.receivedBytes > 0 {
            Text("\(progress.receivedText)\(progress.expectedText.map { " / \($0)" } ?? "")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
        } else {
            Text("正在下载中...")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
        }
    }
}

/// 下载进行中的状态行：源应用列表与下载中心共用，保证两处文案完全一致。
/// 只覆盖进行中的阶段；ready / failed 由调用方各自补充。
private struct SourceDownloadStateText: View {
    let status: AppSourceDownloadStatus?

    var body: some View {
        switch status?.phase {
        case .preparing:
            Text("正在准备下载...")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
        case .downloading:
            SourceDownloadBytesLabel(
                progress: status?.progress ?? .init(receivedBytes: 0, expectedBytes: status?.version.size ?? -1)
            )
        case .paused:
            SourceDownloadBytesLabel(
                progress: status?.progress ?? .init(receivedBytes: 0, expectedBytes: status?.version.size ?? -1),
                isPaused: true
            )
        case .cancelling:
            Text("取消中...")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(1)
        default:
            EmptyView()
        }
    }
}

private struct SourceActionPill: View {
    let title: String
    var isEnabled = true

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? Color.sealAccent : Color.sealTextSecondary)
            .padding(.horizontal, 15)
            .frame(minWidth: 74, minHeight: 32)
            .background(isEnabled ? Color.sealAccent.opacity(0.11) : Color.sealHairline.opacity(0.4), in: Capsule())
    }
}

private struct SourceDownloadActionControl: View {
    let status: AppSourceDownloadStatus?
    var idleTitle = "获取"

    var body: some View {
        Group {
            switch status?.phase {
            case .downloading:
                if let progress = status?.progress?.fractionCompleted, progress > 0 {
                    ZStack {
                        Circle().strokeBorder(Color(uiColor: .systemGray5), lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(Color.sealAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .padding(1)
                            .animation(.linear(duration: 0.16), value: progress)
                    }
                    .frame(width: 28, height: 28)
                    .accessibilityLabel("暂停下载")
                } else {
                    waitingRing
                        .accessibilityLabel("正在下载，点按暂停")
                }
            case .preparing:
                waitingRing
                    .accessibilityLabel("正在准备下载")
            case .cancelling:
                actionPill("移除中")
            case .paused:
                actionPill("继续")
            case .ready:
                actionPill(status?.pluginKind == nil ? "导入" : "导出")
            case .needsAction, .failed:
                actionPill(status?.externalAction?.title ?? "重试")
            default:
                actionPill(idleTitle)
            }
        }
        .frame(minWidth: 74, minHeight: 44)
        .id(status?.phase)
        .transition(.identity)
        .contentShape(Rectangle())
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var waitingRing: some View {
        Group {
            if reduceMotion {
                waitingArc(angle: .degrees(-90))
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    waitingArc(angle: .degrees(360 * phase))
                }
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityElement(children: .ignore)
    }

    private func waitingArc(angle: Angle) -> some View {
        Circle()
            .trim(from: 0, to: 0.73)
            .stroke(Color.sealAccent.opacity(0.65), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .padding(1)
            .rotationEffect(angle)
    }

    private func actionPill(_ title: String) -> some View {
        SourceActionPill(title: title)
    }
}

private struct SourceDownloadCenterView: View {
    let viewModel: AppSourcesViewModel
    let appsViewModel: AppsViewModel
    let onImport: (AppSourceDownloadStatus) async -> String?
    let onLastImport: () -> Void

    var body: some View {
        SealDrawer(
            showsFooter: false,
            scrollsContent: false,
            heightTier: viewModel.sourceDownloadCount == 0 ? .compact : .expanded
        ) {
            SourceDownloadCenterContent(viewModel: viewModel, appsViewModel: appsViewModel, onImport: onImport, onLastImport: onLastImport)
        } footer: {
            EmptyView()
        }
    }
}

private struct SourceDownloadCenterContent: View {
    @Environment(\.dismiss) private var dismiss
    let viewModel: AppSourcesViewModel
    let appsViewModel: AppsViewModel
    let onImport: (AppSourceDownloadStatus) async -> String?
    let onLastImport: () -> Void
    @State private var isSelecting = false
    @State private var selectedIDs = Set<String>()
    @State private var isPreparingTransfer = false
    @State private var exportError: String?
    @State private var importingID: String?
    @State private var importError: String?
    #if DEBUG
    @State private var boxImportName: String?
    #endif
    @State private var pendingLiveExports: [URL] = []
    @State private var liveExportTotal = 0
    @State private var returnedFromLiveContainer = false
    @State private var leftForLiveContainer = false
    @State private var waitsForSealReturn = false
    @State private var confirmsDeletion = false
    @State private var isImportingSelection = false
    @State private var detailItem: AppSourceDownloadStatus?
    @State private var afterDetailsDismiss: (() -> Void)?
    @State private var pluginShare: SourcePluginShare?
    @State private var pluginsToQueue: SourcePluginShare?
    @State private var didQueuePlugins = false
    @State private var pluginShareError: String?

    private var isImporting: Bool {
        isImportingSelection || importingID != nil || viewModel.importingSourceDownloadID != nil
    }

    private struct DownloadRowIdentity: Hashable {
        let group: AppSourceDownloadGroup
        let id: String
    }

    private struct DownloadSection: Identifiable {
        let id: AppSourceDownloadGroup
        let itemIDs: [String]
    }

    private var isLiveExportQueued: Bool { !pendingLiveExports.isEmpty }

    private var exportTitle: String {
        if isPreparingTransfer { return "正在导出" }
        return isLiveExportQueued ? "继续导出 LiveContainer" : "导出 LiveContainer"
    }

    private var downloadIDs: Set<String> {
        Set(viewModel.sourceDownloadGroups.values.joined())
    }

    var body: some View {
        let groups = viewModel.sourceDownloadGroups
        let sections = AppSourceDownloadGroup.allCases.compactMap { group in
            groups[group].map { DownloadSection(id: group, itemIDs: $0) }
        }
        let itemIDs = Set(sections.flatMap(\.itemIDs))
        VStack(spacing: 12) {
            header(hasItems: !itemIDs.isEmpty)
            if itemIDs.isEmpty {
                ContentUnavailableView("暂无下载记录", systemImage: "tray.and.arrow.down",
                                       description: Text("从软件源获取的应用和插件会显示在这里。"))
                    .padding(.top, 34)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { section in
                            Text(section.id.rawValue)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.sealTextSecondary)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.horizontal, 14)
                                .padding(.top, 14)
                                .padding(.bottom, 4)
                            ForEach(section.itemIDs, id: \.self) { id in
                                SourceDownloadRowReader(id: id, viewModel: viewModel) { item in
                                    VStack(spacing: 0) {
                                        downloadRow(item)
                                        if id != section.itemIDs.last {
                                            Divider().padding(.leading, 74).padding(.trailing, 14)
                                        }
                                    }
                                    .transition(.identity)
                                }
                                .id(DownloadRowIdentity(group: section.id, id: id))
                            }
                        }
                    }
                    .padding(.bottom, 4)
                    .sealListCard(cornerRadius: 18)
                    .padding(.vertical, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .safeAreaInset(edge: .bottom, spacing: 6) {
                    if isSelecting { selectionActions }
                }
            }
        }
        .interactiveDismissDisabled(isPreparingTransfer || isImporting)
        .sourcePluginShare($pluginShare)
        .sheet(item: $pluginsToQueue) { share in
            SealDrawer(title: "选择待签名应用", closeTitle: "取消", showsFooter: false, onClose: {
                pluginsToQueue = nil
            }, heightTier: .standard) {
                let apps = appsViewModel.apps.filter(\.canEditPlugins)
                if apps.isEmpty {
                    Text("暂无可添加插件的待签名应用").foregroundStyle(.secondary)
                } else {
                    ForEach(apps, id: \.id) { app in
                        Button {
                            queuePlugins(share, for: app)
                        } label: {
                            Label(app.displayName, systemImage: "app")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .disabled(isPreparingTransfer)
                    }
                }
            } footer: { EmptyView() }
            .interactiveDismissDisabled(isPreparingTransfer)
        }
        .alert("已加入待注入清单", isPresented: $didQueuePlugins) {
            Button("完成", role: .cancel) {}
        }
        #if DEBUG
        .alert("已导入 Box", isPresented: Binding(
            get: { boxImportName != nil },
            set: { if !$0 { boxImportName = nil } }
        )) {
            Button("完成", role: .cancel) { boxImportName = nil }
        } message: {
            Text(boxImportName ?? "")
        }
        #endif

        .alert("插件操作未完成", isPresented: Binding(
            get: { pluginShareError != nil },
            set: { if !$0 { pluginShareError = nil } }
        )) {
            Button("好", role: .cancel) { pluginShareError = nil }
        } message: { Text(pluginShareError ?? "") }
        .sheet(item: $detailItem, onDismiss: {
            let next = afterDetailsDismiss
            afterDetailsDismiss = nil
            next?()
        }) { item in
            SourceDownloadProductDetail(
                item: item, viewModel: viewModel,
                isImporting: importingID == item.id,
                onAction: { performAction(id: item.id) }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if isPreparingTransfer && isLiveExportQueued {
                leftForLiveContainer = true
                returnedFromLiveContainer = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard leftForLiveContainer else { return }
            returnedFromLiveContainer = true
            advanceLiveExportAfterReturn()
        }
        .alert("无法导入 IPA", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("好", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .alert("无法导出到 LiveContainer", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("好", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        .onChange(of: itemIDs) { _, ids in
            selectedIDs.formIntersection(ids)
            if let item = detailItem, importingID != item.id, !ids.contains(item.id) { detailItem = nil }
            if ids.isEmpty && !isLiveExportQueued { endSelection() }
        }
    }

    @ViewBuilder
    private func header(hasItems: Bool) -> some View {
        if isSelecting {
            SealIPASelectionHeader(
                title: selectedIDs.isEmpty ? "选择下载项" : "\(selectedIDs.count) 项",
                allSelected: allSelected,
                canSelect: hasItems && !isLiveExportQueued,
                onToggleAll: toggleAll, onDone: endSelection
            )
            .disabled(isPreparingTransfer || isImporting)
        } else {
            HStack(spacing: 6) {
                Button { dismiss() } label: { SealIPAActionIcon("xmark") }
                    .buttonStyle(.plain)
                    .modifier(SealHeaderActionSurface())
                    .accessibilityLabel("关闭")
                    .disabled(isImporting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("下载中心")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                actionCapsule("选择") { isSelecting = true }
                    .disabled(!hasItems || isImporting)
                    .opacity(!hasItems ? 0 : 1)
                    .accessibilityHidden(!hasItems)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var selectionActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isLiveExportQueued && liveExportTotal > 1 {
                Text("还有 \(pendingLiveExports.count) 项。导入后返回 Seal 继续。")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
            }
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    if !selectedPlugins.isEmpty {
                        Menu {
                            Button("添加到待签名应用", systemImage: "plus.app") {
                                choosePluginTarget(selectedPlugins)
                            }
                            Button("分享插件", systemImage: "square.and.arrow.up") {
                                sharePlugins(selectedPlugins)
                            }
                        } label: {
                            selectionActionLabel("插件", icon: "puzzlepiece")
                        }
                        .disabled(isPreparingTransfer || isLiveExportQueued)
                    }
                    if selectedPlugins.isEmpty || !selectedReadyItems.isEmpty || isLiveExportQueued {
                        Button(action: exportSelected) {
                            selectionActionLabel(exportTitle, icon: "arrow.up.right.square")
                        }
                        .accessibilityLabel(isLiveExportQueued ? "继续导出到 LiveContainer" : "导出到 LiveContainer")
                        .disabled(isPreparingTransfer || (selectedReadyItems.isEmpty && !isLiveExportQueued))
                        Button(action: importSelectedItems) {
                            selectionActionLabel(isImportingSelection ? "正在导入" : "导入待安装", icon: "tray.and.arrow.down")
                        }
                        .disabled(isPreparingTransfer || selectedReadyItems.isEmpty || isLiveExportQueued)
                    }
                }
                .foregroundStyle(Color.sealAccent)
                .buttonStyle(.plain)
                .modifier(SealHeaderActionSurface(isGrouped: true))

                Spacer(minLength: 0)
                Button(role: .destructive) { confirmsDeletion = true } label: {
                    SealIPAActionIcon("trash")
                }
                .accessibilityLabel("删除")
                .foregroundStyle(Color.sealDanger)
                .buttonStyle(.plain)
                .modifier(SealHeaderActionSurface())
                .disabled(selectedIDs.isEmpty || isPreparingTransfer || isLiveExportQueued)
                .confirmationDialog("删除所选的 \(selectedIDs.count) 项？", isPresented: $confirmsDeletion, titleVisibility: .visible) {
                    Button("删除", role: .destructive, action: removeSelected)
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(deletionMessage)
                }
            }
        }
        .padding(.vertical, 6)
        .disabled(isImporting)
    }

    private func selectionActionLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 12)
            .frame(minHeight: SealHeaderAction.diameter)
            .contentShape(Rectangle())
    }

    private func downloadRow(_ item: AppSourceDownloadStatus) -> some View {
        HStack(spacing: 12) {
            Button {
                if isSelecting {
                    if selectedIDs.remove(item.id) == nil { selectedIDs.insert(item.id) }
                } else {
                    detailItem = item
                }
            } label: {
                HStack(spacing: 12) {
                    if isSelecting { SealIPASelectionMark(selected: selectedIDs.contains(item.id)) }
                    SourceRemoteIcon(
                        url: item.app.iconURL, fallbackURL: item.source.iconURL, size: 48, cornerRadius: 14,
                        fallback: Image(systemName: "seal.fill").foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.sealAccent)
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(item.app.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                                .layoutPriority(1)
                            if let version = item.version.displayVersion {
                                Text("v\(version)").font(.caption).foregroundStyle(Color.sealTextSecondary).lineLimit(1)
                            }
                        }
                        downloadRowSubtitle(item)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isImporting || (isSelecting && isLiveExportQueued))
            .accessibilityLabel("\(item.app.name)，\(statusDescription(item))")
            .accessibilityAddTraits(isSelecting && selectedIDs.contains(item.id) ? .isSelected : [])

            if !isSelecting {
                Button { performAction(id: item.id) } label: {
                    if importingID == item.id {
                        ProgressView().frame(minWidth: 74, minHeight: 44)
                            .accessibilityLabel("正在导入")
                    } else {
                        SourceDownloadActionControl(status: item)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("source-download-action-\(item.id)")
                .disabled(isImporting || item.phase == .preparing || item.phase == .cancelling)
            }
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contextMenu {
            if !isSelecting {
                if item.phase == .ready, item.localURL != nil, item.pluginKind != nil {
                    Button("添加到待签名应用", systemImage: "plus.app") { choosePluginTarget([item]) }
                        .disabled(isPreparingTransfer || isImporting)
                }
                #if DEBUG
                if item.phase == .ready, item.pluginKind == nil, item.localURL != nil {
                    Button("导入 Box") { importDownloadIntoBox(id: item.id) }
                        .disabled(isPreparingTransfer || isImporting)
                }
                #endif
                Button("移除下载记录", systemImage: "trash", role: .destructive) {
                    viewModel.removeSourceDownload(id: item.id)
                }
                .disabled(isImporting)
            }
        }
    }

    @ViewBuilder
    private func downloadRowSubtitle(_ item: AppSourceDownloadStatus) -> some View {
        Group {
            switch item.phase {
            case .ready:
                if let size = item.progress?.receivedBytes, size > 0 {
                    Text(size.sealFormattedByteCount)
                } else if let size = item.version.size, size > 0 {
                    Text(size.sealFormattedByteCount)
                } else {
                    Text("可导入")
                }
            case .paused:
                if let progress = item.progress, progress.receivedBytes > 0 {
                    Text("已暂停 · \(progress.receivedText)\(progress.expectedText.map { " / \($0)" } ?? "")")
                        .monospacedDigit()
                } else {
                    Text("已暂停")
                }
            case .failed:
                Text(item.message ?? "下载失败，可重试").foregroundStyle(Color.sealDanger)
            case .needsAction:
                Text(item.externalAction?.title ?? "待继续")
            default:
                SourceDownloadStateText(status: item)
            }
        }
        .font(.caption)
        .foregroundStyle(Color.sealTextSecondary)
        .lineLimit(item.phase == .failed ? 2 : 1)
    }

    private func statusDescription(_ item: AppSourceDownloadStatus) -> String {
        switch item.phase {
        case .preparing: "正在准备下载..."
        case .downloading: "正在下载中..."
        case .paused: "已暂停"
        case .ready: "已下载 · 待导入"
        case .needsAction: item.externalAction?.title ?? "待继续"
        case .failed: item.message ?? "下载失败，可重试"
        case .cancelling: "取消中..."
        }
    }

    #if DEBUG
    private func importDownloadIntoBox(id: String) {
        guard !isImporting, !isPreparingTransfer,
              let item = viewModel.sourceDownloadStatus(id: id), item.phase == .ready,
              item.pluginKind == nil, let url = item.localURL else { return }
        importingID = id
        Task { @MainActor in
            defer { importingID = nil }
            do {
                boxImportName = try await BoxLibrary.shared.importIPA(url).name
            } catch {
                importError = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
    }
    #endif

    private func performAction(id: String) {
        guard let item = viewModel.sourceDownloadStatus(id: id), !isImporting else { return }
        switch item.phase {
        case .preparing, .cancelling: break
        case .downloading: viewModel.pauseSourceDownload(id: item.id)
        case .paused: viewModel.resumeSourceDownload(id: item.id)
        case .needsAction, .failed:
            if item.externalAction != nil { openSourceDownloadAction(item) }
            else { viewModel.retrySourceDownload(id: item.id, onAccessRequired: openSourceDownloadAction) }
        case .ready:
            guard item.localURL != nil, !isImporting else { return }
            if item.pluginKind != nil {
                if detailItem?.id == item.id {
                    afterDetailsDismiss = { sharePlugins([item]) }
                    detailItem = nil
                } else {
                    sharePlugins([item])
                }
                return
            }
            importingID = item.id
            Task {
                let error = await onImport(item)
                importingID = nil
                let showPending = !viewModel.hasReadySourceDownloads
                let finish = {
                    if let error {
                        importError = error
                    } else if showPending {
                        onLastImport()
                    }
                }
                if detailItem?.id == item.id {
                    afterDetailsDismiss = finish
                    detailItem = nil
                } else {
                    finish()
                }
            }
        }
    }

    private func openSourceDownloadAction(_ item: AppSourceDownloadStatus) {
        guard detailItem.map({ $0.id == item.id }) ?? true else { return }
        if item.isWebsiteOnly { detailItem = nil }
        viewModel.openSourceDestination(item) { importError = $0 }
    }

    private func importSelectedItems() {
        let items = selectedReadyItems
        guard !isImporting, !isLiveExportQueued, !items.isEmpty else { return }
        isImportingSelection = true
        Task {
            var failures: [String] = []
            for item in items {
                importingID = item.id
                if let error = await onImport(item) {
                    failures.append("\(item.app.name) · \(error)")
                }
            }
            importingID = nil
            isImportingSelection = false
            if failures.isEmpty {
                endSelection()
                if !viewModel.hasReadySourceDownloads { onLastImport() }
            } else {
                importError = failures.joined(separator: "\n")
            }
        }
    }

    private var allSelected: Bool {
        !selectedIDs.isEmpty && selectedIDs == downloadIDs
    }

    private var selectedDownloads: [AppSourceDownloadStatus] {
        AppSourceDownloadGroup.allCases.flatMap { group in
            (viewModel.sourceDownloadGroups[group] ?? []).compactMap { id in
                selectedIDs.contains(id) ? viewModel.sourceDownloadStatus(id: id) : nil
            }
        }
    }

    private var selectedReadyItems: [AppSourceDownloadStatus] {
        selectedCompletedDownloads.filter { $0.pluginKind == nil }
    }

    private var selectedPlugins: [AppSourceDownloadStatus] {
        selectedCompletedDownloads.filter { $0.pluginKind != nil }
    }

    private var selectedCompletedDownloads: [AppSourceDownloadStatus] {
        (viewModel.sourceDownloadGroups[.ready] ?? []).compactMap { id in
            guard selectedIDs.contains(id), let status = viewModel.sourceDownloadStatus(id: id),
                  status.localURL != nil else { return nil }
            return status
        }
    }

    private func choosePluginTarget(_ items: [AppSourceDownloadStatus]) {
        guard !isPreparingTransfer else { return }
        isPreparingTransfer = true
        Task {
            defer { isPreparingTransfer = false }
            do { pluginsToQueue = try await SourcePluginShare.prepare(items) }
            catch { pluginShareError = error.localizedDescription }
        }
    }

    private func queuePlugins(_ share: SourcePluginShare, for app: AppRecord) {
        guard !isPreparingTransfer else { return }
        isPreparingTransfer = true
        Task {
            defer { isPreparingTransfer = false }
            do {
                try await appsViewModel.queueDownloadedPlugins(share.files, for: app)
                pluginsToQueue = nil
                didQueuePlugins = true
            } catch {
                pluginsToQueue = nil
                if let failure = error as? ImportFailure {
                    pluginShareError = failure.userMessage
                    await appsViewModel.logPluginFailure(operation: "添加", failure: failure)
                } else {
                    pluginShareError = error.localizedDescription
                }
            }
        }
    }

    private func sharePlugins(_ items: [AppSourceDownloadStatus]) {
        guard !isPreparingTransfer else { return }
        isPreparingTransfer = true
        Task {
            defer { isPreparingTransfer = false }
            do { pluginShare = try await SourcePluginShare.prepare(items) }
            catch { pluginShareError = error.localizedDescription }
        }
    }

    private var deletionMessage: String {
        var ipas = 0, plugins = 0, active = 0, records = 0, cancelling = 0
        for item in selectedDownloads {
            switch item.phase {
            case .ready where item.pluginKind != nil: plugins += 1
            case .ready: ipas += 1
            case .preparing, .downloading, .paused: active += 1
            case .failed, .needsAction: records += 1
            case .cancelling: cancelling += 1
            }
        }
        let files = [
            ipas > 0 ? "\(ipas) 个 IPA" : nil,
            plugins > 0 ? "\(plugins) 个插件" : nil
        ].compactMap { $0 }.joined(separator: "、")
        return [
            files.isEmpty ? nil : "删除 \(files)",
            active > 0 ? "取消 \(active) 个未完成的下载" : nil,
            records > 0 ? "移除 \(records) 条下载记录" : nil,
            cancelling > 0 ? "\(cancelling) 项正在取消" : nil
        ].compactMap { $0 }.joined(separator: "，") + "。"
    }

    private func toggleAll() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectedIDs = allSelected ? [] : downloadIDs
        }
    }

    private func actionCapsule(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon) }
                Text(title).lineLimit(1).minimumScaleFactor(0.75)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 10)
            .frame(minHeight: SealHeaderAction.diameter)
            .contentShape(Rectangle())
        }
        .foregroundStyle(Color.sealAccent)
        .buttonStyle(.plain)
        .modifier(SealHeaderActionSurface())
    }

    private func exportSelected() {
        guard !isPreparingTransfer else { return }
        if !isLiveExportQueued {
            var seen = Set<URL>()
            pendingLiveExports = selectedReadyItems.compactMap(\.localURL).filter { seen.insert($0).inserted }
            liveExportTotal = pendingLiveExports.count
        }
        guard let file = pendingLiveExports.first else { return }
        isPreparingTransfer = true
        leftForLiveContainer = false
        returnedFromLiveContainer = false
        waitsForSealReturn = false
        Task {
            defer {
                isPreparingTransfer = false
                advanceLiveExportAfterReturn()
            }
            do {
                try await LiveContainerIPAExport.open(file)
                guard pendingLiveExports.first == file else { return }
                pendingLiveExports.removeFirst()
                if pendingLiveExports.isEmpty {
                    endSelection()
                } else {
                    waitsForSealReturn = true
                }
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func advanceLiveExportAfterReturn() {
        guard waitsForSealReturn, returnedFromLiveContainer, !isPreparingTransfer else { return }
        exportSelected()
    }

    private func endSelection() {
        pendingLiveExports.removeAll()
        liveExportTotal = 0
        leftForLiveContainer = false
        returnedFromLiveContainer = false
        waitsForSealReturn = false
        selectedIDs.removeAll()
        isSelecting = false
    }

    private func removeSelected() {
        viewModel.removeSourceDownloads(ids: selectedIDs)
        endSelection()
    }
}

private struct SourceDownloadRowReader<Row: View>: View {
    let id: String
    let viewModel: AppSourcesViewModel
    @ViewBuilder let row: (AppSourceDownloadStatus) -> Row

    var body: some View {
        if let status = viewModel.sourceDownloadStatus(id: id) {
            row(status)
        }
    }
}

private struct SourceDownloadProductDetail: View {
    let item: AppSourceDownloadStatus
    let viewModel: AppSourcesViewModel
    let isImporting: Bool
    let onAction: () -> Void

    var body: some View {
        let status = viewModel.sourceDownloadStatus(id: item.id)
        let isImporting = isImporting || viewModel.importingSourceDownloadID == item.id
        SourceAppProductDetailView(
            app: item.app, sourceIconURL: item.source.iconURL, sourceURL: item.source.url,
            sourceFormat: item.source.sourceFormat, unlockURL: nil,
            availability: (false, status != nil),
            displayedVersion: item.version, downloadStatus: status,
            isDownloadActionInProgress: isImporting,
            onDownload: { _ in onAction() }
        )
        .interactiveDismissDisabled(isImporting)
    }
}

struct SourceAnnouncementTextView: View {
    let text: String
    var font: Font = .subheadline
    var color: Color? = .sealTextSecondary

    var body: some View {
        let blocks = AppSourcePublishedAccess.announcementBlocks(text)
        VStack(spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let content):
                    Text(verbatim: content)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                case .horizontalRule:
                    GeometryReader { geometry in
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0.5))
                            path.addLine(to: CGPoint(x: geometry.size.width, y: 0.5))
                        }
                        .stroke((color ?? .sealTextSecondary).opacity(0.65),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
                        .frame(maxWidth: 148)
                        .frame(height: 1)
                        .padding(.vertical, 7)
                        .accessibilityHidden(true)
                }
            }
        }
        .font(font)
        .foregroundStyle(color ?? Color.primary)
        .frame(maxWidth: .infinity)
    }
}

private struct SourceNewsCard: View {
    let item: AppSourceNewsItem

    private var caption: String {
        removingDuplicateSourceNoticeLines(item.caption ?? "", alreadyShown: item.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            if !caption.isEmpty {
                SourceAnnouncementTextView(
                    text: caption,
                    font: .footnote,
                    color: .sealTextSecondary
                )
            }
            if let date = item.date {
                Text(beijingSourceDate(date))
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 两侧留等宽空间，让正文相对卡片居中。
        .padding(.horizontal, 32)
        .padding(.vertical, 12)
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .padding(.trailing, 12)
        }
        .sealListCard(cornerRadius: 20)
    }
}

/// 无外链、无关联应用的源公告点开后的正文抽屉。
private struct SourceNewsDetailDrawer: View {
    @Environment(\.dismiss) private var dismiss
    let item: AppSourceNewsItem

    var body: some View {
        SealDrawer(
            title: item.title,
            showsFooter: false,
            onClose: { dismiss() },
            heightTier: .standard
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if let imageURL = item.imageURL {
                    AsyncImage(url: imageURL) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            Color.sealAccent.opacity(0.12)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if let date = item.date {
                    Text(beijingSourceDate(date))
                        .font(.caption)
                        .foregroundStyle(Color.sealTextSecondary)
                }
                let caption = removingDuplicateSourceNoticeLines(item.caption ?? "", alreadyShown: item.title)
                if !caption.isEmpty {
                    SourceAnnouncementTextView(text: caption)
                }
            }
        } footer: {
            EmptyView()
        }
        .sealReadableWidth()
    }
}

private struct SourceCatalogAppDetailSheet: View {
    @ObservedObject var viewModel: AppSourcesViewModel
    let source: AppSourceSubscription
    let initialApp: AppSourceApp
    let displayedVersion: AppSourceVersion?
    let isInMaintenance: Bool
    let onOpenDevice: () -> Void
    let onDownload: (AppSourceApp, AppSourceSubscription, AppSourceVersion) -> Void
    @State private var showsUnlock = false

    var body: some View {
        let current = viewModel.source(id: source.id) ?? source
        let app = initialApp.matchingSourceEntry(in: current.apps) ?? initialApp
        SourceAppProductDetailView(
            app: app,
            sourceIconURL: current.iconURL, sourceURL: current.url,
            sourceFormat: current.sourceFormat,
            unlockURL: current.accessURL(for: app) ?? current.webRedemptionURL,
            availability: viewModel.canRequestSourceDownload(for: app, from: current) ? (false, true) : nil,
            displayedVersion: displayedVersion,
            downloadStatus: viewModel.sourceDownloadStatus(for: app, from: current),
            isDownloadActionInProgress: viewModel.importingSourceDownloadID == AppSourceDownloadStatus.key(app: app, source: current),
            isInMaintenance: isInMaintenance,
            onDownload: { onDownload(app, current, $0) },
            onUnlock: { showsUnlock = true }
        )
        .sheet(isPresented: $showsUnlock) {
            SourceCardUnlockSheet(
                app: app, source: current, viewModel: viewModel,
                onOpenDevice: onOpenDevice
            )
            .presentationDragIndicator(.visible)
            .sealSheetBackground()
        }
    }
}

struct SourceAppProductDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let app: AppSourceApp
    let sourceIconURL: URL?
    var sourceURL: URL? = nil
    let sourceFormat: AppSourceFormat?
    let unlockURL: URL?
    var lockedAccessDescriptionOverride: String? = nil
    var availability: (locked: Bool, downloadable: Bool)? = nil
    var displayedVersion: AppSourceVersion? = nil
    var downloadStatus: AppSourceDownloadStatus? = nil
    var isDownloadActionInProgress = false
    var isInMaintenance = false
    var onDownload: ((AppSourceVersion) -> Void)? = nil
    var onUnlock: (() -> Void)? = nil

    @State private var selectedVersion: AppSourceVersion?
    @State private var showsFullDescription = false

    private var version: AppSourceVersion? {
        if hasActiveVersion, let status = downloadStatus { return status.version }
        guard let chosen = selectedVersion ?? displayedVersion else {
            return isLocked ? app.selectedVersion
                : (app.compatibleVersions.first { $0.hasAcquisition(relativeTo: sourceURL) } ?? app.selectedVersion)
        }
        let versions = app.compatibleVersions
        return versions.first { $0 == chosen } ?? versions.first { $0.matchesSelectedDownload(chosen) } ?? app.selectedVersion
    }

    private var isLocked: Bool { availability?.locked ?? app.isLocked }
    private var externalAction: AppSourceExternalAction? {
        version?.externalAction(relativeTo: sourceURL) ?? currentDownload?.externalAction
    }
    private var canDownload: Bool {
        externalAction != nil || (availability?.downloadable ?? (version?.hasAcquisition(relativeTo: sourceURL) == true))
    }

    private var currentDownload: AppSourceDownloadStatus? {
        downloadStatus?.displayed(for: version)
    }

    private var hasActiveVersion: Bool {
        downloadStatus?.locksVersion == true
    }


    private var distinctVersionNotes: String? {
        guard let notes = version?.localizedDescription else { return nil }
        guard let description = app.localizedDescription else { return notes }
        if description == notes { return nil }
        return normalizedDescription(description) == normalizedDescription(notes) ? nil : notes
    }

    private func normalizedDescription(_ value: String) -> String {
        value
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
    }

    private func isIPadScreenshot(_ screenshot: AppSourceScreenshot) -> Bool {
        (screenshot.device ?? "").localizedCaseInsensitiveContains("ipad")
    }

    /// 解析阶段已给分组截图打上 iPhone / iPad 标记；这里按当前设备挑一组。
    /// iPad 上没有专用图时回退到 iPhone 图，反之亦然，避免整块消失。
    private var displayedScreenshots: [AppSourceScreenshot] {
        let ipadScreenshots = app.screenshots.filter(isIPadScreenshot)
        let otherScreenshots = app.screenshots.filter { isIPadScreenshot($0) == false }
        if UIDevice.current.userInterfaceIdiom == .pad {
            return ipadScreenshots.isEmpty ? (otherScreenshots.isEmpty ? app.screenshots : otherScreenshots) : ipadScreenshots
        }
        return otherScreenshots.isEmpty ? app.screenshots : otherScreenshots
    }

    private var screenshotCardSize: CGSize {
        horizontalSizeClass == .regular
            ? CGSize(width: 260, height: 347)
            : CGSize(width: 210, height: 300)
    }

    private var lockedAccessDescription: String {
        if let lockedAccessDescriptionOverride { return lockedAccessDescriptionOverride }
        if let requirement = app.patreonRequirement {
            guard let pledge = requirement.pledge else {
                return "此应用仅向 Patreon 支持者开放。完成源方授权后，返回并刷新应用源。"
            }
            let currencyCode = requirement.currency ?? "USD"
            let formatter = NumberFormatter()
            formatter.numberStyle = .currency
            formatter.currencyCode = currencyCode
            let amount = formatter.string(from: NSNumber(value: pledge)) ?? "\(pledge) \(currencyCode)"
            return "此应用仅向 Patreon 支持者开放，最低支持金额为每月 \(amount)。完成授权后，返回并刷新应用源。"
        }

        return unlockURL == nil
            ? "此应用需要源提供方授权；当前源未提供解锁入口，请查看源说明或联系源提供者。"
            : "源站确认授权后，Seal 会自动更新应用状态。"
    }

    var body: some View {
        SealDrawer(
            title: "应用详情",
            showsFooter: false,
            onClose: { dismiss() },
            heightTier: .expanded
        ) {
            productDetails
        } footer: {
            EmptyView()
        }
    }

    private var productDetails: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            productHeader

            if let description = app.localizedDescription, description != app.subtitle {
                appIntroduction(description)
            }
            let screenshots = displayedScreenshots
            if screenshots.isEmpty == false {
                VStack(alignment: .leading, spacing: 10) {
                    Text("应用截图").font(.headline)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(screenshots) { screenshot in
                                AsyncImage(url: screenshot.url) { phase in
                                    if case .success(let image) = phase {
                                        image.resizable().scaledToFit()
                                    } else {
                                        RoundedRectangle(cornerRadius: 14)
                                            .fill(Color.sealSurfaceElevated)
                                            .overlay(ProgressView())
                                    }
                                }
                                .aspectRatio(screenshotCardSize.width / screenshotCardSize.height, contentMode: .fit)
                                .containerRelativeFrame(.horizontal) { length, _ in
                                    min(screenshotCardSize.width, length * 0.86)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }
                }
            }

            if let notes = distinctVersionNotes {
                SourceMetadataSection(title: "版本说明", text: notes)
            }

            let disclosedEntitlements = app.appPermissions?.entitlements ?? []
            if app.permissions.isEmpty == false
                || app.appPermissions?.privacy.isEmpty == false
                || disclosedEntitlements.isEmpty == false {
                VStack(alignment: .leading, spacing: 8) {
                    Text("系统权限说明").font(.headline)
                    ForEach(app.permissions) { permission in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(permissionTitle(permission.type))
                                .font(.subheadline.weight(.medium))
                            Text(permission.usageDescription)
                                .font(.footnote)
                                .foregroundStyle(Color.sealTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                    if let privacy = app.appPermissions?.privacy {
                        ForEach(privacy.keys.sorted(), id: \.self) { key in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(privacyTitle(key))
                                    .font(.subheadline.weight(.medium))
                                Text(privacy[key] ?? "")
                                    .font(.footnote)
                                    .foregroundStyle(Color.sealTextSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                    }
                    if disclosedEntitlements.isEmpty == false {
                        Text("应用能力")
                            .font(.subheadline.weight(.medium))
                            .padding(.top, 4)
                        ForEach(Array(disclosedEntitlements.enumerated()), id: \.offset) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entitlementTitle(item.element))
                                    .font(.subheadline.weight(.medium))
                                Text(item.element)
                                    .font(.footnote)
                                    .foregroundStyle(Color.sealTextSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .sealListCard(cornerRadius: 20)
            }

            if isLocked {
                SourceMetadataSection(
                    title: "获取状态",
                    text: lockedAccessDescription
                )
            } else if !canDownload {
                SourceMetadataSection(title: "获取状态", text: "此源暂未提供可下载的 IPA。")
            }

            VStack(spacing: 0) {
                if let developer = app.developerName {
                    SourceMetadataRow(title: "开发者", value: developer)
                }
                if let category = displayableSourceCategory(app.category, sourceFormat: sourceFormat) {
                    SourceMetadataRow(title: "分类", value: category)
                }
                if let version = version?.buildVersion {
                    SourceMetadataRow(title: "构建版本", value: version)
                }
                if let storeID = app.marketplaceID, !storeID.isEmpty {
                    SourceMetadataRow(title: "商店编号", value: storeID)
                }
            }
            .sealListCard(cornerRadius: 20)
        }
    }

    @ViewBuilder
    private var productHeader: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                SourceRemoteIcon(
                    url: app.iconURL,
                    fallbackURL: sourceIconURL,
                    size: 56,
                    cornerRadius: 15,
                    fallback: Image(systemName: "seal.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                VStack(alignment: .leading, spacing: 5) {
                    Text(app.name).font(.title3.weight(.semibold)).lineLimit(2)
                    versionMetadata
                    if let progress = currentDownload?.progress {
                        SourceDownloadBytesLabel(progress: progress)
                    }
                    if let subtitle = app.subtitle {
                        Text(subtitle).font(.subheadline).foregroundStyle(Color.sealTextSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            detailPrimaryAction
        }
        .padding(.vertical, 8)
    }

    private func appIntroduction(_ description: String) -> some View {
        let canExpand = description.count > 110 || description.filter(\.isNewline).count > 3
        return VStack(alignment: .leading, spacing: 8) {
            Text("应用介绍").font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .lineLimit(canExpand && !showsFullDescription ? 4 : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
            if canExpand {
                Button(showsFullDescription ? "收起" : "展开") { showsFullDescription.toggle() }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.sealAccent)
            }
        }
        .padding(16)
        .sealListCard(cornerRadius: 20)
    }

    private var versionMetadata: some View {
        let size = version?.size.flatMap { $0 > 0 ? $0.sealFormattedByteCount : nil }
        let date = sourceVersionDateLabel(version?.date)
        let details = [size, date].compactMap { $0 }.joined(separator: " · ")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                versionPicker
                if !details.isEmpty {
                    Text("· " + details).fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                versionPicker
                if !details.isEmpty { Text(details) }
            }
        }
        .font(.footnote)
        .foregroundStyle(Color.sealTextSecondary)
    }

    @ViewBuilder
    private var versionPicker: some View {
        if app.compatibleVersions.count > 1, !hasActiveVersion {
            SourceVersionMenu(versions: app.compatibleVersions, selected: version, canSelect: {
                isLocked || availability?.downloadable == true || $0.hasAcquisition(relativeTo: sourceURL)
            }) { selectedVersion = $0 }
            .font(.footnote)
        } else {
            Text(version?.pickerTitle ?? "版本未知").font(.footnote.weight(.medium)).foregroundStyle(Color.sealTextSecondary)
        }
    }

    @ViewBuilder
    private var detailPrimaryAction: some View {
        if isInMaintenance {
            Button {} label: {
                SourceActionPill(title: SealAppCollectionMaintenance.waitingTitle, isEnabled: false)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(true)
        } else if isLocked, currentDownload == nil, let onUnlock {
            Button(action: onUnlock) {
                SourceActionPill(title: "解锁")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
        } else if let version, let onDownload {
            Button { onDownload(version) } label: {
                if isDownloadActionInProgress {
                    ProgressView()
                        .frame(minWidth: 74, minHeight: 44)
                        .accessibilityLabel("正在导入")
                } else {
                    SourceDownloadActionControl(
                        status: currentDownload,
                        idleTitle: externalAction?.title ?? (canDownload ? "获取" : "暂无下载")
                    )
                }
            }
            .buttonStyle(.plain)
            .disabled(isDownloadActionInProgress || currentDownload?.phase == .preparing || currentDownload?.phase == .cancelling
                      || (currentDownload == nil && !canDownload))
            .opacity(currentDownload == nil && !canDownload ? 0.5 : 1)
        }
    }

    private func permissionTitle(_ value: String) -> String {
        let names = [
            "photos": "照片", "camera": "相机", "location": "定位", "contacts": "通讯录",
            "reminders": "提醒事项", "music": "媒体资料库", "microphone": "麦克风",
            "speech-recognition": "语音识别", "background-audio": "后台音频", "background-fetch": "后台刷新",
            "bluetooth": "蓝牙", "network": "网络", "calendars": "日历", "faceid": "面容 ID",
            "siri": "Siri", "motion": "运动与健身"
        ]
        return names[value.lowercased()] ?? value
    }

    private func privacyTitle(_ key: String) -> String {
        let labels: [(String, String)] = [
            ("Camera", "相机"), ("Microphone", "麦克风"), ("Location", "定位"),
            ("PhotoLibrary", "照片"), ("Contacts", "通讯录"), ("Calendars", "日历"),
            ("Bluetooth", "蓝牙"), ("FaceID", "面容 ID"), ("SpeechRecognition", "语音识别"),
            ("Motion", "运动与健身")
        ]
        if let label = labels.first(where: { key.localizedCaseInsensitiveContains($0.0) })?.1 {
            return label
        }
        return "其他权限"
    }

    private func entitlementTitle(_ value: String) -> String {
        let names = [
            "application-identifier": "应用标识",
            "com.apple.developer.team-identifier": "开发者团队标识",
            "keychain-access-groups": "钥匙串共享组",
            "com.apple.security.application-groups": "应用组共享",
            "aps-environment": "推送通知环境",
            "get-task-allow": "开发调试权限",
            "com.apple.developer.associated-domains": "关联域名",
            "com.apple.developer.networking.wifi-info": "读取 Wi-Fi 信息",
            "com.apple.developer.siri": "Siri",
            "com.apple.developer.healthkit": "健康数据"
        ]
        return names[value] ?? value
    }
}

func beijingSourceDate(_ rawValue: String) -> String {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.isEmpty == false else { return rawValue }
    let beijing = TimeZone(identifier: "Asia/Shanghai")
        ?? TimeZone(secondsFromGMT: 8 * 60 * 60)
        ?? .gmt

    let isoOptions: [ISO8601DateFormatter.Options] = [
        [.withInternetDateTime, .withFractionalSeconds],
        [.withInternetDateTime]
    ]
    for options in isoOptions {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = options
        if let date = parser.date(from: trimmed) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = beijing
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.string(from: date)
        }
    }

    for pattern in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = beijing
        parser.dateFormat = pattern
        if let date = parser.date(from: trimmed) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = beijing
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.string(from: date)
        }
    }

    return rawValue
}

struct SourceFeedDateParser {
    private let fractionalISO8601: ISO8601DateFormatter
    private let plainISO8601: ISO8601DateFormatter
    private let fallback: [DateFormatter]

    init() {
        fractionalISO8601 = ISO8601DateFormatter()
        fractionalISO8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        plainISO8601 = ISO8601DateFormatter()
        plainISO8601.formatOptions = [.withInternetDateTime]
        fallback = [
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXXXX",
            "yyyy-MM-dd'T'HH:mm:ss.SSS",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd",
            "yyyy/MM/dd"
        ].map { pattern in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = pattern
            return formatter
        }
    }

    func date(from rawValue: String) -> Date? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.count == 10, let date = fallback.last?.date(from: trimmed) { return date }
        if let date = fractionalISO8601.date(from: trimmed) { return date }
        if let date = plainISO8601.date(from: trimmed) { return date }
        for formatter in fallback {
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }
}

@MainActor
private enum SourceVersionDates {
    static let parser = SourceFeedDateParser()
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy/MM/dd"
        return formatter
    }()
    static let labels: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 512
        return cache
    }()
}

@MainActor
func sourceVersionDateLabel(_ rawValue: String?) -> String? {
    guard let rawValue, !rawValue.isEmpty else { return nil }
    if let label = SourceVersionDates.labels.object(forKey: rawValue as NSString) {
        return label.length == 0 ? nil : label as String
    }
    let label = SourceVersionDates.parser.date(from: rawValue).map(SourceVersionDates.formatter.string(from:))
    if rawValue.utf8.count <= 128 {
        SourceVersionDates.labels.setObject((label ?? "") as NSString, forKey: rawValue as NSString)
    }
    return label
}

private struct SourceMetadataSection: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sealListCard(cornerRadius: 20)
    }
}

private struct SourceMetadataRow: View {
    let title: String
    let value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(Color.sealTextSecondary)
            Spacer(minLength: 8)
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

private struct SourceCardUnlockSheet: View {
    private struct AccessPage: Identifiable {
        let url: URL
        let isOfficialPurchase: Bool
        var id: URL { url }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    let app: AppSourceApp?
    let source: AppSourceSubscription
    @ObservedObject var viewModel: AppSourcesViewModel
    let onOpenDevice: () -> Void

    @State private var cardCode = ""
    @State private var waitingForExternalReturn = false
    @State private var didLeaveForExternalPage = false
    @ObservedObject private var binding = DeviceBindingController.shared
    @State private var deviceUDID: String?
    @State private var checkingPurchase = false
    @State private var copied = false
    @State private var errorMessage: String?
    @State private var redemptionResult: SourceCardRedemptionResult?
    @State private var isSubmitting = false
    @State private var isCheckingAuthorization = false
    @State private var needsAuthorizationRefresh = false
    @State private var accessPage: AccessPage?
    private var isVisitingAccessPage: Bool { accessPage != nil || waitingForExternalReturn }
    private var isRenewal: Bool { app == nil }
    private var purchaseTitle: String { isRenewal ? "续费" : "获取卡密" }
    private var isOfficial: Bool { SealOfficialSourceEndpoint.matchesCatalog(source.url) }
    private var supportsInAppRedemption: Bool {
        isOfficial || source.cardUnlockEndpoint(for: app) != nil
    }
    private let obtainURL: URL?
    private let redemptionPage: URL?
    private let sourceSite: URL?
    private var providerGuide: URL? {
        guard AppSourceProvider(catalogURL: source.url) == .sign91 else { return nil }
        return URL(string: "https://blog.91ios.fun/579.html")
    }

    init(app: AppSourceApp?, source: AppSourceSubscription, viewModel: AppSourcesViewModel,
         onOpenDevice: @escaping () -> Void) {
        self.app = app
        self.source = source
        self.viewModel = viewModel
        self.onOpenDevice = onOpenDevice
        obtainURL = SealOfficialSourceEndpoint.matchesCatalog(source.url)
            ? SealOfficialSourceEndpoint.buyURL : source.purchasePage(for: app)
        redemptionPage = source.redemptionPage(for: app)
        sourceSite = app?.patreonRequirement?.accessURL ?? source.patreonURL ?? source.sourceSite
    }

    private var codeIsEmpty: Bool { cardCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        SealDrawer(title: isRenewal ? "续费与兑换" : "解锁应用", onClose: { dismiss() }, heightTier: .compact) {
            VStack(alignment: .leading, spacing: 14) {
                if let deviceUDID, !deviceUDID.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("设备 UDID").font(.subheadline.weight(.semibold))
                            Spacer()
                            Button(action: copyUDID) {
                                Label(copied ? "已复制" : "复制 UDID",
                                      systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .labelStyle(.iconOnly)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.sealAccent)
                        }
                        Text(deviceUDID)
                            .font(.footnote.monospaced())
                            .sealBackgroundPrivacy()
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                } else if isOfficial {
                    Text("请先绑定设备或完成配对。")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                    DeviceBindingButton { title in Text(title).font(.subheadline.weight(.medium)) }
                } else {
                    Text("请先在「我的 → 设备」完成配对，以获取设备 UDID。")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                    Button("前往设备页") {
                        dismiss()
                        onOpenDevice()
                    }
                    .font(.subheadline.weight(.medium))
                }

                if let obtainURL, !isOfficial || deviceUDID != nil {
                    Button {
                        guard !checkingPurchase else { return }
                        checkingPurchase = true
                        Task {
                            defer { checkingPurchase = false }
                            if isOfficial {
                                deviceUDID = await viewModel.officialDeviceIdentifier()
                                guard deviceUDID != nil else { return }
                            }
                            openAccessPage(obtainURL, isPurchase: true)
                        }
                    } label: {
                        Label("前往\(purchaseTitle)", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
                }

                if let redemptionResult {
                    switch redemptionResult {
                    case .applied:
                        Label("兑换成功", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.sealSuccess)
                    case .appliedAwaitingRefresh:
                        Text("源站已受理卡密，授权尚未确认。")
                            .foregroundStyle(Color.sealTextSecondary)
                        Button {
                            refreshAuthorization()
                        } label: {
                            Label(isCheckingAuthorization ? "正在检查授权" : "重新检查授权", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.plain)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.sealAccent)
                        .disabled(isCheckingAuthorization || isSubmitting)
                    case .alreadyRedeemed:
                        Text("源站提示此卡密已使用。")
                            .foregroundStyle(Color.sealTextSecondary)
                        Button("重新检查授权", action: refreshAuthorization)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.sealAccent)
                            .disabled(isCheckingAuthorization || isSubmitting)
                    case .unchanged:
                        Text("源站的会员到期时间未变化。")
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                }
                if supportsInAppRedemption {
                    TextField("输入卡密", text: $cardCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .submitLabel(.done)
                        .padding(14)
                        .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 14))
                        .onSubmit(submit)
                        .onChange(of: cardCode) { _, _ in
                            if !codeIsEmpty {
                                redemptionResult = nil
                                errorMessage = nil
                            }
                        }
                }

                if supportsInAppRedemption, let redemptionPage, redemptionPage != obtainURL,
                   !isOfficial || deviceUDID != nil {
                    Button {
                        openAccessPage(redemptionPage)
                    } label: {
                        Label("网页兑换", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
                }
                if let providerGuide {
                    Button {
                        openAccessPage(providerGuide)
                    } label: {
                        Label("查看源方解锁方式", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.sealAccent)
                }
                if !supportsInAppRedemption && redemptionPage == nil {
                    Text("请通过源站完成授权，返回后 Seal 会重新检查。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(Color.sealDanger)
                }
            }
        } footer: {
            if supportsInAppRedemption {
                Button {
                    submit()
                } label: {
                    if isSubmitting { ProgressView().tint(.white) }
                    else { Text(isRenewal ? "验证并兑换" : "验证并解锁") }
                }
                .sealPrimaryAction()
                .disabled(codeIsEmpty || isSubmitting || isCheckingAuthorization || deviceUDID == nil)
            } else if let page = redemptionPage ?? sourceSite {
                Button {
                    openAccessPage(page)
                } label: {
                    Text(redemptionPage == nil ? "打开源站" : "打开兑换页")
                }
                .sealPrimaryAction()
            }
        }
        .fullScreenCover(item: $accessPage, onDismiss: refreshAuthorization) { page in
            if page.isOfficialPurchase, let deviceUDID {
                NavigationStack {
                    OfficialSourcePurchasePage(deviceUDID: deviceUDID)
                        .navigationTitle(purchaseTitle)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .principal) {
                                Text(purchaseTitle)
                                    .font(.headline)
                                    .lineLimit(1)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { accessPage = nil }
                            }
                        }
                }
            } else {
                if !page.isOfficialPurchase { SourceAccessBrowser(url: page.url) { accessPage = nil } }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard waitingForExternalReturn else { return }
            if phase == .background { didLeaveForExternalPage = true }
            if phase == .active, didLeaveForExternalPage {
                waitingForExternalReturn = false
                didLeaveForExternalPage = false
                refreshAuthorization()
            }
        }
        .task(id: isOfficial ? binding.identifier : nil) {
            let identifier = await viewModel.sourceIdentifier(official: isOfficial)
            guard !Task.isCancelled else { return }
            deviceUDID = identifier
            if app != nil, identifier != nil { await checkAuthorization() }
        }
        .onChange(of: viewModel.source(id: source.id)?.updatedAt) { _, _ in
            if !isVisitingAccessPage, let app, let current = viewModel.source(id: source.id),
               app.matchingSourceEntry(in: current.apps)?.hasSourceDownloadAccess == true { dismiss() }
        }
        .sealReadableWidth()
    }

    private func copyUDID() {
        guard let deviceUDID, !deviceUDID.isEmpty else { return }
        UIPasteboard.general.string = deviceUDID
        copied = true
    }

    private func openAccessPage(_ url: URL, isPurchase: Bool = false) {
        guard !isVisitingAccessPage, !isOfficial || deviceUDID != nil else { return }
        guard let action = AppSourceExternalAction.resolve(url.absoluteString, website: true) else {
            errorMessage = "源站链接无法打开。"
            return
        }
        if case .miniProgram(let destination) = action {
            if !isOfficial { copyUDID() }
            errorMessage = nil
            waitingForExternalReturn = true
            didLeaveForExternalPage = false
            openURL(destination) { accepted in
                if !accepted {
                    waitingForExternalReturn = false
                    errorMessage = "无法打开微信。请确认已安装微信后再试。"
                }
            }
            return
        }
        let pageURL = action.url
        guard var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false) else {
            errorMessage = "源站链接无法打开。"
            return
        }
        if !isOfficial { copyUDID() }
        errorMessage = nil
        if isPurchase, !isOfficial, pageURL.host == source.url?.host, (pageURL.port ?? 443) == (source.url?.port ?? 443),
           let deviceUDID, !deviceUDID.isEmpty {
            var items = (components.queryItems ?? []).filter { $0.name.caseInsensitiveCompare("udid") != .orderedSame }
            items.append(URLQueryItem(name: "udid", value: deviceUDID))
            components.queryItems = items
        }
        guard let destination = components.url else {
            errorMessage = "源站链接无法打开。"
            return
        }
        accessPage = AccessPage(url: destination, isOfficialPurchase: isPurchase && isOfficial)
    }

    private func refreshAuthorization() {
        if isCheckingAuthorization {
            needsAuthorizationRefresh = true
            return
        }
        Task { await checkAuthorization() }
    }

    private func checkAuthorization() async {
        guard !isCheckingAuthorization else { return }
        isCheckingAuthorization = true
        defer {
            isCheckingAuthorization = false
            if needsAuthorizationRefresh {
                needsAuthorizationRefresh = false
                if !Task.isCancelled, !isVisitingAccessPage { refreshAuthorization() }
            }
        }
        do {
            try await viewModel.refreshSource(id: source.id)
            guard !Task.isCancelled, !isVisitingAccessPage,
                  let current = viewModel.source(id: source.id) else { return }
            if let app, app.matchingSourceEntry(in: current.apps)?.hasSourceDownloadAccess == true {
                dismiss()
            } else if app == nil, let term = current.cardMembershipTerm,
                      source.cardMembershipTerm.map({ AppSourcePublishedAccess.membershipWasExtended(from: $0, to: term) })
                          ?? AppSourcePublishedAccess.membershipIsActive(term) {
                redemptionResult = .applied
            }
        } catch where !Task.isCancelled {
            errorMessage = "暂时无法检查源站授权，请稍后刷新。"
        } catch {}
    }

    private func submit() {
        guard supportsInAppRedemption,
              !isSubmitting, !isCheckingAuthorization, !codeIsEmpty, deviceUDID != nil else { return }
        isSubmitting = true
        errorMessage = nil
        redemptionResult = nil
        Task {
            defer { isSubmitting = false }
            do {
                let result = try await viewModel.redeemSourceCard(
                    id: source.id, cardCode: cardCode, application: app
                )
                cardCode = ""
                if case .applied = result, !isRenewal, !isVisitingAccessPage { dismiss() }
                else { redemptionResult = result }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct SourceAccessBrowser: UIViewControllerRepresentable {
    let url: URL
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onClose: onClose) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onClose: () -> Void
        init(onClose: @escaping () -> Void) { self.onClose = onClose }

        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            onClose()
        }
    }
}

/// The provider's purchase form does not read the UDID query itself.
private struct OfficialSourcePurchasePage: UIViewRepresentable {
    let deviceUDID: String

    func makeCoordinator() -> Coordinator { Coordinator(deviceUDID: deviceUDID) }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.load(URLRequest(url: SealOfficialSourceEndpoint.buyURL))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let deviceUDID: String
        init(deviceUDID: String) { self.deviceUDID = deviceUDID }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView.url?.scheme == "https", webView.url?.port == nil || webView.url?.port == 443,
                  webView.url?.host == SealOfficialSourceEndpoint.buyURL.host,
                  webView.url?.path == SealOfficialSourceEndpoint.buyURL.path else { return }
            webView.callAsyncJavaScript(
                "const field = document.getElementById('buy-udid'); if (field) { field.value = device; field.dispatchEvent(new Event('change', { bubbles: true })); }",
                arguments: ["device": deviceUDID], in: nil, in: .page, completionHandler: nil
            )
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
            if url.scheme == "https" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if ["weixin", "alipay", "alipays"].contains(url.scheme ?? "") { UIApplication.shared.open(url) }
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil { webView.load(action.request) }
            return nil
        }
    }
}

struct SourceIPAExportRequest: Identifiable {
    enum Destination { case share, liveContainer }

    let id = UUID()
    let destination: Destination
    let app: AppSourceApp
    let source: AppSourceSubscription
    let version: AppSourceVersion
    var waiting = false

    var downloadID: String { AppSourceDownloadStatus.key(app: app, source: source) }

    enum Step { case prepare, openLiveContainer, wait, cancel, reportFailure }

    func step(for phase: AppSourceDownloadStatus.Phase?, canOpenDirectly: Bool) -> Step {
        switch phase {
        case .preparing, .downloading: return .wait
        case .cancelling: return .cancel
        case .needsAction: return .reportFailure
        case .paused: return waiting ? .cancel : .prepare
        case .failed where waiting: return .reportFailure
        case nil where waiting: return .cancel
        case .ready, .failed, nil:
            // Keep LiveContainer's direct link path unless Seal is already fetching the IPA.
            return !waiting && destination == .liveContainer && canOpenDirectly ? .openLiveContainer : .prepare
        }
    }
}

/// Keep the presentation on the source screen even if the row scrolls out of view.
struct SourceIPAExportPresenter: ViewModifier {
    let downloads: AppSourcesViewModel
    @Binding var request: SourceIPAExportRequest?
    @State private var share: SourceIPAShareFile?
    @State private var failure: String?

    private struct Trigger: Equatable {
        let id: UUID
        let waiting: Bool
        let phase: AppSourceDownloadStatus.Phase?
    }

    func body(content: Content) -> some View {
        let trigger = request.map {
            Trigger(id: $0.id, waiting: $0.waiting,
                    phase: $0.waiting ? downloads.sourceDownloadStatus(id: $0.downloadID)?.phase : nil)
        }
        content
            .task(id: trigger) {
                guard let request, request.id == trigger?.id else { return }
                await perform(request)
            }
            .onDisappear { request = nil }
            .sheet(item: $share) { item in
                ShareSheet(activityItems: [item.file])
            }
            .alert("无法导出 IPA", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("知道了", role: .cancel) { failure = nil }
            } message: { Text(failure ?? "") }
    }

    private func perform(_ item: SourceIPAExportRequest) async {
        let current = downloads.sourceDownloadStatus(id: item.downloadID)
        let status = item.waiting ? current : current?.applicable(to: item.version)
        let direct = item.destination == .liveContainer && !item.waiting
            && downloads.canImportIntoLiveContainer(item.version, app: item.app, from: item.source)
        let step = item.step(for: status?.phase, canOpenDirectly: direct)
        switch step {
        case .wait:
            if !item.waiting { request?.waiting = true }
            return
        case .cancel:
            request = nil
            return
        case .reportFailure:
            failure = status?.isWebsiteOnly == true
                ? "点「打开链接」在浏览器中下载，再将安装包导入 Seal。"
                : (status?.message ?? "请先在下载中心完成下载，再试一次。")
            request = nil
            return
        case .prepare, .openLiveContainer: break
        }
        do {
            if step == .openLiveContainer {
                try await downloads.openInLiveContainer(item.version, app: item.app, from: item.source)
            } else if let file = try await downloads.prepareSourceIPAExport(
                item.version, app: item.app, from: item.source, start: !item.waiting
            ) {
                try Task.checkCancellation()
                switch item.destination {
                case .share:
                    let prepared = try await SourceIPAShareFile.prepare(file, name: item.app.name)
                    try Task.checkCancellation()
                    share = prepared
                case .liveContainer:
                    try await LiveContainerIPAExport.open(file)
                }
            } else {
                if request?.id == item.id { request?.waiting = true }
                return
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
        if request?.id == item.id { request = nil }
    }
}

/// The share sheet owns a separate file name. Removing it never removes a download.
final class SourceIPAShareFile: Identifiable, Sendable {
    let file: URL
    private init(file: URL) { self.file = file }

    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    static func prepare(_ original: URL, name: String) async throws -> SourceIPAShareFile {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            guard original.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let attributes = try original.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let directory = manager.temporaryDirectory.appendingPathComponent("SealShare-\(UUID())", isDirectory: true)
            let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
            let cleaned = name.components(separatedBy: invalid).joined(separator: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let stem = String(cleaned.unicodeScalars.prefix(50))
            let file = directory.appendingPathComponent(stem.isEmpty ? "应用" : stem).appendingPathExtension("ipa")
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                try manager.copyItem(at: original, to: file)
                return SourceIPAShareFile(file: file)
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
        }.value
    }
}

final class SourcePluginShare: Identifiable, Sendable {
    let id = UUID()
    let files: [URL]
    private let directory: URL

    private init(files: [URL], directory: URL) {
        self.files = files
        self.directory = directory
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func prepare(_ items: [AppSourceDownloadStatus]) async throws -> SourcePluginShare {
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            let directory = manager.temporaryDirectory.appendingPathComponent("SealPluginShare-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                var files: [URL] = []
                for item in items {
                    guard item.phase == .ready, let original = item.localURL,
                          let kind = item.pluginKind else { continue }
                    let urlName = item.downloadURL.deletingPathExtension().lastPathComponent
                    let name = item.downloadURL.pathExtension.lowercased() == kind.rawValue
                        ? urlName : item.app.name
                    var forbidden = CharacterSet.controlCharacters
                    forbidden.formUnion(CharacterSet(charactersIn: "/\\:"))
                    var stem = String(name.components(separatedBy: forbidden).joined(separator: "-").prefix(90))
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
                    if stem.isEmpty { stem = "插件" }
                    var target = directory.appendingPathComponent(stem).appendingPathExtension(kind.rawValue)
                    var index = 2
                    while manager.fileExists(atPath: target.path) {
                        target = directory.appendingPathComponent("\(stem) \(index)").appendingPathExtension(kind.rawValue)
                        index += 1
                    }
                    try manager.copyItem(at: original, to: target)
                    files.append(target)
                }
                guard !files.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                return SourcePluginShare(files: files, directory: directory)
            } catch {
                try? manager.removeItem(at: directory)
                throw error
            }
        }.value
    }
}

extension View {
    func sourcePluginShare(_ item: Binding<SourcePluginShare?>) -> some View {
        sheet(item: item) { share in
            ShareSheet(activityItems: share.files)
        }
    }
}

private struct SourceSummaryCard: View {
    let compact: Bool
    let title: String
    let isOfficial: Bool
    let sourceIconURL: URL?
    let applicationCount: Int?
    let synchronizedAt: Date?
    let membership: String?
    let authorization: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var sourceImage: UIImage?
    @AppStorage("appearance.accent") private var accentRawValue = SealAccentTheme.system.rawValue
    @AppStorage(SealAccentTheme.customHexStorageKey) private var customAccentHex = SealAccentTheme.defaultCustomHex
    @ScaledMetric(relativeTo: .title2) private var countSize: CGFloat = 30

    private let cornerRadius: CGFloat = 22
    private var accent: Color {
        let theme = SealAccentTheme(rawValue: accentRawValue) ?? .system
        return Color(uiColor: theme.uiColor(customHex: customAccentHex))
    }

    private var syncTime: String {
        guard let synchronizedAt else { return "—" }
        if Calendar.current.isDateInToday(synchronizedAt) {
            return "今天 " + synchronizedAt.formatted(.dateTime.hour().minute())
        }
        if Calendar.current.isDateInYesterday(synchronizedAt) {
            return "昨天 " + synchronizedAt.formatted(.dateTime.hour().minute())
        }
        return synchronizedAt.formatted(.dateTime.year().month().day().hour().minute())
    }

    var body: some View {
        backdrop(
            VStack(spacing: 12) {
                if !compact || typeSize.isAccessibilitySize {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 9) {
                            identity
                            amount
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(spacing: 12) {
                            identity
                            Spacer(minLength: 2)
                            amount
                        }
                    }

                    Rectangle()
                        .fill(Color.sealHairline)
                        .frame(height: 0.5)
                        .accessibilityHidden(true)
                }
                status
            }
            .padding(compact ? 12 : 16)
        )
        .task(id: sourceIconURL) {
            sourceImage = nil
            guard !isOfficial, let sourceIconURL,
                  let image = await SourceAppIconCache.shared.image(for: sourceIconURL),
                  !Task.isCancelled else { return }
            sourceImage = image
        }
    }

    private var identity: some View {
        HStack(spacing: 11) {
            Group {
                if isOfficial {
                    Image("SealBrandIcon").resizable().scaledToFill()
                } else if let sourceImage {
                    Image(uiImage: sourceImage).resizable().scaledToFill()
                } else {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(Color.sealAccent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.sealSurfaceElevated)
                }
            }
            .frame(width: 42, height: 42)
            .clipShape(.rect(cornerRadius: 10))
            .accessibilityHidden(true)

            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var amount: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(applicationCount.map { $0.formatted() } ?? "—")
                .font(.system(size: countSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text("应用")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(applicationCount.map { "应用数量 \($0)" } ?? "应用数量")
    }

    private var status: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                item("最近同步", value: syncTime)
                if let membership {
                    Spacer(minLength: 4)
                    item(membership == "未解锁" ? "会员状态" : "会员到期", value: membership)
                } else {
                    Spacer(minLength: 0)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                item("最近同步", value: syncTime, wraps: true)
                if let membership { item(membership == "未解锁" ? "会员状态" : "会员到期", value: membership, wraps: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func item(_ label: String, value: String, wraps: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label).foregroundStyle(Color.sealTextSecondary).fixedSize()
            Text(value).fontWeight(.medium).monospacedDigit()
                .fixedSize(horizontal: !wraps, vertical: true)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func backdrop<Content: View>(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        let tint = LinearGradient(
            colors: [accent.opacity(colorScheme == .dark ? 0.23 : 0.15), .clear],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        content
            .background {
                let gradient = shape.fill(tint)
                if reduceTransparency {
                    gradient.background(Color.sealSurface, in: shape)
                } else if #available(iOS 26, *) {
                    gradient.glassEffect(.regular, in: shape)
                } else {
                    gradient.background(.regularMaterial, in: shape)
                }
            }
            .overlay { shape.strokeBorder(Color.sealHairline, lineWidth: reduceTransparency ? 0.75 : 0.65) }
    }
}

struct SourceNoticeCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let text: String
    var maintenanceRecovery: Date? = nil
    var loadDeviceIdentifier: (() async -> String?)? = nil
    @State private var pairedDeviceIdentifier: String?
    @Binding var announcementExpanded: Bool
    @State private var maintenanceExpanded = true

    private var isExpanded: Bool {
        maintenanceRecovery == nil ? announcementExpanded : maintenanceExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                    if maintenanceRecovery == nil { announcementExpanded.toggle() }
                    else { maintenanceExpanded.toggle() }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.sealAccent)
                        .frame(width: 24)
                    Text("公告")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.sealTextSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "收起公告" : "展开公告")

            if isExpanded, let maintenanceRecovery {
                VStack(spacing: 7) {
                    Text(SealAppCollectionMaintenance.title)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    SealAppCollectionMaintenanceCountdown(recoveryAt: maintenanceRecovery)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            } else if isExpanded {
                let notice = AppSourcePublishedAccess.fillingBlankDeviceIdentifier(in: text, with: pairedDeviceIdentifier)
                let display = scenePhase == .active
                    ? notice
                    : AppSourcePublishedAccess.maskingDeviceIdentifiers(in: notice)
                SourceAnnouncementTextView(text: display)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isExpanded ? 14 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sealListCard(cornerRadius: 16)
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: isExpanded)
        .task(id: text) { pairedDeviceIdentifier = await loadDeviceIdentifier?() }
        .onChange(of: maintenanceRecovery != nil) { _, active in
            if active { maintenanceExpanded = true }
        }
    }
}
