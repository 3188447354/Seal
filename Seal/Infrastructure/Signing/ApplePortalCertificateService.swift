import Foundation
import UIKit
@preconcurrency import AltSign

struct CreatedCertificateMaterial: Sendable {
    let updatedSecret: AccountSecret
    let serialNumber: String
    let machineIdentifier: String?
    let machineName: String
}

struct ImportedDevelopmentIdentity: Sendable {
    let secret: AccountSecret
    let serial: String
    let inventory: ApplePortalInventory
}

actor ApplePortalCertificateService {
    private let anisetteProvider: any AnisetteProvider
    private let logStore: SealLogStore?
    /// 与签名服务共享的 Team 缓存（2026-10-22）：`context()` 取 Team 时先查它，
    /// 会话验证刚拉到的团队列表可直接复用，少发一次 `listTeams`。
    /// 只省「为拿 Team 标识」的往返；证书清单仍逐次真拉，不受影响。
    private let teamCache: PortalTeamCache

    init(
        anisetteProvider: any AnisetteProvider = AnisetteV3Client(),
        logStore: SealLogStore? = nil,
        teamCache: PortalTeamCache = PortalTeamCache()
    ) {
        self.anisetteProvider = anisetteProvider
        self.logStore = logStore
        self.teamCache = teamCache
    }

    /// Read-only portal operation. An imported certificate belongs to an existing
    /// installation and must never enter the creation/rollback revocation path.
    func developmentIdentity(
        account: AppleAccountRecord, secret: AccountSecret, expectedSerial: String?,
        p12: Data, password: String
    ) async throws -> ImportedDevelopmentIdentity {
        guard account.accountIdentifier == secret.accountIdentifier, !account.teamID.isEmpty else {
            throw Self.importFailure("请重新验证当前 Apple ID。")
        }
        guard !p12.isEmpty, p12.count <= 1_048_576, !password.utf8.contains(0),
              let identity = try? ALTCertificate(p12Data: p12, password: password.isEmpty ? nil : password),
              !identity.privateKey.isEmpty, let data = identity.data,
              let der = X509CertificateValidityReader.normalizedDER(from: data) else {
            throw Self.importFailure("请检查证书密码，或重新选择包含私钥的 P12 文件。")
        }
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        let serial = normalize(identity.serialNumber)
        guard serial != "0", expectedSerial.map({ normalize($0) == serial }) ?? true else {
            throw Self.importFailure("请选择与当前证书序列号一致的 P12 文件。")
        }
        guard SigningCertificateMaterialPolicy.reuseStatus(identity) == .reusable else {
            throw Self.importFailure("请选择已生效且剩余有效期超过 7 天的开发证书。")
        }

        let remote: [ALTX509Certificate]
        do {
            let context = try await context(account: account, secret: secret)
            remote = try await fetchCertificates(team: context.team, session: context.session)
        } catch ALTAppleAPIError.invalidAnisetteData {
            await anisetteProvider.resetProvisioning()
            let context = try await context(account: account, secret: secret)
            remote = try await fetchCertificates(team: context.team, session: context.session)
        }
        try Task.checkCancellation()
        // Only accept the exact leaf from Apple's live development list for this team.
        guard !CertificateDismissalStore.isDismissed(serialNumber: serial),
              let certificate = remote.first(where: { normalize($0.serialNumber) == serial }),
              let remoteData = certificate.data,
              X509CertificateValidityReader.normalizedDER(from: remoteData) == der else {
            throw Self.importFailure("请确认这张开发证书仍有效，且属于当前 Apple ID 的团队。")
        }
        // Rebuild with the portal leaf and the supplied key. OpenSSL checks the key
        // pair while creating the P12. Re-open with the actual signing decoder.
        let pair = ALTCertificate(x509: certificate, privateKey: identity.privateKey)
        guard let stored = try? pair.unencryptedP12Data(),
              let checked = try? ALTCertificate(p12Data: stored, password: nil),
              !checked.privateKey.isEmpty, normalize(checked.serialNumber) == serial,
              checked.data.flatMap(X509CertificateValidityReader.normalizedDER(from:)) == der else {
            throw Self.importFailure("私钥与证书不匹配，请从原 Seal 重新导出。")
        }
        var updated = secret
        updated.storeCertificateMaterial(p12: stored, serialNumber: certificate.serialNumber,
                                         machineIdentifier: certificate.machineIdentifier)
        let snapshots = remote.map { item in
            ApplePortalCertificateSnapshot(
                serialNumber: item.serialNumber, certificateName: item.name,
                machineName: item.machineName ?? "Apple Development", machineIdentifier: item.machineIdentifier,
                hasLocalPrivateKey: SigningCertificateMaterialPolicy.availableCertificate(
                    secret: updated, serialNumber: item.serialNumber
                ) != nil,
                expirationDate: item.data.flatMap(X509CertificateValidityReader.validity(from:))?.notAfter
            )
        }
        let now = Date()
        let inventory = ApplePortalInventory(
            accountID: account.id, teamID: account.teamID, teamName: account.teamName,
            appIDs: [], certificates: snapshots, fetchedAt: now, certificatesFetchedAt: now
        )
        return ImportedDevelopmentIdentity(secret: updated, serial: certificate.serialNumber, inventory: inventory)
    }

    private static func importFailure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "无法导入开发证书", reason: reason, recovery: "重新选择", code: "SEAL-CERT-IMPORT-101")
    }

    func createLocalCertificate(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws -> CreatedCertificateMaterial {
        do {
            return try await createOnce(account: account, secret: secret)
        } catch ALTAppleAPIError.invalidAnisetteData {
            await anisetteProvider.resetProvisioning()
            return try await createOnce(account: account, secret: secret)
        }
    }

    func revokeCertificate(
        serialNumber: String,
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws {
        do {
            try await revokeOnce(
                serialNumber: serialNumber,
                account: account,
                secret: secret
            )
        } catch ALTAppleAPIError.invalidAnisetteData {
            await anisetteProvider.resetProvisioning()
            try await revokeOnce(
                serialNumber: serialNumber,
                account: account,
                secret: secret
            )
        }
    }

    private func createOnce(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws -> CreatedCertificateMaterial {
        let context = try await context(account: account, secret: secret)
        let deviceName = await MainActor.run { UIDevice.current.name }

        let requested: ALTCertificate
        do {
            // ⚠️ **证书轮换路径的「创建证书」也必须过退避重试**（2026-09-17 补）。
            //
            // 它与 `ApplePortalSigningService` 的证书创建是**两条链路**，而「遇 1100 就退避」
            // 这条规则原先只落在签名那条上（本仓第 6 次「规则只覆盖一条链路」）。
            //
            // 为什么这条后果最严重：轮换的顺序是**先 revoke、再创建** ——
            // 撤销成功而创建失败（1100 被当成真过期、直接抛）会让这个账号变成 **0 张证书**，
            // 于是**用它签过的所有 App 立刻打不开**（不崩、不编译失败，只在真机上废掉一堆 App）。
            // 退避重试把「限流」和「真失败」分开：限流等几秒就好了。
            //
            // 判据与间隔**共用** `ApplePortalSigningService` 那一份（不在这里抄一遍）——
            // 两边漂移的话，同一个 1100 会在一条链路上重试、在另一条上直接失败。
            requested = try await withSessionRecovery("创建证书（证书轮换）") {
                try await addCertificate(
                    team: context.team,
                    session: context.session,
                    deviceName: deviceName
                )
            }
        } catch {
            if let failure = CertificateRequestFailurePolicy.requestFailure(error: error, limitCode: "SEAL-CERT-204") {
                // 诊断进日志（2026-10-04）：用户文案不再带"诊断："，根因查日志
                try? await logStore?.append(
                    category: .signing, level: .error,
                    message: "SEAL-CERT-204 底层诊断：\(CertificateRequestFailurePolicy.diagnostic(for: error))",
                    code: "SEAL-CERT-204"
                )
                throw failure
            }
            // ⚠️ 1100（会话被掐断）此前会**原样上抛**，最终落到调用方的通用 catch，
            // 变成「无法完成证书处理 … **没有返回明确失败原因**」+「重新同步证书后确认当前状态」——
            // 既没说清这是限流（不是登录真的失效），也没说清**旧证书已经撤销、
            // 这个账号现在可能没有可用证书**（本仓 R21 / R23 修过同一族的文案问题）。
            //
            // 文案刻意**不假设「一定发生了撤销」**：`createLocalCertificate` 也被设置页的
            // 「创建证书」按钮直接调用，那时没有任何撤销。所以用「若你刚才是在…」表述。
            if ApplePortalSigningService.isSessionExpiredError(error) {
                throw Self.failure(
                    title: "新证书没有创建成功",
                    reason: "Apple 拒绝了本次创建证书的请求（返回「会话已过期」）。"
                        + "这通常是短时间内请求过密触发的限制，不代表登录真的失效 —— "
                        + "退避重试已经试过几次才放弃。\n"
                        + "⚠️ 若你刚才是在「撤销并创建新证书」或证书清理，请注意撤销**已经生效**："
                        + "这个账号现在可能没有可用证书，已装 App 需要重新签名才能续期。",
                    recovery: "先等几分钟再重试创建；若仍失败，到「我的」重新验证这个 Apple ID 后再创建一张证书",
                    code: "SEAL-CERT-233"
                )
            }
            throw error
        }
        do {
            let refreshed = try await fetchCertificates(
                team: context.team,
                session: context.session
            )
            guard let certificate = refreshed.first(where: {
                $0.serialNumber.caseInsensitiveCompare(requested.serialNumber) == .orderedSame
            }) else {
                throw Self.failure(
                    title: "证书创建结果不一致",
                    reason: "Apple 已返回新证书，但重新同步后无法确认该证书。",
                    recovery: "重新同步证书",
                    code: "SEAL-CERT-209"
                )
            }

            let fullCert = ALTCertificate(x509: certificate, privateKey: requested.privateKey)
            guard let p12 = try? fullCert.unencryptedP12Data() else {
                throw Self.failure(
                    title: "无法保存本机证书",
                    reason: "Apple 已创建证书，但 Seal 无法将证书与本机私钥组成 P12。",
                    recovery: "重新同步后重试",
                    code: "SEAL-CERT-202"
                )
            }

            var updatedSecret = secret
            updatedSecret.storeCertificateMaterial(
                p12: p12,
                serialNumber: certificate.serialNumber,
                machineIdentifier: certificate.machineIdentifier
            )

            return CreatedCertificateMaterial(
                updatedSecret: updatedSecret,
                serialNumber: certificate.serialNumber,
                machineIdentifier: certificate.machineIdentifier,
                machineName: certificate.machineName ?? "Apple Development"
            )
        } catch {
            let cleanedUp = await cleanUpNewCertificate(
                serialNumber: requested.serialNumber,
                certificate: requested,
                team: context.team,
                session: context.session,
                account: account,
                secret: secret
            )
            guard cleanedUp else {
                throw Self.failure(
                    title: "证书清理未完成",
                    reason: "签名证书已创建，但后续处理失败；自动撤销该证书也失败，可能残留一个占用名额的证书。",
                    recovery: "请稍后重试",
                    code: "SEAL-CERT-215b"
                )
            }
            if let failure = error as? ImportFailure { throw failure }
            throw error
        }
    }

    private func cleanUpNewCertificate(
        serialNumber: String,
        certificate: ALTCertificate,
        team: ALTTeam,
        session: ALTAppleAPISession,
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async -> Bool {
        if (try? await revoke(certificate.x509, team: team, session: session)) != nil {
            return true
        }
        await anisetteProvider.resetProvisioning()
        guard let refreshedContext = try? await context(account: account, secret: secret),
              let certificates = try? await fetchCertificates(
                  team: refreshedContext.team,
                  session: refreshedContext.session
              ) else {
            return false
        }
        guard let exactCertificate = certificates.first(where: {
            $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            return true
        }
        return (try? await revoke(
            exactCertificate,
            team: refreshedContext.team,
            session: refreshedContext.session
        )) != nil
    }

    private func revokeOnce(
        serialNumber: String,
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws {
        let context = try await context(account: account, secret: secret)
        let certificates = try await fetchCertificates(team: context.team, session: context.session)
        guard let certificate = certificates.first(where: {
            $0.serialNumber.caseInsensitiveCompare(serialNumber) == .orderedSame
        }) else {
            throw Self.failure(
                title: "证书撤销失败",
                reason: "在 Apple 服务器上未找到要撤销的证书（序列号 \(serialNumber)）。",
                recovery: "请在「我的」中重新同步证书状态后重试",
                code: "SEAL-CERT-210a"
            )
        }
        try await revoke(certificate, team: context.team, session: context.session)
    }

    private func context(
        account: AppleAccountRecord,
        secret: AccountSecret
    ) async throws -> (team: ALTTeam, session: ALTAppleAPISession) {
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
            throw Self.failure(
                title: "账号 Team 不一致",
                reason: "Apple 返回的团队列表中已找不到已保存的 Team ID。",
                recovery: "选择 Team",
                code: "SEAL-AUTH-112b"
            )
        }
        return (team, session)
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
                    Self.resume(callback, value: teams, error: error)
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
                    Self.resume(callback, value: certificates, error: error)
                }
            }
        }
        return box.value
    }

    private func addCertificate(
        team: ALTTeam,
        session: ALTAppleAPISession,
        deviceName: String
    ) async throws -> ALTCertificate {
        let box: LegacyBox<ALTCertificate> = try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                continuation in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.addCertificate(
                    machineName: Self.certificateMachineName(deviceName: deviceName),
                    to: team,
                    session: session
                ) { certificate, error in
                    Self.resume(callback, value: certificate, error: error)
                }
            }
        }
        return box.value
    }

    private func revoke(
        _ certificate: ALTX509Certificate,
        team: ALTTeam,
        session: ALTAppleAPISession
    ) async throws {
        try await withAppleTimeout {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let callback = ContinuationBox(continuation)
                ALTAppleAPI.shared.revoke(certificate, for: team, session: session) { success, error in
                    if success {
                        callback.resume()
                    } else {
                        callback.resume(throwing: error ?? URLError(.badServerResponse))
                    }
                }
            }
        }
    }

    /// 遇 Apple 1100（会话被掐断）时退避重试 —— 与 `ApplePortalSigningService` **共用判据与间隔**。
    ///
    /// 刻意只复用 `ApplePortalSigningService` 的两个成员，而**不是**把整段逻辑复制一份：
    /// 复制的部分迟早漂移（「同一条规则两份实现」在本仓已踩过 6 次，见技能）。
    /// 于是两边保证一致的是「**哪些错误值得重试**」（`isSessionExpiredError`）与
    /// 「**退避多久**」（`sessionRecoveryBackoffNanoseconds`）—— 这两项才是会漂移的东西。
    ///
    /// ⚠️ **已知的可观测性缺口**：本服务没有 `logStore`，所以重试**不会写日志**。
    /// 之所以还能接受：重试**成功**时结果本身可见（证书建出来了）；
    /// 重试**耗尽**时错误照旧向上抛，会变成 `SEAL-CERT-227` 那条「证书轮换失败」提示
    /// （已写明后果是「用这些证书签名的 App 现在无法启动」）⇒ 失败仍然看得出来。
    /// 要补日志得给它注入 `SealLogStore`（三个构造点都拿得到），属另一轮改动。
    private func withSessionRecovery<T>(
        _ label: String,
        operation: () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        let delays: [UInt64] = [0] + ApplePortalSigningService.sessionRecoveryBackoffNanoseconds
        for delay in delays {
            if delay > 0 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: delay)
            }
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard ApplePortalSigningService.isSessionExpiredError(error) else { throw error }
                lastError = error
            }
        }
        if let lastError { throw lastError }
        throw ALTAppleAPIError.unknown()
    }

    private static func certificateMachineName(deviceName: String) -> String {
        let sanitizedDevice = deviceName
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let devicePart = sanitizedDevice.isEmpty ? "Device" : String(sanitizedDevice.prefix(18))
        return "Seal-\(devicePart)"
    }
    /// 与签名服务共用 ContinuationBox，防止 AltSign 重复或迟到回调导致二次 resume。
    private static func resume<T>(
        _ callback: ContinuationBox<LegacyBox<T>>,
        value: T?,
        error: Error?
    ) {
        if let value {
            callback.resume(returning: LegacyBox(value))
        } else {
            callback.resume(throwing: error ?? URLError(.badServerResponse))
        }
    }

    private static func failure(
        title: String,
        reason: String,
        recovery: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(title: title, reason: reason, recovery: recovery, code: code)
    }
}
