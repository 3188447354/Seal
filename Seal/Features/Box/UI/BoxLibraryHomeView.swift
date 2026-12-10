import SwiftUI
import UniformTypeIdentifiers

/// The production Box root uses exactly the same copy-mode picker as signing.
/// No Apple ID, imported certificate, profile or signing-channel dependency.
struct BoxLibraryHomeView: View {
    @State private var library = BoxImportLibrary.live()
    @StateObject private var runtime = BoxRuntime()
    @State private var launchTask: Task<Void, Never>?
    @State private var records: [BoxImportedApp] = []
    @State private var showingPicker = false
    @State private var progress: String?
    @State private var notice: String?
    @State private var isLoading = true

    private var busy: Bool { progress != nil || launchTask != nil }

    var body: some View {
        BoxHomeView(
            apps: records.map { record in
                BoxAppRowModel(
                    id: record.id, name: record.name, version: record.version,
                    bundleIdentifier: record.bundleIdentifier, iconData: record.iconData,
                    packageSize: record.size, usesCustomIcon: false,
                    containerPresentation: .init(containers: [
                        .init(id: record.containerID, name: "默认容器",
                              relativePath: "BoxV2/Library/" + record.id.uuidString + "/Containers/" + record.containerID.uuidString,
                              createdAt: record.createdAt, isRunning: nil)
                    ], activeContainerID: record.containerID)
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
            do { records = try await library.list() }
            catch { notice = message(for: error) }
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
