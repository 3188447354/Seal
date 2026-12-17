import CryptoKit
import Foundation

struct AccountSecret: Codable, Equatable, Sendable {
    let email: String
    let accountIdentifier: String
    let dsid: String
    let authToken: String
    /// Apple ID 密码，用于 authToken 失效（1100）时自动重新登录
    /// 保存在钥匙串加密的 AccountSecret 中，参照 SideStore 官方做法
    let password: String?
    /// 该账号登录时 Apple 拒绝了旧版 Mac 身份，后续门户请求需继续用兼容身份。
    /// 按账号保存，不能用全局开关影响其他 Apple ID。
    let usesCompatibleMacIdentity: Bool

    /// 向后兼容字段：当前选中的签名身份。
    /// 新版本同时把每一张曾经自动创建过的证书的 P12 按 Serial 保存在
    /// `certificateP12BySerial`，避免创建新证书时覆盖旧证书私钥，导致仍在设备上使用
    /// 旧证书的 App 无法续签（本次真机反馈暴露的根因）。
    var certificateP12: Data?
    var certificateSerialNumber: String?
    var certificateMachineIdentifier: String?

    /// 证书是账号级的，但一台设备上可能还保留多个证书对应的私钥。
    /// key 使用归一化后的证书序列号；旧账号没有这个字段时自动解码为空。
    var certificateP12BySerial: [String: Data]
    var certificateMachineIdentifierBySerial: [String: String]

    init(
        email: String,
        accountIdentifier: String,
        dsid: String,
        authToken: String,
        password: String?,
        usesCompatibleMacIdentity: Bool = false,
        certificateP12: Data? = nil,
        certificateSerialNumber: String? = nil,
        certificateMachineIdentifier: String? = nil,
        certificateP12BySerial: [String: Data] = [:],
        certificateMachineIdentifierBySerial: [String: String] = [:]
    ) {
        self.email = email
        self.accountIdentifier = accountIdentifier
        self.dsid = dsid
        self.authToken = authToken
        self.password = password
        self.usesCompatibleMacIdentity = usesCompatibleMacIdentity
        self.certificateP12 = certificateP12
        self.certificateSerialNumber = certificateSerialNumber
        self.certificateMachineIdentifier = certificateMachineIdentifier
        self.certificateP12BySerial = certificateP12BySerial
        self.certificateMachineIdentifierBySerial = certificateMachineIdentifierBySerial
    }

    /// Codable 迁移：旧 Keychain JSON 没有两个 map 时按空字典处理。
    enum CodingKeys: String, CodingKey {
        case email, accountIdentifier, dsid, authToken, password, usesCompatibleMacIdentity
        case certificateP12, certificateSerialNumber, certificateMachineIdentifier
        case certificateP12BySerial, certificateMachineIdentifierBySerial
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        email = try container.decode(String.self, forKey: .email)
        accountIdentifier = try container.decode(String.self, forKey: .accountIdentifier)
        dsid = try container.decode(String.self, forKey: .dsid)
        authToken = try container.decode(String.self, forKey: .authToken)
        password = try container.decodeIfPresent(String.self, forKey: .password)
        usesCompatibleMacIdentity = try container.decodeIfPresent(Bool.self, forKey: .usesCompatibleMacIdentity) ?? false
        certificateP12 = try container.decodeIfPresent(Data.self, forKey: .certificateP12)
        certificateSerialNumber = try container.decodeIfPresent(String.self, forKey: .certificateSerialNumber)
        certificateMachineIdentifier = try container.decodeIfPresent(String.self, forKey: .certificateMachineIdentifier)
        certificateP12BySerial = try container.decodeIfPresent(
            [String: Data].self,
            forKey: .certificateP12BySerial
        ) ?? [:]
        certificateMachineIdentifierBySerial = try container.decodeIfPresent(
            [String: String].self,
            forKey: .certificateMachineIdentifierBySerial
        ) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(email, forKey: .email)
        try container.encode(accountIdentifier, forKey: .accountIdentifier)
        try container.encode(dsid, forKey: .dsid)
        try container.encode(authToken, forKey: .authToken)
        try container.encodeIfPresent(password, forKey: .password)
        try container.encode(usesCompatibleMacIdentity, forKey: .usesCompatibleMacIdentity)
        try container.encodeIfPresent(certificateP12, forKey: .certificateP12)
        try container.encodeIfPresent(certificateSerialNumber, forKey: .certificateSerialNumber)
        try container.encodeIfPresent(certificateMachineIdentifier, forKey: .certificateMachineIdentifier)
        try container.encode(certificateP12BySerial, forKey: .certificateP12BySerial)
        try container.encode(certificateMachineIdentifierBySerial, forKey: .certificateMachineIdentifierBySerial)
    }

    /// 本条 secret 的登录 ID 原文（保存时填的是用户登录用的邮箱 / 手机号）。
    /// 保险库查找键由它经 `LoginIDNormalizer` 归一化得到；`email` 字段名是历史命名，不改名以免动 Codable。
    var loginID: String { email }

    /// 关键字段指纹（SHA-256 十六进制）：登录凭据 + 当前证书 + 全部按 serial 存的 P12 的摘要。
    /// 用途只有两个，都不需要明文出场：① 保存后回读比对（写后验证，见 `KeychainVault.save`）；
    /// ② 迁移 / 合并时判「同一条 secret 是否已存在」。可安全写入日志做关联，不含任何凭据原文。
    var credentialFingerprint: String {
        var hasher = SHA256()
        func feed(_ value: String) {
            hasher.update(data: Data(value.utf8))
            hasher.update(data: Data([0]))
        }
        func feedData(_ value: Data?) {
            guard let value else { feed("<nil>"); return }
            hasher.update(data: Data(SHA256.hash(data: value)))
            hasher.update(data: Data([0]))
        }
        feed(email)
        feed(accountIdentifier)
        feed(dsid)
        feed(authToken)
        feed(password ?? "")
        feed(usesCompatibleMacIdentity ? "compatible-mac-identity" : "service-mac-identity")
        feed(certificateSerialNumber ?? "")
        feed(certificateMachineIdentifier ?? "")
        feedData(certificateP12)
        for serial in certificateP12BySerial.keys.sorted() {
            feed(serial)
            feedData(certificateP12BySerial[serial])
            feed(certificateMachineIdentifierBySerial[serial] ?? "")
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 写后验证与自愈比对的唯一判据：关键字段指纹一致即视为同一条 secret。
    func hasSameCriticalFields(as other: AccountSecret) -> Bool {
        credentialFingerprint == other.credentialFingerprint
    }

    /// 重新认证只替换登录凭据，完整保留当前及历史签名材料。
    func preservingSigningMaterial(from previous: AccountSecret?) -> AccountSecret {
        guard let previous, previous.accountIdentifier == accountIdentifier else { return self }
        var copy = self
        copy.certificateP12 = previous.certificateP12
        copy.certificateSerialNumber = previous.certificateSerialNumber
        copy.certificateMachineIdentifier = previous.certificateMachineIdentifier
        copy.certificateP12BySerial = previous.certificateP12BySerial
        copy.certificateMachineIdentifierBySerial = previous.certificateMachineIdentifierBySerial
        return copy
    }

    /// 用新会话凭据创建副本；保留已保存密码与全部本机签名材料。
    func withNewSession(
        dsid: String,
        authToken: String,
        usesCompatibleMacIdentity: Bool? = nil
    ) -> AccountSecret {
        AccountSecret(
            email: email,
            accountIdentifier: accountIdentifier,
            dsid: dsid,
            authToken: authToken,
            password: password,
            usesCompatibleMacIdentity: usesCompatibleMacIdentity ?? self.usesCompatibleMacIdentity,
            certificateP12: certificateP12,
            certificateSerialNumber: certificateSerialNumber,
            certificateMachineIdentifier: certificateMachineIdentifier,
            certificateP12BySerial: certificateP12BySerial,
            certificateMachineIdentifierBySerial: certificateMachineIdentifierBySerial
        )
    }

    /// 取指定证书的 P12。旧账号只有 current 字段时也能读取。
    func p12(for serialNumber: String) -> Data? {
        let key = Self.normalizedSerial(serialNumber)
        if let data = certificateP12BySerial[key] { return data }
        if let current = certificateSerialNumber, Self.normalizedSerial(current) == key,
           let certificateP12 { return certificateP12 }
        // 旧版归档可能使用带前导零或小写的序列号。仅在精确查找未命中时检查别名。
        guard !certificateP12BySerial.isEmpty else { return nil }
        return signingInventory?.keys[key]
    }

    func machineIdentifier(for serialNumber: String) -> String? {
        let key = Self.normalizedSerial(serialNumber)
        if let stored = certificateMachineIdentifierBySerial[key] { return stored }
        if let current = certificateSerialNumber, Self.normalizedSerial(current) == key,
           let certificateMachineIdentifier { return certificateMachineIdentifier }
        guard !certificateMachineIdentifierBySerial.isEmpty else { return nil }
        return signingInventory?.machines[key]
    }

    /// 电脑签名模板可能落后多次签发。只核对固定组是否完整保留原材料，不要求当前选证一致。
    func preservesSigningMaterial(from original: AccountSecret) -> Bool {
        guard let old = original.signingInventory, let saved = signingInventory else { return false }
        for (serial, bytes) in old.keys where saved.keys[serial] != bytes { return false }
        for (serial, machine) in old.machines where saved.machines[serial] != machine { return false }

        // 新密钥必须已经归档。旧版仅存于 current 的密钥在换证后同样必须能按序列号找回。
        if certificateP12 != nil, let serial = certificateSerialNumber {
            let key = Self.normalizedSerial(serial)
            if old.keys[key] == nil && !saved.archived.contains(key) { return false }
        }
        return old.archived.isSubset(of: saved.archived)
    }

    private struct SigningInventory {
        var keys: [String: Data] = [:]
        var machines: [String: String] = [:]
        var archived: Set<String> = []
    }

    /// 统一大小写和前导零，重复别名仅在材料相同的情况下合并。只生成核对快照，不回写钥匙串。
    private var signingInventory: SigningInventory? {
        func key(_ serial: String) -> String? {
            let value = Self.normalizedSerial(serial)
            guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return value
        }
        var result = SigningInventory()
        for (serial, bytes) in certificateP12BySerial {
            guard let id = key(serial), !bytes.isEmpty else { return nil }
            if let previous = result.keys[id], previous != bytes { return nil }
            result.keys[id] = bytes
            result.archived.insert(id)
        }
        if let bytes = certificateP12 {
            guard let serial = certificateSerialNumber, let id = key(serial), !bytes.isEmpty else { return nil }
            if let previous = result.keys[id], previous != bytes { return nil }
            result.keys[id] = bytes
        }
        // 外部工具安装的 Seal 可能只记录签名者序列号。没有 P12 就没有需要迁移的对应私钥。
        if let serial = certificateSerialNumber, let id = key(serial), result.keys[id] != nil {
            result.machines[id] = certificateMachineIdentifier
        }
        for (serial, machine) in certificateMachineIdentifierBySerial {
            guard let id = key(serial), result.keys[id] != nil else { return nil }
            if let previous = result.machines[id], previous != machine { return nil }
            result.machines[id] = machine
        }
        return result
    }

    /// 把指定序列号的材料提升为当前签名身份，同时保留其它证书材料。
    func activated(for serialNumber: String, machineIdentifier: String?) -> AccountSecret? {
        guard let p12 = p12(for: serialNumber) else { return nil }
        var copy = self
        // 旧版本可能只把正在用的私钥写在 current。选回历史证书前先补全归档，不能覆盖已有材料。
        if let oldSerial = certificateSerialNumber, let oldP12 = certificateP12 {
            let key = Self.normalizedSerial(oldSerial)
            guard !key.isEmpty, self.p12(for: oldSerial) == oldP12 else { return nil }
            if key != Self.normalizedSerial(serialNumber) {
                if let oldMachine = certificateMachineIdentifier {
                    guard self.machineIdentifier(for: oldSerial) == oldMachine else { return nil }
                    copy.certificateMachineIdentifierBySerial[key] = oldMachine
                }
                copy.certificateP12BySerial[key] = oldP12
            }
        }
        copy.certificateP12 = p12
        copy.certificateSerialNumber = serialNumber
        copy.certificateMachineIdentifier = machineIdentifier ?? self.machineIdentifier(for: serialNumber)
        return copy
    }

    /// 保存一张证书的私钥，同时更新 current 兼容字段；不会覆盖其它证书的 P12。
    mutating func storeCertificateMaterial(
        p12: Data,
        serialNumber: String,
        machineIdentifier: String?
    ) {
        // 在覆盖 current 之前先把旧身份归档进 map。这样新证书创建失败、
        // 或旧 App 仍在使用旧证书时，后续同步仍能找到旧 P12 继续签名。
        if let oldSerial = certificateSerialNumber,
           let oldP12 = certificateP12 {
            let oldKey = Self.normalizedSerial(oldSerial)
            certificateP12BySerial[oldKey] = oldP12
            if let oldMachineIdentifier = certificateMachineIdentifier {
                certificateMachineIdentifierBySerial[oldKey] = oldMachineIdentifier
            }
        }

        let key = Self.normalizedSerial(serialNumber)
        certificateP12BySerial[key] = p12
        if let machineIdentifier {
            certificateMachineIdentifierBySerial[key] = machineIdentifier
        }
        certificateP12 = p12
        certificateSerialNumber = serialNumber
        certificateMachineIdentifier = machineIdentifier
    }

    /// 清理所有本机签名材料（撤销当前本机身份时使用）。
    mutating func clearAllCertificateMaterials() {
        certificateP12 = nil
        certificateSerialNumber = nil
        certificateMachineIdentifier = nil
        certificateP12BySerial.removeAll()
        certificateMachineIdentifierBySerial.removeAll()
    }

    /// 撤销证书后删除本机保存的对应 P12 材料（只删指定序列号，不清全量）。
    mutating func removeStoredCertificateMaterial(serialNumber: String) {
        let key = Self.normalizedSerial(serialNumber)
        certificateP12BySerial = certificateP12BySerial.filter { Self.normalizedSerial($0.key) != key }
        certificateMachineIdentifierBySerial = certificateMachineIdentifierBySerial.filter { Self.normalizedSerial($0.key) != key }
        if let current = certificateSerialNumber, Self.normalizedSerial(current) == key {
            certificateP12 = nil
            certificateSerialNumber = nil
            certificateMachineIdentifier = nil
        }
    }

    private static func normalizedSerial(_ serial: String) -> String {
        var result = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        while result.hasPrefix("0") { result.removeFirst() }
        return result
    }
}
