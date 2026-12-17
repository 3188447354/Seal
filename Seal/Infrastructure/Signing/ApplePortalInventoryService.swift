import Foundation
@preconcurrency import AltSign

struct ApplePortalInventory: Codable, Equatable, Sendable {
    let accountID: UUID
    let teamID: String
    let teamName: String
    let appIDs: [ApplePortalAppIDSnapshot]
    let certificates: [ApplePortalCertificateSnapshot]
    let fetchedAt: Date
    var appIDQuota: ApplePortalAppIDQuotaSnapshot? = nil
    // Older caches have one ambiguous timestamp. Keep their contents for display only.
    var appIDsFetchedAt: Date? = nil
    var certificatesFetchedAt: Date? = nil

    var hasAppIDInventory: Bool {
        appIDsFetchedAt != nil || appIDQuota != nil || !appIDs.isEmpty
    }

    func hasRecentCertificates(at now: Date) -> Bool {
        guard let certificatesFetchedAt else { return false }
        return (0..<300).contains(now.timeIntervalSince(certificatesFetchedAt))
    }

    /// Empty results replace the requested section. Only the unrequested section can be reused.
    func mergingUnrequestedData(from previous: Self?, scope: ApplePortalInventoryService.FetchScope) -> Self {
        let cached = previous.flatMap { $0.accountID == accountID && $0.teamID == teamID ? $0 : nil }
        return Self(
            accountID: accountID, teamID: teamID, teamName: teamName,
            appIDs: scope.includesAppIDs ? appIDs : cached?.appIDs ?? [],
            certificates: scope.includesCertificates ? certificates : cached?.certificates ?? [],
            fetchedAt: fetchedAt,
            appIDQuota: scope.includesAppIDs ? appIDQuota : cached?.appIDQuota,
            appIDsFetchedAt: scope.includesAppIDs ? (appIDsFetchedAt ?? fetchedAt) : cached?.appIDsFetchedAt,
            certificatesFetchedAt: scope.includesCertificates ? (certificatesFetchedAt ?? fetchedAt) : cached?.certificatesFetchedAt
        )
    }

    var usedBundleIDCount: Int {
        Set(appIDs.map { $0.bundleIdentifier.lowercased() }).count
    }

    /// Apple 门户的撤销状态存在传播延迟；任何重新发布到 UI/缓存的清单都必须再次过滤。
    func filteringDismissedCertificates() -> Self {
        Self(
            accountID: accountID,
            teamID: teamID,
            teamName: teamName,
            appIDs: appIDs,
            certificates: certificates.filter {
                CertificateDismissalStore.isDismissed(serialNumber: $0.serialNumber) == false
            },
            fetchedAt: fetchedAt,
            appIDQuota: appIDQuota,
            appIDsFetchedAt: appIDsFetchedAt,
            certificatesFetchedAt: certificatesFetchedAt
        )
    }
}

struct ApplePortalAppIDQuotaSnapshot: Codable, Equatable, Sendable {
    let returnedCount: Int
    let maxQuantity: Int?
    let availableQuantity: Int?
}

struct ApplePortalAppIDSnapshot: Codable, Equatable, Identifiable, Sendable {
    enum ProvisioningProfileState: String, Codable, Equatable, Sendable {
        case available
        case unavailable
    }

    var id: String { identifier }

    let identifier: String
    let name: String
    let bundleIdentifier: String
    let appIDExpirationDate: Date?
    let provisioningProfileName: String?
    let provisioningProfileExpirationDate: Date?
    let provisioningProfileState: ProvisioningProfileState
}

struct ApplePortalCertificateSnapshot: Codable, Equatable, Identifiable, Sendable {
    var id: String { serialNumber }
    let serialNumber: String
    var certificateName: String? = nil
    let machineName: String
    let machineIdentifier: String?
    let hasLocalPrivateKey: Bool
    let expirationDate: Date?

    var displayName: String { machineName }
}

actor ApplePortalInventoryService {
    enum FetchScope: Sendable {
        case appIDs
        case certificates
        case all

        var includesAppIDs: Bool {
            switch self {
            case .appIDs, .all: true
            case .certificates: false
            }
        }

        var includesCertificates: Bool {
            switch self {
            case .certificates, .all: true
            case .appIDs: false
            }
        }
    }
    private let anisetteProvider: any AnisetteProvider
    /// 与签名服务共享的 Team 缓存（2026-10-22）：取 Team 时先查它，
    /// 会话验证刚拉到的团队列表可直接复用，少发一次 `listTeams`。
    /// ⚠️ 只省 Team 标识这一次往返；库存里的证书 / App ID 清单仍逐次真拉 ——
    /// 撤销决策必须用最新远端清单，这条不在缓存范围里。
    private let teamCache: PortalTeamCache

    init(
        anisetteProvider: any AnisetteProvider = AnisetteV3Client(),
        teamCache: PortalTeamCache = PortalTeamCache()
    ) {
        self.anisetteProvider = anisetteProvider
        self.teamCache = teamCache
    }

    func fetchInventory(
        account: AppleAccountRecord,
        secret: AccountSecret,
        scope: FetchScope = .all,
        onAppIDs: (@Sendable (ApplePortalInventory) async -> Void)? = nil
    ) async throws -> ApplePortalInventory {
        do {
            return try await fetchInventoryOnce(account: account, secret: secret, scope: scope, onAppIDs: onAppIDs)
        } catch ALTAppleAPIError.invalidAnisetteData {
            await anisetteProvider.resetProvisioning()
            return try await fetchInventoryOnce(account: account, secret: secret, scope: scope, onAppIDs: onAppIDs)
        }
    }

    private func fetchInventoryOnce(
        account: AppleAccountRecord,
        secret: AccountSecret,
        scope: FetchScope,
        onAppIDs: (@Sendable (ApplePortalInventory) async -> Void)?
    ) async throws -> ApplePortalInventory {
        try Task.checkCancellation()
        let anisette = try await anisetteProvider.fetch()
        let session = AppleAuthenticationDiagnosis.makeAPISession(
            dsid: secret.dsid,
            authToken: secret.authToken,
            anisetteData: anisette,
            usesCompatibleMacIdentity: secret.usesCompatibleMacIdentity,
            xcodeVersion: AppleAccountClient.xcodeVersion
        )
        let altAccount = ALTAccount()
        altAccount.appleID = secret.email
        altAccount.identifier = secret.accountIdentifier

        let teams = try await fetchTeams(account: altAccount, session: session)
        guard let team = teams.first(where: { $0.identifier == account.teamID }) else {
            throw ImportFailure(
                title: "Apple 同步失败",
                reason: "Apple 同步的团队列表中已找不到当前账号保存的 Team ID。",
                recovery: "选择 Team",
                code: "SEAL-AUTH-112c"
            )
        }

        let appIDInventory = scope.includesAppIDs
            ? try await fetchAppIDInventory(team: team, session: session)
            : nil
        let appIDs = appIDInventory?.appIDs ?? []
        let fetchedAt = Date()

        // Apple ID 页面只读取 Apple 返回的 App ID 元数据。
        // 刷新列表绝不能获取或生成 provisioning profile，否则会改变描述文件时间。
        let appSnapshots: [ApplePortalAppIDSnapshot] = appIDs.compactMap { appID in
            guard ApplePortalAppIDPolicy.includes(
                expirationDate: appID.expirationDate,
                fetchedAt: fetchedAt
            ) else {
                return nil
            }
            return ApplePortalAppIDSnapshot(
                identifier: appID.identifier,
                name: Self.displayName(
                    from: appID.name,
                    fallbackBundleIdentifier: appID.bundleIdentifier
                ),
                bundleIdentifier: appID.bundleIdentifier,
                appIDExpirationDate: appID.expirationDate,
                provisioningProfileName: nil,
                provisioningProfileExpirationDate: nil,
                provisioningProfileState: .unavailable
            )
        }

        var sortedAppSnapshots = appSnapshots
        sortedAppSnapshots.sort {
            let result = $0.name.localizedStandardCompare($1.name)
            if result == .orderedSame {
                return $0.bundleIdentifier.localizedStandardCompare($1.bundleIdentifier) == .orderedAscending
            }
            return result == .orderedAscending
        }

        let appIDQuota = appIDInventory.map { inventory in
            ApplePortalAppIDQuotaSnapshot(
                returnedCount: inventory.appIDs.count,
                maxQuantity: inventory.maxQuantity,
                availableQuantity: inventory.availableQuantity
            )
        }
        let appIDsResult = ApplePortalInventory(
            accountID: account.id, teamID: team.identifier, teamName: team.name,
            appIDs: sortedAppSnapshots, certificates: [], fetchedAt: fetchedAt,
            appIDQuota: appIDQuota, appIDsFetchedAt: scope.includesAppIDs ? fetchedAt : nil
        )
        guard scope.includesCertificates else { return appIDsResult }
        // Publish quota before the slower certificate lookup, using the same session.
        if scope.includesAppIDs { await onAppIDs?(appIDsResult) }
        try Task.checkCancellation()
        let certificates = try await fetchCertificates(team: team, session: session)
        let certificatesFetchedAt = Date()

        // 本机私钥判定必须覆盖「当前绑定 + 历史 map」里的每一份 P12：
        // 只看 current 字段会把历史证书误标为「无私钥」，而签名链路其实能经
        // secret.p12(for:) 无感复用它（keychain 按 serial 存着每张自动创建过的证书）。
        let localP12Data = [secret.certificateP12].compactMap { $0 }
            + Array(secret.certificateP12BySerial.values)
        let localP12SerialNumbers = await Task.detached(priority: .utility) {
            var serials = Set<String>()
            for p12 in localP12Data {
                guard let parsed = try? ALTCertificate(p12Data: p12, password: nil) else { continue }
                serials.insert(
                    SigningCertificateSelectionPolicy.normalizedSerialNumber(parsed.serialNumber)
                )
            }
            return serials
        }.value

        let certificateSnapshots = certificates.map { certificate in
            let expirationDate = certificate.data
                .flatMap(X509CertificateValidityReader.validity(from:))?
                .notAfter
            return ApplePortalCertificateSnapshot(
                serialNumber: certificate.serialNumber,
                certificateName: certificate.name,
                machineName: certificate.machineName ?? "Apple Development",
                machineIdentifier: certificate.machineIdentifier,
                hasLocalPrivateKey: localP12SerialNumbers.contains(
                    SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
                ),
                expirationDate: expirationDate
            )
        }

        return ApplePortalInventory(
            accountID: account.id,
            teamID: team.identifier,
            teamName: team.name,
            appIDs: sortedAppSnapshots,
            certificates: certificateSnapshots,
            fetchedAt: certificatesFetchedAt,
            appIDQuota: appIDQuota,
            appIDsFetchedAt: appIDsResult.appIDsFetchedAt,
            certificatesFetchedAt: certificatesFetchedAt
        )
    }

    private static func displayName(
        from rawName: String,
        fallbackBundleIdentifier: String
    ) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return fallbackBundleIdentifier }
        let prefix = "Seal "
        if trimmed.hasPrefix(prefix) {
            let original = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return original.isEmpty ? fallbackBundleIdentifier : original
        }
        return trimmed
    }

    private func fetchTeams(
        account: ALTAccount,
        session: ALTAppleAPISession
    ) async throws -> [ALTTeam] {
        if let cached = await teamCache.cachedTeams(accountIdentifier: account.identifier) {
            return cached.value
        }
        let box: LegacyBox<[ALTTeam]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                    if let teams {
                        callback.resume(returning: LegacyBox(teams))
                    } else {
                        callback.resume(throwing: error ?? URLError(.badServerResponse))
                    }
                }
            }
        }
        await teamCache.store(box.value, accountIdentifier: account.identifier)
        return box.value
    }

    private func fetchCertificates(
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> [ALTX509Certificate] {
        let box: LegacyBox<[ALTX509Certificate]> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certificates, error in
                    if let certificates {
                        callback.resume(returning: LegacyBox(certificates))
                    } else {
                        callback.resume(throwing: error ?? URLError(.badServerResponse))
                    }
                }
            }
        }
        return box.value
    }

    private func fetchAppIDInventory(
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws -> ALTAppIDInventory {
        let box: LegacyBox<ALTAppIDInventory> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.fetchAppIDInventory(for: team, session: session) { inventory, error in
                    if let inventory {
                        callback.resume(returning: LegacyBox(inventory))
                    } else {
                        callback.resume(throwing: error ?? URLError(.badServerResponse))
                    }
                }
            }
        }
        return box.value
    }


}

enum ApplePortalAppIDPolicy {
    static func includes(expirationDate: Date?, fetchedAt: Date) -> Bool {
        guard let expirationDate else { return true }
        return expirationDate > fetchedAt
    }
}
