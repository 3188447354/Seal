import Darwin
import Foundation
import SwiftUI
import UIKit

/// The runtime verification target deliberately loads only its two build-time
/// allowlisted, signed frameworks. It does not change dyld validation, touch
/// host credentials, or accept executable paths from imported archives.
@MainActor
private enum NativeProbeLoader {
    private static var handles: [String: UnsafeMutableRawPointer] = [:]

    enum Module: String {
        case guest = "BoxProbeGuest"
        case plugin = "BoxProbePlugin"
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private static func symbol(_ name: String, in module: Module) throws -> UnsafeMutableRawPointer {
        let executable: URL
        // Both PlugIns and Extensions are valid Xcode embedding locations.
        let extensionRoot = Bundle.main.bundleURL.deletingLastPathComponent()
        guard ["PlugIns", "Extensions"].contains(extensionRoot.lastPathComponent) else {
            throw Failure("扩展未位于宿主的内置扩展目录")
        }
        let frameworkRoot = extensionRoot.deletingLastPathComponent()
            .appendingPathComponent("Frameworks", isDirectory: true)
        let bundleURL = frameworkRoot.appendingPathComponent(module.rawValue + ".framework", isDirectory: true)
        guard let bundle = Bundle(url: bundleURL), let url = bundle.executableURL,
              url.lastPathComponent == module.rawValue,
              url.resolvingSymlinksInPath().path.hasPrefix(frameworkRoot.resolvingSymlinksInPath().path + "/") else {
            throw Failure("缺少内置签名框架：\(module.rawValue)")
        }
        executable = url
        let handle: UnsafeMutableRawPointer
        if let existing = handles[module.rawValue] {
            handle = existing
        } else {
            // Keep the handle for the whole extension lifetime: unloading ObjC
            // classes or a live UIViewController would be unsafe.
            guard let opened = dlopen(executable.path, RTLD_NOW | RTLD_LOCAL) else {
                throw Failure(dlerror().map { String(cString: $0) } ?? "动态链接器拒绝加载")
            }
            handles[module.rawValue] = opened
            handle = opened
        }
        guard let entry = dlsym(handle, name) else {
            throw Failure("签名模块缺少固定入口：\(name)")
        }
        return entry
    }

    static func makeGuest(container: String, pluginEnabled: Bool) throws -> UIViewController {
        guard ["A", "B"].contains(container) else { throw Failure("未知测试容器") }
        let directory = URL.documentsDirectory.appendingPathComponent("NativeProbe", isDirectory: true)
            .appendingPathComponent(container, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var pluginResult: Int32 = 0
        if pluginEnabled {
            typealias PluginEntry = @convention(c) () -> Int32
            let raw = try symbol("BoxProbePluginRun", in: .plugin)
            let entry = unsafeBitCast(raw, to: PluginEntry.self)
            pluginResult = entry()
            guard pluginResult == 73 else { throw Failure("插件入口返回值错误：\(pluginResult)") }
        }
        typealias GuestEntry = @convention(c) (UnsafePointer<CChar>, Int32) -> UnsafeMutableRawPointer?
        let raw = try symbol("BoxProbeCreateGuest", in: .guest)
        let entry = unsafeBitCast(raw, to: GuestEntry.self)
        guard let pointer = directory.path.withCString({ entry($0, pluginResult) }) else {
            throw Failure("Guest 原生入口未返回界面")
        }
        let object = Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue()
        guard let controller = object as? UIViewController else { throw Failure("Guest 原生入口返回错误类型") }
        return controller
    }
}

struct NativeRuntimeProbe: View {
    @State private var container = "A"
    @State private var pluginEnabled = true
    @State private var controller: UIViewController?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 8) {
            Text("独立进程中的原生代码测试").font(.headline)
            Picker("测试容器", selection: $container) {
                Text("A").tag("A")
                Text("B").tag("B")
            }.pickerStyle(.segmented)
            Toggle("调用独立签名插件入口", isOn: $pluginEnabled)
                .disabled(controller != nil)
            Button("加载签名 Guest 模块") {
                do {
                    controller = try NativeProbeLoader.makeGuest(container: container, pluginEnabled: pluginEnabled)
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
            .disabled(controller != nil)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if let controller {
                GuestController(controller: controller).id(container)
                    .frame(minHeight: 260)
                Button("关闭界面（不卸载模块）") { self.controller = nil }
            }
        }
        .onChange(of: container) { controller = nil; error = nil }
    }
}

private struct GuestController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
