import Foundation
import Testing
@testable import Seal

struct SigningCertificateMaterialPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func anotherSealMayHoldTheKeyEvenWithoutLocalReferences() {
        func snapshot(_ days: Double?, local: Bool = false) -> ApplePortalCertificateSnapshot {
            ApplePortalCertificateSnapshot(
                serialNumber: "001ABC", certificateName: "Apple Development", machineName: "Seal",
                machineIdentifier: nil, hasLocalPrivateKey: local,
                expirationDate: days.map { now.addingTimeInterval($0 * 86400) }
            )
        }
        for certificate in [snapshot(nil), snapshot(30), snapshot(7), snapshot(1), snapshot(-1, local: true)] {
            #expect(!SigningCertificateMaterialPolicy.permitsAutomaticCleanup(certificate, now: now))
        }
        #expect(SigningCertificateMaterialPolicy.permitsAutomaticCleanup(snapshot(-1), now: now))
        #expect(SigningCertificateMaterialPolicy.canImport(snapshot(8), now: now))
        #expect(SigningCertificateMaterialPolicy.canImport(snapshot(nil), now: now))
        #expect(!SigningCertificateMaterialPolicy.canImport(snapshot(7), now: now))
        #expect(!SigningCertificateMaterialPolicy.canImport(snapshot(15, local: true), now: now))
    }

    @Test
    func importingDevelopmentCertificatePreservesPreviousKeysAndSession() {
        var secret = AccountSecret(email: "test@example.invalid", accountIdentifier: "test", dsid: "test",
                                   authToken: "session", password: nil)
        secret.storeCertificateMaterial(p12: Data([1]), serialNumber: "001a", machineIdentifier: "first")
        secret.storeCertificateMaterial(p12: Data([2]), serialNumber: "02b", machineIdentifier: "second")
        #expect(secret.p12(for: "1A") == Data([1]))
        #expect(secret.machineIdentifier(for: "1A") == "first")
        #expect(secret.p12(for: "2B") == Data([2]))
        #expect(secret.machineIdentifier(for: "2B") == "second")
        #expect(secret.authToken == "session")
        #expect(secret.password == nil)
    }

    @Test
    func externalSealCanEstablishNewIdentityOnlyForItsRunningTeam() {
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: ["0AA11"], remoteSerials: ["AA11"], localPrivateKeySerials: [], expectedSerialNumber: "AA11"
        ) == "AA11")
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: ["AA11"], remoteSerials: ["AA11", "BB22"], localPrivateKeySerials: [], expectedSerialNumber: "BB22"
        ) == nil)
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: ["0AA11"], remoteSerials: ["AA11"], localPrivateKeySerials: []
        ) == "AA11")
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: false, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: ["AA11"], remoteSerials: ["AA11"], localPrivateKeySerials: []
        ) == nil)
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "OTHER", runningTeamID: "TEAM", runningSerials: ["AA11"], remoteSerials: ["AA11"], localPrivateKeySerials: []
        ) == nil)
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: ["AA11"], remoteSerials: ["AA11"], localPrivateKeySerials: ["0AA11"]
        ) == nil)
        #expect(SigningCertificateMaterialPolicy.externalSealSerial(
            isSeal: true, teamID: "TEAM", runningTeamID: "TEAM", runningSerials: [], remoteSerials: ["AA11"], localPrivateKeySerials: []
        ) == nil)
    }

    @Test
    func lifetimeMustCoverAnEntireNewProfile() {
        let minimum = SigningCertificateMaterialPolicy.minimumRemainingLifetime
        #expect(SigningCertificateMaterialPolicy.reuseStatus(validity: nil, now: now) == .invalidValidity)
        #expect(SigningCertificateMaterialPolicy.reuseStatus(
            validity: X509CertificateValidity(notBefore: now.addingTimeInterval(-100), notAfter: now.addingTimeInterval(minimum)), now: now
        ) == .insufficientLifetime)
        #expect(SigningCertificateMaterialPolicy.reuseStatus(
            validity: X509CertificateValidity(notBefore: now.addingTimeInterval(-100), notAfter: now.addingTimeInterval(minimum + 1)), now: now
        ) == .reusable)
        #expect(SigningCertificateMaterialPolicy.reuseStatus(
            validity: X509CertificateValidity(notBefore: now.addingTimeInterval(100), notAfter: now.addingTimeInterval(minimum + 1000)), now: now
        ) == .invalidValidity)
    }

    /// 快速路径列表命中支：serial 在生效列表 && 剩余寿命 ≥ 7 天才复用（序列号归一化去前导零）。
    @Test
    func fastPathReusesOnlyWhenSerialIsInActiveListAndLifetimeCoversProfile() {
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: ["0AA11", "BB22"], targetSerialNumber: "AA11", reuseStatus: .reusable
        ) == .reuseFromActiveList)
        // 列表里没有目标 serial ⇒ 落慢速路径（不能拿一张没备案的证书配新描述文件）。
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: ["CC33"], targetSerialNumber: "AA11", reuseStatus: .reusable
        ) == .fallThroughToSlowPath)
    }

    /// 列表命中支的 7 天门槛：serial 在列表但寿命不足/日期无效，仍不得复用。
    @Test
    func fastPathListHitStillRequiresFullLifetime() {
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: ["AA11"], targetSerialNumber: "AA11", reuseStatus: .insufficientLifetime
        ) == .fallThroughToSlowPath)
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: ["AA11"], targetSerialNumber: "AA11", reuseStatus: .invalidValidity
        ) == .fallThroughToSlowPath)
    }

    /// 网络回退支：列表拉取失败（remoteSerials == nil），只要本地过 7 天校验就回退复用，
    /// 否则落慢速路径 —— 免费账号临近到期的证书丢给 iOS 会判「尚未验证」闪退。
    @Test
    func fastPathNetworkFallbackStillPassesThroughLifetimeGate() {
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: nil, targetSerialNumber: "AA11", reuseStatus: .reusable
        ) == .reuseLocalWithoutList)
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: nil, targetSerialNumber: "AA11", reuseStatus: .insufficientLifetime
        ) == .fallThroughToSlowPath)
    }

    /// 空列表也视作「不在生效列表」⇒ 落慢速路径，不能拿空列表当网络回退。
    @Test
    func fastPathEmptyListIsNotAFallback() {
        #expect(SigningCertificateMaterialPolicy.fastPathReuseDecision(
            remoteSerials: [], targetSerialNumber: "AA11", reuseStatus: .reusable
        ) == .fallThroughToSlowPath)
    }

    @Test
    func capacityRecoveryRotatesOnlyCertificatesThatCannotCoverANewProfile() {
        let candidates = SigningCertificateMaterialPolicy.rotationCandidates(
            remoteSerialNumbers: ["0AA11", "BB22", "CC33", "DD44"],
            reuseStatusBySerial: [
                "AA11": .reusable,
                "BB22": .insufficientLifetime,
                "CC33": .invalidValidity
            ],
            runningSealSerialNumbers: ["0DD44"]
        )

        #expect(candidates.map(\.serialNumber) == ["CC33", "BB22", "DD44"])
        #expect(candidates.map(\.reason) == [.invalidValidity, .insufficientLifetime, .missingPrivateKey])
    }

    @Test
    func capacityRecoveryKeepsRunningSealCertificateUntilLast() {
        let candidates = SigningCertificateMaterialPolicy.rotationCandidates(
            remoteSerialNumbers: ["SEAL", "ORPHAN"],
            reuseStatusBySerial: [:],
            runningSealSerialNumbers: ["0SEAL"]
        )

        #expect(candidates.map(\.serialNumber) == ["ORPHAN", "SEAL"])
        #expect(candidates.last?.isRunningSealCertificate == true)
    }

    @Test
    func capacityRecoveryStillOffersTheRunningSealCertificateWhenItIsTheOnlyOne() {
        // 🔴 免费团队只有一个活动槽位，而 Seal 自己的证书在覆盖安装后必然丢失本机私钥
        // ⇒ 若把它从候选里剔除，账号就**永久**建不出新证书：构建 47 真机实测，
        // 签任何 App / 续签任何 App 都报 `SEAL-CERT-204b`（3022 名额满），用户「啥也干不了」。
        // ⇒ 它必须**仍在候选里**，只是排在最后（撤销后的恢复由证书轮换子流程负责）。
        let candidates = SigningCertificateMaterialPolicy.rotationCandidates(
            remoteSerialNumbers: ["SEAL"],
            reuseStatusBySerial: [:],
            runningSealSerialNumbers: ["0SEAL"]
        )

        #expect(candidates.isEmpty == false)
        #expect(candidates.map(\.serialNumber) == ["SEAL"])
        #expect(candidates.last?.isRunningSealCertificate == true)
    }

    @Test
    func missingOrCorruptP12DoesNotCountAsLocalPrivateKey() {
        var secret = AccountSecret(email: "test@example.invalid", accountIdentifier: "test", dsid: "test", authToken: "test", password: nil)
        #expect(SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: "AA11") == nil)
        secret.storeCertificateMaterial(p12: Data([0, 1, 2]), serialNumber: "AA11", machineIdentifier: nil)
        #expect(SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: "0AA11") == nil)
    }

    @Test
    func reauthenticationPreservesHistoricalSigningMaterial() {
        var old = AccountSecret(email: "test@example.invalid", accountIdentifier: "test", dsid: "old", authToken: "old", password: "stored-password")
        old.storeCertificateMaterial(p12: Data([1]), serialNumber: "AA11", machineIdentifier: "a")
        old.storeCertificateMaterial(p12: Data([2]), serialNumber: "BB22", machineIdentifier: "b")
        let authenticated = AccountSecret(email: "test@example.invalid", accountIdentifier: "test", dsid: "new", authToken: "new", password: "stored-password")
        let merged = authenticated.preservingSigningMaterial(from: old)
        #expect(merged.authToken == "new")
        #expect(merged.password == "stored-password")
        #expect(merged.p12(for: "0AA11") == Data([1]))
        #expect(merged.p12(for: "BB22") == Data([2]))
        #expect(merged.machineIdentifier(for: "AA11") == "a")
        let other = AccountSecret(email: "other@example.invalid", accountIdentifier: "other", dsid: "new", authToken: "new", password: nil)
        #expect(other.preservingSigningMaterial(from: old).certificateP12BySerial.isEmpty)
    }

    @Test
    func refreshedSessionRetainsPasswordAndHistoricalCertificates() {
        var old = AccountSecret(
            email: "test@example.invalid",
            accountIdentifier: "test",
            dsid: "old",
            authToken: "old",
            password: "stored-password"
        )
        old.storeCertificateMaterial(p12: Data([1]), serialNumber: "AA11", machineIdentifier: "a")
        old.storeCertificateMaterial(p12: Data([2]), serialNumber: "BB22", machineIdentifier: "b")

        let refreshed = old.withNewSession(dsid: "new", authToken: "new")

        #expect(refreshed.dsid == "new")
        #expect(refreshed.authToken == "new")
        #expect(refreshed.password == "stored-password")
        #expect(refreshed.p12(for: "AA11") == Data([1]))
        #expect(refreshed.p12(for: "BB22") == Data([2]))
    }
}

struct SigningMaterialQueueTests {
    private actor Material {
        var requests = 0
        var ready = false

        func prepare() async throws {
            if ready { return }
            requests += 1
            try await Task.sleep(for: .milliseconds(10))
            ready = true
        }
    }

    @Test
    func onlyConfirmedRejectionAllowsANewCreationAttempt() async {
        let round = RenewalCertificateRound()
        let granted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<20 { group.addTask { await round.beginCreation(team: "TEAM1") } }
            var count = 0
            for await result in group where result { count += 1 }
            return count
        }
        #expect(granted == 1)
        #expect(await round.beginCreation(team: "TEAM2"))
        #expect(await round.beginCreation(team: "TEAM1") == false)
        await round.rejectedCreation(team: "TEAM1")
        #expect(await round.beginCreation(team: "TEAM1"))
        #expect(await round.beginCreation(team: "TEAM2") == false)
    }

    @Test
    func cancelledWaiterCannotStartSigningOrBlockTheNextTask() async throws {
        let queue = SigningMaterialQueue()
        let id = UUID()
        let waiting = try await queue.withAccess(id) {
            let task = Task { try await queue.withAccess(id) { 1 } }
            try await Task.sleep(for: .milliseconds(10))
            task.cancel()
            return task
        }
        do {
            _ = try await waiting.value
            Issue.record("取消后仍然开始签名")
        } catch is CancellationError {}
        let next = try await queue.withAccess(id) { 2 }
        #expect(next == 2)
    }

    @Test
    func simultaneousFallbacksShareOneCreation() async throws {
        let queue = SigningMaterialQueue()
        let material = Material()
        let id = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await queue.withAccess(id) { try await material.prepare() }
                }
            }
            try await group.waitForAll()
        }
        #expect(await material.requests == 1)
    }

    @Test
    func capacityErrorsDoNotCrossAccountsOrRounds() async throws {
        let queue = SigningMaterialQueue()
        let id = UUID()
        let other = UUID()
        try await RenewalCertificateRound.$current.withValue(RenewalCertificateRound()) {
            for _ in 0..<2 {
                do {
                    try await queue.withAccess(id) {
                        if await RenewalCertificateRound.current?.limit(for: id) != nil {
                            Issue.record("重复申请")
                        }
                        throw ImportFailure(title: "额度", reason: "额度", recovery: "好", code: "SEAL-CERT-204b")
                    }
                } catch let failure as ImportFailure {
                    #expect(failure.code == "SEAL-CERT-204b")
                }
            }
            let result = try await queue.withAccess(other) { 7 }
            #expect(result == 7)
        }
        let result = try await RenewalCertificateRound.$current.withValue(RenewalCertificateRound()) {
            try await queue.withAccess(id) { 8 }
        }
        #expect(result == 8)
    }

    @Test
    func unknownCreationResultBlocksFurtherWritesButAppErrorsDoNot() async {
        let round = RenewalCertificateRound()
        let id = UUID()
        for code in ["SEAL-PROFILE-335", "SEAL-CERT-209d"] {
            await round.record(ImportFailure(title: "", reason: "", recovery: "", code: code), for: id)
            let failure = await round.limit(for: id)
            #expect((failure != nil) == (code == "SEAL-CERT-209d"))
        }
    }

    @Test
    func missingKeysAndOtherInstancesNeverAuthorizeDirectRotation() {
        for own in [false, true] {
            for reason in [SigningCertificateRotationReason.missingPrivateKey, .invalidValidity, .insufficientLifetime] {
                let candidate = SigningCertificateRotationCandidate(
                    serialNumber: "ABCD", reason: reason, isRunningSealCertificate: own
                )
                #expect(candidate.permitsDirectRotation == (own && reason != .missingPrivateKey))
            }
        }
    }
}
