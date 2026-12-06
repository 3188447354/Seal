import Foundation

protocol AppStore: Actor {
    func fetchAll() throws -> [AppRecord]
    func save(_ record: AppRecord) throws
    func replaceImportedApp(_ record: AppRecord) throws -> [AppRecord]
    func commitInstalledReplacement(_ record: AppRecord, replacing replacedID: UUID) throws
    func delete(id: UUID) throws
}

extension AppStore {
    /// Background reconciliation must only change the records it actually inspected.
    func saveReconciled(_ record: AppRecord, ifCurrent expected: AppRecord, replacing duplicate: AppRecord? = nil) throws -> Bool {
        let current = try fetchAll()
        guard current.first(where: { $0.id == expected.id }) == expected else { return false }
        if let duplicate {
            guard current.contains(duplicate) else { return false }
            try commitInstalledReplacement(record, replacing: duplicate.id)
        } else {
            try save(record)
        }
        return true
    }
}
