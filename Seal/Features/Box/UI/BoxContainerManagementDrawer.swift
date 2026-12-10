import SwiftUI

/// One selector, two aligned metadata rows, one action card. The parent
/// retains the sheet detent; returning never stacks a second presentation.
struct BoxContainerManagementDrawer: View {
    let presentation: BoxContainerPresentation?
    let onBack: () -> Void
    var onAction: ((BoxContainerAction) -> Void)? = nil

    @State private var message: String?
    @State private var confirmation: PendingConfirmation?

    private enum PendingConfirmation: Identifiable {
        case cache(UUID, String)
        case delete(UUID, String)

        var id: String {
            switch self {
            case .cache(let id, _): "cache-" + id.uuidString
            case .delete(let id, _): "delete-" + id.uuidString
            }
        }
        var title: String {
            switch self {
            case .cache: "清理缓存"
            case .delete: "删除容器"
            }
        }
        var details: String {
            switch self {
            case .cache(_, let name): "清理「\(name)」的缓存，不删除应用文档。"
            case .delete(_, let name): "删除「\(name)」及其应用数据，此操作不可撤销。"
            }
        }
        var action: BoxContainerAction {
            switch self {
            case .cache(let id, _): .clearCache(id)
            case .delete(let id, _): .delete(id)
            }
        }
    }

    private var current: BoxContainerRowModel? { presentation?.current }

    var body: some View {
        SealDrawer(
            heightTier: .standard, appliesFixedHeight: false,
            fixedHeader: AnyView(header)
        ) {
            VStack(spacing: 14) {
                SealAppOperationCard {
                    containerSelector
                    divider
                    SealAppOperationSummaryRow(
                        title: "容器路径",
                        value: current?.relativePath ?? "—",
                        monospaced: true,
                        reservesDisclosureSpace: true,
                        allowsTextSelection: false,
                        wrapsValue: true
                    )
                    .sealCopyableIdentifier(current?.relativePath ?? "")
                    .accessibilityIdentifier("box-container-path")
                }

                SealAppOperationCard {
                    Menu {
                        Button("创建空白容器") { dispatch(.createEmpty) }
                        Button("克隆当前容器") {
                            if let current { dispatch(.clone(current.id)) }
                            else { message = "尚未选择容器。" }
                        }
                        .disabled(current == nil)
                    } label: {
                        row("新建容器")
                    }
                    .tint(.primary)
                    .accessibilityIdentifier("box-container-create")
                    divider
                    Button { withCurrent { dispatch(.rename($0.id)) } } label: { row("重命名") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("box-container-rename")
                    divider
                    Button { dispatch(.importBackup) } label: { row("导入备份") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("box-container-import")
                    divider
                    Button { withCurrent { dispatch(.exportBackup($0.id)) } } label: { row("导出备份") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("box-container-export")
                    divider
                    Button { withCurrent { requestConfirmation(.cache($0.id, $0.name)) } } label: {
                        row("清理缓存", value: current?.cacheTitle ?? "—")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("box-container-clear-cache")
                    divider
                    Button(role: .destructive) {
                        withCurrent { requestConfirmation(.delete($0.id, $0.name)) }
                    } label: {
                        row("删除容器", destructive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("box-container-delete")
                }
            }
            .padding(.bottom, 12)
        } footer: {
            Button("完成", action: onBack)
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .accessibilityIdentifier("box-container-done")
        }
        .alert("容器管理", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("知道了", role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
        .confirmationDialog(
            confirmation?.title ?? "",
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmation
        ) { pending in
            Button(pending.title, role: .destructive) {
                confirmation = nil
                dispatch(pending.action)
            }
            Button("取消", role: .cancel) { confirmation = nil }
        } message: { pending in
            Text(pending.details)
        }
    }

    private var header: some View {
        ZStack {
            Text("容器管理")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Button("返回", action: onBack)
                    .font(.subheadline)
                    .foregroundStyle(Color.sealAccent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("box-container-back")
                Spacer()
            }
        }
    }

    private var containerSelector: some View {
        Menu {
            if let presentation, !presentation.containers.isEmpty {
                // Native Picker in Menu, matching the system account selection
                // interaction. Only its system selection mark appears in the menu.
                Picker("选择容器", selection: Binding<UUID?>(
                    get: { presentation.activeContainerID },
                    set: { id in if let id { dispatch(.select(id)) } }
                )) {
                    if presentation.current == nil { Text("请选择容器").tag(UUID?.none) }
                    ForEach(presentation.containers) { container in
                        Text(container.name).tag(Optional(container.id))
                    }
                }
            } else {
                Button("暂无可用容器") { }.disabled(true)
            }
        } label: {
            SealAppOperationSummaryRow(
                title: current?.name ?? "选择容器",
                value: current?.metadataTitle ?? "—",
                showsDisclosure: true,
                reservesDisclosureSpace: true,
                allowsTextSelection: false
            )
            .lineLimit(1)
        }
        .tint(.primary)
        .accessibilityIdentifier("box-container-selector")
    }

    private var divider: some View { Divider().padding(.leading, 14) }

    private func row(_ title: String, value: String = "", destructive: Bool = false) -> some View {
        SealAppOperationSummaryRow(
            title: title, value: value,
            reservesDisclosureSpace: true, isDestructive: destructive,
            allowsTextSelection: false
        )
    }

    private func withCurrent(_ action: (BoxContainerRowModel) -> Void) {
        guard let current else {
            message = "尚未选择容器。"
            return
        }
        action(current)
    }

    private func validate(_ action: BoxContainerAction) -> Bool {
        guard let presentation, onAction != nil else {
            message = "容器服务尚未接入，未修改数据。"
            return false
        }
        guard presentation.permits(action) else {
            message = "当前容器不可执行此操作。请先停止运行，并至少保留一个容器。"
            return false
        }
        return true
    }

    private func requestConfirmation(_ pending: PendingConfirmation) {
        guard validate(pending.action) else { return }
        confirmation = pending
    }

    private func dispatch(_ action: BoxContainerAction) {
        if case .select(let id) = action, id == presentation?.activeContainerID { return }
        guard validate(action) else { return }
        onAction?(action)
    }
}

#if DEBUG
#Preview("Box · 容器管理") {
    let id = UUID()
    Text("Box")
        .sheet(isPresented: .constant(true)) {
            BoxContainerManagementDrawer(
                presentation: .init(containers: [
                    .init(id: id, name: "默认容器", relativePath: "Box/Containers/Default",
                          size: 39_300_000, cacheSize: 12_800_000, createdAt: Date(), isRunning: false),
                    .init(id: UUID(), name: "测试容器", relativePath: "Box/Containers/Test",
                          size: 12_800_000, isRunning: false)
                ], activeContainerID: id),
                onBack: {}
            )
            .sealFixedDrawerHeight(.standard)
        }
}
#endif
