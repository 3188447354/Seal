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
                                         spoofedIdentifier: String? = nil) throws -> Data {
        var infoDict: [String: Any] = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "isolateAppGroup" : isolateAppGroup,
            "spoofIdentifierForVendor": spoofIdentifierForVendor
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
        // The catalog is authoritative. Never trust privilege fields from a
        // restored archive. The group id comes from the container index
        // allocation; -1 means no group could be assigned (base group).
        let data = try makeLCContainerInfoPlist(name: name, appIdentifier: appIdentifier,
                                                keychainGroupId: keychainGroupId)
        if try FileManager.default.contentsOfDirectory(atPath: directory.path).contains(filename) {
            let existing = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard existing.isRegularFile == true, existing.isSymbolicLink == false,
                  let size = existing.fileSize, size <= 65_536 else { throw BoxContainerError.unsafeData }
            if try Data(contentsOf: url) == data { return }
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
