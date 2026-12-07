#if BOX_RUNTIME_TEST
import ExtensionFoundation
import ExtensionKit
import SwiftUI
import UIKit

extension AppExtensionPoint {
    @Definition
    static var boxProbeScene: AppExtensionPoint {
        Name("BoxProbeScene")
        UserInterface(true)
    }
}

/// Test-only host: no arbitrary guest or path from an import is passed into this
/// scene. Only the fixed, embedded, normally signed test extension can be opened.
struct BoxNativeRuntimeHost: View {
    @ObservedObject var appsViewModel: AppsViewModel
    var selectedGuest: BoxGuest? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var monitor: AppExtensionPoint.Monitor?
    @State private var pid = ""
    @State private var result = ""
    @State private var busy = false
    @State private var confirmJIT = false
    @State private var transfer: Transfer?
    private struct Transfer: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var embeddedBundleID: String? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Extensions/BoxProbeScene.appex", isDirectory: true)
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              let host = Bundle.main.bundleIdentifier,
              id == host + ".BoxProbeScene" else { return nil }
        return id
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("内置原生运行测试 · Seal 宿主 PID \(ProcessInfo.processInfo.processIdentifier)")
                    .font(.footnote)
                Text("请使用测试签名和空白测试环境，不要导入真实签名私钥或账号。先验证 JIT-Less 模块与插件，再验证 JIT。")
                    .font(.caption).foregroundStyle(.secondary)
                if let selectedGuest {
                    Text("所选 IPA：\(selectedGuest.name)")
                    Text(selectedGuest.package.sha256)
                        .font(.caption2).textSelection(.enabled)
                    Button("复制预期 SHA-256") {
                        UIPasteboard.general.string = selectedGuest.package.sha256
                    }
                    Button("导出所选 IPA 到文件") { exportSelectedGuest(selectedGuest) }
                        .disabled(busy)
                    Text("保存到文件后，在下方扩展内选择同一份 IPA 并粘贴 SHA-256。系统文件选择器仅授权所选文件。本流程不请求 JIT，不共享 Seal 数据容器。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let id = embeddedBundleID, let identities = monitor?.identities,
                   identities.count == 1, let identity = identities.first {
                    BoxNativeExtensionScene(identity: identity)
                        .frame(maxHeight: .infinity)
                    if selectedGuest == nil {
                    TextField("输入上方扩展实际显示的 PID", text: $pid)
                        .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                    Button("通过 Seal 服务请求当前运行目标 JIT") {
                        confirmJIT = true
                    }.disabled(busy || Int32(pid).map { $0 <= 0 || $0 == ProcessInfo.processInfo.processIdentifier } != false)
                    .confirmationDialog("确认调试本机内置测试扩展？", isPresented: $confirmJIT, titleVisibility: .visible) {
                        Button("请求 JIT") { requestJIT(bundleID: id) }
                        Button("取消", role: .cancel) {}
                    }
                    }
                } else {
                    Text("未发现与 Seal 实际安装身份匹配的内置扩展。请检查签名、ExtensionKit 注册及系统版本。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if busy { ProgressView() }
                if !result.isEmpty { Text(result).font(.footnote).textSelection(.enabled) }
            }
            .padding()
            .navigationTitle("Box 原生运行验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }.disabled(busy)
            } }
            .interactiveDismissDisabled(busy)
            .sheet(item: $transfer) { item in
                ShareSheet(activityItems: [item.url])
                    .onDisappear { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
            }
            .task {
                do { monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .boxProbeScene) }
                catch { result = error.localizedDescription }
            }
        }
    }

    private func exportSelectedGuest(_ guest: BoxGuest) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let url = try await BoxLibrary.shared.exportIPA(for: guest.id, expectedSHA256: guest.package.sha256)
                transfer = Transfer(url: url)
            } catch {
                result = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
    }

    private func requestJIT(bundleID: String) {
        guard selectedGuest == nil, !busy, let target = Int32(pid), target > 0,
              target != ProcessInfo.processInfo.processIdentifier,
              embeddedBundleID == bundleID else { return }
        busy = true
        result = "正在通过现有 Seal JIT 服务核对目标进程。"
        Task {
            defer { busy = false }
            if let failure = await appsViewModel.enableJIT(
                bundleIdentifier: bundleID, appName: "Box 原生测试扩展",
                processID: target, requireVerifiedRunningPID: true
            ) {
                result = failure.reason
            } else {
                result = "Seal 调试服务已返回成功；请在同一扩展进程内执行 JIT 返回值测试，才可确认动态代码执行。"
            }
        }
    }
}

private struct BoxNativeExtensionScene: UIViewControllerRepresentable {
    let identity: AppExtensionIdentity
    func makeUIViewController(context: Context) -> EXHostViewController {
        let controller = EXHostViewController()
        controller.configuration = .init(appExtension: identity, sceneID: "box-probe")
        return controller
    }
    func updateUIViewController(_ controller: EXHostViewController, context: Context) {}
}
#endif
