import SwiftUI
import UniformTypeIdentifiers

/// The production Box root uses exactly the same copy-mode picker as signing.
/// No Apple ID, imported certificate, profile or signing-channel dependency.
struct BoxLibraryHomeView: View {
    @State private var library = BoxImportLibrary.live()
    @StateObject private var runtime = BoxRuntime()
    @State private var launchTask: Task<Void, Never>?
    @State private var records: [BoxImportedApp] = []
    @State private var containerSnapshots: [UUID: BoxContainerPresentation] = [:]
    @State private var containerWork = false
    @State private var showingPicker = false
    @State private var progress: String?
    @State private var notice: String?
    @State private var isLoading = true

    private var busy: Bool { progress != nil || launchTask != nil || containerWork }

    var body: some View {
        BoxHomeView(
            apps: records.map { record in
                BoxAppRowModel(
                    id: record.id, name: record.name, version: record.version,
                    bundleIdentifier: record.bundleIdentifier, iconData: record.iconData,
                    packageSize: record.size, usesCustomIcon: false,
                    containerPresentation: containerSnapshots[record.id]
                )
            },
            onImport: {
                guard !isLoading, !busy else { return }
                showingPicker = true
            },
            onLaunch: { app in
                guard !isLoading, !busy else { return }
                launchTask = Task {
                    defer { launchTask = nil }
                    do {
                        guard let executable = Bundle.main.executableURL else {
                            throw BoxSigningError.hostIdentityUnavailable
                        }
                        try await runtime.launch(appID: app.id, library: library,
                                                 hostBundle: Bundle.main.bundleURL,
                                                 hostExecutable: executable)
                    } catch is CancellationError {
                        notice = "已取消启动准备，原始 IPA 和容器数据已保留。"
                    } catch { notice = message(for: error) }
                }
            },
            onAppAction: { app, action in
                guard !isLoading, !busy else { return }
                switch action {
                case .closeGuest:
                    BoxMultitaskManager.shared.close(appID: app.id)
                    notice = "客应用已关闭，数据保留。"
                case .remove:
                    containerWork = true
                    Task {
                        defer { containerWork = false }
                        do {
                            try await library.deleteApp(app.id)
                            records.removeAll { $0.id == app.id }
                            containerSnapshots[app.id] = nil
                            await refreshLibrary()
                        } catch { notice = message(for: error) }
                    }
                default:
                    notice = "「\(action.rawValue)」尚未接入，未修改应用数据。"
                }
            },
            onContainerAction: { app, action, name, backup in
                guard !busy else { throw BoxBootstrapError.busy }
                containerWork = true
                defer { containerWork = false }
                do {
                    let result = try await library.performContainerAction(appID: app.id, action: action, name: name, backup: backup)
                    containerSnapshots[app.id] = result.presentation
                    return result
                } catch {
                    if let updated = try? await library.containerPresentation(app.id) {
                        containerSnapshots[app.id] = updated
                    }
                    throw error
                }
            }
        )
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
                    notice = "无法读取选中的 IPA：\(error.localizedDescription)"
                case nil: break
                }
            }
        }
        .overlay {
            if let label = runtime.phase.progressTitle ?? progress ?? (launchTask != nil ? "正在处理启动请求" : nil) {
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
            await refreshLibrary()
        }
        .alert("Box", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("知道了", role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    @MainActor
    private func refreshLibrary() async {
        do {
            records = try await library.list()
            var snapshots: [UUID: BoxContainerPresentation] = [:]
            for record in records {
                snapshots[record.id] = try await library.containerPresentation(record.id)
            }
            containerSnapshots = snapshots
        } catch { notice = message(for: error) }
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
                let record = try await library.importIPA(url)
                records.insert(record, at: 0)
                imported += 1
                containerSnapshots[record.id] = try await library.containerPresentation(record.id)
                if !record.warnings.isEmpty {
                    warnings.append(record.name + "：" + record.warnings.joined(separator: "；"))
                }
            } catch {
                failures.append(url.lastPathComponent + "：" + message(for: error))
            }
        }
        if !failures.isEmpty || !warnings.isEmpty {
            notice = (["已导入 \(imported)/\(urls.count) 个应用。"] + failures + warnings).joined(separator: "\n")
        }
    }

    private func message(for error: Error) -> String {
        if let failure = error as? ImportFailure {
            return failure.title + "：" + failure.userReason + "（" + failure.code + "）"
        }
        return error.localizedDescription
    }
}
