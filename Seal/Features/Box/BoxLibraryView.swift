#if DEBUG || BOX_RUNTIME_TEST
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BoxLibraryView: View {
    let isActive: Bool
    #if BOX_RUNTIME_TEST
    let appsViewModel: AppsViewModel
    @State private var showNativeRuntimeTest = false
    @State private var runtimeGuest: BoxGuest?
    #endif
    @State private var guests: [BoxGuest] = []
    @State private var search = ""
    @State private var selectedGuestID: UUID?
    @State private var importPicker = false
    @State private var replacement: UUID?
    @State private var busy = false
    @State private var failure: String?
    @State private var loading = true

    private let library = BoxLibrary.shared

    private var filteredGuests: [BoxGuest] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return guests.filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.bundleIdentifier.localizedStandardContains(query)
        }
    }

    var body: some View {
        List {
            #if BOX_RUNTIME_TEST
            Section("真机运行验证") {
                Button("打开内置原生运行目标") {
                    runtimeGuest = nil
                    showNativeRuntimeTest = true
                }
                Text("支持自有签名 ABI 1 模块的独立进程测试。长按 Box 应用可进入不请求 JIT 的导入流程；普通 IPA 入口仍未接入。")
                    .font(.footnote).foregroundStyle(Color.sealTextSecondary)
            }
            #endif
            if loading {
                ProgressView()
            } else if guests.isEmpty {
                Button("导入 IPA") { chooseIPA() }
            } else if filteredGuests.isEmpty {
                Text("没有匹配的应用").foregroundStyle(Color.sealTextSecondary)
            } else {
                Section("容器应用") {
                    ForEach(filteredGuests) { guest in
                        guestRow(guest)
                    }
                }
            }
        }
        .navigationTitle("Box")
        .searchable(text: $search, prompt: "搜索容器应用")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { chooseIPA() } label: {
                    Image(systemName: "plus").sealNavigationActionLabel(primary: true)
                }
                .accessibilityLabel("导入 IPA")
                .disabled(busy)
            }
        }
        .task(id: isActive) {
            guard isActive, !busy else { return }
            defer { loading = false }
            do {
                let records = try await library.guests()
                if !Task.isCancelled { guests = records }
            } catch {
                if !Task.isCancelled { show(error) }
            }
        }
        .fileImporter(isPresented: $importPicker, allowedContentTypes: [UTType("com.apple.itunes.ipa") ?? .data]) { result in
            let id = replacement
            replacement = nil
            perform { try await library.importIPA(result.get(), replacing: id) }
        }
        .sheet(isPresented: Binding(
            get: { selectedGuestID != nil },
            set: { if !$0 { selectedGuestID = nil } }
        )) {
            if let guest = guests.first(where: { $0.id == selectedGuestID }) {
                BoxGuestSheet(guest: guest, isBusy: busy, dismiss: { selectedGuestID = nil },
                              update: { selectedGuestID = nil; chooseIPA(replacing: guest.id) },
                              mutate: perform)
            }
        }
        #if BOX_RUNTIME_TEST
        .sheet(isPresented: $showNativeRuntimeTest) {
            BoxNativeRuntimeHost(appsViewModel: appsViewModel, selectedGuest: runtimeGuest)
        }
        #endif
        .alert("Box", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("知道了", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func guestRow(_ guest: BoxGuest) -> some View {
        Button { selectedGuestID = guest.id } label: {
            HStack(spacing: 12) {
                BoxGuestIcon(guest: guest)
                VStack(alignment: .leading, spacing: 3) {
                    Text(guest.name).foregroundStyle(.primary)
                    Text("v\(guest.package.version) · \(ByteCountFormatter.string(fromByteCount: guest.package.size, countStyle: .file))")
                        .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            #if BOX_RUNTIME_TEST
            Button("运行自有模块（不请求 JIT）") {
                runtimeGuest = guest
                showNativeRuntimeTest = true
            }
            #endif
            Button("更新 IPA") { chooseIPA(replacing: guest.id) }
            Button("应用操作") { selectedGuestID = guest.id }
        }
        .disabled(busy)
    }

    private func chooseIPA(replacing id: UUID? = nil) {
        replacement = id
        importPicker = true
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await action()
                guests = try await library.guests()
            } catch { show(error) }
        }
    }

    private func show(_ error: Error) {
        failure = (error as? ImportFailure)?.reason ?? error.localizedDescription
    }
}

private struct BoxGuestSheet: View {
    let guest: BoxGuest
    let isBusy: Bool
    let dismiss: () -> Void
    let update: () -> Void
    let mutate: (@escaping () async throws -> Void) -> Void

    @State private var rename = false
    @State private var remove = false
    @State private var showContainers = false
    @State private var showRuntime = false
    @State private var showPlugins = false
    @State private var plugins: [BoxPluginStorage.Record]?
    @State private var pluginReadError: String?
    @State private var pluginToRemove: BoxPluginStorage.Record?
    @State private var preparationResult: String?
    @State private var newContainer = false
    @State private var restore = false
    @State private var name = ""
    @State private var containerToRename: BoxGuest.Container?
    @State private var containerToRemove: BoxGuest.Container?
    @State private var containerToRestore: BoxGuest.Container?
    private enum PickerKind { case icon, backup, plugin }
    @State private var pickerKind: PickerKind = .icon
    @State private var showFilePicker = false
    @State private var showIconOptions = false
    @State private var containerToClear: BoxGuest.Container?
    @State private var sizes: [UUID: Int64] = [:]
    @State private var showRestoreConfirmation = false
    @State private var restoreSource: URL?
    @State private var share: ShareItem?

    private struct ShareItem: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        SealDrawer(title: showContainers ? "容器管理" : (showRuntime ? "运行设置" : (showPlugins ? "插件管理" : "应用操作")),
                   closeTitle: showContainers || showRuntime || showPlugins ? "返回" : "关闭",
                   onClose: {
                       if showContainers { showContainers = false }
                       else if showRuntime { showRuntime = false }
                       else if showPlugins { showPlugins = false }
                       else { dismiss() }
                   }, heightTier: .standard) {
            VStack(alignment: .leading, spacing: 12) {
                if showContainers {
                    ForEach(guest.containers) { container in
                        Button {
                            mutate { try await BoxLibrary.shared.selectContainer(container.id, for: guest.id) }
                        } label: {
                            HStack {
                                row(container.name, sizes[container.id].map {
                                    ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
                                } ?? "—")
                                if container.id == guest.selectedContainerID {
                                    Image(systemName: "checkmark").accessibilityLabel("已选择")
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu { containerActions(container) }
                    }
                } else if showPlugins {
                    Text("插件文件与启用偏好独立保存。运行引擎尚未接入，不会加载任何插件。")
                        .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                    if let pluginReadError {
                        Text(pluginReadError).font(.footnote).foregroundStyle(Color.sealTextSecondary)
                    } else if let plugins {
                        if plugins.isEmpty { Text("暂无插件").foregroundStyle(Color.sealTextSecondary) }
                        ForEach(plugins) { plugin in
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle(isOn: Binding(get: { plugin.enabled }, set: { enabled in
                                    mutate { try await BoxLibrary.shared.setPluginEnabled(enabled, pluginID: plugin.id, for: guest.id) }
                                })) {
                                    Text(plugin.name).lineLimit(2)
                                }
                                Text("iOS \(plugin.minimumOS) · \(ByteCountFormatter.string(fromByteCount: plugin.size, countStyle: .file))")
                                    .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                                Button("移除插件", role: .destructive) { pluginToRemove = plugin }
                                    .font(.footnote)
                            }
                            .padding(SealLayout.cardContentInset)
                            .sealListCard(cornerRadius: SealLayout.standardCardCornerRadius)
                        }
                    } else { ProgressView() }
                } else if showRuntime {
                    VStack(alignment: .leading, spacing: 10) {
                        row("最低系统", "iOS " + guest.package.executable.minimumOS)
                        row("架构", guest.package.executable.architectures.joined(separator: ", "))
                        row("签名条目", guest.package.executable.hasSignature ? "存在（未验签）" : "未发现")
                        Divider()
                        Text("原生运行引擎尚未接入。以下检查仅验证原包、容器目录、完整应用包展开及内置动态库格式，不会启动应用、验证签名或启用 JIT。")
                            .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                        if let preparationResult {
                            Text(preparationResult).font(.footnote).foregroundStyle(.primary)
                                .accessibilityLabel(preparationResult)
                        }
                    }
                    .padding(SealLayout.cardContentInset)
                    .sealListCard(cornerRadius: SealLayout.standardCardCornerRadius)
                } else {
                    HStack(spacing: 12) {
                        BoxGuestIcon(guest: guest)
                        VStack(alignment: .leading) {
                            Text(guest.name).font(.headline)
                            Text("v\(guest.package.version) · \(ByteCountFormatter.string(fromByteCount: guest.package.size, countStyle: .file))")
                                .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                        }
                    }
                    Button { name = guest.name; rename = true } label: { row("App 名称", guest.name) }
                        .buttonStyle(.plain)
                    Button { showIconOptions = true } label: {
                        row("App 图标", guest.customIconID == nil ? "使用原图" : "自定义")
                    }
                    .buttonStyle(.plain)
                    row("Bundle ID", guest.bundleIdentifier)
                        .contextMenu {
                            Button("复制 Bundle ID") { UIPasteboard.general.string = guest.bundleIdentifier }
                        }
                    Button { showContainers = true } label: {
                        row("容器管理", guest.containers.first(where: { $0.id == guest.selectedContainerID })?.name ?? "")
                    }
                    .buttonStyle(.plain)
                    Button {
                        preparationResult = nil
                        showRuntime = true
                    } label: { row("运行设置", "运行准备检查") }
                    .buttonStyle(.plain)
                    Button { showPlugins = true } label: { row("插件", plugins.map { "\($0.count) 个" } ?? "—") }
                        .buttonStyle(.plain)
                    Button("更新 IPA", action: update)
                    Button("导出 IPA") {
                        mutate {
                            let url = try await BoxLibrary.shared.exportIPA(for: guest.id)
                            share = ShareItem(url: url)
                        }
                    }
                    if guest.previousPackage != nil { Button("切换到保留版本") { restore = true } }
                }
            }
            .disabled(isBusy)
        } footer: {
            if showContainers {
                Button("新建容器") { name = ""; newContainer = true }
                    .sealPrimaryAction(cornerRadius: 14)
                    .disabled(isBusy)
            } else if showPlugins {
                Button("导入 dylib") { pickerKind = .plugin; showFilePicker = true }
                    .sealPrimaryAction(cornerRadius: 14)
                    .disabled(isBusy || pluginReadError != nil)
            } else if showRuntime {
                Button(isBusy ? "检查中…" : "检查运行准备") {
                    preparationResult = nil
                    mutate {
                        do {
                            let result = try await BoxLibrary.shared.validateRuntimePreparation(for: guest.id)
                            preparationResult = "应用包展开与原包校验通过（\(result.executable.architectures.joined(separator: ", "))），检查了 \(result.embeddedLibraries.count) 个内置动态库。尚未验证签名、链接及原生启动。"
                        } catch {
                            preparationResult = (error as? ImportFailure).map { "\($0.code)：\($0.reason)" } ?? error.localizedDescription
                        }
                    }
                }
                .sealPrimaryAction(cornerRadius: 14)
                .disabled(isBusy)
            } else {
                Button("移除应用", role: .destructive) { remove = true }
                    .disabled(isBusy)
            }
        }
        .alert("App 名称", isPresented: $rename) {
            TextField("名称", text: $name)
            Button("保存") { mutate { try await BoxLibrary.shared.renameGuest(guest.id, name: name) } }
            Button("恢复原名") { mutate { try await BoxLibrary.shared.renameGuest(guest.id, name: "") } }
            Button("取消", role: .cancel) {}
        }
        .alert("新建容器", isPresented: $newContainer) {
            TextField("容器名称", text: $name)
            Button("创建") { mutate { try await BoxLibrary.shared.addContainer(for: guest.id, name: name) } }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名容器", isPresented: Binding(
            get: { containerToRename != nil },
            set: { if !$0 { containerToRename = nil } }
        ), presenting: containerToRename) { container in
            TextField("容器名称", text: $name)
            Button("保存") { mutate { try await BoxLibrary.shared.renameContainer(container.id, for: guest.id, name: name) } }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除数据容器？", isPresented: Binding(
            get: { containerToRemove != nil },
            set: { if !$0 { containerToRemove = nil } }
        ), titleVisibility: .visible, presenting: containerToRemove) { container in
            Button("删除", role: .destructive) {
                mutate { try await BoxLibrary.shared.removeContainer(container.id, for: guest.id) }
            }
        } message: { container in
            Text("将删除「\(container.name)」中的所有数据。")
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: pickerKind == .icon ? [.image] : (pickerKind == .backup ? [.zip] : [UTType(filenameExtension: "dylib") ?? .data])) { result in
            switch pickerKind {
            case .icon:
                mutate { try await BoxLibrary.shared.setGuestIcon(guest.id, from: result.get()) }
            case .plugin:
                mutate { try await BoxLibrary.shared.importPlugin(result.get(), for: guest.id) }
            case .backup:
                switch result {
                case .success(let url):
                    restoreSource = url
                    showRestoreConfirmation = true
                case .failure(let error):
                    containerToRestore = nil
                    mutate { throw error }
                }
            }
        }
        .confirmationDialog("移除插件？", isPresented: Binding(
            get: { pluginToRemove != nil },
            set: { if !$0 { pluginToRemove = nil } }
        ), titleVisibility: .visible, presenting: pluginToRemove) { plugin in
            Button("移除", role: .destructive) {
                mutate { try await BoxLibrary.shared.removePlugin(plugin.id, for: guest.id) }
            }
        } message: { plugin in
            Text(plugin.name)
        }
        .task(id: !isBusy) {
            guard !isBusy else { return }
            do {
                let result = try await BoxLibrary.shared.plugins(for: guest.id)
                if !Task.isCancelled { plugins = result; pluginReadError = nil }
            } catch {
                if !Task.isCancelled { plugins = nil; pluginReadError = (error as? ImportFailure)?.reason ?? error.localizedDescription }
            }
        }
        .confirmationDialog("App 图标", isPresented: $showIconOptions, titleVisibility: .visible) {
            Button("选取图片") { containerToRestore = nil; pickerKind = .icon; showFilePicker = true }
            if guest.customIconID != nil {
                Button("恢复原图") { mutate { try await BoxLibrary.shared.setGuestIcon(guest.id, from: nil) } }
            }
        }
        .confirmationDialog("清理容器缓存？", isPresented: Binding(
            get: { containerToClear != nil },
            set: { if !$0 { containerToClear = nil } }
        ), titleVisibility: .visible, presenting: containerToClear) { container in
            Button("清理缓存", role: .destructive) {
                mutate { try await BoxLibrary.shared.clearContainerCaches(container.id, for: guest.id) }
            }
        } message: { container in
            Text("清理「\(container.name)」的缓存和临时文件，保留文档和设置。")
        }
        .confirmationDialog("用备份替换容器数据？", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
            Button("替换数据", role: .destructive) {
                guard let container = containerToRestore, let source = restoreSource else { return }
                restoreSource = nil
                containerToRestore = nil
                mutate { try await BoxLibrary.shared.restoreContainer(container.id, for: guest.id, from: source) }
            }
            Button("取消", role: .cancel) { restoreSource = nil; containerToRestore = nil }
        } message: {
            if let container = containerToRestore { Text("「\(container.name)」的现有数据将被备份内容替换。") }
        }
        .sheet(item: $share) { item in
            ShareSheet(activityItems: [item.url])
                .onDisappear { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
        }
        .task(id: showContainers && !isBusy) {
            guard showContainers, !isBusy else { return }
            let measured = try? await BoxLibrary.shared.containerSizes(for: guest.id)
            if !Task.isCancelled { sizes = measured ?? [:] }
        }
        .confirmationDialog("切换到保留版本？", isPresented: $restore, titleVisibility: .visible) {
            Button("切换版本") { mutate { try await BoxLibrary.shared.rollbackPackage(for: guest.id) } }
        } message: {
            Text(guest.previousContainers == nil
                 ? "此旧记录没有容器快照。切换后会沿用当前容器数据。"
                 : "同时切换到该版本的容器数据。当前版本和数据会保留，可再次切换回来。")
        }
        .confirmationDialog("移除应用及其所有数据容器？", isPresented: $remove, titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                dismiss()
                mutate { try await BoxLibrary.shared.removeGuest(guest.id) }
            }
        }
    }

    private func containerActions(_ container: BoxGuest.Container) -> some View {
        Group {
            Button("重命名") { name = container.name; containerToRename = container }
            Button("克隆") {
                mutate {
                    let cloneName = String(container.name.prefix(76)) + " 副本"
                    try await BoxLibrary.shared.addContainer(for: guest.id, name: cloneName, cloning: container.id)
                }
            }
            Button("导出备份") {
                mutate {
                    let url = try await BoxLibrary.shared.backupContainer(container.id, for: guest.id)
                    share = ShareItem(url: url)
                }
            }
            Button("恢复备份") { containerToRestore = container; pickerKind = .backup; showFilePicker = true }
            Button("清理缓存") { containerToClear = container }
            Button("删除容器", role: .destructive) { containerToRemove = container }
                .disabled(container.id == guest.selectedContainerID)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value).lineLimit(1).foregroundStyle(Color.sealTextSecondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 5)
    }
}

private struct BoxGuestIcon: View {
    let guest: BoxGuest
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else { Image(systemName: "app").foregroundStyle(Color.sealTextSecondary) }
        }
        .frame(width: 44, height: 44)
        .clipShape(.rect(cornerRadius: 10))
        .accessibilityHidden(true)
        .task(id: guest.customIconID ?? guest.package.id) {
            let data = await BoxLibrary.shared.icon(for: guest.id, packageID: guest.package.id, customIconID: guest.customIconID)
            if !Task.isCancelled { image = data.flatMap { UIImage(data: $0) } }
        }
    }
}
#endif
