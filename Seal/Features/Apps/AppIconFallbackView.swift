import SwiftUI

struct AppIconFallbackView: View {
    let title: String

    var body: some View {
        Color.sealTextSecondary.opacity(0.10)
            .accessibilityLabel("\(title) 无图标")
    }
}
