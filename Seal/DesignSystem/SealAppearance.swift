import SwiftUI
import UIKit

/// Apps and Sources share one header layout so their title and add button stay
/// aligned on every device width.
struct SealRootPageHeader: View {
    let title: String
    let titleSize: CGFloat
    let buttonLabel: String
    var buttonIdentifier: String? = nil
    var highlightsAddButton = false
    var highlightStep: SealFirstRunStep? = nil
    var isButtonEnabled = true
    var onImportLink: (() -> Void)? = nil
    var secondaryButtonLabel: String? = nil
    var secondaryButtonSymbol: String? = nil
    var secondaryBadgeCount = 0
    var secondaryAction: (() -> Void)? = nil
    let action: () -> Void
    @AppStorage("appearance.accent") private var theme = SealAccentTheme.system
    @AppStorage(SealAccentTheme.customHexStorageKey) private var customHex = SealAccentTheme.defaultCustomHex

    private var accent: Color { Color(uiColor: theme.uiColor(customHex: customHex)) }

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.system(size: titleSize, weight: .bold))
                .singleLine()
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            if let secondaryAction, let secondaryButtonSymbol {
                HStack(spacing: 0) {
                    Button(action: secondaryAction) {
                        Image(systemName: secondaryButtonSymbol)
                            .font(.system(size: SealHeaderAction.utilitySymbolSize, weight: .medium))
                            .foregroundStyle(accent)
                            .frame(width: SealHeaderAction.diameter, height: SealHeaderAction.diameter)
                            .overlay(alignment: .topTrailing) {
                                if secondaryBadgeCount > 0 {
                                    Text(secondaryBadgeCount > 99 ? "99+" : "\(secondaryBadgeCount)")
                                        .font(.system(size: 9, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .frame(minWidth: 15, minHeight: 15)
                                        .background(accent, in: Capsule())
                                        .padding(.top, 2)
                                        .padding(.trailing, 2)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(secondaryButtonLabel ?? "更多")
                    .accessibilityValue("\(secondaryBadgeCount) 项")

                    addButtonContent
                }
                .modifier(SealHeaderActionSurface(isGrouped: true))
            } else {
                addButtonContent.modifier(SealHeaderActionSurface())
            }
        }
        .frame(minHeight: 56)
    }

    @ViewBuilder
    private var addButtonContent: some View {
        let button = Group {
            if let onImportLink {
                Menu {
                    Button("从文件导入", systemImage: "folder", action: action)
                    Button("从链接导入", systemImage: "link", action: onImportLink)
                } label: {
                    plusIcon
                }
            } else {
                Button(action: action) { plusIcon }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(buttonLabel)
        .sealFirstRunHighlight(highlightsAddButton, step: highlightStep, radius: SealHeaderAction.diameter / 2)
        .disabled(!isButtonEnabled)

        if let buttonIdentifier {
            button.accessibilityIdentifier(buttonIdentifier)
        } else {
            button
        }
    }

    private var plusIcon: some View {
        Image(systemName: "plus")
            .font(.system(size: SealHeaderAction.symbolSize, weight: .semibold))
            .foregroundStyle(accent)
            .frame(width: SealHeaderAction.diameter, height: SealHeaderAction.diameter)
            .contentShape(Rectangle())
    }

}

enum SealHeaderAction {
    static let diameter: CGFloat = 44
    static let symbolSize: CGFloat = 20
    static let utilitySymbolSize: CGFloat = 18
    static let navigationSymbolSlot: CGFloat = 24
}

extension View {
    func sealNavigationActionLabel(primary: Bool = false) -> some View {
        font(.system(size: primary ? SealHeaderAction.symbolSize : SealHeaderAction.utilitySymbolSize,
                     weight: primary ? .semibold : .medium))
            .frame(width: SealHeaderAction.navigationSymbolSlot, height: SealHeaderAction.navigationSymbolSlot)
    }
}

struct SealHeaderActionSurface: ViewModifier {
    var isGrouped = false

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = Capsule()
        let button = content.frame(height: SealHeaderAction.diameter)
        if #available(iOS 26.0, *) {
            button.glassEffect(isGrouped ? .regular : .regular.interactive(), in: shape)
        } else {
            button.background(.regularMaterial, in: shape)
        }
    }
}

struct SealIPASelectionHeader: View {
    let title: String?
    let allSelected: Bool
    let canSelect: Bool
    let onToggleAll: () -> Void
    let onDone: () -> Void

    var body: some View {
        if let title {
            HStack(spacing: 4) {
                toggleButton.frame(maxWidth: .infinity, alignment: .leading)
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .monospacedDigit()
                    .minimumScaleFactor(0.75)
                    .accessibilityAddTraits(.isHeader)
                doneButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        } else {
            HStack(spacing: 6) {
                toggleButton
                doneButton
            }
            .layoutPriority(1)
        }
    }

    private var toggleButton: some View {
        selectionButton(allSelected ? "取消全选" : "全选", action: onToggleAll)
            .disabled(!canSelect)
            .transaction { $0.disablesAnimations = true }
    }

    private var doneButton: some View {
        selectionButton("完成", emphasized: title != nil, action: onDone)
    }

    @ViewBuilder
    private func selectionButton(
        _ label: String, emphasized: Bool = false, action: @escaping () -> Void
    ) -> some View {
        let button = Button(action: action) {
            Text(label)
                .fontWeight(emphasized ? .semibold : .regular)
                .contentTransition(.identity)
                .lineLimit(1)
                .padding(.horizontal, title == nil ? 0 : 12)
                .frame(minWidth: SealHeaderAction.diameter, minHeight: SealHeaderAction.diameter)
                .contentShape(Rectangle())
        }
        .font(.subheadline)
        .foregroundStyle(Color.sealAccent)
        .buttonStyle(.plain)

        if title == nil {
            button
        } else {
            button.modifier(SealHeaderActionSurface())
        }
    }
}

struct SealIPASelectionActions<ShareAction: View>: View {
    let canDelete: Bool
    let onDelete: () -> Void
    var onImport: (() -> Void)? = nil
    var canImport = false
    @ViewBuilder let shareAction: () -> ShareAction

    var body: some View {
        HStack(spacing: 4) {
            shareAction().foregroundStyle(Color.sealAccent)
            if let onImport {
                Button(action: onImport) {
                    Text("导入待安装").font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 8)
                        .frame(minHeight: SealHeaderAction.diameter)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Color.sealAccent)
                .disabled(!canImport)
            }
            deleteButton
        }
        .buttonStyle(.plain)
        .modifier(SealHeaderActionSurface(isGrouped: true))
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
    }

    private var deleteButton: some View {
        Button(role: .destructive, action: onDelete) {
            SealIPAActionIcon("trash")
        }
        .accessibilityLabel("删除")
        .foregroundStyle(Color.sealDanger)
        .buttonStyle(.plain)
        .disabled(!canDelete)
    }
}

struct SealIPAActionIcon: View {
    let symbol: String

    init(_ symbol: String) { self.symbol = symbol }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: SealHeaderAction.symbolSize, weight: .medium))
            .frame(minWidth: SealHeaderAction.diameter, minHeight: SealHeaderAction.diameter)
            .contentShape(Rectangle())
    }
}

struct SealIPASelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20))
            .foregroundStyle(selected ? Color.sealAccent : Color.sealTextSecondary)
            .frame(width: 22)
            .accessibilityHidden(true)
    }
}

struct SealIPAShare: Identifiable {
    let id = UUID()
    let urls: [URL]

    static func prepare(_ urls: [URL]) async -> Self? {
        await Task.detached(priority: .userInitiated) {
            guard !urls.isEmpty, urls.allSatisfy({
                $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path)
            }) else { return nil }
            return Self(urls: urls)
        }.value
    }
}

/// 将外观偏好的订阅限制在配色修饰器，避免根视图因偏好写入重建整个标签页结构。
struct SealAppearancePreference: ViewModifier {
    @AppStorage(SealAppearance.storageKey) private var appearance: SealAppearance = .system

    func body(content: Content) -> some View {
        content.preferredColorScheme(appearance.colorScheme)
    }
}

enum SealAppearance: String, CaseIterable, Identifiable {
    static let storageKey = "appearance.mode"

    case system
    case light
    case dark

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// 主题色预设（2026-10-24 MJ 拍板，6 颗）：宝石蓝（默认）、朱砂红、金盏黄、
/// 翡翠绿、琥珀橙、紫罗兰；晴空青（与蓝太近）、玫瑰粉（与红同系）已砍。
/// 抽屉版式不动：`presetThemes` 仍按声明顺序出 6 颗，正好填满现有 3×2 格子。
/// 旧存量 rawValue（blue/pink）读不到时经 `current` 回落默认宝石蓝。
enum SealAccentTheme: String, CaseIterable, Identifiable {
    case system
    case red
    case yellow
    case green
    case amber
    case purple
    case custom

    static let customHexStorageKey = "appearance.customAccentHex"
    static let defaultCustomHex = "#1677FF"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "宝石蓝"
        case .red: "朱砂红"
        case .yellow: "金盏黄"
        case .green: "翡翠绿"
        case .amber: "琥珀橙"
        case .purple: "紫罗兰"
        case .custom: "自定义"
        }
    }

    var uiColor: UIColor { uiColor(customHex: nil) }

    func uiColor(customHex: String?) -> UIColor {
        switch self {
        case .system: return .systemBlue
        case .red: return .systemRed
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        case .amber: return .systemOrange
        case .purple: return .systemPurple
        case .custom:
            let base = UIColor(sealHex: customHex ?? Self.customHex) ?? .systemBlue
            // 自定义色深色适配（2026-10-24）：亮色下用原值，深色下向白色提亮 30%，
            // 避免自定义深色在深底上糊成一片。预设色是系统语义色，本身已适配。
            return UIColor { trait in
                guard trait.userInterfaceStyle == .dark else { return base }
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                guard base.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return base }
                let amount: CGFloat = 0.3
                return UIColor(
                    red: red + (1 - red) * amount,
                    green: green + (1 - green) * amount,
                    blue: blue + (1 - blue) * amount,
                    alpha: alpha
                )
            }
        }
    }

    var color: Color { Color(uiColor: uiColor) }

    static var current: SealAccentTheme {
        SealAccentTheme(rawValue: UserDefaults.standard.string(forKey: "appearance.accent") ?? "") ?? .system
    }

    static var presetThemes: [SealAccentTheme] {
        allCases.filter { $0 != .custom }
    }

    static var customHex: String {
        normalizedHex(UserDefaults.standard.string(forKey: customHexStorageKey)) ?? defaultCustomHex
    }

    static func normalizedHex(_ value: String?) -> String? {
        guard var value else { return nil }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, value.allSatisfy({ $0.isHexDigit }) else { return nil }
        return "#\(value.uppercased())"
    }
}

extension UIColor {
    convenience init?(sealHex: String) {
        guard let normalized = SealAccentTheme.normalizedHex(sealHex) else { return nil }
        let value = String(normalized.dropFirst())
        guard let number = UInt32(value, radix: 16) else { return nil }
        self.init(
            red: CGFloat((number >> 16) & 0xFF) / 255,
            green: CGFloat((number >> 8) & 0xFF) / 255,
            blue: CGFloat(number & 0xFF) / 255,
            alpha: 1
        )
    }
}
