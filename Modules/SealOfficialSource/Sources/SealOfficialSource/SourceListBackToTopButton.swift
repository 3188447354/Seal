#if os(iOS)
import SwiftUI

/// 应用集与第三方源共用。保留 48 点圆钮的位置，把四周 8 点也纳入按钮。
public struct SourceListBackToTopButton<Face: View>: View {
    private let isVisible: Bool
    private let scrollToTop: () -> Void
    private let face: Face
    @State private var isReturning = false

    public init(isVisible: Bool, scrollToTop: @escaping () -> Void, @ViewBuilder face: () -> Face) {
        self.isVisible = isVisible
        self.scrollToTop = scrollToTop
        self.face = face()
    }

    public var body: some View {
        // 滚动途中会先越过隐藏阈值。等动画结束再移除，连点仍落在原位置。
        if isVisible || isReturning {
            Button {
                guard !isReturning else { return }
                isReturning = true
                withAnimation(.smooth(duration: 0.42), completionCriteria: .removed) {
                    scrollToTop()
                } completion: {
                    isReturning = false
                }
            } label: {
                face
                    .frame(width: 64, height: 64)
                    .contentShape(.interaction, Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到顶部")
            .padding(.trailing, 12)
            .padding(.bottom, 8)
            .transition(.identity)
        }
    }
}
#endif
