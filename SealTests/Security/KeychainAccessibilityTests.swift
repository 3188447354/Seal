import Foundation
import LocalAuthentication
import Security
import Testing
@testable import Seal

/// 钉住「锁屏下后台续签」的必要条件：钥匙串条目必须**锁屏可读**，且升级前写入的旧条目
/// 会被迁移过去。
///
/// 真机上的实际 OSStatus 取不到（日志里一度只剩 `Seal.KeychainError 1`），所以归类与
/// 「什么时候算迁完」这两条判据必须落成纯函数在这里钉死。
struct KeychainAccessibilityTests {
    @Test
    func accessibilityIsReadableWhileLocked() {
        // 只有「首次解锁后可读」在锁屏时仍可读；`WhenUnlocked` 会让后台续签直接失败。
        #expect(
            SealKeychainAccessibility.value as String
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleWhenUnlocked as String
        )
        // 保留 `ThisDeviceOnly`：口令与私钥不随 iCloud 钥匙串同步（AGENTS.md §4）。
        // ⚠️ 不能拿 `as String` 去 `contains("ThisDeviceOnly")` —— 这些常量的字符串值
        // 是 `cku` / `ck` 这类短码，不含长名。用「与不带 ThisDeviceOnly 的变体不相等」来钉。
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleAfterFirstUnlock as String
        )
    }

    @Test
    func servicesCoverAllKeychainStores() {
        #expect(SealKeychainServices.all == [
            "com.mjorb.seal.account",
            "com.mjorb.seal.anisette-v3",
            "com.mjorb.seal.anisette-v3.remote"
        ])
        // 迁移是按 service 逐个改的 —— 漏一个 service 就等于漏一个 store。
        #expect(SealKeychainServices.all.contains(SealKeychainServices.accountVault))
        #expect(SealKeychainServices.all.contains(SealKeychainServices.anisetteProvisioning))
        #expect(SealKeychainServices.all.contains(SealKeychainServices.remoteAnisetteProvisioning))
    }

    @Test
    func classifiesStatusIntoOutcomes() {
        #expect(KeychainAccessibilityMigrator.classify(errSecSuccess) == .updated)
        #expect(KeychainAccessibilityMigrator.classify(errSecItemNotFound) == .nothingToDo)
        #expect(KeychainAccessibilityMigrator.classify(errSecInteractionNotAllowed) == .deviceLocked)
        #expect(KeychainAccessibilityMigrator.classify(errSecAuthFailed) == .failed(errSecAuthFailed))
    }

    @Test
    func marksCompletedOnlyWhenSomethingChangedWithoutBlockOrFailure() {
        // 全新安装 / 用户还没加账号：什么都没改 ⇒ 不落标记（下次启动再看一眼，无副作用）。
        #expect(
            KeychainAccessibilityMigrationSummary(outcomes: [:]).shouldMarkCompleted == false
        )
        // 🔴 关键一条：设备锁着时 `SecItemUpdate` 有可能返回 `errSecItemNotFound`
        // （条目在锁屏下不可见）⇒ 全 `.nothingToDo`。若把它当「迁完了」，
        // 修复就会静默失效（永远不再重试）。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .nothingToDo,
                    SealKeychainServices.anisetteProvisioning: .nothingToDo
                ]
            ).shouldMarkCompleted == false
        )
        // 至少改过一项、且没有锁定/失败 ⇒ 完成。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .nothingToDo
                ]
            ).shouldMarkCompleted
        )
        // 有一项被锁定 ⇒ 不完成，等下次解锁后补做。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .deviceLocked
                ]
            ).shouldMarkCompleted == false
        )
        // 有一项失败 ⇒ 不完成。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .failed(errSecAuthFailed)
                ]
            ).shouldMarkCompleted == false
        )
    }

    @Test
    func summaryReportsBlockedAndFailureSeparately() {
        let locked = KeychainAccessibilityMigrationSummary(
            outcomes: [SealKeychainServices.accountVault: .deviceLocked]
        )
        #expect(locked.isBlocked)
        #expect(locked.hasFailure == false)

        let failed = KeychainAccessibilityMigrationSummary(
            outcomes: [SealKeychainServices.accountVault: .failed(errSecAuthFailed)]
        )
        #expect(failed.isBlocked == false)
        #expect(failed.hasFailure)
    }

    @Test
    func keychainErrorExposesRealStatusInsteadOfAlwaysOne() {
        let error = KeychainError(status: errSecInteractionNotAllowed)
        let nsError = error as NSError
        // 🔴 之前这里是 domain=`Seal.KeychainError`、code 恒为 1、文案是系统默认 ——
        // 真机日志只剩一句 `Seal.KeychainError 1`，分不清「设备锁定」和「条目不存在」。
        #expect(nsError.domain == "Seal.KeychainError")
        #expect(nsError.code == Int(errSecInteractionNotAllowed))
        #expect(nsError.localizedDescription.contains("锁定"))

        let missing = KeychainError(status: errSecItemNotFound) as NSError
        #expect(missing.code == Int(errSecItemNotFound))
        #expect(missing.localizedDescription.contains("没有这一项"))
    }
}

/// 仅用合成条目模拟 Security 返回值，不访问测试设备的真实钥匙串。
struct SelfUpdateKeychainTests {
    private final class Store {
        typealias Query = KeychainPasswordItems.Query
        let template = "TEAM000001.*"
        var service = SealKeychainServices.accountVault
        var account = "example"
        let target = SignedAppAccessIdentity(applicationIdentifier: "TEAM000001.com.example.seal",
                                             keychainAccessGroups: ["TEAM000001.com.example.seal", "TEAM000001.shared"])
        var rows: [Query] = []
        var original = Data([1, 2])
        var destination: Data?
        var reads = 0
        var adds = 0
        var fail: SelfAccessMismatch.KeychainStep?
        var alteredAccount = false
        var corruptWrite = false
        var sourceControl: SecAccessControl?
        var destinationAttributes: Query?
        var lastInsert: Query?
        var readStatus: OSStatus?

        func row(_ group: String, ref: UInt8 = 1) -> Query {
            [kSecAttrService as String: service, kSecAttrAccount as String: account,
             kSecAttrAccessGroup as String: group, kSecValuePersistentRef as String: Data([ref]),
             kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        }

        func run() throws {
            let items = KeychainPasswordItems(copyMatching: { query in
                #expect((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
                if query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                    #expect(query[kSecReturnData as String] == nil)
                    #expect(query[kSecReturnAttributes as String] as? Bool == true)
                    #expect(query[kSecReturnPersistentRef as String] as? Bool == true)
                    if self.fail == .inventory { throw KeychainError(status: errSecParam) }
                    if self.rows.isEmpty { throw KeychainError(status: errSecItemNotFound) }
                    return self.rows
                }
                #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
                #expect(query[kSecReturnData as String] as? Bool == true)
                #expect(query[kSecReturnAttributes as String] as? Bool == true)
                if let ref = query[kSecValuePersistentRef as String] as? Data {
                    self.reads += 1
                    if self.fail == .read { throw KeychainError(status: errSecItemNotFound) }
                    if let status = self.readStatus { throw KeychainError(status: status) }
                    var item = try #require(self.rows.first { $0[kSecValuePersistentRef as String] as? Data == ref })
                    if self.alteredAccount { item[kSecAttrAccount as String] = "other" }
                    if let control = self.sourceControl { item[kSecAttrAccessControl as String] = control }
                    item[kSecValueData as String] = self.original
                    return item
                }
                #expect(query[kSecAttrAccessGroup as String] as? String == self.target.applicationIdentifier)
                if self.fail == .verify { throw KeychainError(status: errSecInteractionNotAllowed) }
                var item = self.destinationAttributes ?? self.row(self.target.applicationIdentifier, ref: 2)
                let bytes = try #require(self.destination)
                item[kSecValueData as String] = bytes
                return item
            }, add: { insert in
                self.adds += 1
                self.lastInsert = insert
                #expect(insert[kSecAttrAccessGroup as String] as? String == self.target.applicationIdentifier)
                #expect((insert[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
                if insert[kSecAttrAccessControl as String] != nil {
                    #expect(insert[kSecAttrAccessible as String] == nil)
                } else {
                    #expect(insert[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
                }
                #expect(insert[kSecAttrSynchronizable as String] as? Bool == false)
                if self.fail == .add { return errSecMissingEntitlement }
                if self.destination != nil { return errSecDuplicateItem }
                if self.destinationAttributes == nil { self.destinationAttributes = insert }
                self.destination = self.corruptWrite ? Data([0]) : insert[kSecValueData as String] as? Data
                return errSecSuccess
            })
            try items.preserve(service: service, template: template, target: target)
        }
    }

    @Test
    func sameAccountInDifferentGroupsIsReadByReference() throws {
        let store = Store()
        let original = store.row(store.template)
        let current = store.row(store.target.applicationIdentifier, ref: 2)
        let items = KeychainPasswordItems(copyMatching: { query in
            let ref = try #require(query[kSecValuePersistentRef as String] as? Data)
            var result = ref == Data([1]) ? original : current
            result[kSecValueData as String] = ref
            return result
        }, add: { _ in
            Issue.record("读取条目不应触发写入")
            return errSecParam
        })
        let currentValue = try items.read(current)
        let originalValue = try items.read(original)
        #expect(currentValue == Data([2]))
        #expect(originalValue == Data([1]))
    }

    @Test
    func onlyCopiesTemplateItemsAndCanRepeat() throws {
        let store = Store()
        try store.run()
        store.rows = [store.row(store.target.applicationIdentifier, ref: 2), store.row("TEAM000001.shared", ref: 3)]
        try store.run()
        #expect(store.reads == 0 && store.adds == 0)
        store.rows.append(store.row(store.template))
        try store.run()
        try store.run()
        #expect(store.reads == 2)
        #expect(store.destination == store.original)
    }

    @Test
    func distinguishesStatusAndRetriesAfterPartialCopy() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        for (step, status) in [(SelfAccessMismatch.KeychainStep.inventory, errSecParam),
                               (.read, errSecItemNotFound), (.add, errSecMissingEntitlement),
                               (.verify, errSecInteractionNotAllowed)] {
            store.fail = step
            #expect(throws: SelfAccessMismatch.keychain(step, status)) { try store.run() }
        }
        #expect(store.destination == store.original)
        store.fail = nil
        try store.run()
        #expect(store.destination == store.original)
    }

    @Test
    func rejectsChangedOrProtectedSourcesBeforeAdding() {
        let store = Store()
        store.rows = [store.row("TEAM000002.shared")]
        #expect(throws: SelfAccessMismatch.keychain(.unexpectedGroup)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = "protected"
        #expect(throws: SelfAccessMismatch.keychain(.protectedItem)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.alteredAccount = true
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecDecode)) { try store.run() }
        #expect(store.adds == 0)
    }

    @Test
    func normalControlIsPreservedWithOrWithoutSeparateAccessibility() throws {
        for hasLevel in [true, false] {
            let store = Store()
            let level = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let original = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
            let returned = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
            var source = store.row(store.template)
            if !hasLevel { source[kSecAttrAccessible as String] = nil }
            source[kSecAttrAccessControl as String] = original
            store.rows = [source]
            var verified = store.row(store.target.applicationIdentifier, ref: 2)
            verified[kSecAttrAccessControl as String] = returned
            store.destinationAttributes = verified
            store.fail = .verify
            #expect(throws: SelfAccessMismatch.keychain(.verify, errSecInteractionNotAllowed)) { try store.run() }
            store.fail = nil
            let value = try #require(store.lastInsert?[kSecAttrAccessControl as String])
            #expect(CFEqual(value as CFTypeRef, original))
            #expect(store.lastInsert?[kSecAttrAccessible as String] == nil)
            #expect(store.destination == store.original)
            try store.run()
            #expect(store.destination == store.original)
        }
    }

    @Test
    func neverDowngradesOrSilentlySkipsAuthentication() throws {
        let store = Store()
        let control = try #require(SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .userPresence, nil
        ))
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = control
        store.readStatus = errSecInteractionNotAllowed
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecInteractionNotAllowed)) { try store.run() }
        #expect(store.adds == 0)
        store.readStatus = nil
        store.fail = .add
        #expect(throws: SelfAccessMismatch.keychain(.add, errSecMissingEntitlement)) { try store.run() }
        #expect(store.adds == 1)
        #expect(store.lastInsert?[kSecAttrAccessible as String] == nil)
        #expect(store.destination == nil)
    }

    @Test
    func refusesChangedProtectionEvenForMatchingData() throws {
        let store = Store()
        let level = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let ordinary = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
        let protected = try #require(SecAccessControlCreateWithFlags(nil, level, .userPresence, nil))
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = ordinary
        store.sourceControl = protected
        #expect(throws: SelfAccessMismatch.keychain(.sourceProtectionChanged)) { try store.run() }
        #expect(store.adds == 0)
        store.sourceControl = nil
        store.destination = store.original
        var destination = store.row(store.target.applicationIdentifier, ref: 2)
        for control in [protected, nil] {
            destination[kSecAttrAccessControl as String] = control
            store.destinationAttributes = destination
            #expect(throws: SelfAccessMismatch.keychain(.destinationProtectionChanged)) { try store.run() }
            #expect(store.destination == store.original)
        }
        store.rows[0][kSecAttrAccessControl as String] = nil
        destination[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        store.destinationAttributes = destination
        #expect(throws: SelfAccessMismatch.keychain(.destinationProtectionChanged)) { try store.run() }
    }

    @Test
    func rejectsUnverifiableMetadataAndWrongDestination() {
        let store = Store()
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccount as String] = nil
        #expect(throws: SelfAccessMismatch.keychain(.missingAccount)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessible as String] = nil
        #expect(throws: SelfAccessMismatch.keychain(.missingProtection)) { try store.run() }
        #expect(store.reads == 0 && store.adds == 0)
        store.rows = [store.row(store.template)]
        store.destinationAttributes = store.row(store.template)
        #expect(throws: SelfAccessMismatch.keychain(.verify)) { try store.run() }
    }

    @Test
    func missingReferenceOrCorruptWriteDoesNotPass() {
        let store = Store()
        store.rows = [store.row(store.template)]
        store.rows[0].removeValue(forKey: kSecValuePersistentRef as String)
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecDecode)) { try store.run() }
        #expect(store.reads == 0 && store.adds == 0)
        store.rows = [store.row(store.template)]
        store.corruptWrite = true
        #expect(throws: SelfAccessMismatch.keychain(.verify)) { try store.run() }
    }

    @Test
    func onlyAllowsReencodedProvisioningForItsOwnService() throws {
        let store = Store()
        store.account = "provisioning"
        store.service = SealKeychainServices.remoteAnisetteProvisioning
        store.rows = [store.row(store.template)]
        store.original = Data(#"{"identifier":"test","adiPB":"fixture"}"#.utf8)
        store.destination = Data(#"{"adiPB":"fixture","identifier":"test"}"#.utf8)
        try store.run()
        let original = store.original
        store.original = Data(#"{"identifier":"other","adiPB":"fixture"}"#.utf8)
        #expect(throws: SelfAccessMismatch.keychain(.provisioningState)) { try store.run() }
        store.original = Data(#"{"identifier":"test","adiPB":"fixture","extra":"value"}"#.utf8)
        #expect(throws: SelfAccessMismatch.keychain(.provisioningState)) { try store.run() }
        store.original = original
        store.service = "test.opaque-key"
        store.rows = [store.row(store.template)]
        #expect(throws: SelfAccessMismatch.keychain(.conflict)) { try store.run() }
    }

    @Test
    func acceptsAdditionalIssuancesOnlyWithIntactHistory() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        let source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "fixture", password: nil, certificateP12BySerial: ["1": Data([4])],
                                   certificateMachineIdentifierBySerial: ["1": "old"])
        store.original = try JSONEncoder().encode(source)
        try store.run()
        var issued = source
        issued.storeCertificateMaterial(p12: Data([5]), serialNumber: "02", machineIdentifier: "new")
        let saved = try JSONEncoder().encode(issued)
        store.destination = saved
        try store.run()
        #expect(store.destination == saved)

        var changed = issued
        changed.certificateP12BySerial["1"] = nil
        var incomplete = issued
        incomplete.certificateP12BySerial["2"] = nil
        var replaced = source
        replaced.storeCertificateMaterial(p12: Data([9]), serialNumber: "01", machineIdentifier: "new")
        var extra = issued
        extra.storeCertificateMaterial(p12: Data([7]), serialNumber: "03", machineIdentifier: nil)
        let refreshed = try JSONEncoder().encode(issued.withNewSession(dsid: source.dsid, authToken: "changed"))
        store.destination = refreshed
        try store.run()
        #expect(store.destination == refreshed)
        let expanded = try JSONEncoder().encode(extra)
        store.destination = expanded
        try store.run()
        #expect(store.destination == expanded)
        var invalidSerial = issued
        invalidSerial.storeCertificateMaterial(p12: Data([6]), serialNumber: "000", machineIdentifier: nil)
        var empty = issued
        empty.storeCertificateMaterial(p12: Data(), serialNumber: "04", machineIdentifier: nil)
        for conflict in [changed, incomplete, replaced, invalidSerial, empty] {
            let existing = try JSONEncoder().encode(conflict)
            store.destination = existing
            #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
            #expect(store.destination == existing)
        }
    }

    @Test(arguments: [true, false])
    func firstRenewalCanTakeOverWithAnotherLocalSignerAndThenUseProfileRenewal(alreadyHeld: Bool) throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        var source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "old", password: nil, certificateSerialNumber: "A")
        if alreadyHeld {
            source.certificateP12BySerial["0B"] = Data([1])
        }
        store.original = try JSONEncoder().encode(source)
        var local = source.withNewSession(dsid: source.dsid, authToken: "new")
        if alreadyHeld {
            local = try #require(local.activated(for: "B", machineIdentifier: "local"))
        } else {
            local.storeCertificateMaterial(p12: Data([1]), serialNumber: "0B", machineIdentifier: "local")
        }
        let saved = try JSONEncoder().encode(local)
        store.destination = saved
        func installed(_ serial: String, access: SignedAppAccessIdentity) -> InstalledIdentity {
            InstalledIdentity(
                bundleURL: URL(fileURLWithPath: "/Example.app"), version: "1", buildNumber: "1",
                targets: [SignedTargetIdentity(
                    kind: .mainApp, bundleIdentifier: "com.example.seal", teamIdentifier: "TEAM000001",
                    applicationIdentifier: access.applicationIdentifier, profileUUID: "test-profile",
                    profileExpirationDate: .distantFuture, signerSerialNumber: serial,
                    signerCertificateSHA256: "test-" + serial, status: .complete, signedAccessIdentity: access
                )], readErrors: []
            )
        }
        func state(_ installed: InstalledIdentity, secret: AccountSecret) -> SelfManagementState {
            let signer = installed.mainTarget?.signerSerialNumber ?? ""
            let hasKey = LocalSigningCertificateLookup.hasMatchingPrivateKey(serialNumber: signer, in: [secret]) {
                $0.p12(for: $1) == Data([1])
            }
            return SelfManagementStateResolver.resolve(
                identity: installed, pendingTransaction: nil, signerHasLocalPrivateKey: hasKey
            )
        }
        let running = installed("A", access: SignedAppAccessIdentity(
            applicationIdentifier: store.target.applicationIdentifier, keychainAccessGroups: [store.template, "TEAM000001.shared"]
        ))
        let replaced = installed("B", access: store.target)
        let id = UUID()
        let candidate = CandidateIdentity.matching(replaced, transactionID: id)
        #expect(state(running, secret: local) == .externalBootstrap)
        for _ in 0..<2 {
            let mismatch = candidate.mainAppAccessMismatch(from: running, verifyTemplate: { access in
                try store.run()
                return try #require(access.desktopTemplateReplacement)
            })
            #expect(mismatch == nil)
        }
        #expect(store.reads == 2)
        #expect(store.destination == saved)
        var transaction = SelfReplacementTransaction.make(
            id: id, accountID: UUID(), preparedProcessID: UUID(), installedBefore: running,
            candidate: candidate, signedIPARelativePath: "Apps/Seal/Signed.ipa"
        )
        transaction.phase = .awaitingReplacementConfirmation
        #expect(SelfReplacementPolicy.reconcile(
            transaction: transaction, running: replaced, currentProcessID: UUID(),
            preparedProcessID: transaction.preparedProcessID
        ) == .settle)
        let reloaded = try JSONDecoder().decode(AccountSecret.self, from: #require(store.destination))
        #expect(state(replaced, secret: reloaded) == .selfManaged)
        #expect(reloaded.p12(for: "A") == nil)
        #expect(!SelfSigningBootstrapPolicy.requiresFullResign(
            isSeal: true, signerSerialNumber: "B", signerHasLocalPrivateKey: reloaded.p12(for: "B") == Data([1])
        ))
    }

    @Test
    func equivalentLoginAndSerialSpellingsSurviveRefreshButConflictingAliasesDoNot() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        let source = AccountSecret(email: "User@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "old", password: nil, certificateP12BySerial: ["00ab": Data([4])],
                                   certificateMachineIdentifierBySerial: ["00ab": "machine"])
        #expect(source.p12(for: "AB") == Data([4]))
        #expect(source.machineIdentifier(for: "AB") == "machine")
        var removed = source
        removed.removeStoredCertificateMaterial(serialNumber: "AB")
        #expect(removed.p12(for: "00ab") == nil)
        #expect(removed.machineIdentifier(for: "00ab") == nil)
        store.original = try JSONEncoder().encode(source)
        var newer = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                  authToken: "refreshed", password: "fixture")
        newer.storeCertificateMaterial(p12: Data([4]), serialNumber: "AB", machineIdentifier: "machine")
        let saved = try JSONEncoder().encode(newer)
        store.destination = saved
        try store.run()
        #expect(store.destination == saved)
        newer.certificateP12BySerial["0ab"] = Data([7])
        store.destination = try JSONEncoder().encode(newer)
        #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
    }

    @Test
    func repeatedPreflightKeepsRefreshedSessionAndReusedCertificate() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        var source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "first", password: "fixture")
        source.storeCertificateMaterial(p12: Data([1]), serialNumber: "01", machineIdentifier: "old")
        source.storeCertificateMaterial(p12: Data([2]), serialNumber: "0B", machineIdentifier: "second")
        store.original = try JSONEncoder().encode(source)
        try store.run()
        let session = source.withNewSession(dsid: source.dsid, authToken: "next", usesCompatibleMacIdentity: true)
        let switched = try #require(source.activated(for: "1", machineIdentifier: nil))
        let both = try #require(session.activated(for: "1", machineIdentifier: nil))
        for newer in [session, switched, both] {
            let saved = try JSONEncoder().encode(newer)
            store.destination = saved
            try store.run()
            try store.run()
            #expect(store.destination == saved)
        }
        var changedKey = both
        changedKey.storeCertificateMaterial(p12: Data([7]), serialNumber: "001", machineIdentifier: "old")
        var changedMachine = both
        changedMachine.storeCertificateMaterial(p12: Data([1]), serialNumber: "1", machineIdentifier: "different")
        var dropped = both
        dropped.removeStoredCertificateMaterial(serialNumber: "B")
        var inconsistent = both
        inconsistent.certificateP12BySerial["1"] = Data([9])
        for conflict in [changedKey, changedMachine, dropped, inconsistent] {
            let saved = try JSONEncoder().encode(conflict)
            store.destination = saved
            #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
            #expect(store.destination == saved)
        }
    }

    @Test
    func requiresArchivingLegacyCurrentKeyWhenChangingCertificates() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        let source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "fixture", password: nil, certificateP12: Data([4]),
                                   certificateSerialNumber: "0a", certificateMachineIdentifier: "old",
                                   certificateP12BySerial: ["2": Data([5])])
        store.original = try JSONEncoder().encode(source)
        let activated = try #require(source.activated(for: "2", machineIdentifier: nil))
        #expect(activated.p12(for: "A") == Data([4]))
        #expect(activated.machineIdentifier(for: "A") == "old")
        store.destination = try JSONEncoder().encode(activated)
        try store.run()
        var lost = activated
        lost.removeStoredCertificateMaterial(serialNumber: "A")
        store.destination = try JSONEncoder().encode(lost)
        #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
        var inconsistent = source
        inconsistent.certificateP12BySerial["A"] = Data([8])
        #expect(inconsistent.activated(for: "2", machineIdentifier: nil) == nil)
        var saved = source
        saved.storeCertificateMaterial(p12: Data([5]), serialNumber: "02", machineIdentifier: "new")
        store.destination = try JSONEncoder().encode(saved)
        try store.run()
        #expect(saved.p12(for: "A") == Data([4]))
        #expect(saved.machineIdentifier(for: "A") == "old")
        saved.certificateMachineIdentifierBySerial.removeValue(forKey: "A")
        store.destination = try JSONEncoder().encode(saved)
        #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
    }

    @Test
    func rejectsIdentityChangesLostLoginAndUnknownAccountData() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        let source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "first", password: "fixture")
        store.original = try JSONEncoder().encode(source)
        let original = try #require(JSONSerialization.jsonObject(with: store.original) as? [String: Any])
        let cases: [(String, String?, SelfAccessMismatch.KeychainStep)] = [
            ("email", "other@example.invalid", .accountIdentity), ("dsid", "1", .accountIdentity),
            ("accountIdentifier", "other", .accountIdentity), ("password", nil, .accountSession),
            ("password", "different", .accountSession), ("authToken", " ", .accountSession),
            ("futureField", "other", .accountFormat), ("dsid", nil, .accountFormat)
        ]
        for (key, value, step) in cases {
            var changed = original
            changed["authToken"] = "refreshed"
            changed[key] = value
            let saved = try JSONSerialization.data(withJSONObject: changed)
            store.destination = saved
            #expect(throws: SelfAccessMismatch.keychain(step)) { try store.run() }
            #expect(store.destination == saved)
        }
    }

    @Test
    func conflictsOnlyExposeCategoriesAndKeepManualRecovery() {
        let categories: [SelfAccessMismatch.KeychainStep] = [
            .accountFormat, .accountIdentity, .accountSession, .certificateHistory, .provisioningState,
            .vaultKey, .importedCertificate, .recoveryMaterial, .sourceCredential, .conflict
        ]
        for step in categories {
            let mismatch = SelfAccessMismatch.keychain(step)
            #expect(mismatch.diagnostic == "本机凭据核验失败（\(step.rawValue)）")
            #expect(mismatch.failure.code == "SEAL-SELF-132")
            #expect(mismatch.failure.recovery.contains("请勿卸载"))
            #expect(mismatch.failure.retryDisposition == .manual)
        }
    }

    @Test
    func acceptsReencodedAccountButNeverReplacesConflictingPrivateMaterial() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        var account = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                    authToken: "fixture", password: nil, certificateP12BySerial: ["01": Data([4])])
        store.original = try JSONEncoder().encode(account)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        store.destination = try encoder.encode(account)
        #expect(store.original != store.destination)
        try store.run()
        account.certificateP12BySerial["01"] = Data([5])
        let newer = try encoder.encode(account)
        store.destination = newer
        #expect(throws: SelfAccessMismatch.keychain(.certificateHistory)) { try store.run() }
        #expect(store.destination == newer)
    }
}
