#if BOX_RUNTIME_TEST || BOX_LIVE_PROCESS
import Foundation

/// Only a UUID is accepted across XPC. Package paths and signing artifacts
/// are derived from the existing validated, single-use App Group request.
@objc protocol BoxLiveProcessRPC {
    func launch(_ requestID: String, reply: @escaping @Sendable (Int32, String?) -> Void)
}
#endif
