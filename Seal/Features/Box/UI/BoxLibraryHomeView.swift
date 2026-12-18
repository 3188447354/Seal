import SwiftUI
import UniformTypeIdentifiers

/// The production Box root uses exactly the same copy-mode picker as signing.
/// No Apple ID, imported certificate, profile or signing-channel dependency.
struct BoxLibraryHomeView: View {
    @State private var library = BoxImportLibrary.live()
    @StateObject private var runtime = BoxRuntime()
    @ObservedObject private var multitask = BoxMultitaskManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var launchTask: Task<Void, Never>?
    @State private var records: [BoxImportedApp] = []
    @State private var damagedAppIDs: [UUID] = []
    @State private var legacyDirectoryNames: [String] = []
    @State private var legacyPromptDismissed = false
    @State private var containerSnapshots: [UUID: BoxContainerPresentation] = [:]
    @State private var containerWork = false
    @State private var showingPicker = false
    @State private var progress: String?
    @State private var noticeQueue: [String] = []
    @State private var isLoading = true
    @State private var showingLog = false
    @State private var settingsVersion = 0
    @State private var pluginVersion = 0
    @State private var pluginCounts: [UUID: Int] = [:]
    @State private var pendingLaunch: BoxLaunchURLRequest?

    private var busy: Bool { progress != nil || launchTask != nil || containerWork }
    private var runningContainerIDs: Set<UUID> { multitask.runningContainerIDs }

    private func enqueueNotice(_ text: String) {
        if noticeQueue.last != text {
            noticeQueue.append(text)
        }
    }

    private func isRunning(_ appID: UUID) -> Bool {
        guard let snapshot = containerSnapshots[appID] else { return false }
        return snapshot.containers.contains { runningContainerIDs.contains($0.id) }
    }

    private var rowModels: [BoxAppRowModel] {
        _ = settingsVersion
        _ = pluginVersion
        let healthy = records.map { record in
            BoxAppRowModel(
                id: record.id, name: record.name, version: record.version,
                bundleIdentifier: record.bundleIdentifier, iconData: record.iconData,
                packageSize: record.size, usesCustomIcon: nil,
                containerPresentation: containerSnapshots[record.id],
                runtimeSettingsPresentation: BoxRuntimeSettingsStore.presentation(
                    appID: record.id, isRunning: isRunning(record.id)),
                pluginCount: pluginCounts[record.id] ?? 0,
                isRunning: isRunning(record.id)
            )
        }
        let damaged = damagedAppIDs.map { id in
            BoxAppRowModel(
                id: id, name: "损坏的应用记录", version: "—",
                bundleIdentifier: id.uuidString, isDamaged: true)
        }
        return healthy + damaged
    }

    var body: some View {
        BoxHomeView(
            apps: rowModels,
            onImport: {
                guard !isLoading, !busy else { return }
                showingPicker = true
            },
            onLaunch: { app in launch(app: app, openURL: nil) },
            onAppAction: { app, action in
                guard !isLoading else { return }
                switch action {
                case .closeGuest:
                    BoxMultitaskManager.shared.close(appID: app.id)
                    enqueueNotice("客应用已关闭，数据保留。")
                    Task { await refreshLibrary() }
                case .remove:
                    guard !busy else {
                        enqueueNotice("正在处理其他操作，请等它完成后再移除应用。")
                        return
                    }
                    if isRunning(app.id) {
                        enqueueNotice("客应用正在运行。请先关闭客应用，再移除应用。")
                        return
                    }
                    containerWork = true
                    Task {
                        defer { containerWork = false }
                        do {
                            try await library.deleteApp(app.id, runningContainerIDs: runningContainerIDs)
                            records.removeAll { $0.id == app.id }
                            damagedAppIDs.removeAll { $0 == app.id }
                            containerSnapshots[app.id] = nil
                            await refreshLibrary()
                        } catch { enqueueNotice(message(for: error)) }
                    }
                default:
                    enqueueNotice("「\(action.rawValue)」尚未接入，未修改应用数据。")
                }
            },
            onContainerAction: { app, action, name, backup in
                guard !busy else { throw BoxBootstrapError.busy }
                containerWork = true
                defer { containerWork = false }
                do {
                    let result = try await library.performContainerAction(
                        appID: app.id, action: action, name: name, backup: backup,
                        runningContainerIDs: runningContainerIDs)
                    containerSnapshots[app.id] = result.presentation
                    if let notice = result.notice { enqueueNotice(notice) }
                    return result
                } catch {
                    if let updated = try? await library.containerPresentation(
                        app.id, runningContainerIDs: runningContainerIDs) {
                        containerSnapshots[app.id] = updated
                    }
                    throw error
                }
            },
            onCloseGuest: { app in
                BoxMultitaskManager.shared.close(appID: app.id)
                enqueueNotice("客应用已关闭，数据保留。")
                Task { await refreshLibrary() }
            },
            onClearData: { app in
                guard !busy else {
                    enqueueNotice("正在处理其他操作，请等它完成后再清除数据。")
                    return
                }
                if isRunning(app.id) {
                    enqueueNotice("客应用正在运行。请先关闭客应用，再清除数据。")
                    return
                }
                guard let activeID = containerSnapshots[app.id]?.activeContainerID else {
                    enqueueNotice("容器状态未加载，数据未清除。")
                    return
                }
                containerWork = true
                Task {
                    defer { containerWork = false }
                    do {
                        let result = try await library.performContainerAction(
                            appID: app.id, action: .clearData(activeID),
                            runningContainerIDs: runningContainerIDs)
                        containerSnapshots[app.id] = result.presentation
                        enqueueNotice(result.notice ?? "数据已清除。")
                        await refreshLibrary()
                    } catch { enqueueNotice(message(for: error)) }
                }
            },
            onDeleteApp: { app in
                guard !busy else {
                    enqueueNotice("正在处理其他操作，请等它完成后再删除应用。")
                    return
                }
                if isRunning(app.id) {
                    enqueueNotice("客应用正在运行。请先关闭客应用，再删除应用。")
                    return
                }
                containerWork = true
                Task {
                    defer { containerWork = false }
                    do {
                        try await library.deleteApp(app.id, runningContainerIDs: runningContainerIDs)
                        records.removeAll { $0.id == app.id }
                        damagedAppIDs.removeAll { $0 == app.id }
                        containerSnapshots[app.id] = nil
                        await refreshLibrary()
                    } catch { enqueueNotice(message(for: error)) }
                }
            },
            onRuntimeSettingsAction: { app, action in
                let settings = BoxRuntimeSettingsStore.apply(action, appID: app.id)
                settingsVersion += 1
                Task {
                    try? await library.updateGuestRuntimeFlags(
                        appID: app.id, diagnostics: settings.diagnostics,
                        crashCapture: settings.crashCapture)
                }
            },
            pluginHandlers: { app in
                BoxPluginHandlers(
                    load: { await library.plugins(appID: app.id) },
                    importPlugin: { url in try await library.importPlugin(appID: app.id, from: url) },
                    toggle: { plugin, enabled in
                        try await library.setPlugin(appID: app.id, name: plugin.name, enabled: enabled)
                    },
                    delete: { plugin in try await library.deletePlugin(appID: app.id, name: plugin.name) },
                    onChanged: { pluginVersion += 1; Task { await refreshPluginCounts() } })
            },
            onNameSave: { app, name in
                do {
                    let updated = try await library.renameApp(appID: app.id, name: name)
                    if let index = records.firstIndex(where: { $0.id == app.id }) {
                        records[index] = updated
                    }
                    return true
                } catch { return false }
            },
            onIconSave: { app, data in
                do {
                    let updated = try await library.setAppIcon(appID: app.id, iconData: data)
                    if let index = records.firstIndex(where: { $0.id == app.id }) {
                        records[index] = updated
                    }
                    return true
                } catch { return false }
            },
            onShowLog: { showingLog = true },
            onAppManage: { app in
                // Fresh snapshot when the drawer opens: sizes, active
                // container and running state must not be stale.
                guard !app.isDamaged else { return }
                Task {
                    if let updated = try? await library.containerPresentation(
                        app.id, runningContainerIDs: runningContainerIDs) {
                        containerSnapshots[app.id] = updated
                    }
                }
            }
        )
        .safeAreaInset(edge: .top, spacing: 0) {
            // Storage-mode honesty: when no App Group is usable by
            // host+extension, multitask runs via escape staging and
            // the user sees that (and any escape failure) here, not
            // as a silent classic-mode surprise.
            if let notice = multitask.storageNotice
                ?? (BoxStorage.isUsingAppGroup
                    && BoxStorage.extensionGroupMatch() != .mismatches
                    ? nil
                    : "App Group 不可用：多任务将用逃逸通道把客应用拷入扩展容器运行，返回 Seal 不退出；逃逸失败时才会经典模式。") {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.yellow.opacity(0.25))
                    .accessibilityIdentifier("box-storage-notice")
            }
        }
        .allowsHitTesting(!busy)
        .background {
            SealLocalFilePicker(
                isPresented: showingPicker,
                contentTypes: [UTType("com.apple.itunes.ipa") ?? .archive, .zip, .data],
                allowsMultipleSelection: true
            ) { result in
                showingPicker = false
                switch result {
                case .success(let urls):
                    guard !urls.isEmpty else { return }
                    progress = "正在导入 0/\(urls.count)"
                    Task { await importFiles(urls) }
                case .failure(let error):
                    enqueueNotice("无法读取选中的 IPA：\(error.localizedDescription)")
                case nil: break
                }
            }
        }
        .overlay {
            if let label = runtime.phase.progressTitle ?? progress {
                VStack(spacing: 16) {
                    ProgressView(label)
                        .accessibilityIdentifier(launchTask == nil ? "box-import-progress" : "box-launch-progress")
                    if let launchTask {
                        Button("取消") { launchTask.cancel() }
                            .accessibilityIdentifier("box-launch-cancel")
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .task {
            defer { isLoading = false }
            consumeLaunchError()
            await refreshLibrary()
            if let request = BoxLaunchRequestInbox.consume() {
                pendingLaunch = request
            }
            await consumePendingLaunch()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: BoxLaunchRequestInbox.notification)) { _ in
            if let request = BoxLaunchRequestInbox.consume() {
                pendingLaunch = request
                Task { await consumePendingLaunch() }
            }
        }
        // wd 适配（移植时新增）：应用页/源页 DEBUG 导入、切回 Box 页签
        // 时由入口适配层发此通知，见 BoxLibrary.swift 的
        // BoxLibraryRefreshNotice。参考树无此路，导入只在 Box 页内。
        .onReceive(NotificationCenter.default.publisher(
            for: BoxLibraryRefreshNotice.notification)) { _ in
            guard !isLoading, !busy else { return }
            Task { await refreshLibrary() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !isLoading else { return }
            consumeLaunchError()
            Task {
                await refreshLibrary()
                await consumePendingLaunch()
            }
        }
        .onChange(of: busy) { _, isBusy in
            if !isBusy {
                Task { await consumePendingLaunch() }
            }
        }
        .sheet(isPresented: $showingLog) {
            BoxLogView()
        }
        .alert("Box", isPresented: Binding(
            get: { !noticeQueue.isEmpty },
            set: { if !$0, !noticeQueue.isEmpty { noticeQueue.removeFirst() } }
        )) {
            Button("知道了", role: .cancel) {
                if !noticeQueue.isEmpty { noticeQueue.removeFirst() }
            }
        } message: {
            Text(noticeQueue.first ?? "")
        }
        .confirmationDialog(
            "检测到旧版 Box 数据",
            isPresented: Binding(
                get: { !legacyDirectoryNames.isEmpty && !legacyPromptDismissed && noticeQueue.isEmpty },
                set: { if !$0 { legacyPromptDismissed = true } }
            ),
            titleVisibility: .visible
        ) {
            Button("迁移同格式应用") {
                legacyPromptDismissed = true
                Task {
                    do {
                        let count = try await library.migrateLegacyApps()
                        enqueueNotice(count > 0
                            ? "已迁移 \(count) 个旧版 Box 应用，旧数据仍保留未删除。"
                            : "旧版 Box 数据格式与当前版本不兼容，已保留未删除，未迁移任何应用。")
                        await refreshLibrary()
                    } catch { enqueueNotice(message(for: error)) }
                }
            }
            Button("保留不动", role: .cancel) { legacyPromptDismissed = true }
        } message: {
            Text("在 Seal/\(legacyDirectoryNames.joined(separator: "、")) 发现旧版 Box 数据。"
                 + "当前版本不会自动删除或改动它；可把同格式的应用复制迁移到当前 Box，旧数据仍保留。")
        }
    }

    /// Surface a failed guest launch instead of silently landing back on
    /// the list. Consumed on appear and on every return to foreground, so
    /// a multitask/classic failure is reported when the user comes back,
    /// not at some later visit. Notices queue instead of overwriting.
    private func consumeLaunchError() {
        // boxPendingLaunchURL is diagnostic only (the payload URL is the
        // delivery channel); log and clear it so a stale value from a
        // failed return cannot be mistaken for a pending request.
        if let pending = UserDefaults.standard.string(forKey: "boxPendingLaunchURL") {
            BoxLog.write("pending launch URL diagnostic: \(pending)")
            UserDefaults.standard.removeObject(forKey: "boxPendingLaunchURL")
        }
        if let launchError = BoxConsumeLaunchError() {
            BoxLog.write("previous guest launch error: \(launchError)")
            enqueueNotice("客应用启动失败：" + launchError)
        }
    }

    private func launch(app: BoxAppRowModel, openURL: String?) {
        guard !isLoading, !busy else {
            if pendingLaunch == nil {
                pendingLaunch = BoxLaunchURLRequest(
                    appID: app.id, containerID: nil, openURL: openURL)
            }
            return
        }
        if app.isDamaged {
            enqueueNotice("该应用记录已损坏，无法启动。可在应用操作中删除该记录，其他应用不受影响。")
            return
        }
        // Already running: switch back to the live guest instead of
        // re-preparing/re-signing underneath it.
        if openURL == nil, isRunning(app.id),
           let activeID = containerSnapshots[app.id]?.activeContainerID,
           runningContainerIDs.contains(activeID) {
            Task {
                let presented = await BoxMultitaskManager.shared.launch(
                    appID: app.id, containerID: activeID)
                if presented != .started {
                    enqueueNotice("客应用正在运行但未能切回。请关闭客应用后重新启动。")
                }
            }
            return
        }
        launchTask = Task {
            defer { launchTask = nil }
            do {
                guard let executable = Bundle.main.executableURL else {
                    throw BoxSigningError.hostIdentityUnavailable
                }
                try await runtime.launch(appID: app.id, library: library,
                                         hostBundle: Bundle.main.bundleURL,
                                         hostExecutable: executable,
                                         openURL: openURL)
                await refreshLibrary()
            } catch is CancellationError {
                enqueueNotice("已取消启动准备，原始 IPA 和容器数据已保留。")
            } catch { enqueueNotice(message(for: error)) }
        }
    }

    @MainActor
    private func consumePendingLaunch() async {
        guard let request = pendingLaunch, !isLoading, !busy else { return }
        guard let appID = request.appID else {
            pendingLaunch = nil
            return
        }
        guard let record = records.first(where: { $0.id == appID }) else {
            pendingLaunch = nil
            enqueueNotice("启动请求指向的应用不在 Box 中，未启动任何应用。")
            return
        }
        pendingLaunch = nil
        if let containerID = request.containerID,
           containerSnapshots[appID]?.activeContainerID != containerID {
            if isRunning(appID) {
                enqueueNotice("客应用正在运行，无法切换容器。请先关闭客应用。")
                return
            }
            do {
                let result = try await library.performContainerAction(
                    appID: appID, action: .select(containerID),
                    runningContainerIDs: runningContainerIDs)
                containerSnapshots[appID] = result.presentation
            } catch {
                enqueueNotice("无法切换到启动请求指定的容器：" + message(for: error))
                return
            }
        }
        let app = rowModels.first { $0.id == record.id }
            ?? BoxAppRowModel(id: record.id, name: record.name, version: record.version,
                              bundleIdentifier: record.bundleIdentifier)
        launch(app: app, openURL: request.openURL)
    }

    @MainActor
    private func refreshLibrary() async {
        do {
            let listing = try await library.listing()
            records = listing.apps
            damagedAppIDs = listing.damagedAppIDs
            legacyDirectoryNames = listing.legacyDirectoryNames
            // Per-app tolerance: one failing snapshot keeps its previous
            // value instead of discarding every other app's update.
            var snapshots = containerSnapshots
            var firstError: Error?
            for record in records {
                do {
                    snapshots[record.id] = try await library.containerPresentation(
                        record.id, runningContainerIDs: runningContainerIDs)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            let liveIDs = Set(records.map(\.id))
            containerSnapshots = snapshots.filter { liveIDs.contains($0.key) }
            var counts: [UUID: Int] = [:]
            for record in records {
                counts[record.id] = await library.plugins(appID: record.id).count
            }
            pluginCounts = counts
            if let firstError {
                enqueueNotice(message(for: firstError))
            }
        } catch { enqueueNotice(message(for: error)) }
    }

    @MainActor
    private func refreshPluginCounts() async {
        var counts: [UUID: Int] = [:]
        for record in records {
            counts[record.id] = await library.plugins(appID: record.id).count
        }
        pluginCounts = counts
    }

    @MainActor
    private func importFiles(_ urls: [URL]) async {
        defer {
            for url in urls { SealPickedFileCopy.discard(at: url) }
            progress = nil
        }
        var failures: [String] = []
        var warnings: [String] = []
        var imported = 0
        for (index, url) in urls.enumerated() {
            progress = "正在导入 \(index + 1)/\(urls.count)"
            do {
                let record = try await library.importIPA(url, runningContainerIDs: runningContainerIDs)
                // An upgrade returns the existing app's ID: replace the
                // row instead of duplicating it.
                records.removeAll { $0.id == record.id }
                records.insert(record, at: 0)
                imported += 1
                // A snapshot failure after a successful import must not
                // turn the import itself into a reported failure.
                if let snapshot = try? await library.containerPresentation(
                    record.id, runningContainerIDs: runningContainerIDs) {
                    containerSnapshots[record.id] = snapshot
                }
                if !record.warnings.isEmpty {
                    warnings.append(record.name + "：" + record.warnings.joined(separator: "；"))
                }
            } catch {
                failures.append(url.lastPathComponent + "：" + message(for: error))
            }
        }
        if !failures.isEmpty || !warnings.isEmpty {
            enqueueNotice((["已导入 \(imported)/\(urls.count) 个应用。"] + failures + warnings)
                .joined(separator: "\n"))
        }
        await refreshLibrary()
    }

    private func message(for error: Error) -> String {
        if let failure = error as? ImportFailure {
            return failure.title + "：" + failure.userReason + "（" + failure.code + "）"
        }
        return error.localizedDescription
    }
}


/// Box 专属日志查看/分享：单独一份 box.log，不混 Seal 主日志。
struct BoxLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = BoxLog.read()
    @State private var confirmsClear = false
    @State private var exportURL = BoxLog.exportURL()

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Box 日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack {
                        Button("刷新") { refresh() }
                        Button("清空", role: .destructive) { confirmsClear = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        ShareLink(item: exportURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("box-log-share")
                        Button("完成") { dismiss() }
                    }
                }
            }
            .onAppear { refresh() }
            .confirmationDialog("清空 Box 日志？", isPresented: $confirmsClear,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    BoxLog.clear()
                    refresh()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清空后无法恢复。分享导出的是脱敏副本。")
            }
        }
    }

    private func refresh() {
        text = BoxLog.read()
        exportURL = BoxLog.exportURL()
    }
}
