import SwiftUI
import UIKit

/// Keep one UIKit responder for the lifetime of the verification step.
/// It has no shared SwiftUI FocusState with the username/password fields.
struct VerificationCodeTextField: UIViewRepresentable {
    @Binding var text: String
    let isEnabled: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "六位验证码"
        field.accessibilityLabel = "六位验证码"
        field.keyboardType = .numberPad
        field.textContentType = .oneTimeCode
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.textAlignment = .center
        field.font = UIFontMetrics(forTextStyle: .title2).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        )
        field.adjustsFontForContentSizeCategory = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        let wasEnabled = field.isEnabled
        field.isEnabled = isEnabled
        if !isEnabled {
            if field.isFirstResponder { field.resignFirstResponder() }
        } else if !wasEnabled {
            // Focus after SwiftUI finishes moving the visible form, while all
            // input views remain mounted. The user can also tap to focus.
            DispatchQueue.main.async { [weak field] in
                guard let field, field.window != nil, field.isEnabled else { return }
                field.becomeFirstResponder()
            }
        }
    }

    static func dismantleUIView(_ field: UITextField, coordinator: Coordinator) {
        field.resignFirstResponder()
        field.delegate = nil
        field.removeTarget(coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: VerificationCodeTextField
        init(_ parent: VerificationCodeTextField) { self.parent = parent }

        @objc func changed(_ field: UITextField) {
            let value = Self.normalized(field.text ?? "")
            if field.text != value { field.text = value }
            if parent.text != value { parent.text = value }
        }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            let current = field.text ?? ""
            guard let range = Range(range, in: current) else { return false }
            let proposed = current.replacingCharacters(in: range, with: string)
            let normalized = Self.normalized(proposed)
            guard proposed != normalized else { return true }
            field.text = normalized
            parent.text = normalized
            return false
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            guard parent.isEnabled, parent.text.count == 6 else { return false }
            field.resignFirstResponder()
            parent.onSubmit()
            return true
        }

        private static func normalized(_ value: String) -> String {
            String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
        }
    }
}
