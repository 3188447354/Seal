#if DEBUG || BOX_RUNTIME_TEST
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BoxLibraryView: View {
    let isActive: Bool
    #if BOX_RUNTIME_TEST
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
    @State private var loadFailed = false
    @ScaledMetric(relativeTo: .largeTitle) private var sealTitleSize = SealLayout.rootPageTitleSize

    private let library = BoxLibrary.shared

    private var filteredGuests: [BoxGuest] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return guests.filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.bundleIdentifier.localizedStandardContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SealLayout.rootPageSpacing) {
            SealRootPageHeader(
                title: "Box", titleSize: sealTitleSize,
                buttonLabel: "导入应用", buttonIdentifier: "box-import-toolbar-button",
                isButtonEnabled: !busy,
                action: { chooseIPA() }
            )
            searchField
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: SealLayout.appListSectionSpacing) {
                    HStack {
                        Text("容器应用")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.primary)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 12)
                        Text("\(filteredGuests.count) 个")
                            .font(.subheadline)
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                    .frame(height: SealLayout.appListHeaderHeight)
                    if busy {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在处理应用")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Color.sealTextSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SealLayout.rootSearchHorizontalInset)
                        .padding(.vertical, SealLayout.appListRowVerticalInset)
                        .sealListCard(cornerRadius: SealLayout.appListCardRadius)
                    }
                    guestList
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, SealLayout.rootListBottomInset)
            }
            .scrollContentBackground(.hidden)
            .scrollBounceBehavior(.always)
            .refreshable { await reloadGuests() }
            .scrollDismissesKeyboard(.interactively)
        }
        .padding(.horizontal, SealLayout.screenHorizontalInset)
        .padding(.top, SealLayout.rootPageTopInset)
        .sealReadableWidth()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar(.hidden, for: .navigationBar)
        .sealScreenBackground(.primary)
        .tint(.sealAccent)
        .task(id: isActive) {
            guard isActive else { return }
            await reloadGuests()
        }
        .background {
            // Match the Apps tab's copied-document flow, including providers
            // that advertise an IPA as ZIP or generic data. Box validates the
            // archive itself and never needs a signing identity just to import.
            SealLocalFilePicker(
                isPresented: importPicker,
                contentTypes: [UTType("com.apple.itunes.ipa") ?? .archive, .zip, .data]
            ) { result in
                importPicker = false
                let id = replacement
                replacement = nil
                switch result {
                case .success(let url):
                    guard !busy else {
                        SealPickedFileCopy.discard(at: url)
                        return
                    }
                    perform {
                        defer { SealPickedFileCopy.discard(at: url) }
                        try await library.importIPA(url, replacing: id)
                    }
                case .failure(let error):
                    show(error)
                case nil:
                    break
                }
            }
            .frame(width: 0, height: 0)
        }
        .sheet(isPresented: Binding(
            get: { selectedGuestID != nil },
            set: { if !$0 { selectedGuestID = nil } }
        ), onDismiss: {
            if replacement != nil { importPicker = true }
        }) {
            if let guest = guests.first(where: { $0.id == selectedGuestID }) {
                BoxGuestSheet(guest: guest, isBusy: busy, dismiss: { selectedGuestID = nil },
                              update: { replacement = guest.id; selectedGuestID = nil },
                              mutate: perform)
            }
        }
        #if BOX_RUNTIME_TEST
        .sheet(item: $runtimeGuest) { guest in
            BoxNativeRuntimeHost(selectedGuest: guest)
        }
        #endif
        .alert("Box", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("知道了", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private var searchField: some View {
        SealRootSearchField(prompt: "搜索容器应用", query: $search, identifier: "box-app-search")
    }

    @ViewBuilder
    private var guestList: some View {
        if guests.isEmpty && loading {
            HStack(spacing: 12) {
                ProgressView()
                Text("正在读取应用列表").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 160)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else if guests.isEmpty && loadFailed {
            VStack(spacing: 10) {
                Label("无法读取应用列表", systemImage: "exclamationmark.triangle")
                    .font(.body.weight(.medium))
                Button("重新读取") { Task { await reloadGuests() } }
                    .font(.subheadline.weight(.semibold))
                    .tint(.sealAccent)
            }
            .frame(maxWidth: .infinity, minHeight: 160)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else if filteredGuests.isEmpty {
            ContentUnavailableView {
                Label(guests.isEmpty ? "暂无容器应用" : "没有匹配的应用",
                      systemImage: guests.isEmpty ? "shippingbox" : "magnifyingglass")
            } description: {
                Text(guests.isEmpty ? "点击右上角 + 导入 IPA" : "请尝试其他搜索词")
                    .singleLine()
            }
            .frame(maxWidth: .infinity, minHeight: 160)
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(filteredGuests) { guest in
                    VStack(spacing: 0) {
                        guestRow(guest)
                        if guest.id != filteredGuests.last?.id {
                            SealAppListDivider()
                        }
                    }
                }
            }
            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
        }
    }

    private func guestRow(_ guest: BoxGuest) -> some View {
        Button { selectedGuestID = guest.id } label: {
            SealAppListRow {
                BoxGuestIcon(guest: guest)
            } content: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    SealAppListRowTitle(title: guest.name)
                    Text("v\(guest.package.version)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.sealTextSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Text(guest.bundleIdentifier)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.85)
            } accessory: {
                VStack(alignment: .trailing, spacing: 5) {
                    Text(guest.package.size.formatted(.byteCount(style: .file)))
                        .font(.subheadline)
                        .singleLine()
                    Text(AppImportTimeFormatter.string(from: guest.importedAt))
                        .font(.caption)
                        .singleLine()
                }
                .foregroundStyle(Color.sealTextSecondary)
                .frame(minWidth: 82, alignment: .trailing)
            }
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("box-app-row")
        .contextMenu {
            #if BOX_RUNTIME_TEST
            Button("运行应用（开发版）", systemImage: "play") { runtimeGuest = guest }
            #endif
            Button("更新 IPA", systemImage: "arrow.triangle.2.circlepath") { chooseIPA(replacing: guest.id) }
            Button("应用操作", systemImage: "ellipsis.circle") { selectedGuestID = guest.id }
        }
        .disabled(busy)
    }

    private func reloadGuests() async {
        guard !busy else { return }
        loading = true
        defer { loading = false }
        do {
            let records = try await library.guests()
            guard !Task.isCancelled else { return }
            guests = records
            loadFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
            show(error)
        }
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
                loadFailed = false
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
            VStack(alignment: .leading, spacing: 16) {
                if showContainers {
                    VStack(spacing: 0) {
                        ForEach(guest.containers) { container in
                            Button {
                                mutate { try await BoxLibrary.shared.selectContainer(container.id, for: guest.id) }
                            } label: {
                                HStack(spacing: 8) {
                                    row(container.name, sizes[container.id].map {
                                        $0.formatted(.byteCount(style: .file))
                                    } ?? "—")
                                    if container.id == guest.selectedContainerID {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.sealAccent)
                                            .accessibilityLabel("已选择")
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu { containerActions(container) }
                            if container.id != guest.containers.last?.id {
                                Divider().padding(.leading, 14)
                            }
                        }
                    }
                    .padding(.horizontal, SealLayout.cardContentInset)
                    .padding(.vertical, 4)
                    .sealContentCard(.standard)
                } else if showPlugins {
                    Text("插件文件与启用偏好独立保存。运行引擎尚未接入，不会加载任何插件。")
                        .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                    if let pluginReadError {
                        Text(pluginReadError).font(.footnote).foregroundStyle(Color.sealTextSecondary)
                    } else if let plugins {
                        if plugins.isEmpty {
                            ContentUnavailableView {
                                Label("暂无插件", systemImage: "puzzlepiece.extension")
                            } description: {
                                Text("点击下方按钮导入 dylib")
                            }
                            .frame(maxWidth: .infinity, minHeight: 160)
                            .sealListCard(cornerRadius: SealLayout.appListCardRadius)
                        }
                        ForEach(plugins) { plugin in
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle(isOn: Binding(get: { plugin.enabled }, set: { enabled in
                                    mutate { try await BoxLibrary.shared.setPluginEnabled(enabled, pluginID: plugin.id, for: guest.id) }
                                })) {
                                    Text(plugin.name).lineLimit(2)
                                }
                                Text("iOS \(plugin.minimumOS) · \(ByteCountFormatter.string(fromByteCount: plugin.size, countStyle: .file))")
                                    .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                                Divider()
                                Button("移除插件", role: .destructive) { pluginToRemove = plugin }
                                    .font(.subheadline.weight(.semibold))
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
                    HStack(spacing: 14) {
                        BoxGuestIcon(guest: guest, size: 56)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(guest.name)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text("v\(guest.package.version) · \(guest.package.size.formatted(.byteCount(style: .file)))")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.sealTextSecondary)
                                .singleLine()
                        }
                        Spacer(minLength: 0)
                    }
                    VStack(spacing: 0) {
                        Button { name = guest.name; rename = true } label: { row("App 名称", guest.name) }
                            .buttonStyle(.plain)
                        Divider().padding(.leading, 14)
                        Button { showIconOptions = true } label: {
                            row("App 图标", guest.customIconID == nil ? "使用原图" : "自定义")
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 14)
                        row("Bundle ID", guest.bundleIdentifier)
                            .contextMenu {
                                Button("复制 Bundle ID") { UIPasteboard.general.string = guest.bundleIdentifier }
                            }
                        Divider().padding(.leading, 14)
                        Button { showContainers = true } label: {
                            row("容器管理", guest.containers.first(where: { $0.id == guest.selectedContainerID })?.name ?? "")
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 14)
                        Button {
                            preparationResult = nil
                            showRuntime = true
                        } label: { row("运行设置", "运行准备检查") }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 14)
                        Button { showPlugins = true } label: { row("插件", plugins.map { "\($0.count) 个" } ?? "—") }
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, SealLayout.cardContentInset)
                    .padding(.vertical, 4)
                    .sealContentCard(.standard)
                    Button("导出 IPA") {
                        mutate {
                            let url = try await BoxLibrary.shared.exportIPA(for: guest.id)
                            share = ShareItem(url: url)
                        }
                    }
                    .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    if guest.previousPackage != nil {
                        Button("切换到保留版本") { restore = true }
                            .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    }
                }
            }
            .disabled(isBusy)
        } footer: {
            if showContainers {
                Button("新建容器") { name = ""; newContainer = true }
                    .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    .disabled(isBusy)
            } else if showPlugins {
                Button("导入 dylib") { pickerKind = .plugin; showFilePicker = true }
                    .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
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
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .disabled(isBusy)
            } else {
                VStack(spacing: 10) {
                    Button("更新 IPA", action: update)
                        .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    Button("移除应用", role: .destructive) { remove = true }
                        .font(.subheadline.weight(.semibold))
                }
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
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(.primary).layoutPriority(1)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(title == "Bundle ID" ? .middle : .tail)
                .minimumScaleFactor(0.68)
                .allowsTightening(true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 12)
    }
}

private struct BoxGuestIcon: View {
    let guest: BoxGuest
    var size: CGFloat = SealLayout.appListIconSize
    @State private var imageData: Data?

    var body: some View {
        AppIconThumbnail(primary: imageData, size: size) {
            AppIconFallbackView(title: guest.name)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size == 56 ? 14 : SealLayout.appListIconRadius, style: .continuous))
        .accessibilityHidden(true)
        .task(id: guest.customIconID ?? guest.package.id) {
            let data = await BoxLibrary.shared.icon(for: guest.id, packageID: guest.package.id, customIconID: guest.customIconID)
            if !Task.isCancelled { imageData = data }
        }
    }
}
#endif
