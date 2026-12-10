import Foundation

/// Versioned IPC payload; only identifiers and architecture names are sent.
/// No host paths, credentials, arbitrary commands or signing keys cross this interface.
struct BoxLiveProcessRequest: Codable, Equatable, Sendable {
    let version: Int
    let requestID: UUID
    let appID: UUID
    let containerID: UUID
    let architectures: [String]
}

struct BoxLiveProcessReply: Codable, Equatable, Sendable {
    let version: Int
    let requestID: UUID
    let appID: UUID
    let containerID: UUID
    let processID: Int32
    let accepted: Bool
    let guestStarted: Bool
    var archivePrepared: Bool? = nil
    var inspectedArchitectures: [String]? = nil
    var dependencySummary: [BoxGuestDependencySummary]? = nil
}

enum BoxLiveProcessError: LocalizedError, Equatable {
    case invalidRequest, invalidReply, untrustedExtension, connectionLost, timeout
    case archiveRejected

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "独立进程启动请求无效。"
        case .invalidReply: "独立进程返回了不匹配的会话。"
        case .untrustedExtension: "未找到受信任且已安装的 Box 运行扩展。"
        case .connectionLost: "独立进程连接已断开。"
        case .timeout: "独立进程响应超时。"
        case .archiveRejected: "独立运行扩展无法完整接收或解包 IPA。"
        }
    }
}

/// Only immutable, non-secret metadata. The IPA is passed as a read-only file
/// handle; the extension never receives a path into the host sandbox.
struct BoxGuestArchiveManifest: Codable, Equatable, Sendable {
    static let maximumBytes: UInt64 = 4 * 1024 * 1024 * 1024
    let request: BoxLiveProcessRequest
    let bundleIdentifier: String
    let byteCount: UInt64
    let sha256: String

    func validate() throws {
        try BoxLiveProcess.validate(request)
        guard byteCount > 0, byteCount <= Self.maximumBytes,
              !bundleIdentifier.isEmpty, bundleIdentifier.utf8.count <= 255,
              sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw BoxLiveProcessError.invalidRequest
        }
    }
}

enum BoxLiveProcess {
    static func validate(_ request: BoxLiveProcessRequest) throws {
        guard request.version == 1, !request.architectures.isEmpty,
              request.architectures.count <= 64,
              request.architectures.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else {
            throw BoxLiveProcessError.invalidRequest
        }
    }

    static func validate(_ reply: BoxLiveProcessReply, for request: BoxLiveProcessRequest,
                         expectedPID: Int32, hostPID: Int32) throws {
        try validate(request)
        guard reply.version == request.version, reply.requestID == request.requestID,
              reply.appID == request.appID, reply.containerID == request.containerID,
              expectedPID > 0, reply.processID == expectedPID, expectedPID != hostPID,
              !reply.guestStarted || reply.accepted else {
            throw BoxLiveProcessError.invalidReply
        }
    }
}

#if canImport(ExtensionFoundation)
/// Explicit Objective-C name is stable across host and extension Swift modules.
@available(iOS 26.0, *)
@objc(BoxLiveProcessRemoteV1) protocol BoxLiveProcessRemote {
    func prepareSession(_ request: Data, reply: @escaping (Data) -> Void)
    func prepareArchive(_ manifest: Data, archive: FileHandle, reply: @escaping (Data) -> Void)
}
#endif
