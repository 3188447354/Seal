import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// 签名证书页「本机已安装 App」区域的纯判定：序列号取源与展示列表回落。
///
/// 抽成纯函数是为了能单测 —— 这层组合此前只写在视图里，五组中间集合无任何
/// 覆盖，真机恒空时只能靠猜（0.1.52 第 5 项定位，见 parts-0152/part-5.md）。
enum CertificateInstalledAppsPolicy {
    /// 证书序列号的统一取源，与 `SettingsViewModel.makeCertificateHealthStatus`
    /// 的健康口径同源：`selected ?? certificate ?? secret`，逐级跳过 nil 与
    /// 纯空白。旧实现只认 `certificateSerialNumber`：用户在证书页切换证书时
    /// `selectCertificate` 只写 `selected`，区域便拿旧/空序列号去比对 ——
    /// 空串经 `normalizedSerialNumber` 归一为 `"0"`，任何真实序列号都不
    /// 等于 `"0"`，结果恒空。
    static func effectiveCertificateSerialNumber(
        selectedCertificateSerialNumber: String?,
        certificateSerialNumber: String?,
        secretCertificateSerialNumber: String? = nil
    ) -> String {
        for candidate in [selectedCertificateSerialNumber, certificateSerialNumber, secretCertificateSerialNumber] {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty == false { return trimmed }
        }
        return ""
    }

    static func effectiveCertificateSerialNumber(
        for account: AppleAccountRecord,
        secretCertificateSerialNumber: String? = nil
    ) -> String {
        effectiveCertificateSerialNumber(
            selectedCertificateSerialNumber: account.selectedCertificateSerialNumber,
            certificateSerialNumber: account.certificateSerialNumber,
            secretCertificateSerialNumber: secretCertificateSerialNumber
        )
    }

    /// 已安装区域最终展示哪份列表。
    enum Display: Equatable {
        /// 本地扫描命中的 App（扫描行渲染）。
        case localApps
        /// 记录口径的 App 列表（记录行渲染）。
        case recordApps([AppRecord])
        /// 无任何可展示记录，显示「暂无」。
        case empty
        /// 既无设备清单也无关联记录，显示「暂无关联记录」。
        case noAssociatedRecords
    }

    /// 展示列表的组合判定。
    ///
    /// 🔴 本地扫描分支的回落（根因 A）：旧实现只要本地扫描非 nil 就只认
    /// `locallyVisibleApps`，为空即整体显示「暂无」，把已算好的记录口径
    /// 列表全部丢弃 —— 而本地分支的同团队判据依赖扫描出的 `teamID`
    /// （私有 API，取不到为 nil）或 bundle ID 尾段，序列号再对不上时恒空。
    /// 新口径：本地扫描只能缩小到「已证实在机」的集合，不能把记录口径
    /// 已证实的关联整体吞成「暂无」；本地为空时先回落设备清单核验过的
    /// `installedApps`，再回落全量记录口径 `certificateApps`。
    static func display(
        hasLocalScan: Bool,
        locallyVisibleIsEmpty: Bool,
        hasInstalledBundleIdentifiers: Bool,
        installedApps: [AppRecord],
        certificateApps: [AppRecord]
    ) -> Display {
        if hasLocalScan {
            if locallyVisibleIsEmpty == false { return .localApps }
            if installedApps.isEmpty == false { return .recordApps(installedApps) }
            if certificateApps.isEmpty == false { return .recordApps(certificateApps) }
            return .empty
        }
        if hasInstalledBundleIdentifiers {
            return installedApps.isEmpty ? .empty : .recordApps(installedApps)
        }
        return certificateApps.isEmpty ? .noAssociatedRecords : .recordApps(certificateApps)
    }
}

private extension AppleAccountRecord {
    var certificatePageTeamID: String {
        guard !teamID.isEmpty else { return "—" }
        return isFreeTeam == false ? "付费团队 · \(teamID)" : teamID
    }
}

private enum SigningCertificateTab: String, CaseIterable, Identifiable {
    case free
    case paid

    var id: String { rawValue }
    var title: String {
        switch self {
        case .free: "Apple ID"
        case .paid: "付费证书"
        }
    }
}

/// 付费证书详情页的显示数据。
private struct PaidCertificatePresentation {
    struct App: Identifiable {
        let id: String
        let name: String
        let bundleIdentifier: String
        var iconData: Data? = nil
    }

    let name: String
    let teamID: String
    let serial: String
    let current: Bool
    let expiration: String
    let profileStatus: String
    let hasPrivateKey: Bool
    let apps: [App]

    static let preview = PaidCertificatePresentation(
        name: "付费开发者证书 A",
        teamID: "ABC123XYZ",
        serial: "1234567890ABCDEF", current: true,
        expiration: "2026-12-31 15:00:00",
        profileStatus: "已匹配",
        hasPrivateKey: true,
        apps: [
            .init(id: "seal", name: "Seal 测试版", bundleIdentifier: "com.mjorb.seal.abc123xyz"),
            .init(id: "livecontainer", name: "LiveContainer", bundleIdentifier: "com.kdt.livecontainer.abc123xyz"),
            .init(id: "seal-enterprise", name: "Seal 企业版", bundleIdentifier: "com.mjorb.seal.ent.abc123xyz")
        ]
    )
}

private struct CertificatePurchaseLink: View {
    let url: URL
    var showPrompt = false
    @Environment(\.openURL) private var openURL
    let authorize: () async -> Bool

    var body: some View {
        DeviceBindingButton(performIfAuthorized: {
            guard await authorize() else { return false }
            openURL(url)
            return true
        }) { _ in
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { purchaseText }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 6) { purchaseText }
            }
            .multilineTextAlignment(.center)
            .font(.subheadline)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("购买证书")
    }

    @ViewBuilder
    private var purchaseText: some View {
        if showPrompt {
            Text("还没有证书？").foregroundStyle(Color.sealTextSecondary)
        }
        Text("购买证书").foregroundStyle(Color.sealAccent)
    }
}

private extension SealCertificateListPolicy.Verification.Status {
    var color: Color {
        switch self {
        case .valid: .sealSuccess
        case .expired, .missing: .sealDanger
        case .unknown: .sealTextSecondary
        }
    }
}

private struct CertificateFieldRow: View {
    let title: String
    let value: String
    var color: Color = .primary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(Color.sealTextSecondary).singleLine()
            Spacer(minLength: 12)
            Text(value).foregroundStyle(color).multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
    }
}

private struct CertificateTeamRow: View {
    let team: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("团队 ID")
            Spacer(minLength: 12)
            Text(team).foregroundStyle(Color.sealTextSecondary).singleLine()
        }
        .padding(.vertical, 15)
    }
}

private struct CertificateMenuLabel: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .foregroundStyle(Color.sealAccent)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

private struct CertificateInUseBadge: View {
    var body: some View {
        Text("使用中").font(.caption.weight(.medium)).foregroundStyle(Color.sealAccent)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Color.sealAccent.opacity(0.1), in: Capsule())
    }
}

private func fullSerialText(_ serialNumber: String) -> String { "序列号 \(serialNumber)" }

private struct CertificateSerialRow: View {
    let serial: String

    var body: some View {
        Text(fullSerialText(serial))
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(Color.sealTextSecondary).singleLine()
            .sealCopyableIdentifier(serial)
    }
}

private struct CertificateAppCountRow: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).singleLine()
            Spacer(minLength: 8)
            Text("\(count) 个").font(.caption).singleLine()
        }
        .foregroundStyle(Color.sealTextSecondary)
    }
}

private struct PaidCertificateStatusRow: View {
    let status: PaidCertificateCheck.Status
    let purchaseURL: URL?
    let authorize: () async -> Bool

    private var label: String { status.label }
    private var resultColor: Color {
        switch status {
        case .expired, .revoked, .mismatch: .sealDanger
        case .valid: .sealSuccess
        case .unknown: .sealWarning
        default: .sealTextSecondary
        }
    }

    var body: some View {
        CertificateFieldRow(title: "证书状态", value: label, color: resultColor)
        if let purchaseURL, status == .expired || status == .revoked {
            CertificatePurchaseLink(url: purchaseURL, authorize: authorize)
        }
    }
}

private struct PaidCertificatePageContent: View {
    let certificate: PaidCertificatePresentation?
    @Binding var checks: [String: PaidCertificateCheck]
    var authorize: () async -> Bool = { false }
    var onViewPermissions: () -> Void = {}
    var onRename: () -> Void = {}
    var onBackup: () -> Void = {}
    var onDelete: () -> Void = {}
    var certificates: [ImportedSigningCertificate] = []
    var certificateToCheck: ImportedSigningCertificate?
    var selectedID: String? = nil
    var onSelect: (String) -> Void = { _ in }
    @State private var purchaseURL: URL?

    @State private var checking = true

    private func status(_ item: ImportedSigningCertificate) -> PaidCertificateCheck.Status {
        checks[item.id]?.status() ?? (checking ? .checking : .unknown)
    }

    private func menuTitle(_ item: ImportedSigningCertificate) -> String {
        let name = item.displayName(in: certificates)
        let state = status(item)
        return state == .valid ? name : name + " · " + state.label
    }

    var body: some View {
        Group {
            if let certificate {
                populatedCertificate(certificate)
            } else {
                emptyState
            }
        }
        .task(id: certificates.map(\.id)) {
            // 仅在本页复用完全相同的证书和描述文件组合，不影响签名时的检查。
            checking = true
            let results = await PaidCertificateCheck.evaluate(certificates) { batch in
                guard !Task.isCancelled else { return }
                checks.merge(batch) { _, new in new }
            }
            guard !Task.isCancelled else { return }
            checks = results
            checking = false
        }
        .task {
            purchaseURL = nil
            let config = await SealClientConfigurationStore.shared.configuration(force: true, allowStale: false)
            guard !Task.isCancelled else { return }
            purchaseURL = config?.certificatePurchaseURL
        }
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Text("点右上角「＋」导入证书")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let purchaseURL {
                CertificatePurchaseLink(url: purchaseURL, showPrompt: true, authorize: authorize)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .sealContentCard(.prominent)
    }

    private func populatedCertificate(_ certificate: PaidCertificatePresentation) -> some View {
        VStack(spacing: 18) {
            VStack(spacing: 0) {
                Menu {
                    ForEach(certificates) { option in
                        Button {
                            onSelect(option.id)
                        } label: {
                            Label(menuTitle(option), systemImage: selectedID == option.id ? "checkmark" : "seal")
                        }
                    }
                } label: {
                    HStack {
                        Text("付费证书").foregroundStyle(.primary).singleLine()
                        Spacer()
                        Text(certificate.name).foregroundStyle(Color.sealTextSecondary).singleLine()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider()
                CertificateTeamRow(team: certificate.teamID)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .sealContentCard(.prominent)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(certificate.name)
                        .font(.headline).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    if certificate.current { CertificateInUseBadge() }
                    Menu {
                        Button("查看全部权限", systemImage: "list.bullet.rectangle", action: onViewPermissions)
                        Button("重命名证书", systemImage: "pencil", action: onRename)
                        Button("备份证书与描述文件", systemImage: "square.and.arrow.up", action: onBackup)
                        Button(role: .destructive, action: onDelete) {
                            Label("删除本机证书", systemImage: "trash")
                        }
                    } label: {
                        CertificateMenuLabel()
                    }
                    .tint(Color.sealAccent)
                    .accessibilityLabel("证书操作")
                }
                CertificateSerialRow(serial: certificate.serial)
                Divider().padding(.top, 12)
                if let certificateToCheck {
                    PaidCertificateStatusRow(
                        status: status(certificateToCheck),
                        purchaseURL: purchaseURL, authorize: authorize
                    )
                } else {
                    CertificateFieldRow(title: "证书状态", value: "待核对", color: .sealTextSecondary)
                }
                Divider()
                CertificateFieldRow(title: "有效期至", value: certificate.expiration)
                Divider()
                CertificateFieldRow(title: "本机私钥", value: certificate.hasPrivateKey ? "已保存" : "未导入",
                                    color: certificate.hasPrivateKey ? .sealSuccess : .sealWarning)
                Divider()
                CertificateFieldRow(title: "描述文件", value: certificate.profileStatus,
                                    color: certificate.profileStatus == "已匹配" ? .sealSuccess : .sealWarning)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    CertificateAppCountRow(title: "本机已安装 App", count: certificate.apps.count)
                    ForEach(certificate.apps) { app in
                        paidAppRow(app)
                    }
                }
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .sealContentCard(.prominent)
        }
    }

    private func paidAppRow(_ app: PaidCertificatePresentation.App) -> some View {
        HStack(alignment: .center, spacing: 10) {
            CertificateCardAppIcon(primary: app.iconData, fallback: nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.subheadline.weight(.medium))
                    .singleLine()
                Text(app.bundleIdentifier)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                    .truncationMode(.middle)
            }
        }
    }
}

private struct CertificatePermissionsView: View {
    let localArtifactsOnly: Bool
    let loadProfiles: () async -> [ProvisioningProfileReader.Details]

    @Environment(\.dismiss) private var dismiss
    @State private var profiles: [ProvisioningProfileReader.Details]?
    @State private var profileIndex = 0

    var body: some View {
        NavigationStack {
            Group {
                if let profiles, profiles.indices.contains(profileIndex) {
                    profileContent(profiles[profileIndex], profiles: profiles)
                } else if profiles == nil {
                    ProgressView("正在读取描述文件")
                } else {
                    ContentUnavailableView(
                        "暂无匹配的描述文件",
                        systemImage: "doc",
                        description: Text(localArtifactsOnly ? "首次签名后可从本机保存的描述文件查看权限。" : "请检查证书配套的描述文件。")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sealScreenBackground()
            .navigationTitle(localArtifactsOnly ? "Apple ID 权限" : "证书权限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task { profiles = await loadProfiles() }
    }

    private func profileContent(
        _ profile: ProvisioningProfileReader.Details,
        profiles: [ProvisioningProfileReader.Details]
    ) -> some View {
        let groups = Dictionary(grouping: profile.entitlementKeys, by: CertificateCapabilityText.group(for:))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                profileHeader(profile, profiles: profiles)
                if groups.isEmpty {
                    Text("此描述文件没有列出权限条目").foregroundStyle(.secondary)
                }
                ForEach(CertificateCapabilityText.Group.allCases, id: \.self) { group in
                    if let keys = groups[group] {
                        permissionGroup(group, keys: keys, profile: profile)
                    }
                }
            }
            .padding(20)
            .sealReadableWidth()
        }
        .id(profileIndex)
    }

    private func profileHeader(
        _ profile: ProvisioningProfileReader.Details,
        profiles: [ProvisioningProfileReader.Details]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("描述文件 · \(profile.entitlements.count) 项", systemImage: "checkmark.seal")
                .font(.headline)
                .foregroundStyle(Color.sealAccent)
            if profiles.count > 1 {
                Menu {
                    ForEach(profiles.indices, id: \.self) { index in
                        Button {
                            profileIndex = index
                        } label: {
                            if index == profileIndex {
                                Label(profileTitle(profiles[index], index: index), systemImage: "checkmark")
                            } else {
                                Text(profileTitle(profiles[index], index: index))
                            }
                        }
                    }
                } label: {
                    Label(profileTitle(profile, index: profileIndex), systemImage: "chevron.up.chevron.down")
                        .font(.title3.bold())
                }
            } else {
                Text(profileTitle(profile, index: profileIndex))
                    .font(.title3.bold())
            }
            if let bundle = profile.bundleIdentifier, bundle != profile.name {
                Text(bundle).font(.footnote.monospaced()).textSelection(.enabled)
            }
            if let expiry = profile.expirationDate {
                Text("有效期至 \(expiry, format: .dateTime.year().month().day())")
                    .foregroundStyle(expiry > Date() ? Color.secondary : Color.sealWarning)
            } else {
                Text("未注明有效期").foregroundStyle(.secondary)
            }
            if profile.provisionsAllDevices {
                Text("企业分发 · 描述文件不限设备列表").foregroundStyle(.secondary)
            } else if !profile.deviceIdentifiers.isEmpty {
                Text("登记设备 \(profile.deviceIdentifiers.count) 台").foregroundStyle(.secondary)
            }
            Text(localArtifactsOnly ? "权限来自此 Apple ID 在本机保存的匹配描述文件。" : "权限来自与该证书匹配的描述文件。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .sealContentCard(.prominent)
    }

    private func profileTitle(_ profile: ProvisioningProfileReader.Details, index: Int) -> String {
        profile.name ?? profile.bundleIdentifier ?? "描述文件 \(index + 1)"
    }

    private func permissionGroup(
        _ group: CertificateCapabilityText.Group,
        keys: [String],
        profile: ProvisioningProfileReader.Details
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(group.rawValue, systemImage: group.icon)
                .font(.headline)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    if let value = profile.entitlements[key] {
                        if key != keys.first { Divider().padding(.horizontal, 16) }
                        permissionRow(key: key, value: value, expiry: profile.expirationDate)
                    }
                }
            }
            .sealContentCard(.prominent)
        }
    }

    private func permissionRow(key: String, value: ProvisioningEntitlementValue, expiry: Date?) -> some View {
        let title = CertificateCapabilityText.title(for: key)
        let status = permissionStatus(key: key, value: value, expiry: expiry)
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title ?? "描述文件中的权限").font(.subheadline.weight(.semibold)).fixedSize()
                    Spacer(minLength: 4)
                    Text(status.label).fixedSize().foregroundStyle(status.color)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title ?? "描述文件中的权限").font(.subheadline.weight(.semibold))
                    Text(status.label).foregroundStyle(status.color)
                }
            }
            if title == nil {
                Text(key).font(.footnote.monospaced()).textSelection(.enabled)
                Text("暂无可核实的公开用途说明").foregroundStyle(.secondary)
            }
            if case .bool = value, title != nil, !CertificateCapabilityText.hasAdditionalDetail(for: key) {
                EmptyView()
            } else {
                Text(CertificateCapabilityText.detail(for: key, value: value))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            Button("复制权限标识和值", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = key + "\n" + CertificateCapabilityText.rawDetail(for: value)
            }
        }
    }

    private func permissionStatus(
        key: String,
        value: ProvisioningEntitlementValue,
        expiry: Date?
    ) -> (label: String, color: Color) {
        if CertificateCapabilityText.isSigningIdentifier(key) { return ("标识", .secondary) }
        if CertificateCapabilityText.title(for: key) == nil { return ("文件已列出", .secondary) }
        if CertificateCapabilityText.excludesAuthorization(value) { return ("未授权", .sealWarning) }
        guard let expiry else { return ("有效期未知", .sealWarning) }
        if expiry <= Date() { return ("已过期", .sealWarning) }
        if key == "com.apple.developer.system-extension.install" { return ("仅 macOS", .secondary) }
        if key == "com.apple.developer.coremedia.hls.low-latency" { return ("旧版权限", .secondary) }
        return ("已授权", .sealSuccess)
    }
}

#if DEBUG
private struct PaidCertificatePageContentPreview: PreviewProvider {
    static var previews: some View {
        ScrollView {
            PaidCertificatePageContent(
                certificate: .preview, checks: .constant([:])
            )
            .padding(20)
        }
        .background(Color.sealBackground)
        .previewDisplayName("付费证书 · 已导入")
    }
}
#endif

struct SigningCertificateSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    let relatedApps: [AppRecord]
    let relatedAppIcons: [UUID: Data]
    let certificateExportHandler: CertificateExportHandler
    @State private var selectedAccountID: UUID?
    @State private var certificatePendingRevocation: ApplePortalCertificateSnapshot?
    @State private var installedBundleIdentifiers: Set<String>?
    @State private var localInstalledApps: [InstalledAppScanner.ScannedApp]?
    @State private var localInstalledIconData: [String: Data] = [:]
    @State private var isRefreshingInstalledBundleIdentifiers = false
    @State private var installedBundleIdentifierRetryRequested = false
    @State private var certificateExportAccount: DevelopmentCertificateTarget?
    @State private var developmentImport: DevelopmentCertificateTarget?
    @State private var exportPassword = ""
    @State private var certificateExportDocument: CertificateExportDocument?
    @State private var isCertificateFileExporterPresented = false
    @State private var certificateExportSucceeded = false
    @State private var selectedCertificateTab: SigningCertificateTab = .free
    @State private var importedCertificates: [ImportedSigningCertificate] = []
    @State private var paidChecks: [String: PaidCertificateCheck] = [:]
    @State private var selectedPaidCertificateID: String?
    @State private var showsPaidCertificatePermissions = false
    @State private var certificatePermissionsTarget: DevelopmentCertificateTarget?
    @State private var expandedSerial: String?
    @State private var renamePaidCertificate = false
    @State private var showsBackupPassword = false
    @State private var backupPassword = ""
    @State private var showsPaidBackupExporter = false
    @State private var paidBackupDocument: PaidCertificateBackupDocument?
    @State private var paidCertificateName = ""

    private var importedCertificate: ImportedSigningCertificate? {
        importedCertificates.first { $0.id == selectedPaidCertificateID }
    }
    @State private var isCertificateImportPresented = false
    @State private var paidCertificateError: String?
    @State private var inventoryWarning: String?

    var body: some View {
        certificatePage
        .sheet(item: $developmentImport) { target in
            DevelopmentCertificateImportSheet(viewModel: viewModel, target: target) { _ in
                developmentImport = nil
            }
        }
        .overlay {
            Color.clear
                .allowsHitTesting(false)
                .alert("导出开发证书", isPresented: Binding(
                    get: { certificateExportAccount != nil },
                    set: {
                        if !$0 {
                            certificateExportAccount = nil
                        }
                    }
                ), presenting: certificateExportAccount) { target in
                    SecureField("导出密码", text: $exportPassword)
                    Button("导出") {
                        let password = exportPassword
                        exportPassword = ""
                        certificateExportAccount = nil
                        Task {
                            do {
                                guard let account = viewModel.accounts.first(where: { $0.id == target.accountID }),
                                      let serial = target.serial else { throw CocoaError(.fileReadUnknown) }
                                let data = try await certificateExportHandler.certificateForFile(
                                    account: account, serialNumber: serial, password: password
                                )
                                certificateExportDocument = CertificateExportDocument(data: data)
                                isCertificateFileExporterPresented = true
                            } catch let failure as ImportFailure {
                                viewModel.alertFailure = failure
                            } catch {
                                viewModel.alertFailure = ImportFailure(title: "无法导出证书", reason: "无法读取本机证书。", recovery: "请重试", code: "SEAL-CERT-EXPORT-103")
                            }
                        }
                    }
                    .disabled(exportPassword.isEmpty || exportPassword.utf8.contains(0))
                    Button("取消", role: .cancel) {
                        exportPassword = ""
                        certificateExportAccount = nil
                    }
                } message: { _ in
                    Text("默认密码为 1，可修改。P12 含签名私钥，请妥善保管。")
                }
        }
        .fileExporter(
            isPresented: $isCertificateFileExporterPresented,
            document: certificateExportDocument,
            contentType: CertificateExportDocument.contentType,
            defaultFilename: "Seal-证书.p12"
        ) { result in
            certificateExportDocument = nil
            switch result {
            case .success:
                certificateExportSucceeded = true
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    viewModel.alertFailure = ImportFailure(title: "无法导出证书", reason: "证书没有保存成功。", recovery: "请更换保存位置后重试", code: "SEAL-CERT-EXPORT-102")
                }
            }
        }
        .alert("证书已保存", isPresented: $certificateExportSucceeded) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("在另一份 Seal 的「签名证书 → Apple ID」中导入此文件。")
        }
    }

    private func reloadPaidCertificates(selecting id: String? = nil) {
        do {
            importedCertificates = try ImportedSigningCertificate.loadAll()
            let ids = Set(importedCertificates.map(\.id))
            paidChecks = paidChecks.filter { ids.contains($0.key) }
            inventoryWarning = importedCertificates.isEmpty && ImportedSigningCertificate.previouslyHadCertificates
                ? "请用原签名团队、应用标识和钥匙串访问组覆盖安装 Seal，或点右上角重新导入证书。" : nil
            if let id {
                guard importedCertificates.contains(where: { $0.id == id }) else {
                    selectedPaidCertificateID = nil
                    inventoryWarning = "未读到刚导入的证书，请重新读取。"
                    return
                }
                selectedPaidCertificateID = id
            } else {
                selectedPaidCertificateID = ImportedSigningCertificate.preferred(
                    in: importedCertificates, selectedID: ImportedSigningCertificate.selectedID
                )?.id
            }
        } catch {
            inventoryWarning = (error as? ImportFailure)?.reason ?? "请解锁设备后重新读取证书。"
        }
    }

    private var paidCertificatePresentation: PaidCertificatePresentation? {
        guard let certificate = importedCertificate else { return nil }
        let installed = relatedApps.filter {
            $0.belongsInInstalledList && $0.usesImportedSigningCertificate
                && ImportedSigningCertificate.matching($0, in: importedCertificates)?.id == certificate.id
        }
        return PaidCertificatePresentation(
            name: certificate.displayName(in: importedCertificates), teamID: certificate.team,
            serial: certificate.serial,
            current: viewModel.sealActualSignerTeam == certificate.team
                && CertificateRevocationImpact.isActualSealSigner(
                    serialNumber: certificate.serial, actualSealSignerSerialNumber: viewModel.sealActualSignerSerialNumber
                ) && installed.contains {
                    SelfAppRecordSelection.matchesSealBundleIdentifier(Bundle.main.bundleIdentifier ?? "", record: $0)
                },
            expiration: SealSettingsDateFormatter.string(from: certificate.expires),
            profileStatus: certificate.profiles.contains {
                ((try? ProvisioningProfileReader().binding(from: $0))?.expirationDate ?? .distantPast) > Date()
            } ? "已匹配" : (certificate.profiles.isEmpty ? "未导入" : "已过期"),
            hasPrivateKey: !certificate.privateKey.isEmpty,
            apps: installed.map {
                .init(id: $0.id.uuidString, name: $0.displayName,
                      bundleIdentifier: $0.mappedBundleIdentifier ?? $0.originalBundleIdentifier,
                      iconData: recordIconData(for: $0) ?? normalizedInstalledIdentifier(for: $0).flatMap { localInstalledIconData[$0] })
            }
        )
    }

    private var certificatePage: some View {
        paidBackupPage
        .sheet(isPresented: $isCertificateImportPresented) {
            ImportedSigningCertificateSheet {
                SealAppEnvironment.container?.appsViewModel.refreshInstalledRecordsAfterSigningIdentityChange()
            }
        }
        .alert("重命名证书", isPresented: $renamePaidCertificate) {
            TextField("证书名称", text: $paidCertificateName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                guard let id = importedCertificate?.id else { return }
                do {
                    try ImportedSigningCertificate.rename(id: id, name: paidCertificateName)
                    reloadPaidCertificates(selecting: id)
                } catch { paidCertificateError = (error as? ImportFailure)?.reason ?? error.localizedDescription }
            }
        }
        .alert("无法操作证书", isPresented: Binding(
            get: { paidCertificateError != nil },
            set: { if !$0 { paidCertificateError = nil } }
        )) {
            Button("知道了") { paidCertificateError = nil }
        } message: {
            Text(paidCertificateError ?? "")
        }
        .task { reloadPaidCertificates() }
        .onReceive(NotificationCenter.default.publisher(for: ImportedSigningCertificate.didImport)) { event in
            guard let id = event.object as? String else { return }
            reloadPaidCertificates(selecting: id)
        }
    }

    private var paidBackupPage: some View {
        certificateManagementPage
            .alert("设置备份密码", isPresented: $showsBackupPassword) {
                SecureField("备份密码", text: $backupPassword)
                Button("取消", role: .cancel) { backupPassword = "" }
                Button("导出") { preparePaidCertificateBackup() }
            }
            .fileExporter(isPresented: $showsPaidBackupExporter, document: paidBackupDocument,
                          contentType: .zip, defaultFilename: "Seal-证书备份.zip") { result in
                paidBackupDocument = nil
                if case .failure(let error) = result { paidCertificateError = error.localizedDescription }
            }
    }

    private func preparePaidCertificateBackup() {
        defer { backupPassword = "" }
        guard let certificate = importedCertificate else { return }
        do {
            paidBackupDocument = try PaidCertificateBackupDocument(certificate: certificate, password: backupPassword)
            showsPaidBackupExporter = true
        } catch { paidCertificateError = (error as? ImportFailure)?.reason ?? error.localizedDescription }
    }

    private var certificateManagementPage: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                certificateTabPicker
                if selectedCertificateTab == .free {
                    freeCertificateContent
                } else if let inventoryWarning {
                    Text(inventoryWarning).font(.callout).foregroundStyle(Color.sealTextSecondary)
                    Button("重新读取") { reloadPaidCertificates() }
                } else {
                    PaidCertificatePageContent(
                        certificate: paidCertificatePresentation,
                        checks: $paidChecks,
                        authorize: { await viewModel.purchaseDeviceIdentifier() != nil },
                        onViewPermissions: { showsPaidCertificatePermissions = true },
                        onRename: {
                            paidCertificateName = importedCertificate?.name ?? ""
                            renamePaidCertificate = true
                        },
                        onBackup: {
                            backupPassword = ""
                            showsBackupPassword = true
                        },
                        onDelete: {
                            guard let id = importedCertificate?.id else { return }
                            do {
                                try ImportedSigningCertificate.remove(id: id)
                                reloadPaidCertificates()
                                SealAppEnvironment.container?.appsViewModel.refreshInstalledRecordsAfterSigningIdentityChange()
                            } catch {
                                paidCertificateError = (error as? ImportFailure)?.reason ?? error.localizedDescription
                            }
                        },
                        certificates: importedCertificates,
                        certificateToCheck: importedCertificate,
                        selectedID: importedCertificate?.id,
                        onSelect: { id in
                            selectedPaidCertificateID = id
                            ImportedSigningCertificate.selectedID = id
                        }
                    )

                }
            }
            .sealReadableWidth()
            .padding(20)
        }
        .sheet(isPresented: $showsPaidCertificatePermissions) {
            if let certificate = importedCertificate {
                CertificatePermissionsView(localArtifactsOnly: false) {
                    let profiles = certificate.profiles
                    return await Task.detached(priority: .userInitiated) {
                        let reader = ProvisioningProfileReader()
                        return profiles.compactMap { try? reader.details(from: $0) }
                    }.value
                }
            }
        }
        .sheet(item: $certificatePermissionsTarget) { target in
            if let account = viewModel.accounts.first(where: { $0.id == target.accountID }),
               let serial = target.serial {
                CertificatePermissionsView(localArtifactsOnly: true) {
                    await viewModel.localCertificatePermissions(serialNumber: serial, teamID: account.teamID, apps: relatedApps)
                }
            }
        }
        .navigationTitle("签名证书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selectedCertificateTab == .paid {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { isCertificateImportPresented = true } label: {
                        Image(systemName: "plus")
                            .sealNavigationActionLabel(primary: true)
                            .foregroundStyle(Color.sealAccent)
                    }
                    .accessibilityLabel("导入付费证书")
                }
            }
        }
        .alert(item: $viewModel.alertFailure) { failure in
            Alert(
                title: Text(failure.title),
                message: Text(failure.userMessage),
                dismissButton: .default(Text(failure.recovery))
            )
        }
        .confirmationDialog(
            "撤销这张证书？",
            isPresented: Binding(
                get: { certificatePendingRevocation != nil },
                set: { if !$0 { certificatePendingRevocation = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("撤销证书", role: .destructive) {
                if let account = activeAccount,
                   let certificate = certificatePendingRevocation {
                    Task {
                        await viewModel.revokeCertificate(serialNumber: certificate.serialNumber, for: account)
                    }
                }
                certificatePendingRevocation = nil
            }
            Button("取消", role: .cancel) {
                certificatePendingRevocation = nil
            }
        } message: {
            if let certificate = certificatePendingRevocation {
                Text(revocationWarning(for: certificate))
            }
        }
        .task {
            if selectedAccountID == nil {
                selectedAccountID = viewModel.activeAccount?.id
            }
            await viewModel.load()
            await viewModel.refreshSelfManagementState()
            async let apps: Void = refreshInstalledBundleIdentifiers()
            if let account = activeAccount, selectedCertificateTab == .free {
                await viewModel.refreshCertificateHealthLocally(for: account)
                await viewModel.refreshCertificateInventory(for: account, force: true)
            }
            await apps
        }
        .refreshable {
            await viewModel.load(force: true)
            await viewModel.refreshSelfManagementState()
            async let apps: Void = refreshInstalledBundleIdentifiers()
            if let account = activeAccount, selectedCertificateTab == .free {
                await viewModel.refreshCertificateHealthLocally(for: account)
                await viewModel.refreshCertificateInventory(for: account, force: true)
            }
            await apps
        }
        .onChange(of: selectedCertificateTab) { _, tab in
            guard tab == .free, let account = activeAccount else { return }
            Task { await viewModel.refreshCertificateInventory(for: account, force: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealSelfRecordUpdated)) { _ in
            Task { await viewModel.refreshSelfManagementState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sealDeviceSessionWriterReleased)) { _ in
            guard installedBundleIdentifiers == nil else { return }
            Task { await refreshInstalledBundleIdentifiers() }
        }
        .sealScreenBackground()
    }

    private var certificateTabPicker: some View {
        HStack(spacing: 0) {
            ForEach(SigningCertificateTab.allCases) { tab in
                Button {
                    selectedCertificateTab = tab
                } label: {
                    VStack(spacing: 10) {
                        Text(tab.title)
                            .font(.system(.title3, design: .default).weight(selectedCertificateTab == tab ? .semibold : .regular))
                            .foregroundStyle(selectedCertificateTab == tab ? Color.primary : Color.sealTextSecondary)
                            .frame(maxWidth: .infinity)
                            .transaction { $0.animation = nil }
                        Capsule()
                            .fill(selectedCertificateTab == tab ? Color.sealAccent : .clear)
                            .frame(width: 48, height: 3)
                            .animation(.easeInOut(duration: 0.16), value: selectedCertificateTab)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedCertificateTab == tab ? .isSelected : [])
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private var freeCertificateContent: some View {
        if let distribution = ProvisioningProfileReader.runningSealDistribution {
            distributionStatusCard(distribution)
            if !selectableAccounts.isEmpty { accountCard }
        } else {
            accountCard
            if viewModel.selfManagement.state == .externalBootstrap,
               let account = activeAccount, viewModel.unavailableCredentialAccountIDs.contains(account.id) {
                Text(CredentialRecoveryPolicy.unavailableKeyFailure(operation: .batchRenew).userMessage)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .sealContentCard(.prominent)
            } else if viewModel.hasResolvedSelfManagement, viewModel.selfManagement.isVisible,
                      viewModel.selfManagement.state != .externalBootstrap || !offersSignerImport {
                selfManagementCard
            }
        }
        certificateContent
    }

    private var activeAccount: AppleAccountRecord? {
        if let id = selectedAccountID, let account = viewModel.accounts.first(where: { $0.id == id }) {
            return account
        }
        return viewModel.activeAccount
    }

    /// 本页统一的证书序列号取源（健康口径，见 `CertificateInstalledAppsPolicy`）。
    ///
    /// View 拿不到 Keychain 里的 secret 本体：记录两级皆空时，用健康状态的
    /// `serialNumber` 兜底 —— 它正是 ViewModel 按
    /// `selected ?? certificate ?? secret` 算出的结果，与健康口径不分叉。
    private func effectiveCertificateSerialNumber(for account: AppleAccountRecord) -> String {
        let fromRecord = CertificateInstalledAppsPolicy.effectiveCertificateSerialNumber(for: account)
        if fromRecord.isEmpty == false { return fromRecord }
        let healthSerial = viewModel.certificateHealthStatus(for: account.id)?.serialNumber ?? ""
        return healthSerial.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refreshInstalledBundleIdentifiers() async {
        guard isRefreshingInstalledBundleIdentifiers == false else {
            installedBundleIdentifierRetryRequested = true
            return
        }
        isRefreshingInstalledBundleIdentifiers = true
        defer { isRefreshingInstalledBundleIdentifiers = false }

        repeat {
            installedBundleIdentifierRetryRequested = false
            await scanInstalledBundleIdentifiersOnce()
        } while installedBundleIdentifierRetryRequested && installedBundleIdentifiers == nil
    }

    private func scanInstalledBundleIdentifiersOnce() async {
        let scanner = InstalledAppScanner()
        if let controlBundleIdentifier = Bundle.main.bundleIdentifier,
           let snapshot = await scanner.scanAllSnapshot(),
           InstalledAppRefreshProbePolicy.canUseLocalSnapshot(
                controlBundleIdentifier: controlBundleIdentifier,
                installedBundleIdentifiers: snapshot.map(\.bundleIdentifier)
           ) {
            await storeLocalInstalledApps(snapshot, using: scanner)
            installedBundleIdentifiers = Set(
                snapshot.compactMap {
                    InstalledAppRefreshProbePolicy.normalizedBundleIdentifier($0.bundleIdentifier)
                }
            )
            return
        }
        if let partialSnapshot = await scanner.scanAllSnapshot(allowPartialForRecovery: true) {
            await storeLocalInstalledApps(partialSnapshot, using: scanner)
        }
        installedBundleIdentifiers = await viewModel.scanInstalledAppBundleIdentifiers(for: relatedApps)
    }

    private func storeLocalInstalledApps(
        _ apps: [InstalledAppScanner.ScannedApp],
        using scanner: InstalledAppScanner
    ) async {
        localInstalledApps = apps
        let knownTeams = viewModel.accounts.map(\.teamID)
        let certificateBundleIdentifiers = Set(viewModel.accounts.flatMap { account in
            CertificateRevocationImpact.associatedApps(
                serialNumber: effectiveCertificateSerialNumber(for: account),
                apps: relatedApps
            ).map { $0.mappedBundleIdentifier ?? $0.preferredBundleIdentifier ?? $0.originalBundleIdentifier }
        }.compactMap(InstalledAppRefreshProbePolicy.normalizedBundleIdentifier))
        let teamBundleIdentifiers = Set(knownTeams.flatMap { teamID in
            CertificateRevocationImpact.sameTeamInstalledApps(teamID: teamID, scannedApps: apps)
                .compactMap { InstalledAppRefreshProbePolicy.normalizedBundleIdentifier($0.bundleIdentifier) }
        })
        let iconsToLoad = Set(apps.compactMap { app -> String? in
            let normalizedBundleIdentifier = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
                app.bundleIdentifier
            )
            guard let normalizedBundleIdentifier,
                  teamBundleIdentifiers.contains(normalizedBundleIdentifier)
                    || certificateBundleIdentifiers.contains(normalizedBundleIdentifier) else { return nil }
            return normalizedBundleIdentifier
        })
        localInstalledIconData = await scanner.scanIconData(for: iconsToLoad)
    }

    private var selectableAccounts: [AppleAccountRecord] {
        viewModel.accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
    }

    @ViewBuilder
    private var accountCard: some View {
        VStack(spacing: 0) {
            if selectableAccounts.isEmpty {
                Text("请先添加并验证 Apple ID")
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 16)
            } else {
                Menu {
                    ForEach(selectableAccounts) { account in
                        Button {
                            expandedSerial = nil
                            selectedAccountID = account.id
                            Task {
                                await viewModel.selectActiveAccount(account)
                                await viewModel.refreshCertificateHealthLocally(for: account)
                                await viewModel.refreshCertificateInventory(for: account, force: true)
                            }
                        } label: {
                            Text(viewModel.fullEmail(for: account)).sealBackgroundPrivacy()
                            if account.id == activeAccount?.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text("Apple ID")
                            .foregroundStyle(.primary)
                            .singleLine()
                        Spacer()
                        if let account = activeAccount {
                            Text(viewModel.fullEmail(for: account)).sealBackgroundPrivacy()
                                .foregroundStyle(Color.sealTextSecondary)
                                .singleLine()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundStyle(Color.sealTextSecondary)
                        } else {
                            Text("请选择")
                                .foregroundStyle(Color.sealTextSecondary)
                                .singleLine()
                        }
                    }
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let account = activeAccount {
                    Divider()
                    CertificateTeamRow(team: account.certificatePageTeamID)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sealContentCard(.prominent)
    }

    @ViewBuilder
    private var certificateContent: some View {
        if let account = activeAccount {
            if let failure = viewModel.certificateInventoryFailure(for: account.id) {
                certificateSyncFailureCard(account: account, failure: failure)
            }
            if (!viewModel.isCertificateInventoryLoading(accountID: account.id) && viewModel.certificateInventoryFailure(for: account.id) == nil)
                        || viewModel.certificateInventory(for: account.id) != nil
                        || !effectiveCertificateSerialNumber(for: account).isEmpty
                        || viewModel.sealActualSignerTeam == account.teamID {
                unifiedCertificateCard(account: account)
            }
        } else {
            noAccountCard
        }
    }

    private func certificateSyncFailureCard(account: AppleAccountRecord, failure: ImportFailure) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("证书同步失败")
                .font(.headline)
                .foregroundStyle(Color.sealDanger)
                .singleLine()
            Text(failure.userMessage)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("重新同步") {
                Task { await viewModel.refreshCertificateInventory(for: account, force: true) }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .sealContentCard(.prominent)
    }

    /// 自管理状态卡：当前真实签名者、本机可用身份、事务状态和下一步。
    /// View 只读 ViewModel 汇总好的展示模型，不自己猜状态。
    private func distributionStatusCard(_ distribution: ProvisioningProfileReader.DistributionKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Seal · \(distribution.title)")
                .font(.subheadline.weight(.semibold))
            Text("当前 Seal 无需续签。Apple ID 用于签名和续签其他应用。")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .sealContentCard(.prominent)
    }

    private var selfManagementCard: some View {
        let presentation = viewModel.selfManagement
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(presentation.title)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if presentation.state == .awaitingReplacementConfirmation {
                    Button {
                        Task { await viewModel.refreshSelfManagementState() }
                    } label: {
                        Text("检查安装结果")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.sealAccent)
                            .singleLine()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.sealAccent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            if presentation.detail.isEmpty == false {
                Text(presentation.detail)
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.state != .externalBootstrap {
                HStack(spacing: 8) {
                    Text("当前实际签名者")
                        .font(.caption)
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                    Spacer(minLength: 8)
                    Text(viewModel.sealActualSignerSerialNumber.map(fullSerialText) ?? "读取失败")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .sealCopyableIdentifier(viewModel.sealActualSignerSerialNumber ?? "")
            }
            if presentation.showsComputerRecovery {
                Text("请勿卸载 Seal；用电脑按相同包名和团队覆盖安装。")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.sealDanger)
                    .singleLine()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .sealContentCard(.prominent)
    }

    private var offersSignerImport: Bool {
        guard let account = activeAccount, let signer = viewModel.sealActualSignerSerialNumber,
              viewModel.sealActualSignerTeam == account.teamID,
              let inventory = viewModel.certificateInventory(for: account.id), inventory.teamID == account.teamID
        else { return false }
        return inventory.certificates.contains {
            CertificateRevocationImpact.isActualSealSigner(serialNumber: $0.serialNumber, actualSealSignerSerialNumber: signer)
                && SealCertificateListPolicy.canImport(saved: viewModel.sealSignerHasKey ?? $0.hasLocalPrivateKey, expiry: $0.expirationDate)
        }
    }

    @ViewBuilder
    private func unifiedCertificateCard(account: AppleAccountRecord) -> some View {
        let inventory = viewModel.certificateInventory(for: account.id)
        let portal = inventory?.accountID == account.id && inventory?.teamID == account.teamID ? inventory?.certificates : nil
        let selected = effectiveCertificateSerialNumber(for: account)
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        let order = SealCertificateListPolicy.orderedSerials(
            portal: portal?.map(\.serialNumber), selected: selected,
            signer: ProvisioningProfileReader.runningSealDistribution == nil ? viewModel.sealActualSignerSerialNumber : nil, team: account.teamID,
            signerTeam: viewModel.sealActualSignerTeam
        )
        let verification = SealCertificateListPolicy.Verification(
            hasSnapshot: portal != nil && inventory?.certificatesFetchedAt != nil,
            refreshing: viewModel.isCertificateInventoryLoading(accountID: account.id),
            failed: viewModel.certificateInventoryFailure(for: account.id) != nil
        )
        if order.rows.isEmpty && verification.hasResult {
            missingCertificateHeader.padding(18).sealContentCard(.prominent)
        }
        ForEach(order.rows, id: \.self) { key in
            let remote = portal?.first { normalize($0.serialNumber) == key }
            let current = key == order.current
            let serial = remote?.serialNumber ?? (current ? viewModel.sealActualSignerSerialNumber ?? key : selected)
            let health = viewModel.certificateHealthStatus(for: account.id)
            let matching = health.map { normalize($0.serialNumber) == key } == true ? health : nil
            let expanded = current || order.rows.count == 1 || expandedSerial == key
            certificateCard(account: account, serial: serial, remote: remote, health: matching,
                            current: current, verification: verification, expanded: expanded,
                            toggle: order.rows.count > 1 && !current ? {
                                expandedSerial = expanded ? nil : key
                            } : nil)
        }
    }

    private func certificateCard(account: AppleAccountRecord, serial: String,
                                 remote: ApplePortalCertificateSnapshot?, health: CertificateHealthStatus?,
                                 current: Bool, verification: SealCertificateListPolicy.Verification,
                                 expanded: Bool, toggle: (() -> Void)?) -> some View {
        let expiry = remote?.expirationDate ?? health?.expirationDate
        let status = verification.status(listed: remote != nil, expiry: expiry)
        let key = SealCertificateListPolicy.savedKey(
            current: current, actual: viewModel.sealSignerHasKey,
            selected: health.flatMap { $0.localPrivateKey == .unknown ? nil : $0.localPrivateKey == .valid },
            cached: remote?.hasLocalPrivateKey
        )
        let canImport = remote != nil && SealCertificateListPolicy.canImport(saved: key, expiry: expiry)
        let revocable = remote.map { certificate in
            let labels = roleLabels(for: certificate)
            return verification.canAct && !current && !labels.contains(.currentSealSigner) && !labels.contains(.associationUnknown)
                && !CertificateRevocationImpact.isLocalCertificate(serialNumber: serial, account: account)
                && SigningCertificateSelectionPolicy.normalizedSerialNumber(effectiveCertificateSerialNumber(for: account))
                    != SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
        } ?? false
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                let title = Text(remote?.displayName ?? "Apple Development")
                    .font(.headline).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                if let toggle {
                    Button(action: toggle) {
                        HStack {
                            title
                            if !expanded {
                                Text(status.rawValue).font(.subheadline).foregroundStyle(status.color)
                            }
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption).foregroundStyle(Color.sealTextSecondary)
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }.buttonStyle(.plain)
                } else { title }
                if current {
                    CertificateInUseBadge()
                }
                if expanded {
                    Menu {
                        Button("查看全部权限", systemImage: "list.bullet.rectangle") {
                            certificatePermissionsTarget = .init(accountID: account.id, serial: serial)
                        }
                        if key == true { exportButton(account, serial: serial) }
                        if revocable, let remote {
                            Button("撤销证书", role: .destructive) { certificatePendingRevocation = remote }
                        }
                    } label: {
                        CertificateMenuLabel()
                    }
                    .tint(Color.sealAccent)
                    .accessibilityLabel("证书操作")
                }
            }
            CertificateSerialRow(serial: serial)
            if expanded {
                Divider().padding(.top, 12)
                CertificateFieldRow(title: "证书状态", value: status.rawValue, color: status.color)
                if status != .missing, let expiry {
                    Divider()
                    CertificateFieldRow(title: "有效期至", value: SealSettingsDateFormatter.string(from: expiry))
                }
                Divider()
                CertificateFieldRow(title: "本机私钥", value: key == true ? "已保存" : key == nil ? "待核对" :
                    health?.p12Readable == .invalid && health?.hasLocalCertificateMaterial == true ? "损坏" : "未导入",
                    color: key == true ? .sealSuccess : key == false ? .sealWarning : .primary)
                if canImport {
                    Divider()
                    importButton(account, serial: serial)
                } else if key == false, status != .expired, status != .missing, let expiry, expiry.timeIntervalSinceNow <= SigningCertificateMaterialPolicy.minimumRemainingLifetime {
                    Text("剩余有效期不超过 7 天，无法用于本轮续签。")
                        .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                } else if verification.canAct, let health, let issue = CertificateHealthIssue.resolve(
                    health: health, accountRequiresReaddition: !AccountAvailabilityPolicy.isSelectable(account),
                    isSealSigner: viewModel.sealActualSignerSerialNumber == nil ? nil : current
                ), issue != .unconfirmed {
                    Text(issue.guidance).font(.footnote).foregroundStyle(Color.sealTextSecondary)
                }
                Divider()
                installedAppsSection(serial: serial)
            }
        }.padding(16).sealContentCard(.prominent)
    }

    private var missingCertificateHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("当前没有本机可用证书")
                .font(.headline)
                .singleLine()
            Text("首次签名时将自动创建。")
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .padding(.bottom, 6)
    }

    private func exportButton(_ account: AppleAccountRecord, serial: String) -> some View {
        Button {
            exportPassword = "1"
            certificateExportAccount = .init(accountID: account.id, serial: serial)
        } label: {
            Label("导出证书", systemImage: "square.and.arrow.up")
        }
    }

    private func importButton(_ account: AppleAccountRecord, serial: String) -> some View {
        VStack(spacing: 0) {
            Button {
                developmentImport = .init(accountID: account.id, serial: serial)
            } label: {
                Text("导入开发证书").font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.sealAccent)
            Text("可从其他 Seal 导出此证书后导入。")
                .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                .padding(.bottom, 8)
        }
    }

    /// 证书角色的固定标签含义：真实签名者 > 本机持有私钥 > 仅 Apple 端存在；
    /// 身份读不出来时无法证明任何一张不是 Seal 的命，一律标「关联状态无法确认」。
    private func roleLabels(for certificate: ApplePortalCertificateSnapshot) -> [CertificateRoleLabel] {
        guard let signer = viewModel.sealActualSignerSerialNumber else {
            return [.associationUnknown]
        }
        var labels: [CertificateRoleLabel] = []
        if CertificateRevocationImpact.isActualSealSigner(
            serialNumber: certificate.serialNumber,
            actualSealSignerSerialNumber: signer
        ) {
            labels.append(.currentSealSigner)
        } else if certificate.hasLocalPrivateKey {
            labels.append(.locallyUsable)
        }
        guard let installedBundleIdentifiers else {
            labels.append(.associationUnknown)
            return labels
        }
        if CertificateRevocationImpact.installedAppsAssociated(
            serialNumber: certificate.serialNumber,
            apps: relatedApps,
            installedBundleIdentifiers: installedBundleIdentifiers
        ).isEmpty == false {
            labels.append(.associatedOnThisDevice)
        }
        return labels
    }

    private func revocationWarning(for certificate: ApplePortalCertificateSnapshot) -> String {
        CertificateRevocationImpact.warningMessage(
            serialNumber: certificate.serialNumber,
            apps: relatedApps,
            isLocalCertificate: false,
            installedBundleIdentifiers: installedBundleIdentifiers
        )
    }

    @ViewBuilder
    private func installedAppsSection(serial effectiveSerial: String) -> some View {
        let runningID = Bundle.main.bundleIdentifier?.lowercased()
        let marked = Dictionary((localInstalledApps ?? []).compactMap { app -> (String, String)? in
            guard let serial = app.signingEvidence?.serial else { return nil }
            return (app.bundleIdentifier.lowercased(), serial)
        }, uniquingKeysWith: { first, _ in first })
        let appleIDRecords = relatedApps.filter { app in
            guard !app.usesImportedSigningCertificate, !app.hasUnresolvedRecoveredSigningSource,
                  let id = normalizedInstalledIdentifier(for: app) else { return false }
            return SealCertificateListPolicy.associates(
                serial: effectiveSerial, actual: viewModel.sealActualSignerSerialNumber,
                isSelf: id == runningID, marked: marked[id], recorded: true
            )
        }
        let certificateApps = CertificateRevocationImpact.associatedApps(
            serialNumber: effectiveSerial,
            apps: appleIDRecords
        )
        let installedApps = CertificateRevocationImpact.installedAppsAssociated(
            serialNumber: effectiveSerial,
            apps: appleIDRecords,
            installedBundleIdentifiers: installedBundleIdentifiers ?? []
        )
        let locallyInstalledBundleIdentifiers = Set((localInstalledApps ?? []).compactMap {
            InstalledAppRefreshProbePolicy.normalizedBundleIdentifier($0.bundleIdentifier)
        })
        let localCertificateApps = CertificateRevocationImpact.installedAppsAssociated(
            serialNumber: effectiveSerial,
            apps: appleIDRecords,
            installedBundleIdentifiers: locallyInstalledBundleIdentifiers
        )
        let certificateBundleIdentifiers = Set(localCertificateApps.compactMap {
            InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
                $0.mappedBundleIdentifier ?? $0.preferredBundleIdentifier ?? $0.originalBundleIdentifier
            )
        })
        let locallyVisibleApps = (localInstalledApps ?? []).filter { app in
            guard let id = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(app.bundleIdentifier),
                  app.signingEvidence?.source != .importedCertificate else { return false }
            return SealCertificateListPolicy.associates(
                serial: effectiveSerial, actual: viewModel.sealActualSignerSerialNumber,
                isSelf: id == Bundle.main.bundleIdentifier?.lowercased(),
                marked: app.signingEvidence?.serial, recorded: certificateBundleIdentifiers.contains(id)
            )
        }
        let display = CertificateInstalledAppsPolicy.display(
            hasLocalScan: localInstalledApps != nil,
            locallyVisibleIsEmpty: locallyVisibleApps.isEmpty,
            hasInstalledBundleIdentifiers: installedBundleIdentifiers != nil,
            installedApps: installedApps,
            certificateApps: certificateApps
        )
        let displayedAppCount: Int = {
            switch display {
            case .localApps:
                return locallyVisibleApps.count
            case .recordApps(let apps):
                return apps.count
            case .empty, .noAssociatedRecords:
                return 0
            }
        }()
        // 在构建器外把记录列表解出来：视图内只用最普通的 if / if let 分支，
        // 不把模式匹配塞进 @ViewBuilder（本机无工具链，编译只能等 CI，取最稳形态）。
        let recordApps: [AppRecord]? = {
            if case .recordApps(let apps) = display { return apps }
            return nil
        }()
        VStack(alignment: .leading, spacing: 8) {
            CertificateAppCountRow(
                title: display == .localApps || installedBundleIdentifiers != nil && recordApps == installedApps
                    ? "本机已安装 App" : "签名记录",
                count: displayedAppCount
            )
            if display == .localApps {
                localInstalledAppRows(locallyVisibleApps)
            } else if let recordApps {
                installedAppRows(recordApps)
            }
        }
        .padding(.vertical, 12)
    }

    private func localInstalledAppRows(_ apps: [InstalledAppScanner.ScannedApp]) -> some View {
        ForEach(apps, id: \.bundleIdentifier) { app in
            let bundleIdentifier = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(app.bundleIdentifier) ?? ""
            HStack(alignment: .center, spacing: 10) {
                localInstalledAppIcon(for: bundleIdentifier)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.subheadline.weight(.medium))
                        .singleLine()
                    Text(app.bundleIdentifier)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
            }
        }
    }

    private func localInstalledAppIcon(for bundleIdentifier: String) -> some View {
        let record = relatedApps.first { app in
            app.belongsInInstalledList && normalizedInstalledIdentifier(for: app) == bundleIdentifier
        }
        return certificateAppIcon(
            primary: localInstalledIconData[bundleIdentifier],
            fallback: record.flatMap { recordIconData(for: $0) }
        )
    }

    private func normalizedInstalledIdentifier(for app: AppRecord) -> String? {
        InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
            app.mappedBundleIdentifier ?? app.preferredBundleIdentifier ?? app.originalBundleIdentifier
        )
    }

    private func recordIconData(for app: AppRecord) -> Data? {
        relatedAppIcons[app.id] ?? viewModel.appIconData[app.id]
    }

    private func installedAppRows(_ apps: [AppRecord]) -> some View {
        ForEach(apps) { app in
            HStack(alignment: .center, spacing: 10) {
                installedAppIcon(for: app)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.subheadline.weight(.medium))
                        .singleLine()
                    Text(app.mappedBundleIdentifier ?? app.originalBundleIdentifier)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func installedAppIcon(for app: AppRecord) -> some View {
        certificateAppIcon(
            primary: recordIconData(for: app),
            fallback: normalizedInstalledIdentifier(for: app).flatMap { localInstalledIconData[$0] }
        )
    }

    private func certificateAppIcon(primary: Data?, fallback: Data?) -> some View {
        CertificateCardAppIcon(primary: primary, fallback: fallback)
    }

    private var noAccountCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 34))
                .foregroundStyle(Color.sealWarning)
            Text("未选择 Apple ID")
                .font(.headline)
                .singleLine()
            Text("请先添加并验证 Apple ID。")
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.center)
                .singleLine()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .sealContentCard(.prominent)
    }

}

private struct CertificateCardAppIcon: View {
    let primary: Data?
    let fallback: Data?

    var body: some View {
        AppIconThumbnail(primary: primary, secondary: fallback, size: 36) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.sealSurface)
                Image(systemName: "app.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.sealTextSecondary)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct DevelopmentCertificateTarget: Identifiable {
    let id = UUID()
    let accountID: UUID
    let serial: String?
}

struct DevelopmentCertificateImportSheet: View {
    @ObservedObject var viewModel: SettingsViewModel
    let target: DevelopmentCertificateTarget
    let onImport: (AppleAccountRecord) -> Void
    @State private var choosing = false
    @State private var busy = false
    @State private var file: Data?
    @State private var filename = ""
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        SealDrawer(title: "导入开发证书", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(spacing: 14) {
                    Button {
                        choosing = true
                    } label: {
                        HStack {
                            Text("P12 证书").foregroundStyle(.primary)
                            Spacer()
                            Text(file == nil ? "请选择" : filename)
                                .foregroundStyle(Color.sealAccent).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.footnote)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider()
                    SecureField("证书密码", text: $password)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: password) { _, _ in problem = nil }
                }
                .padding(16)
                .sealContentCard(.prominent)
                Text("请选择从其他 Seal 导出的 Apple ID 开发证书。")
                    .font(.footnote).foregroundStyle(Color.sealTextSecondary)
                if let serial = target.serial {
                    Text("证书序列号  \(serial)").font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary).singleLine()
                }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(Color.sealDanger).fixedSize(horizontal: false, vertical: true)
                }
            }
        } footer: {
            Button(busy ? "处理中…" : "导入") {
                guard let file, !busy else { return }
                busy = true
                problem = nil
                Task {
                    defer { busy = false }
                    do {
                        let saved = try await viewModel.importDevelopmentCertificate(
                            accountID: target.accountID, expectedSerial: target.serial, p12: file, password: password
                        )
                        self.file = nil
                        password = ""
                        onImport(saved)
                    } catch let failure as ImportFailure {
                        problem = failure.reason
                    } catch {
                        problem = "暂时无法核对 Apple 开发证书，请检查网络后重试。"
                    }
                }
            }
            .sealPrimaryAction(cornerRadius: 14)
            .disabled(file == nil || busy)
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .background {
            SealLocalFilePicker(isPresented: choosing,
                                contentTypes: ImportedSigningCertificateSheet.Selection.certificate.contentTypes,
                                allowsMultipleSelection: false) { result in
                choosing = false
                guard let result else { return }
                file = nil
                filename = ""
                password = ""
                problem = nil
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        let urls = try result.get()
                        defer { urls.forEach { SealPickedFileCopy.discard(at: $0) } }
                        guard let url = urls.first else { throw CocoaError(.fileReadNoSuchFile) }
                        file = try await Task.detached(priority: .userInitiated) {
                            try ImportedSigningCertificateSheet.read(url, suffix: "p12")
                        }.value
                        filename = url.lastPathComponent
                    } catch {
                        problem = "请选择可读取的 P12 文件（不超过 1 MB）。"
                    }
                }
            }
        }
    }
}

private struct CertificateExportDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "p12") ?? .data
    static var readableContentTypes: [UTType] { [contentType] }
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ImportedSigningCertificateSheet: View {
    struct Input: Identifiable, Sendable {
        let id = UUID()
        let p12: Data
        let profiles: [Data]
        let name: String
    }

    init(input: Input? = nil, onImport: @escaping () -> Void) {
        self.onImport = onImport
        _draft = State(initialValue: Draft(input: input))
    }

    // Inspect only user-picked/shared archives. Never infer credentials from the filename.
    nonisolated static func inputIfCertificate(_ url: URL) throws -> Input? {
        let suffix = url.pathExtension.lowercased()
        if suffix == "p12" {
            return Input(p12: try read(url, suffix: suffix), profiles: [], name: url.lastPathComponent)
        }
        guard suffix == "zip", let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil) else { return nil }
        var containsKey = false
        for entry in archive where isRelevant(entry) {
            let path = entry.path.lowercased()
            if path.hasSuffix(".ipa") || path.contains(".app/") { return nil }
            if path.hasSuffix(".p12") { containsKey = true }
        }
        guard containsKey else { return nil }
        let result = try readArchive(url)
        return Input(p12: result.p12, profiles: result.profiles, name: url.lastPathComponent)
    }

    nonisolated private static func isRelevant(_ entry: ZIPFoundation.Entry) -> Bool {
        entry.type == .file && !entry.path.hasPrefix("__MACOSX/")
            && !URL(fileURLWithPath: entry.path).lastPathComponent.hasPrefix("._")
    }

    enum Selection: String, Sendable {
        case certificate
        case profiles
        case archive

        var contentTypes: [UTType] {
            let type: UTType
            switch self {
            case .archive: type = .zip
            case .certificate: type = UTType(filenameExtension: "p12") ?? .data
            case .profiles: type = UTType(filenameExtension: "mobileprovision") ?? .data
            }
            // Some file providers only label these files as public.data.
            // read(_:suffix:limit:) still checks the requested extension and size.
            return type == .data ? [.data] : [type, .data]
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Selection = .certificate
    enum SelectedFiles: Sendable {
        case certificate(Data, String)
        case archive(Data, [Data], String)
        case profiles([Data])
    }

    struct Draft {
        var certificate: Data?
        var name: String
        var profiles: [Data]
        var password = ""

        init(input: Input? = nil) {
            certificate = input?.p12
            name = input?.name ?? ""
            profiles = input?.profiles ?? []
        }

        var canImport: Bool { certificate != nil && !profiles.isEmpty }
        var isArchive: Bool { name.lowercased().hasSuffix(".zip") }

        mutating func apply(_ picked: SelectedFiles) {
            switch picked {
            case .certificate(let data, let fileName):
                if let certificate, certificate != data {
                    profiles = []
                    password = ""
                }
                certificate = data
                name = fileName
            case .archive(let data, let values, let fileName):
                if let certificate, certificate != data { password = "" }
                certificate = data
                profiles = values
                name = fileName
            case .profiles(let values):
                profiles = values
            }
        }

        mutating func invalidate(_ selection: Selection) {
            switch selection {
            case .archive, .certificate: self = Draft()
            case .profiles: profiles = []
            }
        }
    }

    @State private var isReadingFiles = false
    @State private var showsImporter = false
    @State private var draft: Draft
    @State private var errorMessage: String?
    @State private var importNotice: String?
    @State private var importTitle = ""
    let onImport: () -> Void

    var body: some View {
        SealDrawer(title: "导入付费证书", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 14) {
                Button(draft.isArchive ? draft.name : "选择证书 ZIP") {
                    selection = .archive
                    showsImporter = true
                }
                Divider()
                Button(draft.isArchive ? "已包含 P12 证书" : (draft.name.isEmpty ? "选择 P12 证书" : draft.name)) {
                    selection = .certificate
                    showsImporter = true
                }
                Divider()
                Button(draft.profiles.isEmpty ? "选择描述文件" : "已选 \(draft.profiles.count) 份描述文件") {
                    selection = .profiles
                    showsImporter = true
                }
                Divider()
                SecureField("证书密码（可留空）", text: Binding(
                    get: { draft.password },
                    set: { draft.password = $0; errorMessage = nil }
                ))
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
            .padding(16)
            .sealContentCard(.prominent)
        } footer: {
            Button("导入证书") { save() }
                .frame(maxWidth: .infinity)
                .sealPrimaryAction(cornerRadius: 14)
                .disabled(!draft.canImport || importNotice != nil)
        }
        .disabled(isReadingFiles)
        .interactiveDismissDisabled(isReadingFiles)
        .onChange(of: showsImporter) { _, presented in
            if presented { logPicker("请求选择") }
        }
        .background {
            SealLocalFilePicker(
                isPresented: showsImporter,
                contentTypes: selection.contentTypes,
                allowsMultipleSelection: selection == .profiles
            ) { [selection] result in
                showsImporter = false
                guard let result else {
                    logPicker("未交付文件")
                    return
                }
                logPicker("收到选择结果")
                guard !isReadingFiles else { return }
                isReadingFiles = true
                Task {
                    defer { isReadingFiles = false }
                    do {
                        let urls = try result.get()
                        defer { urls.forEach { SealPickedFileCopy.discard(at: $0) } }
                        let picked = try await Task.detached(priority: .userInitiated) {
                            guard let firstURL = urls.first else { throw CocoaError(.fileReadNoSuchFile) }
                            switch selection {
                            case .certificate:
                                return SelectedFiles.certificate(try Self.read(firstURL, suffix: "p12"), firstURL.lastPathComponent)
                            case .archive:
                                let imported = try Self.readArchive(firstURL)
                                return SelectedFiles.archive(imported.p12, imported.profiles, firstURL.lastPathComponent)
                            case .profiles:
                                let values = try urls.map { url in
                                    do { return try Self.read(url, suffix: "mobileprovision") }
                                    catch {
                                        throw ImportedSigningCertificate.failure("无法读取「\(url.lastPathComponent)」：\(error.localizedDescription)")
                                    }
                                }
                                return SelectedFiles.profiles(values)
                            }
                        }.value
                        draft.apply(picked)
                        errorMessage = nil
                        logPicker("读取完成")
                    } catch {
                        if (error as? CocoaError)?.code == .userCancelled { return }
                        // A failed replacement must never leave the previous selection ready to submit.
                        draft.invalidate(selection)
                        let reason = (error as? ImportFailure)?.reason ?? error.localizedDescription
                        errorMessage = reason
                        try? await SealAppEnvironment.container?.logStore?.append(
                            category: .system, level: .warning,
                            message: "证书文件导入失败（\(selection.rawValue)），错误码=\((error as NSError).code)", code: "SEAL-CERT-502")
                    }
                }
            }
        }
        .alert(importTitle, isPresented: Binding(
            get: { importNotice != nil },
            set: { if !$0 { importNotice = nil; dismiss() } }
        )) {
            Button("完成", role: .cancel) {}
        } message: {
            Text(importNotice ?? "")
        }
    }

    private func logPicker(_ state: String) {
        let kind = selection.rawValue
        Task {
            try? await SealAppEnvironment.container?.logStore?.append(
                category: .system, message: "证书选择器（\(kind)）\(state)")
        }
    }

    nonisolated static func read(_ url: URL, suffix: String, limit: Int = 1024 * 1024) throws -> Data {
        guard url.pathExtension.lowercased() == suffix else {
            throw ImportedSigningCertificate.failure("请选择 .\(suffix) 文件。")
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw ImportedSigningCertificate.failure("文件为空或超过可导入大小。")
        }
        return data

    }

    nonisolated private static func readArchive(_ url: URL) throws -> (p12: Data, profiles: [Data]) {
        let archive = try Archive(data: read(url, suffix: "zip", limit: 16 * 1024 * 1024), accessMode: .read)
        var certificate: Data?
        var profiles: [Data] = []
        var totalBytes = 0
        for entry in archive where isRelevant(entry) {
            let ext = URL(fileURLWithPath: entry.path).pathExtension.lowercased()
            guard ext == "p12" || ext == "mobileprovision" else { continue }
            guard entry.uncompressedSize <= 1024 * 1024 else {
                throw ImportedSigningCertificate.failure("ZIP 中的签名文件超过可导入大小。")
            }
            var data = Data()
            let checksum = try archive.extract(entry) { chunk in
                guard data.count + chunk.count <= 1024 * 1024, totalBytes + chunk.count <= 16 * 1024 * 1024 else {
                    throw ImportedSigningCertificate.failure("证书 ZIP 解压后超过可导入大小。")
                }
                totalBytes += chunk.count
                data.append(chunk)
            }
            guard !data.isEmpty, checksum == entry.checksum, data.count == entry.uncompressedSize else {
                throw ImportedSigningCertificate.failure("请重新下载完整的证书 ZIP。")
            }
            if ext == "p12" {
                guard certificate == nil else { throw ImportedSigningCertificate.failure("请每次导入只包含一份 P12 的 ZIP。") }
                certificate = data
            } else {
                profiles.append(data)
            }
        }
        guard let certificate, !profiles.isEmpty else {
            throw ImportedSigningCertificate.failure("ZIP 需要包含一份 P12 和至少一份描述文件。")
        }
        return (certificate, profiles)
    }

    private func save() {
        guard !isReadingFiles, importNotice == nil, draft.canImport, let certificate = draft.certificate else { return }
        isReadingFiles = true
        let files = draft.profiles
        let passphrase = draft.password
        Task {
            defer { isReadingFiles = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ImportedSigningCertificate.importing(p12: certificate, password: passphrase, profiles: files)
                }.value
                let change = try result.certificate.save()
                draft.password = ""
                onImport()
                logPicker("\(change.rawValue)，匹配 \(result.certificate.profiles.count) 份，跳过 \(result.skippedProfiles) 份")
                var notes: [String] = []
                if change == .unchanged {
                    notes.append("证书和描述文件都相同，已选中原证书包。")
                }
                if result.skippedProfiles > 0 {
                    notes.append("已跳过 \(result.skippedProfiles) 份无效或不匹配的描述文件。")
                }
                if notes.isEmpty {
                    dismiss()
                } else {
                    importTitle = change.rawValue
                    importNotice = notes.joined(separator: "\n")
                }
            } catch {
                errorMessage = (error as? ImportFailure)?.reason ?? error.localizedDescription
                if let failure = error as? ImportFailure {
                    logPicker("导入失败，\(failure.reason)")
                } else {
                    logPicker("导入失败，错误码=\((error as NSError).code)")
                }
            }
        }
    }
}

private struct PaidCertificateBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.zip] }
    let data: Data

    init(certificate: ImportedSigningCertificate, password: String) throws {
        let p12 = try certificate.encryptedBackupP12(password: password)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        try Self.add(p12, path: "certificate.p12", to: archive)
        for (index, profile) in certificate.profiles.enumerated() {
            try Self.add(profile, path: "profile-\(index + 1).mobileprovision", to: archive)
        }
        data = try Data(contentsOf: url)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    private static func add(_ data: Data, path: String, to archive: Archive) throws {
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
            let start = Int(position)
            return data.subdata(in: start..<min(start + size, data.count))
        }
    }
}

/// The portal owns membership. Local key selection never changes which portal rows are shown.
enum SealCertificateListPolicy {
    /// 刷新同一个账号时保留上次核验的显示结果，撤销操作仍需等同步完成。
    struct Verification {
        let hasSnapshot: Bool
        let refreshing: Bool
        let failed: Bool

        var hasResult: Bool { hasSnapshot && !failed }
        var canAct: Bool { hasResult && !refreshing }

        enum Status: String {
            case valid = "有效"
            case expired = "已过期"
            case missing = "已撤销或不存在"
            case unknown = "待核对"
        }

        func status(listed: Bool, expiry: Date?, now: Date = Date()) -> Status {
            if hasResult && !listed { return .missing }
            guard let expiry else { return .unknown }
            if expiry <= now { return .expired }
            return hasResult ? .valid : .unknown
        }
    }

    static func orderedSerials(portal: [String]?, selected: String, signer: String?,
                               team: String, signerTeam: String?) -> (rows: [String], current: String?) {
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        var serials = Set((portal ?? [selected]).map(normalize))
        serials.remove("0")
        let actual = normalize(signer ?? "")
        let owner = signerTeam?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let matches = owner.isEmpty ? serials.contains(actual) && portal != nil
            : owner == team.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard matches, actual != "0" else { return (serials.sorted(), nil) }
        serials.remove(actual)
        return ([actual] + serials.sorted(), actual)
    }

    static func canImport(saved: Bool?, expiry: Date?, now: Date = Date()) -> Bool {
        saved == false && (expiry.map { $0.timeIntervalSince(now) > SigningCertificateMaterialPolicy.minimumRemainingLifetime } ?? true)
    }

    static func savedKey(current: Bool, actual: Bool?, selected: Bool?, cached: Bool?) -> Bool? {
        if current, let actual { return actual }
        return selected ?? cached
    }

    static func associates(serial: String, actual: String?, isSelf: Bool, marked: String?, recorded: Bool) -> Bool {
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        let target = normalize(serial)
        guard target != "0" else { return false }
        if isSelf, let actual { return normalize(actual) == target }
        if let marked, normalize(marked) != "0" { return normalize(marked) == target }
        return recorded
    }
}
