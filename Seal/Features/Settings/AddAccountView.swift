import SwiftUI

struct AddAccountView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @StateObject private var verificationBroker = VerificationCodeBroker()
    let replacingAccount: AppleAccountRecord?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sealFirstRunFocus) private var firstRunFocus
    @State private var email = ""
    @State private var password = ""
    @State private var verificationCode = ""
    @State private var authenticationTask: Task<Void, Never>?
    @State private var authenticationFailure: ImportFailure?
    @State private var selectedPhoneID: Int?
    private enum InputField: Hashable { case email, password }
    @FocusState private var focusedField: InputField?

    private var showsVerification: Bool {
        verificationBroker.isRequested || verificationBroker.hasSubmittedCode
    }

    private var showsCodeInput: Bool {
        showsVerification && !verificationBroker.isChoosingPhone
    }

    init(viewModel: SettingsViewModel, replacingAccount: AppleAccountRecord? = nil) {
        self.viewModel = viewModel
        self.replacingAccount = replacingAccount
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                ZStack(alignment: .top) {
                    VStack(spacing: 22) { credentialsContent }
                        .opacity(showsVerification ? 0 : 1)
                        .allowsHitTesting(!showsVerification)
                        .disabled(showsVerification)
                        .accessibilityHidden(showsVerification)
                    VStack(spacing: 22) { verificationContent }
                        .opacity(showsVerification ? 1 : 0)
                        .allowsHitTesting(showsVerification)
                        .accessibilityHidden(!showsVerification)
                }
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(20)
                .padding(.bottom, 30)
            }
            .navigationTitle(showsVerification ? "双重认证" : (replacingAccount == nil ? "添加账号" : "重新验证"))
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(viewModel.accountPhase == .authenticating)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) {
                        cancelAuthentication()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
            .task { if let replacingAccount, email.isEmpty { email = await viewModel.email(for: replacingAccount) } }
            .onChange(of: verificationBroker.isRequested) { _, requested in
                if requested {
                    focusedField = nil
                    verificationCode = ""
                    selectedPhoneID = nil
                }
            }
            .onDisappear {
                cancelAuthentication()
            }
            .alert(item: $authenticationFailure) { failure in
                if failure.code == "SEAL-AUTH-RATE-LIMITED" {
                    return Alert(
                        title: Text(failure.title),
                        message: Text(failure.userMessage),
                        primaryButton: .default(Text("重试"), action: startAuthentication),
                        secondaryButton: .cancel(Text("取消"))
                    )
                }
                return Alert(title: Text(failure.title), message: Text(failure.userMessage), dismissButton: .default(Text(failure.recovery)))
            }
        }
        .sealScreenBackground()
        .sheet(item: Binding(
            get: { viewModel.pendingTeamSelection },
            set: { if $0 == nil { viewModel.cancelTeamSelection() } }
        )) { selection in
            TeamSelectionView(viewModel: viewModel, teams: selection.teams)
                .presentationDetents([.medium, .large])
        }
    }

    private var credentialsContent: some View {
        Group {
            VStack(spacing: 10) {
                Image(systemName: "person.badge.key").font(.system(size: 46)).foregroundStyle(Color.sealAccent)
                Text("Apple ID").font(.title2.weight(.semibold)).singleLine()
                Text("用于个人IPA 签名，密码只保存本机")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .singleLine()
            }
            .frame(maxWidth: .infinity).padding(24).sealContentCard(.prominent)
            VStack(spacing: 0) {
                TextField("邮箱或手机号", text: $email).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focusedField, equals: .email).padding(.vertical, 15).sealBackgroundPrivacy(!email.isEmpty && scenePhase == .background)
                Divider()
                SecureField("密码", text: $password).textContentType(.password).focused($focusedField, equals: .password).padding(.vertical, 15)
            }
            .padding(.horizontal, 16).sealContentCard(.prominent)
            Button {
                startAuthentication()
            } label: {
                if viewModel.accountPhase == .authenticating { ProgressView().frame(maxWidth: .infinity) }
                else { Text(replacingAccount == nil ? "添加账号" : "重新验证账号") }
            }
            .sealPrimaryAction()
            .sealFirstRunHighlight(firstRunFocus?.step == .account && replacingAccount == nil, step: .account)
            .disabled(primaryActionDisabled)
        }
    }

    private var verificationContent: some View {
        Group {
            VStack(spacing: 12) {
                Image(systemName: "lock.shield").font(.system(size: 48)).foregroundStyle(Color.sealAccent)
                Text(verificationBroker.isChoosingPhone ? "短信验证" : "输入验证码")
                    .font(.title2.weight(.semibold)).singleLine()
                Text(verificationInstruction)
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text(email).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).singleLine().sealBackgroundPrivacy(!email.isEmpty && scenePhase == .background)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 24)
            ZStack(alignment: .top) {
                VStack(spacing: 22) { codeEntry }
                    .opacity(showsCodeInput ? 1 : 0)
                    .allowsHitTesting(showsCodeInput)
                    .accessibilityHidden(!showsCodeInput)
                if showsVerification && verificationBroker.isChoosingPhone {
                    VStack(spacing: 22) { phoneSelection }
                }
            }
        }
    }

    private var codeEntry: some View {
        Group {
            VerificationCodeTextField(
                text: $verificationCode,
                isEnabled: verificationBroker.isRequested && showsCodeInput && !verificationBroker.hasSubmittedCode,
                onSubmit: { verificationBroker.submit(verificationCode) }
            )
            .frame(minHeight: 36)
            .padding(.vertical, 16)
            .background(Color.sealSurfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if verificationBroker.offersSMS && !verificationBroker.hasSubmittedCode {
                Button(verificationBroker.codePhone == nil ? "没收到验证码？" : "没收到短信？") {
                    focusedField = nil
                    selectedPhoneID = verificationBroker.codePhone?.id
                    verificationBroker.showPhoneOptions()
                }
            }
            Button {
                focusedField = nil
                verificationBroker.submit(verificationCode)
            } label: {
                if verificationBroker.hasSubmittedCode {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("确认验证码").singleLine()
                }
            }
            .sealPrimaryAction()
            .sealFirstRunHighlight(firstRunFocus?.step == .account && replacingAccount == nil, step: .account)
            .disabled(verificationCode.count < 6 || verificationBroker.hasSubmittedCode)
        }
    }

    private var verificationInstruction: String {
        if verificationBroker.isChoosingPhone {
            return verificationBroker.phoneOptions.isEmpty && verificationBroker.isRequestingSMS
                ? "正在读取受信任号码…" : "请选择接收短信的受信任号码。"
        }
        if let phone = verificationBroker.codePhone {
            return "请输入尾号 \(phone.lastDigits) 收到的最新验证码。"
        }
        return "请先在受信任设备上允许登录，再输入验证码。"
    }

    private var currentPhoneID: Int? {
        let phones = verificationBroker.phoneOptions
        return phones.first { $0.id == selectedPhoneID }?.id ?? phones.first?.id
    }

    private var phoneSelection: some View {
        Group {
            if !verificationBroker.phoneOptions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(verificationBroker.phoneOptions) { phone in
                        if phone.id != verificationBroker.phoneOptions.first?.id { Divider() }
                        Button {
                            selectedPhoneID = phone.id
                        } label: {
                            HStack {
                                Text("尾号 \(phone.lastDigits)").foregroundStyle(.primary)
                                Spacer()
                                if currentPhoneID == phone.id {
                                    Image(systemName: "checkmark").foregroundStyle(Color.sealAccent)
                                }
                            }
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(verificationBroker.isRequestingSMS)
                    }
                }
                .padding(.horizontal, 16)
                .sealContentCard(.prominent)
            }
            if let error = verificationBroker.phoneError {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            if let id = currentPhoneID {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = verificationBroker.resendPolicy.secondsRemaining(for: id, at: context.date)
                    Button {
                        verificationCode = ""
                        verificationBroker.sendSMS(to: id)
                    } label: {
                        if verificationBroker.isRequestingSMS {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text(remaining > 0 ? "\(remaining) 秒后可重发" : (verificationBroker.codePhone?.id == id ? "重新发送" : "发送短信"))
                                .monospacedDigit()
                        }
                    }
                    .sealPrimaryAction()
                    .disabled(verificationBroker.isRequestingSMS || remaining > 0)
                }
                Button("已收到短信，输入验证码") {
                    if verificationBroker.codePhone?.id != id { verificationCode = "" }
                    verificationBroker.useExistingSMS(to: id)
                }
                .disabled(verificationBroker.isRequestingSMS)
            } else if verificationBroker.isRequestingSMS {
                ProgressView()
            } else {
                Button("重新读取号码") { verificationBroker.showPhoneOptions() }
                    .sealPrimaryAction()
            }
            if verificationBroker.canUseDeviceCode {
                Button("使用设备验证码") {
                    if verificationBroker.codePhone != nil { verificationCode = "" }
                    verificationBroker.useDeviceCode()
                }
                .disabled(verificationBroker.isRequestingSMS)
            }
        }
    }

    private var primaryActionDisabled: Bool {
        email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || viewModel.accountPhase == .authenticating
    }

    private func startAuthentication() {
        guard authenticationTask == nil else { return }
        focusedField = nil
        selectedPhoneID = nil
        viewModel.alertFailure = nil
        authenticationFailure = nil
        let sessionID = verificationBroker.sessionID
        authenticationTask = Task { @MainActor in
            let added = await viewModel.addAccount(
                email: email, password: password, replacing: replacingAccount, verificationBroker: verificationBroker
            )
            guard verificationBroker.sessionID == sessionID else { return }
            verificationBroker.endSession()
            authenticationTask = nil
            if added, Task.isCancelled == false { dismiss() }
            else if Task.isCancelled == false, viewModel.pendingTeamSelection != nil {
                verificationCode = ""
                verificationBroker.cancel()
            } else if Task.isCancelled == false, let failure = viewModel.alertFailure {
                verificationCode = ""
                verificationBroker.cancel()
                viewModel.alertFailure = nil
                authenticationFailure = failure
            }
        }
    }

    private func cancelAuthentication() {
        focusedField = nil
        authenticationTask?.cancel()
        authenticationTask = nil
        verificationBroker.endSession()
    }
}
