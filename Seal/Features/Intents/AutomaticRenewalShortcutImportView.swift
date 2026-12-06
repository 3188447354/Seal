import SafariServices
import SwiftUI

struct AutomaticRenewalShortcutImportView: View {
    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                ShortcutSafariPreview(url: url)
            } else {
                ProgressView("正在打开快捷指令")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            guard url == nil else { return }
            let config = await SealClientConfigurationStore.shared.configuration()
            guard !Task.isCancelled else { return }
            url = config?.shortcutURL ?? AutomaticRenewalShortcut.shareURL
        }
    }
}

/// Keeps the share page in Safari until the system offers to add the shortcut.
private struct ShortcutSafariPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = .systemBlue
        controller.dismissButtonStyle = .done
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
