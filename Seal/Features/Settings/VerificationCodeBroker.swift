import AltSign
import Foundation

@MainActor
final class VerificationCodeBroker: ObservableObject {
    @Published private(set) var isRequested = false
    @Published private(set) var hasSubmittedCode = false
    @Published private(set) var phoneOptions: [ALTTrustedPhone] = []
    @Published private(set) var isChoosingPhone = false
    @Published private(set) var isRequestingSMS = false
    @Published private(set) var phoneError: String?
    @Published private(set) var sentPhone: ALTTrustedPhone?
    @Published private(set) var needsPhone = false
    @Published private(set) var offersSMS = false
    @Published private(set) var canUseDeviceCode = true

    private var continuation: CheckedContinuation<ALTPhoneVerificationChallenge.Answer, Never>?
    private var challenge: ALTPhoneVerificationChallenge?
    private var phoneTask: Task<Void, Never>?
    private var requestID: UUID?
    private(set) var sessionID = UUID()
    private var allowsInteractivePrompt = true

    func setInteractivePromptAllowed(_ allowed: Bool) {
        allowsInteractivePrompt = allowed
        if !allowed { cancel() }
    }

    var isInteractivePromptAllowed: Bool { allowsInteractivePrompt }

    func request() async -> String? {
        if case .trustedDevice(let code) = await requestAnswer(challenge: nil) { return code }
        return nil
    }

    func requestAnswer(challenge: ALTPhoneVerificationChallenge?) async -> ALTPhoneVerificationChallenge.Answer {
        guard allowsInteractivePrompt, !Task.isCancelled else { return .cancelled }
        cancel()
        let id = UUID()
        requestID = id
        self.challenge = challenge
        offersSMS = challenge != nil
        needsPhone = challenge?.requiresSMS == true || challenge?.trustedDeviceCodeAvailable == false
        canUseDeviceCode = challenge?.trustedDeviceCodeAvailable ?? true
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.isRequested = true
                if needsPhone { showPhoneOptions() }
            }
        } onCancel: {
            Task { @MainActor in
                if self.requestID == id { self.cancel() }
            }
        }
    }

    func showPhoneOptions() {
        guard let challenge, let requestID, !hasSubmittedCode else { return }
        isChoosingPhone = true
        phoneError = nil
        guard phoneOptions.isEmpty, phoneTask == nil else { return }
        isRequestingSMS = true
        phoneTask = Task { [weak self] in
            defer { self?.stopPhoneTask(for: requestID) }
            do {
                let phones = try await challenge.loadPhones()
                guard let self, self.requestID == requestID, !Task.isCancelled else { return }
                self.phoneOptions = phones
                if phones.isEmpty { self.phoneError = "Apple 未返回可用的受信任号码。" }
            } catch {
                self?.setPhoneError(error, for: requestID, fallback: "暂时无法读取受信任号码，请重试。")
            }
        }
    }

    func hidePhoneOptions() {
        guard !needsPhone || sentPhone != nil else { return }
        isChoosingPhone = false
        phoneError = nil
    }

    func sendSMS(to id: Int) {
        guard let challenge, let requestID, phoneTask == nil,
              let phone = phoneOptions.first(where: { $0.id == id }) else { return }
        isRequestingSMS = true
        phoneError = nil
        phoneTask = Task { [weak self] in
            defer { self?.stopPhoneTask(for: requestID) }
            do {
                try await challenge.sendSMS(id)
                guard let self, self.requestID == requestID, !Task.isCancelled else { return }
                self.sentPhone = phone
                self.isChoosingPhone = false
            } catch {
                self?.setPhoneError(error, for: requestID, fallback: "短信发送失败，请稍后重试。")
            }
        }
    }

    func submit(_ code: String) {
        let normalized = code.filter { $0.isASCII && $0.isNumber }
        guard normalized.count == 6, continuation != nil, !isRequestingSMS else { return }
        let answer: ALTPhoneVerificationChallenge.Answer
        if let sentPhone { answer = .sms(normalized, phoneID: sentPhone.id) }
        else if canUseDeviceCode { answer = .trustedDevice(normalized) }
        else { return }
        hasSubmittedCode = true
        finish(with: answer)
    }

    func endSession() {
        sessionID = UUID()
        cancel()
    }

    func cancel() {
        hasSubmittedCode = false
        finish(with: .cancelled)
        phoneOptions = []
        isChoosingPhone = false
        phoneError = nil
        sentPhone = nil
    }

    private func finish(with answer: ALTPhoneVerificationChallenge.Answer) {
        let pending = continuation
        continuation = nil
        requestID = nil
        challenge = nil
        phoneTask?.cancel()
        phoneTask = nil
        isRequested = false
        isRequestingSMS = false
        pending?.resume(returning: answer)
    }

    private func stopPhoneTask(for id: UUID) {
        guard requestID == id else { return }
        phoneTask = nil
        isRequestingSMS = false
    }

    private func setPhoneError(_ error: Error, for id: UUID, fallback: String) {
        guard requestID == id, !Task.isCancelled else { return }
        phoneError = (error as NSError).code == 429 ? "请求过于频繁，请稍后再试。" : fallback
    }
}
