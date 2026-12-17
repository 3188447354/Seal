import Foundation

/// 签名产物（signedArtifact）与「设备上正在运行的那份构建」（installedSnapshot）的边界。
///
/// 两阶段提交不变量：**顶层 profile 字段只描述已确认的设备现实**；签名/续签阶段
/// 的新值先写 `pendingSignedSnapshot` 草稿，安装校验通过（或设备端读回确认）后
/// 整体转正。UI 只读顶层，永远不会看到未确认的值。
/// （旧模型是"签名阶段乐观推进顶层，失败再纠正"，已于 2026-10-07 重构废除。）
enum SignedArtifactSnapshot {
    /// 新签出的证书包还没有安装事务。已安装的是旧版本，不能据此跳过首次 OTA 提交。
    static func stageCertificateIPA(in app: inout AppRecord, sha256: String, originalState: AppState) {
        app.signedIPASHA256 = sha256
        app.signedIPAFileSize = nil
        app.signedIPAModificationDate = nil
        app.signedArtifactStatus = .available
        app.lastInstallFailureCode = nil
        app.lastInstallFailureReason = nil
        app.state = originalState == .installed ? .installed : .signed
    }

    static func pendingPairedCertificateInstall(_ app: AppRecord) -> Bool {
        app.pendingSignedSnapshot?.pairedCertificateInstall == true
            && app.pendingSignedSnapshot?.installAttemptID != nil
            && app.pendingSignedSnapshot?.otaSubmittedAt == nil
    }

    static func shouldWaitForSubmittedOTA(_ app: AppRecord) -> Bool {
        app.signedArtifactStatus == .awaitingVerification && app.signedArtifactUsesImportedCertificate
            && !pendingPairedCertificateInstall(app)
    }

    static func canUsePairedCertificateOverwrite(_ app: AppRecord, publicOTA: Bool) -> Bool {
        !publicOTA && !app.isSeal && !app.isStandaloneSealCopy && app.signedArtifactUsesImportedCertificate
            && (app.replacesInstalledAppID != nil || app.belongsInInstalledList)
            && app.pendingSignedSnapshot?.installAttemptID == nil && app.pendingSignedSnapshot?.otaSubmittedAt == nil
            && app.signedArtifactStatus != .awaitingVerification
    }

    /// An installed predecessor does not make a separate pending replacement an installed record.
    static func unconfirmedState(for app: AppRecord, wasInstalled: Bool) -> AppState {
        wasInstalled && app.replacesInstalledAppID == nil ? .installed : .signed
    }

    /// A cached IPA may have no pending snapshot after an earlier installation.
    /// Give the new attempt a place to persist its ID without changing installed metadata.
    static func ensureInstallSnapshot(in app: inout AppRecord) {
        guard app.pendingSignedSnapshot == nil else { return }
        app.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: app.expiryDate,
            provisioningProfileUUID: app.provisioningProfileUUID,
            provisioningProfileName: app.provisioningProfileName,
            provisioningProfileCreationDate: app.provisioningProfileCreationDate,
            provisioningProfileExpirationDate: app.provisioningProfileExpirationDate,
            certificateSerialNumber: app.certificateSerialNumber,
            signingTargets: app.signingTargets,
            extensionSnapshots: app.extensions.compactMap { appExtension in
                guard let bundleIdentifier = appExtension.mappedBundleIdentifier else { return nil }
                return PendingSignedSnapshot.PendingExtensionSnapshot(
                    bundleIdentifier: bundleIdentifier,
                    provisioningProfileUUID: appExtension.provisioningProfileUUID,
                    provisioningProfileName: appExtension.provisioningProfileName,
                    provisioningProfileExpirationDate: appExtension.provisioningProfileExpirationDate,
                    certificateSerialNumber: appExtension.certificateSerialNumber
                )
            }
        )
    }

    static func markCustomizationChanged(in app: inout AppRecord) {
        guard app.belongsInSignedList, app.signedArtifactStatus != .awaitingVerification else { return }
        if app.pendingSignedSnapshot != nil {
            app.pendingSignedSnapshot?.customizationChanged = true
        } else {
            // Legacy cache without a staging snapshot. Keep the source and committed identity.
            app.clearSignedIPACacheMetadata()
            app.signedArtifactStatus = nil
            app.state = .imported
        }
    }

    static func canReuseCustomization(_ app: AppRecord) -> Bool {
        app.pendingSignedSnapshot?.customizationChanged != true
    }

    /// Only a user-initiated check may release a pending package. A public link can
    /// still serve iOS for an hour (Server/SealUpdateAPI/ota.php, LINK_TTL).
    static func canRecheckUnconfirmedOTA(_ app: AppRecord, now: Date) -> Bool {
        guard shouldWaitForSubmittedOTA(app), app.hasSignedArtifact,
              let pending = app.pendingSignedSnapshot, pending.installAttemptID != nil,
              let submitted = pending.otaSubmittedAt, let usesPublicOTA = pending.usesPublicOTA else { return false }
        let lifetime = usesPublicOTA ? 3600 : InstallRecoveryJournalEntry.confirmationGrace
        return now.timeIntervalSince(submitted) >= lifetime
    }

    /// A positive lookup of one installed, non-placeholder application. A partial
    /// proxy dictionary cannot prove the absence of an IPA marker.
    struct InstalledCopy: Equatable, Sendable {
        let bundleID: String
        let version: String
        let build: String
        let team: String?
        let marker: String?
        var verifiedMarkerAbsence = false

        func matchesPrevious(_ previous: AppRecord?, entry: InstallRecoveryJournalEntry) -> Bool {
            guard entry.selfOTASubmitter == nil, entry.wasInstalledBeforeAttempt,
                  let previous, previous.belongsInInstalledList, !previous.isSeal,
                  previous.id == (entry.replacesInstalledRecordID ?? entry.appRecordID),
                  bundleID == entry.bundleIdentifier,
                  (previous.mappedBundleIdentifier ?? previous.originalBundleIdentifier) == bundleID,
                  !version.isEmpty, !build.isEmpty, !entry.expectedVersion.isEmpty, !entry.expectedBuildNumber.isEmpty,
                  version == previous.version, build == previous.buildNumber else { return false }
            if let team, let priorTeam = previous.effectiveSigningTeamID, team != priorTeam { return false }
            if verifiedMarkerAbsence && marker == nil && entry.artifactMarker != nil { return true }
            return entry.canConfirmVersionFromInventory == true
                && (version != entry.expectedVersion || build != entry.expectedBuildNumber)
        }
    }

    /// Keep the signed package and committed identity. Expiry alone is never
    /// evidence that the system discarded this attempt.
    static func afterUnconfirmedOTACheck(
        _ current: AppRecord, expected: AppRecord, entry: InstallRecoveryJournalEntry,
        confirmedMissing: Bool, installedMarker: String?, now: Date,
        installedCopy: InstalledCopy? = nil, previous: AppRecord? = nil
    ) -> AppRecord? {
        guard canRecheckUnconfirmedOTA(current, now: now), current.id == expected.id,
              entry.phase == .awaitingDeviceConfirmation, entry.appRecordID == current.id,
              entry.attemptID == current.pendingSignedSnapshot?.installAttemptID,
              entry.bundleIdentifier == current.signedArtifactBundleIdentifier,
              entry.selfOTASubmitter != InstallRecoveryJournalEntry.processToken,
              current.pendingSignedSnapshot?.usesPublicOTA == expected.pendingSignedSnapshot?.usesPublicOTA,
              current.signedIPASHA256 == expected.signedIPASHA256,
              current.pendingSignedSnapshot?.installAttemptID == expected.pendingSignedSnapshot?.installAttemptID,
              current.pendingSignedSnapshot?.otaSubmittedAt == expected.pendingSignedSnapshot?.otaSubmittedAt else { return nil }
        if let installedCopy, installedCopy.bundleID != entry.bundleIdentifier { return nil }
        if let marker = installedCopy?.marker ?? installedMarker {
            guard let target = entry.artifactMarker, marker != target else { return nil }
        } else if let installedCopy {
            guard installedCopy.matchesPrevious(previous, entry: entry) else { return nil }
        } else {
            guard confirmedMissing, entry.selfOTASubmitter == nil else { return nil }
        }
        var available = current
        available.signedArtifactStatus = .available
        available.pendingSignedSnapshot?.installAttemptID = nil
        available.pendingSignedSnapshot?.otaSubmittedAt = nil
        available.pendingSignedSnapshot?.usesPublicOTA = nil
        available.pendingSignedSnapshot?.wasInstalledBeforeAttempt = false
        return available
    }

    static func isWithinOTACheckWindow(_ submittedAt: Date, now: Date) -> Bool {
        (0..<InstallRecoveryJournalEntry.confirmationGrace).contains(now.timeIntervalSince(submittedAt))
    }

    static func waitForPublicInstall(isSelf: Bool, submittedAt: Date?, now: Date) -> Bool {
        guard !isSelf, let submittedAt else { return false }
        return (0..<170).contains(now.timeIntervalSince(submittedAt))
    }

    static func confirmsInstalledOTA(_ installed: AppRecord, expected: AppRecord) -> Bool {
        guard installed.id == expected.id, installed.state == .installed,
              installed.signedArtifactStatus == .installed, installed.pendingSignedSnapshot == nil,
              let bundleID = expected.signedArtifactBundleIdentifier, !bundleID.isEmpty,
              let hash = expected.signedIPASHA256, !hash.isEmpty else { return false }
        return installed.mappedBundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
            && installed.signedIPASHA256?.caseInsensitiveCompare(hash) == .orderedSame
    }

    /// 安装前用待提交快照校验本次签名产物，但不提前修改持久化记录。
    static func installationValidationRecord(from app: AppRecord) -> AppRecord {
        var validationRecord = app
        validationRecord.commitPendingSnapshot()
        return validationRecord
    }

    /// 签名完成后的产物状态。
    ///
    /// - 未安装的应用：产物已就绪（`.available`），可以装。
    /// - 已安装的应用：统一 `.awaitingVerification`，由安装校验或启动结算推进到 `.installed`。
    ///   （旧逻辑曾给 Seal 返回 `.installed`，那是乐观写，已废除。）
    /// - 注意：生产代码已改走 `RenewalPolicy.statusAfterSigning`，此 static 仅单测引用。
    static func statusAfterSigning(
        originalState: AppState,
        isSeal: Bool
    ) -> SignedArtifactStatus {
        guard originalState == .installed else { return .available }
        return isSeal ? .installed : .awaitingVerification
    }

    /// 安装校验通过后，才把顶层 profile 身份推进到刚装上的那一份。
    ///
    /// 两阶段提交：从 `pendingSignedSnapshot` 草稿整体转正。
    /// 无 pending 时走回填兜底——正常可达路径：缓存重装（`installCachedSignedIPAIfPossible`）
    /// 不经过签名阶段，没有草稿，走这里是预期的，不是 bug。
    static func advanceInstalled(
        of app: inout AppRecord,
        bundleIdentifier: String,
        expiryDate: Date?
    ) {
        if app.pendingSignedSnapshot != nil {
            app.commitPendingSnapshot()
            if app.expiryDate == nil { app.expiryDate = expiryDate }
        } else {
            // 兜底：缓存重装不经过签名阶段（无草稿），以及老数据/异常路径，
            // 保留原有的回填逻辑，避免 UI 从「有到期日」退化成「无到期日」。
            if let binding = app.signingTargets.first(where: { $0.bundleIdentifier == bundleIdentifier }) {
                app.provisioningProfileUUID = binding.profileUUID
                app.provisioningProfileName = binding.profileName
                app.provisioningProfileCreationDate = binding.profileCreationDate
                app.provisioningProfileExpirationDate = binding.profileExpirationDate
            } else if let expiryDate {
                app.provisioningProfileExpirationDate = expiryDate
            }
            if let expiryDate { app.expiryDate = expiryDate }
        }
    }
}
