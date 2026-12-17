import SwiftUI
import UIKit

struct AsyncImportedAppRow: View {
    let app: AppRecord
    let iconData: Data?
    let loadIcon: (Data) async -> UIImage?
    let hasUnsignedReplacement: Bool
    let certificateExpiryFallback: Date?
    @State private var iconImage: UIImage?

    var body: some View {
        ImportedAppRow(
            app: app,
            iconImage: iconImage,
            hasUnsignedReplacement: hasUnsignedReplacement,
            certificateExpiryFallback: certificateExpiryFallback
        )
        .task(id: iconData) {
            guard let iconData else {
                iconImage = nil
                return
            }
            let image = await loadIcon(iconData)
            guard !Task.isCancelled else { return }
            iconImage = image
        }
    }
}

struct ImportedAppRow: View {
    let app: AppRecord
    let iconImage: UIImage?
    var hasUnsignedReplacement = false
    var certificateExpiryFallback: Date? = nil

    private var versionLabel: some View {
        Text("v\(Self.displayVersion(for: app))")
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.sealTextSecondary)
            .lineLimit(app.belongsInInstalledList ? 1 : 2)
    }

    private var installedValidity: AppValidityPresentation? {
        AppOperationPresentation(app: app, certificateExpiryFallback: certificateExpiryFallback).validity
    }

    var body: some View {
        SealAppListRow {
            icon
        } content: {
            if app.belongsInInstalledList {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        SealAppListRowTitle(title: app.displayName)
                            .frame(minWidth: 44, alignment: .leading)
                        versionLabel
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.8)
                            .layoutPriority(1)
                    }
                    identifierLine
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            SealAppListRowTitle(title: app.displayName)
                            versionLabel
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        identifierLine
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.displayName)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                        versionLabel
                    }
                }
            }

            // 待安装源标签：按 PendingUpdateKind 企业级分类显示
            // - newVersion：红色"有新版本待安装"
            // - sameVersion：橙色"有更新待安装"（同版本不同包）
            // - downgrade：灰色"旧版本"（降级，需手动确认）
            // - none：不显示
            if app.belongsInInstalledList, let kind = Self.pendingUpdateKind(app) {
                switch kind {
                case .newVersion:
                    Text("有新版本待安装")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .singleLine()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.red, in: RoundedRectangle(cornerRadius: 7))
                case .sameVersion:
                    Text("有更新待安装")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .singleLine()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 7))
                case .downgrade:
                    Text("旧版本")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .singleLine()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.gray, in: RoundedRectangle(cornerRadius: 7))
                case .none:
                    EmptyView()
                }
            }
        } accessory: {
            trailing
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            [app.displayName, "版本 \(app.version)", displayBundleIdentifier, trailingLabel]
                .joined(separator: "，")
        )
        .accessibilityIdentifier("imported-app-row")
    }

    private var displayBundleIdentifier: String {
        if app.belongsInInstalledList || app.belongsInSignedList {
            return app.mappedBundleIdentifier ?? app.originalBundleIdentifier
        }
        // 未签名的 app 列表中始终显示原始 Bundle ID（与官方一致）
        // 用户手动修改的 preferredBundleIdentifier 只在签名抽屉内生效
        return app.originalBundleIdentifier
    }

    private var identifierLine: some View {
        bundleIdentifierText
            .font(.system(.caption, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }

    @ViewBuilder
    private var bundleIdentifierText: some View {
        let identifier = displayBundleIdentifier
        if identifier.lowercased().hasSuffix(".seal"), identifier.count > 5 {
            let prefix = String(identifier.dropLast(5))
            (Text(prefix).foregroundColor(Color.sealTextSecondary)
                + Text(".seal").foregroundColor(Color.sealAccent))
                .singleLine()
                .truncationMode(.middle)
        } else {
            Text(identifier)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let iconImage {
            Image(uiImage: iconImage).resizable().scaledToFill()
        } else if let kind = SealGlassPolicy.kind(forRecord: app) {
            // 微信/QQ 记录图标缺失时用内置品牌图标，不留空白占位。
            SealGlassBrandIconView(kind: kind)
        } else {
            AppIconFallbackView(title: app.displayName)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if app.belongsInInstalledList {
            if let validity = installedValidity {
                Text(installedCountdownText(validity))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(validity.tone.color)
                    .singleLine()
                    .frame(minWidth: 70, alignment: .trailing)
            }
        } else if app.needsIPAImport {
            Text(hasUnsignedReplacement ? "待签名" : "待导入 IPA")
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
                .singleLine()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange, in: RoundedRectangle(cornerRadius: 8))
        } else if app.belongsInSignedList {
            Text(pendingInstallStatus)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(pendingInstallColor)
                .singleLine()
            .frame(minWidth: 82, alignment: .trailing)
        } else {
            VStack(alignment: .trailing, spacing: 5) {
                Text(app.size.formatted(.byteCount(style: .file)))
                    .font(.subheadline)
                    .singleLine()
                Text(AppImportTimeFormatter.string(from: app.importedAt))
                    .font(.caption)
                    .singleLine()
            }
            .foregroundStyle(Color.sealTextSecondary)
            .frame(minWidth: 82, alignment: .trailing)
        }
    }

    private var trailingLabel: String {
        if app.belongsInInstalledList {
            guard let validity = installedValidity else { return "" }
            return installedCountdownText(validity)
        }
        if app.needsIPAImport {
            return hasUnsignedReplacement ? "待签名" : "待导入 IPA"
        }
        if app.belongsInSignedList {
            return pendingInstallStatus
        }
        return "\(app.size.formatted(.byteCount(style: .file)))，\(AppImportTimeFormatter.string(from: app.importedAt))"
    }

    private func installedCountdownText(_ validity: AppValidityPresentation) -> String {
        validity.text.hasSuffix("小时") ? "不足 1 天" : validity.text
    }

    private var pendingInstallStatus: String {
        switch app.signedArtifactStatus {
        case .awaitingVerification: "等待安装"
        case .installFailed: "安装失败"
        case .deviceUnavailable: "设备不可用"
        default: "待安装"
        }
    }

    private var pendingInstallColor: Color {
        switch app.signedArtifactStatus {
        case .installFailed: .sealDanger
        case .deviceUnavailable: .sealWarning
        default: .sealTextSecondary
        }
    }

    /// 待安装源的企业级分类：Seal 用运行版本比，其他 App 只看指纹（无已装版本可比）。
    /// 返回 nil 表示无待安装（不显示标签）。
    private static func pendingUpdateKind(_ app: AppRecord) -> ProfileOnlyRenewalPolicy.PendingUpdateKind? {
        if app.isSeal {
            if app.belongsInInstalledList && !app.hasPendingSelfUpdateSource &&
                app.pendingUpdateSourceFingerprint == nil { return nil }
            // 问题3修复：build 号一致不直接隐藏，继续走指纹判断。
            // 同 build 异包导入时，记录 build 已被写成新包的，靠指纹才能区分"已装"和"待装"。
            let runningVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            let kind = ProfileOnlyRenewalPolicy.pendingUpdateKind(
                recordedVersion: app.version,
                runningVersion: runningVersion,
                pendingUpdateSourceFingerprint: app.pendingUpdateSourceFingerprint,
                installedFingerprint: app.installedFingerprint
            )
            return kind == .none ? nil : kind
        } else {
            // 非 Seal：只看指纹。指纹不同 ⇒ 有包待安装，显示"有更新待安装"。
            guard let pending = app.pendingUpdateSourceFingerprint,
                  !pending.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            if let installed = app.installedFingerprint,
               !installed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               pending == installed {
                return nil
            }
            return .sameVersion
        }
    }

    /// Seal 只显示营销版本，不在应用列表暴露 CI 构建号。
    private static func displayVersion(for app: AppRecord) -> String {
        guard app.isSeal else { return app.version }
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? app.version

        if let kind = pendingUpdateKind(app), kind != .none {
            if app.version != short {
                return "\(short) → \(app.version)"
            }
        }

        return short
    }
}


/// Decodes a display-sized icon only when its data or requested size changes.
struct AppIconThumbnail<Fallback: View>: View {
    let primary: Data?
    var secondary: Data? = nil
    let size: CGFloat
    @ViewBuilder let fallback: () -> Fallback

    @Environment(\.displayScale) private var displayScale
    @State private var decodedImage: UIImage?

    private struct Request: Equatable {
        let primary: Data?
        let secondary: Data?
        let pixelSize: Int
    }

    var body: some View {
        let request = Request(primary: primary, secondary: secondary,
                              pixelSize: Int((size * displayScale).rounded(.up)))
        Group {
            if let decodedImage {
                Image(uiImage: decodedImage).resizable().scaledToFill()
            } else {
                fallback()
            }
        }
        .task(id: request) {
            guard request.primary != nil || request.secondary != nil else {
                decodedImage = nil
                return
            }
            let thumbnail = await Task.detached(priority: .userInitiated) {
                request.primary.flatMap { AppsViewModel.makeIconThumbnail($0, pixelSize: request.pixelSize) }
                    ?? request.secondary.flatMap { AppsViewModel.makeIconThumbnail($0, pixelSize: request.pixelSize) }
            }.value
            guard !Task.isCancelled else { return }
            decodedImage = thumbnail
        }
    }
}
