import Foundation

/// Scope an already signed IPA to the renewal that requested it. Old snapshots
/// decode without an ID and are still installable via the explicit install action.
enum RenewalExecutionPolicy {
    static func mayUseArtifact(
        renewing: Bool, roundID: UUID, artifactRoundID: UUID?, previousExpiry: Date?, artifactExpiry: Date?
    ) -> Bool {
        guard renewing else { return true }
        guard artifactRoundID == roundID, let artifactExpiry else { return false }
        return previousExpiry.map { artifactExpiry > $0 } ?? true
    }

    /// Only limits starting another attempt, never interrupts an upload or a native call.
    static func mayRetry(failures: Int, elapsed: Duration, limit: Int = 6) -> Bool {
        failures > 0 && failures <= limit && elapsed < .seconds(120)
    }

    /// The cellular connection already retries the local service inside its 30 s window.
    /// Only start a second connection after an early failure, never after a full timeout.
    /// Does not limit profile writes, transfers or a submitted installation.
    static func mayRetryConnection(failures: Int, elapsed: Duration, stagedCellular: Bool) -> Bool {
        if stagedCellular { return failures == 1 && elapsed < .seconds(12) }
        return mayRetry(failures: failures, elapsed: elapsed)
    }

    /// Prefer the ordinary applications even when Seal needs only a profile
    /// and the other apps require full reinstallation.
    static func shouldInstallFirst(
        hasOrdinaryProfile: Bool, hasOrdinaryReinstall: Bool, hasAnyProfile: Bool
    ) -> Bool {
        !hasOrdinaryProfile && (hasOrdinaryReinstall || !hasAnyProfile)
    }
}

/// Persisted with one cellular journal. An unreachable app cannot consume
/// the retry opportunities of other applications or postpone Seal forever.
struct CellularPreparationFailures: Codable, Sendable {
    private var counts: [UUID: Int] = [:]

    mutating func shouldDefer(_ appID: UUID) -> Bool {
        let count = counts[appID, default: 0] + 1
        counts[appID] = count
        return count <= 3
    }
}

/// Minimal read-only projection of CellularRenewalJournal for Shortcuts.
struct CellularRestorationRecord: Decodable, Sendable {
    let token: String
    let attemptToken: String?
    let needsCellularRestoration: Bool?

    var restorationToken: String? {
        let active = attemptToken ?? token
        return needsCellularRestoration == true && !active.isEmpty ? active : nil
    }
}
