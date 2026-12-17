import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

/// 灵动岛 / 锁屏上的 Seal 配对状态。系统决定是否展开和具体尺寸，界面只提供各状态内容。
struct PairingLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PairingActivityAttributes.self) { context in
            lockScreen(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(PairingDeepLink.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { EmptyView() }
                DynamicIslandExpandedRegion(.trailing) { EmptyView() }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        brandingRow(context.state)
                        pairingDetails(context.state, codeSize: 30)
                    }
                }
            } compactLeading: {
                EmptyView()
            } compactTrailing: {
                compactTrailing(for: context.state)
            } minimal: {
                statusIcon(for: context.state.stage)
            }
            .widgetURL(PairingDeepLink.url)
            .keylineTint(tint(for: context.state.stage))
        }
    }

    private func sealMarkImage() -> Image {
        if let image = UIImage(named: "SealBrandIconSmall", in: .main, compatibleWith: nil) {
            return Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
        }
        if let image = UIImage(named: "SealBrandIcon", in: .main, compatibleWith: nil) {
            return Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
        }
        if let imageURL = Bundle.main.url(forResource: "SealBrandIcon", withExtension: "png"),
           let image = UIImage(contentsOfFile: imageURL.path) {
            return Image(uiImage: image)
                .renderingMode(.original)
                .resizable()
        }
        return Image(systemName: "seal.fill")
            .renderingMode(.original)
            .resizable()
    }

    @ViewBuilder
    private func sealMark() -> some View {
        if #available(iOS 18.0, *) {
            sealMarkImage()
                .widgetAccentedRenderingMode(.fullColor)
                .scaledToFit()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityLabel("Seal")
        } else {
            sealMarkImage()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityLabel("Seal")
        }
    }

    @ViewBuilder
    private func status(for state: PairingActivityAttributes.ContentState) -> some View {
        HStack(spacing: 4) {
            statusIcon(for: state.stage)
            Text(statusText(for: state.stage))
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .layoutPriority(1)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(statusColor(for: state.stage))
    }

    @ViewBuilder
    private func statusIcon(for stage: PairingActivityAttributes.Stage) -> some View {
        switch stage {
        case .preparing, .code, .verifying, .pending:
            Circle()
                .fill(Color.blue)
                .frame(width: 7, height: 7)
        case .paired:
            Image(systemName: "checkmark.circle")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
        }
    }

    private func statusText(for stage: PairingActivityAttributes.Stage) -> String {
        switch stage {
        case .preparing: return "准备配对"
        case .code: return "等待配对"
        case .verifying: return "验证中"
        case .pending: return "等待连接"
        case .paired: return "配对成功"
        case .failed: return "配对失败"
        }
    }

    private func statusColor(for stage: PairingActivityAttributes.Stage) -> Color {
        switch stage {
        case .preparing, .code, .verifying, .pending: return .blue
        case .paired: return .green
        case .failed: return .red
        }
    }

    @ViewBuilder
    private func compactTrailing(for state: PairingActivityAttributes.ContentState) -> some View {
        switch state.stage {
        case .code:
            Text(grouped(state.code))
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        case .paired:
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
        case .preparing, .verifying, .pending:
            Circle()
                .fill(Color.blue)
                .frame(width: 7, height: 7)
        }
    }

    private func lockScreen(state: PairingActivityAttributes.ContentState) -> some View {
        VStack(spacing: 10) {
            brandingRow(state)
            pairingDetails(state, codeSize: 36)
        }
        .foregroundStyle(.white)
        .padding(18)
    }

    private func brandingRow(_ state: PairingActivityAttributes.ContentState) -> some View {
        HStack(spacing: 7) {
            sealMark()
            Text(state.title)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            status(for: state)
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func pairingDetails(
        _ state: PairingActivityAttributes.ContentState,
        codeSize: CGFloat
    ) -> some View {
        VStack(spacing: state.stage == .code ? 6 : 4) {
            switch state.stage {
            case .preparing:
                instruction("设置 → 隐私与安全 → 开发者模式")
                Text("选择「Pair with Seal」")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            case .code:
                Text(grouped(state.code))
                    .font(.system(size: codeSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .tracking(2)
                instruction(state.detail)
            case .paired, .failed, .verifying, .pending:
                Text(state.detail)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }

    private func instruction(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.78))
            .lineSpacing(4)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func tint(for stage: PairingActivityAttributes.Stage) -> Color {
        stage == .paired ? .green : (stage == .failed ? .red : .white)
    }

    private func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        let middle = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<middle]) \(code[middle...])"
    }
}

struct RenewalLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RenewalActivityAttributes.self) { context in
            content(context)
                .padding(14)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) { content(context) }
            } compactLeading: {
                mark.frame(width: 20, height: 20)
            } compactTrailing: {
                if context.isStale {
                    Image(systemName: "clock")
                } else if context.state.total > 0 {
                    Text("\(context.state.completed)/\(context.state.total)").monospacedDigit()
                } else {
                    Image(systemName: "arrow.trianglehead.clockwise")
                }
            } minimal: {
                mark.frame(width: 20, height: 20)
            }
        }
    }

    private var mark: some View {
        Image("SealBrandIconSmall").resizable().scaledToFit().clipShape(.rect(cornerRadius: 6))
    }

    private func content(_ context: ActivityViewContext<RenewalActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                mark.frame(width: 25, height: 25)
                Text(context.isStale ? "等待续签状态" : context.state.title).font(.headline)
                Spacer()
                if context.state.total > 0 {
                    Text("\(context.state.completed)/\(context.state.total)").monospacedDigit()
                }
            }
            Text(context.isStale ? "打开 Seal 查看续签结果" : context.state.detail)
                .font(.subheadline).foregroundStyle(.secondary)
            Text("Seal · \(context.attributes.network)续签").font(.caption).foregroundStyle(.secondary)
            if context.state.total > 0 {
                ProgressView(value: Double(context.state.completed), total: Double(context.state.total))
                    .tint(.blue)
            }
        }
    }
}
