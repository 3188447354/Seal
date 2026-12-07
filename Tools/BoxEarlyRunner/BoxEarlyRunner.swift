import Darwin
import Foundation

/// Standalone compile-only target for the pre-UIKit launch sequence.
/// It deliberately does not start UIApplicationMain itself; the selected
/// Guest's original entry owns its lifecycle. No private dyld hooks, signature
/// policy changes, or XPC validation modifications.
@main
struct BoxEarlyRunner {
    @MainActor
    static func main() {
        do {
            try run()
        } catch {
            let message = (error as? ImportFailure)?.reason ?? error.localizedDescription
            NSLog("[BoxEarlyRunner] %@", message)
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run() throws -> Never {
        guard let root = BoxSandbox.root else {
            throw BoxSandbox.failure("早期运行目标没有 Box 专属 App Group 权限。")
        }
        let lease = try BoxRuntimeLease(root: root)
        defer { withExtendedLifetime(lease) {} }
        let request = try BoxLiveProcess.consume(root: root, preparedMain: true)
        defer { BoxLiveProcess.report(root: root, id: request.id, stage: .failed) }
        let paths = try BoxLiveProcess.paths(for: request, root: root)
        defer { try? FileManager.default.removeItem(at: paths.ipa) }
        let prepared = try BoxPreparedIPA.prepare(paths.ipa, launch: request.runtimeLaunch, preparedMain: true)
        // Keep loaded code/resources alive until process exit, even if main
        // returns or an initializer failed. The system reclaims the process.
        guard let entry = prepared.bundle.preparedMain else {
            throw BoxSandbox.failure("缺少已验证主程序入口。")
        }
        try FileManager.default.removeItem(at: paths.ipa)
        let data = try BoxSandbox.directory(paths.data)
        let directories = ["Documents", "Library", "Library/Preferences", "Library/Application Support", "Library/Caches", "tmp"]
        for relative in directories {
            let directory = data.appendingPathComponent(relative, isDirectory: true)
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            _ = try BoxSandbox.directory(directory)
        }
        let temp = data.appendingPathComponent("tmp", isDirectory: true).path + "/"
        guard setenv("HOME", data.path, 1) == 0,
              setenv("CFFIXED_USER_HOME", data.path, 1) == 0,
              setenv("TMPDIR", temp, 1) == 0 else {
            throw BoxSandbox.failure("无法设置 Guest 运行环境。")
        }
        let image = prepared.bundle.executableURL
        try BoxNativeMainImage.validatePrepared(image, entry: entry)
        var error = [CChar](repeating: 0, count: 512)
        let identity = prepared.bundle.appURL.path.withCString { bundlePath in
            data.path.withCString { containerPath in
                request.launch.bundleIdentifier.withCString { bundleID in
                    error.withUnsafeMutableBufferPointer { buffer in
                        BoxInstallGuestFoundation(bundlePath, containerPath, bundleID,
                                                  buffer.baseAddress, buffer.count)
                    }
                }
            }
        }
        guard identity == 0 else {
            let reason = error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw BoxSandbox.failure(reason)
        }
        // The CF main-bundle cache is distinct from NSBundle's class method.
        // Report the actual result; do not assert full system identity.
        if BoxGuestCFMainBundleMatches() == 0 {
            NSLog("[BoxEarlyRunner] CFBundleGetMainBundle still has runner identity.")
        }
        BoxLiveProcess.report(root: root, id: request.id, stage: .invokingMain)
        var result: Int32 = 0
        let status = image.path.withCString { path in
            error.withUnsafeMutableBufferPointer { buffer in
                BoxExecutePreparedMain(path, entry.fileOffset, &result, buffer.baseAddress, buffer.count)
            }
        }
        guard status == 0 else {
            let reason = error.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            throw BoxSandbox.failure(reason)
        }
        // Keep the lease until exit; a native Guest may have registered
        // atexit handlers or left threads running after main returned.
        BoxLiveProcess.report(root: root, id: request.id, stage: .returned)
        withExtendedLifetime(lease) { exit(result) }
    }
}
