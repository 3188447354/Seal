#if DEBUG
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import WebKit
import ZIPFoundation

struct ContainerLaunchLink {
    static let scheme = "seal"
    static let host = "container"

    static func matches(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == host
    }

    static func appID(from url: URL) -> UUID? {
        guard matches(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil else { return nil }
        let path = components.percentEncodedPath
        guard path.first == "/", path.count == 37 else { return nil }
        return UUID(uuidString: String(path.dropFirst()))
    }

    static func url(for id: UUID) -> URL {
        URL(string: "\(scheme)://\(host)/\(id.uuidString.lowercased())")!
    }
}

struct ContainerLaunchRequest: Hashable {
    let appID: UUID
    private let requestID = UUID()
}

struct ContainerPackage: Codable, Identifiable, Sendable {
    let id: UUID
    let bundleIdentifier: String
    let name: String
    let version: String
    let icon: Data?
    let artifactID: UUID
    var isWebApp: Bool? = nil
}

actor ContainerPackageStore {
    static let shared = ContainerPackageStore()

    private let root: URL

    init(root: URL = .applicationSupportDirectory.appending(path: "ContainerPrototype", directoryHint: .isDirectory)) {
        self.root = root
    }

    func packages() throws -> [ContainerPackage] {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { directory in
                guard let id = UUID(uuidString: directory.lastPathComponent),
                      let record = try? read(id),
                      files.fileExists(atPath: artifactURL(for: record, in: directory).path) else { return nil }
                return record
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func importPackage(_ source: URL, replacing id: UUID?) throws {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let previous = try id.map(read)
        let isWebApp = source.pathExtension.caseInsensitiveCompare("zip") == .orderedSame
        let recordID = previous?.id ?? UUID()
        let directory = directory(for: recordID)
        let artifactID = UUID()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifact = directory.appending(path: artifactID.uuidString + (isWebApp ? ".web" : ".ipa"))
        do {
            let record: ContainerPackage
            if isWebApp {
                let manifest = try extractWebApp(from: source, to: artifact)
                let iconURL = artifact.appending(path: "icon.png")
                let icon = if let values = try? iconURL.resourceValues(forKeys: [.fileSizeKey]),
                              let size = values.fileSize, size <= 256 * 1024 {
                    try? Data(contentsOf: iconURL)
                } else {
                    nil as Data?
                }
                record = ContainerPackage(id: recordID, bundleIdentifier: manifest.id, name: manifest.name,
                                          version: manifest.version, icon: icon, artifactID: artifactID, isWebApp: true)
            } else {
                let metadata = try IPAParserService().parse(url: source)
                try files.copyItem(at: source, to: artifact)
                record = ContainerPackage(id: recordID, bundleIdentifier: metadata.bundleIdentifier,
                                          name: metadata.name, version: metadata.version, icon: metadata.iconData,
                                          artifactID: artifactID)
            }
            if let previous, previous.bundleIdentifier != record.bundleIdentifier
                || (previous.isWebApp == true) != isWebApp {
                throw ImportFailure(title: "无法更新应用", reason: "请选择同一个应用、同一种格式的安装包。",
                                    recovery: "知道了", code: "SEAL-CONTAINER-001")
            }
            try Task.checkCancellation()
            try JSONEncoder().encode(record).write(to: directory.appending(path: "Record.json"), options: .atomic)
        } catch {
            try? files.removeItem(at: artifact)
            if previous == nil { try? files.removeItem(at: directory) }
            throw error
        }
        if let previous { try? files.removeItem(at: artifactURL(for: previous, in: directory)) }
    }

    func webApp(_ id: UUID) throws -> ContainerWebApp {
        let record = try read(id)
        guard record.isWebApp == true else {
            throw ImportFailure(title: "无法打开应用", reason: "容器可运行网页应用包。此文件是原生 IPA。",
                                recovery: "知道了", code: "SEAL-CONTAINER-003")
        }
        let folder = directory(for: id)
        let resources = artifactURL(for: record, in: folder)
        guard FileManager.default.fileExists(atPath: resources.appending(path: "index.html").path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return ContainerWebApp(id: id, name: record.name, resources: resources,
                               storage: folder.appending(path: "Storage.json"))
    }

    /// Prepare a private working copy while keeping the imported IPA untouched.
    /// The returned bundle is not yet an executable container session.
    func prepareNativeApp(_ id: UUID) throws -> URL {
        let record = try read(id)
        guard record.isWebApp != true else {
            throw ImportFailure(title: "无法准备应用", reason: "请选择原生 IPA。",
                                recovery: "知道了", code: "SEAL-CONTAINER-004")
        }
        let files = FileManager.default
        let folder = directory(for: id)
        let destination = folder.appending(path: "Prepared-\(record.artifactID.uuidString)", directoryHint: .isDirectory)
        let marker = destination.appending(path: "Ready.json")
        if let data = try? Data(contentsOf: marker),
           let relative = try? JSONDecoder().decode(String.self, from: data),
           ArchivePathValidator.isSafe(relative) {
            let bundle = destination.appending(path: relative)
            if files.fileExists(atPath: bundle.appending(path: "Info.plist").path) { return bundle }
        }
        let staged = folder.appending(path: "Preparing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staged) }
        let archive = try Archive(url: artifactURL(for: record, in: folder), accessMode: .read)
        var paths = Set<String>()
        var total: UInt64 = 0
        for entry in archive {
            try Task.checkCancellation()
            let path = entry.path
            guard !IPAArchivePathPolicy.isPackagingMetadata(path) else { continue }
            guard ArchivePathValidator.isSafe(path), !path.contains("//"), entry.type != .symlink else {
                throw ImportFailure(title: "无法准备应用", reason: "IPA 包含不安全的文件路径。",
                                    recovery: "选择其他 IPA", code: "SEAL-CONTAINER-005")
            }
            let target = staged.appending(path: path).standardizedFileURL
            guard target.path.hasPrefix(staged.standardizedFileURL.path + "/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if entry.type == .directory {
                try files.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard entry.type == .file,
                  paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  entry.uncompressedSize <= 8 * 1024 * 1024 * 1024 - total else {
                throw CocoaError(.fileReadCorruptFile)
            }
            total += entry.uncompressedSize
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let checksum = try archive.extract(entry, to: target)
            guard checksum == entry.checksum else { throw CocoaError(.fileReadCorruptFile) }
        }
        let payload = staged.appending(path: "Payload", directoryHint: .isDirectory)
        let apps = try files.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "app" }
        guard apps.count == 1, let bundle = apps.first,
              let info = NSDictionary(contentsOf: bundle.appending(path: "Info.plist")),
              let identifier = info["CFBundleIdentifier"] as? String,
              identifier == record.bundleIdentifier,
              let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), !executable.contains("\\"),
              files.fileExists(atPath: bundle.appending(path: executable).path) else {
            throw ImportFailure(title: "无法准备应用", reason: "IPA 的主应用或可执行文件不完整。",
                                recovery: "选择其他 IPA", code: "SEAL-CONTAINER-006")
        }
        let relative = "Payload/" + bundle.lastPathComponent
        try JSONEncoder().encode(relative).write(to: staged.appending(path: "Ready.json"), options: .atomic)
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
        try files.moveItem(at: staged, to: destination)
        return destination.appending(path: relative)
    }

    private struct WebManifest: Decodable {
        let id: String
        let name: String
        let version: String
    }

    private func extractWebApp(from source: URL, to folder: URL) throws -> WebManifest {
        let invalid = ImportFailure(title: "无法导入应用包", reason: "检查 ZIP 中的 manifest.json、index.html 和资源文件。",
                                    recovery: "选择其他文件", code: "SEAL-CONTAINER-002")
        let archive = try Archive(url: source, accessMode: .read)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let limit = UInt64(50 * 1024 * 1024)
        var remaining = limit
        var paths = Set<String>()
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            guard index < 2000 else { throw invalid }
            let path = entry.path
            if IPAArchivePathPolicy.isPackagingMetadata(path) { continue }
            guard ArchivePathValidator.isSafe(path), !path.contains("//"),
                  entry.type == .file || entry.type == .directory else { throw invalid }
            let output = folder.appending(path: path)
            if entry.type == .directory {
                try files.createDirectory(at: output, withIntermediateDirectories: true)
                continue
            }
            guard paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  entry.uncompressedSize <= remaining else { throw invalid }
            try files.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard files.createFile(atPath: output.path, contents: nil) else { throw invalid }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let checksum = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard UInt64(chunk.count) <= remaining else { throw invalid }
                remaining -= UInt64(chunk.count)
                try handle.write(contentsOf: chunk)
            }
            guard checksum == entry.checksum else { throw invalid }
        }
        let manifestURL = folder.appending(path: "manifest.json")
        guard let size = try manifestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024,
              paths.contains("index.html"),
              files.fileExists(atPath: folder.appending(path: "index.html").path) else { throw invalid }
        let manifest = try JSONDecoder().decode(WebManifest.self, from: Data(contentsOf: manifestURL))
        guard !manifest.id.isEmpty, manifest.id.utf8.count <= 160,
              manifest.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 46 }),
              !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, manifest.name.count <= 80,
              !manifest.version.isEmpty, manifest.version.count <= 32 else { throw invalid }
        return manifest
    }

    func remove(_ id: UUID) throws {
        try FileManager.default.removeItem(at: directory(for: id))
    }

    private func read(_ id: UUID) throws -> ContainerPackage {
        let record = try JSONDecoder().decode(
            ContainerPackage.self, from: Data(contentsOf: directory(for: id).appending(path: "Record.json"))
        )
        guard record.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return record
    }

    private func directory(for id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func artifactURL(for record: ContainerPackage, in directory: URL) -> URL {
        directory.appending(path: record.artifactID.uuidString + (record.isWebApp == true ? ".web" : ".ipa"))
    }
}

struct ContainerPrototypeView: View {
    @Binding var launchRequest: ContainerLaunchRequest?

    @State private var packages: [ContainerPackage] = []
    @State private var didLoad = false
    @State private var runningApp: ContainerWebApp?
    @State private var openTask: Task<Void, Never>?
    @State private var isImporting = false
    @State private var isBusy = false
    @State private var replacement: UUID?
    @State private var removal: ContainerPackage?
    @State private var failure: String?

    var body: some View {
        Group {
            if let runningApp {
                ContainerWebView(app: runningApp) {
                    guard self.runningApp == runningApp else { return }
                    self.runningApp = nil
                    failure = "网页应用启动失败，请重新打开。"
                }
                .id(runningApp)
            } else if !didLoad {
                ProgressView()
            } else if packages.isEmpty {
                ContentUnavailableView("暂无应用", systemImage: "tray", description: Text("点右上角导入 ZIP 应用包或 IPA。"))
            } else {
                List(packages) { package in
                    row(package)
                }
            }
        }
        .navigationTitle(runningApp?.name ?? "容器")
        .toolbar(runningApp == nil ? .automatic : .hidden, for: .tabBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if runningApp != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { runningApp = nil }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        replacement = nil
                        isImporting = true
                    } label: {
                        Label("导入", systemImage: "plus")
                    }
                    .disabled(isBusy)
                }
            }
        }
        .task { await reload() }
        .onChange(of: launchRequest, initial: true) { _, request in
            if let request {
                launchRequest = nil
                open(request.appID)
            }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.zip, UTType("com.apple.itunes.ipa") ?? .data]) { result in
            let replacing = replacement
            replacement = nil
            perform {
                try await ContainerPackageStore.shared.importPackage(result.get(), replacing: replacing)
            }
        }
        .confirmationDialog("移除应用？", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), presenting: removal) { package in
            Button("移除", role: .destructive) {
                perform { try await ContainerPackageStore.shared.remove(package.id) }
            }
        } message: { package in
            Text("移除「\(package.name)」的应用包和数据，桌面图标将无法打开此记录。")
        }
        .alert("容器", isPresented: Binding(
            get: { failure != nil },
            set: { if !$0 { failure = nil } }
        )) {
            Button("知道了", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func row(_ package: ContainerPackage) -> some View {
        HStack(spacing: 12) {
            Group {
                if let data = package.icon, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "app").foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(.rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(package.name)
                Text(package.version).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if package.isWebApp == true {
                Button("打开") { open(package.id) }
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(.borderless)
            } else {
                Text("IPA").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            ShareLink(item: ContainerLaunchLink.url(for: package.id).absoluteString) {
                Label("分享测试入口", systemImage: "square.and.arrow.up")
            }
            Button("更新", systemImage: "arrow.clockwise") {
                replacement = package.id
                isImporting = true
            }
            Button("移除", systemImage: "trash", role: .destructive) { removal = package }
        }
        .disabled(isBusy)
    }

    private func open(_ id: UUID) {
        openTask?.cancel()
        openTask = Task {
            do {
                let app = try await ContainerPackageStore.shared.webApp(id)
                try Task.checkCancellation()
                if runningApp?.id != app.id { runningApp = app }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                failure = (error as? ImportFailure)?.reason ?? "这个桌面图标对应的应用已移除或尚未导入。"
            }
        }
    }

    private func reload() async {
        do { packages = try await ContainerPackageStore.shared.packages() }
        catch { failure = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        didLoad = true
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await operation()
                await reload()
            } catch is CancellationError {
                return
            } catch {
                failure = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
    }
}
struct ContainerWebApp: Hashable, Sendable {
    let id: UUID
    let name: String
    let resources: URL
    let storage: URL

    func contains(_ url: URL) -> Bool {
        url.isFileURL && url.resolvingSymlinksInPath().path.hasPrefix(resources.resolvingSymlinksInPath().path + "/")
    }
}

private struct ContainerWebView: UIViewRepresentable {
    let app: ContainerWebApp
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(app: app, onFailure: onFailure) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = configuration.userContentController
        controller.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "sealStorage")
        controller.addUserScript(WKUserScript(source: """
        window.SealStorage = Object.freeze({
            get: (key) => window.webkit.messageHandlers.sealStorage.postMessage({op: "get", key}),
            set: (key, value) => window.webkit.messageHandlers.sealStorage.postMessage({op: "set", key, value})
        });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        let entry = app.resources.appending(path: "index.html")
        if view.loadFileURL(entry, allowingReadAccessTo: app.resources) == nil {
            Task { @MainActor in onFailure() }
        }
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "sealStorage", contentWorld: .page)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        let app: ContainerWebApp
        let onFailure: () -> Void

        init(app: ContainerWebApp, onFailure: @escaping () -> Void) {
            self.app = app
            self.onFailure = onFailure
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url, app.contains(url),
                  navigationAction.targetFrame?.isMainFrame == true else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            onFailure()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            onFailure()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onFailure()
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard message.frameInfo.isMainFrame, let source = message.frameInfo.request.url,
                  app.contains(source), let body = message.body as? [String: Any],
                  let key = body["key"] as? String, !key.isEmpty, key.utf8.count <= 128 else {
                replyHandler(nil, "无效的存储请求")
                return
            }
            do {
                var values: [String: String] = [:]
                if FileManager.default.fileExists(atPath: app.storage.path) {
                    let data = try Data(contentsOf: app.storage)
                    values = try JSONDecoder().decode([String: String].self, from: data)
                }
                switch body["op"] as? String {
                case "get":
                    replyHandler(values[key] as Any? ?? NSNull(), nil)
                case "set":
                    guard let value = body["value"] as? String, value.utf8.count <= 256 * 1024 else {
                        replyHandler(nil, "数据超过大小限制")
                        return
                    }
                    values[key] = value
                    let data = try JSONEncoder().encode(values)
                    guard data.count <= 1024 * 1024 else {
                        replyHandler(nil, "应用存储空间已满")
                        return
                    }
                    try data.write(to: app.storage, options: .atomic)
                    replyHandler(true, nil)
                default:
                    replyHandler(nil, "不支持的存储操作")
                }
            } catch {
                replyHandler(nil, "无法访问应用数据")
            }
        }
    }
}
#endif
