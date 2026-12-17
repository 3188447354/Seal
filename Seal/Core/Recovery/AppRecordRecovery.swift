import Foundation
import UIKit

actor AppRecordRecovery {
    private let appStore: any AppStore
    private let fileStore: AppFileStore
    private let parser: IPAParserService
    /// 已添加账号的读取口。只用来把扫回的记录挂回**同 Team 的账号**；
    /// 不传（测试 / 预览）时记录照建，只是 `accountID` 留空。
    private let accountsProvider: (@Sendable () async -> [AppleAccountRecord])?
    /// 本机/设备安装清单的注入点。**默认 nil = 完全不扫** —— 见 `InstalledAppScanning`：
    /// `AppRecordRecoveryTests` 会直接调 `restoreMissingRecords()`，写死就会在 CI 的
    /// 模拟器上真的去调私有设备 API。
    private let deviceScanner: (any InstalledAppScanning)?
    private let installRecoveryJournal: InstallRecoveryJournalStore?
    private let refreshQueueStore: RefreshQueueStore?
    private let logStore: SealLogStore?

    init(
        appStore: any AppStore,
        fileStore: AppFileStore,
        parser: IPAParserService = IPAParserService(),
        accountsProvider: (@Sendable () async -> [AppleAccountRecord])? = nil,
        deviceScanner: (any InstalledAppScanning)? = nil,
        installRecoveryJournal: InstallRecoveryJournalStore? = nil,
        refreshQueueStore: RefreshQueueStore? = nil,
        logStore: SealLogStore? = nil
    ) {
        self.appStore = appStore
        self.fileStore = fileStore
        self.parser = parser
        self.accountsProvider = accountsProvider
        self.deviceScanner = deviceScanner
        self.installRecoveryJournal = installRecoveryJournal
        self.refreshQueueStore = refreshQueueStore
        self.logStore = logStore
    }

    @discardableResult
    func restoreMissingRecords(localInventoryOnly: Bool = false) async throws -> InstalledRecordRecoverySummary {
        try await recoverPendingFileTransactions()
        try await reconcileKnownRecords()

        let existing = try await appStore.fetchAll()
        let storedIPAs = try await fileStore.storedOriginalIPAs()
        for stored in storedIPAs {
            guard existing.contains(where: { $0.ipaRelativePath == stored.relativePath }) == false else {
                continue
            }
            guard let parsed = try? parser.parse(url: stored.url) else { continue }
            // Seal 由 SelfAppRegistrar 专门管理，通用恢复逻辑跳过，避免产生重复记录
            guard parsed.name != "Seal" else { continue }
            guard existing.contains(where: {
                $0.isSeal && Self.matchesSealBundleIdentifier(parsed.bundleIdentifier, record: $0)
            }) == false else {
                continue
            }
            // A leftover directory from an older replaced import must never be
            // resurrected as a second app record. Bundle identity, not the file
            // name, is the stable recovery key for third-party imports.
            guard existing.contains(where: {
                $0.isSeal == false
                    && $0.originalBundleIdentifier.caseInsensitiveCompare(
                        parsed.bundleIdentifier
                    ) == .orderedSame
            }) == false else {
                continue
            }

            let attributes = try FileManager.default.attributesOfItem(atPath: stored.url.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? parsed.fileSize
            let signedArtifact = try await recoveredSignedArtifact(appID: stored.appID)
            let record = AppRecord(
                id: stored.appID,
                originalBundleIdentifier: parsed.bundleIdentifier,
                mappedBundleIdentifier: signedArtifact?.mappedBundleIdentifier,
                name: parsed.name,
                version: parsed.version,
                buildNumber: parsed.buildNumber,
                size: size,
                iconRelativePath: nil,
                state: signedArtifact == nil ? .imported : .signed,
                expiryDate: nil,
                accountID: nil,
                ipaRelativePath: stored.relativePath,
                signedIPARelativePath: signedArtifact?.relativePath,
                signedIPASHA256: signedArtifact?.sha256,
                signedArtifactStatus: signedArtifact == nil ? nil : .awaitingVerification,
                preferredBundleIdentifier: signedArtifact?.mappedBundleIdentifier
                    ?? BundleIDPolicy.recommendedBundleIdentifier(for: parsed.bundleIdentifier),
                isPinned: false,
                importedAt: Date(),
                extensions: parsed.extensions
            )
            try await appStore.save(record)
        }

        // ── 从本机安装清单恢复（2026-09-25 新增）───────────────────────
        // 上面三步都只看得见**本地文件**；「只卸载了 Seal、其他 App 没卸载」的场景里
        // 本地文件全没了，系统 LaunchServices 仍能提供应用名、版本和图标。放在最后是
        // 为了先读完本地恢复结果，避免重建已有记录。
        return await recoverRecordsFromLocalInventory(localInventoryOnly: localInventoryOnly)
    }

    /// Recover installed apps without touching import or signed-file transactions.
    /// Device reads acquire their own service lease; local inventory stays independent.
    func restoreInstalledApps(
        localInventoryOnly: Bool = false, installationsOnly: Bool = false
    ) async -> InstalledRecordRecoverySummary {
        await recoverRecordsFromLocalInventory(
            localInventoryOnly: localInventoryOnly, installationsOnly: installationsOnly
        )
    }

    /// 从本机安装清单恢复设备上仍存在、带 Seal 逐应用标记且本地记录丢失的应用。
    /// 只新增系统当前列出的 App；卸载清理由另一条完整清单路径负责。
    private func recoverRecordsFromLocalInventory(
        localInventoryOnly: Bool,
        installationsOnly: Bool = false
    ) async -> InstalledRecordRecoverySummary {
        var summary = InstalledRecordRecoverySummary()
        let journalEntries: [InstallRecoveryJournalEntry]
        do {
            journalEntries = try await installRecoveryJournal?.entries() ?? []
        } catch {
            journalEntries = []
            summary.stage = "failed-install-journal-read"
            summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
            try? await logStore?.append(
                category: .installation,
                level: .error,
                message: "读取安装事务恢复文件失败；保留文件并继续常规应用恢复：\(summary.firstError ?? "未知错误")",
                code: "SEAL-INSTALL-707j"
            )
        }
        for entry in journalEntries where entry.phase == .appRecordCommitted {
            try? await installRecoveryJournal?.remove(attemptID: entry.attemptID)
        }
        if installationsOnly, !journalEntries.contains(where: { $0.phase == .awaitingDeviceConfirmation }) {
            return summary
        }
        let storedRecords = (try? await appStore.fetchAll()) ?? []
        // 没接线就**完全不碰设备**（测试 / 预览走这里）。`skipped-not-wired` 必须与
        // `skipped-no-candidates` 分得开 —— 前者是「没人接这根线」（配置问题），
        // 后者是「接了线、设备端确实没有可补的」（正常结论）。
        guard let deviceScanner else {
            summary.stage = "skipped-not-wired"
            return summary
        }
        // Prefer local icons and use the paired desktop service for missing images.
        let iconRecovery = if installationsOnly {
            (records: storedRecords, updatedCount: 0)
        } else {
            await recoverMissingIcons(for: storedRecords, scanner: deviceScanner)
        }
        summary.iconsUpdated = iconRecovery.updatedCount
        // LaunchServices 是本机系统清单，不依赖 Wi-Fi / LocalDevVPN。恢复只会新增已确认
        // 安装的记录，不会据此清理，因此可安全接收部分系统枚举源的结果。
        let scannedApplications: [DeviceInstalledApplicationSummary]?
        var pairedIDs = Set<String>()
        let profileSummaries: [DeviceProvisioningProfileSummary]?
        if installationsOnly {
            scannedApplications = nil
            profileSummaries = nil
        } else if localInventoryOnly {
            scannedApplications = InstalledRecordRecoveryPolicy.mergeInstalledApplications(
                local: await deviceScanner.scanLocalApplications(),
                paired: nil
            )
            profileSummaries = nil
        } else {
            async let localScan = deviceScanner.scanLocalApplications()
            async let pairedScan = deviceScanner.scanUserApplications()
            let (localApplications, pairedApplications) = await (localScan, pairedScan)
            pairedIDs = Set((pairedApplications ?? []).map {
                InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0.bundleIdentifier)
            })
            scannedApplications = InstalledRecordRecoveryPolicy.mergeInstalledApplications(
                local: localApplications,
                paired: pairedApplications
            )
            // Wait until the inventory RPC has released the device session before reading profiles.
            profileSummaries = await deviceScanner.scanProfileSummaries()
            summary.scannedProfiles = profileSummaries?.count
        }
        let inventoryAvailable = scannedApplications != nil
        let installedApplications = scannedApplications ?? []
        var records = installationsOnly ? storedRecords : ((try? await appStore.fetchAll()) ?? iconRecovery.records)
        var accounts: [AppleAccountRecord] = []
        if !installationsOnly, let accountsProvider {
            accounts = await accountsProvider()
        }
        let applicationsByBundleIdentifier = Dictionary(
            installedApplications.map {
                (InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0.bundleIdentifier), $0)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var awaitingConfirmationEntries = journalEntries.filter {
            $0.phase == .awaitingDeviceConfirmation
        }
        // Older versions discarded a marker if the same signed artifact was
        // already installed. Recover that proof from the still-protected IPA.
        for index in awaitingConfirmationEntries.indices {
            let entry = awaitingConfirmationEntries[index]
            guard entry.artifactMarker == nil,
                  let record = records.first(where: {
                      $0.id == entry.appRecordID
                          && $0.pendingSignedSnapshot?.installAttemptID == entry.attemptID
                  }),
                  let path = record.signedIPARelativePath,
                  let url = try? await fileStore.fileURL(relativePath: path),
                  let info = SignedArtifactBundleIDReader.mainInfoDictionary(at: url),
                  let marker = SealInstalledAppMarker.artifactIdentifier(in: info),
                  SealInstalledAppMarker.isArtifactDeclared(marker) else { continue }
            awaitingConfirmationEntries[index].artifactMarker = marker
            awaitingConfirmationEntries[index].canReconcileFromInventory = true
        }
        // Count attempts before any async lookups. A version/build shared by
        // different pending packages cannot identify the package that iOS installed.
        struct PendingBuild: Hashable {
            let bundle: String
            let version: String
            let build: String

            init(_ entry: InstallRecoveryJournalEntry) {
                bundle = entry.bundleIdentifier.lowercased()
                version = entry.expectedVersion
                build = entry.expectedBuildNumber
            }
        }
        let counts = awaitingConfirmationEntries.reduce(into: [PendingBuild: Int]()) {
            $0[PendingBuild($1), default: 0] += 1
        }
        func confirmation(for entry: InstallRecoveryJournalEntry) async -> DeviceInstalledApplicationSummary? {
            let bundleID = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(entry.bundleIdentifier)
            let application = applicationsByBundleIdentifier[bundleID]
            if let submitter = entry.selfOTASubmitter {
                // A globally declared UTI can be visible while the previous process is alive.
                // Read our own signed bundle even when local inventory hasn't refreshed yet.
                guard submitter != InstallRecoveryJournalEntry.processToken,
                      Bundle.main.bundleIdentifier?.caseInsensitiveCompare(entry.bundleIdentifier) == .orderedSame,
                      let identity = await SelfAppMetadata.installedIdentitySnapshot(),
                      entry.confirmsRunningSeal(identity, marker: SealInstalledAppMarker.artifactIdentifier(
                        in: Bundle.main.infoDictionary ?? [:]
                      )) else { return nil }
                return DeviceInstalledApplicationSummary(
                    bundleIdentifier: entry.bundleIdentifier, displayName: application?.displayName ?? "Seal",
                    shortVersion: identity.version, buildNumber: identity.buildNumber, profileValidated: true,
                    teamIdentifier: identity.mainTarget?.teamIdentifier, sealManagedMarkerVersion: entry.markerVersion
                )
            }
            let certificateAttempt = entry.pendingSnapshot?.otaSubmittedAt != nil
                || entry.pendingSnapshot?.pairedCertificateInstall == true
            if let marker = entry.artifactMarker, SealInstalledAppMarker.isArtifactIdentifier(marker) {
                // 系统类型注册可能滞后。快速核验只读取目标包，必须匹配本次签名生成的随机标记。
                let replacement = entry.wasInstalledBeforeAttempt && certificateAttempt
                var matchesArtifact = SealInstalledAppMarker.isArtifactDeclared(marker)
                if replacement || (!matchesArtifact && installationsOnly) {
                    if let current = await InstalledAppScanner().installedArtifactMarker(for: entry.bundleIdentifier) {
                        // A previous package can have exactly the requested version and build.
                        guard current == marker else { return nil }
                        matchesArtifact = true
                    }
                }
                if matchesArtifact {
                    // The marker is randomly generated before signing and is only declared
                    // by this artifact. It also disambiguates same-version replacements.
                    return DeviceInstalledApplicationSummary(
                        bundleIdentifier: entry.bundleIdentifier,
                        displayName: application?.displayName ?? entry.bundleIdentifier,
                        shortVersion: entry.expectedVersion, buildNumber: entry.expectedBuildNumber,
                        profileValidated: nil, teamIdentifier: entry.teamIdentifier,
                        sealManagedMarkerVersion: entry.markerVersion
                    )
                }
            }
            if certificateAttempt, counts[PendingBuild(entry)] != 1 { return nil }
            let canConfirmVersion = entry.canConfirmVersionFromInventory
                ?? !entry.wasInstalledBeforeAttempt
            guard canConfirmVersion,
                  let application, entry.matches(application) else { return nil }
            return application
        }
        var matchingJournalEntries: [(entry: InstallRecoveryJournalEntry, application: DeviceInstalledApplicationSummary)] = []
        for entry in awaitingConfirmationEntries {
            if let application = await confirmation(for: entry) {
                matchingJournalEntries.append((entry: entry, application: application))
            }
        }
        let confirmedJournalEntries = matchingJournalEntries.map(\.entry).filter(\.canReconcileFromInventory)
        // 只有系统清单能证明同一 Bundle ID、版本、构建及 Seal 标记都匹配时，
        // 才解除用户此前删除记录的墓碑。查不到或身份不符时保留事务，等待下一次扫描。
        for entry in confirmedJournalEntries {
            _ = DismissedInstalledRecordTombstones.remove(entry.relatedBundleIdentifiers)
        }

        for (entry, application) in matchingJournalEntries {
            let targetIndex = records.firstIndex(where: { $0.id == entry.appRecordID })
            let replacementFallbackIndex = targetIndex == nil
                ? entry.replacesInstalledRecordID.flatMap { replacedID in
                    records.firstIndex(where: { $0.id == replacedID })
                }
                : nil
            let recoveredRecordIndex = targetIndex == nil && replacementFallbackIndex == nil
                ? records.firstIndex(where: { record in
                    let recordBundleIdentifier = record.mappedBundleIdentifier
                        ?? record.preferredBundleIdentifier
                        ?? record.originalBundleIdentifier
                    return record.isSeal == false
                        && record.state == .installed
                        && record.version == entry.expectedVersion
                        && record.buildNumber == entry.expectedBuildNumber
                        && record.installedAppMarkerVersion == entry.markerVersion
                        && record.importWarnings.contains(AppRecord.deviceRecoveryWarning)
                        && InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(recordBundleIdentifier)
                            == InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(entry.bundleIdentifier)
                })
                : nil
            guard let index = targetIndex ?? replacementFallbackIndex ?? recoveredRecordIndex else { continue }
            var record = records[index]
            if targetIndex == nil, let snapshot = entry.pendingSnapshot {
                record.pendingSignedSnapshot = snapshot
                record.pendingSignedSnapshot?.installAttemptID = entry.attemptID
                record.pendingSignedSnapshot?.wasInstalledBeforeAttempt = entry.wasInstalledBeforeAttempt
            }
            if record.signedArtifactStatus == .installFailed,
               let marker = entry.artifactMarker, SealInstalledAppMarker.isArtifactDeclared(marker),
               let path = record.signedIPARelativePath,
               let url = try? await fileStore.fileURL(relativePath: path),
               let info = SignedArtifactBundleIDReader.mainInfoDictionary(at: url),
               SealInstalledAppMarker.artifactIdentifier(in: info) == marker,
               let snapshot = entry.pendingSnapshot {
                record.pendingSignedSnapshot = snapshot
                record.pendingSignedSnapshot?.installAttemptID = entry.attemptID
            }
            let isCurrentAttempt = record.pendingSignedSnapshot?.installAttemptID == entry.attemptID
            let alreadyCommitted = record.pendingSignedSnapshot?.installAttemptID == nil
                && record.state == .installed
                && record.signedArtifactStatus == .installed
                && record.version == entry.expectedVersion
                && record.buildNumber == entry.expectedBuildNumber
                && record.installedAppMarkerVersion == entry.markerVersion
            let alreadyRecovered = recoveredRecordIndex == index
            if alreadyRecovered {
                do {
                    try await installRecoveryJournal?.markAppRecordCommitted(
                        attemptID: entry.attemptID
                    )
                    try await installRecoveryJournal?.remove(attemptID: entry.attemptID)
                    summary.installAttemptsReconciled += 1
                } catch {
                    summary.stage = "failed-install-journal-settlement"
                    summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
                }
                continue
            }
            if !entry.canReconcileFromInventory || !isCurrentAttempt {
                if alreadyCommitted {
                    do {
                        try await PendingBatchResultStore.shared.settleInstallation(
                            appID: entry.appRecordID, attemptID: entry.attemptID, to: .completed
                        )
                        try await refreshQueueStore?.settleInstallation(
                            appID: entry.appRecordID, attemptID: entry.attemptID, state: .completed
                        )
                        try await installRecoveryJournal?.markAppRecordCommitted(
                            attemptID: entry.attemptID
                        )
                        try await installRecoveryJournal?.remove(attemptID: entry.attemptID)
                        summary.installAttemptsReconciled += 1
                        await recordConfirmedSelfOTA(entry, record: record)
                    } catch {
                        summary.stage = "failed-install-journal-settlement"
                        summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
                    }
                }
                continue
            }
            SignedArtifactSnapshot.advanceInstalled(
                of: &record,
                bundleIdentifier: entry.bundleIdentifier,
                expiryDate: entry.expiryDate
            )
            record.state = .installed
            record.signedArtifactStatus = .installed
            record.version = application.shortVersion
            record.buildNumber = application.buildNumber
            record.installedAppMarkerVersion = entry.markerVersion
            record.signingTeamID = application.teamIdentifier ?? entry.teamIdentifier ?? record.signingTeamID
            record.lastInstallFailureCode = nil
            record.lastInstallFailureReason = nil
            record.hasPendingSelfUpdateSource = false
            if let pending = record.pendingUpdateSourceFingerprint {
                record.installedFingerprint = pending
            }
            record.pendingUpdateSourceFingerprint = nil
            record.lastInstalledAt = Date()
            do {
                if let replacedID = record.replacesInstalledAppID {
                    record.replacesInstalledAppID = nil
                    try await appStore.commitInstalledReplacement(record, replacing: replacedID)
                } else {
                    try await appStore.save(record)
                }
                await InstalledAppRecoveryReceipt.preserveInstalled(record, fileStore: fileStore)
                if let refreshedRecords = try? await appStore.fetchAll() {
                    records = refreshedRecords
                } else {
                    records[index] = record
                }
                try await PendingBatchResultStore.shared.settleInstallation(
                    appID: entry.appRecordID, attemptID: entry.attemptID, to: .completed
                )
                try await refreshQueueStore?.settleInstallation(
                    appID: entry.appRecordID, attemptID: entry.attemptID, state: .completed
                )
                try await installRecoveryJournal?.markAppRecordCommitted(attemptID: entry.attemptID)
                try await installRecoveryJournal?.remove(attemptID: entry.attemptID)
                summary.installAttemptsReconciled += 1
                await recordConfirmedSelfOTA(entry, record: record)
                await SealLocalOTAInstaller.shared.confirmInstalled(bundleID: entry.bundleIdentifier)
            } catch {
                summary.stage = "failed-install-journal-settlement"
                summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
                try? await logStore?.append(
                    category: .installation,
                    level: .error,
                    message: "设备已确认安装，但应用记录或事务结算未能保存；下次恢复会重试：\(entry.bundleIdentifier)，\(summary.firstError ?? "未知错误")",
                    code: "SEAL-INSTALL-707j"
                )
            }
        }
        // The fast OTA check deliberately skipped the inventory. No marker yet
        // is a completed check with no changes, not a failed inventory scan.
        if installationsOnly { return summary }
        if !inventoryAvailable {
            if summary.installAttemptsReconciled == 0 && !summary.stage.hasPrefix("failed") {
                summary.stage = localInventoryOnly
                    ? "skipped-local-inventory-unavailable" : "skipped-app-list-unavailable"
            }
            return summary
        }
        let importedCertificates = (try? ImportedSigningCertificate.loadAll()) ?? []
        var knownSerialsByTeam: [String: Set<String>] = [:]
        for certificate in importedCertificates {
            let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serial)
            if !serial.isEmpty { knownSerialsByTeam[certificate.team.uppercased(), default: []].insert(serial) }
        }
        for account in accounts {
            guard let rawSerial = account.certificateSerialNumber else { continue }
            let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(rawSerial)
            if !serial.isEmpty { knownSerialsByTeam[account.teamID.uppercased(), default: []].insert(serial) }
        }
        let establishedBundleIDs = Set(records.compactMap { record -> String? in
            guard record.belongsInInstalledList,
                  record.accountID != nil || record.usesImportedSigningCertificate,
                  !record.needsIPAImport,
                  record.provisioningProfileUUID != nil, record.provisioningProfileExpirationDate != nil else { return nil }
            return InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                record.mappedBundleIdentifier ?? record.originalBundleIdentifier
            )
        })
        let managedBundleIDs = Set(installedApplications.compactMap { application -> String? in
            guard application.sealManagedMarkerVersion != nil || application.signingEvidence != nil else { return nil }
            return InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
        })
        let signerCandidates = Set(installedApplications.compactMap { application -> String? in
            let bundleID = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
            guard !establishedBundleIDs.contains(bundleID) else { return nil }
            guard managedBundleIDs.contains(bundleID) || (!knownSerialsByTeam.isEmpty
                && application.teamIdentifier.map({ knownSerialsByTeam[$0.uppercased()] != nil }) != false) else { return nil }
            return application.bundleIdentifier
        })
        let verifiedSigners = await deviceScanner.scanInstalledCertificateEvidence(
            for: signerCandidates, knownSerialsByTeam: knownSerialsByTeam, managedBundleIDs: managedBundleIDs
        )

        // A profile-only renewal leaves the original embedded.mobileprovision unchanged.
        // Only reconcile recovered records, never a local signing transaction.
        func reconcileRecoveredProfile(_ app: DeviceInstalledApplicationSummary, record: inout AppRecord) {
            guard record.needsIPAImport, !record.isSeal, !record.usesImportedSigningCertificate,
                  record.pendingSignedSnapshot == nil,
                  let marker = app.signingEvidence ?? SealInstalledAppMarker.evidence(for: app.bundleIdentifier),
                  marker.source == .appleID,
                  let serial = marker.serial, let team = marker.team ?? app.teamIdentifier,
                  !team.isEmpty, !serial.isEmpty,
                  app.teamIdentifier.map({ $0.caseInsensitiveCompare(team) == .orderedSame }) ?? true,
                  let recordTeam = record.effectiveSigningTeamID,
                  recordTeam.caseInsensitiveCompare(team) == .orderedSame else { return }
            let key = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(app.bundleIdentifier)
            let signer = verifiedSigners[key]
            let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
            guard !normalizedSerial.isEmpty, normalizedSerial != "0",
                  [signer?.serial, record.certificateSerialNumber].compactMap({ $0 }).allSatisfy({
                      SigningCertificateSelectionPolicy.normalizedSerialNumber($0) == normalizedSerial
                  }) else { return }
            let current = record.provisioningProfileExpirationDate ?? record.expiryDate
            guard let binding = InstalledRecordRecoveryPolicy.currentAppleIDProfile(
                profiles: profileSummaries ?? [], bundleIdentifier: app.bundleIdentifier, team: team,
                serial: normalizedSerial, deviceIDs: record.signedDeviceIdentifier.map { [$0] }
                    ?? signer?.binding.deviceIdentifiers ?? [], now: Date()
            ) else {
                if let current, current <= Date(), record.entitlementValidationStatus != "已核对设备描述文件" {
                    record.entitlementValidationStatus = "待核对设备描述文件"
                }
                return
            }
            guard binding.expirationDate >= (current ?? .distantPast) else { return }
            let priorUUID = record.provisioningProfileUUID ?? signer?.binding.profileUUID
            var matchedMain = false
            record.signingTargets = record.signingTargets.map { target in
                let main = target.bundleIdentifier.caseInsensitiveCompare(app.bundleIdentifier) == .orderedSame
                guard main || (priorUUID != nil && target.profileUUID == priorUUID &&
                    target.teamIdentifier.caseInsensitiveCompare(team) == .orderedSame) else { return target }
                if main { matchedMain = true }
                return SigningTargetRecord(binding: binding, signedBundleIdentifier: target.bundleIdentifier,
                    provisionsAllDevices: target.provisionsAllDevices, applicationIdentifier: target.applicationIdentifier,
                    signedPermissions: target.signedPermissions)
            }
            if !matchedMain {
                record.signingTargets.append(SigningTargetRecord(binding: binding, signedBundleIdentifier: app.bundleIdentifier))
            }
            record.provisioningProfileUUID = binding.profileUUID
            record.provisioningProfileName = binding.profileName
            record.provisioningProfileCreationDate = binding.creationDate
            record.provisioningProfileExpirationDate = binding.expirationDate
            record.expiryDate = binding.expirationDate
            record.entitlementValidationStatus = "已核对设备描述文件"
        }

        func restoreVerifiedSigner(
            _ signer: InstalledCertificateEvidence,
            hasNewerSignedMarker: Bool,
            on record: inout AppRecord
        ) {
            let binding = signer.binding
            let team = binding.teamIdentifier
            let matchesCertificate = importedCertificates.contains {
                $0.team.caseInsensitiveCompare(team) == .orderedSame
                    && SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serial) == signer.serial
            }
            let matchingAccounts = accounts.filter {
                $0.teamID.caseInsensitiveCompare(team) == .orderedSame
                    && $0.certificateSerialNumber.map(SigningCertificateSelectionPolicy.normalizedSerialNumber) == signer.serial
            }
            let keepRecovered = record.needsIPAImport && record.entitlementValidationStatus == "已核对设备描述文件"
                && record.effectiveSigningTeamID?.caseInsensitiveCompare(team) == .orderedSame
                && SigningCertificateSelectionPolicy.normalizedSerialNumber(record.certificateSerialNumber ?? "")
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(signer.serial)
                && (record.provisioningProfileExpirationDate ?? .distantPast) >= binding.expirationDate
            if hasNewerSignedMarker || !keepRecovered && !ProfileOnlyRenewalRecordUpdater.retainsVerifiedRenewal(
                record,
                overEmbeddedProfileExpiringAt: binding.expirationDate,
                signerSerialNumber: signer.serial,
                teamID: team
            ) {
                if record.entitlementValidationStatus == "已核对设备描述文件" {
                    record.entitlementValidationStatus = nil
                }
                record.provisioningProfileUUID = binding.profileUUID
                record.provisioningProfileName = binding.profileName
                record.provisioningProfileCreationDate = binding.creationDate
                record.provisioningProfileExpirationDate = binding.expirationDate
                record.expiryDate = binding.expirationDate
            }
            record.signingTeamID = team
            record.certificateSerialNumber = signer.serial
            record.signedArtifactStatus = .installed
            guard record.capabilityValidationStatus == nil else { return }
            if matchesCertificate {
                record.accountID = nil
                record.capabilityValidationStatus = "使用导入的描述文件"
            } else if matchingAccounts.count == 1 {
                record.accountID = matchingAccounts.first?.id
                record.capabilityValidationStatus = "已按 Apple App ID 与描述文件校验"
            }
        }

        func restoreMarkedCertificateProfile(
            _ evidence: SealInstalledAppMarker.Evidence?, on record: inout AppRecord
        ) {
            guard record.pendingSignedSnapshot == nil, let evidence,
                  evidence.source == .importedCertificate, let profile = evidence.installedProfile,
                  let team = evidence.team, let actualTeam = record.effectiveSigningTeamID,
                  team.caseInsensitiveCompare(actualTeam) == .orderedSame,
                  let serial = evidence.serial, !serial.isEmpty,
                  SigningCertificateSelectionPolicy.normalizedSerialNumber(serial) ==
                    SigningCertificateSelectionPolicy.normalizedSerialNumber(record.certificateSerialNumber ?? ""),
                  record.provisioningProfileUUID == nil
                    || record.provisioningProfileUUID?.caseInsensitiveCompare(profile.uuid) == .orderedSame else { return }
            record.provisioningProfileUUID = record.provisioningProfileUUID ?? profile.uuid
            record.provisioningProfileExpirationDate = record.provisioningProfileExpirationDate ?? profile.expirationDate
            record.expiryDate = record.expiryDate ?? profile.expirationDate
        }

        var installationReceipts: [String: InstalledAppRecoveryReceipt] = [:]
        for application in installedApplications {
            let key = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
            let signer = verifiedSigners[key]
            guard application.sealManagedMarkerVersion != nil || signer != nil,
                  let receipt = InstalledAppRecoveryReceipt.read(for: key) else { continue }
            let verifiedTeam = signer?.binding.teamIdentifier ?? application.teamIdentifier ?? application.signingEvidence?.team
                ?? profileSummaries.flatMap {
                    InstalledRecordRecoveryPolicy.profileBinding(
                        from: $0, bundleIdentifier: application.bundleIdentifier, teamIdentifier: nil
                    )?.teamIdentifier
                }
            if receipt.matches(application, team: verifiedTeam, signer: signer) {
                installationReceipts[key] = receipt
            }
        }
        // 本机清单读取以后还要等图标和签名资料。期间确认的卸载不能被旧清单恢复。
        let recentRemovals = await RecentUninstalls.shared.identifiers()
        let dismissedBundleIDs = DismissedInstalledRecordTombstones.all()
            .union(recentRemovals.subtracting(pairedIDs))
        for application in installedApplications {
            let bundleID = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
            guard !dismissedBundleIDs.contains(bundleID),
                  let restored = await reattachCertificateInstallation(
                    application, receipt: installationReceipts[bundleID], records: records
                  ) else { continue }
            records.removeAll { $0.id == restored.record.id || $0.id == restored.replacedID }
            records.append(restored.record)
            summary.recordsEnriched += 1
        }
        for index in records.indices {
            let record = records[index]
            guard record.isSeal == false, record.state == .installed else { continue }
            let bundleIdentifier = record.mappedBundleIdentifier
                ?? record.preferredBundleIdentifier
                ?? record.originalBundleIdentifier
            let normalizedBundleIdentifier = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                bundleIdentifier
            )
            guard let application = applicationsByBundleIdentifier[normalizedBundleIdentifier] else { continue }
            let hasOriginalIPA = (try? await fileStore.exists(relativePath: record.ipaRelativePath)) == true
            let isRecoveredRecord = record.importWarnings.contains(AppRecord.deviceRecoveryWarning)
            let needsProfileRecovery = record.provisioningProfileUUID == nil
                || record.provisioningProfileExpirationDate == nil || record.expiryDate == nil
            guard isRecoveredRecord || record.needsIPAImport || !hasOriginalIPA || needsProfileRecovery else {
                // Seed records from older Seal versions while their verified installation and local icon still exist.
                if record.usesImportedSigningCertificate,
                   installationReceipts[normalizedBundleIdentifier] == nil,
                   !application.shortVersion.isEmpty, application.shortVersion == record.version,
                   !application.buildNumber.isEmpty, application.buildNumber == record.buildNumber,
                   let team = application.teamIdentifier ?? application.signingEvidence?.team,
                   team.caseInsensitiveCompare(record.effectiveSigningTeamID ?? "") == .orderedSame,
                   let serial = application.signingEvidence?.serial,
                   SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(record.certificateSerialNumber ?? "") {
                    await InstalledAppRecoveryReceipt.preserveInstalled(record, fileStore: fileStore)
                }
                continue
            }

            var enriched = record
            if hasOriginalIPA {
                enriched.needsIPAImport = false
                enriched.importWarnings.removeAll { $0 == AppRecord.deviceRecoveryWarning }
            } else {
                enriched.needsIPAImport = true
                if isRecoveredRecord == false {
                    enriched.importWarnings.append(AppRecord.deviceRecoveryWarning)
                }
            }
            let displayName = application.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let recordNameIsBundleIdentifier = [bundleIdentifier, record.originalBundleIdentifier]
                .contains(where: { record.name.caseInsensitiveCompare($0) == .orderedSame })
            if displayName.isEmpty == false,
               (record.name.isEmpty || recordNameIsBundleIdentifier) {
                enriched.name = displayName
            }
            if application.shortVersion.isEmpty == false {
                enriched.version = application.shortVersion
            }
            if application.buildNumber.isEmpty == false {
                enriched.buildNumber = application.buildNumber
            }
            if let teamIdentifier = application.teamIdentifier {
                enriched.signingTeamID = teamIdentifier
            }
            if let markerVersion = application.sealManagedMarkerVersion {
                enriched.installedAppMarkerVersion = markerVersion
            }
            // Committed local signing/installation evidence is stronger than a recovery scan.
            let hasNewerSignedMarker = (application.signingEvidence?.signedAt ?? .distantPast)
                > (enriched.lastSignedAt ?? .distantPast)
            if (isRecoveredRecord || !hasOriginalIPA),
               (enriched.signedDeviceIdentifier == nil && enriched.lastInstalledAt == nil) || hasNewerSignedMarker {
                InstalledRecordRecoveryPolicy.restoreSigningSource(
                    on: &enriched, bundleIdentifier: bundleIdentifier, accounts: accounts,
                    evidence: application.signingEvidence
                )
            }
            if enriched.pendingSignedSnapshot == nil,
               let receipt = installationReceipts[normalizedBundleIdentifier] {
                receipt.restoring(&enriched)
            }
            if let signer = verifiedSigners[normalizedBundleIdentifier], enriched.pendingSignedSnapshot == nil,
               (installationReceipts[normalizedBundleIdentifier] == nil
                || application.signingEvidence?.source == .importedCertificate),
               !dismissedBundleIDs.contains(normalizedBundleIdentifier) {
                restoreVerifiedSigner(signer, hasNewerSignedMarker: hasNewerSignedMarker, on: &enriched)
            }
            if needsProfileRecovery, enriched.pendingSignedSnapshot == nil,
               let mainTarget = enriched.signingTargets.first(where: {
                   $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
               }), enriched.provisioningProfileUUID == nil
                    || enriched.provisioningProfileUUID?.caseInsensitiveCompare(mainTarget.profileUUID ?? "") == .orderedSame {
                enriched.provisioningProfileUUID = enriched.provisioningProfileUUID ?? mainTarget.profileUUID
                enriched.provisioningProfileName = enriched.provisioningProfileName ?? mainTarget.profileName
                enriched.provisioningProfileCreationDate = enriched.provisioningProfileCreationDate ?? mainTarget.profileCreationDate
                enriched.provisioningProfileExpirationDate = enriched.provisioningProfileExpirationDate ?? mainTarget.profileExpirationDate
                enriched.expiryDate = enriched.expiryDate ?? mainTarget.profileExpirationDate
            }
            if needsProfileRecovery, enriched.pendingSignedSnapshot == nil,
               let profileSummaries,
               let binding = InstalledRecordRecoveryPolicy.profileBinding(
                   from: profileSummaries,
                   bundleIdentifier: bundleIdentifier,
                   teamIdentifier: application.teamIdentifier ?? application.signingEvidence?.team ?? enriched.effectiveSigningTeamID,
                   profileUUID: application.signingEvidence?.installedProfile?.uuid ?? enriched.provisioningProfileUUID,
                   certificateSerial: application.signingEvidence?.serial ?? enriched.certificateSerialNumber,
                   requiresExactIdentity: true,
                   allowsSignerMatchedWildcard: application.signingEvidence?.source == .importedCertificate
                       && application.signingEvidence?.serial != nil,
                   hasValidatedInstalledProfile: application.profileValidated == true
                       && application.sealManagedMarkerVersion != nil
               ) {
                if enriched.signingTargets.isEmpty {
                    enriched.signingTargets = [
                        SigningTargetRecord(binding: binding, signedBundleIdentifier: bundleIdentifier)
                    ]
                }
                enriched.signingTeamID = binding.teamIdentifier
                enriched.provisioningProfileUUID = binding.profileUUID
                enriched.provisioningProfileName = binding.profileName
                enriched.provisioningProfileCreationDate = binding.creationDate
                enriched.provisioningProfileExpirationDate = binding.expirationDate
                enriched.expiryDate = binding.expirationDate
            }
            restoreMarkedCertificateProfile(application.signingEvidence, on: &enriched)
            reconcileRecoveredProfile(application, record: &enriched)
            if enriched.provisioningProfileUUID == nil
                || (enriched.provisioningProfileExpirationDate == nil && enriched.expiryDate == nil) {
                summary.profilesUnresolved += 1
            }
            guard enriched != record else { continue }
            if (try? await appStore.saveReconciled(enriched, ifCurrent: record)) == true {
                records[index] = enriched
                summary.recordsEnriched += 1
            }
        }
        let context = InstalledRecordRecoveryPolicy.context(
            records: records.filter { $0.belongsInInstalledList || $0.pendingSignedSnapshot?.installAttemptID != nil },
            accountTeamIdentifiers: Set(accounts.map(\.teamID) + importedCertificates.map(\.team)),
            dismissedBundleIdentifiers: dismissedBundleIDs,
            sealCanonicalBundleIdentifier: BundleIDPolicy.canonicalSealBundleIdentifier()
        )
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: installedApplications,
            profiles: profileSummaries,
            context: context,
            verifiedSigners: verifiedSigners
        )
        summary.candidates = drafts.count
        summary.samples = drafts.prefix(3).map(\.bundleIdentifier)
        let installedBundleIdentifiers = Set(installedApplications.map {
            InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0.bundleIdentifier)
        })
        var recordsNeedingIcons: [AppRecord] = []
        for record in records where record.isSeal == false && record.belongsInInstalledList {
            let bundleIdentifier = record.mappedBundleIdentifier
                ?? record.preferredBundleIdentifier
                ?? record.originalBundleIdentifier
            let normalizedBundleIdentifier = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                bundleIdentifier
            )
            guard installedBundleIdentifiers.contains(normalizedBundleIdentifier) else { continue }

            var hasReadableIcon = false
            for iconPath in AppIconDataResolver.iconRelativePaths(for: record) {
                if let data = try? await fileStore.read(relativePath: iconPath), UIImage(data: data) != nil {
                    hasReadableIcon = true
                    break
                }
            }
            if hasReadableIcon == false {
                recordsNeedingIcons.append(record)
            }
        }

        let candidateBundleIdentifiers = Set(drafts.map {
            InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0.bundleIdentifier)
        } + recordsNeedingIcons.map { record in
            InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                record.mappedBundleIdentifier
                    ?? record.preferredBundleIdentifier
                    ?? record.originalBundleIdentifier
            )
        })
        // 没有新记录，也没有缺失图标的已安装记录时，不再重复读取图标。
        guard candidateBundleIdentifiers.isEmpty == false else {
            if summary.stage.hasPrefix("failed") == false,
               summary.recordsEnriched == 0, summary.iconsUpdated == 0,
               summary.installAttemptsReconciled == 0 {
                summary.stage = "skipped-no-candidates"
            }
            return summary
        }
        let savedIconData = installationReceipts.compactMapValues(\.icon)
        let systemIconData = await deviceScanner.scanIconData(
            for: candidateBundleIdentifiers.subtracting(savedIconData.keys)
        )
        let iconDataByBundleIdentifier = savedIconData.merging(systemIconData) { saved, _ in saved }
        for var record in recordsNeedingIcons {
            let bundleIdentifier = record.mappedBundleIdentifier
                ?? record.preferredBundleIdentifier
                ?? record.originalBundleIdentifier
            let normalizedBundleIdentifier = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                bundleIdentifier
            )
            guard let iconData = iconDataByBundleIdentifier[normalizedBundleIdentifier],
                  let iconPath = try? await fileStore.storeIcon(data: iconData, appID: record.id) else {
                continue
            }
            let original = record
            record.iconRelativePath = iconPath
            do {
                guard try await appStore.saveReconciled(record, ifCurrent: original) else { continue }
                summary.iconsUpdated += 1
                await InstalledAppRecoveryReceipt.preserveInstalled(record, fileStore: fileStore)
            } catch {
                continue
            }
        }
        let removedDuringIconScan = await RecentUninstalls.shared.identifiers()
        let newlyRemoved = removedDuringIconScan.subtracting(recentRemovals)
        for draft in drafts {
            let recordID = UUID()
            let normalizedBundleID = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(draft.bundleIdentifier)
            guard !newlyRemoved.contains(normalizedBundleID) else { continue }
            let receipt = installationReceipts[normalizedBundleID]
            var record = InstalledRecordRecoveryPolicy.makeRecord(from: draft, accountID: nil, id: recordID, receipt: receipt)
            InstalledRecordRecoveryPolicy.restoreSigningSource(
                on: &record, bundleIdentifier: draft.bundleIdentifier, accounts: accounts,
                evidence: applicationsByBundleIdentifier[normalizedBundleID]?.signingEvidence
            )
            receipt?.restoring(&record)
            if let signer = verifiedSigners[normalizedBundleID], receipt == nil {
                restoreVerifiedSigner(signer, hasNewerSignedMarker: false, on: &record)
            }
            restoreMarkedCertificateProfile(applicationsByBundleIdentifier[normalizedBundleID]?.signingEvidence, on: &record)
            if let application = applicationsByBundleIdentifier[normalizedBundleID] {
                reconcileRecoveredProfile(application, record: &record)
            }
            if let iconData = iconDataByBundleIdentifier[normalizedBundleID] {
                record.iconRelativePath = try? await fileStore.storeIcon(data: iconData, appID: recordID)
            }
            if let entry = confirmedJournalEntries.first(where: {
                InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0.bundleIdentifier)
                    == normalizedBundleID
            }), let pendingSnapshot = entry.pendingSnapshot {
                record.pendingSignedSnapshot = pendingSnapshot
                record.pendingSignedSnapshot?.installAttemptID = entry.attemptID
                record.pendingSignedSnapshot?.wasInstalledBeforeAttempt = entry.wasInstalledBeforeAttempt
                SignedArtifactSnapshot.advanceInstalled(
                    of: &record,
                    bundleIdentifier: entry.bundleIdentifier,
                    expiryDate: entry.expiryDate
                )
                record.version = entry.expectedVersion
                record.buildNumber = entry.expectedBuildNumber
                record.installedAppMarkerVersion = entry.markerVersion
                record.signingTeamID = entry.teamIdentifier ?? record.signingTeamID
                record.lastInstalledAt = Date()
            }
            do {
                try await appStore.save(record)
                await InstalledAppRecoveryReceipt.preserveInstalled(record, fileStore: fileStore)
                summary.recovered += 1
                if record.iconRelativePath != nil { summary.iconsUpdated += 1 }
                for entry in confirmedJournalEntries where
                    InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(entry.bundleIdentifier)
                        == normalizedBundleID {
                    do {
                        try await installRecoveryJournal?.markAppRecordCommitted(
                            attemptID: entry.attemptID
                        )
                        try await installRecoveryJournal?.remove(attemptID: entry.attemptID)
                        summary.installAttemptsReconciled += 1
                    } catch {
                        summary.stage = "failed-install-journal-settlement"
                        summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
                    }
                }
            } catch {
                summary.stage = "failed-save"
                if summary.firstError == nil {
                    summary.firstError = ErrorDiagnosticFormatter.diagnostic(for: error)
                }
            }
        }
        return summary
    }

    private func recordConfirmedSelfOTA(_ entry: InstallRecoveryJournalEntry, record: AppRecord) async {
        guard entry.selfOTASubmitter != nil, let logStore else { return }
        let now = Date()
        let item = RenewalRoundItem(
            appName: record.displayName, outcome: .succeeded, duration: max(0, now.timeIntervalSince(entry.startedAt)),
            profileExpirationDate: entry.expiryDate, failureCode: nil, failureReason: nil, failureRecovery: nil
        )
        let summary = RenewalRoundSummary(roundNumber: 0, triggerSource: .manual, operation: .certificateSigning,
                                          startedAt: entry.startedAt, endedAt: now, items: [item])
        try? await logStore.append(category: .signing, level: .info,
            message: summary.humanReadableMessage(), operationResult: .success, operationSummary: summary)
    }

    /// Older inventory reconciliation could demote a verified installation and clear its signing
    /// identity while leaving the original IPA in place. Rejoin it only with proof of the same signing.
    private func reattachCertificateInstallation(
        _ application: DeviceInstalledApplicationSummary,
        receipt: InstalledAppRecoveryReceipt?,
        records: [AppRecord]
    ) async -> (record: AppRecord, replacedID: UUID?)? {
        let marker = application.signingEvidence
        guard receipt.map({ ($0.source ?? .importedCertificate) == .importedCertificate })
            ?? (marker?.source == .importedCertificate) else { return nil }
        guard let signedAt = receipt?.signedAt ?? marker?.signedAt,
              let serial = receipt?.serial ?? marker?.serial,
              !serial.isEmpty,
              let team = receipt?.team ?? marker?.team,
              !team.isEmpty else { return nil }
        let version = receipt?.version ?? application.shortVersion
        let build = receipt?.build ?? application.buildNumber
        guard !version.isEmpty, !build.isEmpty else { return nil }

        let bundleID = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
        let installed = records.filter {
            $0.belongsInInstalledList
                && InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                    $0.mappedBundleIdentifier ?? $0.preferredBundleIdentifier ?? $0.originalBundleIdentifier
                ) == bundleID
        }
        let placeholder = installed.first
        guard installed.count <= 1,
              placeholder.map({
                  $0.needsIPAImport && $0.pendingSignedSnapshot == nil
                      && $0.importWarnings.contains(AppRecord.deviceRecoveryWarning)
                      && !$0.hasSignedArtifact
              }) != false else { return nil }

        let originals = records.filter { candidate in
            candidate.isUnsignedAfterUninstall && !candidate.needsIPAImport
                && candidate.pendingFileTransactionID == nil && candidate.pendingSignedSnapshot == nil
                && candidate.lastSignedAt == signedAt
                && candidate.version == version && candidate.buildNumber == build
                && (receipt.map { $0.originalBundleIdentifier == candidate.originalBundleIdentifier } ?? true)
        }
        guard originals.count == 1, let original = originals.first,
              let url = try? await fileStore.fileURL(relativePath: original.ipaRelativePath),
              url.lastPathComponent == "Original.ipa",
              let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              properties.isRegularFile == true, (properties.fileSize ?? 0) > 0 else { return nil }

        var record = original
        record.state = .installed
        record.signedArtifactStatus = .installed
        record.mappedBundleIdentifier = application.bundleIdentifier
        record.preferredBundleIdentifier = application.bundleIdentifier
        record.installedAppMarkerVersion = application.sealManagedMarkerVersion ?? SealInstalledAppMarker.version
        record.signingTeamID = team
        record.certificateSerialNumber = serial
        record.capabilityValidationStatus = "使用导入的描述文件"
        record.isPinned = original.isPinned || (placeholder?.isPinned ?? false)
        receipt?.restoring(&record)
        record.lastInstalledAt = record.lastInstalledAt ?? placeholder?.lastInstalledAt
        if let profile = marker?.installedProfile {
            record.provisioningProfileUUID = record.provisioningProfileUUID ?? profile.uuid
            record.provisioningProfileExpirationDate = record.provisioningProfileExpirationDate ?? profile.expirationDate
            record.expiryDate = record.expiryDate ?? profile.expirationDate
        }
        guard (try? await appStore.saveReconciled(record, ifCurrent: original, replacing: placeholder)) == true else {
            return nil
        }
        return (record, placeholder?.id)
    }

    private func recoverMissingIcons(
        for sourceRecords: [AppRecord],
        scanner: any InstalledAppScanning
    ) async -> (records: [AppRecord], updatedCount: Int) {
        var records = sourceRecords
        var bundleIdentifierByRecordID: [UUID: String] = [:]
        var updatedCount = 0
        for index in records.indices {
            let record = records[index]
            guard !record.isSeal else { continue }
            var hasReadableIcon = false
            for path in AppIconDataResolver.iconRelativePaths(for: record) {
                if let data = try? await fileStore.read(relativePath: path), UIImage(data: data) != nil {
                    hasReadableIcon = true
                    break
                }
            }
            guard hasReadableIcon == false else { continue }

            // If Seal still has the IPA, it can read the icon from that package
            // without asking iOS for the other app's private container path.
            let ipaPaths = [record.signedIPARelativePath, record.ipaRelativePath]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { paths, path in
                    if paths.contains(path) == false { paths.append(path) }
                }
            var recoveredIconData: Data?
            for path in ipaPaths {
                guard let ipaURL = try? await fileStore.fileURL(relativePath: path),
                      FileManager.default.fileExists(atPath: ipaURL.path),
                      let iconData = try? parser.extractAppIcon(url: ipaURL),
                      UIImage(data: iconData) != nil else { continue }
                recoveredIconData = iconData
                break
            }
            if let recoveredIconData,
               let iconPath = try? await fileStore.storeIcon(data: recoveredIconData, appID: record.id) {
                var updated = record
                updated.iconRelativePath = iconPath
                do {
                    guard try await appStore.saveReconciled(updated, ifCurrent: record) else { continue }
                    records[index] = updated
                    updatedCount += 1
                    continue
                } catch {
                    // The system icon lookup below remains available if the local repair cannot be saved.
                }
            }

            guard record.belongsInInstalledList else { continue }
            let bundleIdentifier = InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(
                record.mappedBundleIdentifier
                    ?? record.preferredBundleIdentifier
                    ?? record.originalBundleIdentifier
            )
            bundleIdentifierByRecordID[record.id] = bundleIdentifier
        }
        guard bundleIdentifierByRecordID.isEmpty == false else { return (records, updatedCount) }

        let icons = await scanner.scanIconData(
            for: Set(bundleIdentifierByRecordID.values)
        )
        for index in records.indices {
            let recordID = records[index].id
            guard let bundleIdentifier = bundleIdentifierByRecordID[recordID],
                  let iconData = icons[bundleIdentifier],
                  let iconPath = try? await fileStore.storeIcon(data: iconData, appID: recordID) else {
                continue
            }
            var updated = records[index]
            updated.iconRelativePath = iconPath
            do {
                guard try await appStore.saveReconciled(updated, ifCurrent: records[index]) else { continue }
                records[index] = updated
                updatedCount += 1
                await InstalledAppRecoveryReceipt.preserveInstalled(updated, fileStore: fileStore)
            } catch {
                continue
            }
        }
        return (records, updatedCount)
    }

    private func recoverPendingFileTransactions() async throws {
        try await fileStore.recoverSignedIPAReplacementArtifacts()
        let transactions = try await fileStore.pendingImportTransactions()
        guard transactions.isEmpty == false else { return }

        var records = try await appStore.fetchAll()
        var failedTransactionCount = 0
        for transaction in transactions {
            let matchingRecord = records.first { $0.pendingFileTransactionID == transaction.id }

            if matchingRecord != nil || transaction.phase == .finalized {
                do {
                    let finalized = transaction.phase == .finalized
                        ? transaction
                        : try await fileStore.finalizeImportCommit(transaction)
                    if var record = matchingRecord {
                        record.pendingFileTransactionID = nil
                        try await appStore.save(record)
                        if let index = records.firstIndex(where: { $0.id == record.id }) {
                            records[index] = record
                        }
                    }
                    try await fileStore.completeImportCommit(finalized)
                } catch {
                    // Leave the journal intact so a later launch can retry.
                    failedTransactionCount += 1
                }
            } else {
                do {
                    try await fileStore.abortImportCommit(transaction)
                } catch {
                    failedTransactionCount += 1
                }
            }
        }

        if failedTransactionCount > 0 {
            throw ImportFailure(
                title: "本地事务恢复未完成",
                reason: "有 \(failedTransactionCount) 个 IPA 文件事务仍需恢复，恢复记录已保留。",
                recovery: "下次启动 Seal 会自动继续恢复",
                code: "SEAL-IPA-214"
            )
        }
    }

    private func reconcileKnownRecords() async throws {
        var records = try await appStore.fetchAll()
        for index in records.indices {
            var record = records[index]
            guard let signedPath = record.signedIPARelativePath else { continue }
            let exists = try await fileStore.exists(relativePath: signedPath)
            if exists == false {
                record.signedArtifactStatus = .missing
                if record.state != .installed && record.isSeal == false {
                    record.state = .signed
                }
                try await appStore.save(record)
                records[index] = record
                continue
            }

            do {
                let hash = try await fileStore.sha256(relativePath: signedPath)
                if let expected = record.signedIPASHA256,
                   expected.caseInsensitiveCompare(hash) != .orderedSame {
                    record.signedArtifactStatus = .damaged
                } else {
                    // Legacy signed packages gain integrity metadata during migration.
                    record.signedIPASHA256 = hash
                    if record.signedArtifactStatus == nil
                        || record.signedArtifactStatus == .missing
                        || record.signedArtifactStatus == .damaged {
                        record.signedArtifactStatus = record.state == .installed ? .installed : .available
                    }
                }
                try await appStore.save(record)
                records[index] = record
            } catch {
                record.signedArtifactStatus = .damaged
                if record.state != .installed && record.isSeal == false {
                    record.state = .signed
                }
                try await appStore.save(record)
                records[index] = record
            }
        }
    }

    private struct RecoveredSignedArtifact {
        let relativePath: String
        let sha256: String
        let mappedBundleIdentifier: String?
    }

    private func recoveredSignedArtifact(appID: UUID) async throws -> RecoveredSignedArtifact? {
        guard let signed = try await fileStore.storedSignedIPA(appID: appID) else { return nil }
        let hash = try await fileStore.sha256(relativePath: signed.relativePath)
        let mappedBundleIdentifier = (try? parser.parse(url: signed.url))?.bundleIdentifier
        return RecoveredSignedArtifact(
            relativePath: signed.relativePath,
            sha256: hash,
            mappedBundleIdentifier: mappedBundleIdentifier
        )
    }

    private static func matchesSealBundleIdentifier(
        _ bundleIdentifier: String,
        record: AppRecord
    ) -> Bool {
        bundleIdentifier == record.originalBundleIdentifier
            || bundleIdentifier == record.mappedBundleIdentifier
    }
}
