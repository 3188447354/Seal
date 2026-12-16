import SwiftUI
import UniformTypeIdentifiers

/// One selector, two aligned metadata rows, one action card. The parent
/// retains the sheet detent; returning never stacks a second presentation.
struct BoxContainerManagementDrawer: View {
    let presentation: BoxContainerPresentation?
    let onBack: () -> Void
    var onAction: ((BoxContainerAction, String?, URL?) async throws -> BoxContainerOperationResult)? = nil

    @State private var message: String?
    @State private var confirmation: PendingConfirmation?
    @State private var updatedPresentation: BoxContainerPresentation?
    @State private var isWorking = false
    @State private var pendingNameAction: BoxContainerAction?
    @State private var showsNameInput = false
    @State private var nameInput = ""
    @State private var showsBackupImporter = false
    @State private var exportedBackup: ExportedBackup?
    @State private var workTask: Task<Void, Never>?

    private struct ExportedBackup: Identifiable {
        let url: URL
        var id: URL { url }
    }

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

    private var snapshot: BoxContainerPresentation? { updatedPresentation ?? presentation }
    private var current: BoxContainerRowModel? { snapshot?.current }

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
        // Working state blocks new container operations (validate()
        // checks isWorking) but never traps the user in the drawer:
        // it can be closed while work continues, or the work cancelled.
        .overlay(alignment: .top) {
            if isWorking {
                HStack(spacing: 12) {
                    ProgressView("正在处理容器")
                    Button("取消") { workTask?.cancel() }
                        .accessibilityIdentifier("box-container-cancel")
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.top, 8)
            }
        }
        .onChange(of: presentation) { _, value in updatedPresentation = value }
        .alert("容器名称", isPresented: $showsNameInput) {
            TextField("请输入容器名称", text: $nameInput)
            Button("取消", role: .cancel) { pendingNameAction = nil }
            Button("保存") {
                guard let action = pendingNameAction else { return }
                pendingNameAction = nil
                perform(action, name: nameInput)
            }
        }
        .fileImporter(isPresented: $showsBackupImporter, allowedContentTypes: [.zip]) { result in
            switch result {
            case .success(let url): perform(.importBackup, backup: url)
            case .failure(let error): message = error.localizedDescription
            }
        }
        .sheet(item: $exportedBackup) { backup in
            VStack(spacing: 18) {
                Text("容器备份已生成").font(.headline)
                Text("备份包含应用数据，请妥善保管。")
                    .font(.subheadline).foregroundStyle(.secondary)
                ShareLink(item: backup.url) { Text("导出备份") }
                    .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                Button("完成") { exportedBackup = nil }
            }
            .padding(24)
            .presentationDetents([.medium])
            .onDisappear { try? FileManager.default.removeItem(at: backup.url.deletingLastPathComponent()) }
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
            if let presentation = snapshot, !presentation.containers.isEmpty {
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
        guard let presentation = snapshot, onAction != nil, !isWorking else {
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
        if case .select(let id) = action, id == snapshot?.activeContainerID { return }
        guard validate(action) else { return }
        switch action {
        case .createEmpty, .clone, .rename:
            pendingNameAction = action
            switch action {
            case .createEmpty: nameInput = "新容器"
            case .clone: nameInput = (current?.name ?? "容器") + " 副本"
            default: nameInput = current?.name ?? ""
            }
            showsNameInput = true
        case .importBackup:
            showsBackupImporter = true
        default:
            perform(action)
        }
    }

    private func perform(_ action: BoxContainerAction, name: String? = nil, backup: URL? = nil) {
        guard validate(action), let onAction else { return }
        isWorking = true
        workTask = Task { @MainActor in
            defer {
                isWorking = false
                workTask = nil
            }
            let accessed = backup?.startAccessingSecurityScopedResource() ?? false
            defer { if accessed { backup?.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await onAction(action, name, backup)
                updatedPresentation = result.presentation
                if let url = result.backupURL { exportedBackup = ExportedBackup(url: url) }
            } catch is CancellationError {
                message = "容器操作已取消。已完成的部分以容器列表为准，原始数据未删除。"
            } catch { message = error.localizedDescription }
        }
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
