import SwiftUI
import UIKit
import WebKit
import SafariServices

@main
struct SupportersApp: App {
    var body: some Scene {
        WindowGroup {
            SupportersScreen()
        }
    }
}

private struct SupportersScreen: View {
    @StateObject private var browser = SupportersBrowser()
    @State private var showsBrowser = false

    var body: some View {
        NavigationStack {
            SupportersWebView(browser: browser)
                .overlay(alignment: .top) {
                    if browser.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(10)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 8)
                            .accessibilityLabel("页面加载中")
                    }
                }
                .overlay {
                    if let failure = browser.failure {
                        ContentUnavailableView {
                            Label("无法打开支持者名单", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(failure)
                        } actions: {
                            Button("重试", action: browser.reload)
                                .buttonStyle(.borderedProminent)
                            Button("在 App 内用 Safari 打开") { showsBrowser = true }
                                .buttonStyle(.bordered)
                        }
                        .background(Color(uiColor: .systemBackground))
                    }
                }
                .navigationTitle("支持者名单")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            browser.goBack()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("返回上一页")
                        .disabled(!browser.canGoBack)
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            browser.reload()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新")
                        Menu {
                            Button("在 App 内用 Safari 打开", systemImage: "safari") { showsBrowser = true }
                            ShareLink(item: browser.shareURL)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("更多")
                    }
                }
        }
        .sheet(isPresented: $showsBrowser) {
            SupportersSafariView(url: browser.shareURL)
                .ignoresSafeArea()
        }
    }
}

private struct SupportersSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

private struct SupportersWebView: UIViewRepresentable {
    let browser: SupportersBrowser
    func makeUIView(context: Context) -> WKWebView { browser.makeWebView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
private final class SupportersBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    private static let host = "zs.mjorb.eu.cc"
    private static let entry = URL(string: "https://zs.mjorb.eu.cc/supporters.php?action=login")!
    let shareURL = SupportersBrowser.entry

    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var failure: String?
    private weak var webView: WKWebView?
    private weak var refreshControl: UIRefreshControl?
    private var downloadObservation: DownloadPresenter?

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        self.webView = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.alwaysBounceVertical = true
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(reload), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        refreshControl = refresh
        webView.load(URLRequest(url: Self.entry, timeoutInterval: 20))
        return webView
    }

    @objc func reload() {
        failure = nil
        guard let webView else { return }
        if webView.url == nil {
            webView.load(URLRequest(url: Self.entry, timeoutInterval: 20))
        } else {
            webView.reloadFromOrigin()
        }
    }

    func goBack() {
        failure = nil
        webView?.goBack()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        failure = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(webView, error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(webView)
        failure = "页面已中断，点重试重新加载。"
    }

    private func finish(_ webView: WKWebView) {
        isLoading = false
        canGoBack = webView.canGoBack
        refreshControl?.endRefreshing()
    }

    private func fail(_ webView: WKWebView, _ error: Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        finish(webView)
        failure = "请检查网络后重试。"
    }

    private func isAllowed(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == Self.host && (url.port == nil || url.port == 443)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if isAllowed(url) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["https", "http"].contains(url.scheme ?? "") {
                UIApplication.shared.open(url)
            }
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url, isAllowed(url) {
            webView.load(action.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let url = response.response.url, isAllowed(url) else {
            decisionHandler(.cancel)
            return
        }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            finish(webView)
            failure = "服务器返回 HTTP \(http.statusCode)，请稍后重试。"
            decisionHandler(.cancel)
            return
        }
        if !response.canShowMIMEType
            || (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?
                .lowercased().contains("attachment") == true {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        finish(webView)
        let presenter = DownloadPresenter(webView: webView)
        downloadObservation = presenter
        download.delegate = presenter
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard frame.isMainFrame, frame.securityOrigin.host == Self.host,
              let presenter = webView.visibleController else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: "确认操作", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确认", style: .default) { _ in completionHandler(true) })
        presenter.present(alert, animated: true)
    }
}

@MainActor
private final class DownloadPresenter: NSObject, WKDownloadDelegate {
    private weak var webView: WKWebView?
    private var fileURL: URL?

    init(webView: WKWebView) { self.webView = webView }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filename = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        guard !filename.isEmpty, filename != ".", filename != ".." else { completionHandler(nil); return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(filename)
            self.fileURL = file
            completionHandler(file)
        } catch {
            completionHandler(nil)
            showFailure()
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let fileURL, let webView, let presenter = webView.visibleController else { cleanup(); return }
        let sheet = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = webView
        sheet.popoverPresentationController?.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1)
        let directory = fileURL.deletingLastPathComponent()
        sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: directory) }
        presenter.present(sheet, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        cleanup()
        showFailure()
    }

    private func cleanup() {
        if let fileURL { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
    }

    private func showFailure() {
        guard let presenter = webView?.visibleController else { return }
        let alert = UIAlertController(title: "导出失败", message: "请稍后重试。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        presenter.present(alert, animated: true)
    }
}

private extension WKWebView {
    var visibleController: UIViewController? {
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
}
