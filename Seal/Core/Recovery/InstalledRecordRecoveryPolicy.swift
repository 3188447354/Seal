import Foundation

/// 设备端一份描述文件的**只读摘要** —— 可选的身份补充输入。
///
/// 由 `DeviceInstalledAppScanner` 从 `Provision.dumpProfiles` 的产物解析出来，
/// **不落盘**、只在本轮内存里活着。离线列表恢复不依赖它：
/// 多解析一个字段就多一份在真机上崩的机会，而扫回是个「有就用、没有就算了」的功能。
///
/// ⚠️ `bundleIdentifier` 是**非可选**的：扫描器只会把解析出非空 Bundle ID 的
/// 描述文件放进来，所以「没有 Bundle ID」这一态在类型上就不存在 —— 别在消费端
/// 再写一次 `?? ""` 或可选链，那只会掩盖真正的漏筛。
struct DeviceProvisioningProfileSummary: Equatable, Sendable {
    let bundleIdentifier: String
    let teamIdentifier: String?
    let uuid: String?
    let name: String?
    let creationDate: Date?
    let expirationDate: Date?
    let binding: ProvisioningProfileBinding?

    init(
        bundleIdentifier: String,
        teamIdentifier: String?,
        uuid: String?,
        name: String?,
        creationDate: Date?,
        expirationDate: Date?,
        binding: ProvisioningProfileBinding? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.uuid = uuid
        self.name = name
        self.creationDate = creationDate
        self.expirationDate = expirationDate
        self.binding = binding
    }
}

/// 设备端扫回的结果摘要。
///
/// `stage` 的取值就是「为什么一条都没补」的答案 —— 不留这个字段，
/// 「扫回 0」和「根本没扫」在日志上分不开，而这两件事该看的下一处完全不同。
struct InstalledRecordRecoverySummary: Equatable, Sendable {
    /// 本地描述文件筛出来的候选份数。
    var candidates = 0
    /// 真正补回已安装列表的记录数。
    var recovered = 0
    /// 从设备扫描并持久化图标的记录数。
    var iconsUpdated = 0
    var recordsEnriched = 0
    var scannedProfiles: Int?
    var profilesUnresolved = 0
    /// 候选里「设备上其实没装」而跳过的份数。
    var notInstalled = 0
    /// 从独立安装事务文件中确认并结算的安装次数。
    var installAttemptsReconciled = 0
    /// `done` / `skipped-*` / `failed-*`。
    var stage = "done"
    var firstError: String?
    var samples: [String] = []

    /// 是否值得写日志：**没有候选、补回或补图标就不写**。每次启动都留一条「扫了 0 个」
    /// 只会把真实信号挤出环形缓冲（本仓已有的教训，见 R12 轮询降噪）。
    var shouldLog: Bool {
        candidates > 0 || recovered > 0 || iconsUpdated > 0
            || recordsEnriched > 0 || installAttemptsReconciled > 0 || stage.hasPrefix("failed")
    }

    var logMessage: String {
        var text = "设备端扫回已安装应用：候选 \(candidates)，补回 \(recovered)，补图标 \(iconsUpdated)，"
            + "资料更新 \(recordsEnriched)，事务结算 \(installAttemptsReconciled)，"
            + "设备上未安装 \(notInstalled)，阶段 \(stage)"
        if let scannedProfiles {
            text += "，描述文件扫描 \(scannedProfiles)，资料仍缺 \(profilesUnresolved)"
        } else if profilesUnresolved > 0 {
            text += "，描述文件未读取，资料仍缺 \(profilesUnresolved)"
        }
        if let firstError {
            text += "，首个错误 \(firstError)"
        }
        if samples.isEmpty == false {
            text += "，示例 \(samples.joined(separator: "、"))"
        }
        return text
    }
}

/// 「用户主动从已安装列表移除过」的 Bundle ID 墓碑。
///
/// ## 为什么必须有它
///
/// 扫回会把「设备上装着、记录里没有」的 Seal 签名应用补回列表；而删除记录
/// **明确不卸载设备上的应用**（删除确认文案：「删除后将从 Seal 的已安装列表中移除，
/// 不会卸载手机上的应用」）。少了墓碑，用户删一次、下次启动又回来一次，永远删不掉。
///
/// ## 为什么是文件而不是 `UserDefaults`
///
/// Seal 自签覆盖安装会丢 `UserDefaults`（本仓已有实证，见
/// `persistPendingBatchResultForSealUpdate` 的双保险注释）；墓碑一丢，
/// 被删掉的记录下次启动就自己回来了。所以落成与其它状态文件同目录的 JSON。
///
/// ## 目录只有一处出处
///
/// `defaultFileURL()` 复刻 `AppContainer` 解析 `sealDirectory` 的方式
/// （`applicationSupport + AppConfiguration.Paths.applicationSupportSubdirectory`）。
/// 这是**唯一**一处推导，两个调用点（`AppRecordRecovery` 读、`AppsViewModel.delete` 写）
/// 都走它，所以不存在「读的是一份、写的是另一份」这种漂移。
///
/// 读写都**最佳努力**，且读失败按空集：宁可按「没删过」处理（只是多一条记录），
/// 也不能按「全删过」处理 —— 那会让扫回静默失效，用户永远等不到他的应用回来。
enum DismissedInstalledRecordTombstones {
    static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(
                path: AppConfiguration.Paths.applicationSupportSubdirectory,
                directoryHint: .isDirectory
            )
            .appending(path: AppConfiguration.Paths.dismissedInstalledRecordsFile)
    }

    static func all(fileURL: URL? = nil) -> Set<String> {
        guard let url = fileURL ?? defaultFileURL(),
              let data = try? Data(contentsOf: url),
              let values = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(values.map(InstalledRecordRecoveryPolicy.normalizedBundleIdentifier))
    }

    @discardableResult
    static func insert(_ bundleIdentifiers: [String], fileURL: URL? = nil) -> Set<String> {
        var current = all(fileURL: fileURL)
        let added = bundleIdentifiers
            .map(InstalledRecordRecoveryPolicy.normalizedBundleIdentifier)
            .filter { $0.isEmpty == false }
        guard added.isEmpty == false else { return current }
        current.formUnion(added)
        guard let url = fileURL ?? defaultFileURL(),
              let data = try? JSONEncoder().encode(current.sorted()) else {
            return current
        }
        try? data.write(to: url, options: .atomic)
        return current
    }

    /// 成功安装同一 Bundle ID 后，旧的“用户已移除记录”标记不再适用。
    /// 只在设备端安装核验通过后调用，安装失败仍保留用户的删除选择。
    @discardableResult
    static func remove(_ bundleIdentifiers: [String], fileURL: URL? = nil) -> Bool {
        guard let url = fileURL ?? defaultFileURL() else { return false }
        let current = all(fileURL: url)
        let removed = Set(
            bundleIdentifiers
                .map(InstalledRecordRecoveryPolicy.normalizedBundleIdentifier)
                .filter { $0.isEmpty == false }
        )
        guard removed.isEmpty == false else { return false }
        let remaining = current.subtracting(removed)
        guard remaining != current else { return false }

        do {
            if remaining.isEmpty {
                try FileManager.default.removeItem(at: url)
            } else {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(remaining.sorted()).write(to: url, options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }
}

/// 扫回的纯逻辑：用 Seal 安装标记确定归属，再结合设备应用与描述文件补齐记录。
///
/// ## 背景（2026-09-25 用户反馈）
///
/// 「只卸载了 Seal，其他应用没卸载，重装 Seal 后它们进不了已安装列表」——
/// 记录（`Seal.sqlite`）随 Seal 一起没了，设备上的应用却还在。新版签名包的
/// 逐应用标记可证明其由 Seal 管理；Team 与描述文件只用于补全签名身份。
///
/// ## 五条纪律
///
/// 1. **不按命名格式猜来源**：逐应用标记确认 Seal 归属；Bundle ID 使用设备真实值，
///    Team 只用于确认账号归属，不参与拼 ID。
/// 2. **身份必须诚实**：重建的记录**没有本地 IPA**（文件从未存在过），所以
///    `signedIPARelativePath` / `signedIPASHA256` 留空、`signedArtifactStatus` 留 nil。
///    这些字段只表示本机真实存在的 IPA 产物；设备 profile 的授权证书集合只放在
///    `signingTargets`，不伪装成本机已签名文件或实际签名证书。
///    有可用 profile 身份时可更新描述文件；需要完整重签时仍须导入 IPA。
/// 3. **必须在已安装应用清单中出现**：描述文件可能在卸载后残留，不能只凭 profile
///    建记录。系统清单读取失败时不恢复；恢复不会据此清理已有记录。
/// 4. **Team 只确认账号归属**：设备上的描述文件包含别的工具和旧账号留下的项，
///    同 Team 或有效 profile 都不能证明 App 是 Seal 签名安装的。
/// 5. **必须排在设备端旧描述文件清理之前**（`AppMaintenanceJob` 第 1 步 vs 第 4 步）。
///    新补回的记录是那份 profile 唯一的本地引用；反过来的顺序会让第 4 步把它的
///    profile 当旧账删掉 —— 而设备上的 App 正靠那份 profile 运行，当场打不开。
///
/// 抽成纯函数是因为它的错法**不崩、不编译失败，只在真机上多造或少造记录** ——
/// 只能靠单测 + 守卫断言钉住。
enum InstalledRecordRecoveryPolicy {
    struct InstalledAppDraft: Equatable, Sendable {
        let bundleIdentifier: String
        let originalBundleIdentifier: String
        let teamIdentifier: String?
        let profileUUID: String?
        let profileName: String?
        let profileCreationDate: Date?
        let profileExpirationDate: Date?
        let profileBinding: ProvisioningProfileBinding?
        let sealManagedMarkerVersion: Int?
        let displayName: String
        let version: String
        let buildNumber: String
    }

    /// 一条待重建记录的草稿。
    struct Draft: Equatable, Sendable {
        let bundleIdentifier: String
        let originalBundleIdentifier: String
        let teamIdentifier: String
        let profileUUID: String?
        let profileName: String?
        let profileCreationDate: Date?
        let profileExpirationDate: Date?
        let displayName: String
    }

    /// Merge the local LaunchServices view with the paired InstallationProxy view.
    /// Keep local identity metadata and enrich it with the device service's profile flag.
    static func mergeInstalledApplications(
        local: [DeviceInstalledApplicationSummary]?,
        paired: [DeviceInstalledApplicationSummary]?
    ) -> [DeviceInstalledApplicationSummary]? {
        guard local != nil || paired != nil else { return nil }
        var merged: [String: DeviceInstalledApplicationSummary] = [:]
        for application in local ?? [] {
            merged[normalizedBundleIdentifier(application.bundleIdentifier)] = application
        }
        for application in paired ?? [] {
            let key = normalizedBundleIdentifier(application.bundleIdentifier)
            guard let existing = merged[key] else {
                merged[key] = application
                continue
            }
            let pairedName = application.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            merged[key] = DeviceInstalledApplicationSummary(
                bundleIdentifier: existing.bundleIdentifier,
                displayName: pairedName.isEmpty || pairedName == application.bundleIdentifier
                    ? existing.displayName
                    : application.displayName,
                shortVersion: application.shortVersion.isEmpty ? existing.shortVersion : application.shortVersion,
                buildNumber: application.buildNumber.isEmpty ? existing.buildNumber : application.buildNumber,
                profileValidated: application.profileValidated ?? existing.profileValidated,
                teamIdentifier: existing.teamIdentifier ?? application.teamIdentifier,
                sealManagedMarkerVersion: existing.sealManagedMarkerVersion ?? application.sealManagedMarkerVersion,
                signingEvidence: existing.signingEvidence ?? application.signingEvidence,
                allowsJITDebugging: application.allowsJITDebugging ?? existing.allowsJITDebugging
            )
        }
        return merged.values.sorted {
            $0.bundleIdentifier.localizedCaseInsensitiveCompare($1.bundleIdentifier) == .orderedAscending
        }
    }

    /// 本轮扫回的判据参数。
    ///
    /// ⚠️ **归一化放在 `init` 里，不靠调用方记得**：`drafts()` 是拿「设备端描述文件里的
    /// Bundle ID」去查这两张表的 —— 那个值来自 Apple，Team 段是**大写**（`ABCDE12345`），
    /// 而查询侧一律按小写比较。调用方漏归一化一次，`known` / `dismissed` 两条闸门就
    /// **一条都筛不掉**（静默多建记录），而这两条闸门恰恰是「不重复建」「不把用户删掉的
    /// 捞回来」的唯一保障。
    ///
    /// 2026-09-25 实测踩到：单测里手搓 `Context` 时传了原始值，`skipsBundleIdentifier
    /// AlreadyCoveredByARecord` / `respectsDismissedTombstones` 两条用例直接红 ——
    /// 文档写着「已归一化」，但没有任何东西**强制**它。现在由类型自己保证。
    struct Context: Equatable, Sendable {
        /// 已有记录里出现过的生效 Bundle ID（含扩展）。已覆盖的一律不再重建。
        let knownBundleIdentifiers: Set<String>
        /// 可信 Team：已添加账号的 TeamID ＋ 已有记录的 `signingTeamID`。
        let knownTeamIdentifiers: Set<String>
        /// 用户主动从已安装列表移除过的 Bundle ID。
        let dismissedBundleIdentifiers: Set<String>
        /// Seal 自己的规范 Bundle ID（`com.mjorb.seal`）。
        let sealCanonicalBundleIdentifier: String

        init(
            knownBundleIdentifiers: Set<String>,
            knownTeamIdentifiers: Set<String>,
            dismissedBundleIdentifiers: Set<String>,
            sealCanonicalBundleIdentifier: String
        ) {
            self.knownBundleIdentifiers = Set(
                knownBundleIdentifiers.map { InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0) }
            )
            self.knownTeamIdentifiers = Set(
                knownTeamIdentifiers.compactMap {
                    InstalledRecordRecoveryPolicy.normalizedTeamIdentifier($0)
                }
            )
            self.dismissedBundleIdentifiers = Set(
                dismissedBundleIdentifiers.map {
                    InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0)
                }
            )
            self.sealCanonicalBundleIdentifier = sealCanonicalBundleIdentifier
        }
    }

    /// 扫回记录的统一标识，写进 `importWarnings` —— 签名页会把 `importWarnings`
    /// 列出来，所以这是用户能看见的那一句；守卫也按它断言。
    static let recoveryWarning = AppRecord.deviceRecoveryWarning

    static func normalizedBundleIdentifier(_ value: String) -> String {
        // 「Bundle ID 怎么归一化」只有一处实现（`ProfileReclaimPolicy`），不在这里再抄一遍。
        ProfileReclaimPolicy.normalized(value)
    }

    /// Seal 自己的 ID：规范 ID，或历史上按 Team ID / `.seal.<TeamID>` 生成的自身 ID。
    ///
    /// 扫回必须排除 Seal：它的记录由 `SelfAppRegistrar` 专门管理，
    /// 扫回再造一条只会得到「两条都叫 Seal」的重复记录。
    static func isSealBundleIdentifier(
        _ bundleID: String,
        canonicalBundleIdentifier: String,
        teamIdentifier: String?
    ) -> Bool {
        let value = normalizedBundleIdentifier(bundleID)
        let canonical = normalizedBundleIdentifier(canonicalBundleIdentifier)
        guard canonical.isEmpty == false, value.isEmpty == false else { return false }
        guard value != canonical else { return true }
        guard let team = normalizedTeamIdentifier(teamIdentifier) else { return false }
        let historicalIDs = [canonical + "." + team, canonical + ".seal." + team]
        return historicalIDs.contains { value == normalizedBundleIdentifier($0) }
    }

    static func context(
        records: [AppRecord],
        accountTeamIdentifiers: Set<String>,
        dismissedBundleIdentifiers: Set<String>,
        sealCanonicalBundleIdentifier: String,
        runningSealBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> Context {
        var known: Set<String> = []
        // 自身由 SelfAppRegistrar 登记。扫描早于登记时也不能把外部改名的自身恢复成普通应用。
        if let runningSealBundleIdentifier {
            let current = normalizedBundleIdentifier(runningSealBundleIdentifier)
            if !current.isEmpty { known.insert(current) }
        }
        var teams: Set<String> = []
        for record in records {
            if let bundleID = ProfileReclaimPolicy.effectiveBundleID(
                mapped: record.mappedBundleIdentifier,
                preferred: record.preferredBundleIdentifier
            ) {
                known.insert(normalizedBundleIdentifier(bundleID))
            }
            if let team = normalizedTeamIdentifier(record.signingTeamID) {
                teams.insert(team)
            }
            // 扩展也算「已覆盖」：扩展不是独立安装的 App，单独建记录只会得到
            // 一条点开就报错的僵尸记录（`isAppInstalled` 对扩展恒为 false）。
            for extensionRecord in record.extensions {
                if let extensionID = ProfileReclaimPolicy.effectiveBundleID(
                    mapped: extensionRecord.mappedBundleIdentifier,
                    preferred: nil
                ) {
                    known.insert(normalizedBundleIdentifier(extensionID))
                }
            }
        }
        for team in accountTeamIdentifiers {
            if let normalized = normalizedTeamIdentifier(team) {
                teams.insert(normalized)
            }
        }
        return Context(
            knownBundleIdentifiers: known,
            knownTeamIdentifiers: teams,
            dismissedBundleIdentifiers: Set(
                dismissedBundleIdentifiers.map(normalizedBundleIdentifier)
            ),
            sealCanonicalBundleIdentifier: sealCanonicalBundleIdentifier
        )
    }

    /// 旧描述文件候选辅助函数；当前自动恢复使用带安装标记的应用清单，不调用此路径。
    static func drafts(
        profiles: [DeviceProvisioningProfileSummary],
        context: Context
    ) -> [Draft] {
        // 不以 `.seal`、团队后缀或其它工具的命名规则筛选。只读取非空 Bundle ID，
        // 并用描述文件 Team 确认归属。LockDown 路径同一份 profile 会落 raw + plist 两份，先去重。
        var candidates: [(profile: DeviceProvisioningProfileSummary, bundleID: String)] = []
        var seen: Set<String> = []
        for profile in profiles {
            let raw = profile.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.isEmpty == false else { continue }
            let normalized = normalizedBundleIdentifier(raw)
            guard let team = normalizedTeamIdentifier(profile.teamIdentifier),
                  context.knownTeamIdentifiers.contains(team) else { continue }
            guard seen.insert(normalized).inserted else { continue }
            candidates.append((profile, raw))
        }
        var drafts: [Draft] = []
        for (profile, bundleID) in candidates {
            let normalized = normalizedBundleIdentifier(bundleID)
            // ① 已经是记录里某个 App / 扩展的生效 Bundle ID ⇒ 不算「缺失」。
            guard context.knownBundleIdentifiers.contains(normalized) == false else { continue }
            // ② 用户主动从列表移除过的 ⇒ 尊重那次删除（见 `DismissedInstalledRecordTombstones`）。
            guard context.dismissedBundleIdentifiers.contains(normalized) == false else { continue }
            // ③ Seal 自己由 `SelfAppRegistrar` 专门管理，不参与扫回。
            guard isSealBundleIdentifier(
                bundleID,
                canonicalBundleIdentifier: context.sealCanonicalBundleIdentifier,
                teamIdentifier: profile.teamIdentifier
            ) == false else { continue }
            // ④ Team 已在本地描述文件筛选阶段与已添加账号 / 记录核对。
            guard let team = normalizedTeamIdentifier(profile.teamIdentifier) else { continue }
            // ⑤ 不从 Bundle ID 前缀猜测扩展关系；后续由设备安装查询确认哪些是独立 App。
            // ⑥ Team 后缀和历史 Seal 后缀可还原原始 ID；其它格式保留设备实际 Bundle ID。
            guard let original = originalBundleIdentifier(
                fromMapped: bundleID,
                teamIdentifier: team
            ) else { continue }

            drafts.append(Draft(
                bundleIdentifier: bundleID,
                originalBundleIdentifier: original,
                teamIdentifier: team,
                profileUUID: profile.uuid,
                profileName: profile.name,
                profileCreationDate: profile.creationDate,
                profileExpirationDate: profile.expirationDate,
                displayName: displayName(forOriginalBundleIdentifier: original)
            ))
        }
        // 稳定顺序：同一轮里「先问设备」的顺序固定，日志才可复现。
        return drafts.sorted {
            $0.bundleIdentifier.lowercased() < $1.bundleIdentifier.lowercased()
        }
    }

    /// Recover known installed packages using a Seal marker or a verified installed signer.
    /// A matching team or an authorized profile alone is insufficient to recover a package.
    static func drafts(
        installedApplications: [DeviceInstalledApplicationSummary],
        profiles: [DeviceProvisioningProfileSummary]?,
        context: Context,
        verifiedSigners: [String: InstalledCertificateEvidence] = [:]
    ) -> [InstalledAppDraft] {
        let profiles = profiles ?? []
        var seen = Set<String>()
        return installedApplications.compactMap { application in
            let bundleID = application.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = normalizedBundleIdentifier(bundleID)
            guard normalized.isEmpty == false,
                  seen.insert(normalized).inserted,
                  context.knownBundleIdentifiers.contains(normalized) == false,
                  context.dismissedBundleIdentifiers.contains(normalized) == false else {
                return nil
            }
            let verifiedSigner = verifiedSigners[normalized]
            guard application.sealManagedMarkerVersion == SealInstalledAppMarker.version || verifiedSigner != nil else {
                return nil
            }

            let applicationTeam = normalizedTeamIdentifier(verifiedSigner?.binding.teamIdentifier ?? application.teamIdentifier)
            let matchingProfiles = profiles.filter {
                profile($0, covers: bundleID)
            }
            let trustedMatchingProfiles = matchingProfiles.filter { candidate in
                guard let team = normalizedTeamIdentifier(candidate.teamIdentifier) else { return false }
                return context.knownTeamIdentifiers.contains(team) || team == applicationTeam
            }
            let mappedTeam = teamIdentifierForMappedBundle(
                bundleID,
                knownTeams: context.knownTeamIdentifiers
            )
            let exactProfiles = matchingProfiles.filter {
                normalizedBundleIdentifier($0.bundleIdentifier) == normalized
            }
            // An exact App ID profile is stronger evidence than a wildcard profile that
            // happens to cover the same installed Bundle ID.
            let profileCandidates = exactProfiles.isEmpty ? matchingProfiles : exactProfiles
            let trustedProfileCandidates = trustedMatchingProfiles.filter {
                normalizedBundleIdentifier($0.bundleIdentifier) == normalized
            }
            let identityMatchedProfiles = applicationTeam.map { team in
                profileCandidates.filter {
                    normalizedTeamIdentifier($0.teamIdentifier) == team
                }
            }
            let resolvedProfileCandidates = application.profileValidated == true
                ? (identityMatchedProfiles ?? profileCandidates)
                : (trustedProfileCandidates.isEmpty ? trustedMatchingProfiles : trustedProfileCandidates)
            let matchedProfile = resolvedProfileCandidates.count == 1 ? resolvedProfileCandidates.first : nil
            let isSeal = isSealBundleIdentifier(
                bundleID,
                canonicalBundleIdentifier: context.sealCanonicalBundleIdentifier,
                teamIdentifier: applicationTeam
            ) || matchingProfiles.contains {
                isSealBundleIdentifier(
                    bundleID,
                    canonicalBundleIdentifier: context.sealCanonicalBundleIdentifier,
                    teamIdentifier: $0.teamIdentifier
                )
            }
            guard isSeal == false else { return nil }

            // 设备清单只提供签名后的 ID。优先使用精确 App ID profile；没有精确项时，
            // 多份 wildcard profile 只有 Team 全部一致才能共享身份。资料字段按候选值共识恢复。
            let profileTeam = matchedProfile.flatMap { normalizedTeamIdentifier($0.teamIdentifier) }
                ?? consensus(resolvedProfileCandidates.map { normalizedTeamIdentifier($0.teamIdentifier) })
            let teamIdentifier = verifiedSigner?.binding.teamIdentifier ?? profileTeam ?? applicationTeam ?? mappedTeam
            let originalBundleIdentifier = Self.originalBundleIdentifier(
                fromMapped: bundleID,
                teamIdentifier: teamIdentifier
            ) ?? bundleID
            var profileMetadataCandidates = matchedProfile.map { [$0] } ?? []
            if profileMetadataCandidates.isEmpty,
               let profileTeam,
               resolvedProfileCandidates.isEmpty == false,
               resolvedProfileCandidates.allSatisfy({
                   normalizedTeamIdentifier($0.teamIdentifier) == profileTeam
               }) {
                profileMetadataCandidates = resolvedProfileCandidates
            }
            let profileUUID = consensus(profileMetadataCandidates.map(\.uuid))
            let profileName = consensus(profileMetadataCandidates.map(\.name))
            let profileCreationDate = consensus(profileMetadataCandidates.map(\.creationDate))
            let profileExpirationDate = consensus(profileMetadataCandidates.map(\.expirationDate))
            return InstalledAppDraft(
                bundleIdentifier: bundleID,
                originalBundleIdentifier: originalBundleIdentifier,
                teamIdentifier: teamIdentifier,
                profileUUID: verifiedSigner?.binding.profileUUID ?? profileUUID,
                profileName: verifiedSigner?.binding.profileName ?? profileName,
                profileCreationDate: verifiedSigner?.binding.creationDate ?? profileCreationDate,
                profileExpirationDate: verifiedSigner?.binding.expirationDate ?? profileExpirationDate,
                profileBinding: verifiedSigner?.binding ?? matchedProfile?.binding,
                sealManagedMarkerVersion: application.sealManagedMarkerVersion,
                displayName: application.displayName.isEmpty ? bundleID : application.displayName,
                version: application.shortVersion,
                buildNumber: application.buildNumber
            )
        }.sorted { $0.bundleIdentifier.localizedCaseInsensitiveCompare($1.bundleIdentifier) == .orderedAscending }
    }

    private static func consensus<Value: Equatable>(_ values: [Value?]) -> Value? {
        guard let first = values.first.flatMap({ $0 }),
              values.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    private static func profile(_ profile: DeviceProvisioningProfileSummary, covers bundleIdentifier: String) -> Bool {
        normalizedBundleIdentifier(profile.bundleIdentifier) != "*"
            && profileCoversBundle(profile.bundleIdentifier, bundleID: bundleIdentifier)
    }

    static func profileCoversBundle(_ pattern: String, bundleID: String) -> Bool {
        let pattern = normalizedBundleIdentifier(pattern)
        let target = normalizedBundleIdentifier(bundleID)
        guard !pattern.isEmpty, !target.isEmpty else { return false }
        if pattern == "*" || pattern == target { return true }
        guard pattern.hasSuffix(".*") else { return false }
        let prefix = String(pattern.dropLast())
        return target.hasPrefix(prefix) && target.count > prefix.count
    }

    static func currentAppleIDProfile(
        profiles: [DeviceProvisioningProfileSummary], bundleIdentifier: String, team: String,
        serial: String, deviceIDs: [String], now: Date
    ) -> ProvisioningProfileBinding? {
        let key = normalizedBundleIdentifier(bundleIdentifier)
        let devices = Set(deviceIDs.map { $0.lowercased() })
        guard !key.isEmpty, !team.isEmpty, !serial.isEmpty else { return nil }
        return profiles.compactMap { summary -> ProvisioningProfileBinding? in
            guard let binding = summary.binding, binding.profileUUID?.isEmpty == false,
                  normalizedBundleIdentifier(binding.bundleIdentifier) == key,
                  binding.teamIdentifier.caseInsensitiveCompare(team) == .orderedSame,
                  binding.expirationDate > now, (binding.creationDate ?? .distantPast) <= now,
                  binding.certificateSerialNumbers.map(SigningCertificateSelectionPolicy.normalizedSerialNumber).contains(serial),
                  !binding.deviceIdentifiers.isEmpty,
                  devices.isEmpty || binding.deviceIdentifiers.contains(where: { devices.contains($0.lowercased()) })
            else { return nil }
            return binding
        }.max { $0.expirationDate < $1.expirationDate }
    }

    static func profileBinding(
        from profiles: [DeviceProvisioningProfileSummary],
        bundleIdentifier: String,
        teamIdentifier: String?,
        profileUUID: String? = nil,
        certificateSerial: String? = nil,
        requiresExactIdentity: Bool = false,
        allowsSignerMatchedWildcard: Bool = false,
        hasValidatedInstalledProfile: Bool = false
    ) -> ProvisioningProfileBinding? {
        let team = normalizedTeamIdentifier(teamIdentifier)
        let serial = certificateSerial.map(SigningCertificateSelectionPolicy.normalizedSerialNumber)
        guard team != nil || profileUUID != nil || (requiresExactIdentity && serial?.isEmpty == false)
                || hasValidatedInstalledProfile else {
            return nil
        }
        let signerMatchedWildcard = allowsSignerMatchedWildcard && team != nil && serial?.isEmpty == false
        let matching = profiles.compactMap { summary -> ProvisioningProfileBinding? in
            let isFullWildcard = normalizedBundleIdentifier(summary.bundleIdentifier) == "*"
                && (profileUUID != nil || signerMatchedWildcard)
            guard (profile(summary, covers: bundleIdentifier) || isFullWildcard), let binding = summary.binding,
                  team == nil || normalizedTeamIdentifier(binding.teamIdentifier) == team else { return nil }
            if let profileUUID {
                return binding.profileUUID?.caseInsensitiveCompare(profileUUID) == .orderedSame ? binding : nil
            }
            if let serial, !serial.isEmpty,
               !binding.certificateSerialNumbers.map(SigningCertificateSelectionPolicy.normalizedSerialNumber).contains(serial) {
                return nil
            }
            return binding
        }
        let exact = matching.filter {
            normalizedBundleIdentifier($0.bundleIdentifier) == normalizedBundleIdentifier(bundleIdentifier)
        }
        let candidates = exact.isEmpty && (!requiresExactIdentity || profileUUID != nil || signerMatchedWildcard)
            ? matching : exact
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func teamIdentifierForMappedBundle(
        _ bundleIdentifier: String,
        knownTeams: Set<String>
    ) -> String? {
        let normalizedBundle = normalizedBundleIdentifier(bundleIdentifier)
        let matches = knownTeams.filter { team in
            let normalizedTeam = team.lowercased()
            return normalizedBundle.hasSuffix(".\(normalizedTeam)")
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func makeRecord(
        from draft: InstalledAppDraft,
        accountID: UUID?,
        id: UUID = UUID(),
        now: Date = Date(),
        receipt: InstalledAppRecoveryReceipt? = nil
    ) -> AppRecord {
        let signingTargets = draft.profileBinding.map {
            [SigningTargetRecord(binding: $0, signedBundleIdentifier: draft.bundleIdentifier)]
        } ?? []
        return AppRecord(
            id: id,
            originalBundleIdentifier: receipt?.originalBundleIdentifier ?? draft.originalBundleIdentifier,
            mappedBundleIdentifier: draft.bundleIdentifier,
            name: draft.displayName,
            version: draft.version,
            buildNumber: draft.buildNumber,
            size: receipt?.size ?? 0,
            iconRelativePath: nil,
            state: .installed,
            expiryDate: draft.profileExpirationDate,
            accountID: accountID,
            signingTeamID: draft.teamIdentifier,
            certificateSerialNumber: nil,
            signedDeviceIdentifier: nil,
            provisioningProfileUUID: draft.profileUUID,
            provisioningProfileName: draft.profileName,
            provisioningProfileCreationDate: draft.profileCreationDate,
            provisioningProfileExpirationDate: draft.profileExpirationDate,
            lastInstalledAt: nil,
            signingTargets: signingTargets,
            ipaRelativePath: "Apps/\(id.uuidString)/Original.ipa",
            signedIPARelativePath: nil,
            signedIPASHA256: nil,
            signedArtifactStatus: nil,
            installedAppMarkerVersion: draft.sealManagedMarkerVersion,
            preferredBundleIdentifier: draft.bundleIdentifier,
            preferredDisplayName: nil,
            needsIPAImport: true,
            isSeal: false,
            isPinned: false,
            importedAt: now,
            extensions: [],
            importWarnings: [recoveryWarning]
        )
    }

    /// Team ID establishes membership. The signing source must come from the
    /// installed marker or a matching provisioning profile.
    static func restoreSigningSource(
        on record: inout AppRecord,
        bundleIdentifier: String,
        accounts: [AppleAccountRecord],
        evidence: SealInstalledAppMarker.Evidence? = nil
    ) {
        let marker = evidence ?? SealInstalledAppMarker.evidence(for: bundleIdentifier)
        if record.effectiveSigningTeamID == nil, let team = marker?.team {
            record.signingTeamID = team
        }
        let trustedMarker = marker.flatMap { item -> SealInstalledAppMarker.Evidence? in
            if let team = item.team, record.effectiveSigningTeamID?.caseInsensitiveCompare(team) != .orderedSame {
                return nil
            }
            return item
        }
        let target = record.signingTargets.first {
            $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
        }
        let serials = Set((target?.certificateSerialNumbers ?? []).map {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
        }.filter { !$0.isEmpty })
        let serial = serials.count == 1 ? serials.first : nil
        let teamAccounts = accounts.filter { account in
            record.effectiveSigningTeamID?.caseInsensitiveCompare(account.teamID) == .orderedSame
        }
        let markedSource = trustedMarker?.source
        let provenSerial = trustedMarker?.serial.map(SigningCertificateSelectionPolicy.normalizedSerialNumber) ?? serial
        // A profile lists authorized certificates; neither its type nor a team match
        // proves which signing flow—or which account—actually installed the app.
        switch markedSource {
        case .importedCertificate:
            record.accountID = nil
            record.capabilityValidationStatus = "使用导入的描述文件"
        case .appleID:
            let matchingAccounts = teamAccounts.filter { account in
                guard let provenSerial, let accountSerial = account.certificateSerialNumber else { return false }
                return SigningCertificateSelectionPolicy.normalizedSerialNumber(accountSerial) == provenSerial
            }
            record.accountID = matchingAccounts.count == 1 ? matchingAccounts.first?.id : nil
            record.capabilityValidationStatus = "已按 Apple App ID 与描述文件校验"
        case nil:
            record.accountID = nil
            record.capabilityValidationStatus = nil
        }
        if let trustedMarker {
            if let signedAt = trustedMarker.signedAt, signedAt > (record.lastSignedAt ?? .distantPast) {
                record.lastSignedAt = signedAt
            }
            if let declaredSerial = trustedMarker.serial { record.certificateSerialNumber = declaredSerial }
        }
        if record.certificateSerialNumber == nil { record.certificateSerialNumber = serial }
    }

    /// Team 后缀 `<原始>.<team>` 和旧 Seal 格式 `<原始>.seal.<team>` 还原为原始 ID；
    /// 其它格式原样保留。
    ///
    /// 只有描述文件中可信 Team 与 ID 的末尾完全匹配时才剥离一次；其它 ID 保留设备实际值。
    static func originalBundleIdentifier(
        fromMapped mapped: String,
        teamIdentifier: String?
    ) -> String? {
        let value = mapped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty == false else { return nil }
        if let team = normalizedTeamIdentifier(teamIdentifier) {
            let suffixes = [ProfileReclaimPolicy.sealGeneratedMarker + team, "." + team]
            for suffix in suffixes where value.lowercased().hasSuffix(suffix.lowercased()) {
                let stripped = String(value.dropLast(suffix.count))
                return stripped.isEmpty ? value : stripped
            }
        }
        return value
    }

    /// 展示名。
    ///
    /// **拿不到真实应用名**：`Minimuxer.lookupApp` 只回 Bundle ID
    /// （`bridge_idevice.rs` 的 `lookup_app_rppairing` 就是
    /// `apps.contains_key(&bundle_id).then_some(bundle_id)`），而描述文件的 `Name`
    /// 是 Apple 按 `<映射后的 Bundle ID>` 生成的，同样不是应用名。
    ///
    /// ⇒ 用设备实际 Bundle ID：不会把工具自己的映射标记误当成应用名。
    static func displayName(forOriginalBundleIdentifier original: String) -> String {
        original
    }

    /// 把草稿折成最终记录。`installedOnDevice == false` 时返回 `nil`（**不建记录**）。
    static func makeRecord(
        from draft: Draft,
        installedOnDevice: Bool,
        accountID: UUID?,
        id: UUID = UUID(),
        now: Date = Date()
    ) -> AppRecord? {
        guard installedOnDevice else { return nil }
        return AppRecord(
            id: id,
            originalBundleIdentifier: draft.originalBundleIdentifier,
            // 设备上**实际**的 Bundle ID。必须填：`BundleIDPolicy.targetBundleIdentifier`
            // 对 `.installed` / `requiresLockedSigningIdentity` 会锁到 mapped，
            // 缺了它点续签会直接抛 `SEAL-BUNDLE-002`（「续签记录不完整」）。
            mappedBundleIdentifier: draft.bundleIdentifier,
            name: draft.displayName,
            // 版本 / 构建号 / 体积都拿不到（同上：lookup 只回 Bundle ID）。
            // 空串而不是编造值 —— 详情页会显示成 `v · 0 B`，不好看，
            // 但不会让人以为那个版本号是真的。
            version: "",
            buildNumber: "",
            size: 0,
            iconRelativePath: nil,
            state: .installed,
            expiryDate: draft.profileExpirationDate,
            accountID: accountID,
            signingTeamID: draft.teamIdentifier,
            // ⚠️ **证书序列号留空，即使描述文件里恰好只授权一张证书。**
            //
            // 理由不是「懒得填」，是**填了会骗人**：这个字段在本仓的含义是
            // 「**实际签名者**的序列号」，而描述文件里的 `DeveloperCertificates`
            // 是**授权列表** —— 本仓已明文区分这两件事（见
            // `ProfileReclaimPolicy` / `DeviceProfileInspector` 的相关注释）。
            //
            // 而它一旦有值，会立刻被两处破坏性链路选中：
            // ① `SigningCoordinator.appsAffectedByCertificateRotation` ⇒ 证书轮换时
            //    把这条记录排进「自动重签」，而它没有本地 IPA ⇒ 必然抛
            //    `SEAL-RECOVER-002`，事务里多一条「恢复失败」的错误日志；
            // ② `revokeKeylessCertificateAfterConfirmation` 的 `affectedInstalledApps`
            //    ⇒ 确认弹窗会告诉用户「这 N 个应用会被自动重新签名安装」，而这 N 个里
            //    有一个**永远不会成功**。那就是「弹窗承诺了做不到的事」，
            //    与本仓「破坏性操作的失败必须让用户看见」是同一条纪律的反面。
            //
            // 留空的代价很小：这条记录本来就不能续签（没有本地 IPA）。
            certificateSerialNumber: nil,
            // 设备标识符不填：描述文件里的 `ProvisionedDevices` 是「允许安装的设备集合」，
            // 不是「这台设备的 UDID」，拿它当 `signedDeviceIdentifier` 是错的。
            signedDeviceIdentifier: nil,
            provisioningProfileUUID: draft.profileUUID,
            provisioningProfileName: draft.profileName,
            provisioningProfileCreationDate: draft.profileCreationDate,
            provisioningProfileExpirationDate: draft.profileExpirationDate,
            // `lastInstalledAt` 不填：我们只知道它现在装着，不知道什么时候装的。
            lastInstalledAt: nil,
            signingTargets: [],
            // 占位路径：Swift 的 `let` 属性必须初始化，而这条记录**从来没有过**本地 IPA。
            // `AppFileStore.fileURL` 只校验「路径在 documents 内」、不校验存在性，
            // 所以这里留一个形状正确但必然不存在的路径；下游真去读时会得到明确失败
            // （`SigningCoordinator` 的 `SEAL-RECOVER-002` 就是为它准备的）。
            // ⚠️ 绝不能指向任何**真实**文件：那会让重签拿错包。
            ipaRelativePath: "Apps/\(id.uuidString)/Original.ipa",
            signedIPARelativePath: nil,
            signedIPASHA256: nil,
            signedArtifactStatus: nil,
            preferredBundleIdentifier: draft.bundleIdentifier,
            preferredDisplayName: nil,
            needsIPAImport: true,
            isSeal: false,
            isPinned: false,
            importedAt: now,
            extensions: [],
            importWarnings: [recoveryWarning]
        )
    }

    /// Team 归一化：去空白、空串视为「没有」、统一大写。
    ///
    /// ⚠️ **不是 `private`**：`Context.init` 要用它（`Context` 是嵌套类型），而单测也要
    /// 直接钉住这条规则。Team 的大小写在这条链路上是**载荷性**的 —— 设备端描述文件里是
    /// `ABCDE12345`、账号记录里可能是小写，不归一化就永远对不上（闸门静默失效）。
    /// 规则只有这一处出处，`context(...)` 与 `Context.init` 都走它。
    static func normalizedTeamIdentifier(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else { return nil }
        return trimmed.uppercased()
    }
}
