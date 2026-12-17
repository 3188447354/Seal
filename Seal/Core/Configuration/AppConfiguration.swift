/// 应用持久化目录与文件名。
enum AppConfiguration {
    // MARK: - 文件路径
    enum Paths {
        static let applicationSupportSubdirectory = "Seal"
        static let accountsFile = "Accounts.json"
        static let pairingFile = "Pairing.plist"
        static let refreshQueueFile = "RefreshQueue.json"
        static let signingHistoryFile = "SigningHistory.json"
        static let minimuxerLogsSubdirectory = "Logs/Minimuxer"
        static let sealLogFile = "Logs/Seal.json"
        /// 「用户主动从已安装列表移除过」的 Bundle ID 墓碑
        /// （见 `DismissedInstalledRecordTombstones`）。
        /// ⚠️ **不能**改存 `UserDefaults`：Seal 自签覆盖安装会丢它，而墓碑一丢，
        /// 用户删掉的记录下次启动就自己回来了。
        static let dismissedInstalledRecordsFile = "DismissedInstalledRecords.json"
        /// Native installation transactions survive deletion of their AppRecord/Core Data row.
        static let installRecoveryJournalFile = "InstallRecoveryJournal.json"
    }
}
