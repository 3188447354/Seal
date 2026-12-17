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
    @State private var certificateChecks: [String: PaidCertificateCheck] = [:]
    @State private var checkingCertificates = false
    @State private var selectedCertificateID: String?
    private var paidBundleIDDraft: String? {
        BundleIDPolicy.isEditable(workingApp) ? workingApp.certificateBundleIDDraft : nil
    }
    private var importedCertificate: ImportedSigningCertificate? {
        guard let selectedCertificateID else { return nil }
        return selectableCertificates.first { $0.id == selectedCertificateID }
    }
    private var useImportedCertificate: Bool { importedCertificate != nil }
    @State private var selectedAccountID: UUID?
    @State private var hasManuallySelectedCredential = false
    @State private var targetBundleID = ""
    @State private var hasUserEditedBundleID = false
    private struct BundleIDEdit: Identifiable {
        let id = UUID()
        let record: AppRecord
        let initialValue: String
        let certificateID: String?
    }
    @State private var bundleIDEdit: BundleIDEdit?
    @State private var hasOpenedSigningEditor = false
    private struct GroupScope: Identifiable, Equatable {
        let appID: UUID
        let source: String
        let importedAt: Date
        let certificateID: String
        let bundleID: String
        var id: UUID { appID }
    }
    @State private var groupEditor: GroupScope?
    @State private var groupDraft: (scope: GroupScope, choices: CertificateAppGroups.Choices)?
    private var groupScope: GroupScope? {
        let record = workingApp
        guard canCustomizePackage, !record.isSeal, !record.isStandaloneSealCopy,
              let certificateID = selectedCertificateID,
              let bundleID = paidBundleIDResolution.flatMap({ try? $0.get() }) else { return nil }
        return GroupScope(appID: record.id, source: record.ipaRelativePath, importedAt: record.importedAt,
                          certificateID: certificateID, bundleID: bundleID)
    }

    private var previousGroups: CertificateAppGroups.Choices {
        guard let scope = groupScope, !isNewImport else { return [:] }
        return ImportedSigningCertificate.savedAppGroups(for: workingApp, package: scope.certificateID,
                                                          bundleID: scope.bundleID)
    }

    private var selectedGroups: CertificateAppGroups.Choices {
        guard let groupDraft, groupDraft.scope == groupScope else { return previousGroups }
        return groupDraft.choices
    }
    @State private var loadedCredentials = false
    @State private var certificateReadFailed = false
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
    @State private var showsPublicInstallConsent = false
    @State private var distributionAction: String?
    @State private var distributionInstallSubmitted = false
    @State private var distributionUploadFinished = false

    @State private var selectedExtensionProfileStrategy: AppExtensionProfileStrategy?

    @State private var showsPluginManager = false
    @State private var teamChange: TeamChange?
    private struct TeamChange: Identifiable {
        let id: String
        let originalTeam: String?
    }

    private var pluginSourceKey: String {
        let record = workingApp
        return [record.id.uuidString, record.ipaRelativePath, record.signedIPARelativePath ?? "",
                record.signedIPASHA256 ?? "", String(record.importedAt.timeIntervalSince1970),
                String(record.canManageSigningPlugins), String(record.belongsInSignedList)].joined(separator: "|")
    }
    @State private var pluginPaths: [String]?
    @State private var pluginPathsLoadFailed = false
    @State private var memoryLimitMode: MemoryLimitPreference.Mode = .automatic

    var body: some View {
        Group {
            if let session = viewModel.signingSession, session.app.id == app.id, let review = session.groupReview {
                CertificateGroupReview(review: review, cancel: { viewModel.cancelSigning() }) { choices in
                    viewModel.acceptGroups(choices, sessionID: session.id)
                }
                .id(session.id)
            } else if viewModel.signingSession?.app.id == app.id {
                SigningProgressView(
                    viewModel: viewModel, settingsViewModel: settingsViewModel,
                    onFinish: onFinish, appliesFixedHeight: false,
                    onEditConfiguration: {
                        guard let session = viewModel.signingSession, session.app.id == app.id,
                              case .failed = session.status else { return }
                        hasEnteredSigningProgress = false
                        viewModel.signingSession = nil
                    }
                )
            } else if SignedArtifactSnapshot.shouldWaitForSubmittedOTA(workingApp) {
                ProgressView("正在核对安装状态")
                    .task { viewModel.resumeSubmittedOTA(for: workingApp) }
            } else if let distributionAction {
                distributionUpdateDrawer(action: distributionAction)
            } else {
                configuration
            }
        }
        .sealFixedDrawerHeight(
            currentDrawerTier,
            animatesChanges: !reduceMotion,
            scrollsContent: !isShowingSigningProgress || isReviewingGroups
        )
        .onChange(of: viewModel.signingSession?.app.id, initial: true) { _, sessionAppID in
            if sessionAppID == app.id {
                hasEnteredSigningProgress = true
            } else if sessionAppID == nil && workingApp.signedArtifactStatus == .available {
                hasEnteredSigningProgress = false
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
            if !loadedCredentials {
                let credentials = await Task.detached(priority: .userInitiated) {
                    try? ImportedSigningCertificate.loadAll()
                }.value
                guard !Task.isCancelled else { return }
                certificateReadFailed = credentials == nil
                importedCertificates = credentials ?? []
                loadedCredentials = true
            }
            selectDefaultCredential()
            await viewModel.refreshActiveAccountSelection()
            selectDefaultCredential()
            resetBundleIDDraftIfNeeded()
            if !selectableCertificates.isEmpty && !installsExistingSignedArtifact {
                await checkCertificates()
            }
            guard !Task.isCancelled else { return }
            // Never start an automatic source request with a newly picked identity.
            guard !hasManuallySelectedCredential else {
                _ = viewModel.consumeSourceInstallRequest(for: app.id)
                return
            }
            guard !SignedArtifactSnapshot.shouldWaitForSubmittedOTA(workingApp) else {
                _ = viewModel.consumeSourceInstallRequest(for: app.id)
                return
            }
            await startRequestedSourceInstallation()
        }
        .onChange(of: installsExistingSignedArtifact) { wasCached, reuse in
            guard wasCached, !reuse, loadedCredentials, !selectableCertificates.isEmpty,
                  !isShowingSigningProgress, !checkingCertificates else { return }
            Task { await checkCertificates() }
        }
        .onChange(of: selectedCertificateID) { _, id in
            guard hasManuallySelectedCredential, let id, !installsExistingSignedArtifact,
                  certificateChecks[id] == nil, !checkingCertificates else { return }
            Task { await checkCertificates() }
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
            if let edit = bundleIDEdit, isWorkingRecordMissing || !BundleIDPolicy.isEditable(workingApp)
                || edit.record.ipaRelativePath != workingApp.ipaRelativePath {
                bundleIDEdit = nil
            }
            if isWorkingRecordMissing {
                dismiss()
            } else if isPendingUpdate {
                selectDefaultCredential()
            }
        }
        .onChange(of: groupScope) { _, scope in
            if groupDraft?.scope != scope { groupDraft = nil }
            if groupEditor != scope { groupEditor = nil }
        }
        .sheet(item: $groupEditor) { scope in
            if scope == groupScope, let certificate = importedCertificate {
                CertificateGroupEditor(
                    app: workingApp, identity: certificate, bundleID: scope.bundleID,
                    viewModel: viewModel, initial: selectedGroups
                ) { choices in
                    guard scope == groupScope else { return }
                    groupDraft = (scope, choices)
                }
            }
        }
        .sheet(item: $bundleIDEdit) { edit in
            if BundleIDPolicy.isEditable(workingApp) {
                BundleIDEditorSheet(
                    app: edit.record,
                    initialValue: edit.initialValue,
                    certificateID: edit.certificateID,
                    checks: $certificateChecks,
                    checking: $checkingCertificates
                ) { value in
                    let forCertificate = edit.certificateID != nil
                    let saved = await viewModel.updatePreferredBundleIdentifier(
                        for: edit.record, value: value, forCertificate: forCertificate
                    )
                    if saved && !forCertificate {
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
        .task(id: pluginSourceKey) {
            let target = workingApp
            let key = pluginSourceKey
            pluginPaths = nil
            pluginPathsLoadFailed = false
            do {
                let paths: [String]
                if target.canManageSigningPlugins {
                    let items = try await viewModel.pluginPlan(for: target)
                    paths = items.libraries.filter { !items.plan.removals.contains($0.path) }.map(\.path)
                        + items.plan.additions.map(\.name)
                } else if target.belongsInSignedList {
                    paths = try await viewModel.signedPluginPaths(for: target)
                } else if target.belongsInUnsignedList {
                    guard !target.ipaRelativePath.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                    let items = try await viewModel.pluginPlan(for: target)
                    paths = items.libraries.map(\.path)
                } else { return }
                guard key == pluginSourceKey else { return }
                pluginPaths = paths
            } catch {
                guard key == pluginSourceKey else { return }
                pluginPathsLoadFailed = true
            }
        }
        .sheet(isPresented: $showsPluginManager) {
            if workingApp.canManageSigningPlugins {
                IPAPluginManagerSheet(app: workingApp, targetBundleIdentifier: displayBundleIdentifier,
                                      viewModel: viewModel, paths: $pluginPaths)
            } else {
                NavigationStack {
                    List(pluginPaths ?? [], id: \.self) { path in
                        Text(IPAPluginEdit.displayName(path))
                    }
                    .navigationTitle("插件")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showsPluginManager = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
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
            Task {
                do {
                    let url = try result.get()
                    let data = try await Task.detached(priority: .userInitiated) {
                        let copies = try SealPickedFileCopy.stageCopies([url])
                        defer { copies.forEach { SealPickedFileCopy.discard(at: $0) } }
                        guard let local = copies.first else { throw CocoaError(.fileReadNoSuchFile) }
                        return try Data(contentsOf: local)
                    }.value
                    _ = await viewModel.updatePreferredIcon(for: workingApp, data: data)
                } catch {
                    if (error as NSError).code == NSUserCancelledError { return }
                    await viewModel.reportIconFileImportFailure(error)
                }
            }
        }
        .alert(item: $viewModel.alertFailure) { failure in
            standardAlert(failure)
        }
        .alert(item: $teamChange) { change in
            Alert(title: Text("更换签名团队？"),
                  message: Text("新证书可能无法覆盖安装。请先备份应用数据。"),
                  primaryButton: .cancel(Text("返回选择")),
                  secondaryButton: .default(Text("继续签名")) {
                      guard importedCertificate?.id == change.id,
                            workingApp.effectiveSigningTeamID == change.originalTeam else { return }
                      startSigning(completionMode: .signAndInstall, confirmedTeamChange: true)
                  })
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
    private var isReviewingGroups: Bool {
        viewModel.signingSession?.app.id == app.id && viewModel.signingSession?.groupReview != nil
    }

    private var currentDrawerTier: SealDrawerHeightTier {
        if isReviewingGroups { return .standard }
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
            SealAdaptivePair(spacing: 14, minimum: 278) {
                appIdentity(presentation: presentation)
            } secondary: {
                operationSummaryCard
            }
            .padding(.bottom, 12)
        } footer: {
            VStack(spacing: 10) {
                Button {
                    if footerStatus == .unknown {
                        Task { await checkCertificates() }
                    } else if installsExistingSignedArtifact {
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
                .disabled(primaryDisabled)
                .grayscale(primaryDisabled ? 1 : 0)

                if installsExistingSignedArtifact, workingApp.signedArtifactUsesImportedCertificate,
                   workingApp.signedArtifactStatus != .awaitingVerification {
                    Button("公网安装") { showsPublicInstallConsent = true }
                        .sealOutlineAction(cornerRadius: 14)
                        .disabled(isInstallingSignedArtifact || isWorkingRecordMissing)
                        .sealPublicInstallConsent(isPresented: $showsPublicInstallConsent) {
                            installSignedArtifact(usePublicOTA: true)
                        }
                }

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

    private func startSigning(completionMode: SigningCompletionMode, confirmedTeamChange: Bool = false) {
        // 点击瞬间再校验一次记录仍在：靠旧快照回落放行正是连点 404 的入口。
        guard isWorkingRecordMissing == false else {
            dismiss()
            return
        }
        guard !primaryDisabled, footerStatus == nil else { return }
        if useImportedCertificate, let importedCertificate {
            if !confirmedTeamChange, workingApp.requiresTeamChangeConfirmation(to: importedCertificate.team) {
                teamChange = TeamChange(id: importedCertificate.id, originalTeam: workingApp.effectiveSigningTeamID)
                return
            }
            viewModel.startSigningWithImportedCertificate(
                workingApp, identity: importedCertificate,
                displayName: importedCertificate.displayName(in: importedCertificates),
                requestedBundleID: paidBundleIDDraft, appGroupChoices: selectedGroups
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
                    requiresFullReinstall: isPendingInstall && !installsExistingSignedArtifact
                )
            }
        } else {
            viewModel.openSettings(route: accountRoute)
            dismiss()
        }
    }

    private func startRequestedSourceInstallation() async {
        guard viewModel.consumeSourceInstallRequest(for: app.id) else { return }
        if let action = await viewModel.distributionUpdateAction(for: app) {
            distributionAction = action
            return
        }
        guard !Task.isCancelled, !isWorkingRecordMissing, !isRunning, !isInstallingSignedArtifact,
              !hasManuallySelectedCredential, !hasOpenedSigningEditor,
              groupEditor == nil, groupDraft == nil else { return }
        if installsExistingSignedArtifact {
            installSignedArtifact()
            return
        }
        let validSelection = useImportedCertificate ? paidBundleIDHint == nil
            : (resolvedSelectedAccountID != nil && !usesLockedCertificate && bundleIDValidationError == nil)
        if validSelection { startSigning(completionMode: .signAndInstall) }
    }

    private func installSignedArtifact(usePublicOTA: Bool = false) {
        guard !isInstallingSignedArtifact else { return }
        guard isWorkingRecordMissing == false else {
            dismiss()
            return
        }
        let artifact = workingApp
        isInstallingSignedArtifact = true
        Task {
            defer { isInstallingSignedArtifact = false }
            // The shared progress/result drawer owns completion and dismissal.
            _ = await viewModel.installSignedArtifact(artifact, usePublicOTA: usePublicOTA)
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

            if !isRenewal && canCustomizePackage {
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

            if let scope = groupScope {
                Button {
                    hasOpenedSigningEditor = true
                    groupEditor = scope
                } label: {
                    summaryRow(title: "App Group", value: groupSummary, monospaced: !selectedGroups.isEmpty,
                               showsDisclosure: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("signing.appGroups")
                Divider().padding(.leading, 14)
            }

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
            if workingApp.canManageSigningPlugins || isPendingInstall || workingApp.belongsInUnsignedList {
                let canOpen = workingApp.canManageSigningPlugins || pluginPaths?.isEmpty == false
                Divider().padding(.leading, 14)
                Button {
                    showsPluginManager = true
                } label: {
                    summaryRow(
                        title: "插件",
                        value: pluginPaths.map { "\($0.count) 个" }
                            ?? (pluginPathsLoadFailed ? "读取失败" : "读取中…"),
                        showsDisclosure: canOpen
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canOpen)
            }
        }
        .padding(.horizontal, 14)
        .sealContentCard(.compact)
    }

    @ViewBuilder
    private var signingCredentialRow: some View {
        // 直接安装时展示包内已有的签名身份，不把默认账号误报为本次签名人。
        let signed = installsExistingSignedArtifact && !hasManuallySelectedCredential
            ? SignedArtifactSnapshot.installationValidationRecord(from: workingApp) : nil
        let displayAccountID = signed == nil ? resolvedSelectedAccountID : signed?.accountID
        let displayCertificate: ImportedSigningCertificate? = if let signed {
            signed.usesImportedSigningCertificate
                ? ImportedSigningCertificate.matching(signed, in: selectableCertificates) : nil
        } else { importedCertificate }
        if loadedCredentials && selectableAccounts.isEmpty && (certificateReadFailed || (importedCertificates.isEmpty && ImportedSigningCertificate.previouslyHadCertificates)) {
            Button {
                viewModel.openSettings(route: .certificates)
                dismiss()
            } label: {
                summaryRow(title: "证书暂不可读", value: "检查证书", showsDisclosure: true)
            }
            .buttonStyle(.plain)
        }
        if !loadedCredentials {
            summaryRow(title: "签名身份", value: "读取中…")
        } else if !selectableCertificates.isEmpty || !selectableAccounts.isEmpty {
            Menu {
                ForEach(selectableAccounts) { account in
                    Button {
                        let credentialChanged = useImportedCertificate || selectedAccountID != account.id
                        hasManuallySelectedCredential = true
                        selectedCertificateID = nil
                        selectedAccountID = account.id
                        if credentialChanged && !isPendingUpdate && BundleIDPolicy.isEditable(workingApp) {
                            regenerateBundleIDForAccountChange(account: account)
                        }
                        Task { await viewModel.selectActiveAccount(id: account.id) }
                    } label: {
                        Label(accountPickerTitle(account), systemImage: displayCertificate == nil && displayAccountID == account.id ? "checkmark" : "person.crop.circle")
                    }
                }
                ForEach(selectableCertificates) { certificate in
                    Button {
                        hasManuallySelectedCredential = true
                        selectedAccountID = nil
                        selectedCertificateID = certificate.id
                    } label: {
                        Label(certificateMenuTitle(certificate), systemImage: displayCertificate?.id == certificate.id ? "checkmark" : "seal")
                    }
                }
            } label: {
                if let signed {
                    signedCredentialSummary(signed, certificate: displayCertificate, canChange: true)
                } else {
                    summaryRow(title: useImportedCertificate || usesLockedCertificate ? "付费证书"
                               : (selectedAccount == nil ? "签名身份" : "Apple ID"),
                               value: importedCertificate?.displayName(in: importedCertificates) ?? (usesLockedCertificate ? "请选择" : selectedAccountCompactSummary),
                               showsDisclosure: true)
                }
            }
            .tint(.primary)
        } else if let signed {
            signedCredentialSummary(signed, certificate: displayCertificate, canChange: false)
        } else if workingApp.requiresExplicitRecoveredSigningAccount || replacementTarget?.requiresExplicitRecoveredSigningAccount == true {
            summaryRow(title: "签名身份", value: "待确认")
        } else if isRenewal && !usesLockedCertificate {
            summaryRow(title: "签名账户", value: selectedAccountCompactSummary)
        } else {
            Button {
                viewModel.openSettings(route: usesLockedCertificate ? .certificates : accountRoute)
                dismiss()
            } label: {
                summaryRow(title: usesLockedCertificate ? "付费证书" : "Apple ID",
                           value: !usesLockedCertificate && accountRoute == .account ? "去验证" : "去添加", showsDisclosure: true)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func signedCredentialSummary(
        _ signed: AppRecord, certificate: ImportedSigningCertificate?, canChange: Bool
    ) -> some View {
        if signed.usesImportedSigningCertificate {
            summaryRow(title: "付费证书", value: certificate?.displayName(in: importedCertificates) ?? "已签名", showsDisclosure: canChange)
        } else if let id = signed.accountID, let account = viewModel.accounts.first(where: { $0.id == id }) {
            summaryRow(title: "Apple ID", value: viewModelFullEmail(for: account), showsDisclosure: canChange)
        } else {
            summaryRow(title: "签名身份", value: "已签名", showsDisclosure: canChange)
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
            Button {
                hasOpenedSigningEditor = true
                let id = importedCertificate?.id
                bundleIDEdit = BundleIDEdit(record: workingApp, initialValue: displayBundleIdentifier, certificateID: id)
                // Cached packages normally skip checks. Keep this task alive if the editor closes.
                if let id, installsExistingSignedArtifact, certificateChecks[id] == nil, !checkingCertificates {
                    Task { await checkCertificates() }
                }
            } label: {
                bundleIDRow(title: "Bundle ID", value: displayBundleIdentifier, showsDisclosure: true)
            }
            .buttonStyle(.plain)
            .disabled(!loadedCredentials || (usesLockedCertificate && !useImportedCertificate)
                      || (selectionPrompt != nil && !selectableCertificates.isEmpty))
        } else {
            bundleIDRow(title: "Bundle ID", value: displayBundleIdentifier)
        }
        if let bundleIDValidationHint = (useImportedCertificate || usesLockedCertificate) ? paidBundleIDHint : bundleIDValidationHint {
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

    /// 证书序列号专用行：完整序列号在标题右侧放不下会被截断，
    /// 因此值独占一行、等宽灰色、可长按选中（与详情页 / 进度页 / 操作面板同一套呈现）。
    /// 证书序列号行：标题左、值右，同一行展示；超长中间省略（保留头尾便于核对）。
    private func summarySerialRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.primary)
                .singleLine()
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundColor(Color.sealTextSecondary)
                .singleLine()
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(minHeight: 42)
        .padding(.vertical, 4)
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
            if isPendingInstall, !hasManuallySelectedCredential, paidBundleIDDraft == nil,
               let signed = workingApp.signedArtifactBundleIdentifier { return signed }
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
        if let preferred = workingApp.preferredBundleIdentifier,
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
        if workingApp.belongsInSignedList { return "待安装" }
        return "待签名"
    }

    private var extensionSummary: String {
        return workingApp.extensions.isEmpty ? "无" : "\(workingApp.extensions.count) 个"
    }

    private var groupSummary: String {
        let choices = selectedGroups
        guard !choices.isEmpty, let scope = groupScope else { return "自动匹配" }
        guard let main = choices[scope.bundleID] else { return "仅扩展手动选择" }
        let count = Set(choices.values).count
        return count == 1 ? main : "已选 \(count) 个组"
    }

    private var installsExistingSignedArtifact: Bool {
        guard isPendingInstall, !requiresMemoryResign,
              groupDraft == nil || CertificateAppGroups.permitsCachedSelection(groupDraft?.choices, saved: previousGroups),
              SignedArtifactSnapshot.canReuseCustomization(workingApp) else { return false }
        let signed = SignedArtifactSnapshot.installationValidationRecord(from: workingApp)
        if useImportedCertificate, let requested = paidBundleIDDraft, requested != signed.mappedBundleIdentifier { return false }
        if !signed.usesImportedSigningCertificate, !useImportedCertificate,
           BundleIDPolicy.isEditable(workingApp), let requested = workingApp.preferredBundleIdentifier,
           !requested.isEmpty, requested != signed.mappedBundleIdentifier { return false }
        guard hasManuallySelectedCredential else { return true }
        if let importedCertificate {
            return signed.usesImportedSigningCertificate
                && ImportedSigningCertificate.matching(signed, in: selectableCertificates)?.id == importedCertificate.id
        }
        return !signed.usesImportedSigningCertificate && signed.accountID == resolvedSelectedAccountID
    }

    private var isNewImport: Bool { !isRenewal && !isPendingUpdate && !isPendingInstall }

    private var accountRoute: SettingsRoute {
        isNewImport && viewModel.accounts.isEmpty ? .addAccount : .account
    }

    private var credentialChoice: ImportedIPACredentialChoice {
        .init(accounts: selectableAccounts.count, certificates: selectableCertificates.count)
    }

    private func checkCertificates() async {
        guard !checkingCertificates else { return }
        checkingCertificates = true
        defer { checkingCertificates = false }
        let checks = await PaidCertificateCheck.evaluate(selectableCertificates) { batch in
            certificateChecks.merge(batch) { _, new in new }
        }
        guard !Task.isCancelled else { return }
        certificateChecks = checks
        selectDefaultCredential()
    }

    private func status(for item: ImportedSigningCertificate) -> PaidCertificateCheck.Status {
        guard let check = certificateChecks[item.id] else { return checkingCertificates ? .checking : .unknown }
        let target = try? item.targetBundleID(for: replacementTarget ?? workingApp, requested: paidBundleIDDraft)
        let state = check.status(bundleID: target)
        return checkingCertificates && state == .unknown ? .checking : state
    }

    private func certificateMenuTitle(_ item: ImportedSigningCertificate) -> String {
        let name = item.displayName(in: importedCertificates)
        let state = status(for: item)
        return state.permitsSigning ? name : name + " · " + state.label
    }

    private var footerStatus: PaidCertificateCheck.Status? {
        guard !installsExistingSignedArtifact else { return nil }
        let only = isNewImport && credentialChoice == .singleCertificate ? selectableCertificates.first : nil
        guard let item = importedCertificate ?? only else { return nil }
        let state = status(for: item)
        return state.permitsSigning ? nil : state
    }

    private var selectionPrompt: String? {
        guard isNewImport, !useImportedCertificate, resolvedSelectedAccountID == nil else { return nil }
        return credentialChoice.prompt
    }

    private var primaryDisabled: Bool {
        if !loadedCredentials || isInstallingSignedArtifact || isWorkingRecordMissing { return true }
        if installsExistingSignedArtifact { return false }
        if let status = footerStatus { return status != .unknown || checkingCertificates }
        if selectionPrompt != nil { return true }
        if useImportedCertificate { return paidBundleIDHint != nil }
        return resolvedSelectedAccountID != nil && bundleIDValidationError != nil
    }

    private func primaryActionTitle(for presentation: AppOperationPresentation) -> String {
        if installsExistingSignedArtifact { return isInstallingSignedArtifact ? "正在安装" : "安装" }
        if !loadedCredentials { return "读取中…" }
        if footerStatus == .mismatch, BundleIDPolicy.isEditable(workingApp),
           let id = selectedCertificateID, certificateChecks[id]?.fixedBundleIDs().isEmpty == false {
            return "请修改 Bundle ID 或更换证书"
        }
        if let action = footerStatus?.action { return action }
        if let selectionPrompt { return selectionPrompt }
        if usesLockedCertificate, !useImportedCertificate {
            return "前往签名证书"
        }
        if useImportedCertificate { return isRenewal || isPendingUpdate ? "重新签名并安装" : "签名并安装" }
        if resolvedSelectedAccountID == nil { return accountRoute == .addAccount ? "添加 Apple ID" : "前往 Apple ID" }
        if isPendingInstall { return "签名并安装" }
        if isPendingUpdate { return "签名并更新" }
        return presentation.primaryAction
    }

    private var drawerTitle: String {
        if isRenewal && workingApp.usesImportedSigningCertificate { return "重新签名" }
        return isPendingUpdate ? "更新 \(workingApp.displayName)" : isRenewal ? "正在续签" : "签名"
    }

    private var canCustomizePackage: Bool {
        workingApp.signedArtifactStatus != .awaitingVerification && !workingApp.needsIPAImport
            && !workingApp.ipaRelativePath.isEmpty && workingApp.ipaRelativePath != workingApp.signedIPARelativePath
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
        // 新导入的普通 IPA 只看本次选择，旧证书标记不能限制 Apple ID。
        if isNewImport || hasManuallySelectedCredential { return false }
        if isPendingInstall && workingApp.signedArtifactUsesImportedCertificate { return true }
        return previousSigningRecord?.usesImportedSigningCertificate ?? workingApp.usesImportedSigningCertificate
    }

    private var updateSigningTeamID: String? {
        guard isPendingUpdate, let previous = previousSigningRecord else { return nil }
        if let team = previous.effectiveSigningTeamID { return team }
        return viewModel.accounts.first { $0.id == previous.accountID }?.teamID
    }

    private var selectableAccounts: [AppleAccountRecord] {
        if isRenewal { return [] }
        if workingApp.isSeal && usesLockedCertificate && !isPendingUpdate { return [] }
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
        guard loadedCredentials, !hasManuallySelectedCredential else { return }
        // 已签名包的勾选、编辑器和重新签名必须使用同一身份。
        if isPendingInstall, workingApp.signedArtifactUsesImportedCertificate {
            let signed = SignedArtifactSnapshot.installationValidationRecord(from: workingApp)
            selectedCertificateID = ImportedSigningCertificate.matching(signed, in: selectableCertificates)?.id
            // 已签名成品仍可直接安装。需要重签时允许手动切换到 Apple ID。
            selectedAccountID = nil
        } else if let previous = previousSigningRecord {
            let certificate = previous.accountID == nil
                ? ImportedSigningCertificate.matching(previous, in: selectableCertificates)
                : nil
            selectedCertificateID = certificate?.id
            selectedAccountID = previous.usesImportedSigningCertificate ? nil : previous.accountID
        } else if isNewImport {
            selectedAccountID = credentialChoice == .singleAccount ? selectableAccounts.first?.id : nil
            if credentialChoice == .singleCertificate, let item = selectableCertificates.first {
                // A pending check determines the editor mode, never permission to sign.
                let check = certificateChecks[item.id]
                let canCorrectID = BundleIDPolicy.isEditable(workingApp)
                    && check?.status().permitsSigning == true && check?.fixedBundleIDs().isEmpty == false
                selectedCertificateID = check == nil || status(for: item).permitsSigning || canCorrectID ? item.id : nil
            } else {
                selectedCertificateID = nil
            }
        } else {
            selectedCertificateID = nil
            selectedAccountID = resolvedSelectedAccountID
        }
    }

    private var resolvedSelectedAccountID: UUID? {
        if isRenewal { return workingApp.accountID }
        guard selectedCertificateID == nil else { return nil }
        if !hasManuallySelectedCredential && isPendingInstall && workingApp.signedArtifactUsesImportedCertificate {
            return nil
        }
        let candidates = selectableAccounts
        if let selectedAccountID, candidates.contains(where: { $0.id == selectedAccountID }) {
            return selectedAccountID
        }
        if hasManuallySelectedCredential { return nil }
        if isPendingUpdate {
            guard let previousSigningRecord, !previousSigningRecord.usesImportedSigningCertificate else { return nil }
            return candidates.first(where: { $0.id == previousSigningRecord.accountID })?.id
        }
        if isPendingInstall {
            let signed = SignedArtifactSnapshot.installationValidationRecord(from: workingApp)
            return candidates.first(where: { $0.id == signed.accountID })?.id
        }
        return nil
    }

    private func validityColor(_ tone: AppValidityTone) -> Color {
        switch tone {
        case .success: .sealSuccess
        case .neutral: .sealTextSecondary
        case .warning: .sealWarning
        case .danger: .sealDanger
        }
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
            let selectedRange = textField.text == value ? textField.selectedTextRange : nil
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

    var explanation: String = "选择新图标用于签名；选原图可清除草稿更改。"
    let onSelect: (Action) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SealDrawer(title: "修改 App 图标", heightTier: .compact) {
            Text(explanation)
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

/// Only Save writes to the app record. Undo restores even an unfinished manual edit.
struct BundleIDEditorDraft {
    private(set) var value: String
    private(set) var previous: String?

    init(_ initialValue: String) { value = initialValue }

    var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    func originalIDOption(for app: AppRecord, certificateIDs: [String]) -> String? {
        let original = app.originalBundleIdentifier
        guard certificateIDs.contains(trimmed), original != trimmed,
              BundleIDPolicy.validationError(for: original, allowsEmoji: true) == nil else { return nil }
        return original
    }

    var text: String {
        get { value }
        set {
            value = newValue
            previous = nil
        }
    }

    mutating func fill(_ id: String, from check: PaidCertificateCheck?) {
        guard check?.fixedBundleIDs().contains(id) == true, value != id else { return }
        previous = value
        value = id
    }

    mutating func undo() {
        if let previous { text = previous }
    }
}

/// Shown inline in place of progress so no second sheet races the signing drawer.
private struct CertificateGroupReview: View {
    let review: CertificateAppGroups.Review
    let cancel: () -> Void
    let confirm: (CertificateAppGroups.Choices) -> Void
    @State private var choices: CertificateAppGroups.Choices
    @State private var edited: Set<String> = []

    init(review: CertificateAppGroups.Review, cancel: @escaping () -> Void,
         confirm: @escaping (CertificateAppGroups.Choices) -> Void) {
        self.review = review
        self.cancel = cancel
        self.confirm = confirm
        _choices = State(initialValue: review.suggestions)
    }

    var body: some View {
        SealDrawer(title: "确认 App Group", heightTier: .standard, appliesFixedHeight: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("原组未匹配。只为信任的应用选组，同组应用可以共享数据。")
                    .font(.subheadline)
                ForEach(review.items, id: \.target.bundleID) { item in
                    let id = item.target.bundleID
                    VStack(alignment: .leading, spacing: 8) {
                        Text(id == review.mainID ? "主应用" : "扩展").font(.headline)
                        if id != review.mainID {
                            Text(verbatim: id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        if item.target.options.isEmpty {
                            Text("描述文件没有可选的授权组。").foregroundStyle(Color.sealWarning)
                        } else {
                            Menu {
                                ForEach(item.target.options, id: \.self) { group in
                                    Button { review.select(group, for: id, choices: &choices, edited: &edited) } label: {
                                        let tag = review.occupied.contains(group) ? "（其他应用在用）"
                                            : group == item.suggested ? "（推荐）" : ""
                                        if choices[id] == group {
                                            Label(group + tag, systemImage: "checkmark")
                                        } else { Text(verbatim: group + tag) }
                                    }
                                }
                                Button("不使用替代组") {
                                    review.select(nil, for: id, choices: &choices, edited: &edited)
                                }
                            } label: {
                                HStack {
                                    Text(verbatim: choices[id] ?? "不使用替代组")
                                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down")
                                }
                                .frame(minHeight: 44)
                            }
                            .tint(Color.sealAccent)
                            if let group = choices[id] {
                                if review.occupied.contains(group) {
                                    Text("其他应用正在使用此组，请确认是否要共享数据。")
                                        .font(.footnote).foregroundStyle(Color.sealWarning)
                                } else if group == item.suggested {
                                    Text("已推荐，可直接确认签名。").font(.footnote).foregroundStyle(.secondary)
                                }
                            } else if item.suggested == nil {
                                Text("没有合适的推荐组，可点上方手动选择。").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(14)
                    .sealContentCard(.compact)
                }
                Text(choices.count < review.items.count
                     ? "未选组的应用或扩展仍可签名，依赖共享数据的功能可能无法使用。"
                     : "如果应用只识别原组名，替代组可能无法使用。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            HStack(spacing: 12) {
                Button("取消", action: cancel).sealOutlineAction(cornerRadius: 12)
                Button(choices.isEmpty ? "继续签名" : "确认并签名") { confirm(choices) }
                    .sealPrimaryAction(cornerRadius: 12)
            }
        }
    }
}

private struct CertificateGroupEditor: View {
    let app: AppRecord
    let identity: ImportedSigningCertificate
    let bundleID: String
    let viewModel: AppsViewModel
    let initial: CertificateAppGroups.Choices
    let save: (CertificateAppGroups.Choices) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targets: [CertificateAppGroups] = []
    @State private var choices: CertificateAppGroups.Choices = [:]
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        SealDrawer(title: "App Group", heightTier: .standard) {
            if failed {
                Text("无法读取应用权限，请检查原始 IPA 和可用空间。")
                    .foregroundStyle(.secondary)
                Button("重新读取") { attempt += 1 }.tint(.sealAccent)
            } else if targets.isEmpty {
                ProgressView("正在读取应用权限").frame(maxWidth: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text("只为信任的应用选组。同组应用可以访问彼此的共享数据。")
                        .font(.footnote).foregroundStyle(.secondary)
                    ForEach(targets, id: \.bundleID) { target in
                        targetCard(target)
                    }
                    Text("手动选择会保留已匹配的组。应用若只识别原组名，换组后仍可能无法使用。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } footer: {
            HStack(spacing: 12) {
                Button("取消") { dismiss() }.sealOutlineAction(cornerRadius: 12)
                Button("保存") {
                    save(choices)
                    dismiss()
                }
                .sealPrimaryAction(cornerRadius: 12)
                .disabled(targets.isEmpty)
            }
        }
        .task(id: attempt) {
            failed = false
            do {
                let list = try await viewModel.previewAppGroups(for: app, identity: identity, bundleID: bundleID)
                try Task.checkCancellation()
                choices = initial.filter { id, choice in
                    list.contains { $0.bundleID == id && $0.options.contains(choice) }
                }
                targets = list
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func targetCard(_ target: CertificateAppGroups) -> some View {
        let id = target.bundleID
        let current = choices[id]
        let missing = target.original.filter { !target.retained.contains($0) }
        return VStack(alignment: .leading, spacing: 0) {
            Text(id == bundleID ? "主应用" : "扩展").font(.headline)
            Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            if target.original.isEmpty {
                Text("原包未声明 App Group").font(.footnote).foregroundStyle(.secondary).padding(.top, 8)
            }
            ForEach(target.original, id: \.self) { group in
                Text((missing.contains(group) ? "原组未匹配  " : "已匹配  ") + group)
                    .font(.footnote).foregroundStyle(missing.contains(group) ? Color.sealWarning : .sealSuccess)
                    .textSelection(.enabled).padding(.top, 8)
            }
            Divider().padding(.top, 12)
            option("自动匹配", selected: current == nil) { choices[id] = nil }
            if current == nil && target.needsReplacement && !target.options.isEmpty {
                Text("没有同名组，签名时可确认替代组。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(target.options, id: \.self) { group in
                Divider()
                option(group, selected: current == group) { choices[id] = group }
            }
            if target.options.isEmpty {
                Text("没有可选的授权组").font(.footnote).foregroundStyle(.secondary)
            }
            if id == bundleID, let current, targets.count > 1 {
                let available = targets.dropFirst().filter { $0.options.contains(current) }
                let sharing = available.filter { $0.planned(selecting: choices[$0.bundleID])?.contains(current) == true }
                Text("可使用此组的扩展 \(available.count) 个，已使用 \(sharing.count) 个。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 6)
            }
        }
        .padding(14)
        .sealContentCard(.compact)
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.subheadline).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.sealAccent) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct BundleIDEditorSheet: View {
    let app: AppRecord
    let certificateID: String?
    @Binding private var checks: [String: PaidCertificateCheck]
    @Binding private var checking: Bool
    private var certificate: PaidCertificateCheck? { certificateID.flatMap { checks[$0] } }
    let onSave: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BundleIDEditorDraft
    @State private var isSaving = false

    init(app: AppRecord, initialValue: String, certificateID: String?,
         checks: Binding<[String: PaidCertificateCheck]>, checking: Binding<Bool>,
         onSave: @escaping (String) async -> Bool) {
        self.app = app
        self.certificateID = certificateID
        _checks = checks
        _checking = checking
        self.onSave = onSave
        _draft = State(initialValue: BundleIDEditorDraft(initialValue))
    }

    var body: some View {
        SealDrawer(title: "修改 Bundle ID", heightTier: .compact) {
            VStack(alignment: .leading, spacing: 10) {
                HighlightedBundleIDTextField(text: $draft.text)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 48)
                    .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityIdentifier("bundleIDEditor.input")
                if let ids = certificate?.fixedBundleIDs(), !ids.isEmpty {
                    certificateActions(ids)
                } else if certificateID != nil && certificate == nil && checking {
                    Text("正在检测证书…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let error = validationError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Color.sealDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 12)
            .disabled(isSaving)
        } footer: {
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .sealOutlineAction(cornerRadius: 12)
                    .disabled(isSaving)
                Button {
                    isSaving = true
                    Task { @MainActor in
                        let value = draft.trimmed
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

    private func certificateActions(_ ids: [String]) -> some View {
        let matches = ids.contains(draft.trimmed)
        let original = draft.originalIDOption(for: app, certificateIDs: ids)
        return VStack(alignment: .leading, spacing: 0) {
            if let original {
                fillAction("使用 \(app.displayName) 的 Bundle ID 签名", id: original,
                           identifier: "bundleIDEditor.useOriginal") {
                    draft.text = original
                }
            }
            // The original-ID button already undoes a switch from the original.
            if matches, let previous = draft.previous, previous != original {
                HStack {
                    Text("已填入")
                        .foregroundStyle(Color.sealSuccess)
                    Spacer()
                    Button("撤销") { draft.undo() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("bundleIDEditor.undo")
                }
                .frame(minHeight: 44)
            }
            if ids.count > 1 {
                Menu {
                    ForEach(ids, id: \.self) { id in
                        Button(id) { draft.fill(id, from: certificate) }
                    }
                } label: {
                    Text(matches ? "更换 Bundle ID" : "选择证书的 Bundle ID")
                        .frame(minHeight: 44)
                }
                .menuIndicator(.hidden)
                .accessibilityIdentifier("bundleIDEditor.choose")
            } else if !matches, let id = ids.first {
                fillAction("使用证书的 Bundle ID 签名", id: id,
                           identifier: "bundleIDEditor.useCertificate") {
                    draft.fill(id, from: certificate)
                }
            }
        }
        .font(.subheadline.weight(.medium))
        .tint(Color.sealAccent)
        .padding(.horizontal, 3)
    }

    @ViewBuilder
    private func fillAction(_ title: String, id: String, identifier: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier(identifier)
        Text(verbatim: id)
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var validationError: String? {
        BundleIDPolicy.validationError(for: draft.value, allowsEmoji: certificateID != nil)
    }
}

struct AppNameEditorSheet: View {
    let initialValue: String
    let saveFailureMessage: String?
    let onSave: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var isSaving = false
    @State private var saveFailed = false

    init(initialValue: String, saveFailureMessage: String? = nil, onSave: @escaping (String) async -> Bool) {
        self.initialValue = initialValue
        self.saveFailureMessage = saveFailureMessage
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
                } else if saveFailed, let saveFailureMessage {
                    Text(saveFailureMessage)
                        .font(.caption)
                        .foregroundStyle(Color.sealDanger)
                }
            }
            .padding(.bottom, 12)
        } footer: {
            HStack(spacing: 12) {
                Button("取消") { dismiss() }
                    .sealOutlineAction(cornerRadius: 12)
                Button {
                    isSaving = true
                    saveFailed = false
                    Task { @MainActor in
                        let saved = await onSave(trimmed)
                        isSaving = false
                        if saved { dismiss() }
                        else { saveFailed = true }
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

extension IPAPluginPlan {
    func hasNoVisiblePlugins(in libraries: [IPAPluginLibrary]) -> Bool {
        additions.isEmpty && libraries.allSatisfy { removals.contains($0.path) }
    }
}

private struct IPAPluginManagerSheet: View {
    let app: AppRecord
    let targetBundleIdentifier: String
    @ObservedObject var viewModel: AppsViewModel
    @Binding var paths: [String]?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var importing = false
    @State private var busy = false
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var oldDraft = false
    @State private var savedPlan = IPAPluginPlan()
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
                   closeButtonHeight: 44, showsFooter: loaded && (!showsEmptyState || changed),
                   scrollsContent: !showsEmptyState || dynamicTypeSize.isAccessibilitySize,
                   onClose: canEdit && !selecting && !showsEmptyState ? { importing = true } : nil,
                   heightTier: preferredHeight,
                   fixedHeader: selecting ? AnyView(pluginSelectionHeader) : nil,
                   headerAccessory: busy || (!loaded && !loadFailed)
                    ? AnyView(ProgressView().controlSize(.small).accessibilityLabel("正在处理插件"))
                    : nil) {
            if loaded {
                if oldDraft {
                    Button("保存旧草稿并继续") { migrateDraft() }
                        .disabled(busy)
                } else if showsEmptyState {
                    emptyPluginContent
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        if !selecting {
                            Text(app.belongsInInstalledList ? "重新签名并安装后生效" : "保存后，分享的 IPA 会包含这些插件改动")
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
                if showsEmptyState {
                    pluginActionButton(title: "撤销移除") { plan = savedPlan }
                        .disabled(busy)
                    pluginActionButton(title: "保存", prominent: true, action: save)
                        .disabled(busy)
                } else if selecting {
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
        .background {
            SealLocalFilePicker(
                isPresented: importing, contentTypes: [.data, .package, .folder],
                allowsMultipleSelection: true, stagesPickedFiles: false
            ) { result in
                importing = false
                guard let result else { return }
                switch result {
                case .success(let urls) where !urls.isEmpty: inspect(urls)
                case .success: break
                case .failure(let error): show(error, operation: "选择文件")
                }
            }
            .frame(width: 0, height: 0)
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

    private var changed: Bool { plan != savedPlan }

    private var showsEmptyState: Bool {
        loaded && !oldDraft && plan.hasNoVisiblePlugins(in: libraries)
    }

    private var emptyPluginContent: some View {
        VStack(spacing: 12) {
            Button { importing = true } label: {
                Text("添加插件")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 24)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color.sealAccent)
            Text(".dylib · .deb · .zip · .framework · .bundle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !changed && !libraries.isEmpty {
                Menu("恢复已移除的插件") {
                    ForEach(libraries) { library in
                        Button(library.name) { plan.removals.remove(library.path) }
                    }
                }
                .font(.subheadline)
                .frame(minHeight: 44)
            }
        }
        .disabled(!canEdit)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var preferredHeight: SealDrawerHeightTier {
        if !loaded || showsEmptyState { return dynamicTypeSize.isAccessibilitySize ? .compact : .notice }
        return .expanded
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
                prepared = try await viewModel.preparePluginImports(
                    urls, for: app, targetBundleIdentifier: targetBundleIdentifier
                )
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
                savedPlan = draft.plan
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
                savedPlan = plan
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
