import Foundation

/// 客户端可识别的卡密失败原因。服务端仍是最终判定方，这里只负责把结果翻译成用户能理解的下一步。
public enum OfficialSourceCardStatus: String, Equatable, Sendable {
    case notFound
    case used
    case expired
    case frozen
    case disabled
    case deviceMismatch
    case rateLimited

    public var title: String {
        switch self {
        case .notFound: "卡密不存在"
        case .used: "卡密已被使用"
        case .expired: "卡密已过期"
        case .frozen: "卡密已冻结"
        case .disabled: "卡密已作废"
        case .deviceMismatch: "设备不匹配"
        case .rateLimited: "操作过于频繁"
        }
    }

    public var guidance: String {
        switch self {
        case .notFound: "请核对卡密后重新输入，或联系购买渠道确认。"
        case .used: "一张卡密只能绑定一台设备，请联系购买渠道处理。"
        case .expired: "请购买新的套餐，或联系购买渠道确认有效期。"
        case .frozen: "请联系购买渠道核实卡密状态。"
        case .disabled: "该卡密已被停用，请联系购买渠道。"
        case .deviceMismatch: "该卡密已绑定其他设备，请联系购买渠道处理换绑。"
        case .rateLimited: "请稍后再试，避免连续提交。"
        }
    }
}

public enum OfficialSourceCardStatusResolver {
    /// 只映射可确定的卡密状态；网络错误或无法识别的错误返回 nil，保留服务端原文案。
    public static func resolve(_ error: Error) -> OfficialSourceCardStatus? {
        guard let error = error as? OfficialSourceError else { return nil }
        if let status = status(forCode: error.code ?? "") { return status }
        return status(forMessage: error.message.lowercased())
    }

    private static func status(forCode raw: String) -> OfficialSourceCardStatus? {
        let code = raw.uppercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !code.isEmpty, code != "0" else { return nil }

        if code.contains("CARD_DISABLED") || code.contains("CARD_DELETED")
            || code.contains("CARD_VOID") || code.contains("CODE_DISABLED") {
            return .disabled
        }
        if code.contains("CARD_USED") || code.contains("CARD_REDEEMED")
            || code.contains("ALREADY_REDEEMED") || code.contains("CODE_USED") {
            return .used
        }
        if code.contains("CARD_EXPIRED") || code.contains("CODE_EXPIRED") {
            return .expired
        }
        if code.contains("CARD_FROZEN") || code.contains("CARD_LOCKED") || code.contains("CODE_FROZEN") {
            return .frozen
        }
        if code.contains("DEVICE_MISMATCH") || code.contains("UDID_MISMATCH")
            || code.contains("DEVICE_NOT_MATCH") || code.contains("CARD_BOUND") {
            return .deviceMismatch
        }
        if code.contains("RATE_LIMITED") || code.contains("TOO_MANY_REQUESTS") {
            return .rateLimited
        }
        if code.contains("CARD_NOT_FOUND") || code.contains("INVALID_CODE") || code.contains("CARD_INVALID") {
            return .notFound
        }
        return nil
    }

    private static func status(forMessage message: String) -> OfficialSourceCardStatus? {
        if message.contains("已删除") || message.contains("作废") || message.contains("停用")
            || message.contains("deleted") || message.contains("disabled") {
            return .disabled
        }
        if message.contains("已使用") || message.contains("已兑换") || message.contains("已被使用")
            || message.contains("already redeemed") {
            return .used
        }
        if message.contains("已过期") || message.contains("expired") {
            return .expired
        }
        if message.contains("冻结") || message.contains("锁定")
            || message.contains("frozen") || message.contains("locked") {
            return .frozen
        }
        if message.contains("设备不匹配") || message.contains("其他设备") || message.contains("已绑定")
            || message.contains("udid") || message.contains("mismatch") {
            return .deviceMismatch
        }
        if message.contains("频繁") || message.contains("限流")
            || message.contains("too many") || message.contains("rate limit") {
            return .rateLimited
        }
        if message.contains("不存在") || message.contains("无效")
            || message.contains("not found") || message.contains("invalid") {
            return .notFound
        }
        return nil
    }
}
