//
//  CodeSignerAPI.swift
//  SideSign
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation
import CodeSignKit

/// Normalizes the one entitlement whose value is a set of App Group identifiers.
///
/// App Group entitlement order is not a portal-level contract, but some apps
/// incorrectly choose their shared container from the first value. Signing two
/// related apps from profiles that list the same groups in a different order
/// must therefore produce the same binary entitlement order. Provisioning
/// profiles are decoded as `[String: any Sendable]`, where a plist string array
/// is represented as `[String]`; unsupported values are deliberately left
/// untouched. This deliberately does not touch other entitlement arrays:
/// keychain access groups, for example, can have first-item semantics.
enum AppGroupEntitlementCanonicalizer {
    static let key = "com.apple.security.application-groups"

    static func apply(to entitlements: [String: any Sendable]) -> [String: any Sendable] {
        guard let rawGroups = entitlements[key],
              let groups = strings(from: rawGroups) else {
            return entitlements
        }

        var canonical = entitlements
        canonical[key] = Array(Set(groups)).sorted()
        return canonical
    }

    static func omittingEmptyRequestedGroups(
        from profile: [String: any Sendable], requested: [String: any Sendable]
    ) -> [String: any Sendable] {
        guard let groups = requested[key] as? [String], groups.isEmpty else { return profile }
        var result = profile
        result.removeValue(forKey: key)
        return result
    }

    private static func strings(from value: any Sendable) -> [String]? {
        value as? [String]
    }
}

public protocol CodeSignerAPI: Sendable {
    var team: Team { get }
    var keyStore: KeyStore { get }

    func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile], progress: Progress?) async throws
}

public extension CodeSignerAPI {
    func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile]) async throws {
        try await signApp(at: appURL, provisioningProfiles: profiles, progress: nil)
    }
}

public struct AppBundleSigner: CodeSignerAPI, Sendable {
    public typealias Permissions = [String: any Sendable]
    public typealias PermissionPlanner = @Sendable (
        _ bundleID: String, _ requested: Permissions, _ authorized: Permissions, _ prepared: Permissions
    ) throws -> Permissions

    public let team: Team
    public let keyStore: KeyStore
    private let removeAppClipAssociation: Bool
    private let mainAppKeychainAccessGroups: [String]?
    private let mainAppIncreasedMemoryLimit: Bool?
    private let automaticallyEnablesMainMemoryLimit: Bool
    private let additionalAppGroupsByTarget: [String: [String]]
    private let additionalKeychainGroupsByTarget: [String: [String]]

    private enum SigningTargetType: CustomStringConvertible {
        case mainAppBundleDirectory
        case mainAppExecutable
        case appExtensionBundle(identifier: String)
        case appExtensionExecutable(identifier: String)
        case framework
        case dylib
        case unmatched

        var description: String {
            switch self {
            case .mainAppBundleDirectory:
                return ".mainAppBundleDirectory"
            case .mainAppExecutable:
                return ".mainAppExecutable"
            case .appExtensionBundle(let id):
                return ".appExtensionBundle('\(id)')"
            case .appExtensionExecutable(let id):
                return ".appExtensionExecutable('\(id)')"
            case .framework:
                return ".framework"
            case .dylib:
                return ".dylib"
            case .unmatched:
                return ".unmatched"
            }
        }
    }

    public init(
        team: Team, keyStore: KeyStore, removeAppClipAssociation: Bool = false,
        mainAppKeychainAccessGroups: [String]? = nil, mainAppIncreasedMemoryLimit: Bool? = nil,
        automaticallyEnablesMainMemoryLimit: Bool = false,
        additionalAppGroupsByTarget: [String: [String]] = [:],
        additionalKeychainGroupsByTarget: [String: [String]] = [:]
    ) {
        self.team = team
        self.keyStore = keyStore
        self.removeAppClipAssociation = removeAppClipAssociation
        self.mainAppKeychainAccessGroups = mainAppKeychainAccessGroups
        self.mainAppIncreasedMemoryLimit = mainAppIncreasedMemoryLimit
        self.automaticallyEnablesMainMemoryLimit = automaticallyEnablesMainMemoryLimit
        self.additionalAppGroupsByTarget = additionalAppGroupsByTarget
        self.additionalKeychainGroupsByTarget = additionalKeychainGroupsByTarget
    }

    public func signApp(at appURL: URL, provisioningProfiles profiles: [ProvisioningProfile], progress: Progress? = nil) async throws {
        try await signApp(at: appURL, provisioningProfiles: profiles, progress: progress, profilesByTarget: nil)
    }

    public func signApp(
        at appURL: URL,
        provisioningProfiles profiles: [ProvisioningProfile],
        progress: Progress?,
        profilesByTarget: [String: ProvisioningProfile]?,
        permissionPlanner: PermissionPlanner? = nil,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws
    {
        debugLog("[SideSign] AppBundleSigner.signApp called")
        verboseLog("[SideSign] URL: \(appURL.path), Profiles: \(profiles.map { "\($0.name) (\($0.bundleIdentifier))" })")

        guard let appBundle = AppBundle(fileURL: appURL) else {
            debugLog("[SideSign] AppBundleSigner.signApp error: Failed to parse AppBundle")
            verboseLog("[SideSign] Path: \(appURL.path)")
            throw SignerError.invalidApp(cause: "Failed to parse AppBundle at \(appURL.path)")
        }

        debugLog("[SideSign] AppBundleSigner.signApp started")
        verboseLog("[SideSign] BundleID: \(appBundle.bundleIdentifier)")

        func profile(for app: AppBundle) -> ProvisioningProfile? {
            if let profilesByTarget { return profilesByTarget[app.bundleIdentifier] }
            for p in profiles where p.bundleIdentifier == app.bundleIdentifier {
                return p
            }
            return profiles.first
        }

        var entitlementsByURL: [URL: String] = [:]
        var expectedPermissions: [URL: Permissions] = [:]
        var expectedMemoryPermissions: [URL: [String: Bool]] = [:]

        func prepare(_ app: AppBundle) throws {
            verboseLog("[SideSign] AppBundleSigner.prepare started for: \(app.bundleIdentifier)")

            guard let matchedProfile = profile(for: app) else {
                debugLog("[SideSign] AppBundleSigner.prepare error: Missing provisioning profile")
                verboseLog("[SideSign] BundleID: \(app.bundleIdentifier)")
                throw SignerError.missingProvisioningProfile(bundleIdentifier: app.bundleIdentifier)
            }

            let authorized = matchedProfile.entitlements
            var filteredEntitlements = AppGroupEntitlementCanonicalizer.apply(to: authorized)
            if profilesByTarget != nil,
               let identifier = filteredEntitlements["application-identifier"] as? String {
                let pattern = matchedProfile.bundleIdentifier
                if pattern.hasSuffix("*"), app.bundleIdentifier.hasPrefix(pattern.dropLast()),
                   identifier.hasSuffix(pattern) {
                    filteredEntitlements["application-identifier"] =
                        String(identifier.dropLast(pattern.count)) + app.bundleIdentifier
                }
            }

            var applicationEntitlements = try app.readEntitlements()
            let appGroupsKey = "com.apple.security.application-groups"
            if let additionalGroups = additionalAppGroupsByTarget[app.bundleIdentifier],
               let authorizedGroups = filteredEntitlements[appGroupsKey] as? [String] {
                let approvedGroups = additionalGroups.filter { group in
                    !group.isEmpty && !group.contains("*") && authorizedGroups.contains { rule in
                        rule == group || (profilesByTarget != nil && rule.hasSuffix("*") && group.hasPrefix(rule.dropLast()))
                    }
                }
                if !approvedGroups.isEmpty {
                    let original = applicationEntitlements[appGroupsKey] as? [String] ?? []
                    applicationEntitlements[appGroupsKey] = Array(Set(original + approvedGroups)).sorted()
                }
            }
            if profilesByTarget != nil {
                // Imported certificates sign the explicit permissions in the chosen profile.
                // Wildcard templates are resolved against requested values or the signed App ID.
                for key in Array(filteredEntitlements.keys) where key != "application-identifier" {
                    if let authorized = filteredEntitlements[key] as? [String] {
                        var requested = applicationEntitlements[key] as? [String] ?? []
                        if key == "keychain-access-groups",
                           let signedAppID = filteredEntitlements["application-identifier"] as? String {
                            requested.append(signedAppID)
                        }
                        let resolved = authorized.flatMap { value -> [String] in
                            guard value.hasSuffix("*") else { return [value] }
                            return requested.filter { !$0.contains("*") && $0.hasPrefix(value.dropLast()) }
                        }
                        var seen = Set<String>()
                        let values = resolved.filter { seen.insert($0).inserted }
                        filteredEntitlements[key] = values.isEmpty ? nil : values
                    } else if let value = filteredEntitlements[key] as? String, value.hasSuffix("*") {
                        let requested = applicationEntitlements[key] as? String
                        filteredEntitlements[key] = requested.flatMap {
                            !$0.contains("*") && $0.hasPrefix(value.dropLast()) ? $0 : nil
                        }
                    }
                }
            } else {
                filteredEntitlements = AppGroupEntitlementCanonicalizer.omittingEmptyRequestedGroups(
                    from: filteredEntitlements, requested: applicationEntitlements
                )

                for (key, _) in filteredEntitlements {
                    if let applicationValue = applicationEntitlements[key] {
                        if key == "keychain-access-groups" {
                            guard let groups = applicationValue as? [String] else {
                                verboseLog("[SideSign] The app's keychain-access-groups entitlement is not an array of strings.")
                                continue
                            }

                            filteredEntitlements[key] = try groups.map { group in
                                guard let separator = group.firstIndex(of: ".") else {
                                    debugLog("[SideSign] The keychain access group does not contain a Team ID prefix")
                                    throw SignerError.invalidApp(cause: "The keychain access group '\(group)' does not contain a Team ID prefix.")
                                }
                                return matchedProfile.teamIdentifier + group[separator...]
                            }
                        }
                    } else if key != "application-identifier"               &&
                              key != "com.apple.developer.team-identifier"  &&
                              key != "get-task-allow"
                    {
                        filteredEntitlements.removeValue(forKey: key)
                    }
                }
            }

            if app.fileURL.resolvingSymlinksInPath() == appBundle.fileURL.resolvingSymlinksInPath(),
               let mainAppKeychainAccessGroups {
                let authorized = (matchedProfile.entitlements["keychain-access-groups"] as? [String]) ?? []
                let allowed = mainAppKeychainAccessGroups.allSatisfy { group in
                    authorized.contains(group) || authorized.contains { template in
                        template.hasSuffix(".*") && group.hasPrefix(String(template.dropLast(1)))
                    }
                }
                if mainAppKeychainAccessGroups.isEmpty == false, allowed {
                    filteredEntitlements["keychain-access-groups"] = mainAppKeychainAccessGroups
                } else {
                    // 旧组未获授权时仍可使用相同 Team/Bundle 的 App ID 默认组。
                    // 不把描述文件的 Team.* 授权模板原样签进二进制。
                    if profilesByTarget == nil {
                        filteredEntitlements.removeValue(forKey: "keychain-access-groups")
                    }
                }
            }

            if profilesByTarget != nil, let requested = additionalKeychainGroupsByTarget[app.bundleIdentifier] {
                let key = "keychain-access-groups"
                let authorized = matchedProfile.entitlements[key] as? [String] ?? []
                let approved = requested.filter { group in
                    !group.contains("*") && authorized.contains { rule in
                        rule == group || (rule.hasSuffix(".*") && group.hasPrefix(rule.dropLast()))
                    }
                }
                if !approved.isEmpty, var groups = filteredEntitlements[key] as? [String], !groups.isEmpty {
                    // Preserve order: the first group remains the target's default.
                    var seen = Set(groups)
                    groups.append(contentsOf: approved.filter { seen.insert($0).inserted })
                    filteredEntitlements[key] = groups
                }
            }

            let memoryKey = "com.apple.developer.kernel.increased-memory-limit"
            let isMainApp = app.fileURL.resolvingSymlinksInPath() == appBundle.fileURL.resolvingSymlinksInPath()
            let requestedMemory = (isMainApp ? mainAppIncreasedMemoryLimit : nil)
                ?? ((isMainApp && automaticallyEnablesMainMemoryLimit)
                    || (applicationEntitlements[memoryKey] as? Bool) == true
                    || (permissionPlanner == nil && profilesByTarget != nil && (authorized[memoryKey] as? Bool) == true))
            if requestedMemory {
                guard (matchedProfile.entitlements[memoryKey] as? Bool) == true else {
                    throw SignerError.invalidApp(cause: "Apple 未授权提高内存限制，请关闭该选项后重新签名。")
                }
                filteredEntitlements[memoryKey] = true
            } else { filteredEntitlements.removeValue(forKey: memoryKey) }
            let relatedMemoryKeys = [
                "com.apple.developer.kernel.extended-virtual-addressing",
                "com.apple.developer.kernel.increased-debugging-memory-limit"
            ]
            if isMainApp, mainAppIncreasedMemoryLimit == true {
                for key in relatedMemoryKeys where (matchedProfile.entitlements[key] as? Bool) == true {
                    filteredEntitlements[key] = true
                }
            }

            if removeAppClipAssociation && app.fileURL.resolvingSymlinksInPath() == appBundle.fileURL.resolvingSymlinksInPath() {
                filteredEntitlements.removeValue(forKey: "com.apple.developer.associated-appclip-app-identifiers")
                let key = "com.apple.developer.associated-domains"
                if let domains = filteredEntitlements[key] as? [String] {
                    let retained = domains.filter { !$0.hasPrefix("appclips:") }
                    if retained.isEmpty { filteredEntitlements.removeValue(forKey: key) }
                    else { filteredEntitlements[key] = retained }
                }
            }
            if let permissionPlanner {
                filteredEntitlements = try permissionPlanner(app.bundleIdentifier, applicationEntitlements,
                                                             authorized, filteredEntitlements)
                expectedPermissions[app.fileURL] = filteredEntitlements
            }
            expectedMemoryPermissions[app.fileURL] = Dictionary(
                uniqueKeysWithValues: ([memoryKey] + relatedMemoryKeys).map { key in
                    (key, (filteredEntitlements[key] as? Bool) == true)
                }
            )
            let plist = try PropertyListSerialization.data(
                fromPropertyList: filteredEntitlements,
                format: .xml,
                options: 0
            )

            guard let string = String(data: plist, encoding: .utf8) else {
                debugLog("[SideSign] AppBundleSigner.prepare error: Failed to convert plist data to XML string")
                throw SignerError.unknown(cause: "Failed to convert plist data to XML string")
            }

            entitlementsByURL[app.fileURL.resolvingSymlinksInPath()] = string

            let profileURL = app.fileURL.appendingPathComponent("embedded.mobileprovision")
            verboseLog("[SideSign] Writing mobileprovision to: \(profileURL.path)")
            try matchedProfile.data.write(to: profileURL)
        }

        do {
            try prepare(appBundle)

            for ext in appBundle.appExtensions {
                verboseLog("[SideSign] Found app extension: \(ext.bundleIdentifier) at \(ext.fileURL.path)")
                try prepare(ext)
            }

            let keyData = try keyStore.exportP12()

            verboseLog("[SideSign] Invoking CodeSigner.sign for appPath: \(appBundle.fileURL.path)")
            try CodeSigner.sign(
                appPath: appBundle.fileURL.path,
                keyData: keyData,
                entitlementProvider: { path in
                    let normPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    let appResolved = appBundle.fileURL.resolvingSymlinksInPath()

                    let targetType: SigningTargetType
                    let xml: String

                    if normPath.isEmpty {
                        targetType = .mainAppBundleDirectory
                        xml = entitlementsByURL[appResolved] ?? ""
                    } else {
                        let url: URL = normPath.hasPrefix("/") ? URL(fileURLWithPath: normPath) : appBundle.fileURL.appendingPathComponent(normPath)
                        let resolved = url.resolvingSymlinksInPath()

                        if resolved == appResolved {
                            targetType = .mainAppBundleDirectory
                            xml = entitlementsByURL[appResolved] ?? ""
                        } else if let matchedExt = appBundle.appExtensions.first(where: { ext in
                            let extResolved = ext.fileURL.resolvingSymlinksInPath()
                            return resolved == extResolved ||
                                   resolved.path.hasPrefix(extResolved.path + "/") ||
                                   resolved.lastPathComponent == extResolved.lastPathComponent ||
                                   resolved.deletingPathExtension().lastPathComponent == extResolved.deletingPathExtension().lastPathComponent
                        }) {
                            let extResolved = matchedExt.fileURL.resolvingSymlinksInPath()
                            if resolved == extResolved {
                                targetType = .appExtensionBundle(identifier: matchedExt.bundleIdentifier)
                            } else {
                                targetType = .appExtensionExecutable(identifier: matchedExt.bundleIdentifier)
                            }
                            xml = entitlementsByURL[extResolved] ?? ""
                        } else if resolved.pathExtension.lowercased() == "framework" || resolved.path.contains(".framework") {
                            targetType = .framework
                            xml = ""
                        } else if resolved.pathExtension.lowercased() == "dylib" || resolved.lastPathComponent.hasSuffix(".dylib") {
                            targetType = .dylib
                            xml = ""
                        } else if resolved.deletingLastPathComponent() == appResolved ||
                                  resolved.path.hasPrefix(appResolved.path + "/") {
                            targetType = .mainAppExecutable
                            xml = entitlementsByURL[appResolved] ?? ""
                        } else {
                            targetType = .unmatched
                            xml = ""
                        }
                    }

                    let xmlStatus = xml.isEmpty ? "none" : "present (\(xml.count) bytes)"
                    verboseLog("[SideSign] AppBundleSigner entitlementProvider queried path: '\(path)' [Type: \(targetType)], xml: \(xmlStatus)")
                    return xml
                },
                onDiagnostic: onDiagnostic,
                progress: {
                    progress?.completedUnitCount += 1
                }
            )

            for (bundleURL, expected) in expectedMemoryPermissions {
                guard let signed = AppBundle(fileURL: bundleURL) else {
                    throw SignerError.invalidApp(cause: "无法核验签名后的内存权限。")
                }
                let actual = try signed.readEntitlements()
                if let expected = expectedPermissions[bundleURL],
                   !(expected as NSDictionary).isEqual(to: actual) {
                    throw SignerError.invalidApp(cause: "签后权限与本次授权计划不一致，已停止打包。")
                }
                for (key, enabled) in expected {
                    guard ((actual[key] as? Bool) == true) == enabled else {
                        throw SignerError.invalidApp(cause: "签名后的内存权限与预期不一致：\(key)")
                    }
                }
            }
            debugLog("[SideSign] AppBundleSigner.signApp completed successfully")
            verboseLog("[SideSign] App URL: \(appURL.path)")
        } catch {
            debugLog("[SideSign] AppBundleSigner.signApp failed with error: \(error)")
            throw error
        }
    }
}
