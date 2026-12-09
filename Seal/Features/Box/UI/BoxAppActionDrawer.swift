import SwiftUI

enum BoxAppDrawerAction: String, CaseIterable, Identifiable {
    case rename = "App 名称"
    case icon = "App 图标"
    case containers = "容器管理"
    case runtime = "运行设置"
    case plugins = "插件"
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
    var onContainerAction: ((BoxContainerAction) -> Void)? = nil

    var onRuntimeSettingsAction: ((BoxRuntimeSettingsAction) -> Void)? = nil

    @State private var showsContainers = false
    @State private var showsRuntimeSettings = false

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
    }

    private var operationDrawer: some View {
        SealDrawer(title: "应用操作", heightTier: .standard, appliesFixedHeight: false) {
            VStack(spacing: 14) {
                SealAppOperationIdentity(name: app.name, subtitle: app.identitySubtitle) {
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
                    actionRow(.rename, value: app.name)
                    divider
                    actionRow(.icon, value: app.iconStatusTitle)
                    divider
                    SealAppOperationSummaryRow(
                        title: "Bundle ID", value: app.bundleIdentifier,
                        monospaced: true, scaleToFit: true
                    )
                    .sealCopyableIdentifier(app.bundleIdentifier)
                    .accessibilityIdentifier("box-drawer-bundle-id")
                    divider
                    actionRow(.containers, value: app.displayedContainerName ?? "—")
                    divider
                    actionRow(.runtime, value: app.displayedRuntimeModeTitle ?? "—")
                    divider
                    actionRow(.plugins, value: app.pluginCount.map { "\($0) 个" } ?? "—")
                }
            }
            .padding(.bottom, 12)
        } footer: {
            VStack(spacing: 10) {
                Button("启动应用") {
                    if let onLaunch { onLaunch() }
                    else { unavailableTitle = "启动应用" }
                }
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .accessibilityIdentifier("box-drawer-launch")

                Button("移除应用", role: .destructive) {
                    if onAction != nil { confirmsRemoval = true }
                    else { unavailableTitle = BoxAppDrawerAction.remove.rawValue }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("box-drawer-remove")
            }
        }
        .alert(unavailableTitle ?? "应用操作", isPresented: Binding(
            get: { unavailableTitle != nil },
            set: { if !$0 { unavailableTitle = nil } }
        )) {
            Button("知道了", role: .cancel) { unavailableTitle = nil }
        } message: {
            Text("该功能尚未接入。没有修改应用数据或启动应用。")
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
            if action == .containers { showsContainers = true }
            else if action == .runtime { showsRuntimeSettings = true }
            else if let onAction { onAction(action) }
            else { unavailableTitle = action.rawValue }
        } label: {
            SealAppOperationSummaryRow(title: action.rawValue, value: value, showsDisclosure: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("box-drawer-row-" + action.rawValue)
    }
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
