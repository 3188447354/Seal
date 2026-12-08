#if os(iOS)
import Darwin
import Foundation

/// Only the dedicated Box group is used. Native modules are trusted code;
/// the group itself is not a security boundary between guests.
enum BoxSandbox {
    static let groupID = "group.com.mjorb.seal.box"

    static var root: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .resolvingSymlinksInPath().appendingPathComponent("BoxRuntime", isDirectory: true)
    }

    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "Box 运行失败", reason: reason,
                      recovery: "检查共享组签名权限，或结束当前运行后重试。", code: "SEAL-BOX-022")
    }

    static func directory(_ url: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              url.resolvingSymlinksInPath().path == url.path else { throw failure("Box 共享目录无效。") }
        return url
    }

    static func regular(_ url: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              url.resolvingSymlinksInPath().path == url.path else { throw failure("Box 共享文件无效。") }
        return url
    }
}

/// Cooperative lock retained for the native process lifetime. The kernel
/// releases it on process exit, including abnormal termination.
final class BoxRuntimeLease {
    private let fd: Int32

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try BoxSandbox.directory(root)
        let url = root.appendingPathComponent("Runtime.lock")
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw BoxSandbox.failure("无法打开 Box 运行锁。") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw BoxSandbox.failure("Box 正在运行或执行数据操作，请先结束当前 Guest。")
        }
        self.fd = fd
    }

    deinit { _ = flock(fd, LOCK_UN); _ = Darwin.close(fd) }
}

enum BoxLiveProcess {
    struct Request: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        let launch: BoxLaunchDescriptor
        let packageID: UUID
        let storageID: UUID?
        var signedSHA256: String? = nil
        var pluginIDs: [UUID]? = nil
        var preparedMain: Bool? = nil

        var runtimeLaunch: BoxLaunchDescriptor {
            BoxLaunchDescriptor(guestID: launch.guestID, containerID: launch.containerID,
                                bundleIdentifier: launch.bundleIdentifier, sha256: signedSHA256 ?? launch.sha256)
        }
    }

    enum Stage: String, Codable, Sendable {
        case requested, preparing, invokingMain, controllerLoaded, visible
        case active, inactive, background, flushed, returned, failed
        case applicationLaunched, applicationActive, applicationInactive
        case applicationBackground, applicationForeground, applicationWindowVisible

        var terminal: Bool { self == .flushed || self == .returned || self == .failed }
        var label: String {
            switch self {
            case .requested: "已提交运行请求，尚未确认进程启动"
            case .preparing: "独立进程已消费请求，正在校验应用"
            case .invokingMain: "早期进程准备调用原生入口（尚未确认界面）"
            case .controllerLoaded: "原生模块已返回控制器"
            case .visible: "远程扩展承载的控制器已显示"
            case .active: "远程扩展 Scene 已恢复活跃"
            case .inactive: "远程扩展 Scene 暂不活跃"
            case .background: "远程扩展 Scene 已进入后台"
            case .applicationLaunched: "独立 Guest 收到 UIApplication 启动完成通知"
            case .applicationActive: "独立 Guest 收到前台活跃通知"
            case .applicationInactive: "独立 Guest 收到失去活跃通知"
            case .applicationBackground: "独立 Guest 收到进入后台通知"
            case .applicationForeground: "独立 Guest 收到回到前台通知"
            case .applicationWindowVisible: "独立 Guest 收到窗口可见通知（尚未确认远程承载）"
            case .flushed: "原生模块已确认停止写入；进程可能仍存活"
            case .returned: "Guest 主入口已返回"
            case .failed: "运行请求失败，请查看扩展日志"
            }
        }
    }

    struct Status: Codable, Sendable {
        let requestID: UUID
        let stage: Stage
        let updatedAt: Date
    }

    private static func statusURL(_ root: URL) -> URL { root.appendingPathComponent("RuntimeStatus.json") }

    // A diagnostic record, not an authorization token or a process liveness
    // signal. Writers hold the runtime lease; readers never take that lease.
    static func status(root: URL, id: UUID) -> Status? {
        guard let url = try? BoxSandbox.regular(statusURL(root)),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...4096).contains(size),
              let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Status.self, from: data),
              value.requestID == id else { return nil }
        return value
    }

    static func report(root: URL, id: UUID, stage: Stage) {
        guard let current = status(root: root, id: id), !current.stage.terminal else { return }
        do {
            try JSONEncoder().encode(Status(requestID: id, stage: stage, updatedAt: Date()))
                .write(to: statusURL(root), options: .atomic)
        } catch {
            NSLog("[Box] Failed to write runtime stage.")
        }
    }

    static func store(_ root: URL) -> URL {
        root.appendingPathComponent("Store", isDirectory: true)
    }

    private static func pending(_ root: URL) -> URL { root.appendingPathComponent("Pending.json") }

    static func pluginPath(_ id: UUID) -> String { "Frameworks/SealBoxPlugin-" + id.uuidString + ".dylib" }

    private static func validatePlugins(_ request: Request) throws {
        let ids = request.pluginIDs ?? []
        guard ids.count <= 64, Set(ids).count == ids.count,
              ids.isEmpty || request.signedSHA256 != nil,
              request.preparedMain != true || (request.signedSHA256 != nil && ids.isEmpty) else {
            throw BoxSandbox.failure("Box 插件运行清单无效。")
        }
    }

    static func signedArtifact(_ id: UUID, root: URL) -> URL {
        root.appendingPathComponent("Signed-" + id.uuidString + ".ipa")
    }

    // Callers hold the same BoxRuntimeLease when publishing or consuming.
    static func publish(_ request: Request, root: URL) throws {
        try validatePlugins(request)
        try JSONEncoder().encode(Status(requestID: request.id, stage: .requested, updatedAt: Date()))
            .write(to: statusURL(root), options: .atomic)
        do {
            try JSONEncoder().encode(request).write(to: pending(root), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: statusURL(root))
            throw error
        }
    }

    static func cancel(root: URL) throws {
        let url = pending(root)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        let status = statusURL(root)
        if FileManager.default.fileExists(atPath: status.path) { try FileManager.default.removeItem(at: status) }
        // Only disposable root-level artifacts of previously pending requests.
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = file.deletingPathExtension().lastPathComponent
            if file.pathExtension == "ipa", name.hasPrefix("Signed-"),
               UUID(uuidString: String(name.dropFirst(7))) != nil {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    // Caller holds BoxRuntimeLease. Only abandon the exact, unconsumed
    // request. Never cancel a newer request or touch the original package.
    @discardableResult
    static func abandonPendingMain(root: URL, id: UUID) throws -> Bool {
        guard status(root: root, id: id)?.stage == .requested,
              let request = try? pendingRequest(root: root, preparedMain: true, expectedID: id),
              request.signedSHA256 != nil else { return false }
        try FileManager.default.removeItem(at: pending(root))
        report(root: root, id: id, stage: .failed)
        let artifact = signedArtifact(id, root: root)
        if FileManager.default.fileExists(atPath: artifact.path) {
            let disposable = try BoxSandbox.regular(artifact)
            try FileManager.default.removeItem(at: disposable)
        }
        return true
    }

    static func pendingRequest(root: URL, preparedMain: Bool = false, expectedID: UUID? = nil) throws -> Request {
        let url = try BoxSandbox.regular(pending(root))
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = attributes.fileSize, (1...8192).contains(size) else {
            throw BoxSandbox.failure("启动请求无效。")
        }
        let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: url))
        let age = Date().timeIntervalSince(request.createdAt)
        guard age >= -5, age <= 180 else { throw BoxSandbox.failure("启动请求已过期，请返回 Seal 重试。") }
        _ = try request.launch.encoded()
        _ = try request.runtimeLaunch.encoded()
        try validatePlugins(request)
        guard (request.preparedMain == true) == preparedMain else {
            throw BoxSandbox.failure("启动请求需要对应的独立运行目标。")
        }
        guard expectedID == nil || expectedID == request.id else {
            throw BoxSandbox.failure("启动请求 UUID 不匹配。")
        }
        return request
    }

    static func consume(root: URL, preparedMain: Bool = false, expectedID: UUID? = nil) throws -> Request {
        let request = try pendingRequest(root: root, preparedMain: preparedMain, expectedID: expectedID)
        guard status(root: root, id: request.id)?.stage == .requested else {
            throw BoxSandbox.failure("启动请求没有匹配的待启动状态。")
        }
        try FileManager.default.removeItem(at: pending(root))
        report(root: root, id: request.id, stage: .preparing)
        return request
    }

    static func paths(for request: Request, root: URL) throws -> (ipa: URL, data: URL) {
        let store = try BoxSandbox.directory(store(root))
        let library = try BoxSandbox.directory(store.appendingPathComponent("Library", isDirectory: true))
        let guest = try BoxSandbox.directory(library.appendingPathComponent(request.launch.guestID.uuidString, isDirectory: true))
        let original = try BoxSandbox.regular(guest.appendingPathComponent(request.packageID.uuidString + ".ipa"))
        let ipa = request.signedSHA256 == nil ? original : try BoxSandbox.regular(signedArtifact(request.id, root: root))
        let containers: URL
        if let storage = request.storageID {
            let versions = try BoxSandbox.directory(guest.appendingPathComponent("ContainerVersions", isDirectory: true))
            containers = try BoxSandbox.directory(versions.appendingPathComponent(storage.uuidString, isDirectory: true))
        } else {
            containers = try BoxSandbox.directory(guest.appendingPathComponent("Containers", isDirectory: true))
        }
        let data = try BoxSandbox.directory(containers.appendingPathComponent(request.launch.containerID.uuidString, isDirectory: true))
        return (ipa, data)
    }
}
#endif
