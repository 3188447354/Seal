import Foundation
import CoreGraphics
import ObjectiveC.runtime
import UIKit

/// 扫描设备上已安装的 App（私有 API）。
/// 用于重装 Seal 后找回之前签过的应用。
/// 可从 LaunchServices 读取基本信息与图标；设备扫描不会导出 IPA 文件。
final class InstalledAppScanner: Sendable {

    struct ScannedApp: Sendable {
        let bundleIdentifier: String
        let name: String
        let version: String
        let buildNumber: String
        let teamID: String?
        let sealManagedMarkerVersion: Int?
        let signingEvidence: SealInstalledAppMarker.Evidence?
    }

    /// 扫描所有已安装的应用，返回 Bundle ID -> ScannedApp
    /// 使用 LSApplicationWorkspace 私有 API，旁加载可用。
    func scanAll() async -> [ScannedApp] {
        await scanAllSnapshot() ?? []
    }

    /// `nil` 表示系统清单不可读取；空数组表示成功读到空清单。
    /// 同步设备列表时必须区分两者，不能把读取失败当成“全部卸载”。
    func scanAllSnapshot() async -> [ScannedApp]? {
        await scanAllSnapshot(allowPartialForRecovery: false)
    }

    /// 恢复记录只会新增本机明确存在的 App，不会据此删除记录；因此只要任一系统枚举源有结果就可用。
    func scanAllSnapshot(allowPartialForRecovery: Bool) async -> [ScannedApp]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let apps = Self.scanSync(allowPartialForRecovery: allowPartialForRecovery)
                continuation.resume(returning: apps)
            }
        }
    }

    /// 前台列表核验只读取标识，避免为整台设备的应用逐个加载 Bundle 和签名信息。
    func installedIdentifiers() async -> Set<String>? {
        await Task.detached(priority: .utility) { () -> Set<String>? in
            guard let workspaceClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
                  let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?
                    .takeUnretainedValue() as? NSObject,
                  let lists = Self.installedApplicationProxyLists(from: workspace) else { return nil }
            var identifiers = Set<String>()
            for list in lists {
                for proxy in list {
                    guard !Self.isUninstalled(proxy) else { continue }
                    if let id = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
                        Self.stringValue("bundleIdentifier", on: proxy)
                    ) { identifiers.insert(id) }
                }
            }
            return identifiers.isEmpty ? nil : identifiers
        }.value
    }

    /// 两个本机视图均能看到当前 Seal 时才核对缺失项。保留卸载保留数据的占位应用。
    func confirmedMissingApplications(_ ids: [String], firstSnapshot: Set<String>) async -> Set<String> {
        guard !ids.isEmpty, let control = Bundle.main.bundleIdentifier,
              firstSnapshot.contains(control.lowercased()) else { return [] }
        return await Task.detached(priority: .utility) { () -> Set<String> in
            guard let type = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
                  let workspace = type.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
                  let lists = Self.installedApplicationProxyLists(from: workspace), lists.count == 2 else { return [] }
            let snapshots = lists.map { list in
                Set(list.compactMap { proxy -> String? in
                    guard !Self.isUninstalled(proxy) else { return nil }
                    return InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
                        Self.stringValue("bundleIdentifier", on: proxy)
                    )
                })
            }
            guard snapshots.allSatisfy({ $0.count > 1 && $0.contains(control.lowercased()) }) else { return [] }
            return Set(ids.filter { id in
                guard !firstSnapshot.contains(id.lowercased()),
                      snapshots.allSatisfy({ !$0.contains(id.lowercased()) }) else { return false }
                if let proxy = Self.applicationProxy(for: id) {
                    return Self.isUninstalled(proxy)
                }
                return !SealInstalledAppMarker.isDeclared(for: id)
            })
        }.value
    }

    /// 只读取指定候选应用的系统图标，避免为整台设备上的应用解码图像。
    func scanIconData(for normalizedBundleIdentifiers: Set<String>) async -> [String: Data] {
        guard normalizedBundleIdentifiers.isEmpty == false else { return [:] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: Self.scanIconDataSync(for: normalizedBundleIdentifiers)
                )
            }
        }
    }

    func installedArtifactMarker(for bundleIdentifier: String) async -> String? {
        await installedCopy(for: bundleIdentifier, requireInstalledCopy: false)?.marker
    }

    func installedCopy(
        for bundleIdentifier: String, requireInstalledCopy: Bool = true
    ) async -> SignedArtifactSnapshot.InstalledCopy? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return await Task.detached(priority: .utility) { () -> SignedArtifactSnapshot.InstalledCopy? in
            guard let proxy = Self.applicationProxy(for: bundleIdentifier) else { return nil }
            let installed = Self.booleanValue("isInstalled", on: proxy)
            let placeholder = Self.booleanValue("isPlaceholder", on: proxy)
            guard installed != false, placeholder != true else { return nil }
            if requireInstalledCopy, installed != true || placeholder != false { return nil }
            // Read the installed plist directly. Bundle(url:) may still carry the
            // previous Info.plist when the original path was reused.
            var info: [String: Any]?
            if let url = Self.readableBundleURL(from: proxy),
               let data = try? Data(contentsOf: url.appending(path: "Info.plist"), options: .mappedIfSafe) {
                info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            }
            let proxyID = Self.stringValue("bundleIdentifier", on: proxy)
            let complete = info?["CFBundleIdentifier"] as? String == bundleIdentifier
                && (info?["UTExportedTypeDeclarations"] == nil || info?["UTExportedTypeDeclarations"] is [[String: Any]])
            if info == nil { info = Self.infoDictionary(on: proxy) }
            guard let id = (info?["CFBundleIdentifier"] as? String) ?? proxyID,
                  id.caseInsensitiveCompare(bundleIdentifier) == .orderedSame,
                  proxyID == nil || proxyID == id else { return nil }
            let marker = info.flatMap { SealInstalledAppMarker.artifactIdentifier(in: $0) }
            return .init(
                bundleID: id,
                version: info?["CFBundleShortVersionString"] as? String
                    ?? Self.stringValue("bundleShortVersionString", on: proxy) ?? "",
                build: info?["CFBundleVersion"] as? String ?? Self.stringValue("bundleVersion", on: proxy) ?? "",
                team: Self.stringValue("teamID", on: proxy),
                marker: marker, verifiedMarkerAbsence: complete && marker == nil
            )
        }.value
        #endif
    }

    private static func debugPermission(on proxy: NSObject) -> Bool? {
        let selector = NSSelectorFromString("entitlements")
        guard proxy.responds(to: selector),
              let values = proxy.perform(selector)?.takeUnretainedValue() as? [String: Any],
              !values.isEmpty else { return nil }
        return JITEligibility.permission(in: values)
    }

    /// Local evidence only. Never open a device session or inspect an IPA draft for the drawer.
    func jitPermission(for bundleIdentifier: String) async -> Bool? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return await Task.detached(priority: .utility) { () -> Bool? in
            guard let proxy = Self.applicationProxy(for: bundleIdentifier),
                  let id = Self.stringValue("bundleIdentifier", on: proxy),
                  id.caseInsensitiveCompare(bundleIdentifier) == .orderedSame else { return nil }
            if Self.isUninstalled(proxy) || Self.booleanValue("isPlaceholder", on: proxy) == true { return false }
            if let permission = Self.debugPermission(on: proxy) { return permission }
            guard let root = Self.readableBundleURL(from: proxy),
                  let data = try? Data(contentsOf: root.appendingPathComponent("Info.plist"), options: .mappedIfSafe),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  plist["CFBundleIdentifier"] as? String == id,
                  let name = plist["CFBundleExecutable"] as? String, !name.isEmpty,
                  name == (name as NSString).lastPathComponent, name != ".", name != ".." else { return nil }
            let executable = root.appendingPathComponent(name).resolvingSymlinksInPath()
            guard executable.deletingLastPathComponent().path == root.resolvingSymlinksInPath().path else { return nil }
            return AppBundleSigningIdentityReader().allowsJITDebugging(executableURL: executable)
        }.value
        #endif
    }

    func signingIdentity(for bundleIdentifier: String) async -> InstalledIdentity? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return await Task.detached(priority: .utility) {
            guard let proxy = Self.applicationProxy(for: bundleIdentifier),
                  let url = Self.readableBundleURL(from: proxy) else { return nil }
            return try? AppBundleSigningIdentityReader().read(bundleURL: url)
        }.value
        #endif
    }

    // Only inspect bundles exposed to Seal by the existing inventory. A protected bundle
    // is left untouched. Known certificates are required only for otherwise unmanaged apps.
    func scanCertificateEvidence(
        for bundleIDs: Set<String>, knownSerialsByTeam: [String: Set<String>],
        managedBundleIDs: Set<String>
    ) async -> [String: InstalledCertificateEvidence] {
        guard !bundleIDs.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let reader = AppBundleSigningIdentityReader()
            var evidence: [String: InstalledCertificateEvidence] = [:]
            for id in bundleIDs {
                guard let proxy = Self.applicationProxy(for: id),
                      let url = Self.readableBundleURL(from: proxy),
                      let data = try? Data(contentsOf: url.appending(path: "embedded.mobileprovision")),
                      let binding = try? ProvisioningProfileReader().binding(from: data),
                      InstalledRecordRecoveryPolicy.profileCoversBundle(binding.bundleIdentifier, bundleID: id) else { continue }
                let key = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(id)
                let managed = managedBundleIDs.contains(key)
                let authorized = Set(binding.certificateSerialNumbers.map(SigningCertificateSelectionPolicy.normalizedSerialNumber))
                let known = knownSerialsByTeam[binding.teamIdentifier.uppercased()] ?? []
                guard managed || !authorized.isDisjoint(with: known),
                      let signer = try? reader.readMainTarget(bundleURL: url),
                      signer.status == .complete,
                      signer.bundleIdentifier.caseInsensitiveCompare(id) == .orderedSame,
                      signer.teamIdentifier.caseInsensitiveCompare(binding.teamIdentifier) == .orderedSame else { continue }
                let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(signer.signerSerialNumber)
                guard !serial.isEmpty, authorized.contains(serial), managed || known.contains(serial) else { continue }
                evidence[key] = InstalledCertificateEvidence(serial: serial, binding: binding)
            }
            return evidence
        }.value
    }

    private static func scanSync(allowPartialForRecovery: Bool) -> [ScannedApp]? {
        // 模拟器上跳过：私有 API 在模拟器上行为不可靠，且模拟器里不会有 Seal 装过的 App
        #if targetEnvironment(simulator)
        return nil
        #endif
        guard let workspaceClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type else {
            return nil
        }
        guard let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        guard let appLists = installedApplicationProxyLists(from: workspace) else {
            return nil
        }

        var appList: [NSObject] = []
        var seenBundleIdentifiers = Set<String>()
        // The two LaunchServices selectors can return different snapshots. Merge both
        // before treating the result as the device inventory so an app present in only
        // the compatibility selector is not silently omitted.
        for applications in appLists {
            for application in applications {
                guard !isUninstalled(application),
                      let bundleIdentifier = application.value(forKey: "bundleIdentifier") as? String else {
                    continue
                }
                let normalized = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard normalized.isEmpty == false,
                      seenBundleIdentifiers.insert(normalized).inserted else {
                    continue
                }
                appList.append(application)
            }
        }
        if allowPartialForRecovery == false,
           appLists.count == 1,
           InstalledAppRefreshProbePolicy.hasPositiveControl(
                controlBundleIdentifier: Bundle.main.bundleIdentifier,
                installedBundleIdentifiers: appList.compactMap {
                    $0.value(forKey: "bundleIdentifier") as? String
                }
           ) == false {
            // One selector alone may be a partial compatibility view. Without Seal as a
            // positive control, do not let it remove records that only the missing view has.
            return nil
        }

        var result: [ScannedApp] = []
        for app in appList {
            guard let bundleID = app.value(forKey: "bundleIdentifier") as? String,
                  !bundleID.isEmpty else { continue }
            // 跳过系统应用和 Seal 自己（按需过滤）
            if bundleID.hasPrefix("com.apple.") { continue }

            let name = (app.value(forKey: "localizedName") as? String)
                ?? (app.value(forKey: "bundleIdentifier") as? String)
                ?? bundleID
            let version = (app.value(forKey: "bundleVersion") as? String) ?? ""
            let build = (app.value(forKey: "bundleShortVersionString") as? String) ?? ""
            let teamID = stringValue("teamID", on: app)
            let bundle = readableBundleURL(from: app).flatMap { Bundle(url: $0) }
            let bundleInfo = bundle?.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
                ? bundle?.infoDictionary : nil
            let info = infoDictionary(on: app)?.merging(bundleInfo ?? [:]) { _, installed in installed } ?? bundleInfo
            let marker = info.flatMap { SealInstalledAppMarker.markerVersion(in: $0, for: bundleID) }
            let signingEvidence = SealInstalledAppMarker.evidence(for: bundleID, info: info)
            result.append(ScannedApp(
                bundleIdentifier: bundleID,
                name: name,
                version: (info?["CFBundleShortVersionString"] as? String) ?? (build.isEmpty ? version : build),
                buildNumber: (info?["CFBundleVersion"] as? String) ?? version,
                teamID: teamID,
                sealManagedMarkerVersion: marker ?? (
                    signingEvidence != nil || SealInstalledAppMarker.isDeclared(for: bundleID) ? SealInstalledAppMarker.version : nil
                ),
                signingEvidence: signingEvidence
            ))
        }
        return result
    }

    private static func scanIconDataSync(for bundleIdentifiers: Set<String>) -> [String: Data] {
        #if targetEnvironment(simulator)
        return [:]
        #endif
        var result: [String: Data] = [:]
        var originalIDs: [String: String] = [:]
        // The two LaunchServices selectors are not guaranteed to return the same snapshot.
        // For a targeted icon lookup, inspect both so a partial first list cannot hide an
        // installed app that only appears in the compatibility selector.
        let workspaceClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type
        let workspace = workspaceClass?.perform(NSSelectorFromString("defaultWorkspace"))?
            .takeUnretainedValue() as? NSObject
        let lists = workspace.flatMap { installedApplicationProxyLists(from: $0) } ?? []
        for appList in lists {
            for app in appList {
                guard let bundleID = app.value(forKey: "bundleIdentifier") as? String else { continue }
                let normalizedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard bundleIdentifiers.contains(normalizedBundleID) else { continue }
                originalIDs[normalizedBundleID] = bundleID
                if result[normalizedBundleID] == nil {
                    result[normalizedBundleID] = iconPNGData(from: app)
                        ?? readableBundleIcon(from: app, bundleIdentifier: bundleID)
                }
            }
        }
        let placeholder = renderedIconPNGData(bundleIdentifier: "com.mjorb.seal.nonexistent-icon-probe")
        for bundleID in bundleIdentifiers where result[bundleID] == nil || result[bundleID] == placeholder {
            let exactID = originalIDs[bundleID] ?? bundleID
            let proxy = applicationProxy(for: exactID)
            let icon = proxy.flatMap { iconPNGData(from: $0) }.flatMap { $0 == placeholder ? nil : $0 }
                ?? proxy.flatMap { readableBundleIcon(from: $0, bundleIdentifier: exactID) }
                ?? renderedIconPNGData(bundleIdentifier: exactID)
            result[bundleID] = icon == placeholder ? nil : icon
        }
        return result
    }

    private static func infoDictionary(on application: NSObject) -> [String: Any]? {
        let selector = NSSelectorFromString("infoDictionary")
        guard application.responds(to: selector) else { return nil }
        return application.perform(selector)?.takeUnretainedValue() as? [String: Any]
    }

    private static func isUninstalled(_ proxy: NSObject) -> Bool {
        guard booleanValue("isInstalled", on: proxy) == false else { return false }
        return booleanValue("isPlaceholder", on: proxy) == false
    }

    private static func applicationProxy(for bundleIdentifier: String) -> NSObject? {
        guard let proxyType = NSClassFromString("LSApplicationProxy") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("applicationProxyForIdentifier:")
        guard proxyType.responds(to: selector) else { return nil }
        return proxyType.perform(selector, with: bundleIdentifier)?.takeUnretainedValue() as? NSObject
    }

    private static func readableBundleURL(from proxy: NSObject) -> URL? {
        let selector = NSSelectorFromString("bundleURL")
        guard proxy.responds(to: selector),
              let url = proxy.perform(selector)?.takeUnretainedValue() as? URL, url.isFileURL else { return nil }
        return url
    }

    private static func readableBundleIcon(from proxy: NSObject, bundleIdentifier: String) -> Data? {
        guard let url = readableBundleURL(from: proxy), let bundle = Bundle(url: url),
              bundle.bundleIdentifier?.caseInsensitiveCompare(bundleIdentifier) == .orderedSame,
              let info = bundle.infoDictionary else { return nil }

        let names = IPAParserService.iconFileNames(from: info)
        for name in names where !name.contains("/") {
            if let image = UIImage(named: name, in: bundle, compatibleWith: nil),
               let cgImage = image.cgImage, cgImage.width == cgImage.height,
               (16...2048).contains(cgImage.width), let png = image.pngData() { return png }
        }
        guard !names.isEmpty else { return nil }
        let car = url.appending(path: "Assets.car", directoryHint: .notDirectory)
        guard let size = try? car.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 40 * 1_024 * 1_024,
              let data = try? Data(contentsOf: car, options: .mappedIfSafe) else { return nil }
        return AssetCatalogParser.extractAppIcon(from: data, names: names)
    }

    private static func renderedIconPNGData(bundleIdentifier: String) -> Data? {
        let selector = NSSelectorFromString("_applicationIconImageForBundleIdentifier:format:scale:")
        guard let method = class_getClassMethod(UIImage.self, selector),
              method_getNumberOfArguments(method) == 5 else { return nil }
        typealias RenderIcon = @convention(c) (
            AnyObject, Selector, NSString, Int32, CGFloat
        ) -> Unmanaged<AnyObject>?
        let render = unsafeBitCast(method_getImplementation(method), to: RenderIcon.self)
        let image = render(UIImage.self as AnyObject, selector, bundleIdentifier as NSString, 2, 2)?
            .takeUnretainedValue() as? UIImage
        return image?.pngData()
    }

    private static func installedApplicationProxyLists(from workspace: NSObject) -> [[NSObject]]? {
        var lists: [[NSObject]] = []
        for name in ["allInstalledApplications", "allApplications"] {
            let selector = NSSelectorFromString(name)
            guard workspace.responds(to: selector),
                  let applications = workspace.perform(selector)?.takeUnretainedValue() as? [NSObject] else {
                continue
            }
            lists.append(applications)
        }
        return lists.isEmpty ? nil : lists
    }

    private static func stringValue(_ property: String, on object: NSObject) -> String? {
        let selector = NSSelectorFromString(property)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    private static func booleanValue(_ property: String, on object: NSObject) -> Bool? {
        guard object.responds(to: NSSelectorFromString(property)) else { return nil }
        return (object.value(forKey: property) as? NSNumber)?.boolValue
    }

    private static func iconPNGData(from application: NSObject) -> Data? {
        let selector = NSSelectorFromString("iconDataForVariant:")
        guard application.responds(to: selector),
              let method = class_getInstanceMethod(type(of: application), selector) else {
            return nil
        }

        typealias IconDataFunction = @convention(c) (
            AnyObject,
            Selector,
            Int32
        ) -> Unmanaged<AnyObject>?
        let function = unsafeBitCast(method_getImplementation(method), to: IconDataFunction.self)
        // LaunchServices may return no payload for a variant on one OS release even
        // though it has another render size for the same installed app. Ask the
        // standard icon first, then retry the supported legacy variants.
        for variant: Int32 in [2, 0, 1, 3] {
            guard let object = function(application, selector, variant)?.takeUnretainedValue() else {
                continue
            }
            if let data = object as? Data,
               let decoded = decodeLaunchServicesIconData(data) {
                return decoded
            }
            if let image = object as? UIImage, let data = image.pngData() {
                return data
            }
        }
        return nil
    }

    static func decodeLaunchServicesIconData(_ data: Data) -> Data? {
        if let image = UIImage(data: data), let pngData = image.pngData() {
            return pngData
        }

        // Older LaunchServices versions return a 32-byte header followed by BGRA pixels.
        // Infer the square icon size from the buffer length; reject unknown layouts safely.
        let headerLength = 32
        guard data.count > headerLength, data.count <= 2 * 1_024 * 1_024 else { return nil }
        let pixelDataLength = data.count - headerLength
        guard pixelDataLength.isMultiple(of: MemoryLayout<UInt32>.size) else { return nil }
        let pixelCount = pixelDataLength / MemoryLayout<UInt32>.size

        let squareWidth = Int(Double(pixelCount).squareRoot())
        let width: Int
        let bytesPerRow: Int
        if squareWidth * squareWidth == pixelCount {
            width = squareWidth
            bytesPerRow = width * MemoryLayout<UInt32>.size
        } else {
            let paddedWidth = Int((sqrt(Double(1 + 4 * pixelCount)) - 1) / 2)
            guard paddedWidth * (paddedWidth + 1) == pixelCount else { return nil }
            width = paddedWidth
            bytesPerRow = (width + 1) * MemoryLayout<UInt32>.size
        }
        guard (16...512).contains(width),
              let provider = CGDataProvider(data: data.subdata(in: headerLength..<data.count) as CFData) else {
            return nil
        }

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedFirst.rawValue
        )
        guard let cgImage = CGImage(
            width: width,
            height: width,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return UIImage(cgImage: cgImage).pngData()
    }
}
