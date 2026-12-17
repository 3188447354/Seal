import Foundation
import Testing
@testable import Seal

/// 覆盖“拿不到设备标识”时的根因分类与用户引导，确保不同底层错误不再被统一吞成
/// “请确认 Wi-Fi/LocalDevVPN”，而是区分配对未认可 / 握手失败 / 隧道不可达。
struct InstallChannelDiagnosticClassificationTests {
    typealias Channel = MinimuxerInstallChannel

    @Test
    func passiveProbeYieldsUntilAllActiveStartsHaveLeft() {
        var priority = DeviceStartPriority()
        #expect(!priority.shouldYield(passiveStart: true, checkingInstallation: true))
        priority.enter()
        priority.enter()
        #expect(priority.shouldYield(passiveStart: true, checkingInstallation: true))
        #expect(!priority.shouldYield(passiveStart: false, checkingInstallation: true))
        #expect(!priority.shouldYield(passiveStart: true, checkingInstallation: false))
        priority.leave()
        #expect(priority.shouldYield(passiveStart: true, checkingInstallation: true))
        priority.leave()
        #expect(!priority.shouldYield(passiveStart: true, checkingInstallation: true))
    }

    @Test
    func cachedDeviceProbeExpiresAndRejectsClockRollback() {
        #expect(DeviceStartPriority.freshIdentity(age: 0))
        #expect(DeviceStartPriority.freshIdentity(age: 4.99))
        #expect(!DeviceStartPriority.freshIdentity(age: 5))
        #expect(!DeviceStartPriority.freshIdentity(age: -1))
    }

    @Test
    func routeChangeDuringRemotePairingRechecksOnceOnTheSameSession() {
        #expect(Channel.diagnosticRouteDecision(sameSession: true, sameRoute: false, canRecheck: true) == .recheck)
        #expect(Channel.diagnosticRouteDecision(sameSession: true, sameRoute: true, canRecheck: false) == .accept)
        #expect(Channel.diagnosticRouteDecision(sameSession: true, sameRoute: false, canRecheck: false) == .reject)
        #expect(Channel.diagnosticRouteDecision(sameSession: false, sameRoute: true, canRecheck: true) == .reject)
        #expect(Channel.diagnosticRouteDecision(sameSession: false, sameRoute: false, canRecheck: true) == .reject)
    }

    @Test
    func distinguishesAmbiguousHandshakeFromExplicitRejection() {
        #expect(
            Channel.classifyDiscoveryFailure(
                "minimuxer (15): UnknownErrorType(\"PairVerifyFailed\")"
            ) == .handshake
        )
        #expect(
            Channel.classifyDiscoveryFailure("RemotePairingError::UserDeniedPairing")
                == .pairingNotTrusted
        )
        #expect(
            Channel.classifyDiscoveryFailure("pairingRejectedWithError wrapped")
                == .pairingNotTrusted
        )
    }

    @Test
    func classifiesTlsAndRsdAsHandshake() {
        #expect(Channel.classifyDiscoveryFailure("TLS-PSK handshake failed") == .handshake)
        #expect(Channel.classifyDiscoveryFailure("RsdHandshake through tunnel failed") == .handshake)
    }

    @Test
    func classifiesSocketAndTimeoutAsTunnel() {
        #expect(Channel.classifyDiscoveryFailure("Socket: connection refused") == .tunnel)
        #expect(Channel.classifyDiscoveryFailure("operation timed out") == .tunnel)
        #expect(Channel.classifyDiscoveryFailure("network is unreachable") == .tunnel)
        #expect(Channel.classifyDiscoveryFailure("RemotePairing service request timed out") == .tunnel)
        #expect(Channel.classifyDiscoveryFailure("verifyManualPairing: socket timed out") == .tunnel)
    }

    @Test
    func unknownDetailFallsThroughToUnknown() {
        #expect(Channel.classifyDiscoveryFailure("something completely different") == .unknown)
    }

    @Test
    func untrustedPairingProducesDedicatedRepairGuidance() {
        let failure = Channel.discoveryFailure(
            tunnelReachable: true,
            detail: "UnknownErrorType(\"InvalidHostID\")"
        )
        #expect(failure.code == "SEAL-PAIR-211")
        #expect(failure.condition == .pairingRequired)
        #expect(failure.action == .repairPairing)
        #expect(failure.route == .pairing)
        #expect(failure.reason.contains("重新配对"))
        #expect(failure.reason.contains("InvalidHostID"))
    }

    @Test
    func failedPairVerifyKeepsCredentialsForRetry() {
        let failure = Channel.discoveryFailure(tunnelReachable: true, detail: "PairVerifyFailed")
        #expect(failure.code == "SEAL-INSTALL-709")
        #expect(failure.action != .repairPairing)
    }

    @Test
    func unreachableTunnelKeepsVpnGuidance() {
        let failure = Channel.discoveryFailure(tunnelReachable: false, detail: nil)
        #expect(failure.code == "SEAL-INSTALL-701")
        #expect(failure.condition == .tunnelUnavailable)
        #expect(failure.action == .openLocalDevVPN)
        #expect(failure.route == .localDevVPN)
    }

    @Test
    func reachableUnknownFailureKeepsNotRespondingCodeAndSurfacesDetail() {
        let failure = Channel.discoveryFailure(
            tunnelReachable: true,
            detail: "minimuxer (-1): weird internal state"
        )
        #expect(failure.code == "SEAL-INSTALL-708")
        #expect(failure.action == .retry)
        #expect(failure.route == nil)
        #expect(failure.reason.contains("底层返回"))
        #expect(failure.reason.contains("weird internal state"))
    }

    // MARK: - 终态判定与最终归类必须同源取词

    /// 安装重试循环用 `errorDetail`、最终归类用 `diagnostic`。两者一旦取词不同，
    /// 生产路径抛的 `MinimuxerError.InstallApp(deviceError)` 经 `NSError` 桥接后
    /// 关联值（`ApplicationVerificationFailed` / `No space left on device`）全丢，
    /// 终态表就恒判「可重试」⇒ 500MB 整包被空推 3 轮。这条守卫的是「同源」本身。
    @Test
    func errorDetailAndDiagnosticReturnSameTextForNonImportFailure() {
        let errors: [Error] = [
            URLError(.timedOut),
            URLError(.networkConnectionLost),
            CocoaError(.fileWriteOutOfSpaceError)
        ]
        for error in errors {
            #expect(
                Channel.errorDetail(error) == Channel.diagnostic(error),
                "取词函数分叉：\(error)"
            )
        }
    }

    /// ImportFailure 的 `errorDescription` 是标题（「安装失败」），设备原文在 reason 里；
    /// 取词若误用 title，中文词表（「空间不足」「上限」）一条都命中不了。
    @Test
    func errorDetailReadsReasonFieldForImportFailure() {
        let failure = ImportFailure(
            title: "安装失败",
            reason: "设备返回 No space left on device",
            recovery: "清理存储空间后重试",
            code: "SEAL-INSTALL-702s"
        )
        #expect(Channel.errorDetail(failure).contains("No space left on device"))
        #expect(Channel.isTerminalInstallError(Channel.errorDetail(failure)))
    }

    /// installd 真实拒绝名必须全部落进终态表（英文走设备原文、中文走已归类文案）。
    @Test(arguments: [
        "InstallApp(ApplicationVerificationFailed)",
        "No space left on device",
        "copyfile failed: ENOSPC (28)",
        "errno 28 writing package",
        "yeet/打开暂存包: Afc(NoSpaceLeft)",
        "The app could not be verified (code signature invalid)",
        "InvalidSignature",
        "ProfileExpired",
        "device is untrusted",
        "Reached maximum number of installed apps",
        "InstallApp(DeviceNotSupportedByThinning)",
        "InvalidCompanionAppBundleIdentifier (The Watch app has an incorrect value)",
        "安装失败：设备存储空间不足",
        "已达免费账号设备级应用上限"
    ])
    func terminalTableRecognizesRealDeviceRejections(detail: String) {
        #expect(
            Channel.isTerminalInstallError(detail),
            "确定性拒绝被判成可重试 ⇒ 大包重传：\(detail)"
        )
    }

    @Test
    func appStoreInstallConflictStopsRetriesAndUsesPlainLanguage() throws {
        let detail = #"Error Domain=IXErrorDomain Code=46 "A coordinated app install already exists (creator App Store)""#
        let failure = try #require(Channel.coordinatedInstallConflict(detail))
        #expect(Channel.isTerminalInstallError(detail))
        #expect(failure.code == "SEAL-INSTALL-702c")
        #expect(failure.title == "安装冲突")
        #expect(failure.reason == "App Store 正在安装或更新这个应用。")
        #expect(failure.retryDisposition == .manual)
        #expect(InstallFailureActionPolicy.action(for: failure.code) == .acknowledge)
        #expect(Channel.coordinatedInstallConflict("IXErrorDomain Code=46") == nil)
        #expect(Channel.coordinatedInstallConflict("Connection reset by peer") == nil)
    }

    @Test
    func installedIdentityConflictAsksToChangeBundleID() {
        let detail = "Upgrade application's application-identifier entitlement does not match installed application's application-identifier"
        #expect(Channel.hasInstalledIdentityConflict(detail))
        #expect(Channel.isTerminalInstallError(detail))
        #expect(!Channel.hasInstalledIdentityConflict("ApplicationVerificationFailed"))
        let failure = Channel.installedBundleIDConflict
        #expect(failure.title == "Bundle ID 冲突")
        #expect(failure.reason == "与已安装应用重复，请修改 Bundle ID 后重新签名安装。")
        #expect(failure.recovery == "知道了")
        #expect(InstallFailureActionPolicy.action(for: failure.code) == .acknowledge)
    }

    /// `code 28` 是一个没有来源上下文的数字，不能单独等同于设备文件系统的 ENOSPC。
    /// 过去这里过宽，导致其他组件的状态码 28 也被错误提示为“设备存储空间不足”。
    @Test(arguments: [
        "operation returned code 28",
        "HTTP status code 28",
        "space left in retry budget: 28 seconds",
        "设备安装失败，错误码 28"
    ])
    func ambiguousCode28DoesNotClaimDeviceStorageIsFull(detail: String) {
        #expect(Channel.isDeviceStorageExhaustion(detail) == false)
    }

    @Test(arguments: [
        "No space left on device",
        "copyfile failed: ENOSPC (28)",
        "errno 28 writing package"
    ])
    func explicitDeviceStorageEvidenceIsRecognized(detail: String) {
        #expect(Channel.isDeviceStorageExhaustion(detail))
    }

    /// `MissingPackagePath` 是「跨隧道会话」的可恢复错误，必须留在重试侧；
    /// 同时它不得触发 `Minimuxer.reset()`（重试循环里另有一条判据）。
    @Test
    func missingPackagePathStaysRetryable() {
        let detail = "InstallApp(MissingPackagePath)"
        #expect(Channel.isTerminalInstallError(detail) == false)
        #expect(detail.contains("MissingPackagePath"))
    }

    @Test(arguments: [
        ("install/连接中断: Socket(ConnectionReset)", true),
        ("Minimuxer.DeviceEndpointError(0)", true),
        ("InstallApp(MissingPackagePath)", false),
        ("InstallationProxy(OperationFailed(\"不支持这个包\"))", false),
        ("ApplicationVerificationFailed", false)
    ])
    func submittedInstallDistinguishesLostReplyFromRejection(detail: String, uncertain: Bool) {
        #expect(Channel.isUncertainInstallReply(detail) == uncertain)
    }

    @Test(arguments: [
        ("yeet/打开暂存包: Afc(InternalError)", false),
        ("Minimuxer.DeviceEndpointError(0)", true),
        ("yeet/连接AFC: Afc(ServiceNotConnected)", true),
        ("yeet/打开暂存包: Afc(NoSpaceLeft)", false),
        ("system rejected the code signature", false),
        ("could not read the IPA central directory", false)
    ])
    func sameRoundStagingRecoveryDistinguishesFailureTypes(detail: String, retryable: Bool) {
        let error = NSError(domain: "Seal.InstallTests", code: 1)
        #expect(Channel.isRecoverableBeforeInstallSubmission(error, detail: detail) == retryable)
    }

    @Test(arguments: ["RwAfc", "AFCUnsafeStaging", "yeet/建PublicStaging目录: Afc(ObjectNotFound)",
                      "yeet/写入暂存包: Afc(OpTimeout)", "yeet/暂存包大小校验失败", "Afc(ObjectIsDir)"])
    func stagingFailureNeverRestartsUpload(detail: String) {
        #expect(Channel.isTerminalInstallError(detail))
        #expect(!Channel.isRecoverableBeforeInstallSubmission(NSError(domain: "Seal.Tests", code: 1), detail: detail))
        #expect(InstallFailureActionPolicy.acknowledgeCodes.contains("SEAL-INSTALL-702a"))
    }

    @Test
    func storageBudgetFailsClosed() {
        let required = SealStorageBudget.required(expanded: 4096, package: 1024)
        #expect(required == 2_147_483_648 + 5120)
        #expect(!SealStorageBudget.permits(available: nil, required: required))
        #expect(!SealStorageBudget.permits(available: 0, required: required))
        #expect(!SealStorageBudget.permits(available: required - 1, required: required))
        #expect(SealStorageBudget.permits(available: required, required: required))
        #expect(!SealStorageBudget.permits(available: .max, required: SealStorageBudget.required(expanded: .max, package: 1)))
    }

    // MARK: - 错误码 → 主处置动作（显式集合，不许用数字区间）

    /// 738 / 737 的 recovery 写的是「重新启动 Seal 后再试」，一旦被区间匹配算成
    /// 「重新签名」，一次点击就是全量重签 + 重传 + 并发 installd。
    @Test(arguments: [
        ("SEAL-INSTALL-738", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-737", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702t", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702p", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702l", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702u", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702s", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-702v", InstallFailureAction.resign),
        ("SEAL-APPID-DEVICELIMIT", InstallFailureAction.acknowledge),
        ("SEAL-INSTALL-730", InstallFailureAction.resign),
        ("SEAL-INSTALL-716", InstallFailureAction.resign),
        ("SEAL-INSTALL-735", InstallFailureAction.resign),
        ("SEAL-INSTALL-702", InstallFailureAction.reinstall),
        ("SEAL-INSTALL-705", InstallFailureAction.reinstall),
        ("SEAL-INSTALL-706b", InstallFailureAction.reinstall)
    ])
    func installCodesMapToDeclaredAction(code: String, action: InstallFailureAction) {
        #expect(InstallFailureActionPolicy.action(for: code) == action)
    }

    @Test
    func nonInstallCodesAreLeftToOtherPolicies() {
        #expect(InstallFailureActionPolicy.action(for: "SEAL-CERT-204e") == nil)
        #expect(InstallFailureActionPolicy.action(for: "SEAL-PAIR-211") == nil)
    }

    /// 703 / 707 用的是 `SEAL-INSTALL-` 前缀，但 recovery 文案是「重新配对 /
    /// 重新连接手机并完成配对后重试」⇒ 绝不能落进「通道类，可安全重跑安装」那条兜底，
    /// 否则界面会给出一个改不了结果的「重新安装」按钮。
    @Test
    func pairingPrefixedInstallCodesAreNotReinstall() {
        for code in ["SEAL-INSTALL-703", "SEAL-INSTALL-707"] {
            #expect(InstallFailureActionPolicy.action(for: code) == nil)
            #expect(InstallFailureActionPolicy.pairingCodes.contains(code))
        }
    }

    /// 每个安装族错误码只能命中一个动作；三个集合两两不得重叠 ——
    /// 重叠会让同一个码在 `action(for:)` 里命中先判的那一条，后判的静默失效。
    @Test
    func actionSetsAreDisjoint() {
        let sets = [
            InstallFailureActionPolicy.acknowledgeCodes,
            InstallFailureActionPolicy.resignCodes,
            InstallFailureActionPolicy.pairingCodes
        ]
        for i in sets.indices {
            for j in sets.indices where j > i {
                #expect(sets[i].isDisjoint(with: sets[j]))
            }
        }
    }

    @Test
    func installationTransportFollowsPairingFileType() {
        #expect(pairingInstallTransport(isRemotePairing: true) == .remotePairing)
        #expect(pairingInstallTransport(isRemotePairing: false) == .lockdown)
    }

    // MARK: - 安装后验证失败的归类（2026-09-24）

    /// 阳性对照通过 ⇒ 通道可信 ⇒ 确实没装上 ⇒ `707a`（去重装）。
    @Test
    func verificationFailureIsDefinitiveWhenPositiveControlSucceeds() {
        let failure = Channel.verificationFailure(
            bundleID: "com.example.target",
            positiveControl: .installed
        )

        #expect(failure.code == "SEAL-INSTALL-707a")
        #expect(failure.condition == .installationVerificationFailed)
        #expect(failure.action == .reinstallFromSignedArtifact)
        #expect(failure.operation == .install)
        #expect(failure.origin == .deviceChannel)
        #expect(
            failure.reason.contains("com.example.target"),
            "必须带 Bundle ID，否则日志与弹窗都分不清是哪个 App"
        )
    }

    /// 对照也失败 ⇒ 结论**不成立** ⇒ `707b`。
    ///
    /// 这是本轮修复的核心：原来的判据是折叠 `nil` 的 `lookupApp`
    ///（`nil` 同时表示「没装」与「查询失败」）⇒ 隧道一抖，装好的 App 被报成
    /// 「安装后验证失败」，用户去重装一个其实已经装好的 App。
    @Test
    func verificationFailureIsUnverifiableWhenPositiveControlAlsoFails() {
        for control in [ProfileReclaimPolicy.InstallProbe.notInstalled, .unavailable] {
            let failure = Channel.verificationFailure(
                bundleID: "com.example.target",
                positiveControl: control
            )

            #expect(
                failure.code == "SEAL-INSTALL-707b",
                "对照是「\(control.logName)」时不能下「没装上」的结论"
            )
            #expect(failure.condition == .deviceServiceUnavailable)
            #expect(failure.action == .checkInstallationResult)
            #expect(failure.operation == .install)
            #expect(failure.origin == .deviceChannel)
        }
    }

    /// 两种结论的**下一步动作必须不同**：折叠成一个等于把「去查 VPN」写成「重装一遍」。
    @Test
    func verificationOutcomesDoNotShareCodeOrGuidance() {
        let definitive = Channel.verificationFailure(bundleID: "x", positiveControl: .installed)
        let unverifiable = Channel.verificationFailure(bundleID: "x", positiveControl: .unavailable)

        #expect(definitive.code != unverifiable.code)
        #expect(definitive.recovery != unverifiable.recovery)
        #expect(definitive.title != unverifiable.title)
    }

    /// `707b` 不能落进「重新安装」兜底 —— 通道不可信时重装必然再失败一次。
    /// 它必须走 acknowledge（立即终止、只提示去修通道）。
    @Test
    func unverifiableCodeAcknowledgesInsteadOfReinstalling() {
        #expect(InstallFailureActionPolicy.action(for: "SEAL-INSTALL-707b") == .acknowledge)
    }

    /// `707a` 仍走兜底的「重新安装」—— 它确实没装上，重装是对的。
    @Test
    func definitiveFailureStillReinstalls() {
        #expect(InstallFailureActionPolicy.action(for: "SEAL-INSTALL-707a") == .reinstall)
    }

    // MARK: - 自替换单飞闸门：取消与超时同义（2026-09-28）

    /// 取消**不是**「安装已经结束」：承载安装的是 `Task.detached`（不继承父任务的取消），
    /// `Minimuxer.stageAndInstall` 又是同步 FFI ⇒ 上层取消后底下那笔安装很可能仍在跑。
    /// 若此时解锁闸门，下一笔安装立刻在同一个 Bundle ID 上并发提交 ——
    /// `ApplicationVerificationFailed` / 白图标 / 装到一半的应用（R05 / R10 要防的形态）。
    @Test
    func cancellationKeepsTheSelfReplacementGateClosed() {
        #expect(Channel.mustKeepSelfReplacementGateLocked(CancellationError()))
        #expect(Channel.mustKeepSelfReplacementGateLocked(HardTimeout.TimeoutError(seconds: 60)))
    }

    /// 反向对照：真正的失败（非超时、非取消）说明安装**确实结束了**，必须解锁 ——
    /// 否则一次普通失败就把闸门永久焊死，之后再也签不了自己。
    @Test
    func ordinaryFailureReopensTheSelfReplacementGate() {
        let failure = ImportFailure(
            title: "安装失败",
            reason: "设备返回 ApplicationVerificationFailed",
            recovery: "重新签名后重试",
            code: "SEAL-INSTALL-702"
        )
        #expect(Channel.mustKeepSelfReplacementGateLocked(failure) == false)
    }

    // MARK: - 就绪原因 → 端口自愈（2026-09-28：「Wi-Fi 与 LocalDevVPN 都连了还报错」）

    /// RemotePairing 模式下设备换 RSD 端口后，就绪判据报 `.tunnelUnreachable`。
    /// 它必须归成 **710**（而不是 708「设备未响应」），而且 **710 才在端口重查集合里** ——
    /// 两步合起来才是「都连上了就能签」：710 → `shouldReprobe` 为真 → 重查端口并重试。
    ///
    /// 过去 `readyDeviceIdentifier()` 用裸 `isReady()` 把原因丢光 ⇒ 归成 708 ⇒
    /// 端口自愈（只认 710）**永不触发**，用户只能反复看到「设备未响应」。
    @Test
    func portLevelReadinessReasonMapsToReprobeCode() {
        let failure = Channel.readinessFailure(for: "tunnelUnreachable")
        #expect(failure.code == "SEAL-INSTALL-710")
        #expect(failure.condition == .tunnelUnavailable)
        #expect(failure.action == .openLocalDevVPN)
        #expect(failure.route == .localDevVPN)
        #expect(
            RemotePairingPortPolicy.shouldReprobe(failureCode: failure.code),
            "端口层原因必须落进端口重查集合，否则自愈永不触发"
        )
    }

    /// 反向对照：**只有**端口层原因才该触发重查 —— 没开 VPN / 设备没响应换端口都无济于事，
    /// 每次失败白跑一轮 Bonjour 浏览（R95② 的「相邻码不触发」同源）。
    @Test
    func nonPortReadinessReasonsDoNotTriggerReprobe() {
        #expect(Channel.readinessFailure(for: "noVPNInterface").code == "SEAL-INSTALL-701")
        #expect(Channel.readinessFailure(for: "noDevice").code == "SEAL-INSTALL-708")
        for raw in ["noVPNInterface", "noDevice", "notStarted", "heartbeatStale", nil] {
            let failure = Channel.readinessFailure(for: raw)
            #expect(
                RemotePairingPortPolicy.shouldReprobe(failureCode: failure.code) == false,
                "非端口层原因（\(raw ?? "nil")）不该触发端口重查"
            )
        }
    }
}
