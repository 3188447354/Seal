//
//  SignedArtifactValidator.swift
//  Seal
//
//  安装前验证签名后 IPA 的结构完整性，避免把损坏/不完整的包传到设备端
//  （设备端 installd 对结构损坏的包可能误报 MissingPackagePath 或其他模糊错误）。
//

import Foundation
import ZIPFoundation

/// 签名后 IPA 的结构验证结果。
struct SignedArtifactValidationResult: Equatable, Sendable {
    let isValid: Bool
    let failureReason: String?
    let failureCode: String?

    static let valid = SignedArtifactValidationResult(
        isValid: true,
        failureReason: nil,
        failureCode: nil
    )

    static func invalid(reason: String, code: String) -> SignedArtifactValidationResult {
        SignedArtifactValidationResult(
            isValid: false,
            failureReason: reason,
            failureCode: code
        )
    }
}

/// 安装前对签名后 IPA 做结构验证。所有检查只读内存中的 Data，不写临时文件。
enum SignedArtifactValidator {
    /// 验证签名后 IPA 的结构完整性。
    /// - Parameters:
    ///   - ipaData: 签名后 IPA 的完整字节
    ///   - expectedBundleID: 预期的 Bundle ID（从包内 Info.plist 回读，不一致则失败）
    /// - Returns: 验证结果，失败时包含可操作的原因和错误码
    static func validate(
        ipaData: Data,
        expectedBundleID: String
    ) -> SignedArtifactValidationResult {
        // 1. 基本检查：非空
        guard ipaData.isEmpty == false else {
            return .invalid(
                reason: "签名后 IPA 为空（0 字节），无法安装。",
                code: "SEAL-INSTALL-720"
            )
        }

        // 2. 可以作为 ZIP 打开
        guard let archive = try? Archive(data: ipaData, accessMode: .read) else {
            return .invalid(
                reason: "签名后 IPA 不是有效的 ZIP 压缩包，无法解析。可能是签名或打包过程中损坏。",
                code: "SEAL-INSTALL-721"
            )
        }
        return validate(archive: archive, expectedBundleID: expectedBundleID)
    }

    /// 性能：复用已打开的 Archive（2026-10-04）。
    static func validate(
        archive: Archive,
        expectedBundleID: String,
        expectedTargetBundleIDs: [String] = [],
        checksProfileEntries: Bool = true
    ) -> SignedArtifactValidationResult {

        let entries = Array(archive)

        // 3. 存在 Payload/ 目录
        let hasPayloadDir = entries.contains { entry in
            let path = entry.path
            return path == "Payload/" || path.hasPrefix("Payload/")
        }
        guard hasPayloadDir else {
            return .invalid(
                reason: "签名后 IPA 内缺少 Payload/ 目录，不是有效的 iOS 应用包。",
                code: "SEAL-INSTALL-722"
            )
        }

        // 4. 存在恰好一个 Payload/*.app 目录（主应用）
        let appDirs = entries.compactMap { entry -> String? in
            let path = entry.path
            let segments = path.split(separator: "/")
            guard path.hasPrefix("Payload/"), segments.count >= 2,
                  segments[1].lowercased().hasSuffix(".app"),
                  !IPAArchivePathPolicy.isPackagingMetadata(String(segments[1])) else {
                return nil
            }
            return String(segments[1])
        }
        let uniqueAppDirs = Set(appDirs).sorted()
        guard uniqueAppDirs.count == 1, let appDir = uniqueAppDirs.first else {
            return .invalid(
                reason: "签名后 IPA 内 Payload/ 下应恰好有一个 .app 主程序目录，实际找到 \(uniqueAppDirs.count) 个：\(uniqueAppDirs.joined(separator: ", "))。",
                code: "SEAL-INSTALL-723"
            )
        }

        // 5. Payload/*.app/Info.plist 存在且可以解析
        let infoPlistPath = "Payload/\(appDir)/Info.plist"
        let infoEntries = entries.filter { $0.path == infoPlistPath && $0.type == .file }
        guard infoEntries.count == 1, let infoPlistEntry = infoEntries.first else {
            return .invalid(
                reason: "签名后 IPA 内缺少 \(infoPlistPath)，主应用配置文件缺失或重复。",
                code: "SEAL-INSTALL-724"
            )
        }
        guard infoPlistEntry.uncompressedSize <= 1024 * 1024 else {
            return .invalid(reason: "主应用 Info.plist 超过可检查大小。", code: "SEAL-INSTALL-725")
        }

        var plistData = Data()
        do {
            let checksum = try archive.extract(infoPlistEntry) { chunk in
                plistData.append(chunk)
            }
            guard checksum == infoPlistEntry.checksum else {
                return .invalid(reason: "主应用 Info.plist 完整性校验失败。", code: "SEAL-INSTALL-725")
            }
        } catch {
            return .invalid(
                reason: "无法读取 \(infoPlistPath) 的内容：\(error.localizedDescription)",
                code: "SEAL-INSTALL-725"
            )
        }

        guard plistData.isEmpty == false,
              let plistObj = try? PropertyListSerialization.propertyList(
                  from: plistData,
                  options: [],
                  format: nil
              ),
              let plist = plistObj as? [String: Any] else {
            return .invalid(
                reason: "\(infoPlistPath) 无法解析为有效的 plist 字典。",
                code: "SEAL-INSTALL-726"
            )
        }

        // 6. Bundle ID 与预期一致
        guard let actualBundleID = plist["CFBundleIdentifier"] as? String,
              actualBundleID.isEmpty == false else {
            return .invalid(
                reason: "\(infoPlistPath) 中缺少 CFBundleIdentifier。",
                code: "SEAL-INSTALL-727"
            )
        }
        guard actualBundleID.caseInsensitiveCompare(expectedBundleID) == .orderedSame else {
            return .invalid(
                reason: "包内 Bundle ID（\(actualBundleID)）与签名记录（\(expectedBundleID)）不一致，安装会被 installd 拒绝。",
                code: "SEAL-INSTALL-728"
            )
        }

        // 7. Native installation checks for an embedded profile. OTA leaves profile validation to iOS.
        if checksProfileEntries {
            let provisionPath = "Payload/\(appDir)/embedded.mobileprovision"
            guard entries.filter({ $0.path == provisionPath }).count == 1,
                  entries.contains(where: { $0.path == provisionPath && $0.type == .file && $0.uncompressedSize > 0 }) else {
                return .invalid(
                    reason: "签名后 IPA 内缺少 \(provisionPath)，描述文件缺失，设备无法验证签名。",
                    code: "SEAL-INSTALL-729"
                )
            }
        }

        // 8. The executable declaration is mandatory and must name a file in the app root.
        guard let executableName = plist["CFBundleExecutable"] as? String,
              executableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              executableName != ".", executableName != "..",
              executableName.contains("/") == false,
              executableName.contains("\\") == false,
              executableName.contains("\0") == false else {
            return .invalid(
                reason: "Info.plist 缺少有效的 CFBundleExecutable，或可执行文件名包含非法路径。",
                code: "SEAL-INSTALL-730"
            )
        }
        let executablePath = "Payload/\(appDir)/\(executableName)"
        let executables = entries.filter { $0.path == executablePath }
        guard executables.count == 1, executables[0].type == .file, executables[0].uncompressedSize > 0 else {
            return .invalid(
                reason: "签名后 IPA 内缺少非空主可执行文件 \(executablePath)。",
                code: "SEAL-INSTALL-730"
            )
        }

        let expected = Set(expectedTargetBundleIDs.map { $0.lowercased() }).subtracting([expectedBundleID.lowercased()])
        guard !expected.isEmpty else { return .valid }
        let root = "Payload/\(appDir)/"
        let byPath = Dictionary(grouping: entries.filter { $0.path.hasPrefix(root) }, by: \.path)
        var actual = Set<String>()
        for entry in entries where entry.path.hasPrefix(root) && entry.path.hasSuffix("/Info.plist") {
            let bundle = (entry.path as NSString).deletingLastPathComponent
            guard bundle != String(root.dropLast()), ["app", "appex", "xpc"].contains((bundle as NSString).pathExtension.lowercased()) else { continue }
            var data = Data()
            guard entry.type == .file, byPath[entry.path]?.count == 1, entry.uncompressedSize <= 1024 * 1024,
                  (try? archive.extract(entry, consumer: { data.append($0) })) == entry.checksum,
                  let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let identifier = info["CFBundleIdentifier"] as? String else {
                return .invalid(reason: "无法解析组件「\((bundle as NSString).lastPathComponent)」的 Info.plist。", code: "SEAL-INSTALL-725")
            }
            guard expected.contains(identifier.lowercased()) else { continue }
            guard actual.insert(identifier.lowercased()).inserted else {
                return .invalid(reason: "签名后 IPA 含有重复的组件 Bundle ID「\(identifier)」。", code: "SEAL-INSTALL-728")
            }
            let executable = info["CFBundleExecutable"] as? String ?? ""
            guard !executable.isEmpty, executable != ".", executable != "..", !executable.contains("/"),
                  !executable.contains("\\"), !executable.contains("\0"),
                  let binaries = byPath[bundle + "/" + executable], binaries.count == 1,
                  binaries[0].type == .file, binaries[0].uncompressedSize > 0 else {
                return .invalid(reason: "组件「\(identifier)」缺少有效的可执行文件。", code: "SEAL-INSTALL-730")
            }
            if checksProfileEntries {
                guard let profiles = byPath[bundle + "/embedded.mobileprovision"], profiles.count == 1,
                      profiles[0].type == .file, profiles[0].uncompressedSize > 0 else {
                    return .invalid(reason: "组件「\(identifier)」缺少有效的描述文件条目。", code: "SEAL-INSTALL-729")
                }
            }
        }
        let missing = expected.subtracting(actual).sorted()
        guard missing.isEmpty else {
            return .invalid(reason: "签名后 IPA 缺少组件「\(missing.joined(separator: "、"))」。", code: "SEAL-INSTALL-722")
        }
        return .valid
    }
}
