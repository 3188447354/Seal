import Foundation
import Testing
@testable import Seal

struct SigningCertificateSelectionPolicyTests {
    @Test
    func newSigningUsesCurrentLocallyUsableCertificate() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "REMOTE")
        let app = makeApp(state: .imported)

        #expect(
            try SigningCertificateSelectionPolicy.resolvedSerialNumber(
                for: app,
                account: account
            ) == "LOCAL"
        )
    }

    @Test
    func renewalUsesCurrentLocallyUsableAccountCertificate() throws {
        let account = makeAccount(localSerial: "NEW", selectedSerial: "NEW")
        var app = makeApp(state: .installed)
        app.accountID = account.id
        app.signingTeamID = account.teamID
        app.certificateSerialNumber = "OLD"

        #expect(
            try SigningCertificateSelectionPolicy.resolvedSerialNumber(
                for: app,
                account: account
            ) == "NEW"
        )
    }

    @Test
    func arbitraryRequestedCertificateCannotOverrideLocalCertificate() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        let app = makeApp(state: .imported)

        #expect(
            try SigningCertificateSelectionPolicy.resolvedSerialNumber(
                for: app,
                account: account,
                requestedSerialNumber: "REMOTE"
            ) == "LOCAL"
        )
    }

    @Test
    func localAvailabilityDetectsMissingPrivateKeyForSelectedCertificate() {
        let account = makeAccount(localSerial: nil, selectedSerial: "REMOTE")
        let app = makeApp(state: .imported)

        #expect(
            SigningCertificateSelectionPolicy.localAvailabilityMessage(
                for: app,
                account: account
            ) != nil
        )
    }


    @Test
    func renewalRejectsMissingPreviousTeam() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = account.id
        app.signingTeamID = nil

        #expect(throws: ImportFailure.self) {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
        }
    }

    @Test
    func renewalTeamMismatchRequestsExplicitTeamSelection() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = account.id
        app.signingTeamID = "OTHERTEAM"

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
            Issue.record("Expected Team mismatch failure")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-112")
            #expect(failure.recovery == "使用原开发者团队的 Apple ID 续签，或用当前账号重新签名安装")
        }
    }

    @Test
    func renewalRejectsDifferentAccountAndTeam() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = UUID()
        app.signingTeamID = "ORIGINALTEAM"

        #expect(throws: ImportFailure.self) {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
        }
    }

    /// Seal 自保护：读不到 Seal 的 Team（爱思/其他工具签的包常常取不到 teamIdentifier）
    /// 必须拦截续签，绝不放行——放行会导致跨团队续签、签名身份变更、装完变砖。
    @Test
    func sealRenewalRejectsMissingTeam() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed, isSeal: true)
        app.signingTeamID = nil

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
            Issue.record("Expected missing-team failure for Seal")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-SELF-104")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// Seal 自保护：Team 不匹配必须拦截。爱思签的 Seal 用自己 Apple ID 续签会撞到这里。
    @Test
    func sealRenewalRejectsTeamMismatch() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed, isSeal: true)
        app.signingTeamID = "AISITEAM"

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
            Issue.record("Expected team-mismatch failure for Seal")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-SELF-103")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// Seal 自保护：Team 一致时放行（这是 Seal 自己签的，正常续签路径）。
    @Test
    func sealRenewalAllowsMatchingTeam() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed, isSeal: true)
        app.signingTeamID = account.teamID

        try SigningCertificateSelectionPolicy.validateAccountAndTeam(
            for: app,
            account: account
        )
    }

    // MARK: - 悬空绑定（2026-09-25 真机，构建 37）

    /// 🔴 核心回归：记录里绑的账号**已被删除**（删 Apple ID → 重新添加 ⇒ 账号拿到新 UUID），
    /// 而当前账号与它的 Team 相同 ⇒ 必须**放行**，并如实报出「这是悬空回退」。
    ///
    /// 旧实现用裸的 `boundAccountID == account.id` ⇒ 必抛 `SEAL-AUTH-111`，
    /// 真机现象是「只有 Seal 自己能续签，其他应用一律报 Apple ID 不匹配」。
    @Test
    func danglingBindingFallsBackToSameTeam() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        let danglingAccountID = UUID()
        var app = makeApp(state: .installed)
        app.accountID = danglingAccountID
        app.signingTeamID = account.teamID

        let binding = try SigningCertificateSelectionPolicy.validateAccountAndTeam(
            for: app,
            account: account,
            knownAccountIDs: Set([account.id])
        )

        #expect(binding == .recoveredFromDanglingBinding(previousAccountID: danglingAccountID))
    }

    /// 悬空**不能**成为绕过 Team 判据的后门：Team 不同仍然必须拒绝（换 Team 会让
    /// Bundle ID 前缀 / Keychain 访问组 / App Group 失配）。
    @Test
    func danglingBindingStillRejectsDifferentTeam() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = UUID()
        app.signingTeamID = "OTHERTEAM"

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account,
                knownAccountIDs: Set([account.id])
            )
            Issue.record("Expected Team mismatch failure for dangling binding")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-112")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// **保护不丢**：绑定账号**仍在**账号库里（不是悬空）时，选另一个账号必须拒绝 ——
    /// 哪怕 Team 相同。这正是 `SEAL-AUTH-111` 原本要防的「误用其他账号续签」。
    @Test
    func existingBindingRejectsDifferentAccountEvenWhenTeamMatches() {
        let boundAccount = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        let otherAccount = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = boundAccount.id
        app.signingTeamID = otherAccount.teamID

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: otherAccount,
                knownAccountIDs: Set([boundAccount.id, otherAccount.id])
            )
            Issue.record("Expected Apple ID mismatch for an existing binding")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-111")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// 不提供账号库（`nil`）时**保持旧行为**：悬空也拒绝。
    /// 这条钉住「漏改的调用点不会因此变危险」这个前提 —— 默认值必须是保守的。
    @Test
    func missingAccountLibraryKeepsLegacyRejection() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = UUID()
        app.signingTeamID = account.teamID

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account
            )
            Issue.record("Expected Apple ID mismatch when the account library is unknown")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-111")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// 绑定账号与所选账号一致时，如实报 `.consistent`（调用方据此决定不写回退日志）。
    @Test
    func exactBindingReportsConsistent() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = account.id
        app.signingTeamID = account.teamID

        let binding = try SigningCertificateSelectionPolicy.validateAccountAndTeam(
            for: app,
            account: account,
            knownAccountIDs: Set([account.id])
        )

        #expect(binding == .consistent)
    }

    // MARK: - 缺账号绑定（2026-09-25 真机，构建 43）

    /// 🔴 核心回归：记录里**压根没有**账号绑定 —— 设备端扫回的记录就是这样
    /// （`AppRecordRecovery` 扫回时按 Team 匹配账号，而扫回发生在「配对之后、
    /// 添加 Apple ID 之前」，那一刻账号库还是空的）。当前账号与记录的 Team 相同
    /// ⇒ 必须**放行**，并如实报出「这是缺绑定回退」。
    ///
    /// 旧实现直接抛 `SEAL-AUTH-110`「缺少签名账号记录」⇒ 扫回的记录**永远**续签不了。
    /// 真机日志（构建 43）：`开始续签：Guoguo，Apple ID：sun***@gmail.com` 之后
    /// **立刻**报 110 —— 上游 `RenewalAccountResolver` 已按同 Team 解析成功，是这里又拦下的。
    @Test
    func missingAccountBindingFallsBackToSameTeam() throws {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = nil
        app.signingTeamID = account.teamID

        let binding = try SigningCertificateSelectionPolicy.validateAccountAndTeam(
            for: app,
            account: account,
            knownAccountIDs: Set([account.id])
        )

        #expect(binding == .recoveredFromMissingBinding)
    }

    /// 缺绑定**不能**成为绕过 Team 判据的后门：Team 不同仍然必须拒绝
    /// （换 Team 会让 Bundle ID 前缀 / Keychain 访问组 / App Group 失配）。
    @Test
    func missingAccountBindingStillRejectsDifferentTeam() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = nil
        app.signingTeamID = "OTHERTEAM"

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account,
                knownAccountIDs: Set([account.id])
            )
            Issue.record("Expected Team mismatch failure for a missing binding")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-112")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    /// 既没有账号绑定、**又**没有 Team ⇒ 仍然拒绝（`SEAL-AUTH-113`）。
    /// 放行的前提是「Team 能证明签名身份不变」；两样都没有就无从判断，宁可拒绝。
    @Test
    func missingAccountBindingAndMissingTeamStillRejected() {
        let account = makeAccount(localSerial: "LOCAL", selectedSerial: "LOCAL")
        var app = makeApp(state: .installed)
        app.accountID = nil
        app.signingTeamID = nil

        do {
            try SigningCertificateSelectionPolicy.validateAccountAndTeam(
                for: app,
                account: account,
                knownAccountIDs: Set([account.id])
            )
            Issue.record("Expected missing-team failure when there is no binding either")
        } catch let failure as ImportFailure {
            #expect(failure.code == "SEAL-AUTH-113")
        } catch {
            Issue.record("Expected ImportFailure, got \(error)")
        }
    }

    private func makeAccount(
        localSerial: String?,
        selectedSerial: String?
    ) -> AppleAccountRecord {
        AppleAccountRecord(
            maskedEmail: "s***@example.com",
            accountIdentifier: "account",
            teamID: "TEAMID",
            teamName: "Personal Team",
            isFreeTeam: true,
            status: .verified,
            certificateSerialNumber: localSerial,
            selectedCertificateSerialNumber: selectedSerial,
            lastVerifiedAt: Date()
        )
    }

    private func makeApp(state: AppState, isSeal: Bool = false) -> AppRecord {
        AppRecord(
            originalBundleIdentifier: "com.example.app",
            name: "Example",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: state,
            ipaRelativePath: "Apps/example.ipa",
            isSeal: isSeal,
            importedAt: Date()
        )
    }
}

struct ImportedCertificateInventoryTests {
    private func record(_ serial: String, team: String = "TEAM", key: UInt8 = 1,
                        profiles: [Data] = []) -> ImportedSigningCertificate {
        ImportedSigningCertificate(certificate: Data([key]), privateKey: Data([key, 2]),
                                   profiles: profiles, name: "Distribution", serial: serial,
                                   team: team, expires: .distantFuture)
    }

    private func profile(_ uuid: String, revision: Int = 1) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["UUID": uuid, "Revision": revision],
                                            format: .xml, options: 0)
    }

    @Test func uninstalledCertificateAppCanRestoreTheImportedIdentifier() throws {
        let certificate = record("AA")
        let original = "com.example.original.TEAM000001", fixed = "com.example.paid"
        var app = AppRecord(originalBundleIdentifier: original, name: "示例",
                            version: "1", buildNumber: "1", size: 1, state: .installed,
                            ipaRelativePath: "Apps/Original.ipa", importedAt: Date())
        app.certificateBundleIDDraft = fixed
        app.mappedBundleIdentifier = fixed
        app.preferredBundleIdentifier = fixed
        app.capabilityValidationStatus = AppRecord.importedCertificateValidationStatus
        app.markMissingOnDevice()
        #expect(BundleIDPolicy.isEditable(app))
        var draft = BundleIDEditorDraft(try certificate.targetBundleID(for: app))
        #expect(draft.value == fixed)
        let restored = try #require(draft.originalIDOption(for: app, certificateIDs: [fixed]))
        draft.text = restored
        #expect(draft.value == original)
        #expect(try certificate.targetBundleID(for: app) == fixed)
        app.certificateBundleIDDraft = draft.trimmed
        #expect(try certificate.targetBundleID(for: app) == original)
        #expect(app.preferredBundleIdentifier == nil)
    }

    @Test func explicitCertificateBundleIDIsSeparateFromTheAccountAndLockedUpdates() throws {
        let certificate = record("AA")
        var app = AppRecord(originalBundleIdentifier: "com.example.original", name: "Example",
                            version: "1", buildNumber: "1", size: 1, state: .imported,
                            ipaRelativePath: "Apps/example.ipa", importedAt: Date())
        #expect(try certificate.targetBundleID(for: app) == "com.example.original")
        app.preferredBundleIdentifier = "com.example.account"
        #expect(try certificate.targetBundleID(for: app) == "com.example.original")
        app.certificateBundleIDDraft = "com.example.paid"
        #expect(try certificate.targetBundleID(for: app) == "com.example.paid")
        #expect(try certificate.targetBundleID(for: app, requested: "com.example.new") == "com.example.new")
        #expect(try certificate.targetBundleID(for: app, requested: app.certificateBundleIDDraft) == "com.example.paid")
        #expect(try BundleIDPolicy.targetBundleIdentifier(for: app) == "com.example.account")
        app.mappedBundleIdentifier = "com.example.installed"
        app.replacesInstalledAppID = UUID()
        #expect(!BundleIDPolicy.isEditable(app))
        #expect(try certificate.targetBundleID(for: app, requested: app.certificateBundleIDDraft) == "com.example.installed")
    }

    @Test func pendingCertificatePackageKeepsItsSignedIDUntilExplicitlyEdited() throws {
        let certificate = record("AA")
        var app = AppRecord(originalBundleIdentifier: "com.example.original", name: "Example",
                            version: "1", buildNumber: "1", size: 1, state: .imported,
                            ipaRelativePath: "Apps/example.ipa", importedAt: Date())
        app.preferredBundleIdentifier = "com.example.account"
        app.mappedBundleIdentifier = "com.example.signed"
        app.signedIPARelativePath = "Signed/example.ipa"
        app.signedIPASHA256 = "test"
        app.signedArtifactStatus = .available
        #expect(app.belongsInSignedList)
        #expect(try certificate.targetBundleID(for: app) == "com.example.original")
        app.capabilityValidationStatus = AppRecord.importedCertificateValidationStatus
        #expect(try certificate.targetBundleID(for: app) == "com.example.signed")
        app.certificateBundleIDDraft = "com.example.edited"
        #expect(try certificate.targetBundleID(for: app) == "com.example.edited")
    }

    @Test func differentSerialWithSameNameAndSuffixStaysDistinct() throws {
        let old = record("11ABCDEF")
        let new = record("22ABCDEF", key: 2)
        var inventory = [old]
        let change = try new.merging(into: &inventory)
        #expect(change == .inserted)
        #expect(inventory.count == 2)
        #expect(old.displayName(in: inventory) != new.displayName(in: inventory))
        #expect(old.displayName(in: [old]) == old.name)
        let restored = try JSONDecoder().decode([ImportedSigningCertificate].self, from: JSONEncoder().encode(inventory))
        #expect(ImportedSigningCertificate.preferred(in: restored, selectedID: new.id)?.certificate == new.certificate)
        #expect(ImportedSigningCertificate.preferred(in: restored, selectedID: old.id)?.id == old.id)
        #expect(ImportedSigningCertificate.preferred(in: [old], selectedID: new.id)?.id == old.id)
        #expect(ImportedSigningCertificate.preferred(in: [], selectedID: old.id) == nil)
        #expect(ImportedSigningCertificate.matching(team: old.team, serial: old.serial, in: restored)?.id == old.id)
    }

    @Test func packageIdentityIgnoresOrderDuplicatesAndAlias() throws {
        let primary = try profile("A")
        let other = try profile("B")
        var original = record("00AA", profiles: [primary, other])
        original.name = "Personal"
        var inventory = [original]
        let reordered = record("aa", profiles: [other, primary, other])
        #expect(original.id == reordered.id)
        let result = try reordered.merging(into: &inventory)
        #expect(result == .unchanged)
        #expect(inventory.count == 1)
        #expect(inventory[0].profiles == [primary, other])
        #expect(inventory[0].name == "Personal")
        #expect(ImportedSigningCertificate.preferred(in: inventory, selectedID: "TEAM:AA")?.id == original.id)
    }

    @Test func sameCertificateWithDifferentProfilesStaysSeparate() throws {
        let first = record("00AA", profiles: [try profile("A")])
        let second = record("AA", profiles: [try profile("B")])
        let anotherRevision = record("aa", profiles: [try profile("A", revision: 2)])
        var inventory = [first]
        let change = try second.merging(into: &inventory)
        let next = try anotherRevision.merging(into: &inventory)
        #expect(change == .inserted)
        #expect(next == .inserted)
        #expect(inventory.count == 3)
        #expect(Set(inventory.map(\.id)).count == 3)
        #expect(Set(inventory.map { $0.displayName(in: inventory) }).count == 3)
        #expect(inventory[0].profiles == first.profiles)
        #expect(inventory[1].profiles == second.profiles)
        let saved = try JSONEncoder().encode(inventory)
        let restored = try JSONDecoder().decode([ImportedSigningCertificate].self, from: saved)
        #expect(ImportedSigningCertificate.preferred(in: restored, selectedID: second.id)?.profiles == second.profiles)
        #expect(ImportedSigningCertificate.matchingPackage(in: restored, profileUUIDs: ["b"], savedID: nil)?.id == second.id)
        #expect(ImportedSigningCertificate.matchingPackage(in: restored, profileUUIDs: ["a"], savedID: nil) == nil)
        #expect(ImportedSigningCertificate.matchingPackage(in: restored, profileUUIDs: ["a"], savedID: first.id)?.id == first.id)
        #expect(ImportedSigningCertificate.matchingPackage(in: [anotherRevision], profileUUIDs: ["a"], savedID: first.id) == nil)
    }

    @Test func extensionProfilesAndOlderCombinedRecordsRemainIsolated() throws {
        let main = try profile("main")
        let variant = record("02", profiles: [main])
        let combined = record("02", profiles: [main, try profile("extension")])
        var inventory = [combined]
        let result = try variant.merging(into: &inventory)
        #expect(result == .inserted)
        #expect(inventory[0].profiles.count == 2)
        #expect(ImportedSigningCertificate.matchingPackage(in: inventory, profileUUIDs: ["main"], savedID: nil)?.id == variant.id)
        #expect(ImportedSigningCertificate.matchingPackage(in: inventory, profileUUIDs: ["main", "extension"], savedID: nil)?.id == combined.id)
        #expect(ImportedSigningCertificate.matchingPackage(in: inventory, profileUUIDs: ["main"], savedID: combined.id)?.id == combined.id)
        #expect(ImportedSigningCertificate.matchingPackage(in: inventory, profileUUIDs: [], savedID: nil) == nil)
        #expect(ImportedSigningCertificate.matchingPackage(in: inventory, profileUUIDs: ["missing"], savedID: nil) == nil)
    }

    @Test func identityCollisionCannotReplaceExistingKey() throws {
        let old = record("AAA")
        var inventory = [old]
        #expect(throws: (any Error).self) { _ = try record("0AAA", key: 2).merging(into: &inventory) }
        #expect(inventory[0].privateKey == old.privateKey)
        let otherTeam = record("AAA", team: "OTHER", key: 3)
        let change = try otherTeam.merging(into: &inventory)
        #expect(change == .inserted)
        #expect(inventory.count == 2)
        #expect(old.displayName(in: inventory) != otherTeam.displayName(in: inventory))
    }
}

struct ImportedIPADrawerTests {
    @Test func choices() {
        #expect(ImportedIPACredentialChoice(accounts: 0, certificates: 0) == .addAccount)
        #expect(ImportedIPACredentialChoice(accounts: 1, certificates: 0) == .singleAccount)
        #expect(ImportedIPACredentialChoice(accounts: 0, certificates: 1) == .singleCertificate)
        #expect(ImportedIPACredentialChoice(accounts: 2, certificates: 0).prompt == "请选择签名账号")
        #expect(ImportedIPACredentialChoice(accounts: 0, certificates: 2).prompt == "请选择签名证书")
        #expect(ImportedIPACredentialChoice(accounts: 1, certificates: 1).prompt == "请选择签名账号或证书")
    }

    @Test func onlyDistinctFixedIDsFromActiveProfilesAreSuggested() {
        let now = Date(timeIntervalSince1970: 100)
        let check = PaidCertificateCheck(starts: .distantPast, expires: .distantFuture, profiles: [
            .init(pattern: "com.example.beta", expires: .distantFuture),
            .init(pattern: "com.example.app", expires: .distantFuture),
            .init(pattern: "com.example.beta", expires: .distantFuture),
            .init(pattern: "com.example.expired", expires: now),
            .init(pattern: "com.example.*", expires: .distantFuture),
            .init(pattern: "*", expires: .distantFuture),
            .init(pattern: "com..invalid", expires: .distantFuture),
            .init(pattern: "com.example.space ", expires: .distantFuture)
        ], revocation: .verified)
        #expect(check.fixedBundleIDs(now: now) == ["com.example.app", "com.example.beta"])
        #expect(check.status(bundleID: "com.example.unlisted", now: now) == .valid)
    }

    @Test func noSuggestionsFromUnavailableOrWildcardOnlyCertificates() {
        let now = Date(timeIntervalSince1970: 100)
        func ids(_ pattern: String, revocation: ImportedSigningCertificate.RevocationStatus = .verified,
                 starts: Date = .distantPast, expires: Date = .distantFuture) -> [String] {
            PaidCertificateCheck(starts: starts, expires: expires, profiles: [
                .init(pattern: pattern, expires: .distantFuture)
            ], revocation: revocation).fixedBundleIDs(now: now)
        }
        #expect(ids("com.example.app", revocation: .revoked).isEmpty)
        #expect(ids("com.example.app", starts: .distantFuture).isEmpty)
        #expect(ids("com.example.app", expires: now).isEmpty)
        #expect(ids("*").isEmpty)
        #expect(ids("com.example.*").isEmpty)
    }

    @Test func originalIDOptionOnlyAppearsForADifferentSelectedCertificateID() {
        let app = AppRecord(originalBundleIdentifier: "com.example.original", name: "示例",
                            version: "1", buildNumber: "1", size: 1, state: .imported,
                            ipaRelativePath: "Apps/Original.ipa", importedAt: Date())
        let fixed = "com.example.fixed"
        let ids = [fixed, app.originalBundleIdentifier]
        var draft = BundleIDEditorDraft("  " + fixed + " ")
        #expect(draft.originalIDOption(for: app, certificateIDs: ids) == app.originalBundleIdentifier)
        #expect(draft.originalIDOption(for: app, certificateIDs: []) == nil)
        #expect(draft.originalIDOption(for: app, certificateIDs: ["com.example.other"]) == nil)
        draft.text = app.originalBundleIdentifier
        #expect(draft.originalIDOption(for: app, certificateIDs: ids) == nil)
        draft.text = "com.example.custom"
        #expect(draft.originalIDOption(for: app, certificateIDs: ids) == nil)
    }

    @Test func certificateFillIsExplicitReversibleAndBoundToTheCurrentPackage() {
        let other = "com.example.other", id = "com.example.app"
        let check = PaidCertificateCheck(starts: .distantPast, expires: .distantFuture, profiles: [
            .init(pattern: id, expires: .distantFuture)
        ], revocation: .verified)
        var draft = BundleIDEditorDraft("com.example.original")
        #expect(check.fixedBundleIDs() == [id])
        #expect(draft.value == "com.example.original")
        draft.text = "com.custom."
        draft.fill(id, from: nil)
        draft.fill(other, from: check)
        #expect(draft.value == "com.custom.")
        draft.fill(id, from: check)
        #expect(draft.value == id)
        draft.fill(id, from: check)
        draft.undo()
        #expect(draft.value == "com.custom.")
        #expect(draft.previous == nil)
        draft.fill(id, from: check)
        draft.text = other
        draft.undo()
        #expect(draft.value == other)
        #expect(draft.previous == nil)
    }

    @Test func aMismatchedDraftCanChooseAnotherFixedIDWithoutBypassingValidation() {
        let check = PaidCertificateCheck(starts: .distantPast, expires: .distantFuture, profiles: [
            .init(pattern: "org.example.first", expires: .distantFuture),
            .init(pattern: "org.example.second", expires: .distantFuture)
        ], revocation: .verified)
        var draft = BundleIDEditorDraft("org.example.original")
        #expect(!check.status(bundleID: draft.value).permitsSigning)
        #expect(check.fixedBundleIDs().count == 2)
        draft.fill("org.example.second", from: check)
        #expect(check.status(bundleID: draft.value).permitsSigning)
        draft.fill("org.example.first", from: check)
        draft.undo()
        #expect(draft.value == "org.example.second")
    }

    @Test func singleProfileSystemVerification() {
        let now = Date(timeIntervalSince1970: 100)
        func status(_ result: ImportedSigningCertificate.RevocationStatus,
                    profileExpiry: Date = .distantFuture, expiry: Date = .distantFuture,
                    start: Date = .distantPast, target: String = "com.new.app") -> PaidCertificateCheck.Status {
            PaidCertificateCheck(starts: start, expires: expiry, profiles: [
                .init(pattern: "com.old.*", expires: profileExpiry)
            ], revocation: result).status(bundleID: target, now: now)
        }
        #expect(status(.verified) == .systemVerification)
        #expect(status(.verified).permitsSigning)
        #expect(status(.verified).action == nil)
        #expect(status(.verified, target: "com.old.app") == .valid)
        #expect(status(.verified, profileExpiry: now) == .expired)
        #expect(status(.verified, expiry: now) == .expired)
        #expect(status(.verified, start: .distantFuture) == .future)
        #expect(status(.revoked) == .revoked)
        #expect(status(.unknown) == .unknown)
        #expect(!status(.unknown).permitsSigning)
        #expect(!status(.revoked).permitsSigning)
        #expect(!PaidCertificateCheck.Status.mismatch.permitsSigning)
        #expect(ImportedSigningCertificate.profileCandidates(["com.old"], bundleID: "com.new", pattern: { $0 }) == ["com.old"])
        #expect(ImportedSigningCertificate.profileCandidates(["com.old", "com.other"], bundleID: "com.new", pattern: { $0 }).isEmpty)
    }

    @Test func certificateStates() {
        let now = Date(timeIntervalSince1970: 100)
        func check(_ result: ImportedSigningCertificate.RevocationStatus,
                   starts: Date = .distantPast, expires: Date = .distantFuture) -> PaidCertificateCheck {
            .init(starts: starts, expires: expires, profiles: [
                .init(pattern: "com.old", expires: now),
                .init(pattern: "com.new.*", expires: .distantFuture)
            ], revocation: result)
        }
        #expect(check(.revoked).status(now: now) == .revoked)
        #expect(check(.revoked, expires: now).status(now: now) == .revoked)
        #expect(check(.unknown).status(now: now).action == "重新检测证书")
        #expect(check(.verified, starts: .distantFuture).status(now: now) == .future)
        #expect(check(.verified, expires: now).status(now: now) == .expired)
        #expect(check(.verified).status(bundleID: "com.old", now: now) == .expired)
        #expect(check(.verified).status(bundleID: "com.new.app", now: now) == .valid)
        #expect(check(.verified).status(bundleID: "com.other", now: now) == .mismatch)
    }
}
