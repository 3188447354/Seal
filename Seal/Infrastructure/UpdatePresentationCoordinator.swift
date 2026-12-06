import SwiftUI

@MainActor
final class UpdatePresentationCoordinator: ObservableObject {
    enum Status: Equatable {
        case unchecked
        case checking
        case latest
        case available(String)
        case unavailable(UpdateCheckFailure)
    }

    @Published private(set) var status: Status = .unchecked
    @Published private(set) var isChecking = false
    @Published private(set) var presentedNotice: UpdateNotice?

    var requiresUpdate: Bool { presentedNotice?.isRequired == true }

    private var shownVersions = Set<String>()
    private var isSceneActive = false
    private var lastCheckAt: Date?
    private var retryDelay: TimeInterval = 30
    private var retryTask: Task<Void, Never>?

    func sceneDidChange(isActive: Bool) {
        isSceneActive = isActive
        retryTask?.cancel()
        retryTask = nil
        guard isActive else { return }
        expirePolicyIfNeeded()
        if requiresUpdate || lastCheckAt.map({ Date().timeIntervalSince($0) >= 60 }) != false {
            Task { await checkAutomatically() }
        }
    }

    func checkAutomatically(force: Bool = false) async {
        guard isSceneActive, !isChecking else { return }
        _ = await performCheck(isManual: false)
    }

    func checkManually() async -> UpdateCheckResult? {
        guard !isChecking else { return nil }
        return await performCheck(isManual: true)
    }

    func markNoticePresented(version: String) {
        guard presentedNotice?.version == version else { return }
        shownVersions.insert(version)
    }

    func dismissNotice() {
        guard !requiresUpdate else { return }
        presentedNotice = nil
    }

    private func performCheck(isManual: Bool) async -> UpdateCheckResult {
        retryTask?.cancel()
        retryTask = nil
        isChecking = true
        status = .checking
        let result = await UpdateChecker.shared.check(force: true)
        isChecking = false
        lastCheckAt = Date()
        expirePolicyIfNeeded()

        switch result {
        case .available(let notice):
            status = .available(notice.version)
            retryDelay = 30
            let supersedesRequiredPolicy = requiresUpdate && !notice.isRequired
            if supersedesRequiredPolicy { presentedNotice = nil }
            if notice.isRequired || isManual || !shownVersions.contains(notice.version) {
                if presentedNotice?.version != notice.version || presentedNotice?.policyRevision != notice.policyRevision {
                    presentedNotice = notice
                }
            }
        case .latest:
            status = .latest
            retryDelay = 30
            presentedNotice = nil
        case .unavailable(let failure):
            status = .unavailable(failure)
            scheduleRetry(after: retryDelay)
            retryDelay = min(retryDelay * 2, 300)
        }

        if requiresUpdate, let expires = presentedNotice?.policyExpiration {
            scheduleRetry(after: max(0, min(60, expires.timeIntervalSinceNow)))
        }
        return result
    }

    private func expirePolicyIfNeeded() {
        if let expires = presentedNotice?.policyExpiration, expires <= Date() {
            presentedNotice = nil
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard isSceneActive else { return }
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard let self, self.isSceneActive else { return }
            self.retryTask = nil
            self.expirePolicyIfNeeded()
            await self.checkAutomatically(force: true)
        }
    }
}
