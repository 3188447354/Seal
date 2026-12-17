import Foundation

/// File side of the import transaction. The workflow owns the ordering between
/// these operations and the separate app record store.
protocol ImportFileStore: Actor {
    func stage(sourceURL: URL) throws -> StagedIPA
    func cancel(_ staged: StagedIPA) throws
    func exists(relativePath: String) throws -> Bool
    func read(relativePath: String) throws -> Data
    nonisolated func fingerprint(of staged: StagedIPA) throws -> String
    func prepareImportCommit(
        staged: StagedIPA, appID: UUID, iconData: Data?, preferredIconData: Data?
    ) throws -> PreparedAppFileTransaction
    func markDatabaseCommitPending(_ transaction: PreparedAppFileTransaction) throws -> PreparedAppFileTransaction
    func finalizeImportCommit(_ transaction: PreparedAppFileTransaction) throws -> PreparedAppFileTransaction
    func completeImportCommit(_ transaction: PreparedAppFileTransaction) throws
    func abortImportCommit(_ transaction: PreparedAppFileTransaction) throws
}

struct StagedIPA: Equatable, Sendable {
    let id: UUID
    let url: URL
}

struct StoredAppFiles: Equatable, Sendable {
    let ipaRelativePath: String
    let iconRelativePath: String?
    let preferredIconRelativePath: String?

    init(
        ipaRelativePath: String,
        iconRelativePath: String?,
        preferredIconRelativePath: String? = nil
    ) {
        self.ipaRelativePath = ipaRelativePath
        self.iconRelativePath = iconRelativePath
        self.preferredIconRelativePath = preferredIconRelativePath
    }
}

enum ImportFileTransactionPhase: String, Codable, Sendable {
    case prepared
    case databaseCommitPending
    case finalized
}

struct PreparedAppFileTransaction: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let appID: UUID
    let pendingDirectoryName: String
    let backupDirectoryName: String
    let hadExistingFinalDirectory: Bool
    let files: StoredAppFilesCodable
    var phase: ImportFileTransactionPhase

    var storedFiles: StoredAppFiles {
        StoredAppFiles(
            ipaRelativePath: files.ipaRelativePath,
            iconRelativePath: files.iconRelativePath,
            preferredIconRelativePath: files.preferredIconRelativePath
        )
    }
}

struct StoredAppFilesCodable: Codable, Equatable, Sendable {
    let ipaRelativePath: String
    let iconRelativePath: String?
    let preferredIconRelativePath: String?

    init(_ files: StoredAppFiles) {
        ipaRelativePath = files.ipaRelativePath
        iconRelativePath = files.iconRelativePath
        preferredIconRelativePath = files.preferredIconRelativePath
    }
}
