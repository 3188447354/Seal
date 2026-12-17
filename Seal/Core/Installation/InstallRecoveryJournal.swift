import Foundation

enum InstallRecoveryJournalPhase: String, Codable, Sendable {
    case prepared
    case awaitingDeviceConfirmation
    case appRecordCommitted
}

/// Installation intent persisted outside Core Data before the device install call starts.
/// This remains available if the app record is deleted or iOS terminates Seal while installd
/// is still working.
struct InstallRecoveryJournalEntry: Codable, Equatable, Sendable, Identifiable {
    let attemptID: UUID
    let appRecordID: UUID
    let replacesInstalledRecordID: UUID?
    let bundleIdentifier: String
    let relatedBundleIdentifiers: [String]
    let expectedVersion: String
    let expectedBuildNumber: String
    let teamIdentifier: String?
    let markerVersion: Int?
    var artifactMarker: String? = nil
    // Only a new process may confirm a certificate update of the running Seal.
    // Older journals and ordinary installations have no process token.
    static let processToken = UUID()
    var selfOTASubmitter: UUID? = nil
    /// A new app or changed version/build can also be confirmed by inventory.
    /// Same-version replacement still requires this artifact's unique marker.
    var canConfirmVersionFromInventory: Bool? = nil
    /// Inventory cannot distinguish an old copy from a just-reinstalled copy when the app
    /// was already installed with identical version/build metadata. In that case, only the
    /// live install callback can safely settle this transaction.
    var canReconcileFromInventory: Bool
    let pendingSnapshot: PendingSignedSnapshot?
    var phase: InstallRecoveryJournalPhase = .awaitingDeviceConfirmation
    let expiryDate: Date?
    let wasInstalledBeforeAttempt: Bool
    var verificationRequestedAt: Date? = nil
    var submissionIndex: Int? = nil
    var automaticRecoveryCancelled: Bool? = nil

    static let confirmationGrace: TimeInterval = 180

    var attemptIndex: Int { submissionIndex ?? 0 }
    var allowsAutomaticRetry: Bool { automaticRecoveryCancelled != true }
    // The recovery reader and the caller may race, including across launches.
    var canResubmitAutomatically: Bool { allowsAutomaticRetry && attemptIndex == 0 }
    let startedAt: Date

    var id: UUID { attemptID }

    func confirmsRunningSeal(_ installed: InstalledIdentity, marker: String?) -> Bool {
        guard let selfOTASubmitter, selfOTASubmitter != Self.processToken,
              phase == .awaitingDeviceConfirmation,
              let target = installed.mainTarget, target.isComplete,
              !target.signerSerialNumber.isEmpty, !target.teamIdentifier.isEmpty,
              target.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame,
              installed.version == expectedVersion, installed.buildNumber == expectedBuildNumber else { return false }
        if let teamIdentifier, teamIdentifier.caseInsensitiveCompare(target.teamIdentifier) != .orderedSame {
            return false
        }
        if let expected = pendingSnapshot?.certificateSerialNumber,
           SigningCertificateSelectionPolicy.normalizedSerialNumber(expected)
            != SigningCertificateSelectionPolicy.normalizedSerialNumber(target.signerSerialNumber) { return false }
        if let uuid = pendingSnapshot?.provisioningProfileUUID,
           uuid.caseInsensitiveCompare(target.profileUUID) != .orderedSame { return false }
        if let artifactMarker {
            return SealInstalledAppMarker.isArtifactIdentifier(artifactMarker) && marker == artifactMarker
        }
        // Older signed artifacts may lack the per-IPA marker. Never infer a same-version overwrite.
        return canConfirmVersionFromInventory == true && pendingSnapshot?.provisioningProfileUUID != nil
    }

    func matches(_ application: DeviceInstalledApplicationSummary) -> Bool {
        guard InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(application.bundleIdentifier)
                == InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(bundleIdentifier) else {
            return false
        }
        guard let markerVersion,
              application.sealManagedMarkerVersion == markerVersion else {
            return false
        }
        guard expectedVersion.isEmpty == false,
              application.shortVersion == expectedVersion else {
            return false
        }
        guard expectedBuildNumber.isEmpty == false,
              application.buildNumber == expectedBuildNumber else {
            return false
        }
        if let teamIdentifier, let installedTeam = application.teamIdentifier,
           installedTeam.caseInsensitiveCompare(teamIdentifier) != .orderedSame {
            return false
        }
        return true
    }
}

/// Crash-safe sidecar for native install operations. A journal entry is removed only after
/// the installed app has been confirmed and its Seal list record has been committed/recovered.
actor InstallRecoveryJournalStore {
    enum StoreError: Error {
        case unreadable
        case attemptChanged
    }

    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func entries() throws -> [InstallRecoveryJournalEntry] {
        try load()
    }

    func begin(_ entry: InstallRecoveryJournalEntry) throws {
        var current = try load()
        current.removeAll { $0.attemptID == entry.attemptID }
        current.append(entry)
        try save(current)
    }

    func restoreMissingAttempt(_ entry: InstallRecoveryJournalEntry) throws -> Bool {
        var current = try load()
        guard !current.contains(where: { $0.attemptID == entry.attemptID || $0.appRecordID == entry.appRecordID }) else {
            return false
        }
        current.append(entry)
        try save(current)
        return true
    }

    func beginRetry(_ entry: InstallRecoveryJournalEntry, after previous: InstallRecoveryJournalEntry) throws -> Bool {
        var current = try load()
        guard entry.attemptID == previous.attemptID,
              entry.appRecordID == previous.appRecordID,
              entry.bundleIdentifier == previous.bundleIdentifier,
              entry.artifactMarker == previous.artifactMarker,
              entry.attemptIndex == previous.attemptIndex + 1,
              let index = current.firstIndex(where: { $0.attemptID == previous.attemptID }),
              current[index].phase == .awaitingDeviceConfirmation,
              current[index].attemptIndex == previous.attemptIndex,
              current[index].canResubmitAutomatically else { return false }
        current[index] = entry
        try save(current)
        return true
    }

    func stopAutomaticRecovery(attemptID: UUID) throws {
        var current = try load()
        guard let index = current.firstIndex(where: { $0.attemptID == attemptID }) else { return }
        current[index].automaticRecoveryCancelled = true
        try save(current)
    }

    func markAwaitingVerification(attemptID: UUID, at date: Date = Date()) throws {
        var current = try load()
        guard let index = current.firstIndex(where: { $0.attemptID == attemptID }),
              current[index].phase == .awaitingDeviceConfirmation,
              current[index].verificationRequestedAt == nil else { return }
        current[index].verificationRequestedAt = date
        try save(current)
    }

    func markSubmitted(attemptID: UUID, submissionIndex: Int) throws {
        var current = try load()
        guard let index = current.firstIndex(where: { $0.attemptID == attemptID }),
              current[index].phase == .prepared,
              current[index].allowsAutomaticRetry,
              current[index].attemptIndex == submissionIndex else { throw StoreError.attemptChanged }
        current[index].phase = .awaitingDeviceConfirmation
        try save(current)
    }

    func cancelPrepared(_ observed: InstallRecoveryJournalEntry) throws -> Bool {
        var current = try load()
        guard observed.phase == .prepared,
              let index = current.firstIndex(of: observed) else { return false }
        if current[index].automaticRecoveryCancelled == true { return true }
        current[index].automaticRecoveryCancelled = true
        try save(current)
        return true
    }

    func markAppRecordCommitted(attemptID: UUID) throws {
        var current = try load()
        guard let index = current.firstIndex(where: { $0.attemptID == attemptID }) else { return }
        current[index].phase = .appRecordCommitted
        try save(current)
    }

    func remove(attemptID: UUID) throws {
        let current = try load()
        let remaining = current.filter { $0.attemptID != attemptID }
        guard remaining.count != current.count else { return }
        try save(remaining)
    }

    /// A newer submission or a concurrent settlement invalidates the device check that preceded this removal.
    func removeUnconfirmedOrphan(_ observed: InstallRecoveryJournalEntry) throws -> Bool {
        var current = try load()
        guard observed.phase == .awaitingDeviceConfirmation,
              let index = current.firstIndex(where: { $0 == observed }) else { return false }
        current.remove(at: index)
        try save(current)
        return true
    }

    /// A user deletion after a committed install must remain a deletion. Keep awaiting
    /// transactions intact because the device may still finish installing after the UI closes.
    func removeEntriesAfterExplicitDeletion(of app: AppRecord) throws {
        let normalized = Set(([
            app.mappedBundleIdentifier,
            app.preferredBundleIdentifier,
            app.originalBundleIdentifier
        ].compactMap { $0 } + app.extensions.compactMap(\.mappedBundleIdentifier)).map {
            InstalledRecordRecoveryPolicy.normalizedBundleIdentifier($0)
        }.filter { !$0.isEmpty })
        guard normalized.isEmpty == false else { return }
        let current = try load()
        let remaining = current.filter { entry in
            let sameBundle = normalized.contains(
                InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(entry.bundleIdentifier)
            )
            guard sameBundle else { return true }
            if entry.phase == .appRecordCommitted { return false }
            let recordAlreadyCommitted = entry.appRecordID == app.id
                && app.state == .installed
                && app.signedArtifactStatus == .installed
                && app.pendingSignedSnapshot == nil
                && app.version == entry.expectedVersion
                && app.buildNumber == entry.expectedBuildNumber
                && app.installedAppMarkerVersion == entry.markerVersion
            return recordAlreadyCommitted == false
        }
        guard remaining.count != current.count else { return }
        try save(remaining)
    }

    private func load() throws -> [InstallRecoveryJournalEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([InstallRecoveryJournalEntry].self, from: data) else {
            throw StoreError.unreadable
        }
        return entries
    }

    private func save(_ entries: [InstallRecoveryJournalEntry]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entries.sorted { $0.startedAt < $1.startedAt })
        try data.write(to: fileURL, options: .atomic)
    }
}
