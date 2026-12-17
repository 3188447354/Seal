import Foundation

/// iOS 27+ exposes Remote Pairing in Developer Mode, so pairing can begin on
/// the phone that will use the resulting credentials. Earlier systems retain
/// the existing desktop-file acquisition path.
struct PhonePairingPresentationPolicy: Equatable, Sendable {
    // 设备页显示后续操作，灵动岛保留简短的系统设置路径。
    static let deviceInstruction = PairingActivityAttributes.developerModePairingInstruction
        + " → 输入锁屏密码 → 输入 6 位配对码"

    static var timeoutFailure: ImportFailure {
        ImportFailure(
            title: "配对超时",
            reason: "请重新配对。",
            recovery: "好",
            code: "SEAL-PAIR-219"
        )
    }

    let majorOSVersion: Int

    init(majorOSVersion: Int) {
        self.majorOSVersion = majorOSVersion
    }

    var usesPhonePairing: Bool {
        majorOSVersion >= 27
    }

    var showsDesktopAssistant: Bool {
        usesPhonePairing == false
    }

    var showsPairingFileImport: Bool {
        usesPhonePairing == false
    }
}
