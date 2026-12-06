import Foundation

enum PairingValidationStatus: String, Codable, Equatable, Sendable {
    case unverified
    case validating
    case verified
    case credentialsRejected
    case deviceMismatch
    case fileUnreadable

    var title: String {
        switch self {
        case .unverified: return "已导入，待验证"
        case .validating: return "验证中"
        case .verified: return "已配对"
        case .credentialsRejected: return "需要重新配对"
        case .deviceMismatch: return "配对设备不一致"
        case .fileUnreadable: return "文件无法读取"
        }
    }
}

struct PairingRecord: Equatable, Sendable {
    let deviceIdentifier: String?
    let isRemotePairing: Bool
    let validationStatus: PairingValidationStatus
    let validatedDeviceIdentifier: String?
    let validatedAt: Date?

    init(
        deviceIdentifier: String?,
        isRemotePairing: Bool,
        validationStatus: PairingValidationStatus = .unverified,
        validatedDeviceIdentifier: String? = nil,
        validatedAt: Date? = nil
    ) {
        self.deviceIdentifier = deviceIdentifier
        self.isRemotePairing = isRemotePairing
        self.validationStatus = validationStatus
        self.validatedDeviceIdentifier = validatedDeviceIdentifier
        self.validatedAt = validatedAt
    }

    var effectiveDeviceIdentifier: String? {
        if validationStatus == .verified || validationStatus == .credentialsRejected,
           let validatedDeviceIdentifier,
           validatedDeviceIdentifier.isEmpty == false {
            return validatedDeviceIdentifier
        }
        if let deviceIdentifier, deviceIdentifier.isEmpty == false {
            return deviceIdentifier
        }
        return validatedDeviceIdentifier
    }

    var isPaired: Bool {
        validationStatus == .verified
            && effectiveDeviceIdentifier?.isEmpty == false
    }

    var isVerifiedForCurrentDevice: Bool {
        isPaired
    }
}

enum PairingDeviceIdentity {
    static func matches(_ first: String, _ second: String) -> Bool {
        canonical(first) == canonical(second)
    }

    static func canonical(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text.range(of: #"\A[0-9a-f]{8}-?[0-9a-f]{16}\z"#, options: .regularExpression) != nil else {
            return text
        }
        let compact = text.replacingOccurrences(of: "-", with: "")
        return String(compact.prefix(8)) + "-" + compact.dropFirst(8)
    }
}
