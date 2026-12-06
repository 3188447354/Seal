import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct AppSigningSheet: View {
    @Environment(\.sealFirstRunFocus) private var firstRunFocus
    let app: AppRecord
    @ObservedObject var viewModel: AppsViewModel
    let settingsViewModel: SettingsViewModel
    let onFinish: (SigningCompletionMode) -> Void
    var onDelete: (() -> Void)? = nil

    /// 配置/预检阶段统一保持扩展高度；进入运行进度后外层动画收至更紧凑的操作档位。
    private let configurationHeightTier: SealDrawerHeightTier = .expanded
    /// 进入签名进度后固定流程档位，直到这个 sheet 关闭；成功/失败终态也不回落到配置高度。
    @State private var hasEnteredSigningProgress = false

    init(
        app: AppRecord,
        viewModel: AppsViewModel,
        settingsViewModel: SettingsViewModel,
        onFinish: @escaping (SigningCompletionMode) -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        self.app = app
        self.viewModel = viewModel
        self.settingsViewModel = settingsViewModel
        self.onFinish = onFinish
        self.onDelete = onDelete
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var importedCertificates: [ImportedSigningCertificate] = []
    @State private var selectedCertificateID: String?
    @State private var paidBundleIDDraft: String?
    private var importedCertificate: ImportedSigningCertificate? {
        selectableCertificates.first { $0.id == selectedCertificateID }
    }
    private var useImportedCertificate: Bool { importedCertificate != nil }
    @State private var selectedAccountID: UUID?
    @State private var hasManuallySelectedCredential = false
    @State private var targetBundleID = ""
    @State private var hasUserEditedBundleID = false
    @State private var prefersSavedBundleID = true
    @State private var isBundleIDEditorPresented = false
    @State private var loadedCredentials = false
    @State private var isNameEditorPresented = false
    @State private var isIconActionsPresented = false
    /// 图标操作子抽屉里选好的动作：先存这里，等子抽屉真正关闭完成
    /// （`onDismiss`）再执行 —— 不再硬等 220ms 猜关闭动画是否结束。
    @State private var pendingIconAction: AppIconSelectionSheet.Action?
    @State private var isUpdatePackageDeleteConfirmPresented = false
    @State private var isPhotoPickerPresented = false
    @State private var isIconFileImporterPresented = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isInstallingSignedArtifact = false
    @State private var distributionAction: String?
    @State private var distributionInstallSubmitted = false
    @State private var distributionUploadFinished = false

    @State private var selectedExtensionProfileStrategy: AppExtensionProfileStrategy?

    @State private var showsPluginManager = false
    @State private var pluginPaths: [String]?
    @State private var pluginPathsLoadFailed = false
    @State private var memoryLimitMode: MemoryLimitPreference.Mode = .automatic

    var body: some View {
        Group {
            if viewModel.signingSession?.app.id == app.id {
                SigningProgressView(
                    viewModel: viewModel, settingsViewModel: settingsViewModel,
                    onFinish: onFinish, appliesFixedHeight: false
                )
            } else if let distributionAction {
                distributionUpdateDrawer(action: distributionAction)
            } else {
                configuration
            }
        }
        .sealFixedDrawerHeight(
            currentDrawerTier,
            animatesChanges: !reduceMotion,
            scrollsContent: !isShowingSigningProgress
        )
        .onChange(of: viewModel.signingSession?.app.id, initial: true) { _, sessionAppID in
            if sessionAppID == app.id {
                hasEnteredSigningProgress = true
            }
        }
        .task(id: app.id) {
            memoryLimitMode = MemoryLimitPreference.Mode(rawValue: MemoryLimitPreference.mode(app.originalBundleIdentifier)) ?? .automatic
            distributionAction = await viewModel.distributionUpdateAction(for: app)
        }
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(isRunning || isInstallingSignedArtifact)
        .task {
            await viewModel.load()
            selectDefaultCredential()
            await viewModel.refreshActiveAccountSelection()
            selectDefaultCredential()
            resetBundleIDDraftIfNeeded()
            await startRequestedSourceInstallation()
        }
        .onChange(of: viewModel.verifiedAccounts) { _ in
            selectDefaultCredential()
            resetBundleIDDraftIfNeeded()
        }
        .onChange(of: selectedAccount?.teamID) { _ in
            resetBundleIDDraftIfNeeded()
        }
        .onChange(of: viewModel.apps) { _ in
            // 记录已不在列表里（例如待更新记录被清理）时，抽屉手里只剩打开时的
            // 旧快照 `app`：继续停留只会让用户点下去撞 SEAL-SIGN-404。
            // `apps` 由 load() 整表替换、不会瞬时清空，因此这里关抽屉不会误伤
            // 正在签名中的记录（它的 id 始终在列表里，变的只是 state）。
            if isWorkingRecordMissing {
                dismiss()
            } else if isPendingUpdate {
                selectDefaultCredential()
            }
        }
        .sheet(isPresented: $isBundleIDEditorPresented) {
            if BundleIDPolicy.isEditable(workingApp) {
                BundleIDEditorSheet(initialValue: displayBundleIdentifier, allowsEmoji: useImportedCertificate) { value in
                    if useImportedCertificate {
                        paidBundleIDDraft = value
                        return true
                    }
                    let saved = await viewModel.updatePreferredBundleIdentifier(for: workingApp, value: value)
                    if saved {
                        targetBundleID = value
                        hasUserEditedBundleID = true
                    }
                    return saved
                }
            }
        }
        .sheet(isPresented: $isNameEditorPresented) {
            AppNameEditorSheet(initialValue: workingApp.displayName) { value in
                await viewModel.updatePreferredDisplayName(for: workingApp, name: value)
            }
        }
        .sheet(isPresented: $isIconActionsPresented, onDismiss: performPendingIconAction) {
            AppIconSelectionSheet { action in
                pendingIconAction = action
                isIconActionsPresented = false
            }
        }
        .task(id: "\(workingApp.id.uuidString)|\(workingApp.ipaRelativePath)|\(workingApp.canEditPlugins)") {
            let target = workingApp
            guard target.canEditPlugins else {
                pluginPaths = nil
                pluginPathsLoadFailed = false
                return
            }
            pluginPaths = nil
            pluginPathsLoadFailed = false
            do {
                let items = try await viewModel.pluginPlan(for: target)
                // `pluginPlan` runs as a detached shared scan. SwiftUI may cancel this
                // view task while a child drawer is presented; still publish the result
                // when the same pending IPA is current, so the signing row gets its count.
                guard workingApp.id == target.id,
                      workingApp.ipaRelativePath == target.ipaRelativePath,
                      workingApp.canEditPlugins else { return }
                pluginPaths = items.libraries.filter { !items.plan.removals.contains($0.path) }.map(\.path)
                    + items.plan.additions.map(\.name)
            } catch {
                guard workingApp.id == target.id,
                      workingApp.ipaRelativePath == target.ipaRelativePath,
                      workingApp.canEditPlugins else { return }
                pluginPathsLoadFailed = true
            }
        }
        .sheet(isPresented: $showsPluginManager) {
            IPAPluginManagerSheet(app: workingApp, viewModel: viewModel, paths: $pluginPaths)
        }
        .photosPicker(isPresented: $isPhotoPickerPresented, selection: $selectedPhotoItem, matching: .images)
        .onChange(of: selectedPhotoItem) { item in
            guard let item else { return }
            Task {
                defer { selectedPhotoItem = nil }
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                _ = await viewModel.updatePreferredIcon(for: workingApp, data: data)
            }
        }
        .fileImporter(isPresented: $isIconFileImporterPresented, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            Task {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else { return }
                _ = await viewModel.updatePreferredIcon(for: workingApp, data: data)
            }
        }
        .alert(item: $viewModel.alertFailure) { failure in
            standardAlert(failure)
        }
        .confirmationDialog("删除更新包？", isPresented: $isUpdatePackageDeleteConfirmPresented, titleVisibility: .visible) {
            Button("取消", role: .cancel) {}
            Button("删除更新包", role: .destructive) {
                dismiss()
                onDelete?()
            }
        } message: {
            Text("只删待安装更新包，不影响已安装 App")
        }
    }

    private func distributionUpdateDrawer(action: String) -> some View {
        SealDrawer(title: "准备替换 Seal", heightTier: .expanded, appliesFixedHeight: false) {
            VStack(alignment: .leading, spacing: 16) {
                appIdentity(presentation: AppOperationPresentation(app: workingApp))
                Text(distributionInstallSubmitted
                     ? "安装请求已返回。请重新打开 Seal 确认版本。"
                     : isInstallingSignedArtifact
                         ? "请保持 Seal 在前台。系统替换完成后会关闭当前版本。"
                         : "已签名包通过身份校验，可直接安装到此设备。")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } footer: {
            if distributionInstallSubmitted {
                Button("关闭") { dismiss() }
                    .sealPrimaryAction(cornerRadius: 14)
            } else {
                Button(isInstallingSignedArtifact ? (distributionUploadFinished ? "等待系统安装…" : "正在上传…") : action) {
                    isInstallingSignedArtifact = true
                    distributionUploadFinished = false
                    Task {
                        distributionInstallSubmitted = await viewModel.installDistributionUpdate(workingApp) {
                            distributionUploadFinished = true
                        }
                        distributionUploadFinished = false
                        isInstallingSignedArtifact = false
                    }
                }
                .sealPrimaryAction(cornerRadius: 14)
                .disabled(isInstallingSignedArtifact)
            }
        }
    }

    /// 同一个 sheet 内部的三个分支（配置 / 分发更新 / 正在签名）高度不同，
    /// 由外层统一声明，避免分支切换时系统沿用上一个分支的高度。
    private var currentDrawerTier: SealDrawerHeightTier {
        if isShowingSigningProgress { return .operation }
        if distributionAction != nil {
            return isInstallingSignedArtifact || distributionInstallSubmitted ? .operation : .expanded
        }
        return configurationHeightTier
    }

    private var isShowingSigningProgress: Bool {
        hasEnteredSigningProgress || viewModel.signingSession?.app.id == app.id
    }

    private var configuration: some View {
        let presentation = AppOperationPresentation(app: workingApp)
        return SealDrawer(title: drawerTitle, heightTier: configurationHeightTier, appliesFixedHeight: false) {
            VStack(spacing: 14) {
                appIdentity(presentation: presentation)
                operationSummaryCard
            }
            .padding(.bottom, 12)
        } footer: {
            VStack(spacing: 10) {
                Button {
                    if installsExistingSignedArtifact {
                        installSignedArtifact()
                    } else {
                        startSigning(completionMode: .signAndInstall)
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isInstallingSignedArtifact {
                            ProgressView()
                                .tint(.white)
                        }
                        Text(primaryActionTitle(for: presentation))
                            .singleLine()
                    }
                    .frame(maxWidth: .infinity)
                }
                .sealPrimaryAction(cornerRadius: 14)
                .sealFirstRunHighlight(
                    (firstRunFocus?.step == .install && firstRunFocus?.appID == app.id)
                    || (firstRunFocus?.step == .renewSeal && app.isSeal),
                    step: firstRunFocus?.step
                )
                .disabled((!installsExistingSignedArtifact
                           && (useImportedCertificate ? paidBundleIDHint != nil : bundleIDValidationError != nil))
                          || isInstallingSignedArtifact || isWorkingRecordMissing)
                .opacity(installsExistingSignedArtifact || bundleIDValidationError == nil || useImportedCertificate ? 1 : 0.48)

                if isRenewal == false {
                    if let onDelete {
                        Button(role: .destructive) {
                            if isPendingUpdate {
                                isUpdatePackageDeleteConfirmPresented = true
                            } else {
                                dismiss()
                                onDelete()
                            }
                        } label: {
                            if isPendingUpdate {
                                Text("删除更新包")
                            } else {
                                Text("移除 IPA")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                } else {
                    Button("取消") { dismiss() }
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .foregroundColor(Color.sealTextSecondary)
                }
            }
        }
        .onAppear { resetBundleIDDraftIfNeeded() }
    }

    /// 图标操作子抽屉关闭完成后消费暂存的动作（点「取消」关闭时为空操作）。
    private func performPendingIconAction() {
        guard let action = pendingIconAction else { return }
        pendingIconAction = nil
        switch action {
        case .photos:
            isPhotoPickerPresented = true
        case .files:
            isIconFileImporterPresented = true
        case .original:
            Task { _ = await viewModel.updatePreferredIcon(for: workingApp, data: nil) }
        }
    }

    private func startSigning(completionMode: SigningCompletionMode) {
        // 点击瞬间再校验一次记录仍在：靠旧快照回落放行正是连点 404 的入口。
        guard isWorkingRecordMissing == false else {
            dismiss()
            return
        }
        if useImportedCertificate, let importedCertificate {
            viewModel.startSigningWithImportedCertificate(
                workingApp, identity: importedCertificate, requestedBundleID: paidBundleIDDraft
            )
            return
        }
        if usesLockedCertificate {
            viewModel.openSettings(route: .certificates)
            dismiss()
            return
        }
        if let selectedAccountID = resolvedSelectedAccountID {
            Task {
                var appForSigning = workingApp
                appForSigning.extensionProfileStrategy = selectedExtensionProfileStrategy
                    ?? appForSigning.effectiveExtensionProfileStrategy
                await viewModel.beginSigning(
                    for: appForSigning,
                    accountID: selectedAccountID,
                    requestedBundleIdentifier: requestedBundleIDForSigning,
                    completionMode: completionMode,
                    requiresFullReinstall: isPendingUpdate && isPendingInstall && hasManuallySelectedCredential
                )
            }
        } else {
            viewModel.openSettings(route: .account)
            dismiss()
        }
    }

    private func startRequestedSourceInstallation() async {
        guard viewModel.consumeSourceInstallRequest(for: app.id) else { return }
        if let action = await viewModel.distributionUpdateAction(for: app) {
            distributionAction = action
            return
        }
        guard !Task.isCancelled, !isWorkingRecordMissing, !isRunning, !isInstallingSignedArtifact else { return }
        if installsExistingSignedArtifact {
            installSignedArtifact()
            return
        }
        let validSelection = useImportedCertificate ? paidBundleIDHint == nil
            : (resolvedSelectedAccountID != nil && !usesLockedCertificate && bundleIDValidationError == nil)
        if validSelection { startSigning(completionMode: .signAndInstall) }
    }

    private func installSignedArtifact() {
        guard isWorkingRecordMissing == false else {
            dismiss()
            return
        }
        isInstallingSignedArtifact = true
        Task {
            defer { isInstallingSignedArtifact = false }
            // The shared progress/result drawer owns completion and dismissal.
            _ = await viewModel.installSignedArtifact(workingApp)
        }
    }

    private func appIdentity(presentation: AppOperationPresentation) -> some View {
        HStack(spacing: 14) {
            appIcon(size: 56)
            VStack(alignment: .leading, spacing: 5) {
                Text(workingApp.displayName)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.primary)
                    .singleLine()
                Text("v\(workingApp.version) · \(Self.fileSizeFormatter.string(fromByteCount: workingApp.size))")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundColor(Color.sealTextSecondary)
                    .singleLine()
            }
            Spacer(minLength: 8)
        }
    }

    private var operationSummaryCard: some View {
        VStack(spacing: 0) {
            if isRenewal == false {
                summaryRow(title: "状态", value: statusText)
                Divider().padding(.leading, 14)
            }

            if isRenewal == false {
                Button { isNameEditorPresented = true } label: {
                    summaryRow(title: "App 名称", value: workingApp.displayName, showsDisclosure: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 14)

                Button { isIconActionsPresented = true } label: {
                    summaryRow(title: "App 图标", value: workingApp.preferredIconRelativePath == nil ? "使用原图" : "已自定义", showsDisclosure: true)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 14)
            }

            if isRenewal { bundleIDSummaryRows }
            signingCredentialRow
            Divider().padding(.leading, 14)

            if !isRenewal { bundleIDSummaryRows }

            Menu {
                Picker("提高内存限制", selection: Binding(
                    get: { memoryLimitMode },
                    set: { mode in
                        memoryLimitMode = mode
                        UserDefaults.standard.set(mode.rawValue, forKey: MemoryLimitPreference.key(workingApp.originalBundleIdentifier))
                    }
                )) {
                    ForEach(MemoryLimitPreference.Mode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            } label: {
                summaryRow(title: "提高内存限制", value: memoryLimitMode.title, showsDisclosure: true)
                    .contentShape(Rectangle())
            }
            .tint(.primary)
            Divider().padding(.leading, 14)
            summaryRow(title: "扩展", value: extensionSummary)
            if workingApp.canEditPlugins {
                Divider().padding(.leading, 14)
                Button {
                    showsPluginManager = true
                } label: {
                    summaryRow(
                        title: "插件",
                        value: pluginPaths.map { "\($0.count) 个" }
                            ?? (pluginPathsLoadFailed ? "读取失败" : "读取中…"),
                        showsDisclosure: true
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .sealContentCard(.compact)
    }

    @ViewBuilder
    private var signingCredentialRow: some View {
        if !selectableCertificates.isEmpty || !selectableAccounts.isEmpty {
            Menu {
                ForEach(selectableAccounts) { account in
                    Button {
                        let credentialChanged = useImportedCertificate || selectedAccountID != account.id
                        hasManuallySelectedCredential = true
                        selectedCertificateID = nil
                        selectedAccountID = account.id
                        if credentialChanged && !isPendingUpdate && BundleIDPolicy.isEditable(workingApp) {
                            hasUserEditedBundleID = false
                            prefersSavedBundleID = false
                            regenerateBundleIDForAccountChange(account: account)
                        }
                        Task { await viewModel.selectActiveAccount(id: account.id) }
                    } label: {
                        Label(accountPickerTitle(account), systemImage: selectedCertificateID == nil && resolvedSelectedAccountID == account.id ? "checkmark" : "person.crop.circle")
                    }
                }
                ForEach(selectableCertificates) { certificate in
                    Button {
                        hasManuallySelectedCredential = true
                        selectedAccountID = nil
                        selectedCertificateID = certificate.id
                        paidBundleIDDraft = nil
                    } label: {
                        Label(certificate.name, systemImage: selectedCertificateID == certificate.id ? "checkmark" : "checkmark.seal")
                    }
                }
            } label: {
                summaryRow(title: useImportedCertificate || usesLockedCertificate ? "付费证书"
                           : (lockedTarget?.hasUnresolvedRecoveredSigningSource == true && selectedAccount == nil ? "签名身份" : "Apple ID"),
                           value: importedCertificate?.name ?? (usesLockedCertificate ? "请选择" : selectedAccountCompactSummary),
                           showsDisclosure: true)
            }
            .tint(.primary)
        } else if workingApp.requiresExplicitRecoveredSigningAccount || replacementTarget?.requiresExplicitRecoveredSigningAccount == true {
            summaryRow(title: "签名身份", value: "待确认")
        } else if isRenewal && !usesLockedCertificate {
            summaryRow(title: "签名账户", value: selectedAccountCompactSummary)
        } else {
            Button {
                viewModel.openSettings(route: usesLockedCertificate ? .certificates : .account)
                dismiss()
            } label: {
                summaryRow(title: usesLockedCertificate ? "付费证书" : "Apple ID",
                           value: "去添加", showsDisclosure: true)
            }
            .buttonStyle(.plain)
        }
    }

    private var paidBundleIDResolution: Result<String, Error>? {
        guard let importedCertificate else { return nil }
        return Result {
            let installed = workingApp.replacesInstalledAppID.flatMap { id in viewModel.apps.first { $0.id == id } }
            return try importedCertificate.targetBundleID(for: installed ?? workingApp, requested: paidBundleIDDraft)
        }
    }

    private var paidBundleIDHint: String? {
        switch paidBundleIDResolution {
        case .failure(let error): return (error as? ImportFailure)?.reason ?? error.localizedDescription
        case .success(let bundleID):
            if let reason = BundleIDPolicy.validationError(for: bundleID, allowsEmoji: true) { return reason }
            return nil
        case nil: return nil
        }
    }

    @ViewBuilder
    private var bundleIDSummaryRows: some View {
        if BundleIDPolicy.isEditable(workingApp) {
            Button { isBundleIDEditorPresented = true } label: {
                bundleIDRow(title: "Bundle ID", value: displayBundleIdentifier, showsDisclosure: true)
            }
            .buttonStyle(.plain)
        } else {
            bundleIDRow(title: "Bundle ID", value: displayBundleIdentifier)
        }
        if let bundleIDValidationHint = useImportedCertificate ? paidBundleIDHint : bundleIDValidationHint {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                Text(bundleIDValidationHint)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Color.sealDanger)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 96)
            .padding(.bottom, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("appSigning.bundleIDValidationHint")
        }
        Divider().padding(.leading, 14)
    }

    private func bundleIDRow(
        title: String,
        value: String,
        showsDisclosure: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 96, alignment: .leading)
                .layoutPriority(1)

            SealBundleIDSingleLineText(value: value)
                .frame(maxWidth: .infinity, alignment: .trailing)

            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.sealTextSecondary.opacity(0.75))
            }
        }
        .frame(minHeight: 42)
        .contentShape(Rectangle())
    }
    private func summaryRow(
        title: String,
        value: String,
        monospaced: Bool = false,
        showsDisclosure: Bool = false,
        scaleToFit: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .sealBackgroundPrivacy(title == "签名账户" || title == "Apple ID")
                .font(.system(size: 13, weight: .regular, design: (monospaced || scaleToFit) ? .monospaced : .default))
                .foregroundColor(Color.sealTextSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(scaleToFit ? 0.4 : 1.0)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.sealTextSecondary.opacity(0.75))
            }
        }
        .frame(minHeight: 42)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func appIcon(size: CGFloat) -> some View {
        Group {
            if let image = viewModel.decodedIcon(for: workingApp.id) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "app.fill")
                    .resizable()
                    .scaledToFit()
                    .padding(11)
                    .foregroundStyle(Color.sealAccent)
                    .background(Color.sealSurface)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }

    private var displayBundleIdentifier: String {
        if useImportedCertificate {
            return paidBundleIDResolution.flatMap { try? $0.get() } ?? paidBundleIDDraft
                ?? workingApp.originalBundleIdentifier
        }
        return targetBundleID.isEmpty
            ? ((try? BundleIDPolicy.targetBundleIdentifier(for: workingApp)) ?? workingApp.originalBundleIdentifier)
            : targetBundleID
    }

    private var requestedBundleIDForSigning: String? {
        guard isRenewal == false else { return nil }
        return targetBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var bundleIDValidationError: String? {
        guard isRenewal == false else { return nil }
        let trimmed = targetBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason = BundleIDPolicy.validationError(for: trimmed) { return reason }
        return nil
    }

    private var bundleIDValidationHint: String? {
        bundleIDValidationError
    }

    private func resetBundleIDDraftIfNeeded() {
        // 已签名/已安装/Seal 自身（续签）保留已记录的 Bundle ID，不重新生成
        if workingApp.belongsInInstalledList || workingApp.belongsInSignedList || workingApp.isSeal || isPendingUpdate {
            guard targetBundleID.isEmpty else { return }
            targetBundleID = (try? BundleIDPolicy.targetBundleIdentifier(for: workingApp)) ?? workingApp.originalBundleIdentifier
            return
        }
        // 用户手动编辑过 Bundle ID → 保留用户编辑，不自动重新生成
        if hasUserEditedBundleID, !targetBundleID.isEmpty {
            return
        }
        // 未签名且用户未手动编辑：
        // - 有 preferredBundleIdentifier → 用已保存的
        // - 否则按当前账号生成可编辑的 Team 后缀默认值
        if prefersSavedBundleID,
           let preferred = workingApp.preferredBundleIdentifier,
           !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !workingApp.isUnsignedAfterUninstall || preferred != workingApp.mappedBundleIdentifier {
            targetBundleID = preferred
            hasUserEditedBundleID = true
        } else {
            // 传入当前选中账号的 teamID，确保 UI 显示的推荐 Bundle ID 与实际签名时一致
            if let teamID = selectedAccount?.teamID, !teamID.isEmpty {
                targetBundleID = BundleIDPolicy.recommendedBundleIdentifier(
                    for: workingApp.originalBundleIdentifier,
                    teamID: teamID
                )
            } else {
                targetBundleID = BundleIDPolicy.recommendedBundleIdentifier(
                    for: workingApp.originalBundleIdentifier
                )
            }
        }
    }

    /// 切换 Apple ID 后，全新未签且未手动改过 Bundle ID 的，用新账号 Team ID 更新默认值；
    /// 已签/已安装/Seal 自身不动，用户手动编辑的值也不动。
    private func regenerateBundleIDForAccountChange(account: AppleAccountRecord) {
        guard !isRenewal, !isPendingUpdate else { return }
        guard workingApp.belongsInInstalledList == false,
              workingApp.belongsInSignedList == false,
              workingApp.isSeal == false else { return }
        guard hasUserEditedBundleID == false else { return }
        if account.teamID.isEmpty == false {
            targetBundleID = BundleIDPolicy.recommendedBundleIdentifier(
                for: workingApp.originalBundleIdentifier,
                teamID: account.teamID
            )
        } else {
            targetBundleID = BundleIDPolicy.recommendedBundleIdentifier(
                for: workingApp.originalBundleIdentifier
            )
        }
    }

    private var workingApp: AppRecord {
        viewModel.apps.first(where: { $0.id == app.id }) ?? app
    }

    /// 抽屉对应的记录是否已不在现行列表里。`workingApp` 在记录消失时会回落到
    /// 打开抽屉时的旧快照 `app` —— 显示可以靠快照撑到抽屉关闭，但任何点击
    /// （签名 / 安装）都必须先过这一关，不许再拿已删记录的 ID 去撞 404。
    private var isWorkingRecordMissing: Bool {
        viewModel.apps.contains(where: { $0.id == app.id }) == false
    }

    private var selectedAccount: AppleAccountRecord? {
        if isRenewal, let accountID = workingApp.accountID {
            return viewModel.accounts.first { $0.id == accountID }
        }
        guard let resolvedSelectedAccountID else { return nil }
        return viewModel.verifiedAccounts.first { $0.id == resolvedSelectedAccountID }
    }

    private var selectedAccountCompactSummary: String {
        guard let selectedAccount else { return "请选择" }
        return viewModelFullEmail(for: selectedAccount)
    }

    private func viewModelFullEmail(for account: AppleAccountRecord) -> String {
        viewModel.fullEmail(for: account)
    }

    private func accountPickerTitle(_ account: AppleAccountRecord) -> String {
        viewModelFullEmail(for: account)
    }

    private var certificateSummary: String {
        guard let selectedAccount else { return "未准备" }
        let serial = try? SigningCertificateSelectionPolicy.resolvedSerialNumber(
            for: workingApp,
            account: selectedAccount,
            knownAccountIDs: Set(viewModel.accounts.map(\.id))
        )
        guard let serial, serial.isEmpty == false else { return "签名时创建" }
        return AppSigningPresentationHelpers.certificateSerialText(serial: serial)
    }

    private var statusText: String {
        if workingApp.belongsInInstalledList { return "已安装" }
        if workingApp.belongsInSignedList { return "已签名·待安装" }
        return "待签名"
    }

    private var extensionSummary: String {
        return workingApp.extensions.isEmpty ? "无" : "\(workingApp.extensions.count) 个"
    }

    private var installsExistingSignedArtifact: Bool {
        guard isPendingInstall, !requiresMemoryResign else { return false }
        let signed = SignedArtifactSnapshot.installationValidationRecord(from: workingApp)
        if let requested = paidBundleIDDraft, requested != signed.mappedBundleIdentifier { return false }
        guard hasManuallySelectedCredential else { return true }
        if let importedCertificate {
            return signed.usesImportedSigningCertificate
                && ImportedSigningCertificate.matching(signed, in: [importedCertificate]) != nil
        }
        return !signed.usesImportedSigningCertificate && signed.accountID == resolvedSelectedAccountID
    }

    private func primaryActionTitle(for presentation: AppOperationPresentation) -> String {
        if installsExistingSignedArtifact { return isInstallingSignedArtifact ? "正在安装" : "安装" }
        if usesLockedCertificate, !useImportedCertificate, !isPendingInstall {
            return "前往签名证书"
        }
        if useImportedCertificate { return isRenewal || isPendingUpdate ? "重新签名并安装" : "签名并安装" }
        if resolvedSelectedAccountID == nil { return "去添加 Apple ID" }
        if isPendingInstall { return "签名并安装" }
        if isPendingUpdate { return "签名并更新" }
        return presentation.primaryAction
    }

    private var drawerTitle: String {
        return isPendingUpdate ? "更新 \(workingApp.displayName)" : isRenewal ? "正在续签" : "签名"
    }

    private var requiresMemoryResign: Bool {
        !MemoryLimitPreference.cachedArtifactMatchesPreference(for: workingApp)
    }

    private var isPendingInstall: Bool {
        workingApp.belongsInSignedList
    }

    private var isRenewal: Bool {
        workingApp.belongsInInstalledList
    }

    private var isPendingUpdate: Bool {
        workingApp.replacesInstalledAppID != nil
    }

    private var isRunning: Bool {
        if case .running = viewModel.signingSession?.status { return true }
        return false
    }

    private var replacementTarget: AppRecord? {
        workingApp.replacesInstalledAppID.flatMap { id in viewModel.apps.first { $0.id == id } }
    }

    private var lockedTarget: AppRecord? {
        isRenewal ? workingApp : replacementTarget
    }

    private var previousSigningRecord: AppRecord? {
        if isRenewal { return workingApp }
        return isPendingUpdate ? replacementTarget ?? workingApp : nil
    }

    private var usesLockedCertificate: Bool {
        if hasManuallySelectedCredential { return false }
        return previousSigningRecord?.usesImportedSigningCertificate ?? workingApp.usesImportedSigningCertificate
    }

    private var updateSigningTeamID: String? {
        guard isPendingUpdate, let previous = previousSigningRecord else { return nil }
        if let team = previous.effectiveSigningTeamID { return team }
        return viewModel.accounts.first { $0.id == previous.accountID }?.teamID
    }

    private var selectableAccounts: [AppleAccountRecord] {
        if isRenewal || (usesLockedCertificate && !isPendingUpdate) { return [] }
        if let team = updateSigningTeamID, !team.isEmpty {
            return viewModel.verifiedAccounts.filter { $0.teamID.caseInsensitiveCompare(team) == .orderedSame }
        }
        return viewModel.verifiedAccounts
    }

    private var selectableCertificates: [ImportedSigningCertificate] {
        if isRenewal, !workingApp.usesImportedSigningCertificate,
           !workingApp.hasUnresolvedRecoveredSigningSource { return [] }
        if let team = updateSigningTeamID, !team.isEmpty {
            return importedCertificates.filter { $0.team.caseInsensitiveCompare(team) == .orderedSame }
        }
        if let previousSigningRecord, previousSigningRecord.isSeal,
           previousSigningRecord.usesImportedSigningCertificate,
           let team = previousSigningRecord.effectiveSigningTeamID, !team.isEmpty {
            return importedCertificates.filter { $0.team.caseInsensitiveCompare(team) == .orderedSame }
        }
        return importedCertificates
    }

    private func selectDefaultCredential() {
        if !loadedCredentials {
            loadedCredentials = true
            importedCertificates = (try? ImportedSigningCertificate.loadAll()) ?? []
        }
        guard !hasManuallySelectedCredential else { return }
        if let previous = previousSigningRecord {
            let certificate = previous.accountID == nil
                ? ImportedSigningCertificate.matching(previous, in: selectableCertificates)
                : nil
            selectedCertificateID = certificate?.id
            selectedAccountID = previous.usesImportedSigningCertificate ? nil : previous.accountID
        } else if !isPendingInstall, viewModel.verifiedAccounts.isEmpty {
            selectedCertificateID = importedCertificates.first?.id
            selectedAccountID = nil
        } else {
            selectedCertificateID = nil
            selectedAccountID = resolvedSelectedAccountID
        }
    }

    private var resolvedSelectedAccountID: UUID? {
        if isRenewal { return workingApp.accountID }
        guard selectedCertificateID == nil else { return nil }
        let candidates = selectableAccounts
        if let selectedAccountID, candidates.contains(where: { $0.id == selectedAccountID }) {
            return selectedAccountID
        }
        if hasManuallySelectedCredential { return nil }
        if isPendingUpdate {
            guard let previousSigningRecord, !previousSigningRecord.usesImportedSigningCertificate else { return nil }
            return candidates.first(where: { $0.id == previousSigningRecord.accountID })?.id
        }
        return candidates.first(where: { $0.id == viewModel.activeAccountID })?.id
            ?? candidates.max(by: { $0.lastVerifiedAt < $1.lastVerifiedAt })?.id
    }

    private func standardAlert(_ failure: ImportFailure) -> Alert {
        if failure.code == "SEAL-PROFILE-366" {
            return Alert(
                title: Text(failure.title),
                message: Text(failure.userMessage),
                primaryButton: .default(Text("改为独立签名")) {
                    selectedExtensionProfileStrategy = .independentProfiles
                    startSigning(completionMode: .signAndInstall)
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        return Alert(
            title: Text(failure.title),
            message: Text(failure.userMessage),
            dismissButton: .default(Text(failure.recovery)) {
                viewModel.performAlertRecovery(for: failure)
            }
        )
    }

    private static let fileSizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
}


private struct SealBundleIDSingleLineText: View {
    let value: String

    var body: some View {
        let parts = BundleIDSealHighlighter.split(value)
        HStack(spacing: 0) {
            if let prefix = parts.prefix {
                Text(prefix)
                    .foregroundColor(Color.sealTextSecondary)
                    .singleLine()
                    .truncationMode(.tail)
            }
            if let suffix = parts.suffix {
                BundleIDSealHighlighter.text(
                    suffix,
                    baseColor: Color.sealTextSecondary,
                    highlightColor: Color.sealAccent
                )
                .layoutPriority(1)
            }
        }
        .font(.system(size: 13, weight: .regular, design: .monospaced))
        .textSelection(.enabled)
    }
}

private struct HighlightedBundleIDTextField: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextField {
        let textField = UITextField(frame: .zero)
        textField.delegate = context.coordinator
        textField.borderStyle = .none
        textField.backgroundColor = .clear
        textField.autocorrectionType = .no
        textField.autocapitalizationType = .none
        textField.keyboardType = .default
        textField.returnKeyType = .done
        textField.clearButtonMode = .whileEditing
        textField.font = BundleIDSealHighlighter.uiFont
        textField.tintColor = UIColor(Color.sealAccent)
        textField.defaultTextAttributes = BundleIDSealHighlighter.defaultTypingAttributes
        textField.typingAttributes = BundleIDSealHighlighter.defaultTypingAttributes
        textField.attributedPlaceholder = NSAttributedString(
            string: "Bundle ID",
            attributes: [
                .font: BundleIDSealHighlighter.uiFont,
                .foregroundColor: UIColor.placeholderText
            ]
        )
        textField.addTarget(
            context.coordinator,
            action: #selector(Coordinator.textDidChange(_:)),
            for: .editingChanged
        )
        return textField
    }

    func updateUIView(_ textField: UITextField, context: Context) {
        context.coordinator.parent = self
        guard textField.markedTextRange == nil else { return }
        if textField.text != text {
            context.coordinator.setHighlightedText(text, on: textField)
        } else {
            context.coordinator.refreshHighlight(on: textField)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: HighlightedBundleIDTextField

        init(parent: HighlightedBundleIDTextField) {
            self.parent = parent
        }

        @objc func textDidChange(_ textField: UITextField) {
            guard textField.markedTextRange == nil else { return }
            parent.text = textField.text ?? ""
            refreshHighlight(on: textField)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        func setHighlightedText(_ value: String, on textField: UITextField) {
            let selectedRange = textField.selectedTextRange
            textField.attributedText = BundleIDSealHighlighter.attributedString(value)
            textField.typingAttributes = BundleIDSealHighlighter.defaultTypingAttributes
            if let selectedRange {
                textField.selectedTextRange = selectedRange
            }
        }

        func refreshHighlight(on textField: UITextField) {
            setHighlightedText(textField.text ?? "", on: textField)
        }
    }
}

private enum BundleIDSealHighlighter {
    static let marker = ".seal"
    static let uiFont = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
    nonisolated(unsafe) static let defaultTypingAttributes: [NSAttributedString.Key: Any] = [
        .font: uiFont,
        .foregroundColor: UIColor.secondaryLabel
    ]

    /// 把 Bundle ID 拆成「.seal 之前」与「.seal 及之后（含 TeamID）」两段，
    /// 用于签名页单行显示：前缀可省略、后缀（.seal+TeamID）完整显示。
    /// 无 .seal 时整串作为 prefix 返回，suffix 为 nil。
    static func split(_ value: String) -> (prefix: String?, suffix: String?) {
        guard let range = value.range(of: marker, options: [.caseInsensitive]) else {
            return (value.isEmpty ? nil : value, nil)
        }
        let prefix = String(value[..<range.lowerBound])
        let suffix = String(value[range.lowerBound...])
        return (prefix.isEmpty ? nil : prefix, suffix)
    }

    static func text(
        _ value: String,
        baseColor: Color,
        highlightColor: Color
    ) -> Text {
        guard let range = value.range(of: marker, options: [.caseInsensitive]) else {
            return Text(value).foregroundColor(baseColor)
        }
        let before = String(value[..<range.lowerBound])
        let highlighted = String(value[range])
        let after = String(value[range.upperBound...])
        return Text(before).foregroundColor(baseColor)
            + Text(highlighted).foregroundColor(highlightColor)
            + Text(after).foregroundColor(baseColor)
    }

    static func attributedString(_ value: String) -> NSAttributedString {
        let attributed = NSMutableAttributedString(
            string: value,
            attributes: defaultTypingAttributes
        )
        let range = (value as NSString).range(of: marker, options: [.caseInsensitive])
        if range.location != NSNotFound {
            attributed.addAttributes(
                [
                    .font: uiFont,
                    .foregroundColor: UIColor(Color.sealAccent)
                ],
                range: range
            )
        }
        return attributed
    }
}
struct AppIconSelectionSheet: View {
    enum Action {
        case photos
        case files
        case original
    }

    let onSelect: (Action) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SealDrawer(title: "修改 App 图标", heightTier: .compact) {
            Text("选择新图标用于签名；选原图可清除草稿更改。")
                .font(.subheadline)
                .foregroundColor(Color.sealTextSecondary)
                .singleLine()
                .padding(.bottom, 10)
        } footer: {
            VStack(spacing: 10) {
                Button("从照片选择") { onSelect(.photos) }
                    .sealPrimaryAction(cornerRadius: 14)
                Button("从文件选择") { onSelect(.files) }
                    .sealOutlineAction(cornerRadius: 14)
                Button("使用原图") { onSelect(.original) }
                    .sealOutlineAction(cornerRadius: 14)
                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .foregroundColor(Color.sealTextSecondary)
                    .frame(maxWidth: .infinity, minHeight: 42)
            }
        }
    }
}

private struct BundleIDEditorSheet: View {
    let initialValue: String
    let allowsEmoji: Bool
    let onSave: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var isSaving = false

    init(initialValue: String, allowsEmoji: Bool, onSave: @escaping (String) async -> Bool) {
        self.initialValue = initialValue
        self.allowsEmoji = allowsEmoji
        self.onSave = onSave
        _draft = State(initialValue: initialValue)
    }

    var body: some View {
        SealDrawer(title: "修改应用 ID", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 10) {
                HighlightedBundleIDTextField(text: $draft)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 48)
                    .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                if let error = validationError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Color.sealDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 12)
        } footer: {
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .sealOutlineAction(cornerRadius: 12)
                Button {
                    isSaving = true
                    Task { @MainActor in
                        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        let saved = await onSave(value)
                        isSaving = false
                        if saved { dismiss() }
                    }
                } label: {
                    if isSaving { ProgressView().frame(maxWidth: .infinity) }
                    else { Text("保存") }
                }
                .sealPrimaryAction(cornerRadius: 12)
                .disabled(validationError != nil || isSaving)
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private var validationError: String? {
        BundleIDPolicy.validationError(for: draft, allowsEmoji: allowsEmoji)
    }
}

struct AppNameEditorSheet: View {
    let initialValue: String
    let onSave: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var isSaving = false

    init(initialValue: String, onSave: @escaping (String) async -> Bool) {
        self.initialValue = initialValue
        self.onSave = onSave
        _draft = State(initialValue: initialValue)
    }

    var body: some View {
        SealDrawer(title: "修改 App 名称", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("App 名称", text: $draft)
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 48)
                    .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                if trimmed.isEmpty {
                    Text("App 名称不能为空")
                        .font(.caption)
                        .foregroundStyle(Color.sealDanger)
                        .singleLine()
                }
            }
            .padding(.bottom, 12)
        } footer: {
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .sealOutlineAction(cornerRadius: 12)
                Button {
                    isSaving = true
                    Task { @MainActor in
                        let saved = await onSave(trimmed)
                        isSaving = false
                        if saved { dismiss() }
                    }
                } label: {
                    if isSaving { ProgressView().frame(maxWidth: .infinity) }
                    else { Text("保存") }
                }
                .sealPrimaryAction(cornerRadius: 12)
                .disabled(trimmed.isEmpty || isSaving)
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private var trimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct IPAPluginManagerSheet: View {
    let app: AppRecord
    @ObservedObject var viewModel: AppsViewModel
    @Binding var paths: [String]?
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var busy = false
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var oldDraft = false
    @State private var changed = false
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var expandedComponents = Set<String>()
    @State private var libraries: [IPAPluginLibrary] = []
    @State private var plan = IPAPluginPlan()
    @State private var staged: [UUID: URL] = [:]
    @State private var failure: ImportFailure?
    @State private var pluginExport: IPAPluginEdit.Export?
    @State private var replacement: Replacement?

    private struct Replacement {
        let urls: [URL]
        let libraries: [IPAPluginLibrary]
        let additions: [IPAPluginPlan.Addition]
    }

    private struct PluginActionButtonStyle: ButtonStyle {
        @Environment(\.isEnabled) private var isEnabled
        let prominent: Bool
        let destructive: Bool

        func makeBody(configuration: Configuration) -> some View {
            let foreground = destructive ? Color.red : prominent ? Color.sealAccent : Color.primary
            let fill = destructive
                ? Color.red.opacity(0.09)
                : prominent ? Color.sealAccent.opacity(0.12) : Color.sealSurface.opacity(0.52)
            let stroke = destructive
                ? Color.red.opacity(0.17)
                : prominent ? Color.sealAccent.opacity(0.22) : Color.sealHairline.opacity(0.7)

            configuration.label
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(foreground.opacity(isEnabled ? 1 : 0.42))
                .background(fill, in: Capsule())
                .overlay { Capsule().stroke(stroke, lineWidth: 0.7) }
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .opacity(configuration.isPressed ? 0.82 : 1)
                .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
        }
    }

    var body: some View {
        SealDrawer(title: selecting ? nil : "管理插件", closeTitle: "添加",
                   closeButtonHeight: 44, onClose: canEdit && !selecting ? { importing = true } : nil,
                   heightTier: .expanded,
                   fixedHeader: selecting ? AnyView(pluginSelectionHeader) : nil,
                   headerAccessory: busy || (!loaded && !loadFailed)
                    ? AnyView(ProgressView().controlSize(.small).accessibilityLabel("正在处理插件"))
                    : nil) {
            if loaded {
                if oldDraft {
                    Button("保存旧草稿并继续") { migrateDraft() }
                        .disabled(busy)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        if !selecting {
                            Text("保存后，分享的 IPA 会包含这些插件改动")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }
                        pluginList
                    }
                }
            } else if !busy {
                Button("重新读取") { load() }
            }
        } footer: {
            HStack(spacing: 10) {
                if selecting {
                    pluginActionButton(title: "提取", action: extractSelection)
                        .disabled(!canEdit || !hasSelection)
                    pluginActionButton(title: "移除", destructive: true, action: markSelectionForRemoval)
                        .disabled(!canEdit || !hasSelection)
                } else {
                    pluginActionButton(title: "选择") {
                        selection.removeAll()
                        selecting = true
                    }
                    .disabled(!canEdit || selectablePluginIDs.isEmpty)

                    pluginActionButton(title: "保存", prominent: true, action: save)
                        .disabled(busy || (!changed && !oldDraft))
                }
            }
        }
        .interactiveDismissDisabled(busy || changed || replacement != nil)
        .sensoryFeedback(.selection, trigger: selection)
        .onAppear { if !loaded { load() } }
        .onDisappear {
            for url in staged.values { SealPickedFileCopy.discard(at: url) }
            for url in replacement?.urls ?? [] { SealPickedFileCopy.discard(at: url) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [
            UTType(filenameExtension: "deb", conformingTo: .data) ?? .data,
            UTType(filenameExtension: "dylib", conformingTo: .data) ?? .data,
            UTType(filenameExtension: "framework", conformingTo: .package) ?? .package,
            UTType(filenameExtension: "bundle", conformingTo: .package) ?? .package,
            .zip, .data, .folder
        ],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty: inspect(urls)
            case .success: break
            case .failure(let error): show(error, operation: "添加")
            }
        }
        .sheet(item: $pluginExport) { exported in ShareSheet(activityItems: [exported.url]) }
        .alert("替换同名插件？", isPresented: Binding(
            get: { replacement != nil },
            set: { if !$0 { cancelReplacement() } }
        ), presenting: replacement) { pending in
            Button("替换", role: .destructive) {
                replacement = nil
                plan.removals.formUnion(pending.libraries.map(\.path))
                for addition in pending.additions { removeAddition(addition.id) }
                enqueue(pending.urls)
            }
            Button("取消", role: .cancel) { cancelReplacement() }
        } message: { pending in
            Text(Set(pending.libraries.map(\.name) + pending.additions.map(\.name)).sorted().joined(separator: "、"))
        }
        .alert(item: $failure) { failure in
            Alert(title: Text(failure.title), message: Text(failure.userMessage), dismissButton: .default(Text("知道了")))
        }
    }

    private var canEdit: Bool { loaded && !busy && !oldDraft }
    private var selectablePluginIDs: Set<String> {
        Set(
            libraries.filter { !plan.removals.contains($0.path) }.map(\.id)
                + plan.additions.map { $0.id.uuidString }
        )
    }
    private var allPluginsSelected: Bool {
        !selectablePluginIDs.isEmpty && selectablePluginIDs.isSubset(of: selection)
    }

    private var pluginSelectionHeader: some View {
        HStack(spacing: 12) {
            Button(allPluginsSelected ? "取消全选" : "全选", action: toggleSelectAll)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.sealAccent)
                .accessibilityLabel(allPluginsSelected ? "取消全选" : "全选")
            Spacer(minLength: 4)
            Text("已选 \(selection.intersection(selectablePluginIDs).count) 项")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("完成") {
                selecting = false
                selection.removeAll()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.sealAccent)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 4)
        .disabled(busy)
    }

    private func toggleSelectAll() {
        if allPluginsSelected {
            selection.subtract(selectablePluginIDs)
        } else {
            selection.formUnion(selectablePluginIDs)
        }
    }

    @ViewBuilder
    private func pluginActionButton(
        title: String,
        prominent: Bool = false,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .frame(maxWidth: .infinity, minHeight: 42)
                .contentShape(Capsule())
        }
        .buttonStyle(PluginActionButtonStyle(prominent: prominent, destructive: destructive))
    }

    private var hasSelection: Bool { !selection.isDisjoint(with: selectablePluginIDs) }

    private var pluginList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if libraries.isEmpty && plan.additions.isEmpty {
                Text("暂无插件").foregroundStyle(.secondary).padding(.vertical, 12)
            }
            ForEach(libraries) { library in
                let removed = plan.removals.contains(library.path)
                let selected = selecting && selection.contains(library.id)
                if selecting && !removed {
                    Button {
                        togglePluginSelection(library.id)
                    } label: {
                        pluginRowSurface(selected: selected) {
                            HStack(spacing: 12) {
                                selectionMark(selected)
                                pluginLibraryDetails(library, removed: false)
                                Spacer(minLength: 8)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("\(library.name)，\(selected ? "已选中" : "未选中")")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                } else {
                    pluginRowSurface(selected: false, removed: removed) {
                        HStack(spacing: 12) {
                            pluginLibraryDetails(library, removed: removed)
                            Spacer(minLength: 8)
                            if removed {
                                Button("撤销") {
                                    plan.removals.remove(library.path)
                                    changed = true
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.sealAccent)
                                .accessibilityLabel("撤销移除 \(library.name)")
                            }
                            if !library.components.isEmpty {
                                Button {
                                    if !expandedComponents.insert(library.id).inserted {
                                        expandedComponents.remove(library.id)
                                    }
                                } label: {
                                    Image(systemName: expandedComponents.contains(library.id) ? "chevron.down" : "chevron.right")
                                }
                                .accessibilityLabel("组件")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .contextMenu {
                        if canEdit && !selecting && !removed {
                            Button("提取") { extractPlugins(paths: [library.path], additions: []) }
                        }
                    }
                }
                if expandedComponents.contains(library.id) {
                    ForEach(library.components, id: \.self) { path in
                        Text((path as NSString).lastPathComponent)
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            ForEach(plan.additions) { addition in
                let selected = selecting && selection.contains(addition.id.uuidString)
                if selecting {
                    Button {
                        togglePluginSelection(addition.id.uuidString)
                    } label: {
                        pluginRowSurface(selected: selected) {
                            HStack(spacing: 12) {
                                selectionMark(selected)
                                pluginAdditionTitle(addition)
                                Spacer(minLength: 8)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("\(addition.name)，\(selected ? "已选中" : "未选中")")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                } else {
                    pluginRowSurface(selected: false) {
                        HStack(spacing: 12) {
                            pluginAdditionTitle(addition)
                            Spacer(minLength: 8)
                            Button("撤销") {
                                removeAddition(addition.id)
                                changed = true
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.sealAccent)
                            .disabled(busy)
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .contextMenu {
                        if canEdit {
                            Button("提取") { extractPlugins(paths: [], additions: [addition]) }
                        }
                    }
                }
            }
        }
        .padding(14)
        .sealContentCard(.compact)
    }

    private func pluginLibraryDetails(_ library: IPAPluginLibrary, removed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(library.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .strikethrough(removed, color: Color.red.opacity(0.72))
                .foregroundStyle(removed ? Color.red.opacity(0.78) : Color.primary)
            Text(library.path)
                .font(.caption)
                .foregroundStyle(removed ? Color.red.opacity(0.58) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func pluginAdditionTitle(_ addition: IPAPluginPlan.Addition) -> some View {
        HStack(spacing: 4) {
            Text(addition.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("· 待注入")
                .font(.caption)
                .foregroundStyle(Color.sealAccent)
                .fixedSize()
        }
    }

    private func selectionMark(_ selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selected ? Color.sealAccent : Color.secondary)
            .frame(width: 28, height: 44)
            .accessibilityHidden(true)
    }

    private func pluginRowSurface<Content: View>(
        selected: Bool,
        removed: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Color.sealAccent.opacity(0.075) : removed ? Color.red.opacity(0.055) : .clear,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(selected ? Color.sealAccent.opacity(0.20) : .clear, lineWidth: 0.8)
            }
            .animation(.snappy(duration: 0.18), value: selected)
            .animation(.snappy(duration: 0.18), value: removed)
    }

    private func togglePluginSelection(_ id: String) {
        guard !busy else { return }
        if !selection.insert(id).inserted { selection.remove(id) }
    }

    private func markSelectionForRemoval() {
        let additions = plan.additions.filter { selection.contains($0.id.uuidString) }
        for addition in additions { removeAddition(addition.id) }
        plan.removals.formUnion(libraries.filter { selection.contains($0.id) }.map(\.path))
        selection.removeAll()
        selecting = false
        changed = true
    }

    private func removeAddition(_ id: UUID) {
        plan.additions.removeAll { $0.id == id }
        selection.remove(id.uuidString)
        if let url = staged.removeValue(forKey: id) { SealPickedFileCopy.discard(at: url) }
    }

    private func inspect(_ urls: [URL]) {
        busy = true
        Task {
            defer { busy = false }
            var prepared: [URL] = []
            do {
                prepared = try await viewModel.preparePluginImports(urls, for: app)
                var filenames = Set<String>()
                for url in prepared {
                    let name = url.lastPathComponent
                    guard filenames.insert(name.lowercased()).inserted else {
                        throw IPAPluginEdit.failure("本次选中了两个同名插件「\(name)」，请只选要用的版本。")
                    }
                }
                let conflicts = libraries.filter { filenames.contains($0.name.lowercased()) }
                let pendingConflicts = plan.additions.filter { filenames.contains($0.name.lowercased()) }
                if conflicts.isEmpty && pendingConflicts.isEmpty { enqueue(prepared) }
                else {
                    replacement = Replacement(urls: prepared, libraries: conflicts, additions: pendingConflicts)
                }
            } catch {
                for url in prepared { SealPickedFileCopy.discard(at: url) }
                show(error, operation: "添加")
            }
        }
    }

    private func enqueue(_ urls: [URL]) {
        for url in urls {
            let item = IPAPluginPlan.Addition(id: UUID(), name: url.lastPathComponent)
            plan.additions.append(item)
            staged[item.id] = url
        }
        changed = true
    }

    private func cancelReplacement() {
        for url in replacement?.urls ?? [] { SealPickedFileCopy.discard(at: url) }
        replacement = nil
    }

    private func load() {
        guard !busy else { return }
        busy = true
        loadFailed = false
        Task {
            defer { busy = false }
            do {
                let draft = try await viewModel.pluginPlan(for: app)
                libraries = draft.libraries
                plan = draft.plan
                oldDraft = draft.oldDraft
                paths = draft.libraries.filter { !draft.plan.removals.contains($0.path) }.map(\.path)
                    + draft.plan.additions.map(\.name)
                loaded = true
            } catch {
                loadFailed = true
                show(error)
            }
        }
    }

    private func migrateDraft() {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await viewModel.savePluginDraft(for: app)
                busy = false
                load()
            } catch { busy = false; show(error) }
        }
    }

    private func save() {
        guard !busy else { return }
        if oldDraft { migrateDraft(); return }
        guard changed else { dismiss(); return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await viewModel.savePluginPlan(for: app, plan: plan, additions: staged)
                paths = libraries.filter { !plan.removals.contains($0.path) }.map(\.path)
                    + plan.additions.map(\.name)
                changed = false
                dismiss()
            } catch { show(error) }
        }
    }

    private func extractSelection() {
        let chosenPaths = libraries.filter { item in
            !plan.removals.contains(item.path) && selection.contains(item.id)
        }.map(\.path)
        let chosenAdditions = plan.additions.filter { selection.contains($0.id.uuidString) }
        extractPlugins(paths: chosenPaths, additions: chosenAdditions)
    }

    private func extractPlugins(paths: [String], additions: [IPAPluginPlan.Addition]) {
        guard canEdit, pluginExport == nil, !paths.isEmpty || !additions.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                pluginExport = try await viewModel.exportPlugins(
                    for: app, paths: paths, additions: additions, staged: staged
                )
            } catch { show(error, operation: "提取") }
        }
    }

    private func show(_ error: Error, operation: String? = nil) {
        let problem = (error as? ImportFailure) ?? IPAPluginEdit.failure(error.localizedDescription)
        failure = problem
        if let operation {
            Task { await viewModel.logPluginFailure(operation: operation, failure: problem) }
        }
    }
}
