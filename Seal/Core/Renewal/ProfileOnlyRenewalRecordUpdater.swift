import Foundation

enum ProfileOnlyRenewalRecordUpdater {
    private static let verifiedProfileStatus = "已按 Apple App ID 与新描述文件校验"

    /// 设备已逐份读回新描述文件后提交快照，并结算当前已安装产物。
    /// profile-only 不触发安装或重启；保留 awaitingVerification 会让应用列表永久显示待确认。
    static func commitVerifiedRenewal(to app: inout AppRecord) {
        app.commitPendingSnapshot()
        app.state = .installed
        app.signedArtifactStatus = .installed
    }

    /// The signed bundle retains its original profile after a verified device-profile renewal.
    static func retainsVerifiedRenewal(
        _ app: AppRecord,
        overEmbeddedProfileExpiringAt embeddedExpiry: Date,
        signerSerialNumber: String,
        teamID: String
    ) -> Bool {
        guard app.entitlementValidationStatus == verifiedProfileStatus,
              app.pendingSignedSnapshot == nil,
              let recordedTeam = app.effectiveSigningTeamID,
              recordedTeam.caseInsensitiveCompare(teamID) == .orderedSame,
              let recordedSerial = app.certificateSerialNumber,
              SigningCertificateSelectionPolicy.normalizedSerialNumber(recordedSerial)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(signerSerialNumber),
              let recordedUUID = app.provisioningProfileUUID,
              let recordedExpiry = app.provisioningProfileExpirationDate,
              recordedExpiry >= embeddedExpiry else { return false }
        return app.signingTargets.contains {
            $0.bundleIdentifier == app.mappedBundleIdentifier && $0.profileUUID == recordedUUID
        }
    }

    static func validateInstalledIdentity(
        _ identity: InstalledIdentity,
        resolvedBindings: [String: ProvisioningProfileBinding],
        teamID: String,
        certificateSerialNumber: String
    ) throws {
        let actualTargets = Set(identity.targets.map { $0.bundleIdentifier.lowercased() })
        guard actualTargets == Set(resolvedBindings.keys.map { $0.lowercased() }) else {
            throw installedAuthorizationFailure("桌面应用的扩展和本轮申请的描述文件不一致。")
        }
        let expectedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificateSerialNumber)
        for target in identity.targets {
            let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(target.signerSerialNumber)
            guard serial == expectedSerial,
                  target.teamIdentifier.isEmpty || target.teamIdentifier.caseInsensitiveCompare(teamID) == .orderedSame,
                  let binding = resolvedBindings.first(where: {
                      $0.key.caseInsensitiveCompare(target.bundleIdentifier) == .orderedSame
                  })?.value else {
                throw installedAuthorizationFailure("桌面应用实际使用的签名证书或团队与本轮不一致。")
            }

            if let signedEntitlements = target.signedEntitlements {
                // The installed binary already claims these values. The signing-time
                // exclusions apply only when a signer can rewrite the binary.
                let disallowed = signedEntitlements.keys.sorted().filter { key in
                    guard let value = signedEntitlements[key], value != .array([]),
                          !(key == "get-task-allow" && value == .bool(false)) else { return false }
                    return binding.entitlements[key]?.permits(value) != true
                }
                guard disallowed.isEmpty else {
                    throw installedAuthorizationFailure(
                        "\(target.bundleIdentifier) 实际签入的权限未获授权：\(disallowed.joined(separator: "、"))。"
                    )
                }
            }
        }
    }

    private static func installedAuthorizationFailure(_ reason: String) -> ImportFailure {
        ImportFailure(
            title: "现有签名无法续签",
            reason: reason,
            recovery: "重新签名并覆盖安装",
            code: "SEAL-ENTITLEMENT-402"
        )
    }

    /// Validate the whole renewal before the first device write. The current
    /// certificate caps both the previous and proposed profile lifetimes.
    static func validateExtension(
        app: AppRecord,
        resolvedBindings: [String: ProvisioningProfileBinding],
        certificateExpirationDate: Date,
        now: Date = Date()
    ) throws {
        let previousTargets = Dictionary(
            app.signingTargets.map { ($0.bundleIdentifier.lowercased(), $0.profileExpirationDate) },
            uniquingKeysWith: max
        )
        for (bundleID, binding) in resolvedBindings {
            let isMain = app.mappedBundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
            let previousExpiration = previousTargets[bundleID.lowercased()] ?? (isMain
                ? app.provisioningProfileExpirationDate ?? app.expiryDate
                : app.extensions.first {
                    $0.mappedBundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame
                }?.provisioningProfileExpirationDate)
            let proposed = min(binding.expirationDate, certificateExpirationDate)
            guard proposed > now,
                  previousExpiration.map({ proposed > min($0, certificateExpirationDate) }) ?? true else {
                throw ImportFailure(
                    title: "应用有效期未延长",
                    reason: "\(bundleID) 的新描述文件或签名证书未能延长有效期。",
                    recovery: "检查签名证书后重新续签",
                    code: "SEAL-PROFILE-315a"
                )
            }
        }
    }

    /// - Parameter resolvedBindings: **键是「实际目标」Bundle ID**，值是**该目标依赖的那一份**描述文件。
    ///   共享主描述文件时多个目标会指向同一个值 —— 这是对的（它们真的共用一份），
    ///   调用方必须先用 `ProfileOnlyPortalResult.resolvedBindings(forBundleIdentifiers:)` 解析，
    ///   不要把门户返回的「按描述文件自身 Bundle ID 建的字典」直接传进来 ✗。
    static func apply(
        resolvedBindings: [String: ProvisioningProfileBinding],
        teamID: String,
        certificateSerialNumber: String,
        deviceIdentifier: String,
        accountID: UUID? = nil,
        certificateExpirationDate: Date? = nil,
        to app: inout AppRecord
    ) throws {
        guard let mainBundleIdentifier = app.mappedBundleIdentifier,
              let mainBinding = resolvedBindings[mainBundleIdentifier] else {
            throw ImportFailure(
                title: "本次续签未完成",
                reason: "续签时缺少主应用的描述文件。",
                recovery: "重新续签",
                code: "SEAL-PROFILE-340",
                condition: .provisioningProfileIncomplete,
                action: .retry,
                retryDisposition: .manual,
                operation: .renew,
                origin: .provisioning
            )
        }
        let installedTargets = [mainBundleIdentifier] + app.extensions.compactMap(\.mappedBundleIdentifier)
        guard installedTargets.count == app.extensions.count + 1,
              Set(installedTargets.map { $0.lowercased() }).count == installedTargets.count,
              Set(installedTargets) == Set(resolvedBindings.keys) else {
            throw ImportFailure(
                title: "本次续签未完成",
                reason: "续签时缺少该应用或其扩展的描述文件。",
                recovery: "重新续签",
                code: "SEAL-PROFILE-341",
                condition: .provisioningProfileIncomplete,
                action: .retry,
                retryDisposition: .manual,
                operation: .renew,
                origin: .provisioning
            )
        }

        // 两阶段提交：先写 pending 草稿，调用方在设备端逐份读回确认后转正。
        // 身份/输入类字段（signingTeamID、signedDeviceIdentifier）直接写顶层，不用拆。
        // 若原账号 UUID 已悬空，调用方只会在同 Team 解析并完成设备端读回后传入新 ID；
        // 此时一并修复绑定，避免续签成功后界面仍按旧账号查本机证书。
        if let accountID { app.accountID = accountID }
        app.signingTeamID = teamID
        app.signedDeviceIdentifier = deviceIdentifier
        app.entitlementValidationStatus = verifiedProfileStatus
        app.capabilityValidationStatus = verifiedProfileStatus
        // ⚠️ 记录键必须是**实际目标** Bundle ID（守卫 R65⑩）：共享模式下 9 个目标共用主描述文件，
        // 若沿用 `SigningTargetRecord(binding:)`（它拿 **profile 内**的 bundleIdentifier 当键），
        // 9 条记录会**全部塌成主 App 一条** ⇒ 缓存与安装前校验逐项匹配失配 ✗。
        // ⇒ 显式传 `signedBundleIdentifier`，profile 元数据仍取自共享的那一份。
        let newSigningTargets = resolvedBindings
            .map { bundleIdentifier, binding in
                let previous = app.signingTargets.first {
                    $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame
                }
                return SigningTargetRecord(
                    binding: binding,
                    signedBundleIdentifier: bundleIdentifier,
                    applicationIdentifier: previous?.applicationIdentifier,
                    signedPermissions: previous?.signedPermissions
                )
            }
            .sorted { $0.bundleIdentifier < $1.bundleIdentifier }
        var extensionSnapshots: [PendingSignedSnapshot.PendingExtensionSnapshot] = []
        for ext in app.extensions {
            guard let bundleIdentifier = ext.mappedBundleIdentifier,
                  let binding = resolvedBindings[bundleIdentifier] else {
                throw ImportFailure(
                    title: "本次续签未完成",
                    reason: "续签时缺少扩展的描述文件。",
                    recovery: "重新续签",
                    code: "SEAL-PROFILE-342",
                    condition: .provisioningProfileIncomplete,
                    action: .retry,
                    retryDisposition: .manual,
                    operation: .renew,
                    origin: .provisioning
                )
            }
            extensionSnapshots.append(
                PendingSignedSnapshot.PendingExtensionSnapshot(
                    bundleIdentifier: bundleIdentifier,
                    provisioningProfileUUID: binding.profileUUID,
                    provisioningProfileName: binding.profileName,
                    provisioningProfileExpirationDate: binding.expirationDate,
                    certificateSerialNumber: certificateSerialNumber
                )
            )
        }
        app.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: min(
                resolvedBindings.values.map(\.expirationDate).min() ?? mainBinding.expirationDate,
                certificateExpirationDate ?? .distantFuture
            ),
            provisioningProfileUUID: mainBinding.profileUUID,
            provisioningProfileName: mainBinding.profileName,
            provisioningProfileCreationDate: mainBinding.creationDate,
            provisioningProfileExpirationDate: mainBinding.expirationDate,
            certificateSerialNumber: certificateSerialNumber,
            signingTargets: newSigningTargets,
            extensionSnapshots: extensionSnapshots
        )
    }
}
