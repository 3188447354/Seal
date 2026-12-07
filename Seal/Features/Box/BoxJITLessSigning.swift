#if BOX_RUNTIME_TEST
import CodeSignKit
import Foundation
import ZIPFoundation

/// Runs only in Seal, never in the Guest extension. Uses an explicitly
/// imported identity matching the installed runtime's actual certificate.
/// Only the signed artifact leaves Seal's private staging directory.
enum BoxJITLessSigning {
    static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "Box 重签失败", reason: reason,
                      recovery: "检查 Seal 的当前签名证书及原生模块兼容性。", code: "SEAL-BOX-023")
    }

    static func resign(_ source: URL, output: URL, original: BoxLaunchDescriptor,
                       prepareMain: Bool = false,
                       plugins: [(record: BoxPluginStorage.Record, url: URL)] = []) throws -> String {
        let fm = FileManager.default
        let runtimeName = prepareMain ? "BoxLiveProcess" : "BoxProbeScene"
        let runtime = Bundle.main.bundleURL
            .appendingPathComponent("Extensions/" + runtimeName + ".appex", isDirectory: true)
        guard let bundle = Bundle(url: runtime), let executable = bundle.executableURL,
              let parser = try? MachOParser(url: executable),
              let team = parser.teamID(), !team.isEmpty else {
            throw failure("无法读取已安装 Box 扩展的真实签名团队。")
        }
        let available = try ImportedSigningCertificate.loadAll()
        let serials = Set(parser.x509Certificates().filter { $0.organizationalUnit == team }
            .map { SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumberHex) })
        guard serials.count == 1, let serial = serials.first,
              let identity = ImportedSigningCertificate.matching(team: team, serial: serial, in: available),
              identity.expires > Date() else {
            throw failure("需要在 Seal 导入与当前 Box 扩展实际签名证书一致且未过期的证书和私钥。")
        }
        let work = URL.cachesDirectory.appendingPathComponent("BoxSign-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        guard try BoxContainerExchange.digest(source) == original.sha256 else {
            throw failure("原始 IPA 已变化。")
        }
        let prepared = try BoxArchiveInspection.materialize(source, in: work,
            supportedOS: ProcessInfo.processInfo.operatingSystemVersion)
        let app = prepared.appURL
        let infoURL = app.appendingPathComponent("Info.plist")
        guard var info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: infoURL), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == original.bundleIdentifier else {
            throw failure("主程序 Bundle ID 不匹配。")
        }
        let moduleURL: URL
        var mainEntry: BoxNativeMainImage.Entry?
        if prepareMain {
            guard info["SealBoxNativeGuestABI"] == nil else {
                throw failure("专用原生模块请使用原生模块重签入口。")
            }
            let entry = try BoxNativeMainImage.prepare(prepared.executableURL)
            mainEntry = entry
            info["SealBoxPreparedMain"] = [
                "revision": entry.revision, "entryOffset": NSNumber(value: entry.fileOffset),
                "stackSize": NSNumber(value: entry.stackSize), "architecture": entry.architecture
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: infoURL, options: .atomic)
            moduleURL = prepared.executableURL
        } else {
            guard info["SealBoxNativeGuestABI"] as? Int == 2,
                  let module = info["SealBoxNativeGuestModule"] as? String,
                  ArchivePathValidator.isSafe(module), module.hasPrefix("Frameworks/"),
                  prepared.embeddedLibraries.contains(where: { $0.relativePath == module }) else {
                throw failure("此运行入口只支持原生 ABI 2 模块；普通 IPA 请先使用主程序准备入口。")
            }
            moduleURL = app.appendingPathComponent(module)
        }
        guard !prepareMain || plugins.isEmpty else { throw failure("普通主程序暂不支持插件运行。") }
        var pluginImages: [URL] = []
        for plugin in plugins {
            try Task.checkCancellation()
            let source = try BoxSandbox.regular(plugin.url)
            let target = app.appendingPathComponent(BoxLiveProcess.pluginPath(plugin.record.id))
            let folder = target.deletingLastPathComponent()
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: target.path) else { throw failure("Guest 包内插件路径冲突。") }
            try fm.copyItem(at: source, to: target)
            guard try BoxContainerExchange.digest(target) == plugin.record.sha256 else {
                throw failure("插件复制校验失败。")
            }
            _ = try BoxArchiveInspection.inspectPlugin(target, supportedOS: ProcessInfo.processInfo.operatingSystemVersion)
            pluginImages.append(target)
        }
        // A private working copy is signed, never the original. Dylibs receive
        // no app entitlements. The installed extension retains its own profile.
        let password = UUID().uuidString + UUID().uuidString
        let p12 = try identity.encryptedBackupP12(password: password)
        guard let leaf = CMSSigner(p12Data: p12, password: password).leafCertificate,
              SigningCertificateSelectionPolicy.normalizedSerialNumber(leaf.serialNumberHex) == serial,
              leaf.organizationalUnit == team else { throw failure("签名身份解析不一致。") }
        try CodeSigner.sign(appPath: app.path, keyData: p12, password: password, teamID: team,
                            entitlementProvider: { _ in "" }, progress: {})
        // Check the actual signed module; mere LC_CODE_SIGNATURE presence is
        // not proof of a valid CMS. OS validation is still authoritative.
        if let mainEntry {
            try BoxNativeMainImage.validatePrepared(moduleURL, entry: mainEntry)
        }
        // Verify the main and each discovered dependency, not just the entry
        // module. Keep memory bounded: reject large images until the verifier
        // has a streaming CodeDirectory implementation.
        let nativeImages = Set([moduleURL, prepared.executableURL] +
            prepared.embeddedLibraries.map { app.appendingPathComponent($0.relativePath) } + pluginImages)
        for image in nativeImages.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let size = try image.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...134_217_728).contains(size) else {
                throw failure("单个原生映像超过当前 128 MB 签名校验限制。")
            }
            let verification = SignatureVerifier.verify(binaryData: try Data(contentsOf: image, options: .mappedIfSafe),
                                                       path: image.path)
            guard verification.isValid, verification.teamIdentifier == team,
                  let signed = try? MachOParser(url: image),
                  signed.x509Certificates().contains(where: {
                      $0.organizationalUnit == team &&
                      SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumberHex) == serial
                  }) else { throw failure("重签映像未通过签名与身份校验：\(image.lastPathComponent)") }
        }
        let localIPA = work.appendingPathComponent("Signed.ipa")
        let archive = try Archive(url: localIPA, accessMode: .create)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var walkError: Error?
        guard let walker = fm.enumerator(at: app, includingPropertiesForKeys: keys,
                                         errorHandler: { _, error in walkError = error; return false }) else {
            throw failure("无法归档重签后的应用。")
        }
        let prefix = app.resolvingSymlinksInPath().path + "/"
        for case let file as URL in walker {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: Set(keys))
            let path = file.resolvingSymlinksInPath().path
            guard values.isSymbolicLink != true, path.hasPrefix(prefix) else {
                throw failure("重签包存在不安全文件路径。")
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { throw failure("重签包包含非普通文件。") }
            let relative = String(path.dropFirst(prefix.count))
            guard ArchivePathValidator.isSafe(relative) else { throw failure("重签包路径无效。") }
            try archive.addEntry(with: "Payload/" + app.lastPathComponent + "/" + relative, fileURL: file)
        }
        if let walkError { throw walkError }
        _ = try BoxArchiveInspection.validateLayout(archive, encoding: .utf8)
        let size = try localIPA.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...536_870_912).contains(size) else { throw failure("重签产物超过当前 512 MB 运行限制。") }
        if prepareMain || !pluginImages.isEmpty {
            // Round-trip the final artifact using the explicit prepared-image
            // admission path. Regular IPA import continues to reject it.
            let readback = try BoxArchiveInspection.materialize(localIPA, in: work,
                supportedOS: ProcessInfo.processInfo.operatingSystemVersion, preparedMain: prepareMain)
            defer { try? fm.removeItem(at: readback.directory) }
            if prepareMain {
                guard let originalEntry = mainEntry, let recovered = readback.preparedMain,
                      recovered.fileOffset == originalEntry.fileOffset,
                      recovered.stackSize == originalEntry.stackSize else {
                    throw failure("重签准备包回读入口不一致。")
                }
            }
            for plugin in plugins {
                let path = BoxLiveProcess.pluginPath(plugin.record.id)
                guard readback.embeddedLibraries.contains(where: { $0.relativePath == path && $0.hasSignature }) else {
                    throw failure("重签插件回读失败。")
                }
                guard try BoxContainerExchange.digest(readback.appURL.appendingPathComponent(path)) ==
                        BoxContainerExchange.digest(app.appendingPathComponent(path)) else {
                    throw failure("重签插件归档字节不一致。")
                }
            }
        }
        let hash = try BoxContainerExchange.digest(localIPA)
        try fm.copyItem(at: localIPA, to: output)
        guard try BoxContainerExchange.digest(output) == hash else { throw failure("重签产物交付校验失败。") }
        return hash
    }
}
#endif
