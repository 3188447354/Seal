import SwiftUI
import UIKit

struct AppDetailView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let appID: UUID
    @ObservedObject var viewModel: AppsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showExtensions = false
    @State private var showPlugins = false

    let onImport: () -> Void
    var inlineAction: (() -> Void)? = nil

    var body: some View {
        if let inlineAction, let app = viewModel.apps.first(where: { $0.id == appID }) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        header(app)
                        if isDistributionSignedSeal(app) {
                            distributionInfoCard(app)
                        } else if app.belongsInInstalledList {
                            infoCard(app)
                        } else {
                            Text(app.originalBundleIdentifier).textSelection(.enabled)
                        }
                    }
                    .padding(18)
                }
                Divider()
                Button(app.belongsInInstalledList ? "应用操作" : "签名设置", action: inlineAction)
                    .sealPrimaryAction(cornerRadius: 14)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .sealReadableWidth()
        } else {
            modalBody
        }
    }

    private var modalBody: some View {
        Group {
            if let app = viewModel.apps.first(where: { $0.id == appID }) {
                let distributionSignedSeal = isDistributionSignedSeal(app)
                let hasActions = app.belongsInInstalledList && !distributionSignedSeal
                SealDrawer(title: "应用详情", showsFooter: hasActions, onClose: { dismiss() }, heightTier: .fullScreen) {
                    VStack(alignment: .leading, spacing: 18) {
                        header(app)
                        if app.needsIPAImport && !distributionSignedSeal {
                            Text("本机无原始 IPA；完整重签前需重新导入。")
                                .font(.footnote)
                                .foregroundStyle(Color.sealTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if distributionSignedSeal {
                            distributionInfoCard(app)
                        } else {
                            infoCard(app)
                        }
                    }
                    .padding(.bottom, 8)
                } footer: {
                    if app.belongsInInstalledList && !distributionSignedSeal {
                        VStack(spacing: 10) {
                            if !app.needsIPAImport || (!app.usesImportedSigningCertificate && viewModel.canRenewProfileOnlyWithoutIPA(app)) {
                                Button(app.usesImportedSigningCertificate ? "重新签名" : AppSigningPresentationHelpers.renewNowAction) {
                                    dismiss()
                                    Task { await viewModel.beginRenewalDirectly(for: app) }
                                }
                                .sealPrimaryAction(cornerRadius: 14)
                            }
                            if app.needsIPAImport {
                                Button("导入 IPA", action: onImport)
                                    .sealOutlineAction(cornerRadius: 14)
                            }
                        }
                    }
                }
            } else {
                SealDrawer(title: "应用详情", heightTier: .compact) {
                    VStack(spacing: 12) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("应用不存在")
                            .font(.headline)
                            .singleLine()
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                } footer: {
                    Button("关闭") { dismiss() }
                        .sealOutlineAction(cornerRadius: 14)
                }
            }
        }
        .alert(item: $viewModel.alertFailure) { failure in
            return Alert(
                title: Text(failure.title),
                message: Text(failure.userMessage),
                dismissButton: .default(Text(failure.recovery)) {
                    viewModel.performAlertRecovery(for: failure)
                }
            )
        }
        .task(id: appID) {
            await viewModel.recoverInstalledPluginInventory(for: appID)
        }
    }

    private func header(_ app: AppRecord) -> some View {
        HStack(spacing: 16) {
            icon(app, size: 72)
            VStack(alignment: .leading, spacing: 5) {
                Text(app.displayName)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("v\(app.version) · \(installedStateText(app))")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                if !app.needsIPAImport, app.size > 0 {
                    Text("IPA 大小 \(app.size.sealFormattedByteCount)")
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                }
            }
            Spacer()
        }
    }

    private func installedStateText(_ app: AppRecord) -> String {
        guard app.belongsInInstalledList else { return app.state.title }
        if let feedback = InstalledAppFeedbackPolicy.presentation(for: app) {
            return feedback.tone == .danger ? "最近一次安装失败" : feedback.title
        }
        return "已安装"
    }

    private func isDistributionSignedSeal(_ app: AppRecord) -> Bool {
        app.isSeal && !app.usesImportedSigningCertificate && ProvisioningProfileReader.runningSealDistribution != nil
    }

    private func distributionInfoCard(_ app: AppRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            detailRow("签名方式", ProvisioningProfileReader.runningSealDistribution?.title ?? "分发签名")
            Divider()
            detailRow("有效期至", expiryDateText(app), valueColor: profileColor(app))
            Divider()
            identifierDetailRow("Bundle ID", signedBundleIdentifier(app), highlightSeal: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sealContentCard(.prominent)
    }

    private func infoCard(_ app: AppRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("签名信息").font(.headline)
            VStack(alignment: .leading, spacing: 0) {
                detailRow("有效期至", expiryDateText(app), valueColor: profileColor(app))
                Divider()
                if app.usesImportedSigningCertificate {
                    detailRow("签名方式", "付费证书")
                    Divider()
                    ImportedCertificateNameRow(app: app) { name in
                        detailRow("证书名称", name ?? "原证书未保存在本机")
                    }
                    if let serial = app.certificateSerialNumber, !serial.isEmpty {
                        Divider()
                        serialDetailRow("证书序列号", serial)
                    }
                } else if app.hasUnresolvedRecoveredSigningSource {
                    detailRow("签名方式", "待确认")
                    if let serial = app.certificateSerialNumber, !serial.isEmpty {
                        Divider()
                        serialDetailRow("证书序列号", serial)
                    }
                } else {
                    detailRow("签名账户", accountName(app))
                    Divider()
                    serialDetailRow("证书序列号", certificateName(app))
                    if let note = AppSigningPresentationHelpers.localCertificateNote(
                        for: viewModel.localCertificateAvailability(for: app),
                        isRunningSeal: SelfAppRecordSelection.matchesSealBundleIdentifier(
                            Bundle.main.bundleIdentifier ?? "", record: app
                        )
                    ) {
                        Divider()
                        signingNoteRow(note)
                    }
                }
                if let note = AppSigningPresentationHelpers.pendingUpdateNote(
                    for: app,
                    runningVersion: Version.current
                ) {
                    Divider()
                    signingNoteRow(note)
                }
                if app.belongsInInstalledList, let signedAt = app.lastSignedAt,
                   app.lastInstalledAt.map({ signedAt <= $0 }) ?? true {
                    Divider()
                    detailRow("最近签名", SealSettingsDateFormatter.string(from: signedAt))
                }
                Divider()
                identifierDetailRow("Bundle ID", signedBundleIdentifier(app), highlightSeal: false)
            }
            .padding(.horizontal, 16)
            .sealContentCard(.prominent)

            DisclosureGroup("技术详情") {
                VStack(alignment: .leading, spacing: 0) {
                    detailRow("团队 ID", app.effectiveSigningTeamID ?? "未记录")
                    Divider()
                    identifierDetailRow("App ID", applicationIdentifier(app), highlightSeal: false)
                    Divider()
                    profileDetailRow(app)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .sealContentCard(.prominent)

            if !app.extensions.isEmpty || app.installedPluginPaths?.isEmpty == false {
                Text("应用组件").font(.headline)
                componentCard(app)
            }
        }
    }

    private func componentCard(_ app: AppRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !app.extensions.isEmpty {
                disclosureRow(
                    "扩展 · " + extensionProfileStrategyText(app),
                    count: app.extensions.count,
                    expanded: $showExtensions
                )

                if showExtensions {
                    ForEach(
                        app.extensions.sorted(by: { $0.originalBundleIdentifier < $1.originalBundleIdentifier }),
                        id: \.id
                    ) { extensionRecord in
                        Divider()
                        componentNameRow(extensionRecord.name)
                    }
                }
            }
            if let pluginPaths = app.installedPluginPaths, !pluginPaths.isEmpty {
                if !app.extensions.isEmpty { Divider() }
                disclosureRow("插件", count: pluginPaths.count, expanded: $showPlugins)
                if showPlugins {
                    ForEach(pluginPaths, id: \.self) { path in
                        Divider()
                        componentNameRow(IPAPluginEdit.displayName(path))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sealContentCard(.prominent)
    }

    private func componentNameRow(_ name: String) -> some View {
        Text(name)
            .font(.subheadline)
            .foregroundStyle(Color.sealTextSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
    }

    private func disclosureRow(_ title: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                expanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 14) {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 12)
                Text("\(count) 个")
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize()
                Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.sealAccent)
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded.wrappedValue ? "已展开" : "已收起")
    }

    private func detailRow(_ title: String, _ value: String, valueColor: Color = Color.sealTextSecondary) -> some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 14))

        return layout {
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(stacked ? nil : 1)
                .minimumScaleFactor(0.8)
            if !stacked { Spacer(minLength: 12) }
            Text(value)
                .sealBackgroundPrivacy(title == "签名账户" || title == "Apple ID")
                .foregroundStyle(valueColor)
                .multilineTextAlignment(stacked ? .leading : .trailing)
                .lineLimit(stacked ? nil : 1)
                .minimumScaleFactor(0.8)
                .truncationMode(.middle)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 15)
    }

    /// 证书序列号行：标题左、值右。单行显示，超长缩小字号。
    private func serialDetailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .sealCopyableIdentifier(value)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 15)
    }

    /// 「证书序列号」行下面的说明：本机私钥状态只作提示；Apple 决定能否沿用现有证书更新描述文件。
    ///
    /// 与 `serialDetailRow` 分开画的原因：序列号是**等宽长串**（完整显示、可选中），
    /// 而说明是一句需要**折行读全**的中文 —— 挤在同一行会让两者都读不清。
    /// 文案真源在 `AppSigningPresentationHelpers.localCertificateRebuildDetail`。
    private func signingNoteRow(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.sealWarning)
                .padding(.top, 1)
            Text(note)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }

    /// 描述文件行：标题左、UUID 右；单行显示，站不下缩小字号。
    /// 不再用「可用」占位，直接展示**该应用实际使用的描述文件 UUID**，
    /// 便于直接核对设备上装的到底是不是刚签出的那一份。
    /// 只有真正需要用户处理的异常状态（临期 / 已过期 / 不匹配 / 待校验 / 未记录）才在
    /// 标题右侧保留状态标签——「可用」这一档由「描述文件有效期至」的颜色承载，信息不丢。
    private func profileDetailRow(_ app: AppRecord) -> some View {
        let status = profileStatus(app)
        return HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("描述文件")
                .foregroundStyle(.primary)
                .singleLine()
            if status != .available {
                Text(status.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(profileColor(app))
                    .singleLine()
                    .layoutPriority(1)
            }
            Spacer(minLength: 12)
            Text(AppSigningPresentationHelpers.profileUUIDText(for: app))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.vertical, 15)
    }

    private func identifierDetailRow(
        _ title: String,
        _ value: String,
        highlightSeal: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 12)
            bundleIdentifierValue(value, highlightSeal: highlightSeal)
                .font(.caption.monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .sealCopyableIdentifier(value)
        }
        .padding(.vertical, 15)
    }

    private func bundleIdentifierValue(_ value: String, highlightSeal: Bool) -> Text {
        var attributed = AttributedString(value)
        attributed.foregroundColor = Color.sealTextSecondary
        if highlightSeal, let range = attributed.range(of: ".seal", options: .backwards) {
            attributed[range].foregroundColor = Color.sealAccent
        }
        return Text(attributed)
    }

    @ViewBuilder
    private func icon(_ app: AppRecord, size: CGFloat) -> some View {
        Group {
            if let image = viewModel.decodedIcon(for: app.id) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                AppIconFallbackView(
                    title: app.displayName
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func accountName(_ app: AppRecord) -> String {
        viewModel.renewalAccountSummary(for: app)
    }

    private func certificateName(_ app: AppRecord) -> String {
        if let serial = app.certificateSerialNumber, serial.isEmpty == false {
            return AppSigningPresentationHelpers.certificateSerialText(serial: serial)
        }
        if let serial = app.signingTargets
            .flatMap(\.certificateSerialNumbers)
            .first(where: { $0.isEmpty == false }) {
            return AppSigningPresentationHelpers.certificateSerialText(serial: serial)
        }
        return app.belongsInInstalledList ? "未记录" : "签名时创建"
    }

    private func signedBundleIdentifier(_ app: AppRecord) -> String {
        if let target = mainSigningTarget(app) { return target.bundleIdentifier }
        return app.mappedBundleIdentifier
            ?? app.preferredBundleIdentifier
            ?? (app.belongsInInstalledList ? "未记录" : app.originalBundleIdentifier)
    }

    private func applicationIdentifier(_ app: AppRecord) -> String {
        mainSigningTarget(app)?.applicationIdentifier ?? "未记录"
    }

    private func mainSigningTarget(_ app: AppRecord) -> SigningTargetRecord? {
        let bundleIdentifiers = [app.mappedBundleIdentifier, app.preferredBundleIdentifier]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
        return app.signingTargets.first { target in
            bundleIdentifiers.contains {
                $0.caseInsensitiveCompare(target.bundleIdentifier) == .orderedSame
            }
        }
    }

    private func profileStatus(_ app: AppRecord) -> ProfileDisplayStatus {
        AppSigningPresentationHelpers.profileStatus(for: app)
    }

    private func profileColor(_ app: AppRecord) -> Color {
        profileStatus(app).tone.color
    }

    private func expiryDateText(_ app: AppRecord) -> String {
        guard let date = AppSigningPresentationHelpers.effectiveExpirationDate(for: app) else { return "未记录" }
        return SealSettingsDateFormatter.string(from: date)
    }

    private func extensionProfileStrategyText(_ app: AppRecord) -> String {
        switch app.extensionProfileStrategy ?? app.effectiveExtensionProfileStrategy {
        case .sharedMainProfile:
            return "共享主描述文件"
        case .independentProfiles:
            return "独立描述文件"
        case .selectiveProfiles:
            return "按扩展分配描述文件"
        }
    }

}

/// 详情与操作抽屉只保留显示名，避免每次 SwiftUI 重绘都在主线程解码私钥和描述文件。
struct ImportedCertificateNameRow<Content: View>: View {
    let app: AppRecord
    @ViewBuilder let content: (String?) -> Content
    @State private var name: String? = "读取中…"

    var body: some View {
        content(name)
            .task(id: app) {
                name = "读取中…"
                let resolved = await Task.detached(priority: .userInitiated) { [app] in
                    AppsViewModel.importedCertificateName(for: app)
                }.value
                guard !Task.isCancelled else { return }
                name = resolved
            }
    }
}
