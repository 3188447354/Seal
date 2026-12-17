import AltSign
import Combine
import Foundation

struct SMSResendPolicy {
    private var deadlines: [Int: Date] = [:]

    func secondsRemaining(for id: Int, at now: Date) -> Int {
        guard let deadline = deadlines[id] else { return 0 }
        return max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    mutating func reserve(_ id: Int, at now: Date) -> Bool {
        guard secondsRemaining(for: id, at: now) == 0 else { return false }
        deadlines[id] = now.addingTimeInterval(60)
        return true
    }

    mutating func release(_ id: Int) {
        deadlines[id] = nil
    }
}

@MainActor
final class VerificationCodeBroker: ObservableObject {
    @Published private(set) var isRequested = false
    @Published private(set) var hasSubmittedCode = false
    @Published private(set) var phoneOptions: [ALTTrustedPhone] = []
    @Published private(set) var isChoosingPhone = false
    @Published private(set) var isRequestingSMS = false
    @Published private(set) var phoneError: String?
    @Published private(set) var codePhone: ALTTrustedPhone?
    @Published private(set) var resendPolicy = SMSResendPolicy()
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
                guard self?.requestID == requestID, !Task.isCancelled else { return }
                let phones = try await challenge.loadPhones()
                guard let self, self.requestID == requestID, !Task.isCancelled else { return }
                self.phoneOptions = phones
                if phones.isEmpty { self.phoneError = self.readPhoneHint }
            } catch {
                guard let self else { return }
                self.setPhoneError(error, for: requestID, fallback: self.readPhoneHint)
            }
        }
    }

    private var readPhoneHint: String {
        canUseDeviceCode ? "请重新读取号码，或使用受信任设备上的验证码。" : "请重新读取号码，或取消后重新登录。"
    }

    func useDeviceCode() {
        guard isChoosingPhone, canUseDeviceCode, phoneTask == nil else { return }
        codePhone = nil
        isChoosingPhone = false
        phoneError = nil
    }

    func useExistingSMS(to id: Int) {
        guard isChoosingPhone, requestID != nil, phoneTask == nil,
              let phone = phoneOptions.first(where: { $0.id == id }) else { return }
        codePhone = phone
        isChoosingPhone = false
        phoneError = nil
    }

    func sendSMS(to id: Int) {
        guard isChoosingPhone, let challenge, let requestID, phoneTask == nil,
              let phone = phoneOptions.first(where: { $0.id == id }),
              resendPolicy.reserve(id, at: .now) else { return }
        isRequestingSMS = true
        phoneError = nil
        phoneTask = Task { [weak self] in
            defer { self?.stopPhoneTask(for: requestID) }
            do {
                guard self?.requestID == requestID, !Task.isCancelled else { return }
                try await challenge.sendSMS(id)
                guard let self, self.requestID == requestID, !Task.isCancelled else { return }
                self.codePhone = phone
                self.isChoosingPhone = false
            } catch {
                guard let self, self.requestID == requestID, !Task.isCancelled else { return }
                // A lost response can still mean delivery. Only release on a definite rejection.
                let failure = error as NSError
                if failure.domain == "AltSign.PhoneVerification", (400..<500).contains(failure.code),
                   failure.code != 429, failure.code != 408 {
                    self.resendPolicy.release(id)
                }
                self.setPhoneError(error, for: requestID, fallback: "若已收到短信，请直接输入验证码。未收到请稍后重试。")
            }
        }
    }

    func submit(_ code: String) {
        let normalized = code.filter { $0.isASCII && $0.isNumber }
        guard normalized.count == 6, continuation != nil, !isChoosingPhone, !isRequestingSMS else { return }
        let answer: ALTPhoneVerificationChallenge.Answer
        if let codePhone { answer = .sms(normalized, phoneID: codePhone.id) }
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
        codePhone = nil
        resendPolicy = SMSResendPolicy()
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
        phoneError = (error as NSError).code == 429 ? "请稍后再试。" : fallback
    }
}
