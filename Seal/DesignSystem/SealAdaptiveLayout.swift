import SwiftUI
import UIKit

/// Only the palette is model-specific. Pane layout still follows the window.
enum SealTabBackground {
    static func preservesDuoPalette(model: String) -> Bool {
        model == "iPhone19,4" || model == "iPhone Duo"
    }

    static let isDuo: Bool = {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        return preservesDuoPalette(model: environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "")
            || preservesDuoPalette(model: environment["SIMULATOR_DEVICE_NAME"] ?? "")
        #else
        var system = utsname()
        guard uname(&system) == 0 else { return false }
        let model = withUnsafeBytes(of: system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return preservesDuoPalette(model: model)
        #endif
    }()

    // AppsRootView uses NavigationStack's standard content background.
    static let apps = Color(uiColor: .systemBackground)
    static let sidebar = isDuo ? Color(uiColor: .systemGroupedBackground) : apps
}

private struct PairingTabActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var pairingTabActive: Bool {
        get { self[PairingTabActiveKey.self] }
        set { self[PairingTabActiveKey.self] = newValue }
    }
}

enum PairingHintPolicy {
    static func shouldPresent(tabActive: Bool, pageVisible: Bool, foreground: Bool) -> Bool {
        tabActive && pageVisible && foreground
    }
}

/// All dimensions are local to the presenting window or sheet, in points.
enum SealLayoutMetrics {
    static let readingWidth: CGFloat = 760
    static let workspaceWidth: CGFloat = 1200

    static func columns(width: CGFloat, minimum: CGFloat, gap: CGFloat, largeText: Bool) -> Bool {
        !largeText && width >= minimum * 2 + gap
    }

    struct Panes {
        let primary: CGRect
        let secondary: CGRect?
    }

    static func panes(size: CGSize, division: CGRect?, largeText: Bool, map: Bool = false) -> Panes {
        let bounds = CGRect(origin: .zero, size: size)
        let single = Panes(primary: bounds, secondary: nil)
        let minimum: CGFloat = largeText ? 430 : (map ? 300 : 360)
        if let division, division.intersects(bounds) {
            let vertical = division.height > division.width
            let start = vertical ? division.minX : division.minY
            let end = vertical ? division.maxX : division.maxY
            let axis: CGRectEdge = vertical ? .minXEdge : .minYEdge
            let first = bounds.divided(atDistance: start, from: axis).slice
            let second = bounds.divided(atDistance: end, from: axis).remainder
            let available = vertical ? min(first.width, second.width) : min(first.height, second.height)
            if available < (vertical ? minimum : 245) {
                return Panes(primary: first.width * first.height > second.width * second.height ? first : second,
                             secondary: nil)
            }
            return Panes(primary: first, secondary: second)
        }
        guard size.width >= (map ? 620 : 760), size.width >= 2 * minimum,
              !map || size.width > size.height || size.width >= 900 else { return single }
        let left = map ? size.width - max(minimum, min(440, floor(size.width * 0.49)))
                       : max(minimum, min(500, floor(size.width * 0.46)))
        let parts = bounds.divided(atDistance: left, from: .minXEdge)
        return Panes(primary: parts.slice, secondary: parts.remainder)
    }
}

extension GeometryProxy {
    /// The hinge is inactive on a flat display. Never infer it from the device name.
    var sealDivision: CGRect? {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            let bounds = CGRect(origin: .zero, size: size)
            return reservedRegions(kind: .division).map(\.frame)
                .map { $0.intersection(bounds) }.first { !$0.isEmpty }
        }
        #endif
        return nil
    }
}

/// A single pair of child views survives reflow, including while editing a field.
struct SealAdaptivePair<Primary: View, Secondary: View>: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let gap: CGFloat
    let minimum: CGFloat
    let primary: Primary
    let secondary: Secondary

    init(spacing: CGFloat = 16, minimum: CGFloat = 310,
         @ViewBuilder primary: () -> Primary, @ViewBuilder secondary: () -> Secondary) {
        gap = spacing
        self.minimum = minimum
        self.primary = primary()
        self.secondary = secondary()
    }

    var body: some View {
        SealPairLayout(gap: gap, minimum: minimum, largeText: textSize.isAccessibilitySize) {
            VStack(alignment: .leading, spacing: gap) { primary }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: gap) { secondary }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SealPairLayout: Layout {
    let gap: CGFloat
    let minimum: CGFloat
    let largeText: Bool

    private func split(_ width: CGFloat) -> Bool {
        SealLayoutMetrics.columns(width: width, minimum: minimum, gap: gap, largeText: largeText)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimum
        let horizontal = split(width)
        let item = ProposedViewSize(width: horizontal ? (width - gap) / 2 : width, height: nil)
        let heights = subviews.map { $0.sizeThatFits(item).height }
        let height = horizontal ? heights.max() ?? 0 : heights.reduce(0, +) + gap
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let horizontal = split(bounds.width)
        let width = horizontal ? (bounds.width - gap) / 2 : bounds.width
        let item = ProposedViewSize(width: width, height: nil)
        var origin = bounds.origin
        for child in subviews {
            child.place(at: origin, anchor: .topLeading, proposal: item)
            if horizontal { origin.x += width + gap }
            else { origin.y += child.sizeThatFits(item).height + gap }
        }
    }
}

/// The system collapses columns in a compact window. Selection belongs to the
/// caller so a resize never starts a second navigation or signing transaction.
struct SealAdaptiveNavigation<Sidebar: View, Detail: View>: View {
    @Binding var column: NavigationSplitViewColumn
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            sidebar()
                .background(SealTabBackground.sidebar.ignoresSafeArea())
                .navigationSplitViewColumnWidth(min: 300, ideal: 348, max: 460)
        } detail: {
            detail()
        }
        .navigationSplitViewStyle(.balanced)
    }
}

extension View {
    func sealPane(_ rect: CGRect) -> some View {
        frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }
}
