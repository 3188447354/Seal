// Adapted from LiveContainerSwiftUI/Models/LCContainer.swift.
// Created by s s on 2024/12/5. Original contributors retain copyright.
// AGPL-3.0; see upstream/LiveContainer/LICENSE and Modules/SealLCMetadata/UPSTREAM.md.
import Foundation

/// The original LCContainer plist field construction, with Seal-owned path
/// validation and atomic writes. No OS entitlement or keychain grant is implied.
enum BoxLCContainerMetadata {
    static let filename = "LCContainerInfo.plist"

    static func makeLCContainerInfoPlist(name: String, appIdentifier: String,
                                         keychainGroupId: Int = -1,
                                         isolateAppGroup: Bool = false,
                                         spoofIdentifierForVendor: Bool = false,
                                         spoofedIdentifier: String? = nil,
                                         diagnostics: Bool = false,
                                         crashCapture: Bool = true) throws -> Data {
        var infoDict: [String: Any] = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor,
            "boxDiagnostics": diagnostics,
            "boxCrashCapture": crashCapture
        ]
        if let spoofedIdentifier {
            infoDict["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        return try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
    }

    static func write(directory: URL, name: String, appIdentifier: String,
                      keychainGroupId: Int) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw BoxContainerError.unsafeData
        }
        let url = directory.appendingPathComponent(filename)
        // The catalog is authoritative for name/app/group. The group id
        // comes from the container index allocation (1...127; callers
        // never write the legacy -1 sentinel). Guest-facing settings
        // already in the container (spoof/isolate) are preserved across
        // rewrites and clones instead of being silently reset; restored
        // archives never reach here with their metadata intact because
        // backup import strips it before this write.
        var isolateAppGroup = false
        var spoofIdentifierForVendor = false
        var spoofedIdentifier: String?
        var diagnostics = false
        var crashCapture = true
        var existingData: Data?
        if try FileManager.default.contentsOfDirectory(atPath: directory.path).contains(filename) {
            let existing = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard existing.isRegularFile == true, existing.isSymbolicLink == false,
                  let size = existing.fileSize, size <= 65_536 else { throw BoxContainerError.unsafeData }
            existingData = try Data(contentsOf: url)
            if let existingData,
               let plist = try? PropertyListSerialization.propertyList(
                    from: existingData, format: nil),
               let dict = plist as? [String: Any] {
                isolateAppGroup = (dict["isolateAppGroup"] as? NSNumber)?.boolValue ?? false
                spoofIdentifierForVendor =
                    (dict["spoofIdentifierForVendor"] as? NSNumber)?.boolValue ?? false
                diagnostics = (dict["boxDiagnostics"] as? NSNumber)?.boolValue ?? false
                crashCapture = (dict["boxCrashCapture"] as? NSNumber)?.boolValue ?? true
                if let spoofed = dict["spoofedIdentifierForVendor"] as? String,
                   !spoofed.isEmpty, spoofed.count <= 128 {
                    spoofedIdentifier = spoofed
                }
            }
        }
        let data = try makeLCContainerInfoPlist(
            name: name, appIdentifier: appIdentifier,
            keychainGroupId: keychainGroupId,
            isolateAppGroup: isolateAppGroup,
            spoofIdentifierForVendor: spoofIdentifierForVendor,
            spoofedIdentifier: spoofedIdentifier,
            diagnostics: diagnostics, crashCapture: crashCapture)
        if existingData == data { return }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}


extension BoxLCContainerMetadata {
    /// Mirror host runtime-settings toggles into the container plist the
    /// guest bootstrap reads; other fields preserved verbatim.
    static func updateRuntimeFlags(directory: URL, diagnostics: Bool,
                                   crashCapture: Bool) throws {
        let url = directory.appendingPathComponent(filename)
        var dict: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let existing = plist as? [String: Any] {
            dict = existing
        }
        dict["boxDiagnostics"] = diagnostics
        dict["boxCrashCapture"] = crashCapture
        let data = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
