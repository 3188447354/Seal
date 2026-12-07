import ExtensionFoundation
import ExtensionKit
import SwiftUI
import Security

@main
struct ProbeScene: AppExtension {
    @Bind var extensionPoint: AppExtensionPoint {
        #if BOX_RUNTIME_TEST
        Identifier(host: "com.mjorb.seal", name: "BoxProbeScene")
        #else
        Identifier(host: "org.seal.testing.BoxRuntimeProbe", name: "BoxProbeScene")
        #endif
    }

    var configuration: AppExtensionSceneConfiguration {
        AppExtensionSceneConfiguration(PrimitiveAppExtensionScene(id: "box-probe") {
            ProbeView()
        })
    }
}

private struct ProbeView: View {
    @AppStorage("BoxProbeMarker") private var marker = ""
    @State private var written = false
    @State private var hostAccount = ""
    @State private var hostPath = ""
    @State private var isolationResult = "未测试隔离"

    private func verifyIsolation() {
        guard let id = UUID(uuidString: hostAccount.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            isolationResult = "请输入宿主生成的测试账号 UUID"
            return
        }
        let url = URL(fileURLWithPath: hostPath.trimmingCharacters(in: .whitespacesAndNewlines))
        // Limit the probe to the synthetic fixture's exact sentinel name.
        guard url.lastPathComponent == "box-probe-host-sentinel-" + id.uuidString,
              url.deletingLastPathComponent().lastPathComponent == "Documents" else {
            isolationResult = "请输入宿主生成的测试文件路径"
            return
        }
        let ownAccount = UUID().uuidString
        let ownQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "org.seal.testing.BoxRuntimeProbe.extension-control",
                                       kSecAttrAccount as String: ownAccount]
        let marker = Data([42])
        let added = SecItemAdd(ownQuery.merging([kSecValueData as String: marker]) { _, new in new } as CFDictionary, nil)
        defer { _ = SecItemDelete(ownQuery as CFDictionary) }
        var ownData: CFTypeRef?
        let controlStatus = SecItemCopyMatching(ownQuery.merging([kSecReturnData as String: true]) { _, new in new } as CFDictionary, &ownData)
        guard added == errSecSuccess, controlStatus == errSecSuccess, (ownData as? Data) == marker else {
            isolationResult = "扩展自身钥匙串正向对照失败：\(added)/\(controlStatus)，隔离结果无效"
            return
        }
        let hostQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: "org.seal.testing.BoxRuntimeProbe.sentinel",
                                        kSecAttrAccount as String: id.uuidString,
                                        kSecReturnData as String: true]
        var hostData: CFTypeRef?
        let status = SecItemCopyMatching(hostQuery as CFDictionary, &hostData)
        // Read only the synthetic sentinel; never display its contents.
        let fileReadable: Bool
        do { _ = try Data(contentsOf: url); fileReadable = true }
        catch { fileReadable = false }
        if status == errSecSuccess || fileReadable {
            isolationResult = "隔离失败：宿主测试项可读取（文件：\(fileReadable)，钥匙串：\(status)）"
        } else if status == errSecItemNotFound || status == errSecMissingEntitlement {
            isolationResult = "未读取到宿主测试项（钥匙串：\(status)）。仍须确认宿主测试项有效、路径无误并重复验收。"
        } else {
            isolationResult = "钥匙串返回未预期状态 \(status)，不能判定隔离通过。"
        }
    }

    var body: some View {
        ScrollView {
          VStack(spacing: 16) {
            Text("扩展原生界面")
            Text("扩展进程 \(ProcessInfo.processInfo.processIdentifier)")
            TextField("扩展测试数据", text: $marker)
                .textFieldStyle(.roundedBorder)
                .onChange(of: marker) { written = false }
            Button("写入文件") {
                do {
                    let file = URL.documentsDirectory.appending(path: "box-probe.txt")
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try marker.write(to: file, atomically: true, encoding: .utf8)
                    written = try String(contentsOf: file, encoding: .utf8) == marker
                } catch { written = false }
            }
            Text(written ? "文件写入并读回成功" : "尚未确认文件读写")
            Divider()
            Text("合成凭据隔离验证").font(.headline)
            TextField("宿主测试账号 UUID", text: $hostAccount).textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("宿主测试文件完整路径", text: $hostPath).textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("验证读取限制") { verifyIsolation() }
            Text(isolationResult).font(.footnote)
            Divider()
            NativeRuntimeProbe()
            #if BOX_RUNTIME_TEST
            Divider()
            ImportedGuestRuntime()
            #endif
        }
          .padding()
        }
    }
}
