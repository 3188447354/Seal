import Foundation
import LocalAuthentication
import Security

/// 本 App 全部钥匙串条目所在的 service。迁移要按 service 逐个改可访问性。
enum SealKeychainServices {
    /// `KeychainVault`：账号密钥（Apple ID 口令、authToken、各证书的 P12）。
    static let accountVault = "com.mjorb.seal.account"
    /// 历史本机 ADI 与稳定设备标识。
    static let anisetteProvisioning = "com.mjorb.seal.anisette-v3"
    /// SideInstaller 风格远程 v3 provisioning 状态；与历史本机 ADI 隔离。
    static let remoteAnisetteProvisioning = "com.mjorb.seal.anisette-v3.remote"

    static var all: [String] { [accountVault, anisetteProvisioning, remoteAnisetteProvisioning] }
}

/// 通用密码只批量取属性和引用。读取数据时必须限定为单项，避免同名跨组条目串读。
struct KeychainPasswordItems {
    typealias Query = [String: Any]
    var copyMatching: (Query) throws -> Any = { query in
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let result else { throw KeychainError(status: errSecDecode) }
        return result
    }
    var add: (Query) -> OSStatus = { SecItemAdd($0 as CFDictionary, nil) }

    /// Security 也会为普通条目返回 SecAccessControl。保留完整对象，不能只复制可访问等级。
    private struct Protection {
        let accessible: String?
        let control: CFTypeRef?

        init(_ attributes: Query) throws {
            let level = attributes[kSecAttrAccessible as String]
            accessible = level as? String
            if level != nil && accessible?.isEmpty != false {
                throw SelfAccessMismatch.keychain(.protectedItem)
            }
            if let value = attributes[kSecAttrAccessControl as String] {
                let object = value as CFTypeRef
                guard CFGetTypeID(object) == SecAccessControlGetTypeID() else {
                    throw SelfAccessMismatch.keychain(.protectedItem)
                }
                control = object
            } else {
                guard accessible != nil else { throw SelfAccessMismatch.keychain(.missingProtection) }
                control = nil
            }
        }

        func apply(to insert: inout Query) {
            if let control {
                insert[kSecAttrAccessControl as String] = control
            } else {
                insert[kSecAttrAccessible as String] = accessible
            }
        }

        func matches(_ attributes: Query) -> Bool {
            guard let other = try? Protection(attributes) else { return false }
            switch (control, other.control) {
            case let (lhs?, rhs?):
                // 对象已包含保护等级，系统可以省略单独的 accessible 字段。
                if let accessible, let level = other.accessible, accessible != level { return false }
                return CFEqual(lhs, rhs)
            case (nil, nil): return accessible == other.accessible
            default: return false
            }
        }
    }

    func metadata(matching request: Query) throws -> [Query] {
        var query = request
        query[kSecReturnAttributes as String] = true
        query[kSecReturnPersistentRef as String] = true
        do {
            let result = try copyMatching(query)
            if let rows = result as? [Query] { return rows }
            if let row = result as? Query { return [row] }
            throw KeychainError(status: errSecDecode)
        } catch let error as KeychainError where error.status == errSecItemNotFound {
            return []
        }
    }

    /// 不对已消失的条目执行跨组回退。再次核对身份和保护条件，防止两次读取间条目变化。
    func read(_ row: Query) throws -> Data {
        guard let protection = try? Protection(row) else { throw KeychainError(status: errSecDecode) }
        return try read(row, protection: protection, context: nil)
    }

    private func read(_ row: Query, protection: Protection, context: LAContext?) throws -> Data {
        guard let reference = row[kSecValuePersistentRef as String] as? Data, !reference.isEmpty else {
            throw KeychainError(status: errSecDecode)
        }
        var query: Query = [
            kSecValuePersistentRef as String: reference,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true
        ]
        if let context { query[kSecUseAuthenticationContext as String] = context }
        guard let item = try copyMatching(query) as? Query,
              let bytes = item[kSecValueData as String] as? Data else { throw KeychainError(status: errSecDecode) }
        for key in [kSecAttrService, kSecAttrAccount, kSecAttrAccessGroup] {
            guard let expected = row[key as String] as? String, item[key as String] as? String == expected else {
                throw KeychainError(status: errSecDecode)
            }
        }
        guard protection.matches(item) else {
            if context != nil { throw SelfAccessMismatch.keychain(.sourceProtectionChanged) }
            throw KeychainError(status: errSecDecode)
        }
        return bytes
    }

    /// 仅补齐同一个应用从电脑签名模板切换到固定组时缺少的条目，不更新或删除已有数据。
    func preserve(
        service: String, template: String, target: SignedAppAccessIdentity,
        opaqueConflict: SelfAccessMismatch.KeychainStep = .conflict
    ) throws {
        // 后台续签和撤销预检都不能弹出认证框，也不能静默跳过受保护条目。
        let context = LAContext()
        context.interactionNotAllowed = true
        let base: Query = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecUseAuthenticationContext as String: context,
            kSecAttrSynchronizable as String: false
        ]
        var request = base
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        let rows = try checked(.inventory) { try metadata(matching: request) }
        for row in rows {
            guard row[kSecAttrService as String] as? String == service,
                  let group = row[kSecAttrAccessGroup as String] as? String else {
                throw SelfAccessMismatch.keychain(.unexpectedGroup)
            }
            if target.orderedGroups.contains(group) { continue }
            guard group == template else { throw SelfAccessMismatch.keychain(.unexpectedGroup) }
            guard let account = row[kSecAttrAccount as String] as? String, !account.isEmpty else {
                throw SelfAccessMismatch.keychain(.missingAccount)
            }
            let protection = try Protection(row)
            let bytes = try checked(.read) { try read(row, protection: protection, context: context) }
            var destination = base
            destination[kSecAttrAccount as String] = account
            destination[kSecAttrAccessGroup as String] = target.applicationIdentifier
            var insert = destination
            protection.apply(to: &insert)
            insert[kSecValueData as String] = bytes
            let status = add(insert)
            guard status == errSecSuccess || status == errSecDuplicateItem else {
                throw SelfAccessMismatch.keychain(.add, status)
            }
            destination[kSecMatchLimit as String] = kSecMatchLimitOne
            destination[kSecReturnAttributes as String] = true
            destination[kSecReturnData as String] = true
            let result = try checked(.verify) { try copyMatching(destination) }
            guard let item = result as? Query,
                  item[kSecAttrService as String] as? String == service,
                  item[kSecAttrAccount as String] as? String == account,
                  item[kSecAttrAccessGroup as String] as? String == target.applicationIdentifier,
                  let copy = item[kSecValueData as String] as? Data else {
                throw SelfAccessMismatch.keychain(.verify)
            }
            guard protection.matches(item) else { throw SelfAccessMismatch.keychain(.destinationProtectionChanged) }
            if copy == bytes { continue }
            guard status == errSecDuplicateItem else { throw SelfAccessMismatch.keychain(.verify) }
            // 仅既有副本可能已经回填，新增条目必须逐字节回读一致。
            try verifyExistingCopy(bytes, copy, service: service, account: account, opaqueConflict: opaqueConflict)
        }
    }

    private func verifyExistingCopy(
        _ source: Data, _ copy: Data, service: String, account: String,
        opaqueConflict: SelfAccessMismatch.KeychainStep
    ) throws {
        // Codable 会忽略未知字段。遇到不能核对的新版材料时，不推断两项等价。
        func decode<T: Decodable>(_ type: T.Type, _ data: Data, known: (String) -> Bool) -> T? {
            guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  fields.keys.allSatisfy(known) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        if service == SealKeychainServices.accountVault {
            func known(_ key: String) -> Bool { AccountSecret.CodingKeys(stringValue: key) != nil }
            guard let original = decode(AccountSecret.self, source, known: known),
                  let current = decode(AccountSecret.self, copy, known: known) else {
                throw SelfAccessMismatch.keychain(.accountFormat)
            }
            if original == current { return }
            let login = LoginIDNormalizer.vaultKey(forLoginID: current.loginID)
            guard !login.isEmpty, login == LoginIDNormalizer.vaultKey(forLoginID: original.loginID),
                  original.accountIdentifier == current.accountIdentifier,
                  original.dsid == current.dsid,
                  [current.accountIdentifier, current.dsid].allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }) else { throw SelfAccessMismatch.keychain(.accountIdentity) }
            // 重新登录只会更新固定组。旧模板中的 token 会过时，不能把它写回去。
            guard original.password == current.password || (original.password == nil && current.password?.isEmpty == false),
                  !current.authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SelfAccessMismatch.keychain(.accountSession)
            }
            guard current.preservesSigningMaterial(from: original) else {
                throw SelfAccessMismatch.keychain(.certificateHistory)
            }
            return
        }
        if service == SealKeychainServices.anisetteProvisioning || service == SealKeychainServices.remoteAnisetteProvisioning {
            guard account == "provisioning" else { throw SelfAccessMismatch.keychain(.provisioningState) }
            func known(_ key: String) -> Bool { ["identifier", "adiPB", "clientInfo"].contains(key) }
            guard let original = decode(AnisetteProvisioningState.self, source, known: known),
                  let current = decode(AnisetteProvisioningState.self, copy, known: known),
                  original == current else { throw SelfAccessMismatch.keychain(.provisioningState) }
            return
        }
        throw SelfAccessMismatch.keychain(opaqueConflict)
    }

    private func checked<T>(_ step: SelfAccessMismatch.KeychainStep, _ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch let mismatch as SelfAccessMismatch { throw mismatch }
        catch { throw SelfAccessMismatch.keychain(step, (error as? KeychainError)?.status) }
    }
}

/// 钥匙串默认组必须来自运行中二进制实际签入的访问组。
/// Apple 规则：首个 `keychain-access-groups` 是默认组；未显式签入时才使用 App ID。
/// `application-identifier` 不一定等于首个显式钥匙串组。
enum SealKeychainAccessGroup {
    private static let signedIdentity: SignedAppAccessIdentity? = {
        guard let executableURL = Bundle.main.executableURL else { return nil }
        return AppBundleSigningIdentityReader()
            .readSignedAccessIdentity(executableURL: executableURL)
    }()

    static let accessGroup: String? = {
        guard let signedIdentity else { return nil }
        return (signedIdentity.desktopTemplateReplacement ?? signedIdentity).orderedGroups.first
    }()

    /// 仅当前进程自己的确切模板可迁移。仅追加同一应用的条目，重复项必须核对内容。
    /// 查询、写入或回读失败一律停止覆盖，不删除任何旧条目。
    static func verifiedAccess(_ source: SignedAppAccessIdentity) throws -> SignedAppAccessIdentity {
        guard let target = source.desktopTemplateReplacement else { return source }
        guard source == signedIdentity, let template = source.orderedGroups.first,
              accessGroup == target.applicationIdentifier else { throw SelfAccessMismatch.running }
        let items = KeychainPasswordItems()
        for service in SealKeychainServices.all {
            try items.preserve(service: service, template: template, target: target)
        }
        // 这些条目仍只接受逐字节相同的副本，诊断只保留类别。
        let opaque: [(String, SelfAccessMismatch.KeychainStep)] = [
            (CredentialVaultKeyStore.service, .vaultKey),
            (ImportedSigningCertificate.keychainService, .importedCertificate),
            ("com.mjorb.seal.installed-certificate-recovery", .recoveryMaterial),
            ("com.mjorb.seal.github-source", .sourceCredential)
        ]
        for (service, category) in opaque {
            try items.preserve(service: service, template: template, target: target, opaqueConflict: category)
        }
        return target
    }

    static func scoped(_ query: [String: Any]) -> [String: Any] {
        guard let accessGroup else { return query }
        var scoped = query
        scoped[kSecAttrAccessGroup as String] = accessGroup
        return scoped
    }
}

/// 钥匙串条目的可访问性等级 —— **必须能在锁屏下读到**。
///
/// 🔴 不能退回 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`（本文件之前就是它）。
///
/// 「不打开 App 的续签」由快捷指令在**锁屏**状态下冷启动进程触发
/// （`RefreshAllAppsIntent` 的 `openAppWhenRun = false`），而那条链路**每次都现读钥匙串**，
/// 进程里没有任何内存缓存：
/// ① `SigningCoordinator.signAndInstall` 一进来就 `keychain.load(accountID:)` 取
///    `AccountSecret`（authToken / 口令 / 各证书 P12）—— **profile-only 续签也走这条**，
///    它只更新描述文件，照样要这份密钥；
/// ② 每次 Apple 请求都要 anisette（`AnisetteClient` 的 `loadIdentifier()` / `load()`）。
///
/// 锁屏时 `WhenUnlocked` 条目不可读 ⇒ 抛 `KeychainError` ⇒
/// `RenewalCoordinator.isRetryable` 不认它（不是通道瞬时错误、不是 `SEAL-NET-`、不是网络错误）
/// ⇒ 不重试 ⇒ `SEAL-RENEW-500` 直接判失败进抽屉。
/// 2026-09-28 真机日志里只剩一句 `Seal.KeychainError 1`（OSStatus 被 NSError 桥接丢掉，
/// 见 `KeychainError.describe`），看起来像「钥匙串里没有」，其实是设备锁定。
///
/// 保留 `ThisDeviceOnly`：口令与私钥**不随 iCloud 钥匙串同步**（AGENTS.md §4「禁止证书导入/导出」）。
/// 上游 SideStore/AltStore 用的是 `.afterFirstUnlock` **＋ `synchronizable(true)`** ——
/// 那是为了让它的 App 与 App Extension 共享账号；Seal 只跟「可访问性」这一半，
/// **不跟**同步那一半（对照台账见 `docs/upstream-alignment.md`）。
enum SealKeychainAccessibility {
    /// `nonisolated(unsafe)` 的理由：这是 Security 框架导出的**不可变** `CFString` 常量，
    /// 只被读、从不被改；`CFString` 本身未标 `Sendable`，Swift 6 严格并发下静态存储会报
    /// 「非 Sendable 类型可能有共享可变状态」。这里没有可变状态需要保护，故按常量放行。
    nonisolated(unsafe) static let value: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
}

/// 单个 service 的迁移结果。
enum KeychainAccessibilityMigrationOutcome: Equatable {
    /// 已把可访问性改成目标值（`SecItemUpdate` 命中并成功）。
    case updated
    /// 这个 service 下没有匹配的条目（新装、或用户还没加账号）。
    case nothingToDo
    /// 设备锁着，系统拒绝改 `WhenUnlocked` 条目。**不是失败** ——
    /// 等下次解锁后启动 / 回到前台再迁一次即可。
    case deviceLocked
    case failed(OSStatus)
}

/// 一次迁移的汇总判定。抽成纯值类型是为了能单测 ——
/// 「什么时候算迁完了」这条规则很微妙，写错会让修复静默失效（见 `shouldMarkCompleted`）。
struct KeychainAccessibilityMigrationSummary: Equatable {
    let outcomes: [String: KeychainAccessibilityMigrationOutcome]

    init(outcomes: [String: KeychainAccessibilityMigrationOutcome]) {
        self.outcomes = outcomes
    }

    var didChangeAnything: Bool {
        outcomes.values.contains(.updated)
    }

    var isBlocked: Bool {
        outcomes.values.contains(.deviceLocked)
    }

    var hasFailure: Bool {
        outcomes.values.contains { outcome in
            if case .failed = outcome { return true }
            return false
        }
    }

    /// 只有「至少改过一项」且「没有锁定、没有失败」才算迁移完成。
    ///
    /// 🔴 为什么不拿 `.nothingToDo` 当完成：设备锁着时 `SecItemUpdate` 也可能返回
    /// `errSecItemNotFound`（条目在锁屏下不可见）而不是 `errSecInteractionNotAllowed`
    /// ⇒ 会被误判成「本来就没有条目」⇒ 一旦落标记就再也不重试，修复静默失效。
    /// 代价是「本来就没有条目」时每次启动多跑两次 `SecItemUpdate`（无日志、无副作用），可接受。
    var shouldMarkCompleted: Bool {
        didChangeAnything && !isBlocked && !hasFailure
    }
}

/// 把**升级前**写入的 `WhenUnlockedThisDeviceOnly` 条目改成 `SealKeychainAccessibility.value`。
///
/// 🔴 为什么必须迁移、不能只改写入常量：改常量只影响**新写入**的条目，而 profile-only 续签
/// 这条最常见的路径**根本不写钥匙串**（只读）⇒ 老设备上的条目会一直是旧值，
/// 「锁屏续签」就永远修不好。已加过账号的用户，钥匙串里躺的正是旧值。
///
/// 只改可访问性、不删不重建：口令与私钥的明文**不出内存**，也不丢数据。
/// 查询只按 `class + service`（不带 account），因此同一 service 下的**所有**条目一次改完
/// （一个 Apple ID 一条，多账号就是多条）。
enum KeychainAccessibilityMigrator {
    static func run(
        services: [String] = SealKeychainServices.all
    ) -> [String: KeychainAccessibilityMigrationOutcome] {
        var results: [String: KeychainAccessibilityMigrationOutcome] = [:]
        for service in services {
            results[service] = classify(migrate(service: service))
        }
        return results
    }

    /// OSStatus → 分类。纯函数，单测直接钉它（真机上的实际返回码取不到，只能靠这层归类兜住）。
    static func classify(_ status: OSStatus) -> KeychainAccessibilityMigrationOutcome {
        switch status {
        case errSecSuccess: return .updated
        case errSecItemNotFound: return .nothingToDo
        case errSecInteractionNotAllowed: return .deviceLocked
        default: return .failed(status)
        }
    }

    private static func migrate(service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: SealKeychainAccessibility.value
        ]
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
}

/// 迁移的一次性标记。
///
/// 🔴 为什么需要标记：`SecItemUpdate` 在属性已经是目标值时照样返回 `errSecSuccess`
/// ⇒ 不加标记的话每次启动 / 每次回前台都会再写一条「已就绪」日志，把 1000 条环形缓冲刷掉。
/// 标记与钥匙串条目同生命周期（卸载 App 两者一起没），所以不会出现「标记说迁完了、条目还是旧值」。
enum KeychainAccessibilityMigrationMarker {
    private static let key = "keychain.accessibility.migrated.v1"

    static var isCompleted: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func markCompleted() {
        UserDefaults.standard.set(true, forKey: key)
    }
}

/// 同步执行迁移并决定是否落「已完成」标记；返回本次摘要（已标记过则返回 `nil`）。
///
/// 🔴 **必须在任何钥匙串读取之前同步执行**：`SealApp.init()` 是进程最早执行点，
/// 快捷指令冷启动的续签在那之后才读钥匙串。做成同步（而非 `Task`）是为了保证
/// 「迁移先于续签跑完」的时序 —— 续签前的那道通道等待给了日志 Task 时间，但
/// **标记与迁移本体不能等**。
@MainActor
extension KeychainAccessibilityMigrator {
    static func runSynchronously() -> KeychainAccessibilityMigrationSummary? {
        guard !KeychainAccessibilityMigrationMarker.isCompleted else { return nil }
        let summary = KeychainAccessibilityMigrationSummary(outcomes: run())
        if summary.shouldMarkCompleted {
            KeychainAccessibilityMigrationMarker.markCompleted()
        }
        return summary
    }

    /// 把一次迁移摘要写进日志（`runSynchronously` 返回非 `nil` 时才调用）。
    static func log(summary: KeychainAccessibilityMigrationSummary, logStore: SealLogStore?) async {
        if summary.shouldMarkCompleted {
            try? await logStore?.append(
                category: .system,
                message: "钥匙串可访问性已迁移为「首次解锁后可读」，锁屏下的后台续签可正常读取账号密钥与 anisette",
                code: "SEAL-KEYCHAIN-001"
            )
        } else if summary.isBlocked {
            // 设备锁着时系统可能拒绝改 WhenUnlocked 条目；不是失败，等下次解锁后启动再迁。
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "钥匙串可访问性迁移：设备仍锁定，本次未完成，解锁后打开 Seal 会自动补迁",
                code: "SEAL-KEYCHAIN-002"
            )
        } else if summary.hasFailure {
            try? await logStore?.append(
                category: .system,
                level: .warning,
                message: "钥匙串可访问性迁移失败：\(summary.outcomes.map { "\($0.key)=\($0.value)" }.joined(separator: "，"))，下次启动重试",
                code: "SEAL-KEYCHAIN-003"
            )
        }
    }
}
