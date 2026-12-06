import Foundation

/// 「导入新版 → 覆盖更新已安装应用」的判据。
///
/// 背景（2026-09-25 用户反馈）：`ImportWorkflow.commit` 原先**硬编码**
/// `let existing: AppRecord? = nil` —— 每次导入都新建一条待签名记录。于是导入一个
/// **已安装应用的新版本 IPA**（同 Bundle ID、同 Apple ID）时：
/// ① 记录落到「待签名」页，而不是「已安装」页 —— 用户看不到「更新」这个动作；
/// ② 新记录会从 `preferenceSource` 继承同一个**签名后**的 Bundle ID，签名时与那条已安装
///    记录争同一个身份，被 `SEAL-BUNDLE-004` 拦下（用户报「同 Bundle ID 冲突」）；
/// ③ 即便绕过，新记录不在已安装列表 ⇒ `forceResign` 为假 ⇒ 走不到续签那条免预检的路径。
///
/// 默认按原始 Bundle ID 匹配。已签过的 IPA 也可匹配实际安装 ID，但只在
/// 去掉已记录团队的标准后缀后能还原同一个原始 ID，或设备恢复记录明确缺少 IPA 时接受。
/// 不用任意自定义 Bundle ID 猜测原始应用身份。
/// 兼容旧版恢复记录把 original 错存成 mapped 的情况，按历史 `.seal.<TeamID>` 标记识别原始 IPA，
/// 让用户重导入时可以接管并修复那条记录。
///
/// ⚠️ 只有**已安装**记录才构成覆盖更新候选。待签名记录不参与：仓库刻意支持
/// 「同一个 IPA 导入多个副本、用不同 Bundle ID 分别签名同时安装」，那条路径上的记录
/// 全都是待签名状态，绝不能被替换掉。
enum ImportReplacementPolicy {
    /// 覆盖更新的目标：与导入包身份匹配的一条**已安装**记录。
    /// 有多条时取最近安装/导入的那条（用户最新在用的那个）。
    static func installedReplacementCandidate(
        for parsed: ParsedIPA,
        in records: [AppRecord]
    ) -> AppRecord? {
        let target = normalizedBundleIdentifier(parsed.bundleIdentifier)
        guard target.isEmpty == false else { return nil }
        let installed = records.filter { record in
            guard record.isSeal == false, record.belongsInInstalledList else { return false }
            return true
        }
        // 签过的更新包能精确指出是哪一个副本；优先于其他记录的原始 ID 命中。
        let exactInstalledIdentity = installed.filter { record in
            guard let mapped = record.mappedBundleIdentifier,
                  normalizedBundleIdentifier(mapped) == target else { return false }
            if record.needsIPAImport { return true }
            guard let original = InstalledRecordRecoveryPolicy.originalBundleIdentifier(
                fromMapped: mapped, teamIdentifier: record.signingTeamID
            ) else { return false }
            let normalizedOriginal = normalizedBundleIdentifier(original)
            return normalizedOriginal != target
                && normalizedOriginal == normalizedBundleIdentifier(record.originalBundleIdentifier)
        }
        if let exact = exactInstalledIdentity.max(by: { installedTimestamp($0) < installedTimestamp($1) }) {
            return exact
        }
        let originalMatches = installed.filter { record in
            normalizedBundleIdentifier(record.originalBundleIdentifier) == target
                || normalizedBundleIdentifier(recoveredOriginalBundleIdentifier(for: record) ?? "") == target
        }
        // An unsigned ID cannot disambiguate several installed copies recovered from device.
        if originalMatches.count > 1, originalMatches.contains(where: { $0.needsIPAImport }) { return nil }
        if let originalMatch = originalMatches.max(by: { installedTimestamp($0) < installedTimestamp($1) }) {
            return originalMatch
        }
        // Older imports could store an already-signed identifier as the original and
        // append the same team again. Recover that lineage without changing the actual
        // installed ID. Only a unique, team-proven match may become an update target.
        let legacyMatches = installed.filter { record in
            guard let mapped = record.mappedBundleIdentifier,
                  let restored = InstalledRecordRecoveryPolicy.originalBundleIdentifier(
                    fromMapped: mapped, teamIdentifier: record.signingTeamID
                  ),
                  normalizedBundleIdentifier(restored) == normalizedBundleIdentifier(record.originalBundleIdentifier),
                  normalizedBundleIdentifier(mapped) != normalizedBundleIdentifier(restored)
            else { return false }
            var identity = restored
            while let next = InstalledRecordRecoveryPolicy.originalBundleIdentifier(
                fromMapped: identity, teamIdentifier: record.signingTeamID
            ), normalizedBundleIdentifier(next) != normalizedBundleIdentifier(identity) {
                if normalizedBundleIdentifier(next) == target { return true }
                identity = next
            }
            return false
        }
        return legacyMatches.count == 1 ? legacyMatches[0] : nil
    }

    /// 同一判据的「按 id 复核」形态。用户在导入确认页停留期间记录可能被删除、或已不再是
    /// 已安装状态 ⇒ 提交前必须重新校验，复核不过就回落「新建」，绝不把别的记录覆盖掉。
    static func confirmedReplacement(
        appID: UUID,
        for parsed: ParsedIPA,
        in records: [AppRecord]
    ) -> AppRecord? {
        guard let candidate = installedReplacementCandidate(
            for: parsed, in: records.filter { $0.id == appID }
        ) else { return nil }
        return candidate
    }

    /// Bundle ID 比较统一走这里：大小写与首尾空白都不敏感。
    /// 「导入包是不是 Seal 自己」那条兜底判据（`ImportWorkflow.existingSealRecord`）
    /// 也复用它 —— 两份 normalize 迟早漂移成「一处认、一处不认」。
    static func normalizedBundleIdentifier(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func installedTimestamp(_ record: AppRecord) -> Date {
        record.lastInstalledAt ?? record.importedAt
    }

    private static func recoveredOriginalBundleIdentifier(for record: AppRecord) -> String? {
        guard record.needsIPAImport,
              let mappedBundleIdentifier = record.mappedBundleIdentifier else { return nil }
        let mapped = mappedBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mapped.isEmpty == false,
              normalizedBundleIdentifier(record.originalBundleIdentifier)
                == normalizedBundleIdentifier(mapped)
        else { return nil }

        if let teamIdentifier = record.signingTeamID,
           InstalledRecordRecoveryPolicy.normalizedTeamIdentifier(teamIdentifier) != nil {
            let restored = InstalledRecordRecoveryPolicy.originalBundleIdentifier(
                fromMapped: mapped,
                teamIdentifier: teamIdentifier
            )
            return normalizedBundleIdentifier(restored ?? "") == normalizedBundleIdentifier(mapped)
                ? nil
                : restored
        }

        let marker = ProfileReclaimPolicy.sealGeneratedMarker
        guard let markerRange = mapped.range(of: marker, options: .backwards) else { return nil }
        let original = String(mapped[..<markerRange.lowerBound])
        let suffix = String(mapped[markerRange.upperBound...])
        guard original.isEmpty == false, suffix.isEmpty == false else { return nil }
        return original
    }
}
