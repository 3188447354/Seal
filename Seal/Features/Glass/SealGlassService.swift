import Foundation

/// 液态玻璃服务层：版本门槛与运行中拦截在 Swift 侧先行，
/// 真正读写走 ObjC 核心 `SealGlassCore`（Seal/Features/Glass/Core/）。
///
/// 核心调用是同步阻塞的（容器定位、文件读写），一律丢到 detached 任务，
/// 不堵 UI；ObjC 结果对象不跨并发边界，只把值类型字段带回来。
enum SealGlassService {
    /// 核心层结果的值类型快照（Sendable，可跨任务传递）。
    private struct CoreOutcome: Sendable, Error {
        let ok: Bool
        let message: String
        let diagnostic: String
        let enabled: Bool?
    }

    /// 读取当前液态玻璃状态。成功返回是否已开启（核心未给出状态时为 nil）；
    /// 失败返回已分类的 ImportFailure（SEAL-GLASS-*）。
    static func inspect(
        target: SealGlassTarget,
        systemMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        logStore: SealLogStore? = nil
    ) async -> Result<Bool?, ImportFailure> {
        // inspect 只读、不设版本门槛：应用/系统降级后液态玻璃若还开着，
        // 用户必须能查到状态并关掉；门槛只拦「开启」那一步。
        _ = systemMajorVersion
        let outcome = await runCore { performInspect(target: target) }
        guard outcome.ok else {
            let failure = failure(from: outcome, target: target, enabling: true)
            await log(logStore, action: "inspect", target: target, enabling: true,
                      ok: false, detail: "\(failure.code) \(outcome.message)\n\(outcome.diagnostic)\n\(SealGlassCore.diagnostics())")
            return .failure(failure)
        }
        return .success(outcome.enabled)
    }

    /// 开启/关闭液态玻璃。目标应用运行中先拦，不进核心层写入。
    static func setEnabled(
        _ enabled: Bool,
        target: SealGlassTarget,
        systemMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        logStore: SealLogStore? = nil
    ) async -> Result<Void, ImportFailure> {
        // 关闭永远放行（还原原设置不依赖版本）；开启才查门槛。
        // App Store 版记录里没版本，先向核心层问设备上实际安装的版本，
        // 问不到才按未知放行，不假装判过。
        var effectiveTarget = target
        if enabled, target.version == nil {
            let bundleIdentifier = target.bundleIdentifier
            let installedVersion = await Task.detached(priority: .userInitiated) {
                SealGlassCore.appVersion(forBundleID: bundleIdentifier)
            }.value
            if let installedVersion, installedVersion.isEmpty == false {
                effectiveTarget = SealGlassTarget(
                    kind: target.kind,
                    bundleIdentifier: target.bundleIdentifier,
                    displayName: target.displayName,
                    version: installedVersion,
                    source: target.source
                )
            }
        }
        if enabled,
           let failure = versionGateFailure(target: effectiveTarget, enabling: enabled, systemMajorVersion: systemMajorVersion) {
            await log(logStore, action: "setEnabled", target: target, enabling: enabled,
                      ok: false, detail: "version gate: \(failure.code) \(failure.reason)")
            return .failure(failure)
        }
        let outcome = await runCore {
            if SealGlassCore.isProcessRunning(target.kind.processName) {
                return CoreOutcome(ok: false, message: "", diagnostic: "target-running", enabled: nil)
            }
            return performSetEnabled(enabled, target: target)
        }
        guard outcome.ok else {
            let failure = failure(from: outcome, target: target, enabling: enabled)
            await log(logStore, action: "setEnabled", target: target, enabling: enabled,
                      ok: false, detail: "\(failure.code) \(outcome.message)\n\(outcome.diagnostic)\n\(SealGlassCore.diagnostics())")
            return .failure(failure)
        }
        await log(logStore, action: "setEnabled", target: target, enabling: enabled,
                  ok: true, detail: "\(outcome.message)\n\(outcome.diagnostic)")
        return .success(())
    }

    /// 核心层每步诊断进主日志：此前 diagnostic 只在内存里，成功即丢弃、
    /// 失败只剩分类文案，真机失败无据可查。inspect 成功不记（列表刷新
    /// 会频繁调用），失败与每次开关都记；脱敏由 SealLogStore 统一做。
    private static func log(
        _ logStore: SealLogStore?,
        action: String,
        target: SealGlassTarget,
        enabling: Bool,
        ok: Bool,
        detail: String
    ) async {
        guard let logStore else { return }
        let headline = "[SEAL-GLASS] \(action) \(target.kind.rawValue) "
            + "\(target.bundleIdentifier) enabling=\(enabling) ok=\(ok)"
        try? await logStore.append(
            category: .system,
            level: ok ? .info : .error,
            message: "\(headline)\n\(maskingAccountIdentifiers(detail))"
        )
    }

    /// 诊断进主日志前的最后一道打码：QQ 偏好键名里嵌着完整账号，
    /// 核心层已打码，这里再兜一层，任何路径漏出完整 QQ 号都进不了日志。
    private static func maskingAccountIdentifiers(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(qq_liquid_glass_enabled_)\d{5,15}"#
        ) else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1***"
        )
    }

    // MARK: - 私有

    private static func versionGateFailure(
        target: SealGlassTarget,
        enabling: Bool,
        systemMajorVersion: Int
    ) -> ImportFailure? {
        let gate = SealGlassPolicy.versionGate(
            kind: target.kind,
            appVersion: target.version,
            systemMajorVersion: systemMajorVersion
        )
        switch gate {
        case .allowed, .unknown:
            return nil
        case .appTooOld, .systemTooOld:
            return SealGlassPolicy.versionTooOldFailure(target: target, gate: gate, enabling: enabling)
        }
    }

    private static func failure(
        from outcome: CoreOutcome,
        target: SealGlassTarget,
        enabling: Bool
    ) -> ImportFailure {
        let category = SealGlassPolicy.category(forDiagnostic: outcome.diagnostic)
        // 未分类时把核心层 message 带给用户；已分类的用分类文案，
        // 不把 diagnostic 原文糊到弹窗里。
        let detail = category == .unknown ? outcome.message : nil
        return SealGlassPolicy.failure(
            category: category,
            target: target,
            enabling: enabling,
            detail: detail
        )
    }

    private static func runCore(
        _ work: @escaping @Sendable () -> CoreOutcome
    ) async -> CoreOutcome {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    private static func snapshot(_ result: SealGlassResult) -> CoreOutcome {
        CoreOutcome(
            ok: result.ok,
            message: result.message,
            diagnostic: result.diagnostic,
            enabled: result.enabled?.boolValue
        )
    }

    private static func performInspect(target: SealGlassTarget) -> CoreOutcome {
        switch target.kind {
        case .weChat:
            return performWeChat(target: target) {
                snapshot(SealGlassCore.inspectWeChatContainer($0))
            }
        case .qq:
            return snapshot(SealGlassCore.inspectQQBundleID(target.bundleIdentifier))
        }
    }

    private static func performSetEnabled(_ enabled: Bool, target: SealGlassTarget) -> CoreOutcome {
        switch target.kind {
        case .weChat:
            return performWeChat(target: target) {
                snapshot(SealGlassCore.setWeChatGlassEnabled(enabled, containerPath: $0))
            }
        case .qq:
            return snapshot(
                SealGlassCore.setQQGlassEnabled(enabled, bundleID: target.bundleIdentifier)
            )
        }
    }

    /// 微信容器 UUID 变化（重装/重签）后旧路径 grant 必失败：失败时
    /// 重新枚举/定位一次，路径变了就用新路径重试一次，路径没变不重试
    /// （避免把真实失败拖成两次耗时操作）。QQ 侧在核心层做同样的事。
    private static func performWeChat(
        target: SealGlassTarget,
        _ work: (String) -> CoreOutcome
    ) -> CoreOutcome {
        switch weChatContainerPath(target: target) {
        case .failure(let outcome):
            return outcome
        case .success(let containerPath):
            let first = work(containerPath)
            guard first.ok == false,
                  case .success(let relocated) = weChatContainerPath(target: target),
                  relocated != containerPath
            else { return first }
            return work(relocated)
        }
    }

    /// 微信先在核心枚举的微信容器里按实际 Bundle ID 精确匹配（多开各一份），
    /// 匹配不到再让核心按 Bundle ID 定位；仍找不到按容器缺失/诊断分类报。
    private static func weChatContainerPath(
        target: SealGlassTarget
    ) -> Result<String, CoreOutcome> {
        for entry in SealGlassCore.weChatApps() {
            guard let bundleID = entry["bundleID"],
                  bundleID.caseInsensitiveCompare(target.bundleIdentifier) == .orderedSame,
                  let containerPath = entry["containerPath"],
                  containerPath.isEmpty == false
            else { continue }
            return .success(containerPath)
        }
        var diagnostic: NSString?
        if let containerPath = SealGlassCore.containerPath(
            forBundleID: target.bundleIdentifier,
            diagnostic: &diagnostic
        ), containerPath.isEmpty == false {
            return .success(containerPath)
        }
        let diagnosticText = (diagnostic as String?) ?? ""
        if diagnosticText.isEmpty == false,
           SealGlassPolicy.category(forDiagnostic: diagnosticText) != .unknown {
            return .failure(
                CoreOutcome(ok: false, message: "", diagnostic: diagnosticText, enabled: nil)
            )
        }
        return .failure(
            CoreOutcome(ok: false, message: "", diagnostic: "container-not-found", enabled: nil)
        )
    }
}
