import SwiftUI

/// 骨架屏占位条（2026-10-24）：内容加载期间按最终版式先画灰块，内容一到原位替换，
/// 不再出现「转圈＋一行字」或「先显 0 再跳变」的半截状态。
///
/// 低对比灰阶扫光；减弱动态效果时保持静态占位。
struct SealSkeletonBar: View {
    /// 灰块宽度；nil 时撑满可用宽度。
    var width: CGFloat?
    var height: CGFloat = 14

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: height / 2, style: .continuous)
        shape
            .fill(Color.sealTextSecondary.opacity(0.20))
            .overlay {
                if !reduceMotion && scenePhase == .active {
                    GeometryReader { geometry in
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                            let width = geometry.size.width
                            let band = max(width * 0.55, height)
                            let cycle = context.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: 1.9) / 1.9
                            LinearGradient(
                                colors: [.clear, .white.opacity(colorScheme == .dark ? 0.24 : 0.60), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: band)
                            .offset(x: (width + band) * cycle - band)
                        }
                    }
                    .clipShape(shape)
                }
            }
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}

/// 一行明细骨架：左标签灰块＋右值灰块，与明细行「左名右值」的版式一致。
struct SealSkeletonDetailRow: View {
    var labelWidth: CGFloat = 72
    var valueWidth: CGFloat = 128

    var body: some View {
        HStack(spacing: 12) {
            SealSkeletonBar(width: labelWidth, height: 12)
            SealSkeletonBar(width: valueWidth, height: 12)
            Spacer(minLength: 0)
        }
    }
}
