import SwiftUI

/// The signing drawer and Box share one identity header and one settings-card
/// layout. Each caller supplies its own data and business actions.
struct SealAppOperationIdentity<Icon: View>: View {
    let name: String
    let subtitle: String
    /// Right-side status dot (Box drawer): green running, grey
    /// stopped; nil hides it (signing drawer unchanged).
    var isRunning: Bool? = nil
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 14) {
            icon()
            VStack(alignment: .leading, spacing: 5) {
                Text(name)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.primary)
                    .singleLine()
                Text(subtitle)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundColor(Color.sealTextSecondary)
                    .singleLine()
            }
            Spacer(minLength: 8)
            if let isRunning {
                Circle()
                    .fill(isRunning
                          ? Color(red: 0.19, green: 0.82, blue: 0.35)
                          : Color.secondary.opacity(0.45))
                    .frame(width: 11, height: 11)
                    .accessibilityLabel(isRunning ? "运行中" : "未运行")
            }
        }
    }
}

struct SealAppOperationCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0, content: content)
            .padding(.horizontal, 14)
            .sealContentCard(.compact)
    }
}

struct SealAppOperationSummaryRow: View {
    let title: String
    let value: String
    var monospaced = false
    var showsDisclosure = false
    var scaleToFit = false
    var sensitive = false
    var reservesDisclosureSpace = false
    var isDestructive = false
    var allowsTextSelection = true
    var wrapsValue = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(isDestructive ? Color.sealDanger : Color.primary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .sealBackgroundPrivacy(sensitive)
                .font(.system(size: 13, weight: .regular, design: (monospaced || scaleToFit) ? .monospaced : .default))
                .foregroundColor(Color.sealTextSecondary)
                .lineLimit(wrapsValue ? nil : 1)
                .truncationMode(.middle)
                .minimumScaleFactor(wrapsValue ? 1.0 : (scaleToFit ? 0.4 : 1.0))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: wrapsValue)
                .modifier(SealOperationTextSelection(enabled: allowsTextSelection))
                .frame(maxWidth: .infinity, alignment: .trailing)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.sealTextSecondary.opacity(0.75))
                    .frame(width: reservesDisclosureSpace ? 12 : nil)
            } else if reservesDisclosureSpace {
                Color.clear.frame(width: 12, height: 12).accessibilityHidden(true)
            }
        }
        .padding(.vertical, wrapsValue ? 8 : 0)
        .frame(minHeight: 42)
        .contentShape(Rectangle())
    }
}

private struct SealOperationTextSelection: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) }
        else { content.textSelection(.disabled) }
    }
}
