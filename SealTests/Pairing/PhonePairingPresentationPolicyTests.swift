import Foundation
import Testing
@testable import Seal

struct PhonePairingPresentationPolicyTests {
    @Test
    func deviceInstructionExtendsOnlyTheOnScreenGuide() {
        let path = "设置 → 隐私与安全 → 开发者模式 → 选择 Pair with Seal"
        #expect(PairingActivityAttributes.developerModePairingInstruction == path)
        #expect(PhonePairingPresentationPolicy.deviceInstruction == path + " → 输入锁屏密码 → 输入 6 位配对码")
    }

    @Test
    func pairingTimeoutPromptsForANewAttempt() {
        let failure = PhonePairingPresentationPolicy.timeoutFailure
        #expect(failure.code == "SEAL-PAIR-219")
        #expect(failure.title == "配对超时")
        #expect(failure.userMessage == "请重新配对。")
        #expect(failure.id != PhonePairingPresentationPolicy.timeoutFailure.id)
    }

    @Test
    func hostIdentityIsStableForRetriesAndUniquePerInstall() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func prepare(_ directory: String) throws -> (String, Data) {
            let folder = root.appendingPathComponent(directory)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(UUID().uuidString)
            let discovery = try PhonePairingIdentity.prepare(output: file)
            return (discovery, try Data(contentsOf: file))
        }
        let first = try prepare("main")
        let retry = try prepare("main")
        let other = try prepare("copy")
        #expect(first.0.count == 32)
        #expect(first.0 == retry.0)
        #expect(first.1 == retry.1)
        #expect(first.0 != other.0)
        let original = try PropertyListSerialization.propertyList(from: first.1, format: nil) as? [String: Any]
        let copy = try PropertyListSerialization.propertyList(from: other.1, format: nil) as? [String: Any]
        #expect((original?["identifier"] as? String) != (copy?["identifier"] as? String))
        #expect((original?["public_key"] as? Data)?.count == 32)
        #expect((original?["private_key"] as? Data)?.count == 32)
        #expect((original?["public_key"] as? Data) != (copy?["public_key"] as? Data))
        let identity = root.appendingPathComponent("main/PhoneHostIdentity-v1.plist")
        let corrupt = Data("bad".utf8)
        try corrupt.write(to: identity)
        #expect(throws: (any Error).self) { _ = try prepare("main") }
        #expect(try Data(contentsOf: identity) == corrupt)
    }

    @Test @MainActor
    func transientFailuresKeepVerifiedPairingAndOfferConnectionChecks() {
        for code in ["SEAL-INSTALL-701", "SEAL-INSTALL-705", "SEAL-INSTALL-706b",
                     "SEAL-INSTALL-706t", "SEAL-INSTALL-707", "SEAL-INSTALL-708",
                     "SEAL-INSTALL-709", "SEAL-INSTALL-710", "SEAL-PAIR-212"] {
            let failure = ImportFailure(title: "连接失败", reason: "", recovery: "", code: code)
            let action = SigningDeviceRecovery(failure)
            #expect(action?.showsConnectionDiagnostic == true)
            for phone in [true, false] {
                let message = action?.steps(usesPhonePairing: phone) ?? ""
                #expect(!message.contains("重新配对"))
                #expect(!message.contains("导入"))
            }
            #expect(SettingsViewModel.phonePairingStateAfterAutomaticCheck(
                diagnosticState: .failed(failure), isPaired: true
            ) == .idle)
        }
        for code in ["SEAL-PAIR-211", "SEAL-INSTALL-703"] {
            let failure = ImportFailure(title: "拒绝配对", reason: "", recovery: "", code: code)
            #expect(SigningDeviceRecovery(failure) == .repairPairing)
        }
    }

    @Test
    func stagedCellularDoesNotStackLongTimeouts() {
        #expect(RenewalExecutionPolicy.mayRetryConnection(failures: 1, elapsed: .seconds(5), stagedCellular: true))
        #expect(!RenewalExecutionPolicy.mayRetryConnection(failures: 1, elapsed: .seconds(30), stagedCellular: true))
        #expect(!RenewalExecutionPolicy.mayRetryConnection(failures: 2, elapsed: .seconds(8), stagedCellular: true))
        #expect(RenewalExecutionPolicy.mayRetryConnection(failures: 2, elapsed: .seconds(30), stagedCellular: false))
    }

    @Test @MainActor
    func automaticChannelCheckRestoresTheCompletedPhonePairingStage() {
        #expect(
            SettingsViewModel.phonePairingStateAfterAutomaticCheck(
                diagnosticState: .ready(deviceIdentifier: "device-123"),
                isPaired: false
            ) == .completed
        )
    }

    @Test @MainActor
    func automaticChannelCheckKeepsTheVPNStagePendingWhenNoVerdictExists() {
        #expect(
            SettingsViewModel.phonePairingStateAfterAutomaticCheck(
                diagnosticState: .idle,
                isPaired: false
            ) == .waitingForLocalDevVPN
        )
    }

    @Test @MainActor
    func automaticChannelCheckKeepsPairedStageFromRegressing() {
        #expect(
            SettingsViewModel.phonePairingStateAfterAutomaticCheck(
                diagnosticState: .idle,
                isPaired: true
            ) == .idle
        )
        #expect(
            SettingsViewModel.phonePairingStateAfterAutomaticCheck(
                diagnosticState: .ready(deviceIdentifier: "device-123"),
                isPaired: true
            ) == .completed
        )
    }

    @Test
    func iOS27UsesPhoneOnlyAcquisitionWithoutDesktopFallback() {
        let policy = PhonePairingPresentationPolicy(majorOSVersion: 27)

        #expect(policy.usesPhonePairing)
        #expect(policy.showsDesktopAssistant == false)
        #expect(policy.showsPairingFileImport == false)
    }

    @Test
    func preIOS27KeepsExistingDesktopAcquisition() {
        let policy = PhonePairingPresentationPolicy(majorOSVersion: 26)

        #expect(policy.usesPhonePairing == false)
        #expect(policy.showsDesktopAssistant)
        #expect(policy.showsPairingFileImport)
    }

    @Test
    func laterSystemsKeepThePhoneOnlyPath() {
        let policy = PhonePairingPresentationPolicy(majorOSVersion: 28)

        #expect(policy.usesPhonePairing)
        #expect(policy.showsDesktopAssistant == false)
        #expect(policy.showsPairingFileImport == false)
    }

    @Test @MainActor
    func liveActivityPreparationOutlastsThePhonePairingHostTimeout() {
        #expect(
            PairingLiveActivityController.preparationLifetime > PhonePairingHost.timeoutSeconds
        )
    }

    @Test
    func onlyTerminalPairingActivityStatesDismissWhenOpened() {
        #expect(PairingActivityAttributes.Stage.preparing.isTerminal == false)
        #expect(PairingActivityAttributes.Stage.code.isTerminal == false)
        #expect(PairingActivityAttributes.Stage.paired.isTerminal)
        #expect(PairingActivityAttributes.Stage.failed.isTerminal)
    }

    @Test
    func onlyPairingCodeNotificationRoutesToThePairingScreen() {
        #expect(
            PairingCodeNotification.shouldOpenPairing(
                requestIdentifier: PairingCodeNotification.identifier
            )
        )
        #expect(
            PairingCodeNotification.shouldOpenPairing(
                requestIdentifier: "com.mjorb.seal.background-renewal"
            ) == false
        )
    }
}
