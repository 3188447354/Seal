import CoreGraphics
import Foundation

enum AgreementPolicyDocument: String, Identifiable, CaseIterable {
    case privacy
    case terms

    var id: Self { self }
    var signatureKey: String { "seal.agreement.signature.\(rawValue).v1" }
}

/// Keeps the required-consent drawer recoverable after a user temporarily declines it.
struct AgreementOnboardingPresentationState {
    var isConsentSheetPresented = true
    private(set) var isAwaitingDeclineAcknowledgement = false
    private(set) var presentedPolicy: AgreementPolicyDocument?
    private(set) var privacyRead: Bool
    private(set) var termsSignature: AgreementSignature?

    init(privacyRead: Bool = false, termsSignature: AgreementSignature? = nil) {
        self.privacyRead = privacyRead
        self.termsSignature = termsSignature
    }

    var canAgree: Bool { privacyRead && termsSignature != nil }

    static func containsHandwriting(_ strokes: [[CGPoint]]) -> Bool {
        strokes.contains { stroke in
            guard let start = stroke.first else { return false }
            return stroke.contains { hypot($0.x - start.x, $0.y - start.y) >= 0.035 }
        }
    }

    mutating func confirmPrivacyRead() {
        guard presentedPolicy == .privacy else { return }
        privacyRead = true
    }

    mutating func signTerms(_ signature: AgreementSignature) {
        guard presentedPolicy == .terms, termsSignature == nil,
              Self.containsHandwriting(signature.strokes) else { return }
        termsSignature = signature
    }

    mutating func decline() {
        isConsentSheetPresented = false
        isAwaitingDeclineAcknowledgement = true
    }

    mutating func acknowledgeDecline() {
        guard isAwaitingDeclineAcknowledgement else { return }
        isConsentSheetPresented = true
        isAwaitingDeclineAcknowledgement = false
    }

    mutating func openPolicy(_ policy: AgreementPolicyDocument) {
        presentedPolicy = policy
    }

    mutating func closePolicy() {
        presentedPolicy = nil
    }
}


struct AgreementSignature: Codable, Equatable {
    let strokes: [[CGPoint]]
    let aspectRatio: CGFloat

    private struct Record: Codable {
        let version: Int
        let signature: AgreementSignature
    }

    static func read(_ data: Data, version: Int) -> Self? {
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.version == version,
              record.signature.aspectRatio.isFinite, record.signature.aspectRatio > 0,
              AgreementOnboardingPresentationState.containsHandwriting(record.signature.strokes)
        else { return nil }
        return record.signature
    }

    func data(version: Int) -> Data? {
        try? JSONEncoder().encode(Record(version: version, signature: self))
    }
}
