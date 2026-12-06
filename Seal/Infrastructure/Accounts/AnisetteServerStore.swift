import Foundation

protocol AnisetteServerStore: Sendable {
    func selectedServerID() async -> String?
    func saveSelectedServerID(_ id: String) async
    func lastWorkingServerID() async -> String?
    func saveLastWorkingServerID(_ id: String) async
}

extension AnisetteServerStore {
    func lastWorkingServerID() async -> String? { nil }
    func saveLastWorkingServerID(_ id: String) async {}
}

actor UserDefaultsAnisetteServerStore: AnisetteServerStore {
    private let key = "com.mjorb.seal.anisette-v3.selected-server"
    /// 一次性迁移标记，见 `migrateAwayFromMacIdentityDefaultsIfNeeded()`。
    private let migrationKey = "com.mjorb.seal.anisette-v3.selected-server.windows-migration"
    /// 一次性迁移标记，见 `migrateAwayFromWindowsIdentityDefaultsIfNeeded()`。
    private let macMigrationKey = "com.mjorb.seal.anisette-v3.selected-server.mac-migration"

    /// 这些是旧版曾设为默认首选的服务器 ID。2026-10-22 已改用 iLoader 的
    /// `mac-ani.jkcoxson.com` 作为默认值；迁移只清掉这些历史默认值，避免旧选择
    /// 覆盖新默认，不删除 ADI 或设备标识。
    private static let supersededDefaultIDs: Set<String> = [
        "sidestore-io", "sidestore-app", "sidestore-zip", "sidestore-xyz",
    ]

    /// 这两台是 2026-10-16 起的首选（Windows 身份），已随 2026-10-22 的
    /// iLoader 对齐退出目录（见 `AnisetteServerCatalog`）。存量安装的已保存
    /// 选择若仍指向它们，`prioritized(selectedID:)` 找不到就会回退整表——
    /// 结果没错，但把选择清掉能让意图明确，也避免将来同名 id 复用时串味。
    private static let removedWindowsServerIDs: Set<String> = [
        "jkcoxson", "sidestore-win",
    ]

    func selectedServerID() async -> String? {
        migrateAwayFromMacIdentityDefaultsIfNeeded()
        migrateAwayFromWindowsIdentityDefaultsIfNeeded()
        return UserDefaults.standard.string(forKey: key)
    }

    func saveSelectedServerID(_ id: String) async {
        UserDefaults.standard.set(id, forKey: key)
    }

    func lastWorkingServerID() async -> String? {
        UserDefaults.standard.string(forKey: key + ".last-working")
    }

    func saveLastWorkingServerID(_ id: String) async {
        let workingKey = key + ".last-working"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: workingKey) != id {
            defaults.set(id, forKey: workingKey)
        }
    }

    /// 把存量安装里指向旧默认服务器的选择清掉，让新的 Mac 首选生效。
    ///
    /// 为什么必须做：`AnisetteServerCatalog.prioritized(selectedID:)` 会把用户选中的
    /// 那台排到最前。老版本默认选中 `ani.sidestore.io`，若不迁移，新的默认服务器
    /// 就不会排在首位。只在首次运行做一次，
    /// 之后用户的选择不再被干预。
    private func migrateAwayFromMacIdentityDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: migrationKey) == false else { return }
        defaults.set(true, forKey: migrationKey)

        guard let current = defaults.string(forKey: key) else { return }
        guard Self.supersededDefaultIDs.contains(current) else { return }
        defaults.removeObject(forKey: key)
    }

    /// 把存量安装里指向「已退出目录的 Windows 身份服务器」的选择清掉，让新的
    /// Mac 首选生效。与上一个迁移同形态：只做一次、只清名单内的 id。
    private func migrateAwayFromWindowsIdentityDefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: macMigrationKey) == false else { return }
        defaults.set(true, forKey: macMigrationKey)

        guard let current = defaults.string(forKey: key) else { return }
        guard Self.removedWindowsServerIDs.contains(current) else { return }
        defaults.removeObject(forKey: key)
    }
}
