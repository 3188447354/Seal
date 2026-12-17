import Foundation
import UIKit

/// Outcome of a multitask launch. `.failed` is the only outcome that
/// should fall back to classic mode. `.cancelled` means an explicit
/// close (or the original launch owner) already handled it: the guest
/// is NOT running and must not be resurrected classically, and callers
/// must not report it as running. `.started` means the guest process
/// is up and its scene presentation was requested.
enum BoxMultitaskLaunchResult: Equatable, Sendable {
    case started
    case cancelled
    case failed
}

/// Host-side owner of running Box guests (phase 2 multitask). Each guest
/// runs in its own BoxLiveProcess extension process; its scene is hosted
/// fullscreen inside Seal. Returning home hides the guest scene and shows
/// Seal again — neither process exits. Guests stay alive in `controllers`
/// until closed or they exit on their own.
///
/// State discipline (audit 12-17, 43, 44, 87):
/// - One in-flight launch per container; concurrent launches join it.
/// - Delegate callbacks are matched by view-controller identity, never by
///   container ID alone, so a late callback from a previous guest cannot
///   tear down its replacement.
/// - Closing during startup cancels the launch; the cancelled launch
///   reports `.cancelled` so the caller does not resurrect the guest
///   through the classic-mode fallback.
/// - A closed container stays in `terminating` until its process exit is
///   observed, so the same container can never run two processes at once.
/// - Presentation is a desired-state machine: `desiredVisibleContainerID`
///   is the intent, `visibleContainerID` only changes in transition
///   completions, and transitions are serialized. A presenter that is
///   temporarily unavailable (alert/sheet on top, app in background)
///   defers presentation instead of killing a healthy guest.
@MainActor
final class BoxMultitaskManager: NSObject, ObservableObject {
    static let shared = BoxMultitaskManager()

    @Published private(set) var runningContainerIDs: Set<UUID> = []
    private var controllers: [UUID: BoxGuestSceneViewController] = [:]
    /// Closed guests whose process exit has not been observed yet.
    private var terminating: [UUID: BoxGuestSceneViewController] = [:]
    private var visibleContainerID: UUID?
    private var desiredVisibleContainerID: UUID?
    private var presentationTransitionInFlight = false
    private var presentationRetryTask: Task<Void, Never>?
    private var lastPresentFailureAt: Date?

    private struct PendingStart {
        let vc: BoxGuestSceneViewController
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var pendingStarts: [UUID: PendingStart] = [:]
    private var inFlightLaunches: [UUID: Task<BoxMultitaskLaunchResult, Never>] = [:]
    private var launchGenerations: [UUID: UUID] = [:]
    private var cancelledGenerations: Set<UUID> = []
    private var registeredReturnNotifications: Set<UUID> = []
    private var returnFlagPollTask: Task<Void, Never>?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        // Return-flag poll: Darwin notifications posted from the guest
        // extension sandbox did not reach the host on device (1.1.12),
        // so while any guest is visible/desired the host also watches
        // the App Group flag file the guest writes on home tap.
        returnFlagPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.pollReturnFlags()
            }
        }
    }

    private func returnFlagURL(containerID: UUID) -> URL {
        BoxStorage.rootURL.appendingPathComponent(
            "return-request-\(containerID.uuidString.lowercased()).flag")
    }

    private func guestReadyFlagURL(containerID: UUID) -> URL {
        BoxStorage.rootURL.appendingPathComponent(
            "guest-ready-\(containerID.uuidString.lowercased()).flag")
    }

    private func pollReturnFlags() {
        guard let target = desiredVisibleContainerID ?? visibleContainerID
        else { return }
        let flag = returnFlagURL(containerID: target)
        guard FileManager.default.fileExists(atPath: flag.path) else { return }
        try? FileManager.default.removeItem(at: flag)
        BoxLog.write("return flag received container=\(target), hiding guest")
        desiredVisibleContainerID = nil
        reconcilePresentation()
    }

    /// Return-to-host via control URL (guest opened seal://box-launch?
    /// app-id=ui): hide the named guest, or the visible one.
    func handleReturnToHostRequest(containerID: UUID?) {
        if let containerID {
            try? FileManager.default.removeItem(
                at: returnFlagURL(containerID: containerID))
            if desiredVisibleContainerID == containerID
                || visibleContainerID == containerID {
                BoxLog.write("return url received container=\(containerID), hiding guest")
                desiredVisibleContainerID = nil
                reconcilePresentation()
                return
            }
            BoxLog.write("return url received container=\(containerID) "
                + "but guest not visible, ignored")
            return
        }
        BoxLog.write("return url received (no container), hiding visible guest")
        hideVisibleGuest()
    }

    @objc private func appDidBecomeActive() {
        reconcilePresentation()
    }

    func isRunning(containerID: UUID) -> Bool {
        if terminating[containerID] != nil { return true }
        return controllers[containerID]?.isAppRunning == true
    }

    /// Starts the guest in a LiveProcess extension and presents its scene.
    /// See BoxMultitaskLaunchResult for the outcome contract.
    func launch(appID: UUID, containerID: UUID) async -> BoxMultitaskLaunchResult {
        while let inFlight = inFlightLaunches[containerID] {
            let generation = launchGenerations[containerID]
            let result = await inFlight.value
            // If that launch was cancelled by a close, this call is a new
            // intent (reopen) and must start fresh rather than inherit
            // the cancellation.
            if let generation, cancelledGenerations.contains(generation) {
                // Clear the finished launch ourselves; waiting for the
                // original caller would spin on the main actor.
                if launchGenerations[containerID] == generation {
                    inFlightLaunches[containerID] = nil
                    launchGenerations[containerID] = nil
                }
                cancelledGenerations.remove(generation)
                continue
            }
            if result == .started, let vc = controllers[containerID], vc.isAppRunning {
                // Joining a successful launch still means "show it".
                desiredVisibleContainerID = containerID
                reconcilePresentation()
                return .started
            }
            // The original caller owns the outcome (including the
            // classic-mode fallback on failure); a joining caller must
            // not trigger a second fallback launch, and must not claim
            // the guest is running when it is not.
            return .cancelled
        }
        let generation = UUID()
        launchGenerations[containerID] = generation
        let task = Task { @MainActor in
            await self.launchInternal(appID: appID, containerID: containerID,
                                      generation: generation)
        }
        inFlightLaunches[containerID] = task
        let result = await task.value
        if launchGenerations[containerID] == generation {
            inFlightLaunches[containerID] = nil
            launchGenerations[containerID] = nil
        }
        cancelledGenerations.remove(generation)
        return result
    }

    private func isCancelled(_ generation: UUID) -> Bool {
        cancelledGenerations.contains(generation)
    }

    private func launchInternal(appID: UUID, containerID: UUID,
                                generation: UUID) async -> BoxMultitaskLaunchResult {
        // A previous process for this container may still be dying;
        // never run two processes on one container.
        await waitForTermination(containerID: containerID)
        if isCancelled(generation) { return .cancelled }

        if let existing = controllers[containerID] {
            if existing.isAppRunning {
                desiredVisibleContainerID = containerID
                reconcilePresentation()
                return .started
            }
            // Dead controller left behind: clear it (and any stale
            // visibility claim) before replacing it.
            discard(containerID: containerID, vc: existing)
        }

        // Storage preflight: migrate legacy guests into the group
        // container first; if no group container resolved this install
        // (signing profile without the group), the extension sandbox
        // will block guest mmap, so skip multitask entirely and let
        // the caller fall back to classic instead of black-screening.
        BoxStorage.migrateLegacyDataIfNeeded()
        BoxStorage.logResolutionIfNeeded()
        guard BoxStorage.isUsingAppGroup else {
            BoxLog.write("multitask skipped legacy-private-root container=\(containerID), falling back to classic")
            return .failed
        }
        try? FileManager.default.removeItem(at: guestReadyFlagURL(containerID: containerID))
        registerReturnNotification(containerID: containerID)
        // A flag left by a previous session must not hide this launch.
        try? FileManager.default.removeItem(
            at: returnFlagURL(containerID: containerID))
        guard let vc = BoxGuestSceneViewController(
            appID: appID.uuidString,
            containerID: containerID.uuidString,
            delegate: self
        ) else {
            BoxLog.write("multitask start failed container=\(containerID), falling back to classic")
            return .failed
        }
        controllers[containerID] = vc
        runningContainerIDs.insert(containerID)

        // Bounded wait: a spawn that never calls back must not hang the
        // launch (and every joining launch) forever.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if let pending = self.pendingStarts[containerID], pending.vc === vc {
                self.pendingStarts[containerID] = nil
                pending.continuation.resume(returning: false)
            }
        }
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pendingStarts[containerID] = PendingStart(vc: vc, continuation: continuation)
        }
        guard started else {
            BoxLog.write("multitask start failed container=\(containerID), falling back to classic")
            await failAndWaitForDeath(containerID: containerID, vc: vc)
            return .failed
        }
        if isCancelled(generation) {
            terminateAndTrack(containerID: containerID, vc: vc)
            return .cancelled
        }

        // beginExtensionRequest handing back an identifier only means the
        // extension process was spawned; the guest bootstrap inside it can
        // still fail and the process dies before any scene exists. Wait
        // for the hosting plumbing to report ready (presenter + scene),
        // an exit, or a bounded timeout — not a fixed sleep.
        let deadline = Date().addingTimeInterval(10)
        while !vc.isSceneReady {
            if isCancelled(generation) {
                terminateAndTrack(containerID: containerID, vc: vc)
                return .cancelled
            }
            if controllers[containerID] !== vc || !vc.isAppRunning {
                BoxLog.write("multitask guest died during startup container=\(containerID), falling back to classic")
                await failAndWaitForDeath(containerID: containerID, vc: vc)
                return .failed
            }
            if Date() > deadline {
                BoxLog.write("multitask scene not ready in time container=\(containerID), falling back to classic")
                await failAndWaitForDeath(containerID: containerID, vc: vc)
                return .failed
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Scene-ready only proves the extension's hosting plumbing
        // exists; the guest bootstrap inside can still die a beat
        // later (dlopen failure), and presenting that scene is the
        // black screen. Hold presentation for a short survival
        // window: a guest that dies here is a startup failure and
        // falls back to classic mode instead of hanging black.
        let survivalDeadline = Date().addingTimeInterval(5)
        while Date() < survivalDeadline {
            if isCancelled(generation) {
                terminateAndTrack(containerID: containerID, vc: vc)
                return .cancelled
            }
            if controllers[containerID] !== vc || !vc.isAppRunning {
                BoxLog.write("multitask guest died after scene ready container=\(containerID), falling back to classic")
                await failAndWaitForDeath(containerID: containerID, vc: vc)
                return .failed
            }
            if FileManager.default.fileExists(
                atPath: guestReadyFlagURL(containerID: containerID).path) {
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if isCancelled(generation) {
            terminateAndTrack(containerID: containerID, vc: vc)
            return .cancelled
        }
        guard FileManager.default.fileExists(
            atPath: guestReadyFlagURL(containerID: containerID).path) else {
            BoxLog.write("multitask guest never ready container=\(containerID), falling back to classic")
            await failAndWaitForDeath(containerID: containerID, vc: vc)
            return .failed
        }
        desiredVisibleContainerID = containerID
        reconcilePresentation()
        BoxLog.write("multitask guest presented container=\(containerID)")
        return .started
    }

    func close(appID: UUID) {
        let matches = controllers.filter { $0.value.appID == appID.uuidString }
        for (containerID, _) in matches {
            close(containerID: containerID)
        }
    }

    func close(containerID: UUID) {
        // Cancel an in-flight launch for this container even if its
        // controller has not been stored yet.
        if let generation = launchGenerations[containerID] {
            cancelledGenerations.insert(generation)
        }
        guard let vc = controllers[containerID] else { return }
        if desiredVisibleContainerID == containerID {
            desiredVisibleContainerID = nil
        }
        terminateAndTrack(containerID: containerID, vc: vc)
        reconcilePresentation()
    }

    /// Home-button return: hide the guest scene, Seal UI is underneath.
    /// The guest process keeps running.
    func hideVisibleGuest() {
        desiredVisibleContainerID = nil
        reconcilePresentation()
    }

    // MARK: - Termination tracking

    private func terminateAndTrack(containerID: UUID, vc: BoxGuestSceneViewController) {
        if controllers[containerID] === vc {
            controllers[containerID] = nil
        }
        if desiredVisibleContainerID == containerID {
            desiredVisibleContainerID = nil
        }
        terminating[containerID] = vc
        vc.terminate()
        reconcilePresentation()
        // Safety net: SIGKILL follows SIGTERM after 3s in the view
        // controller, so an exit callback that never arrives must not
        // block this container forever.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if self.terminating[containerID] === vc {
                BoxLog.write("multitask termination timed out container=\(containerID), clearing")
                self.terminating[containerID] = nil
                self.runningContainerIDs.remove(containerID)
                vc.invalidateSceneResources()
            }
        }
    }

    private func waitForTermination(containerID: UUID) async {
        let deadline = Date().addingTimeInterval(9)
        while terminating[containerID] != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Failure path before classic fallback: if the extension process
    /// is still alive, kill it and wait (bounded) for its exit so the
    /// classic guest never shares the container with a dying process.
    private func failAndWaitForDeath(containerID: UUID,
                                     vc: BoxGuestSceneViewController) async {
        if vc.isProcessAlive {
            terminateAndTrack(containerID: containerID, vc: vc)
            let deadline = Date().addingTimeInterval(4)
            while terminating[containerID] === vc, Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        } else {
            discard(containerID: containerID, vc: vc)
        }
    }

    /// Removes a failed/dead controller without tracking termination
    /// (its process is already gone or never started).
    private func discard(containerID: UUID, vc: BoxGuestSceneViewController) {
        if controllers[containerID] === vc {
            controllers[containerID] = nil
        }
        if desiredVisibleContainerID == containerID {
            desiredVisibleContainerID = nil
        }
        runningContainerIDs.remove(containerID)
        vc.invalidateSceneResources()
        if visibleContainerID == containerID, vc.presentingViewController != nil,
           !presentationTransitionInFlight {
            presentationTransitionInFlight = true
            vc.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                self.presentationTransitionInFlight = false
                if self.visibleContainerID == containerID {
                    self.visibleContainerID = nil
                }
                self.reconcilePresentation()
            }
        } else {
            if visibleContainerID == containerID, vc.presentingViewController == nil {
                visibleContainerID = nil
            }
            reconcilePresentation()
        }
    }

    // MARK: - Presentation state machine

    private func reconcilePresentation() {
        guard !presentationTransitionInFlight else { return }

        if let visible = visibleContainerID, visible != desiredVisibleContainerID {
            guard let vc = controllers[visible] ?? terminating[visible],
                  vc.presentingViewController != nil else {
                visibleContainerID = nil
                reconcilePresentation()
                return
            }
            presentationTransitionInFlight = true
            vc.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                self.presentationTransitionInFlight = false
                if self.visibleContainerID == visible {
                    self.visibleContainerID = nil
                }
                self.reconcilePresentation()
            }
            return
        }

        guard let desired = desiredVisibleContainerID else { return }
        guard let vc = controllers[desired] else {
            desiredVisibleContainerID = nil
            return
        }
        if visibleContainerID == desired, vc.presentingViewController != nil {
            return
        }
        // Stale visibility claim: the controller is not actually
        // presented, so present it for real instead of trusting state.
        if visibleContainerID == desired, vc.presentingViewController == nil {
            visibleContainerID = nil
        }
        if let failedAt = lastPresentFailureAt,
           Date().timeIntervalSince(failedAt) < 1 {
            schedulePresentationRetry()
            return
        }
        guard let presenter = availablePresenter() else {
            // Alert/sheet on top or app in background: keep the healthy
            // guest hidden and retry; never terminate it for this.
            schedulePresentationRetry()
            return
        }
        presentationTransitionInFlight = true
        presenter.present(vc, animated: true) { [weak self] in
            guard let self else { return }
            self.presentationTransitionInFlight = false
            if vc.presentingViewController != nil {
                self.visibleContainerID = desired
                self.lastPresentFailureAt = nil
            } else {
                self.lastPresentFailureAt = Date()
            }
            // desired may have changed mid-transition; reconcile below
            // dismisses again if this guest is no longer wanted.
            self.reconcilePresentation()
        }
    }

    /// Topmost view controller that can present a fullscreen guest, or
    /// nil when presentation must wait (no foreground scene, or a modal
    /// we do not own — alert/sheet — is already being presented).
    private func availablePresenter() -> UIViewController? {
        guard UIApplication.shared.applicationState == .active else { return nil }
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else { return nil }
        var presenter = root
        while let presented = presenter.presentedViewController {
            if presented is BoxGuestSceneViewController {
                // Our own guest is on top; reconcile dismisses it first
                // when it is not the desired one.
                return nil
            }
            presenter = presented
        }
        // A view controller already presenting something cannot present
        // the guest; the loop above ends at the topmost presented one,
        // which can present unless it is an alert.
        if presenter is UIAlertController { return nil }
        if presenter.isBeingDismissed || presenter.isBeingPresented { return nil }
        return presenter
    }

    private func schedulePresentationRetry() {
        guard presentationRetryTask == nil else { return }
        presentationRetryTask = Task { @MainActor in
            // Bounded retry while a guest wants to be visible; the
            // didBecomeActive hook covers longer waits.
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if self.desiredVisibleContainerID == nil
                    || self.visibleContainerID == self.desiredVisibleContainerID {
                    break
                }
                self.reconcilePresentation()
            }
            self.presentationRetryTask = nil
        }
    }

    // MARK: - Return notification (per-container identity)

    /// The guest posts `com.mjorb.seal.box.returnToHost.<containerUUID>`
    /// (Darwin notifications carry no userInfo, so identity rides in the
    /// name). Only the named guest can hide itself; the legacy generic
    /// name is not observed.
    private func registerReturnNotification(containerID: UUID) {
        guard !registeredReturnNotifications.contains(containerID) else { return }
        registeredReturnNotifications.insert(containerID)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        let name = "com.mjorb.seal.box.returnToHost.\(containerID.uuidString.lowercased())"
        CFNotificationCenterAddObserver(
            center, observer,
            { _, observer, name, _, _ in
                guard let observer, let name else { return }
                let manager = Unmanaged<BoxMultitaskManager>.fromOpaque(observer).takeUnretainedValue()
                let rawName = name.rawValue as String
                Task { @MainActor in
                    manager.handleReturnNotification(name: rawName)
                }
            },
            name as CFString,
            nil, .deliverImmediately
        )
    }

    private func handleReturnNotification(name: String) {
        let prefix = "com.mjorb.seal.box.returnToHost."
        guard name.hasPrefix(prefix),
              let containerID = UUID(uuidString: String(name.dropFirst(prefix.count)))
        else { return }
        if desiredVisibleContainerID == containerID || visibleContainerID == containerID {
            BoxLog.write("return notification received container=\(containerID), hiding guest")
            desiredVisibleContainerID = nil
            reconcilePresentation()
        } else {
            // Never silent: a return tap that does not hide the guest
            // must leave the reason in box.log.
            BoxLog.write("return notification received container=\(containerID) "
                + "but guest not visible desired=\(String(describing: desiredVisibleContainerID)) "
                + "visible=\(String(describing: visibleContainerID)), ignored")
        }
    }
}

extension BoxMultitaskManager: BoxGuestSceneViewControllerDelegate {
    nonisolated func boxGuestSceneVCAppDidExit(_ vc: BoxGuestSceneViewController) {
        Task { @MainActor in
            guard let containerID = UUID(uuidString: vc.containerID) else { return }
            let isCurrent = controllers[containerID] === vc
            let isTerminating = terminating[containerID] === vc
            guard isCurrent || isTerminating else {
                // Late exit from a replaced guest: never touch the new one.
                BoxLog.write("stale guest exit ignored container=\(containerID)")
                return
            }
            BoxLog.write("multitask guest exited container=\(containerID)")
            if isTerminating {
                terminating[containerID] = nil
            }
            if isCurrent {
                controllers[containerID] = nil
            }
            runningContainerIDs.remove(containerID)
            if desiredVisibleContainerID == containerID {
                desiredVisibleContainerID = nil
            }
            // If its scene is on screen, reconcile dismisses it; the
            // controller stays reachable through the dismiss closure
            // via visibleContainerID bookkeeping below.
            if visibleContainerID == containerID, vc.presentingViewController != nil,
               !presentationTransitionInFlight {
                presentationTransitionInFlight = true
                vc.dismiss(animated: true) { [weak self] in
                    guard let self else { return }
                    self.presentationTransitionInFlight = false
                    if self.visibleContainerID == containerID {
                        self.visibleContainerID = nil
                    }
                    self.reconcilePresentation()
                }
            } else {
                if visibleContainerID == containerID, vc.presentingViewController == nil {
                    visibleContainerID = nil
                }
                reconcilePresentation()
            }
            // A startup wait may still be polling this controller.
            if let pending = pendingStarts[containerID], pending.vc === vc {
                pendingStarts[containerID] = nil
                pending.continuation.resume(returning: false)
            }
        }
    }

    nonisolated func boxGuestSceneVC(_ vc: BoxGuestSceneViewController,
                                     didInitializeWithError error: Error?) {
        Task { @MainActor in
            guard let containerID = UUID(uuidString: vc.containerID) else { return }
            guard let pending = pendingStarts[containerID], pending.vc === vc else {
                // Stale or duplicate initialization callback.
                return
            }
            pendingStarts[containerID] = nil
            pending.continuation.resume(returning: error == nil)
        }
    }
}
