import CryptoKit
import Darwin
import ExtensionFoundation
import ExtensionKit
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct BoxRuntimeScene: AppExtension {
    @Bind var extensionPoint: AppExtensionPoint {
        Identifier(host: "com.mjorb.seal", name: "BoxProbeScene")
    }

    var configuration: AppExtensionSceneConfiguration {
        AppExtensionSceneConfiguration(PrimitiveAppExtensionScene(id: "box-probe") {
            BoxInterpreterView()
        })
    }
}

private struct ExecutionFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct BoxPreparedIPA: Sendable {
    let root: URL
    let bundle: BoxArchiveInspection.PreparedBundle
    let launch: BoxLaunchDescriptor

    static func prepare(_ source: URL, launch: BoxLaunchDescriptor) throws -> Self {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let root = URL.cachesDirectory.appendingPathComponent("BoxRun-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? fm.removeItem(at: root) } }
        let input = root.appendingPathComponent("Guest.ipa")
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let limit = 512 * 1024 * 1024
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size > 0, size <= limit,
              fm.createFile(atPath: input.path, contents: nil) else {
            throw ExecutionFailure("需要不超过 512 MB 的普通 IPA 文件。")
        }
        var digest = SHA256()
        var total = 0
        do {
            let reader = try FileHandle(forReadingFrom: source)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: input)
            defer { try? writer.close() }
            while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                total += data.count
                guard total <= limit else { throw ExecutionFailure("文件超出大小限制。") }
                digest.update(data: data)
                try writer.write(contentsOf: data)
            }
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == size, actual == launch.sha256 else { throw ExecutionFailure("IPA 哈希不匹配。") }
        let bundle = try BoxArchiveInspection.materialize(input, in: root,
            supportedOS: ProcessInfo.processInfo.operatingSystemVersion)
        let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: bundle.appURL.appendingPathComponent("Info.plist")),
            format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == launch.bundleIdentifier else {
            throw ExecutionFailure("IPA Bundle ID 与运行配置不匹配。")
        }
        try fm.removeItem(at: input)
        keep = true
        return Self(root: root, bundle: bundle, launch: launch)
    }
}

private enum Interpreter {
    static func run(_ source: URL, launch: BoxLaunchDescriptor) throws -> UInt64 {
        let prepared = try BoxPreparedIPA.prepare(source, launch: launch)
        defer { try? FileManager.default.removeItem(at: prepared.root) }
        let bundle = prepared.bundle
        let images = try GuestImageGraph.make(bundle)
        var value: UInt64 = 0
        var error = [CChar](repeating: 0, count: 512)
        // Keep all C strings and dependency ordinal arrays alive until the
        // interpreter returns; they are never exposed to Guest addresses.
        var pointers: [UnsafeMutablePointer<CChar>] = []
        var dependencyStorage: [UnsafeMutablePointer<Int32>] = []
        defer {
            for p in pointers { free(p) }
            for p in dependencyStorage { p.deallocate() }
        }
        var inputs: [BoxImageInput] = []
        for image in images {
            guard let path = strdup(image.url.path) else {
                throw ExecutionFailure("无法分配运行路径。")
            }
            pointers.append(path)
            let dep = UnsafeMutablePointer<Int32>.allocate(capacity: max(1, image.dependencies.count))
            for (i, target) in image.dependencies.enumerated() { dep[i] = target }
            dependencyStorage.append(dep)
            inputs.append(BoxImageInput(path: UnsafePointer(path), sliceOffset: image.slice.offset,
                                        sliceSize: image.slice.size, dependencies: UnsafePointer(dep),
                                        dependencyCount: image.dependencies.count))
        }
        let result = inputs.withUnsafeBufferPointer { images in
            error.withUnsafeMutableBufferPointer { buffer in
                BoxInterpretImages(images.baseAddress, images.count, &value, buffer.baseAddress, buffer.count)
            }
        }
        guard result == 0 else {
            let message = error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw ExecutionFailure(message)
        }
        return value
    }
}

private struct BoxInterpreterView: View {
    @State private var picker = false
    @State private var expected = ""
    @State private var busy = false
    @State private var result = ""
    @State private var mode: RunMode = .interpreted
    @State private var controller: UIViewController?
    @State private var nativeLocked = false
    private enum RunMode: String, CaseIterable, Identifiable {
        case interpreted = "解释执行"
        case native = "原生签名模块"
        var id: Self { self }
    }
    private var launch: BoxLaunchDescriptor? { try? BoxLaunchDescriptor.decode(expected) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let controller {
                BoxNativeController(controller: controller)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button("关闭原生界面") { self.controller = nil }
            } else {
                Text("Box · 无 JIT").font(.headline)
                Picker("运行方式", selection: $mode) {
                    ForEach(RunMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(busy || nativeLocked)
                Text(mode == .native
                     ? "仅支持本人开发、系统允许加载的签名 ABI 2 模块。使用真实 iOS Runtime 和界面框架，不运行普通 IPA 的主程序。原生模块与扩展共享进程权限，请勿加载不可信代码。"
                     : "解释执行 LC_MAIN，支持部分动态链接和 Foundation 消息。Guest 自定义类、Swift Runtime 和应用界面仍不支持。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if controller == nil {
                TextField("粘贴 Box 运行配置", text: $expected, axis: .vertical)
                    .lineLimit(2...4)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).disabled(busy || nativeLocked)
                if let launch {
                    Text(launch.bundleIdentifier)
                        .font(.caption)
                    Text("容器：\(launch.containerID.uuidString)")
                        .font(.caption2)
                        .textSelection(.enabled)
                }
                Button("选择 IPA 并执行") { picker = true }
                    .disabled(busy || nativeLocked || BoxNativeModuleLoader.hasAttemptedLoad || launch == nil)
                if nativeLocked || BoxNativeModuleLoader.hasAttemptedLoad {
                    Text("原生模块已占用本进程。重新启动 Box 运行扩展后才能选择其他 Guest。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if busy { ProgressView() }
            if !result.isEmpty { Text(result).font(.footnote).textSelection(.enabled) }
        }
        .padding()
        .fileImporter(isPresented: $picker, allowedContentTypes: [UTType("com.apple.itunes.ipa") ?? .data]) { selection in
            switch selection {
            case .failure(let error): result = error.localizedDescription
            case .success(let url):
                guard let launch else { result = "请重新复制有效的 Box 运行配置。"; return }
                let runMode = mode
                busy = true
                result = ""
                Task {
                    defer { busy = false }
                    do {
                        switch runMode {
                        case .interpreted:
                            guard !BoxNativeModuleLoader.hasAttemptedLoad else {
                                throw ExecutionFailure("原生模块已占用当前运行进程。")
                            }
                            let value = try await Task.detached(priority: .userInitiated) {
                                try Interpreter.run(url, launch: launch)
                            }.value
                            result = "真实 Guest LC_MAIN 已返回，X0 = \(value)。未执行应用 UI。"
                        case .native:
                            let prepared = try await Task.detached(priority: .userInitiated) {
                                try BoxPreparedIPA.prepare(url, launch: launch)
                            }.value
                            defer { nativeLocked = BoxNativeModuleLoader.hasAttemptedLoad }
                            controller = try BoxNativeModuleLoader.open(prepared)
                            result = "已调用系统允许加载的原生模块入口；未申请 JIT。"
                        }
                    } catch {
                        result = (error as? ImportFailure)?.reason ?? error.localizedDescription
                    }
                }
            }
        }
    }
}
