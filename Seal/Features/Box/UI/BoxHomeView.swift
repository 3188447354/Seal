import SwiftUI
import UIKit

/// UI presentation data only. The new runtime and persistent library will
/// provide these values later; no sample applications enter the production list.
struct BoxAppRowModel: Identifiable, Equatable {
    let id: UUID
    let name: String
    let version: String
    let bundleIdentifier: String
    var iconData: Data? = nil
    var packageSize: Int64? = nil
    var usesCustomIcon: Bool? = nil
    var activeContainerName: String? = nil
    var runtimeModeTitle: String? = nil
    var containerPresentation: BoxContainerPresentation? = nil
    var runtimeSettingsPresentation: BoxRuntimeSettingsPresentation? = nil
    var pluginCount: Int? = nil
    var isRunning: Bool = false
    var isDamaged: Bool = false

    var displayedRuntimeModeTitle: String? {
        runtimeSettingsPresentation == nil ? runtimeModeTitle : runtimeSettingsPresentation?.choices[.mode]?.currentTitle
    }

    var displayedContainerName: String? {
        containerPresentation == nil ? activeContainerName : containerPresentation?.current?.name
    }

    var identitySubtitle: String {
        let versionText = "v" + version
        guard let packageSize, packageSize >= 0 else { return versionText }
        return versionText + " · " + ByteCountFormatter.string(fromByteCount: packageSize, countStyle: .file)
    }

    var iconStatusTitle: String {
        guard let usesCustomIcon else { return "—" }
        return usesCustomIcon ? "已自定义" : "使用原图"
    }

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || name.localizedStandardContains(term)
            || bundleIdentifier.localizedStandardContains(term)
    }
}

struct BoxHomeView: View {
    var apps: [BoxAppRowModel] = []
    var onImport: (() -> Void)? = nil
    var onLaunch: ((BoxAppRowModel) -> Void)? = nil
    var onAppAction: ((BoxAppRowModel, BoxAppDrawerAction) -> Void)? = nil
    var onContainerAction: ((BoxAppRowModel, BoxContainerAction, String?, URL?) async throws -> BoxContainerOperationResult)? = nil
    var onCloseGuest: ((BoxAppRowModel) -> Void)? = nil
    var onClearData: ((BoxAppRowModel) -> Void)? = nil
    var onDeleteApp: ((BoxAppRowModel) -> Void)? = nil
    var onRuntimeSettingsAction: ((BoxAppRowModel, BoxRuntimeSettingsAction) -> Void)? = nil
    var pluginHandlers: ((BoxAppRowModel) -> BoxPluginHandlers)? = nil
    var onNameSave: ((BoxAppRowModel, String) async -> Bool)? = nil
    var onIconSave: ((BoxAppRowModel, Data?) async -> Bool)? = nil
    var onShowLog: (() -> Void)? = nil
    var onAppManage: ((BoxAppRowModel) -> Void)? = nil

    @State private var query = ""
    @State private var selectedApp: BoxAppRowModel?
    @State private var confirmingClear: BoxAppRowModel?
    @State private var confirmingDelete: BoxAppRowModel?
    @State private var unavailable: UnavailableAction?
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = SealLayout.rootPageTitleSize

    private enum UnavailableAction: String, Identifiable {
        case importing = "导入应用"
        case launching = "启动应用"
        var id: String { rawValue }
        var message: String {
            switch self {
            case .importing: "Box 正在重构，IPA 导入服务尚未接入。"
            case .launching: "原生容器运行服务尚未接入，应用没有启动。"
            }
        }
    }

    private var filteredApps: [BoxAppRowModel] {
        apps.filter { $0.matches(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SealLayout.rootPageSpacing) {
            SealRootPageHeader(
                title: "Box", titleSize: titleSize,
                buttonLabel: "导入应用", buttonIdentifier: "box-import-toolbar-button",
                action: { if let onImport { onImport() } else { unavailable = .importing } }
            )
            SealRootSearchField(prompt: "搜索容器应用", query: $query, identifier: "box-app-search")
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: SealLayout.appListSectionSpacing) {
                    HStack {
                        Text("容器应用")
                            .font(.system(size: 22, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 8)
                        if let onShowLog {
                            Button("Box 日志", action: onShowLog)
                                .font(.subheadline)
                                .accessibilityIdentifier("box-log-button")
                        }
                        Text("\(filteredApps.count) 个")
                            .font(.subheadline)
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                    .frame(height: SealLayout.appListHeaderHeight)

                    if filteredApps.isEmpty {
                        ContentUnavailableView {
                            Label(apps.isEmpty ? "暂无容器应用" : "没有匹配的应用",
                                  systemImage: apps.isEmpty ? "shippingbox" : "magnifyingglass")
                        } description: {
                            Text(apps.isEmpty ? "点击右上角 + 导入 IPA" : "请尝试其他搜索词")
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                        .sealListCard(cornerRadius: SealLayout.appListCardRadius)
                    } else {
                        SealAppListCard {
                            ForEach(filteredApps) { app in
                                BoxHomeRow(app: app,
                                           onManage: {
                                               selectedApp = app
                                               onAppManage?(app)
                                           },
                                           onLaunch: { if let onLaunch { onLaunch(app) } else { unavailable = .launching } },
                                           onClose: { onCloseGuest?(app) },
                                           onClearData: { confirmingClear = app },
                                           onDelete: { confirmingDelete = app })
                                if app.id != filteredApps.last?.id { SealAppListDivider() }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, SealLayout.rootListBottomInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, SealLayout.screenHorizontalInset)
        .padding(.top, SealLayout.rootPageTopInset)
        .sealReadableWidth()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Image 2 and the Sources navigation surface are white in light mode.
        // The system background also follows the user's chosen dark appearance.
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .tint(.sealAccent)
        .sheet(item: $selectedApp) { selection in
            if let app = apps.first(where: { $0.id == selection.id }) {
                BoxAppActionDrawer(
                    app: app,
                    onLaunch: onLaunch.map { launch in {
                        selectedApp = nil
                        launch(app)
                    } },
                    onAction: onAppAction.map { action in { drawerAction in
                        if drawerAction == .remove || drawerAction == .closeGuest {
                            selectedApp = nil
                        }
                        action(app, drawerAction)
                    } },
                    onContainerAction: onContainerAction.map { action in { operation, name, backup in try await action(app, operation, name, backup) } },
                    onRuntimeSettingsAction: onRuntimeSettingsAction.map { action in { action(app, $0) } },
                    pluginHandlers: pluginHandlers?(app),
                    onNameSave: onNameSave.map { save in { name in await save(app, name) } },
                    onIconSave: onIconSave.map { save in { data in await save(app, data) } }
                )
            }
        }
        .onChange(of: apps) { _, updatedApps in
            if let selection = selectedApp, !updatedApps.contains(where: { $0.id == selection.id }) {
                selectedApp = nil
            }
        }
        .confirmationDialog("清除数据？", isPresented: Binding(
            get: { confirmingClear != nil },
            set: { if !$0 { confirmingClear = nil } }
        ), titleVisibility: .visible) {
            Button("清除数据", role: .destructive) {
                if let app = confirmingClear { onClearData?(app) }
                confirmingClear = nil
            }
            Button("取消", role: .cancel) { confirmingClear = nil }
        } message: {
            Text("清除「\(confirmingClear?.name ?? "")」的全部数据，应用保留，下次打开为全新状态。")
        }
        .confirmationDialog("删除应用？", isPresented: Binding(
            get: { confirmingDelete != nil },
            set: { if !$0 { confirmingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let app = confirmingDelete { onDeleteApp?(app) }
                confirmingDelete = nil
            }
            Button("取消", role: .cancel) { confirmingDelete = nil }
        } message: {
            Text("删除「\(confirmingDelete?.name ?? "")」将删除其 Box 应用记录及关联数据容器。")
        }
        .alert(unavailable?.rawValue ?? "Box", isPresented: Binding(
            get: { unavailable != nil },
            set: { if !$0 { unavailable = nil } }
        )) {
            Button("知道了", role: .cancel) { unavailable = nil }
        } message: {
            Text(unavailable?.message ?? "")
        }
    }
}

private struct BoxHomeRow: View {
    let app: BoxAppRowModel
    let onManage: () -> Void
    let onLaunch: () -> Void
    let onClose: () -> Void
    let onClearData: () -> Void
    let onDelete: () -> Void

    var body: some View {
        SealAppListRow {
            AppIconThumbnail(primary: app.iconData, size: SealLayout.appListIconSize) {
                AppIconFallbackView(title: app.name)
            }
            .onTapGesture(perform: onManage)
        } content: {
            Button(action: onManage) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        SealAppListRowTitle(title: app.name)
                        Text("v" + app.version)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.sealTextSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Text(app.isDamaged ? "记录损坏，可删除"
                         : app.isRunning ? "运行中 · " + app.bundleIdentifier
                         : app.bundleIdentifier)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("box-app-row")
        } accessory: {
            Button(action: onLaunch) {
                Text(app.isDamaged ? "已损坏" : app.isRunning ? "切回" : "启动")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .foregroundStyle(Color.sealAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.sealAccent.opacity(0.10), in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("启动 " + app.name)
            .accessibilityIdentifier("box-app-launch")
        }
        .contextMenu {
            // MJ 2026-12-18: long-press keeps exactly four items.
            Button("打开", action: onLaunch)
                .disabled(app.isDamaged)
            Button("关闭", action: onClose)
                .disabled(!app.isRunning)
            Button("清除数据", role: .destructive, action: onClearData)
                .disabled(app.isRunning || app.isDamaged)
            Button("删除", role: .destructive, action: onDelete)
                .disabled(app.isRunning)
        }
    }
}

#if DEBUG
#Preview("Box · 图像 2") {
    BoxHomeView(apps: [
        .init(id: UUID(), name: "轻小说文库", version: "0.5.6", bundleIdentifier: "org.mewx.wenku8Flutter"),
        .init(id: UUID(), name: "言言录音机", version: "1.13.0", bundleIdentifier: "com.local.roomrecorder"),
        .init(id: UUID(), name: "abLive", version: "2.3", bundleIdentifier: "com.kuaidoulive.livephoto")
    ])
}
#endif
