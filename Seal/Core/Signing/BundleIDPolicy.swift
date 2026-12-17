import Foundation

/// Bundle ID helpers. Seal validates only local string format; Apple/iOS decide availability.
enum BundleIDPolicy {
    static func canonicalSealBundleIdentifier(bundle: Bundle = .main) -> String {
        bundle.object(forInfoDictionaryKey: "SealOriginalBundleIdentifier") as? String
            ?? "com.mjorb.seal"
    }

    static func currentSealBundleIdentifier(bundle: Bundle = .main) -> String? {
        bundle.bundleIdentifier
    }

    static func isLegacySelfBundleIdentifier(_ bundleIdentifier: String, bundle: Bundle = .main) -> Bool {
        let canonical = canonicalSealBundleIdentifier(bundle: bundle)
        return bundleIdentifier != canonical
            && bundleIdentifier.hasPrefix(canonical + ".")
    }

    static func targetBundleIdentifier(
        for app: AppRecord,
        requestedBundleIdentifier: String? = nil,
        currentSealBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        allowsEmoji: Bool = false
    ) throws -> String {
        if app.state == .installed, app.isSeal, let current = normalized(currentSealBundleIdentifier),
           SelfAppRecordSelection.matchesSealBundleIdentifier(current, record: app) {
            return try validated(current, allowsEmoji: allowsEmoji)
        }
        if app.requiresLockedSigningIdentity || app.replacesInstalledAppID != nil || app.state == .installed || app.isSeal {
            if let mapped = normalized(app.mappedBundleIdentifier), mapped.isEmpty == false {
                return try validated(mapped, allowsEmoji: allowsEmoji)
            }
            if let preferred = normalized(app.preferredBundleIdentifier), preferred.isEmpty == false {
                return try validated(preferred, allowsEmoji: allowsEmoji)
            }
            throw ImportFailure(
                title: "续签记录不完整",
                reason: "未记录当前签名后的 Bundle ID。",
                recovery: "重新选择 IPA 签名并安装",
                code: "SEAL-BUNDLE-002"
            )
        }
        if let requested = normalized(requestedBundleIdentifier) {
            return try validated(requested, allowsEmoji: allowsEmoji)
        }
        if let preferred = normalized(app.preferredBundleIdentifier), preferred.isEmpty == false,
           !app.isUnsignedAfterUninstall || preferred != normalized(app.mappedBundleIdentifier) {
            return try validated(preferred, allowsEmoji: allowsEmoji)
        }
        if !app.isUnsignedAfterUninstall,
           let mapped = normalized(app.mappedBundleIdentifier), mapped.isEmpty == false {
            return try validated(mapped, allowsEmoji: allowsEmoji)
        }
        return try validated(recommendedBundleIdentifier(for: app.originalBundleIdentifier), allowsEmoji: allowsEmoji)
    }

    static func recommendedBundleIdentifier(for original: String, teamID: String) -> String {
        // 这是签名面板展示的可编辑默认值，不是签名器的隐式改写规则。
        // 分享后重新导入的 IPA 可能已经带上当前 Team 后缀。
        let value = normalized(original) ?? original
        let team = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !team.isEmpty, value.split(separator: ".").last?.caseInsensitiveCompare(team) != .orderedSame else { return value }
        return "\(value).\(team)"
    }

    /// 无 teamID 时同样保留原始 Bundle ID。
    static func recommendedBundleIdentifier(for original: String) -> String {
        normalized(original) ?? original
    }

    /// Once a concrete target is chosen, the installed Bundle ID is the overwrite key.
    /// Do not treat an editable preferred ID on an unrelated record as a device match.
    static func installedOverwriteTarget(
        for identifier: String, app: AppRecord, in records: [AppRecord]
    ) -> AppRecord? {
        guard !app.isSeal, !app.isStandaloneSealCopy, !app.belongsInInstalledList else { return nil }
        let key = ImportReplacementPolicy.normalizedBundleIdentifier(identifier)
        guard !key.isEmpty else { return nil }
        let candidates = records.filter {
            $0.id != app.id && !$0.isSeal && $0.belongsInInstalledList
                && ImportReplacementPolicy.normalizedBundleIdentifier(
                    $0.mappedBundleIdentifier ?? $0.originalBundleIdentifier
                ) == key
        }
        if let linked = candidates.first(where: { $0.id == app.replacesInstalledAppID }) { return linked }
        return candidates.max { ($0.lastInstalledAt ?? $0.importedAt) < ($1.lastInstalledAt ?? $1.importedAt) }
    }

    static func isEditable(_ app: AppRecord) -> Bool {
        !app.isSeal && !app.requiresLockedSigningIdentity && app.state != .installed
            && app.replacesInstalledAppID == nil
    }

    static func displayMode(for app: AppRecord) -> String {
        "按 Apple / iOS 实际返回处理"
    }

    static func validationError(for value: String, allowsEmoji: Bool = false) -> String? {
        do {
            _ = try validated(value, allowsEmoji: allowsEmoji)
            return nil
        } catch let failure as ImportFailure {
            return failure.reason
        } catch {
            return "Bundle ID 格式无效"
        }
    }

    private static func normalized(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validated(_ value: String, allowsEmoji: Bool) throws -> String {
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard identifier.isEmpty == false else {
            throw failure(reason: "不能为空")
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")
        guard identifier.allSatisfy({ character in
            character.unicodeScalars.allSatisfy(allowed.contains) || (allowsEmoji && isEmoji(character))
        }) else {
            throw failure(
                reason: allowsEmoji
                    ? "请使用英文字母、数字、连字符、句点或表情。"
                    : "Apple ID 签名的 Bundle ID 只能使用英文字母、数字、连字符和句点。"
            )
        }
        return identifier
    }

    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        if first.isASCII {
            // The keycap sequence is the only emoji that starts with ASCII.
            let suffix = scalars.dropFirst().map(\.value)
            return first.properties.isEmoji && (suffix == [0x20E3] || suffix == [0xFE0F, 0x20E3])
        }
        guard first.properties.isEmoji, !first.properties.isEmojiModifier,
              scalars.last?.value != 0x200D else { return false }
        return scalars.dropFirst().allSatisfy { scalar in
            switch scalar.value {
            case 0x200D, 0xFE0F, 0xE0020...0xE007F:
                return true
            default:
                return !scalar.isASCII && scalar.properties.isEmoji
            }
        }
    }

    private static func failure(reason: String) -> ImportFailure {
        ImportFailure(
            title: "Bundle ID 无效",
            reason: reason,
            recovery: "修改 Bundle ID",
            code: "SEAL-BUNDLE-001"
        )
    }
}
