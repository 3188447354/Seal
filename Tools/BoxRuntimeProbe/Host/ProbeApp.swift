import ExtensionFoundation
import ExtensionKit
import SwiftUI
import Security

extension AppExtensionPoint {
    @Definition
    static var boxProbeScene: AppExtensionPoint {
        Name("BoxProbeScene")
        UserInterface(true)
    }
}

@main
struct ProbeApp: App {
    private let hostPID = ProcessInfo.processInfo.processIdentifier
    @State private var monitor: AppExtensionPoint.Monitor?
    @State private var error: String?
    @State private var presented = false
    @State private var sentinelAccount = ""
    @State private var sentinelPath = ""
    @State private var sentinelStatus = "尚未创建测试凭据"

    private let sentinelService = "org.seal.testing.BoxRuntimeProbe.sentinel"

    // Synthetic data only; this isolated fixture never uses real Seal credentials.
    private func createSentinel() {
        clearSentinel()
        let account = UUID().uuidString
        let url = URL.documentsDirectory.appending(path: "box-probe-host-sentinel-" + account)
        let value = Data(UUID().uuidString.utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: sentinelService,
                                    kSecAttrAccount as String: account]
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try value.write(to: url, options: .atomic)
            let status = SecItemAdd(query.merging([kSecValueData as String: value]) { _, new in new } as CFDictionary, nil)
            guard status == errSecSuccess else {
                try? FileManager.default.removeItem(at: url)
                sentinelStatus = "宿主测试钥匙串创建失败：\(status)"
                return
            }
            sentinelAccount = account
            sentinelPath = url.path
            var readback: CFTypeRef?
            let result = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { _, new in new } as CFDictionary, &readback)
            guard result == errSecSuccess, (readback as? Data) == value, try Data(contentsOf: url) == value else {
                clearSentinel()
                sentinelStatus = "宿主测试数据读回失败"
                return
            }
            sentinelStatus = "宿主文件与钥匙串测试项读回通过。复制路径和账号到扩展。"
        } catch {
            try? FileManager.default.removeItem(at: url)
            _ = SecItemDelete(query as CFDictionary)
            sentinelStatus = "宿主测试文件创建或校验失败"
        }
    }

    private func clearSentinel() {
        if !sentinelAccount.isEmpty {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: sentinelService,
                                        kSecAttrAccount as String: sentinelAccount]
            _ = SecItemDelete(query as CFDictionary)
        }
        if !sentinelPath.isEmpty { try? FileManager.default.removeItem(atPath: sentinelPath) }
        sentinelAccount = ""
        sentinelPath = ""
        sentinelStatus = "尚未创建测试凭据"
    }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Box 运行进程验证")
                Text("宿主进程 \(hostPID)")
                Button("创建合成测试凭据") { createSentinel() }
                Text(sentinelStatus).font(.footnote)
                if !sentinelAccount.isEmpty {
                    Text(sentinelAccount).textSelection(.enabled).font(.caption)
                    Text(sentinelPath).textSelection(.enabled).font(.caption)
                    Button("清除合成测试凭据") { clearSentinel() }
                }
                if let identity = monitor?.identities.first {
                    Button("打开测试界面") { presented = true }
                        .sheet(isPresented: $presented) {
                            NavigationStack {
                                ExtensionScene(identity: identity)
                                    .toolbar { Button("返回宿主") { presented = false } }
                            }
                        }
                } else {
                    Text(error ?? (monitor == nil ? "正在查找内置测试扩展" : "未发现内置测试扩展"))
                }
            }
            .padding()
            .task {
                do { monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .boxProbeScene) }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}

private struct ExtensionScene: UIViewControllerRepresentable {
    let identity: AppExtensionIdentity

    func makeUIViewController(context: Context) -> EXHostViewController {
        let controller = EXHostViewController()
        controller.configuration = .init(appExtension: identity, sceneID: "box-probe")
        return controller
    }

    func updateUIViewController(_ controller: EXHostViewController, context: Context) {}
}
