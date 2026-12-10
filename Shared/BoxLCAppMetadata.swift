import Foundation
import SealLCMetadata

/// A typed projection for the original LCAppInfo accessors. The input is
/// the real Info.plist, not an IPA-supplied LCAppInfo.plist.
struct BoxLCAppMetadata: Equatable, Sendable {
    let displayName: String
    let version: String
    let bundleIdentifier: String
    let executableName: String
    let urlSchemes: [String]

    static func read(_ info: [String: Any]) throws -> Self {
        guard let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
              id.utf8.count <= 255,
              let executable = info["CFBundleExecutable"] as? String,
              executable.utf8.count <= 255, ArchivePathValidator.isSafe(executable),
              !executable.contains("/") else {
            throw BoxLiveProcessError.archiveRejected
        }
        var projection: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundleExecutable": executable
        ]
        for key in ["CFBundleDisplayName", "CFBundleName", "CFBundleShortVersionString", "CFBundleVersion"] {
            if let value = info[key] as? String, value.utf8.count <= 4096 {
                projection[key] = value
            }
        }
        if let types = info["CFBundleURLTypes"] as? [[String: Any]] {
            var sanitized: [[String: Any]] = []
            var count = 0
            for type in types.prefix(256) {
                guard let schemes = type["CFBundleURLSchemes"] as? [String] else { continue }
                let safe = Array(schemes.prefix(256).filter { !$0.isEmpty && $0.utf8.count <= 255 })
                count += safe.count
                guard count <= 2048 else { throw BoxLiveProcessError.archiveRejected }
                sanitized.append(["CFBundleURLSchemes": safe])
            }
            projection["CFBundleURLTypes"] = sanitized
        }
        let result = SealLCReadAppMetadata(projection)
        guard let name = result["displayName"] as? String,
              let version = result["version"] as? String,
              let bundleID = result["bundleIdentifier"] as? String, bundleID == id,
              let schemes = result["urlSchemes"] as? [String] else {
            throw BoxLiveProcessError.archiveRejected
        }
        return Self(displayName: name, version: version, bundleIdentifier: bundleID,
                    executableName: executable, urlSchemes: schemes)
    }
}
