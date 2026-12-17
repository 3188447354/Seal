import Foundation

/// 防止 Apple 门户的旧回包覆盖撤销、换证书或重新同步后的最新状态。
/// SettingsViewModel 运行在 MainActor，此类型只负责判定回包是否仍有效。
struct ApplePortalInventoryRefreshGate: Sendable {
    struct Ticket: Equatable, Sendable {
        let accountID: UUID
        let generation: Int
    }

    private var generations: [UUID: Int] = [:]

    mutating func issueTicket(for accountID: UUID) -> Ticket {
        let generation = (generations[accountID] ?? 0) &+ 1
        generations[accountID] = generation
        return Ticket(accountID: accountID, generation: generation)
    }

    mutating func invalidate(for accountID: UUID) {
        _ = issueTicket(for: accountID)
    }

    func accepts(_ ticket: Ticket) -> Bool {
        generations[ticket.accountID] == ticket.generation
    }
}

/// One read per account at a time, including the session check. A caller may join
/// a wider read, but a certificate-only read cannot satisfy an App ID request.
@MainActor
final class ApplePortalInventoryRefreshQueue {
    typealias Scope = ApplePortalInventoryService.FetchScope
    typealias Ticket = ApplePortalInventoryRefreshGate.Ticket
    private struct Flight {
        let scope: Scope
        let task: Task<Void, Never>
    }

    private var gate = ApplePortalInventoryRefreshGate()
    private var flights: [UUID: Flight] = [:]

    func accepts(_ ticket: Ticket) -> Bool { gate.accepts(ticket) }

    // A refresh tapped after the quota was shown must not join the remaining
    // certificate work as if it were still fetching App IDs.
    func didPublishAppIDs(_ ticket: Ticket) {
        guard accepts(ticket), let flight = flights[ticket.accountID], flight.scope == .all else { return }
        flights[ticket.accountID] = Flight(scope: .certificates, task: flight.task)
    }

    func invalidate(_ accountID: UUID) {
        gate.invalidate(for: accountID)
        flights.removeValue(forKey: accountID)?.task.cancel()
    }

    func refresh(
        accountID: UUID, scope: Scope, afterCurrent: Bool = false,
        perform: @escaping @MainActor (Scope, Ticket) async -> Void
    ) async {
        var remaining = scope
        var needsLaterRead = afterCurrent
        while let current = flights[accountID] {
            await current.task.value
            guard !current.task.isCancelled, !Task.isCancelled else { return }
            if needsLaterRead {
                // A signing operation just committed. A read started before it may be stale.
                needsLaterRead = false
                continue
            }
            if remaining == current.scope || current.scope == .all { return }
            if remaining == .all {
                remaining = current.scope == .certificates ? .appIDs : .certificates
            }
        }
        guard !Task.isCancelled else { return }
        let ticket = gate.issueTicket(for: accountID)
        let task = Task { @MainActor [remaining] in
            guard self.accepts(ticket) else { return }
            await perform(remaining, ticket)
            if self.accepts(ticket) { self.flights[accountID] = nil }
        }
        flights[accountID] = Flight(scope: remaining, task: task)
        await task.value
    }
}
