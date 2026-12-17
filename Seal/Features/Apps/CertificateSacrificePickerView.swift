import SwiftUI

struct CertificateSacrificePickerView: View {
    @ObservedObject var viewModel: AppsViewModel
    let session: SigningSession?
    let batch: AppsViewModel.BatchCertificateRecovery?
    private var isBatchRecovery: Bool { batch != nil }
    @State private var importTarget: DevelopmentCertificateTarget?
    @State private var importedAccount: AppleAccountRecord?
    @State private var confirmReplacement = false

    init(viewModel: AppsViewModel, session: SigningSession) {
        self.viewModel = viewModel
        self.session = session
        batch = nil
    }

    init(viewModel: AppsViewModel, batchRecovery: AppsViewModel.BatchCertificateRecovery) {
        self.viewModel = viewModel
        session = nil
        batch = batchRecovery
    }

    private var isSeal: Bool {
        session?.app.isSeal ?? batch?.isSeal ?? false
    }

    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [CertificateSacrificeCandidate] = []
    @State private var emptyReason: CertificateSacrificeCandidateEmptyReason?
    @State private var selectedSerialNumber: String?
    @State private var isLoading = true
    @State private var failureMessage: String?
    @State private var canRetryRead = false
    @State private var showsAllCandidates = false

    private var selectedCandidate: CertificateSacrificeCandidate? {
        candidates.first { $0.id == selectedSerialNumber }
    }

    private var drawerTitle: String {
        if isSeal { return "恢复 Seal 签名" }
        return "恢复签名"
    }

    private var visibleCandidates: [CertificateSacrificeCandidate] {
        candidates
    }

    private var orderedCandidates: [CertificateSacrificeCandidate] {
        guard let recommendedSerialNumber,
              let recommended = visibleCandidates.first(where: { $0.id == recommendedSerialNumber }) else {
            return visibleCandidates
        }
        return [recommended] + visibleCandidates.filter { $0.id != recommendedSerialNumber }
    }

    private var displayedCandidates: [CertificateSacrificeCandidate] {
        showsAllCandidates ? orderedCandidates : Array(orderedCandidates.prefix(3))
    }

    private var recommendedSerialNumber: String? {
        // Match the rotation safety policy: keep the running Seal signer until every
        // other keyless candidate has been considered.
        let alternatives = candidates.filter { $0.isCurrentSealSigner == false }
        let recommendationPool = alternatives.isEmpty ? candidates : alternatives
        return recommendationPool.min { lhs, rhs in
            if lhs.affectedAppCount != rhs.affectedAppCount {
                return lhs.affectedAppCount < rhs.affectedAppCount
            }
            if let lhsDate = lhs.certificate.expirationDate {
                guard let rhsDate = rhs.certificate.expirationDate else { return true }
                return lhsDate < rhsDate
            }
            if rhs.certificate.expirationDate != nil { return false }
            return lhs.id < rhs.id
        }?.id
    }

    var body: some View {
        SealDrawer(title: drawerTitle, showsFooter: true, heightTier: .standard) {
            VStack(alignment: .leading, spacing: 10) {
                Text(instructionText)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if isLoading {
                    // 证书牺牲选择器加载态：转圈换成 3 行列表骨架
                    // （标题灰块＋明细灰块），与下方候选行同版式。
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 7) {
                                SealSkeletonBar(width: 170, height: 14)
                                SealSkeletonBar(width: 230, height: 12)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if let failureMessage {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(failureMessage)
                            .font(.system(size: 14))
                            .foregroundStyle(Color.sealDanger)
                            .singleLine()
                        if canRetryRead {
                            Button("重新读取") { Task { await loadCandidates() } }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.sealAccent)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if visibleCandidates.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(emptyStateTitle)
                            .font(.system(size: 14, weight: .semibold))
                        Text(emptyStateMessage)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.sealTextSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    Text("更换时将撤销所选证书")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.sealTextSecondary)
                    if isSeal, let candidate = visibleCandidates.first {
                        sealCertificateRow(candidate)
                    } else {
                        ForEach(displayedCandidates) { candidate in
                            candidateRow(candidate)
                        }

                        if orderedCandidates.count > 3 {
                            Button(showsAllCandidates ? "收起证书列表" : "显示全部 \(orderedCandidates.count) 张证书") {
                                showsAllCandidates.toggle()
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.sealAccent)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }

                        Text("“本机影响”按本机记录统计；其他设备的使用情况无法核实。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.sealTextSecondary)
                            .singleLine()
                    }
                }
            }
            .padding(.bottom, 8)
        } footer: {
            VStack(spacing: 8) {
                if let accountID = session?.account?.id ?? batch?.accountID, SealAppEnvironment.container != nil {
                    Button("导入证书") {
                        importTarget = .init(accountID: accountID, serial: nil)
                    }
                    .sealPrimaryAction(cornerRadius: 14)
                }
                if !isLoading, failureMessage == nil, selectedCandidate != nil {
                    Button("更换证书") { confirmReplacement = true }
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.sealDanger)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }

                Button("取消") { dismiss() }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.sealTextSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
            }
        }
        .task { await loadCandidates() }
        .sheet(item: $importTarget, onDismiss: {
            guard let account = importedAccount else { return }
            importedAccount = nil
            dismiss()
            viewModel.resumeAfterCertificateImport(account, sessionID: session?.id, batch: batch)
        }) { target in
            if let settings = SealAppEnvironment.container?.settingsViewModel {
                DevelopmentCertificateImportSheet(viewModel: settings, target: target) { account in
                    importedAccount = account
                    importTarget = nil
                }
            }
        }
        .confirmationDialog("撤销所选证书并继续？", isPresented: $confirmReplacement, titleVisibility: .visible,
                            presenting: selectedCandidate) { candidate in
            Button("撤销并继续", role: .destructive) {
                startCertificateRecovery(serialNumber: candidate.certificate.serialNumber)
            }
            Button("取消", role: .cancel) {}
        } message: { candidate in
            Text("将撤销「\(certificateDisplayName(candidate))」。使用它的其他 Seal 和应用可能无法打开。此操作无法撤回。")
        }
        .sealScreenBackground()
    }

    private var instructionText: String {
        "导入其他 Seal 导出的开发证书即可继续签名。导入不会撤销证书。"
    }

    @ViewBuilder
    private func candidateRow(_ candidate: CertificateSacrificeCandidate) -> some View {
        if isSeal {
            sealCertificateRow(candidate)
        } else {
            selectableCertificateRow(candidate)
        }
    }

    private func sealCertificateRow(_ candidate: CertificateSacrificeCandidate) -> some View {
        certificateCard(candidate, isSelected: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(certificateDisplayName(candidate))，证书序列号 \(candidate.certificate.serialNumber)，有效期至 \(expiryDateText(candidate.certificate.expirationDate))，本机影响 \(candidate.affectedAppCount) 个 App")
    }

    private func certificateCard(_ candidate: CertificateSacrificeCandidate, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? Color.sealAccent : Color.sealTextSecondary)
                Text(certificateDisplayName(candidate))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            certificateDetails(candidate)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? Color.sealAccent.opacity(0.07) : Color.sealSurface,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isSelected ? Color.sealAccent.opacity(0.32) : Color.sealHairline.opacity(0.9),
                    lineWidth: isSelected ? 1 : 0.9
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func certificateDetails(_ candidate: CertificateSacrificeCandidate) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            certificateField("证书序列号", value: candidate.certificate.serialNumber, monospaced: true)
            certificateField("有效期至", value: expiryDateText(candidate.certificate.expirationDate))
            certificateField("本机影响", value: "\(candidate.affectedAppCount) 个 App")
        }
    }

    private func certificateField(_ title: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Color.sealTextSecondary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(size: 11, design: .monospaced) : .system(size: 12, weight: .medium))
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private func startCertificateRecovery(serialNumber: String) {
        dismiss()
        if isBatchRecovery {
            viewModel.confirmBatchCertificateSacrificeAndRetry(serialNumber: serialNumber)
        } else {
            viewModel.confirmCertificateSacrificeAndRetry(serialNumber: serialNumber)
        }
    }

    private func selectableCertificateRow(_ candidate: CertificateSacrificeCandidate) -> some View {
        let isSelected = candidate.id == selectedSerialNumber
        return Button {
            selectedSerialNumber = candidate.id
        } label: {
            certificateCard(candidate, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(certificateDisplayName(candidate))，有效期至 \(expiryDateText(candidate.certificate.expirationDate))，序列号 \(candidate.certificate.serialNumber)，本机影响 \(candidate.affectedAppCount) 个 App")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func certificateDisplayName(_ candidate: CertificateSacrificeCandidate) -> String {
        let name = candidate.certificate.certificateName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Apple Development" : name
    }

    private func expiryText(_ date: Date?) -> String {
        guard let date else { return "有效期未知" }
        return "有效期至 \(SealSettingsDateFormatter.string(from: date))"
    }

    private func expiryDateText(_ date: Date?) -> String {
        guard let date else { return "未知" }
        return SealSettingsDateFormatter.string(from: date)
    }

    private var emptyStateTitle: String {
        switch emptyReason {
        case .some(.recoverySessionEnded):
            return "签名恢复操作已结束"
        case .some(.currentSealSignerNotReturnedByApple):
            return "当前 Seal 证书不在 Apple 清单中"
        case .some(.currentSealSignerHasLocalPrivateKey):
            return "当前 Seal 证书已有本机私钥"
        case .some(.currentSealSignerNotEligible):
            return "当前 Seal 证书不属于可撤销项"
        case .some(.noKeylessDevelopmentCertificates):
            return "没有可撤销的旧证书"
        case .some(.onlySealSignerAvailable):
            return "当前只剩 Seal 正在使用的证书"
        case nil:
            return isSeal ? "未找到可安全处理的 Seal 证书" : "没有可选择的旧证书"
        }
    }

    private var emptyStateMessage: String {
        switch emptyReason {
        case .some(.recoverySessionEnded):
            return "关闭此页后重新发起签名，再读取证书列表。"
        case .some(.currentSealSignerNotReturnedByApple):
            return "不会改选其他证书。请确认当前添加的 Apple ID 与 Seal 的签名账号一致，再重新发起签名。"
        case .some(.currentSealSignerHasLocalPrivateKey):
            return "本机已有这张证书的私钥；当前恢复流程不会改选或撤销其他证书。"
        case .some(.currentSealSignerNotEligible):
            return "当前证书不符合本次替换条件，请核对账号后重新发起签名。"
        case .some(.noKeylessDevelopmentCertificates):
            return "Apple 清单已读取，本机没有缺少私钥的开发证书。"
        case .some(.onlySealSignerAvailable):
            return "可导入该证书的 P12 文件，继续使用原证书签名。"
        case nil:
            return "Apple 证书清单已读取，但没有可安全撤销的证书。"
        }
    }

    @MainActor
    private func loadCandidates() async {
        isLoading = true
        failureMessage = nil
        canRetryRead = false
        candidates = []
        emptyReason = nil
        selectedSerialNumber = nil
        do {
            let result = try await (isBatchRecovery
                ? viewModel.loadBatchCertificateSacrificeCandidates()
                : viewModel.loadCertificateSacrificeCandidates())
            guard importedAccount == nil else { return }
            candidates = result.candidates
            emptyReason = result.emptyReason
            selectedSerialNumber = recommendedSerialNumber
        } catch let failure as ImportFailure {
            failureMessage = failure.userMessage
            // Account/session/identity failures require an external correction; repeating
            // the same request here cannot produce a different certificate inventory.
            canRetryRead = false
        } catch {
            failureMessage = "Apple 证书列表读取失败，请检查网络后重试。"
            canRetryRead = true
        }
        isLoading = false
    }
}
