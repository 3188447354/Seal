import SwiftUI
import UniformTypeIdentifiers

/// The production Box root uses exactly the same copy-mode picker as signing.
/// No Apple ID, imported certificate, profile or signing-channel dependency.
struct BoxLibraryHomeView: View {
    @State private var library = BoxImportLibrary.live()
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
                progress = "正在检查应用"
                Task {
                    defer { progress = nil }
                    do {
                        let architectures = try await library.preflightGuest(app.id)
                        progress = "正在检查 Seal 签名身份"
                        guard let executable = Bundle.main.executableURL else {
                            throw BoxSigningError.hostIdentityUnavailable
                        }
                        let identity = try await library.inspectHostSigning(bundleURL: Bundle.main.bundleURL,
                                                                            executableURL: executable)
                        let kind = identity.usesDistributionCertificate ? "分发证书" : "开发证书"
                        notice = "应用准备检查通过（" + architectures.joined(separator: "、") + "），Seal 签名身份检查通过（" + kind + "）。Guest 签名及运行服务尚未接入，应用没有启动。"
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
