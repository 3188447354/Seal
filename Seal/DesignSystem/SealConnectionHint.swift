import SwiftUI

struct SealConnectionHint: View {
    static let displayDuration: Duration = .seconds(2)

    let guidance: String
    var warning: String?
    var entryDeadline: ContinuousClock.Instant?
    var entryMessage: String?
    var onDismissEntry: (() -> Void)?
    var automaticallyShowsWarning = true

    private enum AutomaticDismissal: Equatable {
        case entry(ContinuousClock.Instant)
        case warning
    }

    @State private var isPresented = false
    @State private var automaticDismissal: AutomaticDismissal?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Button {
            if isPresented {
                dismissHint()
            } else {
                automaticDismissal = nil
                isPresented = true
            }
        } label: {
            Image(systemName: warning == nil ? "info.circle" : "exclamationmark.circle.fill")
                .font(.body.weight(.medium))
                .foregroundStyle(warning == nil ? Color.sealTextSecondary : Color.sealWarning)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(warning == nil ? "查看连接条件" : "查看连接问题")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            Text(entryMessage ?? warning ?? guidance)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.updatesFrequently)
                .padding(14)
                .frame(idealWidth: 230, alignment: .leading)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: entryDeadline, initial: true) { _, deadline in
            guard let deadline, deadline > .now else {
                if case .entry = automaticDismissal { dismissHint() }
                return
            }
            automaticDismissal = .entry(deadline)
            isPresented = true
        }
        .onChange(of: isPresented) { _, presented in
            if !presented, automaticDismissal != nil { dismissHint() }
        }
        .onChange(of: warning != nil) { _, hasWarning in
            guard automaticallyShowsWarning else { return }
            if case .entry = automaticDismissal { return }
            if !hasWarning {
                dismissHint()
            } else if scenePhase == .active {
                isPresented = true
                automaticDismissal = .warning
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                dismissHint()
            }
        }
        .task(id: isPresented ? automaticDismissal : nil) {
            guard isPresented, let automaticDismissal else { return }
            do {
                switch automaticDismissal {
                case .entry(let deadline):
                    try await Task.sleep(until: deadline)
                case .warning:
                    try await Task.sleep(for: Self.displayDuration)
                }
            } catch { return }
            guard !Task.isCancelled else { return }
            dismissHint()
        }
    }

    private func dismissHint() {
        if case .entry = automaticDismissal { onDismissEntry?() }
        automaticDismissal = nil
        isPresented = false
    }
}
