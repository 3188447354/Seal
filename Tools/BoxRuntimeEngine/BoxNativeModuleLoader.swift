import Darwin
import Foundation
import SwiftUI
import UIKit

/// Normal dyld loading of developer-owned, ABI-compatible signed modules.
/// No Mach-O signature modification, system policy bypass or host credentials.
private struct BoxNativeFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
enum BoxNativeModuleLoader {
    private static var retainedPackage: BoxPreparedIPA?
    private static var retainedHandle: UnsafeMutableRawPointer?
    private static var retainedLease: BoxRuntimeLease?
    static var hasAttemptedLoad: Bool { retainedPackage != nil }

    /// The ABI requires the trusted module to quiesce its writers before
    /// exporting a coherent persistent data snapshot.
    static func flushForExchange() throws {
        guard let handle = retainedHandle,
              let symbol = dlsym(handle, "SealBoxFlushContainer") else {
            throw BoxNativeFailure("模块未提供 SealBoxFlushContainer，无法安全导出运行数据。")
        }
        typealias Flush = @convention(c) () -> Int32
        guard unsafeBitCast(symbol, to: Flush.self)() == 0 else {
            throw BoxNativeFailure("模块尚未停止数据写入，请重试。")
        }
    }

    static func open(_ prepared: BoxPreparedIPA, data: URL, lease: BoxRuntimeLease? = nil) throws -> UIViewController {
        var retain = false
        defer {
            if !retain { try? FileManager.default.removeItem(at: prepared.root) }
        }
        guard !hasAttemptedLoad else {
            throw BoxNativeFailure("一个扩展进程仅允许尝试加载一个原生 Guest。")
        }
        let bundle = prepared.bundle
        let infoURL = bundle.appURL.appendingPathComponent("Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil)
        guard let manifest = info as? [String: Any],
              manifest["SealBoxNativeGuestABI"] as? Int == 2,
              let module = manifest["SealBoxNativeGuestModule"] as? String,
              ArchivePathValidator.isSafe(module), module.hasPrefix("Frameworks/"),
              let image = bundle.embeddedLibraries.first(where: { $0.relativePath == module }),
              image.hasSignature, image.architectures.contains("arm64") || image.architectures.contains("arm64e") else {
            throw BoxNativeFailure("需要声明 SealBoxNativeGuestABI=2 的可信签名模块；普通 IPA 主程序不能通过此入口运行。")
        }
        let url = bundle.appURL.appendingPathComponent(module).standardizedFileURL
        let root = bundle.appURL.standardizedFileURL.path
        let resolvedRoot = bundle.appURL.resolvingSymlinksInPath().path
        guard url.path.hasPrefix(root + "/"),
              url.resolvingSymlinksInPath().path == resolvedRoot + "/" + module else {
            throw BoxNativeFailure("原生模块路径不在已校验的 Guest 应用包中。")
        }
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw BoxNativeFailure("原生模块不是普通文件。")
        }
        // dyld may already have run initializers even if symbol resolution
        // subsequently fails. Never unload code or try another guest.
        retainedPackage = prepared
        retainedLease = lease
        retain = true
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
            let message = dlerror().map { String(cString: $0) } ?? "unknown dyld error"
            throw BoxNativeFailure("iOS 拒绝加载原生签名模块：\(message)")
        }
        retainedHandle = handle
        guard let symbol = dlsym(handle, "SealBoxCreateViewController") else {
            throw BoxNativeFailure("模块缺少 ABI 2 的 SealBoxCreateViewController 入口。")
        }
        // Require the symbol to belong to the declared module rather than a
        // transitive dependency. No dynamic symbol names from Guest input.
        var origin = Dl_info()
        guard dladdr(symbol, &origin) != 0, let file = origin.dli_fname,
              URL(fileURLWithPath: String(cString: file)).resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
            throw BoxNativeFailure("原生入口不属于声明的模块。")
        }
        typealias CreateController = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
        let entry = unsafeBitCast(symbol, to: CreateController.self)
        guard let pointer = bundle.appURL.path.withCString({ resources in
            data.path.withCString { directory in entry(resources, directory) }
        }) else {
            throw BoxNativeFailure("原生模块入口未返回视图控制器。")
        }
        let object = Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue()
        guard let controller = object as? UIViewController else {
            throw BoxNativeFailure("原生入口返回的对象不是 UIViewController。")
        }
        return controller
    }
}

struct BoxNativeController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
