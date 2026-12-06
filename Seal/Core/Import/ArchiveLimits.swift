import Foundation

struct ArchiveLimits: Equatable, Sendable {
    let maximumMetadataSize: UInt64
    let maximumIconSize: UInt64

    init(
        maximumMetadataSize: UInt64 = 2 * 1_024 * 1_024,
        maximumIconSize: UInt64 = 20 * 1_024 * 1_024
    ) {
        self.maximumMetadataSize = maximumMetadataSize
        self.maximumIconSize = maximumIconSize
    }
}
