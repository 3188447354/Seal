import SwiftUI
import WebKit

struct SourcePackageBrowserRequest: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let app: AppSourceApp
    let version: AppSourceVersion
    let source: AppSourceSubscription
}

struct SourcePackageBrowser: View {
    let request: SourcePackageBrowserRequest
    let viewModel: AppSourcesViewModel
    let onClose: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var progress: String?
    @State private var issue: String?

    var body: some View {
        SealDrawer(showsFooter: false, scrollsContent: false, heightTier: .fullScreen,
                   horizontalPadding: 0, fixedHeader: AnyView(header)) {
            VStack(spacing: 0) {
                if let progress {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(progress).font(.footnote)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(10)
                } else if let issue {
                    Text(issue).font(.footnote).foregroundStyle(Color.sealDanger)
                        .frame(maxWidth: .infinity)
                        .padding(10)
                }
                SourcePackageWebView(
                    url: request.url,
                    onStatus: { progress = $0; issue = $1 },
                    onOpenExternal: { url in
                        openURL(url) { accepted in
                            if !accepted { issue = "无法打开此链接。" }
                        }
                    },
                    onPackage: { file, name in
                        try await viewModel.acceptSourceBrowserPackage(at: file, filename: name, request: request)
                        onClose()
                    }
                )
            }
        } footer: {
            EmptyView()
        }
    }

    private var header: some View {
        // Keep the title on the sheet's center line even with only a trailing button.
        Text(request.app.name)
            .font(.title3.weight(.bold))
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: SealHeaderAction.diameter, alignment: .center)
            .padding(.horizontal, SealHeaderAction.diameter + 12)
            .overlay(alignment: .trailing) {
                Button(action: onClose) {
                    SealIPAActionIcon("xmark")
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .modifier(SealHeaderActionSurface())
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, SealLayout.drawerHorizontalInset)
    }
}

private struct SourcePackageWebView: UIViewRepresentable {
    let url: URL
    let onStatus: (String?, String?) -> Void
    let onOpenExternal: (URL) -> Void
    let onPackage: (URL, String) async throws -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(allowsHTTP: url.scheme == "http", onStatus: onStatus,
                    onOpenExternal: onOpenExternal, onPackage: onPackage)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        if url.scheme == "http" { configuration.websiteDataStore = .nonPersistent() }
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let onStatus: (String?, String?) -> Void
        let onOpenExternal: (URL) -> Void
        let onPackage: (URL, String) async throws -> Void
        private let allowsHTTP: Bool
        private var currentDownload: WKDownload?
        private var destination: (file: URL, name: String)?
        private var adoption: Task<Void, Never>?

        init(allowsHTTP: Bool, onStatus: @escaping (String?, String?) -> Void,
             onOpenExternal: @escaping (URL) -> Void, onPackage: @escaping (URL, String) async throws -> Void) {
            self.allowsHTTP = allowsHTTP
            self.onStatus = onStatus
            self.onOpenExternal = onOpenExternal
            self.onPackage = onPackage
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if url.absoluteString == "about:blank" || url.scheme == "blob" || isWebAddress(url) {
                decisionHandler(action.shouldPerformDownload ? .download : .allow)
            } else {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated,
                   case .miniProgram = AppSourceExternalAction.resolve(url.absoluteString) {
                    onOpenExternal(url)
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
            let response = navigationResponse.response
            let http = response as? HTTPURLResponse
            let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?
                .lowercased().hasPrefix("attachment") == true
            let package = response.url.map(AppSourcePackageTransport.hasFileExtension) == true
            let mime = response.mimeType?.lowercased()
            let isHTML = mime == "text/html" || mime == "application/xhtml+xml"
            let binary = ["application/octet-stream", "application/zip", "application/x-itunes-ipa",
                          "application/vnd.debian.binary-package"].contains(mime ?? "")
            let success = http.map { (200..<300).contains($0.statusCode) } ?? true
            decisionHandler(success && (attachment || (!isHTML && (package || binary || !navigationResponse.canShowMIMEType)))
                ? .download : .allow)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil, let url = action.request.url, isWebAddress(url) {
                webView.load(action.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            attach(download)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            attach(download)
        }

        private func attach(_ download: WKDownload) {
            guard currentDownload == nil, adoption == nil else {
                download.cancel(nil)
                return
            }
            currentDownload = download
            download.delegate = self
            onStatus("正在下载…", nil)
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
            guard currentDownload === download else { completionHandler(nil); return }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                currentDownload = nil
                completionHandler(nil)
                onStatus(nil, "网页未提供可下载的文件，请完成页面操作后重试。")
                return
            }
            let name = (suggestedFilename as NSString).lastPathComponent
            let file = FileManager.default.temporaryDirectory.appending(path: "seal-source-" + UUID().uuidString)
            destination = (file, name)
            completionHandler(file)
        }

        func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                      newRequest request: URLRequest, decisionHandler: @escaping @MainActor (WKDownload.RedirectPolicy) -> Void) {
            guard let url = request.url, isWebAddress(url),
                  response.url?.scheme != "https" || url.scheme == "https" else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard currentDownload === download, let destination else { return }
            currentDownload = nil
            self.destination = nil
            onStatus("正在验证文件…", nil)
            adoption = Task {
                defer {
                    try? FileManager.default.removeItem(at: destination.file)
                    adoption = nil
                }
                do { try await onPackage(destination.file, destination.name) }
                catch is CancellationError {}
                catch { onStatus(nil, error.localizedDescription) }
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            guard currentDownload === download else { return }
            currentDownload = nil
            if let destination { try? FileManager.default.removeItem(at: destination.file) }
            destination = nil
            onStatus(nil, "网页下载中断，请在页面内重试。")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled, currentDownload == nil, adoption == nil {
                onStatus(nil, "暂时无法打开下载页。")
            }
        }

        func stop() {
            adoption?.cancel()
            guard let download = currentDownload else { return }
            let file = destination?.file
            currentDownload = nil
            destination = nil
            download.cancel { _ in
                if let file { try? FileManager.default.removeItem(at: file) }
            }
        }

        private func isWebAddress(_ url: URL) -> Bool {
            let scheme = url.scheme?.lowercased()
            return (scheme == "https" || (allowsHTTP && scheme == "http"))
                && url.host?.isEmpty == false && url.user == nil && url.password == nil
        }
    }
}
