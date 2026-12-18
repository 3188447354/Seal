import Foundation

/// UI snapshots are provided by the container service. No default container
/// or path is invented when the library has not yet been connected.
struct BoxContainerRowModel: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let relativePath: String
    var size: Int64? = nil
    var cacheSize: Int64? = nil
    var createdAt: Date? = nil
    var isRunning: Bool? = nil

    var metadataTitle: String {
        let capacity = Self.formattedSize(size)
        let time = createdAt.map { date in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "MM/dd HH:mm"
            return formatter.string(from: date)
        } ?? "—"
        return capacity + " · " + time
    }

    var cacheTitle: String { Self.formattedSize(cacheSize) }

    private static func formattedSize(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum BoxContainerAction: Equatable, Sendable {
    case select(UUID)
    case createEmpty
    case clone(UUID)
    case rename(UUID)
    case importBackup
    case exportBackup(UUID)
    case clearCache(UUID)
    case clearData(UUID)
    case delete(UUID)
}

struct BoxContainerPresentation: Equatable, Sendable {
    var containers: [BoxContainerRowModel]
    let activeContainerID: UUID?

    var current: BoxContainerRowModel? {
        guard let activeContainerID else { return nil }
        return containers.first { $0.id == activeContainerID }
    }

    func permits(_ action: BoxContainerAction) -> Bool {
        // A running guest owns its container data. Every container
        // operation -- including create/import, which switch the active
        // container -- waits until the guest is closed.
        guard !containers.contains(where: { $0.isRunning == true }) else { return false }
        switch action {
        case .createEmpty, .importBackup:
            return true
        case .select(let id):
            return id != activeContainerID
                && containers.contains { $0.id == id }
                && (activeContainerID == nil || current?.isRunning == false)
        case .clone(let id), .rename(let id), .exportBackup(let id), .clearCache(let id), .clearData(let id):
            return current?.id == id && current?.isRunning == false
        case .delete(let id):
            return containers.count > 1 && current?.id == id && current?.isRunning == false
        }
    }
}
