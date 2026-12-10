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
}

enum BoxLiveProcessError: LocalizedError, Equatable {
    case invalidRequest, invalidReply, untrustedExtension, connectionLost, timeout

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "独立进程启动请求无效。"
        case .invalidReply: "独立进程返回了不匹配的会话。"
        case .untrustedExtension: "未找到受信任且已安装的 Box 运行扩展。"
        case .connectionLost: "独立进程连接已断开。"
        case .timeout: "独立进程响应超时。"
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
}
#endif
