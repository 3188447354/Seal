import Foundation
import Combine

/// Actual outcomes of a launch attempt. `.running` is only reported after
/// the multitask guest actually started, or after the classic relaunch
/// request was accepted (this process is then replaced by a new Seal
/// process that enters the Guest before UIKit setup).
enum BoxRuntimePhase: Equatable, Sendable {
    case idle
    case preparing(UUID, BoxBootstrapStage)
    case running(UUID)
    case cancelled(UUID)
    case failed(UUID, String)

    var progressTitle: String? {
        // MJ 2026-12-18: an already-prepared guest opens directly
        // with no "opening" copy; progress shows only while the
        // first unpack/sign actually runs.
        if case let .preparing(_, stage) = self, stage == .signingGuest {
            return stage.rawValue
        }
        return nil
    }

    var isPreparing: Bool { progressTitle != nil }
}

enum BoxRuntimeError: LocalizedError, Equatable {
    case busy
    case launchRequestFailed
    case liveProcessFailed

    var code: String {
        switch self {
        case .busy: "SEAL-BOX-526"
        case .launchRequestFailed: "SEAL-BOX-503"
        case .liveProcessFailed: "SEAL-BOX-512"
        }
    }

    var errorDescription: String? {
        let message: String
        switch self {
        case .busy: message = "已有应用正在准备启动，请等它完成后再试。"
        case .launchRequestFailed: message = "启动请求未被系统接受，应用没有启动。请重试；仍失败时重启 Seal 后再试。"
        case .liveProcessFailed: message = "多任务客进程启动失败，已回退经典模式。"
        }
        return message + "（" + code + "）"
    }
}

/// A parsed seal://box-launch control URL. `appID == nil` means the
/// return-to-host request (app-id=ui): show the Box tab, launch nothing.
struct BoxLaunchURLRequest: Equatable, Sendable {
    let appID: UUID?
    let containerID: UUID?
    let openURL: String?

    static func parse(_ url: URL) -> BoxLaunchURLRequest? {
        guard url.scheme?.lowercased() == "seal",
              url.host?.lowercased() == "box-launch",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        var appIDText: String?
        var containerIDText: String?
        var openURL: String?
        for item in components.queryItems ?? [] {
            switch item.name {
            case "app-id": appIDText = item.value
            case "container-id": containerIDText = item.value
            case "open-url":
                guard let value = item.value, value.utf8.count <= 8_192,
                      let data = Data(base64Encoded: value),
                      data.count <= 4_096,
                      let decoded = String(data: data, encoding: .utf8),
                      !decoded.isEmpty else { return nil }
                openURL = decoded
            default:
                continue
            }
        }
        guard let appIDText, !appIDText.isEmpty else { return nil }
        let containerID: UUID?
        if let containerIDText {
            guard let parsed = UUID(uuidString: containerIDText) else { return nil }
            containerID = parsed
        } else {
            containerID = nil
        }
        if appIDText == "ui" {
            return BoxLaunchURLRequest(appID: nil, containerID: containerID, openURL: nil)
        }
        guard let appID = UUID(uuidString: appIDText) else { return nil }
        return BoxLaunchURLRequest(appID: appID, containerID: containerID, openURL: openURL)
    }

    static func isBoxLaunchURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "seal" && url.host?.lowercased() == "box-launch"
    }
}

/// Hand-off for box-launch requests that arrive before the Box tab's view
/// exists (cold start via control URL). The root view deposits the request
/// and switches tabs; the Box library view consumes it when ready and is
/// also notified live when it is already on screen.
@MainActor
enum BoxLaunchRequestInbox {
    static let notification = Notification.Name("com.mjorb.seal.box.launchRequest")
    private(set) static var pending: BoxLaunchURLRequest?

    static func deposit(_ request: BoxLaunchURLRequest) {
        pending = request
        NotificationCenter.default.post(name: notification, object: nil)
    }

    static func consume() -> BoxLaunchURLRequest? {
        defer { pending = nil }
        return pending
    }
}

/// Main-actor session owner for launches: prepare the resident Guest
/// through the library actor, then start it in the multitask extension,
/// falling back to the classic relaunch when the extension cannot start.
/// The launch is awaited end to end: busy state, cancellation and failure
/// all reflect the real outcome instead of a fire-and-forget task.
@MainActor
final class BoxRuntime: ObservableObject {
    @Published private(set) var phase: BoxRuntimePhase = .idle
    private var activeRequest: UUID?

    typealias Prepare = @MainActor () async throws -> BoxLaunchTicket
    /// `.running` only when the guest actually started (multitask) or
    /// the classic relaunch was accepted; `.cancelled` when a close
    /// cancelled the launch (guest not running, no classic fallback);
    /// `.failed` when the launch request was refused.
    enum LaunchOutcome: Equatable, Sendable { case running, cancelled, failed }
    typealias Launch = @MainActor (BoxLaunchTicket) async throws -> LaunchOutcome

    /// Defaults key main.m checks before entering a classic guest: the
    /// selection is only honoured while this timestamp is fresh, so a
    /// failed relaunch cannot turn the next cold start into a surprise
    /// guest entry minutes later.
    static let launchRequestedAtKey = "box.hostLaunchRequestedAt"

    func launch(appID: UUID, library: BoxImportLibrary, hostBundle: URL,
                hostExecutable: URL, openURL: String? = nil) async throws {
        try await attempt(appID: appID, prepare: { [weak self] in
            try await library.prepareGuestForLaunch(
                appID: appID, hostBundle: hostBundle, hostExecutable: hostExecutable
            ) { stage in
                self?.phase = .preparing(appID, stage)
            }
        }, launch: { ticket in
            // A guest-to-guest open-url can only be delivered by the
            // classic path today; multitask has no open-url channel, so
            // do not silently drop it there.
            let settings = BoxRuntimeSettingsStore.load(appID: ticket.appID)
            if openURL == nil, settings.mode != "classic" {
                BoxLog.write("launch app=\(ticket.appID) container=\(ticket.containerID), trying multitask")
                let result = await BoxMultitaskManager.shared.launch(
                    appID: ticket.appID, containerID: ticket.containerID)
                if Task.isCancelled {
                    if result == .started {
                        BoxMultitaskManager.shared.close(containerID: ticket.containerID)
                    }
                    throw CancellationError()
                }
                if result == .started {
                    BoxMultitaskManager.shared.setKeepAlive(
                        containerID: ticket.containerID,
                        keepAlive: settings.backgroundKeepAlive)
                    return .running
                }
                if result == .cancelled { return .cancelled }
                // Multitask failed: record SEAL-BOX-512, consume any
                // box.error the extension bootstrap left behind (it must
                // not surface later as if the classic fallback failed),
                // then fall through to classic mode.
                BoxLog.write("multitask unavailable (\(BoxRuntimeError.liveProcessFailed.code)), classic launch")
                if let stale = BoxConsumeLaunchError() {
                    BoxLog.write("multitask guest error before classic fallback: \(stale)")
                }
            }
            try Task.checkCancellation()
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: Self.launchRequestedAtKey)
            let ok = BoxLaunchGuestApp(ticket.appID.uuidString,
                                       ticket.containerID.uuidString, openURL)
            BoxLog.write("classic launch requested ok=\(ok)")
            if !ok {
                UserDefaults.standard.removeObject(forKey: Self.launchRequestedAtKey)
            }
            return ok ? .running : .failed
        })
    }

    func attempt(appID: UUID, prepare: Prepare, launch: Launch) async throws {
        guard activeRequest == nil else { throw BoxRuntimeError.busy }
        let request = UUID()
        activeRequest = request
        defer { activeRequest = nil }
        phase = .preparing(appID, .preparingGuest)
        // A box.error left over from an earlier attempt is logged and
        // cleared here so it cannot be mistaken for this attempt's result.
        if let stale = BoxConsumeLaunchError() {
            BoxLog.write("stale guest launch error before new attempt: \(stale)")
        }

        do {
            try Task.checkCancellation()
            let ticket = try await prepare()
            try Task.checkCancellation()
            guard ticket.appID == appID else { throw BoxBootstrapError.unsafeContainer }
            phase = .preparing(appID, .launchingGuest)
            switch try await launch(ticket) {
            case .running:
                try Task.checkCancellation()
                phase = .running(appID)
            case .cancelled:
                // Closed during startup: the guest is not running and
                // runningContainerIDs does not contain it, so phase
                // must not claim .running.
                phase = .cancelled(appID)
                throw CancellationError()
            case .failed:
                throw BoxRuntimeError.launchRequestFailed
            }
        } catch is CancellationError {
            phase = .cancelled(appID)
            throw CancellationError()
        } catch {
            // localizedDescription of ImportFailure is only its title
            // (e.g. 无法签名); the reason and code are the diagnosis and
            // must reach box.log and the failure phase verbatim.
            let detail: String
            if let failure = error as? ImportFailure {
                detail = "\(failure.title)：\(failure.reason)（\(failure.code)）"
            } else {
                detail = "\(type(of: error)): \(error.localizedDescription)"
            }
            BoxLog.write("launch failed app=\(appID): \(detail)")
            phase = .failed(appID, detail)
            throw error
        }
    }
}

// Box 1.1.8 test package.

// Box 1.1.8 audit fix.

// Box 1.1.9 inventory sync.

// Box 1.1.9 inventory sync 2.
