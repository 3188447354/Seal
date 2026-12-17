import Foundation

/// A snapshot of the existing JSON payload. Its immutable values come from
/// Swift value types or from Foundation's immutable JSON and defaults readers.
struct PendingBatchResultSnapshot: @unchecked Sendable {
    let payload: [String: Any]
}

/// Shared by the renewal UI and startup self-replacement reconciliation.
actor PendingBatchResultStore {
    static let shared = PendingBatchResultStore(
        fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(AppConfiguration.Paths.applicationSupportSubdirectory, isDirectory: true)
            .appendingPathComponent("PendingBatchResult.json")
    )

    private let fileURL: URL
    private let userDefaultsKey = "seal.pendingBatchRefreshResult"
    private var cachedFile: (version: FileVersion, snapshot: PendingBatchResultSnapshot)?

    private struct FileVersion: Equatable {
        let date: Date
        let inode: UInt64
        let size: UInt64
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() -> PendingBatchResultSnapshot? {
        let version = fileVersion()
        if let version, let cachedFile, cachedFile.version == version {
            return cachedFile.snapshot
        }
        cachedFile = nil
        if let data = try? Data(contentsOf: fileURL),
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let snapshot = PendingBatchResultSnapshot(payload: payload)
            if let version, version == fileVersion() { cachedFile = (version, snapshot) }
            return snapshot
        }
        return UserDefaults.standard.dictionary(forKey: userDefaultsKey)
            .map { PendingBatchResultSnapshot(payload: $0) }
    }

    func save(_ snapshot: PendingBatchResultSnapshot) throws {
        let payload = snapshot.payload
        let data = try JSONSerialization.data(withJSONObject: payload)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        cachedFile = nil
        UserDefaults.standard.set(payload, forKey: userDefaultsKey)
    }

    func clear(roundID: UUID) throws {
        guard let snapshot = load(),
              PendingBatchResultPayload.roundID(in: snapshot.payload) == roundID else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            let failure = error as NSError
            guard failure.domain == NSCocoaErrorDomain,
                  failure.code == CocoaError.fileNoSuchFile.rawValue
                    || failure.code == CocoaError.fileReadNoSuchFile.rawValue else { throw error }
            // Older installs may only have the defaults record.
        }
        cachedFile = nil
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
    }

    func settleSeal(to state: BatchRefreshSession.Item.State) throws
        -> (roundID: UUID?, states: [UUID: RefreshQueueItem.State])? {
        guard let payload = load()?.payload,
              let updated = PendingBatchResultPayload.settlingSeal(in: payload, to: state) else { return nil }
        try save(PendingBatchResultSnapshot(payload: updated))
        return (PendingBatchResultPayload.roundID(in: updated), PendingBatchResultPayload.settledQueueStates(from: updated))
    }

    func settleInstallation(appID: UUID, attemptID: UUID, to state: BatchRefreshSession.Item.State) throws {
        guard state == .completed || state == .failed,
              var payload = load()?.payload,
              var items = payload["items"] as? [[String: Any]],
              let index = items.firstIndex(where: {
                  $0["id"] as? String == appID.uuidString
                      && $0["installAttemptID"] as? String == attemptID.uuidString
                      && $0["state"] as? String
                        == BatchRefreshSession.Item.State.awaitingInstallationConfirmation.storageValue
              }) else { return }
        items[index]["state"] = state.storageValue
        payload["items"] = items
        let result = PendingBatchResultPayload.restoredResult(from: payload)
        payload["succeeded"] = result.succeeded
        payload["failed"] = result.failed
        try save(PendingBatchResultSnapshot(payload: payload))
    }

    private func fileVersion() -> FileVersion? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let date = attributes[.modificationDate] as? Date,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        return FileVersion(date: date, inode: inode, size: size)
    }
}
