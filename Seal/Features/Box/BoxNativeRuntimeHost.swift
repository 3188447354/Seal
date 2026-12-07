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

/// The extension receives only a file chosen through the system document picker.
/// The runtime does not get access to Seal's credentials or data directories.
struct BoxNativeRuntimeHost: View {
    let selectedGuest: BoxGuest
    @Environment(\.dismiss) private var dismiss
    @State private var monitor: AppExtensionPoint.Monitor?
    @State private var result = ""
    @State private var busy = false
    @State private var transfer: Transfer?
    @State private var containerID: UUID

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
                    .disabled(busy)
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
                Button("导出 IPA 到文件") { exportSelectedGuest() }
                    .sealPrimaryAction(cornerRadius: 14)
                    .disabled(busy)
                Text("在独立运行进程中粘贴运行配置，再选择导出的 IPA。原生模块以所选容器 UUID 保存数据，更新 IPA 不改变此目录。解释器执行真实 ARM64 指令，支持部分包内动态链接和受控 C 接口。支持部分 Foundation Objective-C 消息调用；Guest 自定义类、Swift Runtime 及 UIKit/SwiftUI 界面尚未接入。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("原生签名模块方式可使用系统 Objective-C/Swift Runtime 与 UIKit/SwiftUI；仅支持声明 ABI 2 的可信自有模块，仍不支持普通 IPA 的主程序。扩展内实际数据与宿主容器管理目录暂未同步。")
                    .font(.caption).foregroundStyle(.secondary)
                if embeddedBundleID != nil, let identities = monitor?.identities,
                   identities.count == 1, let identity = identities.first {
                    BoxNativeExtensionScene(identity: identity).frame(maxHeight: .infinity)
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
            .task {
                do { monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .boxProbeScene) }
                catch { result = error.localizedDescription }
            }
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
