import CryptoKit
import Darwin
import ExtensionFoundation
import ExtensionKit
import Foundation
import SwiftUI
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

private enum Interpreter {
    static func run(_ source: URL, expected: String) throws -> UInt64 {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let root = URL.cachesDirectory.appendingPathComponent("BoxRun-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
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
        guard total == size, actual == expected else { throw ExecutionFailure("IPA 哈希不匹配。") }
        let bundle = try BoxArchiveInspection.materialize(input, in: root,
            supportedOS: ProcessInfo.processInfo.operatingSystemVersion)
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
    private var digest: String { expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ARM64 无 JIT 解释执行").font(.headline)
            Text("执行 MH_EXECUTE 的 LC_MAIN，支持有限的包内 dylib、Chained Fixups、传统 dyld 重定位/绑定、依赖初始化及 Guest 堆内存函数。支持部分 Foundation Objective-C 类与消息调用；不支持 Guest 自定义类、Swift Runtime 或应用界面。仅运行可信自有程序。")
                .font(.caption).foregroundStyle(.secondary)
            TextField("IPA SHA-256", text: $expected)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textFieldStyle(.roundedBorder).disabled(busy)
            Button("选择 IPA 并执行") { picker = true }
                .disabled(busy || digest.utf8.count != 64 || !digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
            if busy { ProgressView() }
            if !result.isEmpty { Text(result).font(.footnote).textSelection(.enabled) }
        }
        .padding()
        .fileImporter(isPresented: $picker, allowedContentTypes: [UTType("com.apple.itunes.ipa") ?? .data]) { selection in
            switch selection {
            case .failure(let error): result = error.localizedDescription
            case .success(let url):
                let hash = digest
                busy = true
                result = ""
                Task {
                    defer { busy = false }
                    do {
                        let value = try await Task.detached(priority: .userInitiated) {
                            try Interpreter.run(url, expected: hash)
                        }.value
                        result = "真实 Guest LC_MAIN 已返回，X0 = \(value)。未执行应用 UI。"
                    } catch {
                        result = (error as? ImportFailure)?.reason ?? error.localizedDescription
                    }
                }
            }
        }
    }
}
