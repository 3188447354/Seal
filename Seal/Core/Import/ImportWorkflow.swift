import Foundation

/// 一次导入要提交成什么。
///
/// 默认 `.newRecord`（新建一条待签名记录）—— 这也是「同一个 IPA 导入多个副本、
/// 用不同 Bundle ID 分别签名同时安装」那条路径的形态。
/// `.replaceInstalled` 是**覆盖更新**：用新导入的 IPA 替换一条**已安装**记录，
/// 由用户在导入确认页显式选择（判据见 `ImportReplacementPolicy`）。
enum ImportCommitTarget: Equatable, Sendable {
    case newRecord
    case newCopy
    case replaceInstalled(appID: UUID)
}

actor ImportWorkflow {
    private(set) var state: ImportWorkflowState = .idle

    private let parser: IPAParserService
    private let fileStore: AppFileStore
    private let appStore: any AppStore
    private let now: @Sendable () -> Date
    private let makeID: @Sendable () -> UUID
    /// 当前**运行中**的 Seal 自身 Bundle ID。只服务一条兜底判据：
    /// 导入的 IPA 就是这个正在运行的 Seal 自己时，无论记录写成什么样都必须按
    /// 「自更新」处理（否则会新建一条 `isSeal == false` 的普通记录落到「待签名」页，
    /// 签名时又与已安装的 Seal 争同一个 Bundle ID 被 `SEAL-BUNDLE-004` 拦下）。
    private let runningSealBundleIdentifier: String?
    /// IPA 源包里的规范 Seal Bundle ID。Release 安装后实际 Bundle ID 可能带 Team 后缀，
    /// 更新器下发的源包仍可能使用此规范 ID。
    private let runningSealCanonicalBundleIdentifier: String
    private let importsSealAsNewApp: Bool
    private var retryDraft: ImportDraft?
    /// 重试时必须沿用**同一个**提交目标：用户已经确认过「覆盖更新」，
    /// 重试却悄悄变回「新建」会让两条记录争同一个签名身份。
    private var retryTarget: ImportCommitTarget = .newRecord
    private(set) var lastCleanupFailure: ImportFailure?

    init(
        parser: IPAParserService,
        fileStore: AppFileStore,
        appStore: any AppStore,
        runningSealBundleIdentifier: String? = nil,
        runningSealCanonicalBundleIdentifier: String = "com.mjorb.seal",
        importsSealAsNewApp: Bool = false,
        now: @escaping @Sendable () -> Date = Date.init,
        makeID: @escaping @Sendable () -> UUID = UUID.init
    ) {
        self.parser = parser
        self.fileStore = fileStore
        self.appStore = appStore
        self.runningSealBundleIdentifier = runningSealBundleIdentifier
        self.runningSealCanonicalBundleIdentifier = runningSealCanonicalBundleIdentifier
        self.importsSealAsNewApp = importsSealAsNewApp
        self.now = now
        self.makeID = makeID
    }

    func prepare(sourceURL: URL, isSelfUpdate: Bool = false) async {
        guard canPrepare else { return }
        await discardRetryDraft()
        if let cleanupFailure = lastCleanupFailure {
            state = .failed(cleanupFailure)
            return
        }
        state = .preparing

        var stagedIPA: StagedIPA?
        do {
            let staged = try await fileStore.stage(sourceURL: sourceURL)
            stagedIPA = staged
            try Task.checkCancellation()
            let parsed = try parser.parse(url: staged.url)
            let selfUpdateTarget: AppRecord?
            if isSelfUpdate {
                let records: [AppRecord]
                do {
                    records = try await appStore.fetchAll()
                } catch {
                    throw Self.selfUpdateIdentityFailure(
                        reason: "无法读取当前 Seal 的本机记录，已停止更新以保护 Apple ID 和本机数据。"
                    )
                }
                selfUpdateTarget = try requireSelfUpdateTarget(
                    parsed: parsed,
                    records: records
                )
            } else {
                selfUpdateTarget = nil
            }
            // 版本检查：找同 Bundle ID 的已存在记录，比较版本
            let versionCheck = try await checkVersion(
                parsed: parsed,
                selfUpdateTarget: selfUpdateTarget
            )
            let draft = ImportDraft(
                appID: makeID(),
                parsedIPA: parsed,
                stagedIPA: staged,
                versionCheck: versionCheck,
                isSelfUpdate: isSelfUpdate,
                selfUpdateTargetRecordID: selfUpdateTarget?.id
            )
            state = .awaitingConfirmation(draft)
        } catch is CancellationError {
            if let stagedIPA, let cleanupFailure = await cancelStagedIPA(stagedIPA) {
                state = .failed(cleanupFailure)
            } else {
                state = .idle
            }
        } catch {
            let importFailure = Self.importFailure(from: error)
            if let stagedIPA, let cleanupFailure = await cancelStagedIPA(stagedIPA) {
                state = .failed(cleanupFailure)
            } else {
                state = .failed(importFailure)
            }
        }
    }

    /// 版本检查：比较新 IPA 与已存在记录的版本
    /// - 高版本 → .upgrade（直接覆盖）
    /// - 同版本不同构建号 → .buildUpgrade / .buildDowngrade（按构建号比）
    /// - 同版本同构建号 → .alreadyLatest（提示已安装，用户可确认重新导入）
    /// - 低版本 → .downgrade（需二次确认）
    private func checkVersion(
        parsed: ParsedIPA,
        selfUpdateTarget: AppRecord?
    ) async throws -> VersionCheckResult {
        let prefersStandaloneSeal = selfUpdateTarget == nil && shouldImportSealAsNewApp(parsed)

        let records: [AppRecord]
        do {
            records = try await appStore.fetchAll()
        } catch {
            // 普通 IPA 可继续按新应用导入；明确的 Seal 自更新不能 fail-open。
            if selfUpdateTarget != nil {
                throw Self.selfUpdateIdentityFailure(
                    reason: "无法读取 Seal 更新目标，已停止更新以保护 Apple ID 和本机数据。"
                )
            }
            return .newApp
        }
        // 找同 Bundle ID 的已存在记录（包括 Seal 自更新）
        let existingSeal = selfUpdateTarget ?? Self.existingSealRecord(
                for: parsed,
                in: records,
                runningSealBundleIdentifier: runningSealBundleIdentifier
            )
        let existing = existingSeal ?? ImportReplacementPolicy.installedReplacementCandidate(
            for: parsed,
            in: records
        )
        guard let existing else {
            return .newApp
        }

        let oldVersion = existing.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let newVersion = (parsed.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if prefersStandaloneSeal,
           Version.compareIfValid(newVersion, oldVersion) != .orderedSame
            || Self.compareBuildNumbers(parsed.buildNumber ?? "", existing.buildNumber ?? "") != 0
            || !existing.isSeal || !existing.belongsInInstalledList {
            return .newApp
        }
        guard Version.compareIfValid(newVersion, newVersion) != nil else {
            return .unreadableVersion
        }
        // 设备恢复记录没有原 IPA，版本留空是预期状态。只要这次导入包有有效版本，
        // 就把它作为首次可确认版本，继续走已安装应用覆盖签名；不要误报成 IPA 版本无效。
        guard oldVersion.isEmpty == false else {
            return .missingInstalledVersion(newVersion: newVersion)
        }
        guard let versionComparison = Version.compareIfValid(newVersion, oldVersion) else {
            return .unreadableVersion
        }
        let comparison: Int
        switch versionComparison {
        case .orderedAscending: comparison = -1
        case .orderedDescending: comparison = 1
        case .orderedSame: comparison = 0
        }

        // 版本序列从 0.1.0 重新开始。仅对正在运行的 Seal 本身，且新 IPA 的 CI build 更高时，
        // 允许已安装的 1.x 版本迁移到 0.1.x；普通应用及 0.1.x 后续版本仍按正常升降级判定。
        if Self.isSealVersionSchemeMigration(
            parsed: parsed,
            existing: existing,
            runningSealBundleIdentifier: runningSealBundleIdentifier
        ) {
            return .upgrade(oldVersion: oldVersion, newVersion: newVersion)
        }

        if comparison > 0 {
            return .upgrade(oldVersion: oldVersion, newVersion: newVersion)
        } else if comparison < 0 {
            return .downgrade(oldVersion: oldVersion, newVersion: newVersion)
        } else {
            // 营销版本相同：比构建号
            let oldBuild = existing.buildNumber
            let newBuild = parsed.buildNumber ?? ""
            let buildComparison = Self.compareBuildNumbers(newBuild, oldBuild)
            if buildComparison > 0 {
                return .buildUpgrade(oldBuild: oldBuild, newBuild: newBuild, version: newVersion)
            } else if buildComparison < 0 {
                return .buildDowngrade(oldBuild: oldBuild, newBuild: newBuild, version: newVersion)
            }
            if existing.isSeal && existing.belongsInInstalledList {
                return .alreadyLatest(version: newVersion, installedAppID: existing.id)
            }
            guard existing.needsIPAImport == false,
                  existing.ipaRelativePath.isEmpty == false,
                  (try? await fileStore.exists(relativePath: existing.ipaRelativePath)) == true else {
                return .sameVersionRecovery(version: newVersion)
            }
            return .alreadyLatest(version: newVersion, installedAppID: existing.id)
        }
    }

    /// 允许当前运行的 Seal 从旧 1.x 版本迁移到新的 0.1.0 起始版本。
    ///
    /// 版本数字本身会把 0.1.0 判为低于 1.x；这里以更高的 CI build 号为迁移凭据，
    /// 且只接受当前运行中的 Seal，避免把普通 IPA 的降级保护变成例外。
    private static func isSealVersionSchemeMigration(
        parsed: ParsedIPA,
        existing: AppRecord,
        runningSealBundleIdentifier: String?
    ) -> Bool {
        guard existing.isSeal,
              let runningSealBundleIdentifier,
              ImportReplacementPolicy.normalizedBundleIdentifier(parsed.bundleIdentifier)
                == ImportReplacementPolicy.normalizedBundleIdentifier(runningSealBundleIdentifier),
              Version.compare(parsed.version ?? "", "0.1.0") == .orderedSame,
              Version.compare(existing.version, "1.0.0") != .orderedAscending,
              Version.compare(existing.version, "2.0.0") == .orderedAscending
        else { return false }

        return compareBuildNumbers(parsed.buildNumber ?? "", existing.buildNumber ?? "") > 0
    }

    /// 构建号比较：纯数字按数值比，否则按字符串比。返回 >0 表示 b1 > b2。
    private static func compareBuildNumbers(_ b1: String, _ b2: String) -> Int {
        if let n1 = Int(b1), let n2 = Int(b2) {
            return n1 == n2 ? 0 : (n1 > n2 ? 1 : -1)
        }
        return b1.compare(b2).rawValue
    }

    func confirm(
        preferredDraft: ImportDraft? = nil,
        target: ImportCommitTarget = .newRecord
    ) async {
        switch state {
        case .awaitingConfirmation(let draft):
            await commit(draft, target: target)
        case .failed, .idle, .completed:
            guard let preferredDraft else { return }
            await commit(preferredDraft, target: target)
        case .preparing, .committing:
            return
        }
    }

    func retry() async {
        guard case .failed = state, let draft = retryDraft else { return }
        state = .awaitingConfirmation(draft)
        await commit(draft, target: retryTarget)
    }

    func cancel() async {
        let draft: ImportDraft?
        switch state {
        case .awaitingConfirmation(let current), .committing(let current):
            draft = current
        case .failed:
            draft = retryDraft
        default:
            draft = nil
        }

        if let draft, let cleanupFailure = await cancelStagedIPA(draft.stagedIPA) {
            retryDraft = nil
            state = .failed(cleanupFailure)
            return
        }
        retryDraft = nil
        state = .idle
    }

    private var canPrepare: Bool {
        switch state {
        case .idle, .completed, .failed:
            return true
        case .preparing, .awaitingConfirmation, .committing:
            return false
        }
    }

    private func commit(_ draft: ImportDraft, target: ImportCommitTarget) async {
        state = .committing(draft)
        var fileTransaction: PreparedAppFileTransaction?
        var databaseReplacedRecords: [AppRecord] = []
        var databaseRecord: AppRecord?

        do {
            let records = try await appStore.fetchAll()
            let existingSeal = Self.existingSealRecord(
                for: draft.parsedIPA,
                in: records,
                runningSealBundleIdentifier: runningSealBundleIdentifier
            )
            let createsSealCopy = target == .newCopy && (draft.isSelfUpdate || existingSeal != nil)
            let importsStandaloneSeal = createsSealCopy
                || (target == .newRecord && !draft.isSelfUpdate && shouldImportSealAsNewApp(draft.parsedIPA))
            let resolvedExistingSeal: AppRecord?
            if importsStandaloneSeal {
                resolvedExistingSeal = nil
            } else if draft.isSelfUpdate {
                guard let expectedID = draft.selfUpdateTargetRecordID,
                      let target = try? requireSelfUpdateTarget(
                        parsed: draft.parsedIPA,
                        records: records,
                        expectedRecordID: expectedID
                      ) else {
                    throw Self.selfUpdateIdentityFailure(
                        reason: "当前 Seal 更新目标已变化或身份不一致。为避免更新后 Apple ID 和本机数据不可见，本次更新已停止。"
                    )
                }
                resolvedExistingSeal = target
            } else {
                resolvedExistingSeal = existingSeal
            }
            // 覆盖更新的目标**当场复核**：用户在导入确认页停留期间记录可能已被删除、
            // 或已不再是已安装状态。明确选择过“覆盖”的请求不能静默退化为新建，
            // 否则会制造用户未要求的同身份副本；需要用户重新选择目标或改选新建副本。
            let existing: AppRecord?
            switch target {
            case .newRecord, .newCopy:
                existing = nil
            case .replaceInstalled(let appID):
                // Seal 自更新同样经过“用户已确认覆盖”的入口，但它不能借用普通
                // 应用的 replacement policy：该 policy 刻意排除 `isSeal`，以免把
                // 自更新误当作普通应用覆盖。只接受本次解析出的当前 Seal 记录本身，
                // 其余目标仍走普通应用的严格复核，避免确认页停留期间覆盖错记录。
                if resolvedExistingSeal?.id == appID {
                    existing = nil
                    break
                }
                guard let replacement = ImportReplacementPolicy.confirmedReplacement(
                    appID: appID,
                    for: draft.parsedIPA,
                    in: records
                ) else {
                    throw ImportFailure(
                        title: "覆盖目标已变化",
                        reason: "要覆盖的已安装应用已被移除或状态已变化，因此没有导入新副本。",
                        recovery: "重新选择 IPA 后再确认覆盖目标",
                        code: "SEAL-IPA-217",
                        condition: .unexpected,
                        action: .reimportIPA,
                        retryDisposition: .manual,
                        operation: .importIPA,
                        origin: .unknown
                    )
                }
                existing = replacement
            }
            let preferenceSource = importsStandaloneSeal ? nil : Self.preferenceSource(
                for: draft.parsedIPA,
                in: records,
                excluding: existing?.id
            )
            // 文件目录键必须与记录 id 一致：`AppFileStore` 用 appID 同时决定
            // `Apps/<appID>/` 目录名与写进记录里的相对路径（`Original.ipa` / `Signed.ipa`），
            // 两者不一致时签名阶段会去一个不存在的目录取包。
            // 2026-10-09 重设计：覆盖更新创建**新记录**（新 ID），不再复用 existing.id。
            // 文件目录用新 ID，记录也用新 ID，两者一致。
            let isPendingUpdate = resolvedExistingSeal != nil || (existing?.belongsInInstalledList == true)
            let newRecordID = UUID()
            let commitAppID = isPendingUpdate ? newRecordID : (existing?.id ?? draft.appID)
            let preferredIconData: Data?
            if let path = (resolvedExistingSeal ?? existing ?? preferenceSource)?.preferredIconRelativePath {
                preferredIconData = try? await fileStore.read(relativePath: path)
            } else {
                preferredIconData = nil
            }

            var transaction = try await fileStore.prepareImportCommit(
                staged: draft.stagedIPA,
                appID: commitAppID,
                iconData: draft.parsedIPA.iconData,
                preferredIconData: preferredIconData
            )
            fileTransaction = transaction
            transaction = try await fileStore.markDatabaseCommitPending(transaction)
            fileTransaction = transaction

            // 自更新源指纹：只有导入 Seal 自身 IPA 时才算 —— 续签准入靠它判断
            // 「有没有待安装的更新源」。版本号相同时只能靠内容指纹区分
            // （`ProfileOnlyRenewalPolicy.hasPendingUpdateSource`）。
            //
            // ⚠️ 必须对 `draft.stagedIPA`（用户选的源包）做哈希：
            // `transaction.storedFiles.ipaRelativePath` 指向最终路径，而新包此时还在
            // pending 目录里、尚未落盘 —— 对最终路径哈希会算到**旧包**头上
            // （2026-10-02 CI 实测 `importingSealIPAWithSameVersionRecordsSourceFingerprint` 失败）。
            // 流式哈希，不整包进内存；失败不阻断导入（回落为纯版本比较）。
            let pendingUpdateSourceFingerprint: String?
            if let existing = resolvedExistingSeal ?? existing {
                let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
                if resolvedExistingSeal != nil, existing.installedFingerprint == nil,
                   let currentBuild, draft.parsedIPA.buildNumber == currentBuild {
                    // Legacy Seal records use the running build as a fallback.
                    pendingUpdateSourceFingerprint = nil
                } else {
                    let fingerprint = try? AppFileStore.streamingSHA256(url: draft.stagedIPA.url)
                    pendingUpdateSourceFingerprint = fingerprint == existing.installedFingerprint ? nil : fingerprint
                }
            } else {
                pendingUpdateSourceFingerprint = nil
            }

            var record = Self.makeRecord(
                draft: draft,
                files: transaction.storedFiles,
                importedAt: now(),
                replacing: existing,
                existingSeal: resolvedExistingSeal,
                preferenceSource: preferenceSource,
                pendingUpdateSourceFingerprint: pendingUpdateSourceFingerprint,
                isStandaloneSealCopy: importsStandaloneSeal,
                recordID: newRecordID
            )
            record.pendingFileTransactionID = transaction.id
            // 被替换的记录必须逐条记下来，回滚时按 id 恢复：
            // 自更新替换的是 Seal 自己的记录，覆盖更新替换的是那条已安装记录。
            databaseReplacedRecords = [resolvedExistingSeal, existing].compactMap { $0 }
            try await appStore.save(record)
            databaseRecord = record

            transaction = try await fileStore.finalizeImportCommit(transaction)
            fileTransaction = transaction

            record.pendingFileTransactionID = nil
            try await appStore.save(record)
            databaseRecord = record
            try await fileStore.completeImportCommit(transaction)
            fileTransaction = nil

            lastCleanupFailure = await cancelStagedIPA(draft.stagedIPA)
            // Replaced pending-import directories are intentionally left for the
            // orphan maintenance pass. Deleting them here would introduce a new
            // post-commit failure point after the authoritative DB/file transaction
            // has already succeeded. Recovery also refuses to resurrect a second
            // record with the same original Bundle ID.
            retryDraft = nil
            state = .completed(record)
        } catch is CancellationError {
            if let rollbackFailure = await rollbackFailedCommit(
                transaction: fileTransaction,
                databaseRecord: databaseRecord,
                replacedRecords: databaseReplacedRecords
            ) {
                retryDraft = nil
                state = .failed(rollbackFailure)
            } else {
                retryDraft = nil
                state = .awaitingConfirmation(draft)
            }
        } catch {
            let originalFailure: ImportFailure
            if fileTransaction?.phase == .databaseCommitPending, databaseRecord == nil {
                originalFailure = Self.persistenceFailure
            } else {
                originalFailure = Self.importFailure(from: error)
            }
            if let transaction = fileTransaction,
               transaction.phase == .finalized {
                // A finalized transaction is intentionally left journaled when a
                // later metadata write fails. Startup recovery can safely finish it.
                retryDraft = nil
                state = .failed(Self.finalizeRecoveryFailure(originalFailure))
                return
            }

            if let rollbackFailure = await rollbackFailedCommit(
                transaction: fileTransaction,
                databaseRecord: databaseRecord,
                replacedRecords: databaseReplacedRecords
            ) {
                retryDraft = nil
                state = .failed(rollbackFailure)
            } else {
                retryDraft = draft
                retryTarget = target
                state = .failed(originalFailure)
            }
        }
    }


    private func rollbackFailedCommit(
        transaction: PreparedAppFileTransaction?,
        databaseRecord: AppRecord?,
        replacedRecords: [AppRecord]
    ) async -> ImportFailure? {
        if let databaseRecord {
            do {
                try await restoreDatabaseAfterFailedImport(
                    newRecordID: databaseRecord.id,
                    replacedRecords: replacedRecords
                )
            } catch {
                // Keep the file transaction journal intact. Startup recovery can
                // inspect the committed database/file state instead of losing the
                // only durable marker for this interrupted operation.
                return Self.rollbackRecoveryFailure
            }
        }

        if let transaction {
            do {
                try await fileStore.abortImportCommit(transaction)
            } catch {
                return Self.rollbackRecoveryFailure
            }
        }
        return nil
    }

    private func restoreDatabaseAfterFailedImport(
        newRecordID: UUID,
        replacedRecords: [AppRecord]
    ) async throws {
        try await appStore.delete(id: newRecordID)
        for record in replacedRecords {
            try await appStore.save(record)
        }
    }

    private func discardRetryDraft() async {
        lastCleanupFailure = nil
        if let retryDraft {
            lastCleanupFailure = await cancelStagedIPA(retryDraft.stagedIPA)
        }
        retryDraft = nil
        retryTarget = .newRecord
    }

    private func cancelStagedIPA(_ stagedIPA: StagedIPA) async -> ImportFailure? {
        do {
            try await fileStore.cancel(stagedIPA)
            return nil
        } catch {
            return Self.temporaryCleanupFailure
        }
    }

    func takeCleanupFailure() -> ImportFailure? {
        defer { lastCleanupFailure = nil }
        return lastCleanupFailure
    }

    private static func makeRecord(
        draft: ImportDraft,
        files: StoredAppFiles,
        importedAt: Date,
        replacing existing: AppRecord?,
        existingSeal: AppRecord?,
        preferenceSource: AppRecord?,
        pendingUpdateSourceFingerprint: String? = nil,
        isStandaloneSealCopy: Bool = false,
        recordID: UUID = UUID()
    ) -> AppRecord {
        if let existingSeal {
            return makeSelfUpdateRecord(
                draft: draft,
                files: files,
                existingSeal: existingSeal,
                pendingUpdateSourceFingerprint: pendingUpdateSourceFingerprint,
                recordID: recordID
            )
        }

        // 覆盖更新：`existing` 是**已安装**记录 ⇒ 保留签名身份、清空旧版签名产物。
        // 这与下面「替换待签名记录」（`existing?.id ?? draft.appID` 那段）语义不同：
        // 那条路径要重置签名状态，这条路径必须**保住**它。
        if let existing, existing.belongsInInstalledList {
            return makeInstalledUpdateRecord(
                draft: draft,
                files: files,
                existing: existing,
                pendingUpdateSourceFingerprint: pendingUpdateSourceFingerprint,
                recordID: recordID
            )
        }

        let parsed = draft.parsedIPA
        let fallbackID = existing?.id ?? draft.appID
        // 导入时保留原始 Bundle ID，不继承之前签名记录的 mappedBundleIdentifier
        // 只有替换已存在的待签名记录时才保留用户设置的 preferredBundleIdentifier
        // 打开签名抽屉时才生成推荐的随机后缀 Bundle ID
        let preferredBundleIdentifier = existing?.preferredBundleIdentifier
        let preferredDisplayName = existing?.preferredDisplayName
            ?? preferenceSource?.preferredDisplayName
        let preferredIconRelativePath = existing?.preferredIconRelativePath
            ?? files.preferredIconRelativePath
        let iconRelativePath = files.iconRelativePath
            ?? existing?.iconRelativePath
        let removedExtensionBundleIdentifiers = existing?.removedExtensionBundleIdentifiers
            ?? preferenceSource?.removedExtensionBundleIdentifiers
            ?? []
        let isPinned = existing?.isPinned ?? false

        return AppRecord(
            id: fallbackID,
            originalBundleIdentifier: parsed.bundleIdentifier,
            mappedBundleIdentifier: nil,
            name: parsed.name,
            version: parsed.version,
            buildNumber: parsed.buildNumber,
            size: parsed.fileSize,
            iconRelativePath: iconRelativePath,
            state: .preflightPassed,
            expiryDate: nil,
            accountID: nil,
            certificateSerialNumber: nil,
            removedExtensionBundleIdentifiers: removedExtensionBundleIdentifiers,
            ipaRelativePath: files.ipaRelativePath,
            signedIPARelativePath: nil,
            preferredBundleIdentifier: preferredBundleIdentifier,
            preferredDisplayName: preferredDisplayName,
            preferredIconRelativePath: preferredIconRelativePath,
            isSeal: false,
            isStandaloneSealCopy: isStandaloneSealCopy,
            isPinned: isPinned,
            importedAt: importedAt,
            extensions: parsed.extensions,
            importWarnings: parsed.importWarnings
        )
    }

    /// Seal 自更新：新 IPA 作为一条**待签名**记录（`.imported`）进入待签名列表，
    /// 不再复用已安装记录。用户在待签名页签名，成功后替换旧记录。
    /// 2026-10-09 重设计：与其它 IPA 覆盖更新走同一套流程，不再特殊标记。
    private static func makeSelfUpdateRecord(
        draft: ImportDraft,
        files: StoredAppFiles,
        existingSeal: AppRecord,
        pendingUpdateSourceFingerprint: String? = nil,
        recordID: UUID = UUID()
    ) -> AppRecord {
        let parsed = draft.parsedIPA
        return AppRecord(
            id: recordID,
            // 新 ID：待签名列表里的一条独立记录
            originalBundleIdentifier: parsed.bundleIdentifier,
            mappedBundleIdentifier: existingSeal.mappedBundleIdentifier,
            name: parsed.name,
            version: parsed.version,
            buildNumber: parsed.buildNumber,
            size: parsed.fileSize,
            iconRelativePath: files.iconRelativePath ?? existingSeal.iconRelativePath,
            state: .imported,
            accountID: existingSeal.accountID,
            signingTeamID: existingSeal.signingTeamID,
            ipaRelativePath: files.ipaRelativePath,
            preferredBundleIdentifier: existingSeal.preferredBundleIdentifier
                ?? existingSeal.mappedBundleIdentifier,
            preferredDisplayName: existingSeal.preferredDisplayName,
            // 只继承明确保存的自定义图标，系统图标继续使用新包资源。
            preferredIconRelativePath: files.preferredIconRelativePath,
            pendingUpdateSourceFingerprint: pendingUpdateSourceFingerprint,
            isSeal: true,
            isPinned: true,
            importedAt: Date(),
            extensions: parsed.extensions,
            replacesInstalledAppID: existingSeal.id
        )
    }

    /// 覆盖更新：用新导入的 IPA 替换一条**已安装**记录。
    ///
    /// 与「替换待签名记录」的关键差别是**保留签名身份**：`mappedBundleIdentifier` /
    /// 账号 / 证书 / 描述文件字段全部沿用，这样 `BundleIDPolicy.targetBundleIdentifier`
    /// 算出来的目标 ID 不变 ⇒ installd 覆盖设备上同一个 App，而不是并存第二个。
    /// 同时它让 `belongsInInstalledList` 保持为真 ⇒ `AppsViewModel.runSigning` 里
    /// `forceResign: forceResign || isRenewal` 为真 ⇒ 走完整重签并**免掉免费账号 3-app 预检**
    ///（`SigningCoordinator.isInstalledRenewal`）。
    ///
    /// 🔴 必须清空 `signedIPARelativePath` / `signedIPASHA256` / `signedArtifactStatus`：
    /// 它们描述的是**旧版本**的签名产物，留着会让「复用已签名包直接安装」那条路径
    /// 把旧版本装回设备（用户会以为「更新没生效」）。
    /// 覆盖更新：新 IPA 作为一条**待签名**记录（`.imported`）进入待签名列表，
    /// 不再复用已安装记录。用户在待签名页签名，成功后替换旧记录。
    /// 2026-10-09 重设计：与 Seal 自更新走同一套流程。
    private static func makeInstalledUpdateRecord(
        draft: ImportDraft,
        files: StoredAppFiles,
        existing: AppRecord,
        pendingUpdateSourceFingerprint: String? = nil,
        recordID: UUID = UUID()
    ) -> AppRecord {
        let parsed = draft.parsedIPA
        return AppRecord(
            id: recordID,
            // 新 ID：待签名列表里的一条独立记录
            originalBundleIdentifier: existing.needsIPAImport
                ? parsed.bundleIdentifier
                : existing.originalBundleIdentifier,
            mappedBundleIdentifier: existing.mappedBundleIdentifier,
            name: parsed.name,
            version: parsed.version,
            buildNumber: parsed.buildNumber,
            size: parsed.fileSize,
            iconRelativePath: files.iconRelativePath ?? existing.iconRelativePath,
            state: .imported,
            accountID: existing.accountID,
            signingTeamID: existing.effectiveSigningTeamID,
            certificateSerialNumber: existing.certificateSerialNumber,
            capabilityValidationStatus: existing.capabilityValidationStatus,
            ipaRelativePath: files.ipaRelativePath,
            signedIPARelativePath: nil,
            signedIPASHA256: nil,
            signedArtifactStatus: nil,
            preferredBundleIdentifier: existing.preferredBundleIdentifier,
            preferredDisplayName: existing.preferredDisplayName,
            preferredIconRelativePath: files.preferredIconRelativePath,
            pendingUpdateSourceFingerprint: pendingUpdateSourceFingerprint,
            isSeal: false,
            isStandaloneSealCopy: existing.isStandaloneSealCopy,
            isPinned: existing.isPinned,
            importedAt: Date(),
            extensions: parsed.extensions,
            importWarnings: parsed.importWarnings,
            extensionProfileStrategy: existing.extensionProfileStrategy,
            replacesInstalledAppID: existing.id
        )
    }

    private func shouldImportSealAsNewApp(_ parsed: ParsedIPA) -> Bool {
        guard importsSealAsNewApp else { return false }
        let importedID = ImportReplacementPolicy.normalizedBundleIdentifier(parsed.bundleIdentifier)
        return [runningSealBundleIdentifier, runningSealCanonicalBundleIdentifier]
            .compactMap { $0 }
            .contains { ImportReplacementPolicy.normalizedBundleIdentifier($0) == importedID }
    }

    private static func existingSealRecord(
        for parsed: ParsedIPA,
        in records: [AppRecord],
        runningSealBundleIdentifier: String?
    ) -> AppRecord? {
        // ① 记录匹配（覆盖 original / mapped / preferred 三种写法）。
        if let matched = SelfAppRecordSelection.preferredExistingSealRecordForImportedIPA(
            in: records,
            importedBundleIdentifier: parsed.bundleIdentifier
        ) {
            return matched
        }
        // ② 兜底：导入包就是**当前正在运行的 Seal 自己**（Bundle ID 相同）⇒ 无论记录
        //    写成什么样都必须按自更新处理。否则会新建一条 `isSeal == false` 的普通记录
        //    落到「待签名」页，签名时又与已安装的 Seal 争同一个 Bundle ID 被拦下 ——
        //    用户看到的就是「连 Seal 自己都装不了」。
        guard let runningSealBundleIdentifier,
              ImportReplacementPolicy.normalizedBundleIdentifier(parsed.bundleIdentifier)
                == ImportReplacementPolicy.normalizedBundleIdentifier(runningSealBundleIdentifier)
        else { return nil }
        return records.first { $0.isSeal && $0.belongsInInstalledList }
            ?? records.first { $0.isSeal }
    }

    /// 应用内更新器明确发起的 Seal 更新必须绑定到当前运行中的那条 Seal 记录。
    /// IPA 即使使用规范 Bundle ID 或当前实际 Bundle ID，也不能因普通匹配失败而
    /// 被当作新应用。目标缺失、目标不再已安装、或包身份不属于当前 Seal 时一律停止。
    private func requireSelfUpdateTarget(
        parsed: ParsedIPA,
        records: [AppRecord],
        expectedRecordID: UUID? = nil
    ) throws -> AppRecord {
        guard let runningSealBundleIdentifier,
              let target = SelfAppRecordSelection.preferredExistingSealRecord(
                in: records,
                currentBundleIdentifier: runningSealBundleIdentifier
              ),
              target.belongsInInstalledList,
              expectedRecordID == nil || target.id == expectedRecordID else {
            throw Self.selfUpdateIdentityFailure(
                reason: "找不到与当前 Seal 身份对应的已安装记录。为保护 Apple ID 和本机数据，本次更新已停止。"
            )
        }

        let acceptedIdentifiers = [
            runningSealBundleIdentifier,
            runningSealCanonicalBundleIdentifier,
            target.originalBundleIdentifier,
            target.mappedBundleIdentifier,
            target.preferredBundleIdentifier
        ].compactMap { value -> String? in
            guard let value else { return nil }
            let normalized = ImportReplacementPolicy.normalizedBundleIdentifier(value)
            return normalized.isEmpty ? nil : normalized
        }
        let importedIdentifier = ImportReplacementPolicy.normalizedBundleIdentifier(
            parsed.bundleIdentifier
        )
        guard acceptedIdentifiers.contains(importedIdentifier) else {
            throw Self.selfUpdateIdentityFailure(
                reason: "更新包 Bundle ID（\(parsed.bundleIdentifier)）与当前 Seal 身份不一致。为避免安装成另一款 App 并丢失本机 Apple ID 数据，本次更新已停止。"
            )
        }
        return target
    }

    private static func selfUpdateIdentityFailure(reason: String) -> ImportFailure {
        ImportFailure(
            title: "Seal 更新身份不一致",
            reason: reason,
            recovery: "重新获取当前 Seal 的更新包后重试",
            code: "SEAL-SELF-117",
            condition: .signedArtifactInvalid,
            action: .reimportIPA,
            retryDisposition: .manual,
            operation: .importIPA,
            origin: .fileStore
        )
    }

    private static func preferenceSource(
        for parsed: ParsedIPA,
        in records: [AppRecord],
        excluding excludedID: UUID?
    ) -> AppRecord? {
        records
            .filter { record in
                record.id != excludedID
                    && record.isSeal == false
                    && record.originalBundleIdentifier == parsed.bundleIdentifier
                    && (record.lastSignedAt != nil || record.mappedBundleIdentifier != nil)
            }
            .max { lhs, rhs in
                (lhs.lastSignedAt ?? lhs.importedAt) < (rhs.lastSignedAt ?? rhs.importedAt)
            }
    }

    private static func importFailure(from error: Error) -> ImportFailure {
        if let failure = error as? ImportFailure {
            return failure
        }
        return ImportFailure(
            title: "无法导入 IPA",
            reason: "IPA 解析失败，文件结构或元数据不可读取。",
            recovery: "选择其他 IPA",
            code: "SEAL-IPA-200",
            condition: .unexpected,
            action: .reimportIPA,
            retryDisposition: .manual,
            operation: .importIPA,
            origin: .unknown
        )
    }

    private static let persistenceFailure = ImportFailure(
        title: "无法保存 IPA",
        reason: "应用记录保存失败（IPA 文件已就绪，但记录未能写入应用列表）。",
        recovery: "重新尝试导入",
        code: "SEAL-IPA-205",
        condition: .unexpected,
        action: .retry,
        retryDisposition: .manual,
        operation: .importIPA,
        origin: .unknown
    )

    private static let temporaryCleanupFailure = ImportFailure(
        title: "临时文件清理失败",
        reason: "导入产生的临时文件未能完整删除。",
        recovery: "稍后在存储维护中重试清理",
        code: "SEAL-STORAGE-003"
    )

    private static let rollbackRecoveryFailure = ImportFailure(
        title: "导入恢复未完成",
        reason: "本次导入未能完全回滚。Seal 已保留恢复记录，下次启动时会继续恢复。",
        recovery: "下次启动 Seal 会自动继续恢复，无需手动重试",
        code: "SEAL-IPA-ROLLBACK-001"
    )

    private static func finalizeRecoveryFailure(_ original: ImportFailure) -> ImportFailure {
        ImportFailure(
            title: "导入提交待恢复",
            reason: "IPA 文件已经提交，但后续状态保存未完成。Seal 已保留恢复记录，下次启动时会继续完成。",
            recovery: "下次启动 Seal 会自动继续完成，无需手动重试",
            code: original.code == "SEAL-IPA-205" ? "SEAL-IPA-213" : original.code
        )
    }
}
