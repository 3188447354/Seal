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

private enum SigningCertificateTab: String, CaseIterable, Identifiable {
    case free
    case paid

    var id: String { rawValue }
    var title: String {
        switch self {
        case .free: "免费签名"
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
    let expiration: String
    let profileStatus: String
    let keyStatus: String
    let installedAppCount: Int
    let apps: [App]

    static let preview = PaidCertificatePresentation(
        name: "付费开发者证书 A",
        teamID: "ABC123XYZ",
        expiration: "2026-12-31 15:00:00",
        profileStatus: "已匹配",
        keyStatus: "可用",
        installedAppCount: 4,
        apps: [
            .init(id: "seal", name: "Seal 测试版", bundleIdentifier: "com.mjorb.seal.abc123xyz"),
            .init(id: "livecontainer", name: "LiveContainer", bundleIdentifier: "com.kdt.livecontainer.abc123xyz"),
            .init(id: "seal-enterprise", name: "Seal 企业版", bundleIdentifier: "com.mjorb.seal.ent.abc123xyz")
        ]
    )
}

private struct PaidCertificateStatusRow: View {
    let certificateDER: Data
    let expiration: Date
    @State private var result: ImportedSigningCertificate.RevocationStatus?

    private var isExpired: Bool { expiration <= Date() }

    private var label: String {
        if isExpired { return "已过期" }
        switch result {
        case .none: return "检查中"
        case .verified: return "未撤销"
        case .revoked: return "已撤销"
        case .unknown: return "暂未确认"
        }
    }

    private var resultColor: Color {
        if isExpired || result == .revoked { return .sealWarning }
        if result == .verified { return .sealSuccess }
        return .sealTextSecondary
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("证书状态").foregroundStyle(Color.sealTextSecondary)
            Spacer(minLength: 12)
            Text(label).foregroundStyle(resultColor)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("证书状态，\(label)")
        .task(id: certificateDER) {
            guard !isExpired else { return }
            result = nil
            let checked = await ImportedSigningCertificate.RevocationStatus.evaluate(certificateDER: certificateDER)
            guard !Task.isCancelled else { return }
            result = checked
        }
    }
}

private struct PaidCertificatePageContent: View {
    let certificate: PaidCertificatePresentation?
    var onViewPermissions: () -> Void = {}
    var onRename: () -> Void = {}
    var onBackup: () -> Void = {}
    var onDelete: () -> Void = {}
    var certificates: [ImportedSigningCertificate] = []
    var certificateToCheck: ImportedSigningCertificate?
    var selectedID: String? = nil
    var onSelect: (String) -> Void = { _ in }

    var body: some View {
        Group {
            if let certificate {
                populatedCertificate(certificate)
            } else {
                emptyState
            }
        }

    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.badge.plus")
                .font(.system(size: 34))
                .foregroundStyle(Color.sealAccent)
            Text("导入 P12 证书")
                .font(.headline)
                .singleLine()
            Text("点右上角「＋」选择证书 ZIP，或分别选择 P12 和描述文件。")
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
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
                            Label(option.name, systemImage: selectedID == option.id ? "checkmark" : "checkmark.seal")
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
                HStack {
                    Text("团队 ID").foregroundStyle(.primary)
                    Spacer()
                    Text(certificate.teamID).foregroundStyle(Color.sealTextSecondary).singleLine()
                }
                .padding(.vertical, 15)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .sealContentCard(.prominent)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(certificate.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                    Spacer(minLength: 12)
                    Menu {
                        Button("查看全部权限", systemImage: "list.bullet.rectangle", action: onViewPermissions)
                        Button("重命名证书", systemImage: "pencil", action: onRename)
                        Button("备份证书与描述文件", systemImage: "square.and.arrow.up", action: onBackup)
                        Button(role: .destructive, action: onDelete) {
                            Label("删除本机证书", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color.sealTextSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多证书操作")
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
                Divider()

                paidDetailRow("证书有效期至", value: certificate.expiration)
                Divider()
                paidDetailRow("描述文件", value: certificate.profileStatus, valid: certificate.profileStatus == "已匹配")
                Divider()
                paidDetailRow("本机证书密钥", value: certificate.keyStatus, valid: certificate.keyStatus == "可用")
                Divider()
                if let certificateToCheck {
                    PaidCertificateStatusRow(
                        certificateDER: certificateToCheck.certificate, expiration: certificateToCheck.expires
                    )
                    .id(certificateToCheck.certificate)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("本机已安装 App")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.sealTextSecondary)
                            .singleLine()
                        Spacer(minLength: 8)
                        Text("\(certificate.installedAppCount) 个")
                            .font(.caption)
                            .foregroundStyle(Color.sealTextSecondary)
                            .singleLine()
                    }
                    if certificate.apps.isEmpty {
                        ContentUnavailableView {
                            Label("暂无", systemImage: "tray")
                        }
                    } else {
                        ForEach(certificate.apps) { app in
                            paidAppRow(app)
                        }
                    }
                }
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .sealContentCard(.prominent)
        }
    }

    private func paidDetailRow(_ title: String, value: String, valid: Bool? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(Color.sealTextSecondary).singleLine()
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(valid.map { $0 ? Color.sealSuccess : .sealWarning } ?? .primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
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
                certificate: .preview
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
    @State private var certificateExportAccount: AppleAccountRecord?
    @State private var certificateExportDocument: CertificateExportDocument?
    @State private var isCertificateFileExporterPresented = false
    @State private var certificateExportSucceeded = false
    @State private var selectedCertificateTab: SigningCertificateTab = .free
    @State private var importedCertificates: [ImportedSigningCertificate] = []
    @State private var selectedPaidCertificateID: String?
    @State private var showsPaidCertificatePermissions = false
    @State private var certificatePermissionsAccount: AppleAccountRecord?
    @State private var renamePaidCertificate = false
    @State private var showsBackupPassword = false
    @State private var backupPassword = ""
    @State private var showsPaidBackupExporter = false
    @State private var paidBackupDocument: PaidCertificateBackupDocument?
    @State private var paidCertificateName = ""

    private var importedCertificate: ImportedSigningCertificate? {
        importedCertificates.first { $0.id == selectedPaidCertificateID } ?? importedCertificates.first
    }
    @State private var isCertificateImportPresented = false
    @State private var paidCertificateError: String?

    var body: some View {
        certificatePage
        .overlay {
            Color.clear
                .allowsHitTesting(false)
                .alert("导出证书到文件？", isPresented: Binding(
                    get: { certificateExportAccount != nil },
                    set: {
                        if !$0 {
                            certificateExportAccount = nil
                        }
                    }
                ), presenting: certificateExportAccount) { account in
                    Button("导出证书") {
                        let serial = effectiveCertificateSerialNumber(for: account)
                        certificateExportAccount = nil
                        Task {
                            do {
                                let data = try await certificateExportHandler.certificateForFile(
                                    account: account,
                                    serialNumber: serial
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
                    Button("取消", role: .cancel) {
                        certificateExportAccount = nil
                    }
                } message: { _ in
                    Text("导出的证书使用固定密码 1。导入其他签名工具时，请输入密码 1。")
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
            Text("导入其他签名工具时，证书密码为 1。")
        }
    }

    private func reloadPaidCertificates(selecting id: String? = nil) {
        do {
            importedCertificates = try ImportedSigningCertificate.loadAll()
            if let id { selectedPaidCertificateID = id }
        } catch {
            paidCertificateError = (error as? ImportFailure)?.reason ?? error.localizedDescription
        }
    }

    private var paidCertificatePresentation: PaidCertificatePresentation? {
        guard let certificate = importedCertificate else { return nil }
        let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serial)
        let installed = relatedApps.filter {
            $0.belongsInInstalledList && $0.usesImportedSigningCertificate
                && $0.effectiveSigningTeamID?.caseInsensitiveCompare(certificate.team) == .orderedSame
                && SigningCertificateSelectionPolicy.normalizedSerialNumber($0.certificateSerialNumber ?? "") == serial
        }
        return PaidCertificatePresentation(
            name: certificate.name, teamID: certificate.team,
            expiration: SealSettingsDateFormatter.string(from: certificate.expires),
            profileStatus: certificate.profiles.contains {
                ((try? ProvisioningProfileReader().binding(from: $0))?.expirationDate ?? .distantPast) > Date()
            } ? "已匹配" : (certificate.profiles.isEmpty ? "未导入" : "已过期"),
            keyStatus: certificate.expires > Date() ? "可用" : "证书已过期",
            installedAppCount: installed.count,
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
            ImportedSigningCertificateSheet { certificate in
                reloadPaidCertificates(selecting: certificate.id)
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
                } else {
                    PaidCertificatePageContent(
                        certificate: paidCertificatePresentation,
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
                        onSelect: { selectedPaidCertificateID = $0 }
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
        .sheet(item: $certificatePermissionsAccount) { account in
            CertificatePermissionsView(localArtifactsOnly: true) {
                await viewModel.localCertificatePermissions(
                    serialNumber: effectiveCertificateSerialNumber(for: account),
                    teamID: account.teamID,
                    apps: relatedApps
                )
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
            await refreshInstalledBundleIdentifiers()
            await viewModel.refreshSelfManagementState()
            guard let account = activeAccount else { return }
            await viewModel.refreshCertificateHealthLocally(for: account)
            await viewModel.refreshCertificateInventory(for: account, force: false)
        }
        .refreshable {
            await viewModel.load(force: true)
            await refreshInstalledBundleIdentifiers()
            await viewModel.refreshSelfManagementState()
            guard let account = activeAccount else { return }
            await viewModel.refreshCertificateHealthLocally(for: account)
            await viewModel.refreshCertificateInventory(for: account, force: true)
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
            if viewModel.selfManagement.isVisible {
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
                            selectedAccountID = account.id
                            Task {
                                await viewModel.selectActiveAccount(account)
                                await viewModel.refreshCertificateHealthLocally(for: account)
                                await viewModel.refreshCertificateInventory(for: account, force: false)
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
                    detailRow("团队 ID", account.teamID.isEmpty ? "—" : account.teamID)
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
            if let failure = viewModel.certificateInventoryFailure(for: account.id),
                      viewModel.certificateInventory(for: account.id) == nil {
                // 证书同步失败且无缓存可看：行内失败行＋重试按钮，不再静默空卡。
                // 有缓存时仍显示缓存数据（失败由刷新入口的提示承载），不挡正常查看。
                certificateSyncFailureCard(account: account, failure: failure)
            } else if !viewModel.isCertificateInventoryLoading(accountID: account.id)
                        || viewModel.certificateInventory(for: account.id) != nil
                        || !effectiveCertificateSerialNumber(for: account).isEmpty {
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

    /// 单个证书卡片：本机在用证书（如有）在上，账号下其余证书（可撤销）合并展示。
    private func unifiedCertificateCard(account: AppleAccountRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if effectiveCertificateSerialNumber(for: account).isEmpty == false {
                localCertificateSection(account: account)
            } else {
                missingCertificateHeader
                otherCertificatesSection(account: account)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .sealContentCard(.prominent)
    }

    private func localCertificateSection(account: AppleAccountRecord) -> some View {
        let health = viewModel.certificateHealthStatus(for: account.id)
        let issue = certificateIssue(account: account, health: health)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text(localCertificateDisplayName(account))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                Spacer(minLength: 12)
                Menu {
                    Button("查看全部权限", systemImage: "list.bullet.rectangle") {
                        certificatePermissionsAccount = account
                    }
                    Button {
                        certificateExportAccount = account
                    } label: {
                        Label("导出证书", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.sealTextSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("证书操作")
            }
            .padding(.top, 8)
            .padding(.bottom, 12)

            if let issue {
                Text(issue.guidance)
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 14)
            }
            Divider()

            VStack(spacing: 0) {
                certificateHealthRow(
                    expirationTitle(health),
                    value: expirationText(health),
                    state: nil
                )
                Divider()
                certificateHealthRow(
                    "本机证书密钥",
                    value: localPrivateKeyText(health),
                    state: health?.localPrivateKey,
                    showsStateIcon: false
                )
                Divider()
                installedAppsSection(account: account)
            }
        }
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

    @ViewBuilder
    private func otherCertificatesSection(account: AppleAccountRecord) -> some View {
        let certificates = nonLocalCertificates(account: account)
        if certificates.isEmpty {
            EmptyView()
        } else {
            Divider()
                .padding(.vertical, 14)
            Text("账号下的其他证书")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
                .padding(.bottom, 6)
            ForEach(Array(certificates.enumerated()), id: \.element.id) { index, certificate in
                if index > 0 { Divider() }
                remoteCertificateRow(certificate)
            }
        }
    }

    private func nonLocalCertificates(account: AppleAccountRecord) -> [ApplePortalCertificateSnapshot] {
        let inventory = viewModel.certificateInventory(for: account.id)
        let allCertificates = inventory?.certificates ?? []
        // 本机证书的认定与上方本机区同源（统一取源）：`isLocalCertificate`
        // 只认 `certificateSerialNumber`，切换过证书（只写 selected）时，
        // 正在用的那张会被同时列进「其他证书」并给出撤销入口 —— 必须按
        // effective 序列号一并排除（归一化比对，与全仓序列号口径一致）。
        let effectiveSerial = effectiveCertificateSerialNumber(for: account)
        let normalizedEffective = SigningCertificateSelectionPolicy.normalizedSerialNumber(effectiveSerial)
        return deduplicatedCertificates(allCertificates).filter { certificate in
            guard CertificateRevocationImpact.isLocalCertificate(
                serialNumber: certificate.serialNumber,
                account: account
            ) == false else { return false }
            guard effectiveSerial.isEmpty == false else { return true }
            return SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
                != normalizedEffective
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

    private func remoteCertificateRow(
        _ certificate: ApplePortalCertificateSnapshot
    ) -> some View {
        let labels = roleLabels(for: certificate)
        // 真实签名者或「无法确认关联」都不提供撤销入口（ViewModel 层还有硬拒绝兜底）。
        let revocationAllowed = labels.contains(.currentSealSigner) == false
            && labels.contains(.associationUnknown) == false
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(certificate.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(labels, id: \.title) { label in
                        Text(label.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(label == .currentSealSigner ? Color.sealDanger : Color.sealTextSecondary)
                            .singleLine()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (label == .currentSealSigner ? Color.sealDanger : Color.sealTextSecondary).opacity(0.12),
                                in: Capsule()
                            )
                    }
                }
                Text(fullSerialText(certificate.serialNumber))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                Text(expirationLine(certificate))
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                if let expiration = certificate.expirationDate, expiration <= Date() {
                    let isSealSigner = labels.contains(.currentSealSigner)
                    let issue: CertificateHealthIssue = labels.contains(.associationUnknown)
                        ? .unconfirmed : (isSealSigner ? .sealCertificateExpired : .otherCertificateExpired)
                    Text(issue.guidance)
                        .font(.footnote)
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if revocationAllowed {
                VStack(spacing: 8) {
                    Button {
                        certificatePendingRevocation = certificate
                    } label: {
                        Text("撤销证书")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.sealDanger)
                            .singleLine()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.sealDanger.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 10)
    }

    private func revocationWarning(for certificate: ApplePortalCertificateSnapshot) -> String {
        CertificateRevocationImpact.warningMessage(
            serialNumber: certificate.serialNumber,
            apps: relatedApps,
            isLocalCertificate: false,
            installedBundleIdentifiers: installedBundleIdentifiers
        )
    }

    private func certificateHealthRow(
        _ title: String,
        value: String,
        state: CertificateHealthStatus.CheckState?,
        showsStateIcon: Bool = true
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
            Spacer(minLength: 12)
            HStack(spacing: 7) {
                if showsStateIcon, let state {
                    Image(systemName: stateIcon(state))
                        .foregroundStyle(stateColor(state))
                        .accessibilityHidden(true)
                }
                Text(value)
                    .foregroundStyle(state.map { stateColor($0) } ?? Color.primary)
                    .multilineTextAlignment(.trailing)
            }
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，\(value)")
    }

    private func certificateIssue(account: AppleAccountRecord, health: CertificateHealthStatus?) -> CertificateHealthIssue? {
        let isSealSigner = viewModel.sealActualSignerSerialNumber.map { signer in
            SigningCertificateSelectionPolicy.normalizedSerialNumber(signer)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(effectiveCertificateSerialNumber(for: account))
        }
        return CertificateHealthIssue.resolve(
            health: health,
            accountRequiresReaddition: !AccountAvailabilityPolicy.isSelectable(account),
            isSealSigner: isSealSigner
        )
    }

    private func stateIcon(_ state: CertificateHealthStatus.CheckState) -> String {
        switch state {
        case .valid: "checkmark.circle.fill"
        case .invalid: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle"
        }
    }

    private func stateColor(_ state: CertificateHealthStatus.CheckState) -> Color {
        switch state {
        case .valid: Color.sealSuccess
        case .invalid: Color.sealDanger
        case .unknown: Color.sealTextSecondary
        }
    }

    private func expirationTitle(_ health: CertificateHealthStatus?) -> String {
        guard let health else { return "证书有效期" }
        if health.portalPresence == .invalid { return "Apple 服务器证书状态" }
        return health.expirationState == .invalid ? "证书已过期" : "证书有效期至"
    }

    private func expirationText(_ health: CertificateHealthStatus?) -> String {
        guard let health else { return "检查中" }
        if health.portalPresence == .invalid { return "已撤销或不存在" }
        guard let expirationDate = health.expirationDate else { return "无法确认" }
        return SealSettingsDateFormatter.string(from: expirationDate)
    }

    private func localPrivateKeyText(_ health: CertificateHealthStatus?) -> String {
        guard let health else { return "检查中" }
        switch health.localPrivateKey {
        case .valid: return "可用"
        case .invalid: return health.hasLocalCertificateMaterial == true && health.p12Readable == .invalid ? "损坏" : "缺失"
        case .unknown: return "无法确认"
        }
    }

    private func fullSerialText(_ serialNumber: String) -> String {
        "序列号 \(serialNumber)"
    }

    private func expirationLine(_ certificate: ApplePortalCertificateSnapshot) -> String {
        guard let expirationDate = certificate.expirationDate else {
            return "有效期：无法确认"
        }
        return "有效期至 \(SealSettingsDateFormatter.string(from: expirationDate))"
    }

    private func deduplicatedCertificates(
        _ certificates: [ApplePortalCertificateSnapshot]
    ) -> [ApplePortalCertificateSnapshot] {
        var seen = Set<String>()
        return certificates.filter { certificate in
            let key = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
            return seen.insert(key).inserted
        }
    }

    private func localCertificateDisplayName(_ account: AppleAccountRecord) -> String {
        let localSerial = effectiveCertificateSerialNumber(for: account)
        guard localSerial.isEmpty == false,
              let inventory = viewModel.certificateInventory(for: account.id) else {
            return "本机证书"
        }
        let normalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(localSerial)
        return inventory.certificates.first {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) == normalized
        }?.displayName ?? "本机证书"
    }

    @ViewBuilder
    private func installedAppsSection(account: AppleAccountRecord) -> some View {
        let effectiveSerial = effectiveCertificateSerialNumber(for: account)
        let appleIDRecords = relatedApps.filter {
            !$0.usesImportedSigningCertificate && !$0.hasUnresolvedRecoveredSigningSource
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
        let appleIDBundleIdentifiers = Set(appleIDRecords.filter {
            $0.accountID != nil
        }.compactMap { normalizedInstalledIdentifier(for: $0) })
        let sameTeamApps = CertificateRevocationImpact.sameTeamInstalledApps(
            teamID: account.teamID,
            scannedApps: localInstalledApps ?? []
        ).filter { app in
            SealInstalledAppMarker.declaredSigningSource(for: app.bundleIdentifier) == .appleID
                || appleIDBundleIdentifiers.contains(app.bundleIdentifier.lowercased())
        }
        let locallyVisibleApps = (localInstalledApps ?? []).filter { app in
            guard let bundleIdentifier = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(
                app.bundleIdentifier
            ) else { return false }
            return certificateBundleIdentifiers.contains(bundleIdentifier)
                || sameTeamApps.contains { $0.bundleIdentifier == app.bundleIdentifier }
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
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(localInstalledApps != nil || installedBundleIdentifiers != nil ? "本机已安装 App" : "签名记录")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                Spacer(minLength: 8)
                Text("\(displayedAppCount) 个")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
            if display == .localApps {
                localInstalledAppRows(locallyVisibleApps, certificateBundleIdentifiers: certificateBundleIdentifiers)
            } else if let recordApps {
                installedAppRows(recordApps)
            } else if display == .noAssociatedRecords {
                ContentUnavailableView {
                    Label("暂无关联记录", systemImage: "tray")
                }
            } else {
                ContentUnavailableView {
                    Label("暂无", systemImage: "tray")
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func localInstalledAppRows(
        _ apps: [InstalledAppScanner.ScannedApp],
        certificateBundleIdentifiers: Set<String>
    ) -> some View {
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
                Text(certificateBundleIdentifiers.contains(bundleIdentifier) ? "证书记录" : "同团队")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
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

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.trailing)
                .singleLine()
        }
        .padding(.vertical, 15)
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

/// Collect a complete batch from Files, including separate visits to different folders.
/// Failed selections leave the previous draft untouched; raw key material stays in memory.
struct PaidCertificateImportFiles {
    struct Certificate {
        let name: String
        let data: Data
    }
    private(set) var certificates: [Certificate] = []
    private(set) var profiles: [Data] = []

    mutating func append(_ urls: [URL]) throws {
        guard urls.count <= 64 else {
            throw ImportedSigningCertificate.failure("一次最多选择 64 个文件。")
        }
        var draft = self
        for url in urls {
            switch url.pathExtension.lowercased() {
            case "p12":
                draft.addCertificate(name: url.lastPathComponent, data: try Self.read(url, suffix: "p12"))
            case "mobileprovision":
                draft.addProfile(try Self.read(url, suffix: "mobileprovision"))
            case "zip":
                let archive = try Self.readArchive(url)
                draft.addCertificate(name: url.lastPathComponent, data: archive.p12)
                for profile in archive.profiles { draft.addProfile(profile) }
            default:
                throw ImportedSigningCertificate.failure("请选择 P12、MobileProvision 或证书 ZIP 文件。")
            }
            let bytes = draft.certificates.reduce(0) { $0 + $1.data.count } + draft.profiles.reduce(0) { $0 + $1.count }
            guard draft.certificates.count + draft.profiles.count <= 64, bytes <= 32 * 1024 * 1024 else {
                throw ImportedSigningCertificate.failure("已选证书及描述文件过多，请分批导入。")
            }
        }
        self = draft
    }

    private mutating func addCertificate(name: String, data: Data) {
        if !certificates.contains(where: { $0.data == data }) {
            certificates.append(Certificate(name: name, data: data))
        }
    }

    private mutating func addProfile(_ data: Data) {
        if !profiles.contains(data) { profiles.append(data) }
    }

    static func read(_ url: URL, suffix: String, limit: Int = 1024 * 1024) throws -> Data {
        guard url.pathExtension.lowercased() == suffix else {
            throw ImportedSigningCertificate.failure("请选择 .\(suffix) 文件。")
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw ImportedSigningCertificate.failure("请选择文件，而不是文件夹。")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw ImportedSigningCertificate.failure("文件为空或超过可导入大小。")
        }
        return data

    }

    static func readArchive(_ url: URL) throws -> (p12: Data, profiles: [Data]) {
        let archive = try Archive(data: read(url, suffix: "zip", limit: 16 * 1024 * 1024), accessMode: .read)
        var certificate: Data?
        var profiles: [Data] = []
        var totalBytes = 0
        for entry in archive where entry.type == .file && !entry.path.hasPrefix("__MACOSX/") {
            let ext = URL(fileURLWithPath: entry.path).pathExtension.lowercased()
            guard ext == "p12" || ext == "mobileprovision" else { continue }
            guard entry.uncompressedSize <= 1024 * 1024 else {
                throw ImportedSigningCertificate.failure("ZIP 中的签名文件超过可导入大小。")
            }
            var data = Data()
            _ = try archive.extract(entry) { chunk in
                guard data.count + chunk.count <= 1024 * 1024, totalBytes + chunk.count <= 16 * 1024 * 1024 else {
                    throw ImportedSigningCertificate.failure("证书 ZIP 解压后超过可导入大小。")
                }
                totalBytes += chunk.count
                data.append(chunk)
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

}

private struct ImportedSigningCertificateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showsImporter = false
    @State private var files = PaidCertificateImportFiles()
    @State private var password = ""
    @State private var errorMessage: String?
    @State private var skippedProfiles = 0
    let onImport: (ImportedSigningCertificate) -> Void

    var body: some View {
        SealDrawer(title: "导入付费证书", heightTier: .compact) {
            VStack(alignment: .leading, spacing: SealLayout.sectionSpacing) {
                Button {
                    showsImporter = true
                } label: {
                    Label("选择证书、描述文件或 ZIP", systemImage: "folder")
                }
                .accessibilityIdentifier("paid-certificate-select-files")
                Text("可在文件中多选，也可分次添加。不同密码的 P12 请分批导入。")
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                if !files.certificates.isEmpty || !files.profiles.isEmpty {
                    Divider()
                    Text("已选 \(files.certificates.count) 份证书、\(files.profiles.count) 份描述文件")
                        .font(.subheadline.weight(.medium))
                        .accessibilityIdentifier("paid-certificate-file-count")
                    ForEach(Array(files.certificates.enumerated()), id: \.offset) { _, item in
                        Text(item.name).font(.caption).foregroundStyle(Color.sealTextSecondary).lineLimit(1)
                    }
                    Button("清空已选文件") {
                        files = PaidCertificateImportFiles()
                        errorMessage = nil
                    }
                    .font(.footnote)
                }
                Divider()
                SecureField("证书密码（可留空）", text: $password)
                    .onChange(of: password) { _, _ in errorMessage = nil }
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(SealLayout.cardContentInset)
            .sealContentCard(.prominent)
        } footer: {
            Button("导入证书") { save() }
                .frame(maxWidth: .infinity)
                .sealPrimaryAction(cornerRadius: SealLayout.primaryActionCornerRadius)
                .disabled(files.certificates.isEmpty || files.profiles.isEmpty)
                .accessibilityIdentifier("paid-certificate-import-confirm")
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data, .zip], allowsMultipleSelection: true) { result in
            do {
                try files.append(result.get())
                errorMessage = nil
            } catch {
                errorMessage = (error as? ImportFailure)?.reason ?? error.localizedDescription
            }
        }
        .tint(.sealAccent)
        .alert("证书已导入", isPresented: Binding(
            get: { skippedProfiles > 0 },
            set: { if !$0 { dismiss() } }
        )) {
            Button("完成") { dismiss() }
        } message: {
            Text("已跳过 \(skippedProfiles) 份无效或与所选证书均不匹配的描述文件。")
        }
    }

    private func save() {
        guard !files.certificates.isEmpty, !files.profiles.isEmpty else { return }
        do {
            let imported = try files.certificates.map { item in
                do {
                    return try ImportedSigningCertificate.importing(p12: item.data, password: password, profiles: files.profiles).certificate
                } catch {
                    throw ImportedSigningCertificate.failure("\(item.name)：\((error as? ImportFailure)?.reason ?? error.localizedDescription)")
                }
            }
            try ImportedSigningCertificate.saveAll(imported)
            let matched = Set(imported.flatMap(\.profiles))
            skippedProfiles = files.profiles.filter { !matched.contains($0) }.count
            password = ""
            if let last = imported.last { onImport(last) }
            files = PaidCertificateImportFiles()
            if skippedProfiles == 0 { dismiss() }
        } catch {
            errorMessage = (error as? ImportFailure)?.reason ?? error.localizedDescription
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
