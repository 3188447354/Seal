#if BOX_RUNTIME_TEST
import CryptoKit
import Darwin
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Test-only native ABI for developer-owned, signed modular IPA packages.
/// Ordinary application entry points are NOT this ABI. Normal OS loader
/// validation is retained. This target has no Seal credential dependencies.
private struct ModularGuestError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
    init(_ reason: String) { self.reason = reason }
}

private struct ModularGuest: Sendable {
    let root: URL
    let module: URL
    let plugin: URL?
    let digest: String
    let name: String

    static func prepare(_ source: URL) throws -> Self {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let root = URL.cachesDirectory.appendingPathComponent("ModularGuest-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let limit = 512 * 1024 * 1024
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, size > 0, size <= limit else {
                throw ModularGuestError("测试 IPA 必须为不超过 512 MB 的普通文件。")
            }
            let copy = root.appendingPathComponent("input.ipa")
            guard fm.createFile(atPath: copy.path, contents: nil) else {
                throw ModularGuestError("无法创建暂存文件。")
            }
            var digest = SHA256()
            var total = 0
            do {
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                let output = try FileHandle(forWritingTo: copy)
                defer { try? output.close() }
                while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty {
                    try Task.checkCancellation()
                    total += bytes.count
                    guard total <= limit else { throw ModularGuestError("IPA 超出导入限制。") }
                    digest.update(data: bytes)
                    try output.write(contentsOf: bytes)
                }
            }
            guard total == size else { throw ModularGuestError("导入文件发生变化。") }
            let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
            let bundle = try BoxArchiveInspection.materialize(copy, in: root,
                supportedOS: ProcessInfo.processInfo.operatingSystemVersion)
            try fm.removeItem(at: copy)
            let data = try Data(contentsOf: bundle.appURL.appendingPathComponent("Info.plist"))
            guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  info["SealBoxNativeGuestABI"] as? Int == 1,
                  let modulePath = info["SealBoxNativeGuestModule"] as? String else {
                throw ModularGuestError("此 IPA 没有声明原生模块 ABI 1，不能通过此路径启动普通 App。")
            }
            func checkedModule(_ relative: String) throws -> URL {
                guard ArchivePathValidator.isSafe(relative), relative.hasPrefix("Frameworks/"),
                      let item = bundle.embeddedLibraries.first(where: { $0.relativePath == relative }),
                      item.hasSignature else {
                    throw ModularGuestError("包内模块路径、架构或签名条目检查失败。")
                }
                return bundle.appURL.appendingPathComponent(relative)
            }
            let module = try checkedModule(modulePath)
            let plugin: URL?
            if let path = info["SealBoxNativeGuestPlugin"] as? String {
                guard path != modulePath else { throw ModularGuestError("模块和插件必须是不同文件。") }
                plugin = try checkedModule(path)
            } else { plugin = nil }
            return .init(root: root, module: module, plugin: plugin, digest: hash,
                         name: (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? "Guest")
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }
}

@MainActor
private enum ModularGuestLoader {
    private static var active: ModularGuest?
    private static var handles: [URL: UnsafeMutableRawPointer] = [:]
    private static var pluginEnabled: Bool?
    static var canImport: Bool { active == nil }

    static func discard(_ guest: ModularGuest) {
        if active?.root != guest.root { try? FileManager.default.removeItem(at: guest.root) }
    }

    private static func symbol(_ name: String, url: URL) throws -> UnsafeMutableRawPointer {
        let handle: UnsafeMutableRawPointer
        if let previous = handles[url] {
            handle = previous
        } else {
            guard let opened = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
                let reason = dlerror().map { String(cString: $0) } ?? "unknown error"
                throw ModularGuestError("系统拒绝加载签名模块：\(reason)")
            }
            handle = opened
            handles[url] = opened
        }
        guard let entry = dlsym(handle, name) else {
            throw ModularGuestError("缺少约定的原生入口：\(name)")
        }
        return entry
    }

    static func open(_ guest: ModularGuest, container: String, usePlugin: Bool) throws -> UIViewController {
        guard ["A", "B"].contains(container) else { throw ModularGuestError("无效容器。") }
        if let current = active {
            guard current.root == guest.root, pluginEnabled == usePlugin else {
                throw ModularGuestError("请重新启动扩展再切换已加载的模块或插件。")
            }
        } else {
            // Keep code and resources alive even if an initializer or entry fails.
            active = guest
            pluginEnabled = usePlugin
        }
        let data = URL.documentsDirectory.appendingPathComponent("ModularGuests", isDirectory: true)
            .appendingPathComponent(guest.digest, isDirectory: true)
            .appendingPathComponent(container, isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        var value: Int32 = 0
        if usePlugin, let plugin = guest.plugin {
            typealias Entry = @convention(c) () -> Int32
            let entry = unsafeBitCast(try symbol("BoxProbePluginRun", url: plugin), to: Entry.self)
            value = entry()
        }
        typealias Entry = @convention(c) (UnsafePointer<CChar>, Int32) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(try symbol("BoxProbeCreateGuest", url: guest.module), to: Entry.self)
        guard let raw = data.path.withCString({ entry($0, value) }) else {
            throw ModularGuestError("Guest 入口未返回界面。")
        }
        let object = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
        guard let controller = object as? UIViewController else {
            throw ModularGuestError("Guest 原生入口返回类型错误。")
        }
        return controller
    }
}

struct ImportedGuestRuntime: View {
    @State private var picker = false
    @State private var busy = false
    @State private var guest: ModularGuest?
    @State private var container = "A"
    @State private var plugin = false
    @State private var started = false
    @State private var confirm = false
    @State private var controller: UIViewController?
    @State private var message = ""
    @State private var expectedDigest = ""

    private var digestMatches: Bool {
        guard let guest else { return false }
        return expectedDigest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == guest.digest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("导入自有原生模块 IPA").font(.headline)
            Text("仅限本人开发的 ABI 1 测试 IPA，正常系统签名验证仍生效。不支持普通 App 主程序。请使用空白测试环境。")
                .font(.caption).foregroundStyle(.secondary)
            Button("选择测试 IPA") { picker = true }
                .disabled(busy || started || !ModularGuestLoader.canImport)
            if busy { ProgressView() }
            if let guest {
                Text(guest.name)
                TextField("粘贴可信来源的 IPA SHA-256", text: $expectedDigest)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).disabled(started)
                Text(digestMatches ? "IPA SHA-256 与预期一致" : "尚未匹配预期 SHA-256")
                    .font(.caption)
                Picker("容器", selection: $container) {
                    Text("A").tag("A")
                    Text("B").tag("B")
                }.pickerStyle(.segmented).disabled(controller != nil)
                Toggle("运行包内签名插件", isOn: $plugin)
                    .disabled(started || guest.plugin == nil)
                Button("不请求 JIT，加载原生模块") { confirm = true }
                    .disabled(busy || controller != nil || !digestMatches)
                if let controller {
                    ModularGuestController(controller: controller).frame(minHeight: 260)
                    Button("关闭模块界面") { self.controller = nil }
                }
            }
            if !message.isEmpty { Text(message).font(.caption).textSelection(.enabled) }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [UTType("com.apple.itunes.ipa") ?? .data]) { result in
            switch result {
            case .success(let url): prepare(url)
            case .failure(let error): message = error.localizedDescription
            }
        }
        .confirmationDialog("确认只运行本人开发的测试模块，并且不含真实账户或凭据？", isPresented: $confirm, titleVisibility: .visible) {
            Button("按系统签名策略加载") { open() }
            Button("取消", role: .cancel) {}
        }
    }

    private func prepare(_ url: URL) {
        if let guest { ModularGuestLoader.discard(guest) }
        guest = nil
        expectedDigest = ""
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do {
                guest = try await Task.detached(priority: .userInitiated) { try ModularGuest.prepare(url) }.value
                plugin = false
                message = "归档和 Mach-O 检查通过，尚未由系统验证加载资格。"
            } catch {
                message = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
    }

    private func open() {
        guard let guest, digestMatches else { return }
        started = true
        do {
            controller = try ModularGuestLoader.open(guest, container: container, usePlugin: plugin)
            message = "已调用导入模块的原生入口；未请求 JIT。"
        } catch { message = error.localizedDescription }
    }
}

private struct ModularGuestController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
#endif
