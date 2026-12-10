import SwiftUI
import UniformTypeIdentifiers

/// The production Box root uses exactly the same copy-mode picker as signing.
/// No Apple ID, imported certificate, profile or signing-channel dependency.
struct BoxLibraryHomeView: View {
    @State private var library = BoxImportLibrary.live()
    @State private var bootstrap = BoxBootstrap()
    @State private var records: [BoxImportedApp] = []
    @State private var showingPicker = false
    @State private var progress: String?
    @State private var notice: String?
    @State private var isLoading = true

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
                guard !isLoading, progress == nil else { return }
                showingPicker = true
            },
            onLaunch: { app in
                guard !isLoading, progress == nil else { return }
                progress = BoxBootstrapStage.preparingGuest.rawValue
                Task {
                    defer { progress = nil }
                    do {
                        guard let executable = Bundle.main.executableURL else {
                            throw BoxSigningError.hostIdentityUnavailable
                        }
                        let store = library
                        let hostBundle = Bundle.main.bundleURL
                        let result = try await bootstrap.prepare(
                            appID: app.id,
                            guest: { try await store.preflightGuest($0) },
                            host: { try await store.inspectHostSigning(bundleURL: hostBundle, executableURL: executable) },
                            environment: { try await store.initializeLaunchEnvironment($0) },
                            report: { progress = $0.rawValue }
                        )
                        notice = result.statusMessage
                    } catch { notice = message(for: error) }
                }
            }
        )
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
            if let progress {
                ProgressView(progress)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("box-import-progress")
            }
        }
        .allowsHitTesting(progress == nil)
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
