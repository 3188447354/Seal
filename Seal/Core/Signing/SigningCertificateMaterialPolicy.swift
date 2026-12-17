import Foundation
@preconcurrency import AltSign

enum SigningCertificateReuseStatus: Equatable, Sendable {
    case reusable
    case invalidValidity
    case insufficientLifetime
}

/// 快速路径两支的复用判定结果。抽成独立类型，让 `signingIdentity`（actor private + 含网络）
/// 无法单测的分支选择落成可单测的纯函数（见 `fastPathReuseDecision`，R102）。
enum FastPathCertificateReuseDecision: Equatable, Sendable {
    /// 证书仍在 Apple 生效列表 && 剩余有效期覆盖 7 天 profile 寿命 → 复用。
    case reuseFromActiveList
    /// Apple 证书列表拉取失败（限流/超时/网络）→ 退回本地证书，但仍须过 7 天校验。
    case reuseLocalWithoutList
    /// 落回慢速路径（重新申请证书）。
    case fallThroughToSlowPath
}

enum SigningCertificateRotationReason: Equatable, Sendable {
    case missingPrivateKey
    case insufficientLifetime
    case invalidValidity
}

struct SigningCertificateRotationCandidate: Equatable, Sendable {
    let serialNumber: String
    let reason: SigningCertificateRotationReason
    let isRunningSealCertificate: Bool

    var permitsDirectRotation: Bool { isRunningSealCertificate && reason != .missingPrivateKey }
}

/// 清理只能判断是否有私钥；签名还必须检查该私钥对应证书的有效期。
/// 有材料但暂时不可复用的证书不能被当成孤儿自动撤销。
enum SigningCertificateMaterialPolicy {
    static let minimumRemainingLifetime: TimeInterval = 7 * 24 * 3600

    static func permitsAutomaticCleanup(_ certificate: ApplePortalCertificateSnapshot, now: Date = Date()) -> Bool {
        // Another installation can still have the key even when this device reports no references.
        guard !certificate.hasLocalPrivateKey, let expiry = certificate.expirationDate else { return false }
        return expiry <= now && CertificateCleanupPolicy.isIOSDevelopmentCertificate(name: certificate.certificateName)
    }

    static func canImport(_ certificate: ApplePortalCertificateSnapshot, now: Date = Date()) -> Bool {
        guard !certificate.hasLocalPrivateKey else { return false }
        // Missing expiry is checked against the signed certificate at import.
        return certificate.expirationDate.map { $0.timeIntervalSince(now) > minimumRemainingLifetime } ?? true
    }

    static func externalSealSerial(
        isSeal: Bool,
        teamID: String,
        runningTeamID: String?,
        runningSerials: [String],
        remoteSerials: [String],
        localPrivateKeySerials: Set<String>,
        expectedSerialNumber: String? = nil
    ) -> String? {
        guard isSeal, runningTeamID == teamID else { return nil }
        let normalize = SigningCertificateSelectionPolicy.normalizedSerialNumber
        let running = Set(runningSerials.map(normalize)).subtracting([""])
        let local = Set(localPrivateKeySerials.map(normalize))
        if let expectedSerialNumber, !expectedSerialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !running.contains(normalize(expectedSerialNumber)) { return nil }
        return remoteSerials.first { running.contains(normalize($0)) && !local.contains(normalize($0)) }
    }

    static func availableCertificate(secret: AccountSecret, serialNumber: String) -> ALTCertificate? {
        guard let data = secret.p12(for: serialNumber),
              let certificate = try? ALTCertificate(p12Data: data, password: nil),
              !certificate.privateKey.isEmpty,
              SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber) else { return nil }
        return certificate
    }

    static func reuseStatus(_ certificate: ALTCertificate, now: Date = Date()) -> SigningCertificateReuseStatus {
        reuseStatus(validity: certificate.data.flatMap(X509CertificateValidityReader.validity(from:)), now: now)
    }

    static func reuseStatus(validity: X509CertificateValidity?, now: Date = Date()) -> SigningCertificateReuseStatus {
        guard let validity, validity.notBefore <= now, validity.notAfter > validity.notBefore else {
            return .invalidValidity
        }
        return validity.notAfter.timeIntervalSince(now) > minimumRemainingLifetime
            ? .reusable : .insufficientLifetime
    }

    /// 快速路径两支的复用判定（纯函数，供单测 + R102 守卫钉住）。
    /// - `remoteSerials == nil`：列表拉取失败 → 只要本地证书可复用就回退复用（保留提速）。
    /// - `remoteSerials != nil`：列表拉到了 → 必须「serial 仍在生效列表」**且**「可复用」才复用。
    /// 两条路都不能只判「当下未过期」—— 剩余寿命须覆盖免费 profile 的 7 天（见 `reuseStatus`）。
    static func fastPathReuseDecision(
        remoteSerials: [String]?,
        targetSerialNumber: String,
        reuseStatus: SigningCertificateReuseStatus
    ) -> FastPathCertificateReuseDecision {
        guard reuseStatus == .reusable else { return .fallThroughToSlowPath }
        if let remoteSerials {
            let normalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(targetSerialNumber)
            let inActiveList = remoteSerials.contains {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0) == normalized
            }
            return inActiveList ? .reuseFromActiveList : .fallThroughToSlowPath
        }
        return .reuseLocalWithoutList
    }

    /// Apple 明确返回证书名额上限后，只轮换已经不能覆盖一份新 7 天描述文件的证书。
    /// 优先释放日期无效、寿命不足和无私钥的普通证书；当前运行中的 Seal 证书排到最后，
    /// 尽量把 Seal 失去旧签名身份到新包安装完成之间的窗口缩到最小。
    static func rotationCandidates(
        remoteSerialNumbers: [String],
        reuseStatusBySerial: [String: SigningCertificateReuseStatus],
        runningSealSerialNumbers: Set<String>
    ) -> [SigningCertificateRotationCandidate] {
        let normalizedRunningSeal = Set(runningSealSerialNumbers.map {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
        })
        let normalizedStatuses = reuseStatusBySerial.reduce(into: [String: SigningCertificateReuseStatus]()) {
            result, entry in
            result[SigningCertificateSelectionPolicy.normalizedSerialNumber(entry.key)] = entry.value
        }
        return remoteSerialNumbers.compactMap { serial -> SigningCertificateRotationCandidate? in
            let normalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
            let reason: SigningCertificateRotationReason
            switch normalizedStatuses[normalized] {
            case .reusable: return nil
            case .insufficientLifetime: reason = .insufficientLifetime
            case .invalidValidity: reason = .invalidValidity
            case nil: reason = .missingPrivateKey
            }
            return SigningCertificateRotationCandidate(
                serialNumber: serial,
                reason: reason,
                isRunningSealCertificate: normalizedRunningSeal.contains(normalized)
            )
        }.sorted { lhs, rhs in
            let lhsRank = rotationRank(lhs)
            let rhsRank = rotationRank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.serialNumber < rhs.serialNumber
        }
    }

    private static func rotationRank(_ candidate: SigningCertificateRotationCandidate) -> Int {
        if candidate.isRunningSealCertificate { return 3 }
        switch candidate.reason {
        case .invalidValidity: return 0
        case .insufficientLifetime: return 1
        case .missingPrivateKey: return 2
        }
    }
}

/// 同轮共享明确的额度拒绝和创建结果未确认的错误，避免其他项继续申请。
actor RenewalCertificateRound {
    @TaskLocal static var current: RenewalCertificateRound?
    private var limits: [UUID: ImportFailure] = [:]
    private var creatingOrCreated: Set<String> = []

    // 只要 Apple 可能已接受请求，就不允许同轮再次申请。明确拒绝时才允许释放名额后重试。
    func beginCreation(team: String) -> Bool {
        creatingOrCreated.insert(team).inserted
    }

    func rejectedCreation(team: String) {
        creatingOrCreated.remove(team)
    }

    func limit(for account: UUID) -> ImportFailure? { limits[account] }

    func record(_ error: Error, for account: UUID) {
        guard let failure = error as? ImportFailure,
              ["SEAL-CERT-204a", "SEAL-CERT-204b", "SEAL-CERT-204e",
               "SEAL-CERT-209b", "SEAL-CERT-209d", "SEAL-CERT-215c"].contains(failure.code) else { return }
        limits[account] = failure
    }
}

/// actor 在网络 await 处可重入。按账号串行提交完整签名，描述文件快路径和安装不占用此锁。
actor SigningMaterialQueue {
    static let shared = SigningMaterialQueue()
    private var waiting: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    private func acquire(_ id: UUID) async {
        if waiting[id] == nil {
            waiting[id] = []
            return
        }
        await withCheckedContinuation { waiting[id, default: []].append($0) }
    }

    private func release(_ id: UUID) {
        if waiting[id]?.isEmpty == false {
            waiting[id]?.removeFirst().resume()
        } else {
            waiting.removeValue(forKey: id)
        }
    }

    func withAccess<T: Sendable>(
        _ id: UUID,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        await acquire(id)
        do {
            try Task.checkCancellation()
            if let limit = await RenewalCertificateRound.current?.limit(for: id) { throw limit }
            let result = try await operation()
            await release(id)
            return result
        } catch {
            await RenewalCertificateRound.current?.record(error, for: id)
            await release(id)
            throw error
        }
    }
}
