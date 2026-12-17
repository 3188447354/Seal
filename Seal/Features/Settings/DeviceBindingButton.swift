import SwiftUI

@MainActor
final class DeviceBindingController: ObservableObject {
    static let shared = DeviceBindingController()
    @Published private(set) var identifier: String?
    @Published private(set) var pending = false
    @Published private(set) var busy = false
    @Published private(set) var hint: String?
    private let store = DeviceBindingStore.shared

    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            identifier = try await store.check()
            hint = nil
        } catch { hint = message(for: error) }
        pending = await store.hasPending()
    }

    func start() async -> URL? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        hint = nil
        do {
            let url = try await store.begin(scheme: SealShortcutCallback.current)
            pending = true
            return url
        } catch { hint = message(for: error); return nil }
    }

    func cancel(openFailed: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await store.cancel()
            pending = false
            hint = openFailed ? "请在 Safari 中重新下载描述文件。" : nil
        } catch { hint = message(for: error) }
    }

    private func message(for error: Error) -> String {
        switch error {
        case DeviceBindingStore.Failure.expired: "绑定已超时，请重新绑定。"
        case DeviceBindingStore.Failure.storage: "请解锁设备后重新打开 Seal。"
        default: "请检查网络后重试，或前往「我的」→「设备」完成配对。"
        }
    }
}

/// Reuse the same system prompt from the device row, certificate page and source drawer.
struct DeviceBindingButton<Label: View>: View {
    @ObservedObject private var binding = DeviceBindingController.shared
    @Environment(\.openURL) private var openURL
    @State private var prompt = false
    @State private var checking = false
    var performIfAuthorized: (() async -> Bool)? = nil
    @ViewBuilder var label: (String) -> Label

    var body: some View {
        Button {
            checking = true
            Task {
                defer { checking = false }
                if await performIfAuthorized?() == true { return }
                prompt = true
            }
        } label: {
            label(binding.pending ? "继续绑定" : "绑定设备")
        }
        .disabled(checking || binding.busy)
        .alert(binding.pending ? "继续绑定" : "绑定设备", isPresented: $prompt) {
            if binding.pending {
                Button("检查绑定结果") {
                    Task {
                        await binding.refresh()
                        if binding.identifier == nil { prompt = true }
                    }
                }
                Button("取消本次绑定", role: .destructive) { Task { await binding.cancel() } }
            } else {
                Button("下载描述文件") {
                    Task {
                        guard let url = await binding.start() else { prompt = true; return }
                        openURL(url) { accepted in
                            if !accepted { Task { @MainActor in await binding.cancel(openFailed: true); prompt = true } }
                        }
                    }
                }
            }
            Button("关闭", role: .cancel) {}
        } message: {
            Text([binding.hint, binding.pending
                ? "打开「设置」→「已下载描述文件」，安装「Seal 设备绑定」后返回 Seal。"
                : "下载后前往「设置」→「已下载描述文件」，安装「Seal 设备绑定」后返回 Seal。安装会向 Seal 提交本机 UDID，用于设备绑定、购买资格验证和应用集授权。请勿转发描述文件。"
            ].compactMap { $0 }.joined(separator: "\n\n"))
        }
    }
}
