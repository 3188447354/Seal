#if BOX_RUNTIME_TEST
import ExtensionFoundation
import ExtensionKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension AppExtensionPoint {
    @Definition
    static var boxProbeScene: AppExtensionPoint {
        Name("BoxProbeScene")
        UserInterface(true)
    }

    @Definition
    static var boxLiveProcess: AppExtensionPoint {
        Name("BoxLiveProcess")
        UserInterface(false)
    }
}

/// The extension receives only Box group files or explicit picker selections.
/// Seal credentials and the widget group are not shared with the runtime.
struct BoxNativeRuntimeHost: View {
    let selectedGuest: BoxGuest
    @Environment(\.dismiss) private var dismiss
    @State private var monitor: AppExtensionPoint.Monitor?
    @State private var result = ""
    @State private var busy = false
    @State private var transfer: Transfer?
    @State private var containerID: UUID
    @State private var returnPicker = false
    @State private var confirmReturn = false
    @State private var pendingReturn: URL?
    @State private var returnContainerID: UUID?
    @State private var sharedLaunch = false
    @State private var sharedRequestID: UUID?
    @State private var remoteConnection = BoxRemoteConnection.waiting
    @State private var earlyMonitor: AppExtensionPoint.Monitor?
    @StateObject private var earlySession = BoxNativeGuestSession()

    init(selectedGuest: BoxGuest) {
        self.selectedGuest = selectedGuest
        _containerID = State(initialValue: selectedGuest.selectedContainerID)
    }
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
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(selectedGuest.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("SHA-256")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.sealTextSecondary)
                    Text(selectedGuest.package.sha256)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .textSelection(.enabled)
                    Picker("数据容器", selection: $containerID) {
                        ForEach(selectedGuest.containers) { container in
                            Text(container.name).tag(container.id)
                        }
                    }
                    .disabled(busy || sharedLaunch || earlySession.running)
                    Button("复制运行配置") {
                        do {
                            let descriptor = BoxLaunchDescriptor(
                                guestID: selectedGuest.id, containerID: containerID,
                                bundleIdentifier: selectedGuest.bundleIdentifier,
                                sha256: selectedGuest.package.sha256)
                            UIPasteboard.general.string = try descriptor.encoded()
                        } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
                    }
                    .font(.subheadline.weight(.semibold))
                    .tint(.sealAccent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(SealLayout.cardContentInset)
                .sealContentCard(.standard)
                if BoxSandbox.root != nil {
                    Button("检查普通 IPA 独立进程（实验）") { startEarlyLaunch() }
                        .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                        .disabled(busy || sharedLaunch || earlySession.running || earlyMonitor?.identities.count != 1)
                    if earlySession.running {
                        Button("结束独立进程检查") { earlySession.stop() }
                            .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    }
                    if !earlySession.message.isEmpty {
                        Text(earlySession.message).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("在 Box 中运行所选容器") { startSharedLaunch(resign: false) }
                        .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                        .disabled(busy || sharedLaunch || earlySession.running || monitor?.identities.count != 1)
                    Button("使用当前证书重签并运行") { startSharedLaunch(resign: true) }
                        .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                        .disabled(busy || sharedLaunch || earlySession.running || monitor?.identities.count != 1)
                    Text("使用 Box 专属共享目录，无需复制运行配置或 ZIP。已启用的可信 dylib 随重签副本加载；仅支持 ABI 2 原生模块。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("当前签名没有 Box 专属 App Group 权限，自动启动不可用。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("准备并重签普通 IPA 主程序") { prepareNativeMain() }
                    .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    .disabled(busy || sharedLaunch || earlySession.running)
                Text("生成原生加载准备包，仅供后续早期启动进程使用，不能直接安装或运行。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("导出 IPA 到文件") { exportSelectedGuest() }
                    .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    .disabled(busy)
                HStack(spacing: 10) {
                    Button("导出容器数据") { exportContainer() }
                        .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                    Button("同步运行数据") { returnPicker = true }
                        .sealOutlineAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                }
                .disabled(busy)
                Text("在独立运行进程中粘贴运行配置，再选择导出的 IPA。原生模块以所选容器 UUID 保存数据，更新 IPA 不改变此目录。解释器执行真实 ARM64 指令，支持部分包内动态链接和受控 C 接口。支持部分 Foundation Objective-C 消息调用；Guest 自定义类、Swift Runtime 及 UIKit/SwiftUI 界面尚未接入。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("原生签名模块方式可使用系统 Objective-C/Swift Runtime 与 UIKit/SwiftUI；仅支持声明 ABI 2 的可信自有模块，仍不支持普通 IPA 的主程序。运行前导出并导入容器 ZIP；关闭原生界面后导出返回 ZIP，再在此同步。仅同步持久文件，不是实时共享。")
                    .font(.caption).foregroundStyle(.secondary)
                if let controller = earlySession.controller {
                    BoxNativeGuestSceneView(controller: controller)
                        .frame(maxHeight: .infinity)
                } else if earlySession.running {
                    ProgressView("正在检查独立进程及启动请求")
                } else if embeddedBundleID != nil, let identities = monitor?.identities,
                   identities.count == 1, let identity = identities.first {
                    if sharedLaunch || BoxSandbox.root == nil {
                        BoxNativeExtensionScene(identity: identity, connection: $remoteConnection)
                            .id(sharedRequestID)
                            .frame(maxHeight: .infinity)
                        Text(remoteConnection.label)
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("请选择容器后运行。").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("独立运行扩展未注册，请检查安装签名与系统版本。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if busy { ProgressView() }
                if !result.isEmpty { Text(result).font(.footnote).textSelection(.enabled) }
            }
            .padding(.horizontal, SealLayout.screenHorizontalInset)
            .padding(.vertical, 12)
            .sealReadableWidth()
            .sealScreenBackground()
            .tint(.sealAccent)
            .navigationTitle("Box · JIT-Less")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }.disabled(busy)
            } }
            .interactiveDismissDisabled(busy)
            .sheet(item: $transfer) { item in
                ShareSheet(activityItems: [item.url])
                    .onDisappear { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
            }
            .fileImporter(isPresented: $returnPicker, allowedContentTypes: [.zip]) { selection in
                switch selection {
                case .success(let url):
                    pendingReturn = url
                    returnContainerID = containerID
                    confirmReturn = true
                case .failure(let error): result = error.localizedDescription
                }
            }
            .confirmationDialog("同步返回的数据到所选容器？", isPresented: $confirmReturn, titleVisibility: .visible) {
                Button("同步数据") {
                    if let url = pendingReturn, let id = returnContainerID { importContainer(url, id: id) }
                    pendingReturn = nil
                    returnContainerID = nil
                }
                Button("取消", role: .cancel) { pendingReturn = nil; returnContainerID = nil }
            } message: {
                Text("若宿主数据已变化，将拒绝覆盖。成功同步将替换持久数据并重建缓存目录。")
            }
            .task(id: sharedRequestID) {
                guard let id = sharedRequestID, let root = BoxSandbox.root else { return }
                let requested = Date()
                while !Task.isCancelled {
                    if let status = BoxLiveProcess.status(root: root, id: id) {
                        result = status.stage.label
                        if status.stage.terminal { return }
                        if status.stage == .requested, Date().timeIntervalSince(requested) > 30 {
                            result = "尚未收到独立进程确认；不代表已启动。"
                        }
                    } else {
                        result = "暂无本次运行状态；不代表已启动或已退出。"
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
            .task {
                do { monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .boxProbeScene) }
                catch { result = error.localizedDescription }
            }
            .task {
                do { earlyMonitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .boxLiveProcess) }
                catch { result = error.localizedDescription }
            }
            .onDisappear { earlySession.stop() }
        }
    }

    private func startEarlyLaunch() {
        guard !busy, !sharedLaunch, !earlySession.running,
              let identities = earlyMonitor?.identities, identities.count == 1,
              let identity = identities.first,
              let host = Bundle.main.bundleIdentifier,
              let bundle = Bundle(url: Bundle.main.bundleURL
                  .appendingPathComponent("Extensions/BoxLiveProcess.appex", isDirectory: true)),
              bundle.bundleIdentifier == host + ".BoxLiveProcess",
              identity.bundleIdentifier == bundle.bundleIdentifier else { return }
        busy = true
        let id = containerID
        Task {
            defer { busy = false }
            do {
                let requestID = try await BoxLibrary.shared.prepareEarlyMainLaunch(id, for: selectedGuest.id,
                    expectedSHA256: selectedGuest.package.sha256)
                sharedRequestID = requestID
                try await earlySession.start(identity: identity, requestID: requestID)
            } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        }
    }

    private func startSharedLaunch(resign: Bool) {
        guard !busy, !sharedLaunch, !earlySession.running else { return }
        busy = true
        let id = containerID
        Task {
            defer { busy = false }
            do {
                let requestID = try await BoxLibrary.shared.prepareSharedLaunch(id, for: selectedGuest.id,
                    expectedSHA256: selectedGuest.package.sha256, resign: resign)
                remoteConnection = .waiting
                sharedRequestID = requestID
                sharedLaunch = true
                result = "已提交运行请求，等待独立扩展启动。"
            } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        }
    }

    private func prepareNativeMain() {
        guard !busy, !sharedLaunch else { return }
        busy = true
        let id = containerID
        Task {
            defer { busy = false }
            do {
                let url = try await BoxLibrary.shared.exportPreparedNativeMain(id, for: selectedGuest.id,
                    expectedSHA256: selectedGuest.package.sha256)
                transfer = Transfer(url: url)
                result = "原生主程序准备及重签完成；尚未执行 Guest 入口。"
            } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        }
    }

    private func exportContainer() {
        guard !busy else { return }
        busy = true
        let id = containerID
        Task {
            defer { busy = false }
            do {
                let url = try await BoxLibrary.shared.exportContainerForRuntime(id, for: selectedGuest.id,
                    expectedSHA256: selectedGuest.package.sha256)
                transfer = Transfer(url: url)
            } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        }
    }

    private func importContainer(_ url: URL, id: UUID) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await BoxLibrary.shared.importContainerFromRuntime(id, for: selectedGuest.id,
                    expectedSHA256: selectedGuest.package.sha256, source: url)
                result = "已同步到所选容器。"
            } catch { result = (error as? ImportFailure)?.reason ?? error.localizedDescription }
        }
    }

    private func exportSelectedGuest() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let url = try await BoxLibrary.shared.exportIPA(for: selectedGuest.id, expectedSHA256: selectedGuest.package.sha256)
                transfer = Transfer(url: url)
            } catch {
                result = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
    }
}

private enum BoxRemoteConnection: Equatable {
    case waiting
    case connected
    case disconnected
    case failed(String)

    var label: String {
        switch self {
        case .waiting: "正在请求系统激活 Box 远程扩展"
        case .connected: "系统已激活扩展并连接远程 Scene（不代表普通 IPA 已运行）"
        case .disconnected: "系统已断开远程 Scene"
        case .failed(let message): "远程 Scene 连接失败：" + message
        }
    }
}

/// Real ExtensionKit activation and remote Scene lifetime for the supported
/// module route. This does not start a second UIApplication or attach a
/// standalone BoxEarlyRunner application to the host.
private struct BoxNativeExtensionScene: UIViewControllerRepresentable {
    let identity: AppExtensionIdentity
    @Binding var connection: BoxRemoteConnection

    @MainActor
    final class Coordinator: NSObject, EXHostViewControllerDelegate {
        var connection: Binding<BoxRemoteConnection>
        private var attached = true

        init(connection: Binding<BoxRemoteConnection>) {
            self.connection = connection
        }

        func hostViewControllerDidActivate(_ viewController: EXHostViewController) {
            publish(.connected)
        }

        func hostViewControllerWillDeactivate(_ viewController: EXHostViewController, error: (any Error)?) {
            if let error {
                publish(.failed(error.localizedDescription))
            } else {
                publish(.disconnected)
            }
        }

        private func publish(_ next: BoxRemoteConnection) {
            // Avoid mutating SwiftUI state synchronously during creation.
            Task { @MainActor [weak self] in
                guard let self, self.attached else { return }
                self.connection.wrappedValue = next
            }
        }

        func detach() {
            attached = false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(connection: $connection)
    }

    func makeUIViewController(context: Context) -> EXHostViewController {
        let controller = EXHostViewController()
        controller.delegate = context.coordinator
        controller.configuration = .init(appExtension: identity, sceneID: "box-probe")
        return controller
    }

    func updateUIViewController(_ controller: EXHostViewController, context: Context) {
        context.coordinator.connection = $connection
    }

    static func dismantleUIViewController(_ controller: EXHostViewController, coordinator: Coordinator) {
        coordinator.detach()
        controller.delegate = nil
        controller.configuration = nil
    }
}
#endif
