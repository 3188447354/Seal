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
    /// User-visible storage-mode notice for the Box UI (group
    /// unavailable / escape staging / escape failure). Nil in the
    /// normal App Group mode.
    @Published private(set) var storageNotice: String?
    private var controllers: [UUID: BoxGuestSceneViewController] = [:]
    /// Box root each running/launching guest runs from (group root or
    /// escape staging root); flag files live there.
    private var launchRoots: [UUID: URL] = [:]
    /// Closed guests whose process exit has not been observed yet.
    private var terminating: [UUID: BoxGuestSceneViewController] = [:]
    private var visibleContainerID: UUID?
    /// Per-container background keep-alive (runtime setting): off
    /// means returning home closes the guest instead of hiding it.
    private var keepAliveByContainer: [UUID: Bool] = [:]

    func setKeepAlive(containerID: UUID, keepAlive: Bool) {
        keepAliveByContainer[containerID] = keepAlive
    }
    private var desiredVisibleContainerID: UUID?
    private var presentationTransitionInFlight = false
    private var presentationTransitionGeneration = 0
    private var presentationRetryTask: Task<Void, Never>?
    private var lastPresentFailureAt: Date?

    private struct PendingStart {
        let vc: BoxGuestSceneViewController
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var pendingStarts: [UUID: PendingStart] = [:]
    private var inFlightLaunches: [UUID: Task<BoxMultitaskLaunchResult, Never>] = [:]
    /// Cross-container single flight: one guest launch (staging copy,
    /// spawn, ready gate, presentation intent) at a time, so two
    /// containers cannot race staging/presentation. Waiters are told
    /// via storageNotice/log instead of silently queueing.
    private var globalLaunchOwner: UUID?
    private var launchGenerations: [UUID: UUID] = [:]
    private var cancelledGenerations: Set<UUID> = []
    private var registeredReturnNotifications: Set<UUID> = []
    private var returnFlagPollTask: Task<Void, Never>?
    /// Side dock per guest controller + launch order for dock items.
    private var dockViews: [UUID: BoxSideDockView] = [:]
    private var launchOrder: [UUID] = []
    /// Name/icon cache from the import library for dock items.
    private var appMetadata: [UUID: (name: String, icon: UIImage?)] = [:]
    private var lastMetadataRefreshAt: Date?
    /// Guest-to-guest switch crossfade: snapshot of the outgoing guest
    /// held over the window while dismiss/present run unanimated, so
    /// Seal UI never flashes between guests.
    private var switchSnapshot: UIView?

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
        (launchRoots[containerID] ?? BoxStorage.rootURL).appendingPathComponent(
            "return-request-\(containerID.uuidString.lowercased()).flag")
    }

    private func guestReadyFlagURL(containerID: UUID) -> URL {
        (launchRoots[containerID] ?? BoxStorage.rootURL).appendingPathComponent(
            "guest-ready-\(containerID.uuidString.lowercased()).flag")
    }

    /// Scan every running/desired/visible container, not just the
    /// visible one: a return flag written late (after another channel
    /// already hid the guest) must be cleared while hidden, or it
    /// would instantly re-hide the guest on re-entry.
    private func pollReturnFlags() {
        var targets = Set(controllers.keys)
        if let desiredVisibleContainerID { targets.insert(desiredVisibleContainerID) }
        if let visibleContainerID { targets.insert(visibleContainerID) }
        for target in targets {
            let flag = returnFlagURL(containerID: target)
            guard FileManager.default.fileExists(atPath: flag.path) else { continue }
            try? FileManager.default.removeItem(at: flag)
            if target == desiredVisibleContainerID || target == visibleContainerID {
                BoxLog.write("return flag received container=\(target), hiding guest")
                desiredVisibleContainerID = nil
                reconcilePresentation()
            } else {
                BoxLog.write("stale return flag cleared container=\(target)")
            }
        }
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
                try? FileManager.default.removeItem(
                    at: returnFlagURL(containerID: containerID))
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
        // Global single flight across containers (see globalLaunchOwner).
        while let owner = globalLaunchOwner, owner != containerID {
            BoxLog.write("launch queued behind container=\(owner) container=\(containerID)")
            storageNotice = "已有客应用正在启动，本次启动排队等待。"
            if let ownerTask = inFlightLaunches[owner] {
                _ = await ownerTask.value
            } else {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            // The owner may have been this container's launch in the
            // meantime (join path above on the next loop iteration).
            if inFlightLaunches[containerID] != nil {
                return await launch(appID: appID, containerID: containerID)
            }
        }
        globalLaunchOwner = containerID
        defer {
            if globalLaunchOwner == containerID { globalLaunchOwner = nil }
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

    /// Classic-mode occupancy: a classic guest replaces the Seal
    /// process, so while the host UI is up the only live classic
    /// occupancy is a classic launch in flight (selection written,
    /// relaunch pending) or a guestRunning marker written after this
    /// UI process started. Either way the container must not be
    /// double-opened in multitask.
    private func classicOccupancy() -> String? {
        let defaults = UserDefaults.standard
        if let selected = defaults.string(forKey: "box.selectedAppID"),
           selected != "ui" {
            let requestedAt = defaults.double(forKey: "box.hostLaunchRequestedAt")
            if requestedAt > 0,
               Date().timeIntervalSince1970 - requestedAt < 120 {
                return "classic launch in flight selected=\(selected)"
            }
        }
        // A bare guestRunning marker without a fresh selection is
        // stale (the host-UI bootstrap clears it on entry); it must
        // not block multitask forever.
        return nil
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
                // Re-entry: a return flag left from the previous
                // showing must not hide this one.
                try? FileManager.default.removeItem(
                    at: returnFlagURL(containerID: containerID))
                desiredVisibleContainerID = containerID
                reconcilePresentation()
                return .started
            }
            // Dead controller left behind: clear it (and any stale
            // visibility claim) before replacing it.
            discard(containerID: containerID, vc: existing)
        }

        if let occupancy = classicOccupancy() {
            BoxLog.write("multitask refused classic occupancy container=\(containerID) \(occupancy)")
            storageNotice = "经典模式客应用正在启动/运行中，已拒绝多任务双开同一容器。"
            return .cancelled
        }

        // Storage preflight. Acceptance: multitask must genuinely work
        // in this install shape — classic fallback (home screen, manual
        // Seal entry) is the last resort, not the plan. Order:
        // 1. App Group root, when the host resolved a group AND the
        //    extension declares the same group (a host-only group
        //    still sandbox-blocks guest mmap in the extension).
        // 2. Escape staging: guest bundle copied into the extension's
        //    own container via hotd0g, data/log single-copy behind
        //    symlinks + narrow bookmarks.
        // 3. Classified failure -> .failed, caller falls back to
        //    classic with the reason in box.log and the Box UI.
        BoxStorage.migrateLegacyDataIfNeeded()
        BoxStorage.logResolutionIfNeeded()
        let launchRoot: URL
        if BoxStorage.isUsingAppGroup,
           BoxStorage.extensionGroupMatch() != .mismatches {
            launchRoot = BoxStorage.rootURL
            storageNotice = nil
            BoxLog.write("multitask storage app-group container=\(containerID)")
        } else {
            let reason = BoxStorage.isUsingAppGroup
                ? "extension group mismatch" : "no app group container"
            BoxLog.write("multitask storage escape staging container=\(containerID) reason=\(reason)")
            storageNotice = "App Group 不可用（\(reason == "no app group container" ? "当前签名未授权共享组" : "宿主与扩展的组不一致")），"
                + "正在用逃逸通道把客应用拷入扩展容器多任务运行。"
            var staged = await Task.detached(priority: .userInitiated) {
                BoxStorage.prepareEscapeStaging(appID: appID, containerID: containerID)
            }.value
            if staged.root == nil,
               staged.failure?.contains("not found") == true {
                // The extension container is created on its first run;
                // probe-spawn it once, then stage again.
                BoxLog.write("escape staging extension container missing, probing extension")
                await probeExtensionContainer()
                staged = await Task.detached(priority: .userInitiated) {
                    BoxStorage.prepareEscapeStaging(appID: appID, containerID: containerID)
                }.value
            }
            if isCancelled(generation) { return .cancelled }
            guard let root = staged.root else {
                let failure = staged.failure ?? "unknown"
                BoxLog.write("multitask escape staging failed container=\(containerID) reason=\(failure), falling back to classic")
                storageNotice = "App Group 不可用，逃逸通道也未能建立（\(failure)）。"
                    + "本次只能经典模式运行（会退出 Seal 界面）；重签时授权 App Group 或开启 iCloud 云盘后重试多任务。"
                return .failed
            }
            launchRoot = root
            storageNotice = "App Group 不可用，已用逃逸通道把客应用拷入扩展容器多任务运行，返回 Seal 不退出。"
            BoxLog.write("multitask storage escape-staging container=\(containerID)")
        }
        // Identity recheck before spawn: folders must match the
        // requested app/container (and staged copy must correspond
        // in escape mode); mismatch fails here, never spawns.
        if let identityFailure = BoxStorage.verifyLaunchIdentity(
            appID: appID, containerID: containerID, launchRoot: launchRoot) {
            BoxLog.write("multitask identity recheck failed container=\(containerID) reason=\(identityFailure), not spawning")
            storageNotice = "客应用身份复核失败（\(identityFailure)），已停止启动，未运行任何客应用。"
            return .failed
        }
        launchRoots[containerID] = launchRoot
        try? FileManager.default.removeItem(at: guestReadyFlagURL(containerID: containerID))
        registerReturnNotification(containerID: containerID)
        // A flag left by a previous session must not hide this launch.
        try? FileManager.default.removeItem(
            at: returnFlagURL(containerID: containerID))
        guard let vc = BoxGuestSceneViewController(
            appID: appID.uuidString,
            containerID: containerID.uuidString,
            rootPath: launchRoot.path,
            delegate: self
        ) else {
            BoxLog.write("multitask start failed container=\(containerID), falling back to classic")
            launchRoots[containerID] = nil
            return .failed
        }
        controllers[containerID] = vc
        if !launchOrder.contains(containerID) { launchOrder.append(containerID) }
        installDock(vc: vc, containerID: containerID)
        refreshAppMetadata()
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

        // Ready gate, one bounded deadline for the whole startup:
        // spawn -> hosting plumbing (presenter + scene) -> bootstrap
        // ready flag (written just before the guest main runs, after
        // dlopen/TweakLoader/entry checks). The guest is not presented
        // before the gate passes, so a slow large guest waits behind
        // the Seal launch spinner instead of a black scene — the
        // deadline is generous (45s) for that reason; the old 10s+5s
        // split false-failed slow dlopens into classic mode. Every
        // exit from the gate is defined: ready, died, cancelled, or
        // timeout, each logged with its phase.
        let deadline = Date().addingTimeInterval(45)
        var readyAt: Date?
        while true {
            if isCancelled(generation) {
                terminateAndTrack(containerID: containerID, vc: vc)
                return .cancelled
            }
            if controllers[containerID] !== vc || !vc.isAppRunning {
                BoxLog.write("multitask guest died during startup container=\(containerID) sceneReady=\(vc.isSceneReady), falling back to classic")
                await failAndWaitForDeath(containerID: containerID, vc: vc)
                return .failed
            }
            if readyAt == nil, vc.isSceneReady,
               FileManager.default.fileExists(
                   atPath: guestReadyFlagURL(containerID: containerID).path) {
                readyAt = Date()
                BoxLog.write("multitask guest ready container=\(containerID)")
            }
            // Short survival window after ready: a guest that dies
            // in its first moments is a startup failure, not a
            // presented black scene.
            if let readyAt, Date().timeIntervalSince(readyAt) >= 1.2 {
                break
            }
            if Date() > deadline {
                BoxLog.write("multitask guest not ready in time container=\(containerID) sceneReady=\(vc.isSceneReady) readyFlag=\(readyAt != nil), falling back to classic")
                await failAndWaitForDeath(containerID: containerID, vc: vc)
                return .failed
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if isCancelled(generation) {
            terminateAndTrack(containerID: containerID, vc: vc)
            return .cancelled
        }
        desiredVisibleContainerID = containerID
        reconcilePresentation()
        BoxLog.write("multitask guest presented container=\(containerID)")
        return .started
    }

    /// Spawn the extension once with an empty request so the system
    /// creates its data container (escape staging needs it to exist).
    /// The extension entry rejects the empty request and exits; the
    /// container remains. Bounded; failure is logged, not fatal here —
    /// the staging retry reports the real outcome.
    private func probeExtensionContainer() async {
        guard let hostID = Bundle.main.bundleIdentifier else { return }
        let extensionID = hostID + ".BoxLiveProcess"
        // begin/cancel are private NSExtension methods declared only
        // in FoundationPrivate.h (ObjC side); Swift cannot see them,
        // so the probe itself lives on BoxGuestSceneViewController.
        let spawned: Bool = await withCheckedContinuation { continuation in
            BoxGuestSceneViewController.probeExtensionContainer(
                withIdentifier: extensionID
            ) { spawned in
                continuation.resume(returning: spawned)
            }
        }
        BoxLog.write("extension probe finished spawned=\(spawned)")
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

    // MARK: - Side dock

    private func installDock(vc: BoxGuestSceneViewController, containerID: UUID) {
        let dock = BoxSideDockView(frame: vc.view.bounds)
        dock.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dock.itemsProvider = { [weak self] in
            self?.dockItems(currentContainerID: containerID) ?? []
        }
        dock.onSelectGuest = { [weak self] target in
            self?.switchToGuest(containerID: target)
        }
        dock.onReturnHome = { [weak self] in
            BoxLog.write("side dock home hiding guest container=\(containerID)")
            self?.hideVisibleGuest()
        }
        dockViews[containerID] = dock
        vc.hostOverlayView = dock
        BoxLog.write("side dock installed container=\(containerID) frame=\(Int(dock.frame.width))x\(Int(dock.frame.height))")
    }

    private func dockItems(currentContainerID: UUID) -> [BoxDockItem] {
        refreshAppMetadata()
        return launchOrder.compactMap { containerID in
            guard let vc = controllers[containerID], vc.isAppRunning,
                  let appID = UUID(uuidString: vc.appID) else { return nil }
            let metadata = appMetadata[appID]
            return BoxDockItem(
                containerID: containerID,
                name: metadata?.name ?? "客应用",
                icon: metadata?.icon,
                isCurrent: containerID == currentContainerID)
        }
    }

    private func refreshAppMetadata() {
        if let lastMetadataRefreshAt,
           Date().timeIntervalSince(lastMetadataRefreshAt) < 5 { return }
        lastMetadataRefreshAt = Date()
        Task { @MainActor [weak self] in
            guard let records = try? await BoxImportLibrary.live().list()
            else { return }
            guard let self else { return }
            for record in records {
                self.appMetadata[record.id] = (
                    name: record.name,
                    icon: record.iconData.flatMap { UIImage(data: $0) })
            }
        }
    }

    /// Dock switch: crossfade straight guest-to-guest. The outgoing
    /// guest's snapshot covers the window while dismiss/present run
    /// unanimated underneath, then fades out over the incoming guest —
    /// no Seal UI flash, no black frame.
    func switchToGuest(containerID: UUID) {
        guard controllers[containerID]?.isAppRunning == true else {
            BoxLog.write("side dock switch ignored, guest not running container=\(containerID)")
            return
        }
        if desiredVisibleContainerID == containerID { return }
        BoxLog.write("side dock switch to container=\(containerID)")
        try? FileManager.default.removeItem(
            at: returnFlagURL(containerID: containerID))
        if let visible = visibleContainerID,
           let outgoing = controllers[visible],
           let window = outgoing.view.window {
            // Snapshot must not contain the dock overlay itself, or
            // the closing dock ghosts over the incoming guest.
            let outgoingDock = dockViews[visible]
            outgoingDock?.alpha = 0
            outgoing.view.layoutIfNeeded()
            let snapshot = outgoing.view.snapshotView(afterScreenUpdates: false)
            outgoingDock?.alpha = 1
            if let snapshot {
                snapshot.frame = window.bounds
                snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                snapshot.isOpaque = true
                snapshot.isUserInteractionEnabled = false
                snapshot.backgroundColor = .black
                window.addSubview(snapshot)
                switchSnapshot?.removeFromSuperview()
                switchSnapshot = snapshot
            }
        }
        desiredVisibleContainerID = containerID
        reconcilePresentation()
    }

    private func fadeSwitchSnapshot() {
        guard let snapshot = switchSnapshot else { return }
        switchSnapshot = nil
        // Short plain fade, no scale: scaling the outgoing snapshot
        // double-imaged text/edges over the incoming guest (1.1.5
        // device video ghosting).
        UIView.animate(withDuration: 0.16, delay: 0.03,
                       options: [.curveEaseIn, .allowUserInteraction]) {
            snapshot.alpha = 0
        } completion: { _ in
            snapshot.removeFromSuperview()
        }
    }

    /// Home return: hide the guest scene, Seal UI is underneath.
    /// The guest process keeps running.
    func hideVisibleGuest() {
        fadeSwitchSnapshot()
        if let visible = visibleContainerID ?? desiredVisibleContainerID,
           keepAliveByContainer[visible] == false {
            BoxLog.write("background keep-alive off, closing guest container=\(visible)")
            close(containerID: visible)
            return
        }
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
                self.launchRoots[containerID] = nil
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
            // Match the termination safety net (8s): classic fallback
            // must not share the container with a still-dying guest.
            let deadline = Date().addingTimeInterval(8)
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
        dockViews[containerID] = nil
        launchOrder.removeAll { $0 == containerID }
        if controllers[containerID] === vc {
            controllers[containerID] = nil
        }
        if desiredVisibleContainerID == containerID {
            desiredVisibleContainerID = nil
        }
        runningContainerIDs.remove(containerID)
        launchRoots[containerID] = nil
        vc.invalidateSceneResources()
        if visibleContainerID == containerID, vc.presentingViewController != nil,
           !presentationTransitionInFlight {
            let transition = beginPresentationTransition()
            vc.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                if self.presentationTransitionGeneration == transition {
                    self.presentationTransitionInFlight = false
                }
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

    /// Begin a presentation transition with a watchdog: a dismiss/
    /// present completion that never fires must not wedge the state
    /// machine (every later show/hide/switch would silently no-op).
    /// The watchdog force-clears the in-flight flag and reconciles
    /// from actual presenting state.
    private func beginPresentationTransition() -> Int {
        presentationTransitionInFlight = true
        presentationTransitionGeneration += 1
        let generation = presentationTransitionGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, self.presentationTransitionInFlight,
                  self.presentationTransitionGeneration == generation
            else { return }
            BoxLog.write("presentation transition watchdog fired, reconciling")
            self.fadeSwitchSnapshot()
            self.presentationTransitionInFlight = false
            // Re-derive visibility from reality before reconciling.
            if let visible = self.visibleContainerID,
               (self.controllers[visible] ?? self.terminating[visible])?
                   .presentingViewController == nil {
                self.visibleContainerID = nil
            }
            self.reconcilePresentation()
        }
        return generation
    }

    private func reconcilePresentation() {
        guard !presentationTransitionInFlight else { return }

        if let visible = visibleContainerID, visible != desiredVisibleContainerID {
            guard let vc = controllers[visible] ?? terminating[visible],
                  vc.presentingViewController != nil else {
                visibleContainerID = nil
                reconcilePresentation()
                return
            }
            let transition = beginPresentationTransition()
            let switching = switchSnapshot != nil
            dockViews[visible]?.resetCollapsed()
            vc.dismiss(animated: !switching) { [weak self] in
                guard let self else { return }
                if self.presentationTransitionGeneration == transition {
                    self.presentationTransitionInFlight = false
                }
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
        let transition = beginPresentationTransition()
        let switching = switchSnapshot != nil
        presenter.present(vc, animated: !switching) { [weak self] in
            guard let self else { return }
            if self.presentationTransitionGeneration == transition {
                self.presentationTransitionInFlight = false
            }
            if vc.presentingViewController != nil {
                self.visibleContainerID = desired
                self.lastPresentFailureAt = nil
            } else {
                self.lastPresentFailureAt = Date()
            }
            // desired may have changed mid-transition; reconcile below
            // dismisses again if this guest is no longer wanted.
            if self.visibleContainerID == desired {
                self.fadeSwitchSnapshot()
            }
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
        BoxLog.write("presentation deferred desired=\(String(describing: desiredVisibleContainerID)), retrying")
        presentationRetryTask = Task { @MainActor in
            // Retry for as long as a guest wants to be visible: an
            // alert/sheet/background wait has no bounded duration, and
            // giving up would strand a healthy guest hidden with no
            // landing. The poll is cheap and ends with the intent.
            while !Task.isCancelled {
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
                dockViews[containerID] = nil
                launchOrder.removeAll { $0 == containerID }
            }
            runningContainerIDs.remove(containerID)
            launchRoots[containerID] = nil
            if desiredVisibleContainerID == containerID {
                desiredVisibleContainerID = nil
            }
            // If its scene is on screen, reconcile dismisses it; the
            // controller stays reachable through the dismiss closure
            // via visibleContainerID bookkeeping below.
            if visibleContainerID == containerID, vc.presentingViewController != nil,
               !presentationTransitionInFlight {
                let transition = beginPresentationTransition()
                vc.dismiss(animated: true) { [weak self] in
                    guard let self else { return }
                    if self.presentationTransitionGeneration == transition {
                        self.presentationTransitionInFlight = false
                    }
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
