import Foundation
import UIKit
@preconcurrency import AltSign

/// 处理 LiveContainer 等外部应用通过 sidestore://certificate?callback_template=...
/// 请求导出当前签名证书（P12），对齐 SideStore 官方行为。
///
/// 流程：
/// 1. 外部应用打开 sidestore://certificate?callback_template=...
/// 2. Seal 弹确认框"是否导出证书"
/// 3. 用户点 Export → 取当前活跃账号的 certificateP12（**不含** Apple ID 密码）
/// 4. 替换 callback_template 中的 $(BASE64_CERT) 和 $(PASSWORD)（密码恒为空串，见 `performExport`）
/// 5. 打开替换后的 callback URL，把证书回传给外部应用
@MainActor
final class CertificateExportHandler {
    private let keychain: KeychainVault
    private let signingPreferenceStore: SigningPreferenceStore

    init(keychain: KeychainVault, signingPreferenceStore: SigningPreferenceStore) {
        self.keychain = keychain
        self.signingPreferenceStore = signingPreferenceStore
    }

    /// 判断是否为证书导出请求
    func canHandle(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else {
            return false
        }
        return host == "certificate"
    }

    /// 处理证书导出请求，返回是否成功处理
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard canHandle(url) else { return false }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems,
              let callbackTemplate = queryItems.first(where: { $0.name.lowercased() == "callback_template" })?.value?.removingPercentEncoding else {
            return false
        }

        presentExportDialog(callbackTemplate: callbackTemplate)
        return true
    }

    /// 主动导出证书给 LiveContainer（免 JIT 模式），不需要 LiveContainer 有 SideStore 导入按钮
    func exportToLiveContainer(accountID: UUID) {
        let callbackTemplate = "livecontainer://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)"
        presentExportDialog(callbackTemplate: callbackTemplate, accountID: accountID)
    }

    func certificateForFile(
        account: AppleAccountRecord,
        serialNumber: String,
        password: String
    ) async throws -> Data {
        guard let secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier),
              secret.accountIdentifier == account.accountIdentifier,
              let p12 = secret.p12(for: serialNumber), !p12.isEmpty else {
            throw ImportFailure(title: "无法导出证书", reason: "本机没有这张证书对应的私钥。", recovery: "请先使用本机证书完成签名", code: "SEAL-CERT-EXPORT-101")
        }
        guard !password.isEmpty, !password.utf8.contains(0) else {
            throw ImportFailure(title: "无法导出证书", reason: "请输入有效的导出密码。", recovery: "重试", code: "SEAL-CERT-EXPORT-102")
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                let certificate = try ALTCertificate(p12Data: p12, password: nil)
                let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
                guard normalize(certificate.serialNumber) == normalize(serialNumber) else { throw CocoaError(.fileReadCorruptFile) }
                let output = try certificate.compatibleEncryptedP12Data(password: password)
                let check = try ALTCertificate(p12Data: output, password: password)
                guard check.data == certificate.data, !check.privateKey.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                return output
            }.value
        } catch {
            throw ImportFailure(
                title: "无法导出证书",
                reason: "Seal 未能生成受密码保护的证书文件，没有保存文件。",
                recovery: "请重试",
                code: "SEAL-CERT-EXPORT-104"
            )
        }
    }

    // MARK: - Private

    private func presentExportDialog(callbackTemplate: String, accountID: UUID? = nil) {
        guard let topVC = UIApplication.shared.topViewController() else { return }

        let alert = UIAlertController(
            title: NSLocalizedString("导出证书", comment: ""),
            message: NSLocalizedString("是否将当前签名证书导出给外部应用？该应用将可以使用你的证书签名应用。", comment: ""),
            preferredStyle: .alert
        )

        let exportAction = UIAlertAction(title: NSLocalizedString("导出", comment: ""), style: .default) { [weak self] _ in
            Task { @MainActor in
                await self?.performExport(callbackTemplate: callbackTemplate, accountID: accountID, from: topVC)
            }
        }

        alert.addAction(exportAction)
        alert.addAction(UIAlertAction(title: NSLocalizedString("取消", comment: ""), style: .cancel))

        topVC.present(alert, animated: true)
    }

    private func performExport(callbackTemplate: String, accountID: UUID?, from viewController: UIViewController) async {
        // 1. 取当前活跃账号 ID
        let resolvedAccountID: UUID?
        if let accountID {
            resolvedAccountID = accountID
        } else {
            resolvedAccountID = await signingPreferenceStore.activeAccountID()
        }
        guard let activeAccountID = resolvedAccountID else {
            showToast("未找到活跃账号，请先在 Seal 中添加并选择签名账号", in: viewController)
            return
        }

        // 2. 从 Keychain 读取 AccountSecret
        guard let secret = try? await keychain.load(accountID: activeAccountID) else {
            showToast("无法读取账号凭据，请重新验证该 Apple ID", in: viewController)
            return
        }

        // 3. 检查证书和密码
        guard let p12Data = secret.certificateP12 else {
            showToast("当前账号尚未生成签名证书，请先完成一次签名", in: viewController)
            return
        }

        // 🔴 不能把账号口令（`AccountSecret.password`，即 **Apple ID 密码**）
        // 当成证书密码导出（2026-09-28）：它会被拼进 URL 交给外部应用（LiveContainer 等），
        // 既把账号口令泄露给第三方，又解不开包 —— Seal 的 P12 由 AltSign/OpenSSL 生成、
        // **本身没有密码**（全仓解析处一律 `ALTCertificate(p12Data:password:nil)`，
        // 见 `ApplePortalSigningService`）。上游 SideStore 传的是**证书自己的**密码
        // （`CertificateManager.getPassword(for:)` = 序列号）；Seal 没有这一层封装 ⇒ 传空串。
        // ⚠️ 守卫 R103① 钉住这条：本文件里**不得**出现取账号口令的那条属性路径。
        let password = ""

        // 4. 校验 callback_template 包含占位符
        guard callbackTemplate.contains("$(BASE64_CERT)") else {
            showToast("回调地址缺少 $(BASE64_CERT) 占位符", in: viewController)
            return
        }

        // 5. Base64 编码 P12，并按 URL query 规则转义。
        // ⚠️ 必须转义：base64 里的 `+` 在 query 里会被解成**空格**，`/`、`=` 也会被
        // 目标应用的解析器误读 ⇒ 传过去的是**损坏的证书**（表现为「导入失败」而非报错）。
        // 字符集与上游 `CertificateManager.activeSigningCertificateBase64Encoded` 同源。
        let base64Cert = p12Data.base64EncodedString()
        guard let encodedCert = Self.urlQueryEncoded(base64Cert),
              let encodedPassword = Self.urlQueryEncoded(password) else {
            showToast("证书编码失败，请重试", in: viewController)
            return
        }

        // 6. 替换占位符
        let urlStr = callbackTemplate
            .replacingOccurrences(of: "$(BASE64_CERT)", with: encodedCert, options: .literal)
            .replacingOccurrences(of: "$(PASSWORD)", with: encodedPassword, options: .literal)

        // 7. 直接跳转 callback URL，把证书回传给外部应用
        guard let callbackURL = URL(string: urlStr) else {
            showToast("回调地址无效", in: viewController)
            return
        }

        let opened = await UIApplication.shared.open(callbackURL)
        guard opened else {
            showToast("没有打开接收证书的应用，请先安装并启用 LiveContainer", in: viewController)
            return
        }
    }

    /// 与上游 `CertificateManager.activeSigningCertificateBase64Encoded` 同一套字符集：
    /// 从 `urlQueryAllowed` 里再剔掉 query 分隔符，避免 base64 的 `+ / = ; ,` 破坏 URL。
    private static func urlQueryEncoded(_ value: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ";/?:@&=+$, ")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private func showToast(_ message: String, in viewController: UIViewController) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        viewController.present(alert, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            alert.dismiss(animated: true)
        }
    }
}

private extension UIApplication {
    func topViewController() -> UIViewController? {
        guard let windowScene = connectedScenes.first as? UIWindowScene,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }) else {
            return nil
        }
        var top = window.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
