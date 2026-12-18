import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

enum BoxAppDrawerAction: String, CaseIterable, Identifiable {
    case rename = "App 名称"
    case icon = "App 图标"
    case containers = "容器管理"
    case runtime = "运行设置"
    case plugins = "插件"
    case closeGuest = "关闭客应用"
    case remove = "移除应用"

    var id: String { rawValue }
}

/// App operations and the container subpage share a single system sheet.
/// Actions are supplied by the future Box library/runtime;
/// an absent handler never pretends to change data or start a Guest.
struct BoxAppActionDrawer: View {
    let app: BoxAppRowModel
    var onLaunch: (() -> Void)? = nil
    var onAction: ((BoxAppDrawerAction) -> Void)? = nil
    var onContainerAction: ((BoxContainerAction, String?, URL?) async throws -> BoxContainerOperationResult)? = nil

    var onRuntimeSettingsAction: ((BoxRuntimeSettingsAction) -> Void)? = nil
    var pluginHandlers: BoxPluginHandlers? = nil
    var onNameSave: ((String) async -> Bool)? = nil
    var onIconSave: ((Data?) async -> Bool)? = nil

    @State private var showsNameEditor = false
    @State private var showsIconSelector = false
    @State private var pendingIconAction: AppIconSelectionSheet.Action?
    @State private var showsPhotoPicker = false
    @State private var showsIconFileImporter = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var isSavingIcon = false
    @State private var iconFailure: String?

    @State private var showsContainers = false
    @State private var showsRuntimeSettings = false
    @State private var showsPlugins = false

    @State private var unavailableTitle: String?
    @State private var confirmsRemoval = false

    var body: some View {
        Group {
            if showsContainers {
                BoxContainerManagementDrawer(
                    presentation: app.containerPresentation,
                    onBack: { showsContainers = false },
                    onAction: onContainerAction
                )
            } else if showsPlugins, let pluginHandlers {
                BoxPluginsDrawer(
                    appName: app.name, isRunning: app.isRunning,
                    load: pluginHandlers.load,
                    onImport: pluginHandlers.importPlugin,
                    onToggle: pluginHandlers.toggle,
                    onDelete: pluginHandlers.delete,
                    onBack: { showsPlugins = false },
                    onChanged: pluginHandlers.onChanged)
            } else if showsRuntimeSettings {
                BoxRuntimeSettingsDrawer(
                    presentation: app.runtimeSettingsPresentation,
                    onBack: { showsRuntimeSettings = false },
                    onAction: onRuntimeSettingsAction
                )
            } else {
                operationDrawer
            }
        }
        .sealFixedDrawerHeight(.standard)
        .sheet(isPresented: $showsNameEditor) {
            AppNameEditorSheet(
                initialValue: app.name,
                saveFailureMessage: onNameSave == nil
                    ? "应用资料服务尚未接入，未保存名称。"
                    : "名称保存失败，请重试。"
            ) { name in
                guard let onNameSave else { return false }
                return await onNameSave(name)
            }
        }
        .sheet(isPresented: $showsIconSelector, onDismiss: performPendingIconAction) {
            AppIconSelectionSheet(explanation: "选择 Box 展示图标，也可恢复原图。") { action in
                pendingIconAction = action
                showsIconSelector = false
            }
        }
        .photosPicker(isPresented: $showsPhotoPicker, selection: $selectedPhoto, matching: .images)
        .onChange(of: selectedPhoto) { item in
            guard let item else { return }
            Task { @MainActor in
                defer { selectedPhoto = nil; isSavingIcon = false }
                isSavingIcon = true
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        iconFailure = "无法读取所选照片。"
                        return
                    }
                    await saveIcon(data)
                } catch {
                    iconFailure = "无法读取所选照片。"
                }
            }
        }
        .fileImporter(isPresented: $showsIconFileImporter, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            Task { @MainActor in
                isSavingIcon = true
                defer { isSavingIcon = false }
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    await saveIcon(data)
                } catch {
                    iconFailure = "无法读取所选图标文件。"
                }
            }
        }
        .alert("修改 App 图标", isPresented: Binding(
            get: { iconFailure != nil },
            set: { if !$0 { iconFailure = nil } }
        )) {
            Button("知道了", role: .cancel) { iconFailure = nil }
        } message: {
            Text(iconFailure ?? "")
        }
        .interactiveDismissDisabled(isSavingIcon)
    }

    private func performPendingIconAction() {
        guard let action = pendingIconAction else { return }
        pendingIconAction = nil
        guard onIconSave != nil else {
            iconFailure = "应用资料服务尚未接入，未修改图标。"
            return
        }
        switch action {
        case .photos: showsPhotoPicker = true
        case .files: showsIconFileImporter = true
        case .original:
            Task { @MainActor in
                isSavingIcon = true
                defer { isSavingIcon = false }
                await saveIcon(nil)
            }
        }
    }

    @MainActor
    private func saveIcon(_ data: Data?) async {
        guard let onIconSave else {
            iconFailure = "应用资料服务尚未接入，未修改图标。"
            return
        }
        if let data, UIImage(data: data) == nil {
            iconFailure = "所选文件不是有效的图片。"
            return
        }
        if await onIconSave(data) == false {
            iconFailure = "图标保存失败，请重试。"
        }
    }

    private var operationDrawer: some View {
        SealDrawer(title: "应用操作", heightTier: .standard, appliesFixedHeight: false) {
            VStack(spacing: 14) {
                SealAppOperationIdentity(name: app.name, subtitle: app.identitySubtitle, isRunning: app.isRunning) {
                    AppIconThumbnail(primary: app.iconData, size: 56) {
                        Image(systemName: "app.fill")
                            .resizable()
                            .scaledToFit()
                            .padding(11)
                            .foregroundStyle(Color.sealAccent)
                            .background(Color.sealSurface)
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 56 * 0.22, style: .continuous))
                    .accessibilityHidden(true)
                }

                SealAppOperationCard {
                    // Rows whose service is not wired are hidden entirely
                    // instead of opening editors that can never save.
                    if onNameSave != nil, !app.isDamaged {
                        actionRow(.rename, value: app.name)
                        divider
                    }
                    if onIconSave != nil, !app.isDamaged {
                        actionRow(.icon, value: app.iconStatusTitle)
                        divider
                    }
                    SealAppOperationSummaryRow(
                        title: "Bundle ID",
                        value: app.isDamaged ? "记录损坏" : app.bundleIdentifier,
                        monospaced: true, scaleToFit: true
                    )
                    .sealCopyableIdentifier(app.bundleIdentifier)
                    .accessibilityIdentifier("box-drawer-bundle-id")
                    if !app.isDamaged {
                        divider
                        actionRow(.containers, value: app.displayedContainerName ?? "—")
                    }
                    if onRuntimeSettingsAction != nil, app.runtimeSettingsPresentation != nil,
                       !app.isDamaged {
                        divider
                        actionRow(.runtime, value: app.displayedRuntimeModeTitle ?? "—")
                    }
                    if let pluginCount = app.pluginCount, pluginHandlers != nil, !app.isDamaged {
                        divider
                        actionRow(.plugins, value: "\(pluginCount) 个")
                    }
                    if app.isRunning {
                        divider
                        Button {
                            onAction?(.closeGuest)
                        } label: {
                            SealAppOperationSummaryRow(
                                title: BoxAppDrawerAction.closeGuest.rawValue,
                                value: "运行中", showsDisclosure: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("box-drawer-close-guest")
                    }
                }
            }
            .padding(.bottom, 12)
        } footer: {
            VStack(spacing: 10) {
                if !app.isDamaged {
                    Button(app.isRunning ? "切回应用" : "启动应用") {
                        if let onLaunch { onLaunch() }
                        else { unavailableTitle = "启动应用" }
                    }
                    .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    .accessibilityIdentifier("box-drawer-launch")
                }

                Button("移除应用", role: .destructive) {
                    if app.isRunning {
                        unavailableTitle = "客应用运行中"
                    } else if onAction != nil { confirmsRemoval = true }
                    else { unavailableTitle = BoxAppDrawerAction.remove.rawValue }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("box-drawer-remove")
                if app.isRunning {
                    Text("客应用正在运行，先关闭客应用才能移除。")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
        }
        .alert(unavailableTitle ?? "应用操作", isPresented: Binding(
            get: { unavailableTitle != nil },
            set: { if !$0 { unavailableTitle = nil } }
        )) {
            Button("知道了", role: .cancel) { unavailableTitle = nil }
        } message: {
            Text(unavailableTitle == "客应用运行中"
                 ? "请先关闭客应用，再移除应用或修改容器。数据未修改。"
                 : "该功能尚未接入。没有修改应用数据或启动应用。")
        }
        .confirmationDialog("移除应用及其数据容器？", isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button("移除应用", role: .destructive) { onAction?(.remove) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("移除「\(app.name)」将删除其 Box 应用记录及关联数据容器。")
        }
    }

    private var divider: some View {
        Divider().padding(.leading, 14)
    }

    private func actionRow(_ action: BoxAppDrawerAction, value: String) -> some View {
        Button {
            if action == .rename { showsNameEditor = true }
            else if action == .icon { if !isSavingIcon { showsIconSelector = true } }
            else if action == .containers { showsContainers = true }
            else if action == .runtime { showsRuntimeSettings = true }
            else if action == .plugins { showsPlugins = true }
            else if let onAction { onAction(action) }
            else { unavailableTitle = action.rawValue }
        } label: {
            SealAppOperationSummaryRow(title: action.rawValue, value: value, showsDisclosure: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("box-drawer-row-" + action.rawValue)
    }
}

/// Real plugin operations for one guest, supplied by the library owner.
struct BoxPluginHandlers {
    var load: () async -> [BoxPlugin]
    var importPlugin: (URL) async throws -> [BoxPlugin]
    var toggle: (BoxPlugin, Bool) async throws -> [BoxPlugin]
    var delete: (BoxPlugin) async throws -> [BoxPlugin]
    var onChanged: () -> Void = {}
}

#if DEBUG
#Preview("Box · 一级应用操作抽屉") {
    Text("Box")
        .sheet(isPresented: .constant(true)) {
            BoxAppActionDrawer(app: .init(
                id: UUID(), name: "轻小说文库", version: "0.5.6",
                bundleIdentifier: "org.mewx.wenku8Flutter",
                packageSize: 39_300_000, usesCustomIcon: false,
                activeContainerName: "默认容器", runtimeModeTitle: "自动", pluginCount: 0
            ))
        }
}
#endif
