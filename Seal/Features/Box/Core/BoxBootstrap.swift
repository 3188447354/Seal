import Foundation

enum BoxBootstrapStage: String, Sendable {
    case preparingGuest = "正在检查应用"
    case inspectingHost = "正在检查 Seal 签名身份"
    case initializingContainer = "正在初始化数据目录"
    case signingGuest = "正在签名并校验应用"
    case launchingGuest = "正在启动应用"
}

enum BoxBootstrapError: LocalizedError, Equatable {
    case busy
    case unsafeContainer

    var code: String {
        switch self {
        case .busy: "SEAL-BOX-514"
        case .unsafeContainer: "SEAL-BOX-515"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .busy: message = "已有应用正在准备启动，请等它完成后再试。"
        case .unsafeContainer: message = "容器目录无效或包含不安全的符号链接。未启动应用，容器数据已保留。"
        }
        return message + "（" + code + "）"
    }
}

/// Filesystem layout only; this is not a new OS sandbox and does not change
/// HOME, NSBundle, UserDefaults, Keychain or the current process environment.
struct BoxLaunchEnvironment: Equatable, Sendable {
    let appID: UUID
    let containerID: UUID
    let root: URL

    static func initialize(appID: UUID, containerID: UUID, libraryRoot: URL) throws -> Self {
        let fm = FileManager.default
        let protector = CompleteFileProtector()
        func checkedDirectory(_ url: URL, create: Bool = false,
                              allowsHostTemporaryLink: Bool = false) throws {
            try Task.checkCancellation()
            if create {
                do {
                    try fm.createDirectory(at: url, withIntermediateDirectories: false)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // Existing entries must still pass the directory/symlink check.
                }
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            // Only the runtime-owned tmp link may be a symlink, and only
            // when it points at this process's temporary directory (the
            // exact link LCBootstrap creates). Every other container
            // directory -- Library, Documents, SystemData and their
            // children -- must be a real directory: a guest-planted link
            // there would redirect host-side defaults/cookies/protection
            // into Seal's own data.
            // The guest bootstrap links container tmp at the *guest*
            // process TMPDIR (extension container in multitask mode),
            // which never equals the host temporary directory, so a
            // target-equality check rejects every guest that has run
            // once (SEAL-BOX-515 on reopen). Heal instead: drop the
            // stale link and recreate a real directory; the guest
            // bootstrap re-links it to its own TMPDIR at launch.
            if allowsHostTemporaryLink, values.isSymbolicLink == true {
                try fm.removeItem(at: url)
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                BoxLog.write("container tmp link healed name=\(url.lastPathComponent)")
                if create { try protector.protect(url) }
                return
            }
            guard values.isDirectory == true,
                  values.isSymbolicLink == false else {
                BoxLog.write("unsafe container directory name=\(url.lastPathComponent) isDirectory=\(values.isDirectory == true) isSymlink=\(values.isSymbolicLink == true)")
                throw BoxBootstrapError.unsafeContainer
            }
            // Never apply file protection through the tmp link: that would
            // retag the host temporary directory itself.
            if create { try protector.protect(url) }
        }

        // Validate each existing ancestor before creating any descendant.
        try checkedDirectory(libraryRoot)
        let app = libraryRoot.appendingPathComponent(appID.uuidString, isDirectory: true)
        try checkedDirectory(app)
        let containers = app.appendingPathComponent("Containers", isDirectory: true)
        try checkedDirectory(containers)
        let root = containers.appendingPathComponent(containerID.uuidString, isDirectory: true)
        try checkedDirectory(root)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try checkedDirectory(library, create: true)
        // Match the ordinary data-directory layout in the pinned upstream
        // LiveContainer/LCBootstrap.m (dirList), without its runtime hooks.
        // Keep the original Seal directories and all existing contents.
        for name in ["Preferences", "Application Support", "Caches", "Cookies"] {
            try checkedDirectory(library.appendingPathComponent(name, isDirectory: true), create: true)
        }
        for name in ["Documents", "SystemData"] {
            try checkedDirectory(root.appendingPathComponent(name, isDirectory: true), create: true)
        }
        try checkedDirectory(root.appendingPathComponent("tmp", isDirectory: true),
                             create: true, allowsHostTemporaryLink: true)
        return Self(appID: appID, containerID: containerID, root: root)
    }
}

/// A preparation-check result. The classic-mode launch itself is requested
/// through BoxLaunchGuestApp; this value only describes the checks.
struct BoxBootstrapResult: Sendable {
    let architectures: [String]
    let hostIdentity: BoxHostSigningIdentity
    let environment: BoxLaunchEnvironment

    var statusMessage: String {
        let kind = hostIdentity.usesDistributionCertificate ? "分发证书" : "开发证书"
        let material: String
        switch hostIdentity.matchingLocalCertificate {
        case true?: material = "已找到与 Seal 本体相同的本机签名证书及私钥。"
        case false?: material = "未找到与 Seal 本体相同的本机签名证书及私钥。"
        case nil: material = "尚未检查本机签名材料。"
        }
        return "应用准备检查通过（" + architectures.joined(separator: "、") + "），Seal 签名身份检查通过（" + kind + "），数据目录已初始化。" + material
    }
}

/// Preparation-check coordinator retained for the checks above; the launch
/// path itself goes through BoxImportLibrary.prepareGuestForLaunch and
/// BoxRuntime, which report the same stages.
actor BoxBootstrap {
    typealias Prepare = @Sendable (UUID) async throws -> [String]
    typealias Inspect = @Sendable () async throws -> BoxHostSigningIdentity
    typealias Initialize = @Sendable (UUID) async throws -> BoxLaunchEnvironment
    typealias Report = @MainActor @Sendable (BoxBootstrapStage) -> Void

    private var activeRequest: UUID?

    func prepare(appID: UUID, guest: Prepare, host: Inspect, environment: Initialize,
                 report: Report) async throws -> BoxBootstrapResult {
        guard activeRequest == nil else { throw BoxBootstrapError.busy }
        activeRequest = appID
        defer { activeRequest = nil }

        try Task.checkCancellation()
        await report(.preparingGuest)
        let architectures = try await guest(appID)
        try Task.checkCancellation()
        await report(.inspectingHost)
        let identity = try await host()
        try Task.checkCancellation()
        await report(.initializingContainer)
        let layout = try await environment(appID)
        try Task.checkCancellation()
        guard layout.appID == appID else { throw BoxBootstrapError.unsafeContainer }
        return BoxBootstrapResult(architectures: architectures, hostIdentity: identity, environment: layout)
    }
}
