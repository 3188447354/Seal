import Foundation
import UIKit
@preconcurrency import Minimuxer

/// The device-side Remote Pairing host used by iOS 27. It only owns the
/// ephemeral Bonjour advertisement and the host identity file; `PairingStore`
/// remains the sole authority for the credential used by signing and install.
@MainActor
final class PhonePairingHost: NSObject, @preconcurrency NetServiceDelegate {
    /// Keep the foreground Live Activity visible through the Rust pairing wait window.
    static let timeoutSeconds: TimeInterval = 310

    enum Event: Equatable {
        case requestingLocalNetwork
        case waitingForSystemConfirmation
        case showingCode(String)
        case completed(URL)
        case cancelled
        case failed(String)
    }

    private static let hostName = "Seal"
    // Apple presents this endpoint as a Mac-like Remote Pairing host.
    private static let hostModel = "Mac17,7"

    private var service: NetService?
    private var activeRunID: UUID?
    private var eventHandler: ((Event) -> Void)?
    private var cancellationToken: UInt64?
    private var isCancelling = false
    private var backgroundAllowance = UIBackgroundTaskIdentifier.invalid
    private var publicationFailure: String?

    func start(onEvent: @escaping (Event) -> Void) {
        guard activeRunID == nil else {
            onEvent(.failed("配对已在进行中。"))
            return
        }
        let runID = UUID()
        guard let outputURL = Self.hostPairingFileURL(runID: runID) else {
            onEvent(.failed("无法准备设备配对所需的本机文件。"))
            return
        }

        activeRunID = runID
        isCancelling = false
        let cancellationToken = Minimuxer.makePhonePairingCancellationToken()
        guard cancellationToken != 0 else {
            activeRunID = nil
            onEvent(.failed("无法启动配对任务。"))
            return
        }
        self.cancellationToken = cancellationToken
        eventHandler = onEvent

        let outputPath = outputURL.path
        let name = Self.hostName
        let model = Self.hostModel
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try Minimuxer.runPhonePairingHost(
                    name: name,
                    model: model,
                    outputPath: outputPath,
                    cancellationToken: cancellationToken,
                    hostAltIRKHex: "",
                    onReady: { advertisement in
                        DispatchQueue.main.async { [weak self] in
                            self?.advertise(advertisement, runID: runID)
                        }
                    },
                    onPIN: { code in
                        DispatchQueue.main.async { [weak self] in
                            self?.emit(.showingCode(code), for: runID)
                        }
                    }
                )
                try? CompleteFileProtector().protect(outputURL)
                DispatchQueue.main.async { [weak self] in
                    self?.finish(.completed(outputURL), runID: runID)
                }
            } catch {
                try? FileManager.default.removeItem(at: outputURL)
                let event: Event = switch error as? Minimuxer.PhonePairingHostError {
                case .cancelled: .cancelled
                case .timedOut: .failed("配对等待超时，请重新开始。")
                case nil: .failed(error.localizedDescription)
                }
                DispatchQueue.main.async { [weak self] in
                    self?.finish(event, runID: runID)
                }
            }
        }
    }

    func cancel() {
        guard let cancellationToken else { return }
        isCancelling = true
        service?.stop()
        service = nil
        Minimuxer.cancelPhonePairingHost(token: cancellationToken)
    }

    private func advertise(
        _ advertisement: Minimuxer.PhonePairingAdvertisement,
        runID: UUID
    ) {
        guard activeRunID == runID, !isCancelling else { return }
        service?.stop()
        let service = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: advertisement.serviceIdentifier,
            port: Int32(advertisement.port)
        )
        let txt = advertisement.txtRecords.mapValues { Data($0.utf8) }
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        self.service = service
        service.delegate = self
        emit(.requestingLocalNetwork, for: runID)
        service.publish()
    }

    func netServiceDidPublish(_ sender: NetService) {
        guard service === sender, let runID = activeRunID else { return }
        if backgroundAllowance == .invalid {
            backgroundAllowance = UIApplication.shared.beginBackgroundTask(withName: "Seal Pairing Handoff") { [weak self] in
                Task { @MainActor in self?.endBackgroundAllowance() }
            }
        }
        emit(.waitingForSystemConfirmation, for: runID)
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard service === sender, activeRunID != nil else { return }
        publicationFailure = "无法发布配对服务，请检查 Wi-Fi 和 Seal 的本地网络权限。"
        cancel()
    }

    private func finish(_ event: Event, runID: UUID) {
        guard activeRunID == runID else { return }
        service?.stop()
        service = nil
        activeRunID = nil
        cancellationToken = nil
        let result: Event
        if isCancelling, case .completed(let outputURL) = event {
            try? FileManager.default.removeItem(at: outputURL)
            result = publicationFailure.map(Event.failed) ?? .cancelled
        } else {
            result = publicationFailure.map(Event.failed) ?? event
        }
        publicationFailure = nil
        emit(result, for: runID)
        endBackgroundAllowance()
        eventHandler = nil
    }

    private func endBackgroundAllowance() {
        guard backgroundAllowance != .invalid else { return }
        let identifier = backgroundAllowance
        backgroundAllowance = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    private func emit(_ event: Event, for runID: UUID) {
        guard isTerminal(event) || (activeRunID == runID && !isCancelling) else { return }
        eventHandler?(event)
    }

    private func isTerminal(_ event: Event) -> Bool {
        switch event {
        case .completed, .cancelled, .failed:
            return true
        case .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode:
            return false
        }
    }

    private static func hostPairingFileURL(runID: UUID) -> URL? {
        guard let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let directory = root.appending(path: "Seal", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try CompleteFileProtector().protect(directory)
            return directory.appending(path: "SealPhonePairing-\(runID.uuidString).mobiledevicepairing", directoryHint: .notDirectory)
        } catch {
            return nil
        }
    }
}
