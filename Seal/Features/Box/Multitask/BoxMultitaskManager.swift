import Foundation
import UIKit

/// Host-side owner of running Box guests (phase 2 multitask). Each guest
/// runs in its own BoxLiveProcess extension process; its scene is hosted
/// fullscreen inside Seal. Returning home hides the guest scene and shows
/// Seal again — neither process exits. Guests stay alive in `running`
/// until closed or they exit on their own.
@MainActor
final class BoxMultitaskManager: NSObject, ObservableObject {
    static let shared = BoxMultitaskManager()

    @Published private(set) var runningContainerIDs: Set<UUID> = []
    private var controllers: [UUID: BoxGuestSceneViewController] = [:]
    private var visibleContainerID: UUID?
    private var pendingStarts: [UUID: CheckedContinuation<Bool, Never>] = [:]

    private override init() {
        super.init()
        // Guest home button posts this Darwin notification from inside the
        // extension process (BoxReturnToHost, BOX_LIVEPROCESS path).
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center, observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<BoxMultitaskManager>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    BoxLog.write("return notification received, hiding guest")
                    manager.hideVisibleGuest()
                }
            },
            "com.mjorb.seal.box.returnToHost" as CFString,
            nil, .deliverImmediately
        )
    }

    func isRunning(containerID: UUID) -> Bool {
        controllers[containerID]?.isAppRunning == true
    }

    /// Starts the guest in a LiveProcess extension and presents its scene.
    /// Returns false when the extension could not start so the caller can
    /// fall back to classic mode.
    func launch(appID: UUID, containerID: UUID) async -> Bool {
        if let existing = controllers[containerID], existing.isAppRunning {
            present(existing, containerID: containerID)
            return true
        }
        controllers[containerID] = nil
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pendingStarts[containerID] = continuation
            guard let vc = BoxGuestSceneViewController(
                appID: appID.uuidString,
                containerID: containerID.uuidString,
                delegate: self
            ) else {
                pendingStarts[containerID] = nil
                continuation.resume(returning: false)
                return
            }
            controllers[containerID] = vc
        }
        guard started, let vc = controllers[containerID] else {
            BoxLog.write("multitask start failed container=\(containerID), falling back to classic")
            controllers[containerID] = nil
            return false
        }
        // beginExtensionRequest handing back an identifier only means the
        // extension process was spawned; the guest bootstrap inside it can
        // still fail (bookmark/sandbox/conversion) and the process dies
        // before any scene exists. Wait briefly and require the process to
        // still be alive, otherwise fall back to classic mode instead of
        // presenting a dead scene.
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if controllers[containerID] == nil || !vc.isAppRunning {
                BoxLog.write("multitask guest died during startup container=\(containerID), falling back to classic")
                controllers[containerID] = nil
                return false
            }
        }
        runningContainerIDs.insert(containerID)
        guard present(vc, containerID: containerID) else {
            BoxLog.write("multitask present failed (no root view controller), falling back to classic")
            vc.terminate()
            controllers[containerID] = nil
            runningContainerIDs.remove(containerID)
            return false
        }
        BoxLog.write("multitask guest presented container=\(containerID)")
        return true
    }

    func close(appID: UUID) {
        for (containerID, vc) in controllers where vc.appID == appID.uuidString {
            close(containerID: containerID)
        }
    }

    func close(containerID: UUID) {
        guard let vc = controllers[containerID] else { return }
        if visibleContainerID == containerID {
            hideVisibleGuest()
        }
        vc.terminate()
        controllers[containerID] = nil
        runningContainerIDs.remove(containerID)
    }

    /// Home-button return: hide the guest scene, Seal UI is underneath.
    /// The guest process keeps running.
    func hideVisibleGuest() {
        guard let containerID = visibleContainerID,
              let vc = controllers[containerID] else { return }
        visibleContainerID = nil
        vc.dismiss(animated: true)
    }

    @discardableResult
    private func present(_ vc: BoxGuestSceneViewController, containerID: UUID) -> Bool {
        if visibleContainerID == containerID { return true }
        if visibleContainerID != nil {
            hideVisibleGuest()
        }
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else { return false }
        var presenter = root
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        visibleContainerID = containerID
        presenter.present(vc, animated: true)
        return true
    }
}

extension BoxMultitaskManager: BoxGuestSceneViewControllerDelegate {
    nonisolated func boxGuestSceneVCAppDidExit(_ vc: BoxGuestSceneViewController) {
        Task { @MainActor in
            guard let containerID = UUID(uuidString: vc.containerID) else { return }
            if visibleContainerID == containerID {
                visibleContainerID = nil
                vc.dismiss(animated: true)
            }
            BoxLog.write("multitask guest exited container=\(containerID)")
            controllers[containerID] = nil
            runningContainerIDs.remove(containerID)
        }
    }

    nonisolated func boxGuestSceneVC(_ vc: BoxGuestSceneViewController,
                                     didInitializeWithError error: Error?) {
        Task { @MainActor in
            guard let containerID = UUID(uuidString: vc.containerID) else { return }
            pendingStarts.removeValue(forKey: containerID)?.resume(returning: error == nil)
        }
    }
}
