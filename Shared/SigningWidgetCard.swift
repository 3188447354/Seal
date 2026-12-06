import ImageIO
import SwiftUI
import UIKit
import WidgetKit

enum SigningWidgetPalette: String, Codable, CaseIterable, Sendable {
    case automatic
    case frost
    case midnight

    var title: String {
        switch self {
        case .automatic: "跟随系统"
        case .frost: "浅色"
        case .midnight: "深色"
        }
    }

    func usesDarkPalette(in scheme: ColorScheme) -> Bool {
        switch self {
        case .automatic: scheme == .dark
        case .frost: false
        case .midnight: true
        }
    }
}

struct SigningWidgetPhotoTone: Sendable {
    var text = 0.38
    var gauge = 0.30

    init() {}

    init(measuring data: Data) {
        let side = 16
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 32
              ] as CFDictionary) else { return }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard rendered else { return }
        func highlight(in columns: Range<Int>, rows: Range<Int>) -> Double {
            var values: [Double] = []
            for row in rows {
                for column in columns {
                    let offset = (row * side + column) * 4
                    let red = Double(pixels[offset]) * 0.2126
                    let green = Double(pixels[offset + 1]) * 0.7152
                    let blue = Double(pixels[offset + 2]) * 0.0722
                    values.append((red + green + blue) / 255)
                }
            }
            values.sort()
            return values[values.count * 4 / 5]
        }
        text = highlight(in: 0..<9, rows: 1..<15)
        gauge = highlight(in: 8..<16, rows: 0..<10)
    }

    func shade(for luminance: Double, level: Int) -> Double {
        let automatic = 0.14 + luminance * 0.54
        return min(0.82, max(0.04, automatic + Double(level) * 0.11))
    }
}

struct SigningWidgetCard: View {
    let date: Date
    let records: [SealWidgetSigningRecord]
    let palette: SigningWidgetPalette
    let small: Bool
    var photo: UIImage? = nil
    var crop = SealWidgetCrop()
    var photoTone = SigningWidgetPhotoTone()
    var contrastLevel = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isLuminanceReduced) private var luminanceReduced

    private var dark: Bool { photo != nil || palette.usesDarkPalette(in: scheme) }
    private var hasColor: Bool { renderingMode == .fullColor }
    private var animates: Bool { !reduceMotion && !luminanceReduced }
    private var hasGlow: Bool { hasColor && !reduceTransparency && !luminanceReduced }

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.height / 158
            if small {
                smallCard(records.first, width: geometry.size.width, scale: scale)
            } else if records.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("应用签名").font(.headline)
                    Text(SealWidgetSnapshot.canShareSigningData ? "暂无签名记录" : "当前签名未授权共享签名记录")
                        .font(.caption)
                        .foregroundStyle(hasColor ? SigningWidgetGlass.ink(dark).opacity(0.65) : Color.secondary)
                }
                .padding(18 * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 5 * scale) {
                    ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                        Link(destination: SealWidgetSnapshot.route(for: record.id)) {
                            column(record, index: index, scale: scale)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .transition(animates ? .opacity : .identity)
                    }
                }
                .padding(.horizontal, 10 * scale)
                .animation(animates ? .easeInOut(duration: 0.26) : nil, value: records.map(\.id))
            }
        }
        .foregroundStyle(hasColor ? SigningWidgetGlass.ink(dark) : Color.primary)
        .clipped()
        .containerBackground(for: .widget) {
            cardBackground
        }
    }

    var cardBackground: some View { backgroundSurface }

    @ViewBuilder
    private var backgroundSurface: some View {
        if hasColor, let photo {
            GeometryReader { geometry in
                let rect = crop.imageRect(source: photo.size, viewport: geometry.size)
                Image(uiImage: photo)
                    .resizable()
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
            }
            .clipped()
            .overlay {
                photoShading
            }
            .overlay {
                ContainerRelativeShape().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.04)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.8
                )
            }
            .clipShape(ContainerRelativeShape())
        } else {
            SigningWidgetGlass(dark: dark, single: small)
        }
    }

    private var photoShading: some View {
        let text = photoTone.shade(for: photoTone.text, level: contrastLevel)
        let gauge = photoTone.shade(for: photoTone.gauge, level: contrastLevel)
        return LinearGradient(stops: [
            .init(color: .black.opacity(text), location: 0),
            .init(color: .black.opacity(text * (small ? 0.83 : 0.91)), location: 0.43),
            .init(color: .black.opacity(gauge * (small ? 0.40 : 0.68)), location: 1)
        ], startPoint: small ? .leading : .bottom, endPoint: small ? .trailing : .top)
    }

    private func smallCard(_ record: SealWidgetSigningRecord?, width: CGFloat, scale: CGFloat) -> some View {
        let tint = color(for: record, index: 0)
        return ZStack(alignment: .topLeading) {
            let center = CGPoint(x: width - 29 * scale, y: 34 * scale)
            glow(tint, radius: 73 * scale, opacity: dark ? 0.35 : 0.14)
                .position(x: center.x + 3 * scale, y: center.y + 9 * scale)

            gauge(record, color: tint, start: 70, sweep: 220, line: 2.1, scale: scale)
                .frame(width: 104 * scale, height: 104 * scale)
                .position(center)

            VStack(alignment: .leading, spacing: scale) {
                Text("Seal")
                    .font(.system(size: 12 * scale, weight: .semibold))
                    .opacity(0.66)
                    .contentTransition(.identity)
                if let record {
                    countdown(record, fontSize: 49 * scale, unitSize: 13 * scale, width: 68 * scale,
                              scale: scale, unitOpacity: 1)
                    Spacer(minLength: 5 * scale)
                    Text(record.expiresAt, format: .dateTime.month().day())
                        .font(.system(size: 14 * scale, weight: .semibold))
                        .contentTransition(animates ? .opacity : .identity)
                    Text("\(Text(record.expiresAt, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))) 到期")
                        .font(.system(size: 10 * scale, weight: .medium, design: .monospaced))
                        .opacity(0.6)
                        .contentTransition(animates ? .opacity : .identity)
                } else {
                    Spacer(minLength: 5 * scale)
                    Text("暂无有效期记录")
                        .font(.system(size: 11 * scale, weight: .medium))
                        .opacity(0.6)
                }
            }
            .padding(15 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seal")
        .accessibilityValue(record.map { "\(accessibleTime($0))，\($0.expiresAt.formatted(.dateTime.month().day().hour().minute())) 到期" }
                            ?? "暂无有效期记录")
    }

    private func column(_ record: SealWidgetSigningRecord, index: Int, scale: CGFloat) -> some View {
        let tint = color(for: record, index: index)
        return VStack(spacing: 3 * scale) {
            ZStack {
                gauge(record, color: tint, start: 155, sweep: 230, line: 1.8, scale: scale)
                    .frame(width: 76 * scale, height: 76 * scale)
                countdown(record, fontSize: 27 * scale, unitSize: 9 * scale, width: 46 * scale,
                          scale: scale, unitOpacity: 0.68)
                    .offset(y: 5 * scale)
            }
            .frame(height: 92 * scale)
            .background { glow(tint, radius: 47 * scale, opacity: dark ? 0.25 : 0.12) }
            Text(record.name)
                .font(.system(size: 12 * scale, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .padding(.horizontal, 3 * scale)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(record.name)
        .accessibilityValue(accessibleTime(record))
    }

    @ViewBuilder
    private func glow(_ tint: Color, radius: CGFloat, opacity: Double) -> some View {
        if hasGlow {
            Circle()
                .fill(RadialGradient(colors: [tint.opacity(opacity), .clear], center: .center,
                                     startRadius: 4, endRadius: radius))
                .frame(width: 2 * radius, height: 2 * radius)
                .accessibilityHidden(true)
        }
    }

    private func color(for record: SealWidgetSigningRecord?, index: Int) -> Color {
        guard hasColor else { return .primary }
        if let record {
            let remaining = record.expiresAt.timeIntervalSince(date)
            if remaining <= 0 { return Color(red: 0.94, green: 0.36, blue: 0.39) }
            if remaining < 86_400 { return Color(red: 0.92, green: 0.55, blue: 0.14) }
        }
        if index == 2 { return Color(red: 0.24, green: 0.57, blue: 0.94) }
        return small && dark ? Color(red: 0.56, green: 0.59, blue: 1) : Color(red: 0.39, green: 0.37, blue: 0.98)
    }

    private func gauge(
        _ record: SealWidgetSigningRecord?, color: Color, start: Double, sweep: Double, line: CGFloat, scale: CGFloat
    ) -> some View {
        let progress = record?.elapsed(at: date)
        return SigningGauge(progress: progress ?? 0, showsProgress: progress != nil, tint: color, dark: dark,
                            hasGlow: hasGlow, start: start, sweep: sweep, line: line, scale: scale)
            .animation(animates ? .easeInOut(duration: 0.44) : nil, value: progress)
            .widgetAccentable()
            .accessibilityHidden(true)
    }

    private func accessibleTime(_ record: SealWidgetSigningRecord) -> String {
        guard let time = record.remaining(at: date) else { return "已到期" }
        return "还剩 \(time.value) \(time.unit)"
    }

    private func countdown(
        _ record: SealWidgetSigningRecord, fontSize: CGFloat, unitSize: CGFloat, width: CGFloat,
        scale: CGFloat, unitOpacity: Double
    ) -> some View {
        let time = record.remaining(at: date)
        return HStack(alignment: .firstTextBaseline, spacing: (small ? 3 : 1.5) * scale) {
            if let time {
                let longReading = time.value >= 100 || (time.value >= 10 && time.unit.count > 1)
                let numberScale: CGFloat = longReading ? (small ? 0.74 : 0.82) : (small && time.value >= 10 ? 0.86 : 1)
                Text(time.value, format: .number.grouping(.never))
                    .font(.system(size: fontSize * numberScale, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(animates ? .numericText(countsDown: true) : .identity)
                Text(time.unit)
                    .font(.system(size: unitSize * (small && longReading ? 0.85 : 1), weight: .semibold))
                    .opacity(unitOpacity)
                    .contentTransition(animates ? .opacity : .identity)
            } else {
                Text("已到期")
                    .font(.system(size: (small ? 24 : 13) * scale, weight: .semibold))
                    .transition(animates ? .opacity : .identity)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.64)
        .frame(width: width, alignment: small ? .leading : .center)
        .frame(height: fontSize * 1.18)
        .animation(animates ? .easeInOut(duration: 0.24) : nil, value: time?.value)
        .animation(animates ? .easeInOut(duration: 0.24) : nil, value: time?.unit)
    }
}

private struct SigningWidgetGlass: View {
    let dark: Bool
    let single: Bool

    static func ink(_ dark: Bool) -> Color {
        dark ? Color(red: 0.92, green: 0.94, blue: 0.99) : Color(red: 0.11, green: 0.15, blue: 0.26)
    }

    var body: some View {
        ContainerRelativeShape()
            .fill(LinearGradient(colors: dark
                ? [Color(red: 0.10, green: 0.15, blue: 0.27), Color(red: 0.036, green: 0.058, blue: 0.12), Color(red: 0.07, green: 0.12, blue: 0.22)]
                : [Color(red: 0.94, green: 0.963, blue: 1), Color(red: 0.985, green: 0.993, blue: 1), Color(red: 0.86, green: 0.93, blue: 0.995)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                ContainerRelativeShape()
                    .fill(RadialGradient(colors: [
                        Color(red: 0.37, green: 0.63, blue: 1).opacity(dark ? 0.28 : 0.15), .clear],
                        center: single ? .init(x: 0.95, y: 0.23) : .init(x: 0.67, y: 0.08),
                        startRadius: 5, endRadius: single ? 71 : 208))
            }
            .overlay {
                ContainerRelativeShape().strokeBorder(
                    LinearGradient(colors: [.white.opacity(dark ? 0.18 : 0.96), .white.opacity(dark ? 0.04 : 0.50),
                                            .indigo.opacity(dark ? 0.26 : 0.16)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.8
                )
            }
            .overlay {
                ContainerRelativeShape().inset(by: 0.95)
                    .strokeBorder(
                        RadialGradient(colors: [.white.opacity(dark ? 0.52 : 0.96), .white.opacity(dark ? 0.17 : 0.50), .clear],
                                       center: .init(x: 0.05, y: 0.05), startRadius: 0, endRadius: 106),
                        lineWidth: 0.72
                    )
                ContainerRelativeShape().inset(by: 0.9)
                    .strokeBorder(
                        RadialGradient(colors: [Color(red: 0.48, green: 0.48, blue: 0.98).opacity(dark ? 0.44 : 0.26), .clear],
                                       center: .bottomTrailing, startRadius: 0, endRadius: 94),
                        lineWidth: 0.8
                    )
            }
    }
}

private struct SigningGauge: View, @MainActor Animatable {
    var progress: Double
    let showsProgress: Bool
    let tint: Color
    let dark: Bool
    let hasGlow: Bool
    let start: Double
    let sweep: Double
    let line: CGFloat
    let scale: CGFloat

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) / 2 - 6 * scale
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let progress = min(1, max(0, progress))

            // In screen coordinates y increases downwards. The same angle
            // drives the stroke, ticks and marker so they travel together.
            func point(_ fraction: Double, radius: CGFloat) -> CGPoint {
                let theta = (start + sweep * fraction) * .pi / 180
                return CGPoint(x: center.x + cos(theta) * radius, y: center.y + sin(theta) * radius)
            }
            func arc(_ fraction: Double, inset: CGFloat = 0) -> Path {
                Path { path in
                    path.addArc(center: center, radius: radius - inset, startAngle: .degrees(start),
                                endAngle: .degrees(start + sweep * fraction), clockwise: false)
                }
            }

            context.stroke(
                arc(1, inset: 11.2 * scale),
                with: .linearGradient(
                    .init(colors: [tint.opacity(dark ? 0.24 : 0.22), .white.opacity(dark ? 0.12 : 0.75), tint.opacity(0.16)]),
                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)
                ),
                style: .init(lineWidth: 0.85 * scale, lineCap: .round)
            )
            context.stroke(arc(1), with: .color(tint.opacity(dark ? 0.22 : 0.16)),
                           style: .init(lineWidth: line * scale, lineCap: .round))
            if showsProgress && progress > 0 {
                context.stroke(arc(progress), with: .linearGradient(.init(colors: [tint.opacity(0.5), tint]),
                    startPoint: CGPoint(x: 0, y: size.height), endPoint: CGPoint(x: size.width, y: 0)),
                    style: .init(lineWidth: (line + 0.7) * scale, lineCap: .round))
            }
            for index in 0...16 {
                let fraction = Double(index) / 16
                let major = index.isMultiple(of: 4)
                let tick = Path { path in
                    path.move(to: point(fraction, radius: radius - 4 * scale))
                    path.addLine(to: point(fraction, radius: radius - (major ? 9 : 6.5) * scale))
                }
                let filled = showsProgress && fraction <= progress
                let tickColor = filled ? tint : (dark ? Color.white : Color.indigo)
                context.stroke(tick, with: .color(tickColor.opacity(filled ? 0.55 : 0.23)),
                               style: .init(lineWidth: (major ? 1 : 0.6) * scale, lineCap: .round))
            }
            if showsProgress {
                let marker = point(progress, radius: radius)
                func dot(_ radius: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: marker.x - radius, y: marker.y - radius,
                                           width: 2 * radius, height: 2 * radius))
                }
                if hasGlow {
                    context.fill(dot(9 * scale), with: .radialGradient(.init(colors: [tint.opacity(0.5), .clear]),
                                                                      center: marker, startRadius: scale, endRadius: 9 * scale))
                }
                context.fill(dot(2.25 * scale), with: .color(tint))
                context.fill(dot(0.75 * scale), with: .color(.white.opacity(0.7)))
            }
        }
    }
}
