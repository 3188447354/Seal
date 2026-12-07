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
enum BoxNativeLoader {
    private static var retainedPackage: BoxPreparedIPA?
    private static var retainedHandle: UnsafeMutableRawPointer?
    private static var retainedLease: BoxRuntimeLease?
    private static var retainedModule: URL?
    private static var retainedPlugins: [UnsafeMutableRawPointer] = []
    static var hasAttemptedLoad: Bool { retainedPackage != nil }

    /// The ABI requires the trusted module to quiesce its writers before
    /// exporting a coherent persistent data snapshot.
    static func flushForExchange() throws {
        guard let handle = retainedHandle, let module = retainedModule else {
            throw BoxNativeFailure("没有已加载的原生模块。")
        }
        let symbol = try BoxJITLess.entry("SealBoxFlushContainer", handle: handle, module: module)
        typealias Flush = @convention(c) () -> Int32
        guard unsafeBitCast(symbol, to: Flush.self)() == 0 else {
            throw BoxNativeFailure("模块尚未停止数据写入，请重试。")
        }
    }

    static func open(_ prepared: BoxPreparedIPA, data: URL, lease: BoxRuntimeLease? = nil,
                     pluginIDs: [UUID] = []) throws -> UIViewController {
        var retain = false
        defer {
            if !retain { try? FileManager.default.removeItem(at: prepared.root) }
        }
        guard !hasAttemptedLoad else {
            throw BoxNativeFailure("一个扩展进程仅允许尝试加载一个原生 Guest。")
        }
        let bundle = prepared.bundle
        let url = try BoxJITLess.moduleURL(prepared)
        let plugins = try BoxTweakLoader.validate(pluginIDs, prepared: prepared, module: url)
        // dyld may already have run initializers even if symbol resolution
        // subsequently fails. Never unload code or try another guest.
        retainedPackage = prepared
        retainedLease = lease
        retain = true
        let handle = try BoxJITLess.openSignedModule(url)
        retainedHandle = handle
        retainedModule = url
        // Guest module first, then explicitly enabled plugins in manifest order,
        // before the view entry. Never dlclose initialized Objective-C/Swift code.
        for plugin in plugins {
            retainedPlugins.append(try BoxJITLess.openSignedModule(plugin))
        }
        let symbol = try BoxJITLess.entry("SealBoxCreateViewController", handle: handle, module: url)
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

