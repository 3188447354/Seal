import Darwin
import Foundation

/// The OS is the authority for library validation. This is a no-JIT native
/// loading path, not a signing service or an executable-to-dylib converter.
enum BoxJITLess {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func moduleURL(_ prepared: BoxPreparedIPA) throws -> URL {
        let bundle = prepared.bundle
        let infoURL = bundle.appURL.appendingPathComponent("Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil)
        guard let manifest = info as? [String: Any],
              manifest["SealBoxNativeGuestABI"] as? Int == 2,
              let module = manifest["SealBoxNativeGuestModule"] as? String,
              ArchivePathValidator.isSafe(module), module.hasPrefix("Frameworks/"),
              let image = bundle.embeddedLibraries.first(where: { $0.relativePath == module }),
              image.hasSignature, image.architectures.contains("arm64") || image.architectures.contains("arm64e") else {
            throw Failure("需要声明 SealBoxNativeGuestABI=2 的可信签名模块；普通 IPA 主程序不能通过此入口运行。")
        }
        let url = bundle.appURL.appendingPathComponent(module).standardizedFileURL
        let root = bundle.appURL.standardizedFileURL.path
        let resolvedRoot = bundle.appURL.resolvingSymlinksInPath().path
        guard url.path.hasPrefix(root + "/"),
              url.resolvingSymlinksInPath().path == resolvedRoot + "/" + module else {
            throw Failure("原生模块路径不在已校验的 Guest 应用包中。")
        }
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw Failure("原生模块不是普通文件。")
        }
        return url
    }

    static func openSignedModule(_ url: URL) throws -> UnsafeMutableRawPointer {
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
            let message = dlerror().map { String(cString: $0) } ?? "unknown dyld error"
            throw Failure("iOS 拒绝加载原生签名模块：\(message)")
        }
        return handle
    }

    static func entry(_ name: String, handle: UnsafeMutableRawPointer, module: URL) throws -> UnsafeMutableRawPointer {
        guard let symbol = dlsym(handle, name) else {
            throw Failure("模块缺少入口 \(name)。")
        }
        var origin = Dl_info()
        guard dladdr(symbol, &origin) != 0, let file = origin.dli_fname,
              URL(fileURLWithPath: String(cString: file)).resolvingSymlinksInPath().path == module.resolvingSymlinksInPath().path else {
            throw Failure("入口不属于声明的原生模块。")
        }
        return symbol
    }
}
