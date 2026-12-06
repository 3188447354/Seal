import Foundation

public struct OfficialSourcePlan: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let days: Int
    public let price: String
    public var duration: String { days == 0 ? "永久" : "\(days) 天" }
    public var displayPrice: String { OfficialSourceMoney.currency(price) }

    /// 与服务器兑换规则一致：保留剩余时长，已过期从当前时间计算。
    /// nil 表示永久；这只是付款前预览，不会修改实际授权。
    func previewExpiry(entitlement: OfficialSourceEntitlement?, now: Int) -> Int? {
        if days == 0 || (entitlement?.active == true && (entitlement?.expires ?? 0) <= 0) {
            return nil
        }
        return max(now, entitlement?.expires ?? 0) + days * 86_400
    }

}

public enum OfficialSourceMoney {
    public static func currency(_ amount: String) -> String {
        guard let decimal = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), decimal >= .zero else {
            return "¥" + amount
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.roundingMode = .halfUp
        return "¥" + (formatter.string(from: NSDecimalNumber(decimal: decimal)) ?? amount)
    }

    public static func discount(original: String?, payable: String?) -> String? {
        guard let original, let payable,
              var originalValue = Decimal(string: original, locale: Locale(identifier: "en_US_POSIX")),
              let payableValue = Decimal(string: payable, locale: Locale(identifier: "en_US_POSIX")),
              payableValue < originalValue else { return nil }
        originalValue -= payableValue
        return currency(NSDecimalNumber(decimal: originalValue).stringValue)
    }

    public static func positiveCurrency(_ amount: String?) -> String? {
        guard let amount,
              let decimal = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")),
              decimal > .zero else { return nil }
        return currency(amount)
    }
}
public struct OfficialPaymentMethod: Codable, Equatable, Identifiable, Sendable {
    public let type: String
    public let name: String
    public var id: String { type }
}
public struct OfficialSourcePlans: Codable, Sendable {
    public let ok: Bool
    public let name: String
    public let enabled: Bool
    public let plans: [OfficialSourcePlan]
    public let paymentMethods: [OfficialPaymentMethod]
    public let defaultType: String
    public let paymentMode: String
}
public struct OfficialSourceOrder: Codable, Equatable, Identifiable, Sendable {
    public var order: String
    public var days: Int?
    public var price: String?
    public var type: String?
    public var paymentKind: String?
    public var qrcode: String?
    public var qrImageURL: String?
    public var payURL: String?
    public var urlscheme: String?
    public var payAmount: String?
    /// 同一订单由网关确认的付款前报价；不能使用提交金额或估算范围填充。
    public var quotedPayAmount: String? = nil
    public var discountAmount: String?
    public var submittedAmount: String?
    public var estimatedPayMin: String?
    public var estimatedPayMax: String?
    public var payAmountConfirmed: Bool?
    public var createdAt: Int?
    public var expiresAt: Int?
    public var status: String?
    public var code: String?
    /// 订单服务端可在校验所属设备后直接恢复兑换，无需把卡密下发到客户端。
    public var canRedeem: Bool? = nil
    public var redeemed: Bool?
    /// 本机收到服务端兑换成功确认的时间；旧订单和服务端未提供时间时为空。
    public var redeemedAt: Int? = nil
    /// 本机记录下单时的用途，仅用于展示，不作为授权凭据。
    public var isRenewal: Bool? = nil
    public var removedFromHistory: Bool? = nil
    public var id: String { order }
    /// 付款前只接受明确报价；付款后只接受验签确认的实付金额。
    public var paymentDisplayAmount: String? {
        let amount = payAmountConfirmed == true ? payAmount : quotedPayAmount
        guard let amount,
              amount.range(of: #"^[0-9]+(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), value > 0 else { return nil }
        return amount
    }
    public func merging(_ update: Self) -> Self {
        var r = self
        r.days = update.days ?? days; r.price = update.price ?? price
        r.type = update.type ?? type; r.paymentKind = update.paymentKind ?? paymentKind
        r.qrcode = update.qrcode ?? qrcode; r.qrImageURL = update.qrImageURL ?? qrImageURL
        r.payURL = update.payURL ?? payURL
        r.urlscheme = update.urlscheme ?? urlscheme; r.payAmount = update.payAmount ?? payAmount
        r.quotedPayAmount = update.quotedPayAmount ?? quotedPayAmount
        r.discountAmount = update.discountAmount ?? discountAmount
        r.submittedAmount = update.submittedAmount ?? submittedAmount
        r.estimatedPayMin = update.estimatedPayMin ?? estimatedPayMin
        r.estimatedPayMax = update.estimatedPayMax ?? estimatedPayMax
        r.payAmountConfirmed = update.payAmountConfirmed ?? payAmountConfirmed
        r.createdAt = update.createdAt ?? createdAt; r.expiresAt = update.expiresAt ?? expiresAt
        r.status = update.status ?? status
        if r.status == "paid" { r.removedFromHistory = false }
        r.code = update.code ?? code; r.redeemed = update.redeemed ?? redeemed
        r.canRedeem = update.canRedeem ?? canRedeem
        r.redeemedAt = update.redeemedAt ?? redeemedAt
        return r
    }
}
public struct OfficialSourceRedemption: Decodable, Sendable {
    public let ok: Bool
    public let msg: String?
    public let expires: Int?
    public let redeemedAt: Int?

    init(ok: Bool, msg: String? = nil, expires: Int? = nil, redeemedAt: Int? = nil) {
        self.ok = ok
        self.msg = msg
        self.expires = expires
        self.redeemedAt = redeemedAt
    }
}
public struct OfficialSourceEntitlement: Codable, Hashable, Sendable {
    public let ok: Bool
    public let active: Bool
    public let expires: Int?
}
public struct OfficialSourceApplication: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let detail: String
    public let iconURL: URL?
    public let locked: Bool
    public let downloadable: Bool
    public let category: String?
    public let updatedAt: Date?
    public init(id: String, name: String, version: String, detail: String, iconURL: URL?, locked: Bool, downloadable: Bool, category: String? = nil, updatedAt: Date? = nil) {
        self.id = id; self.name = name; self.version = version; self.detail = detail
        self.iconURL = iconURL; self.locked = locked; self.downloadable = downloadable
        self.category = category; self.updatedAt = updatedAt
    }
}
public struct OfficialSourceError: LocalizedError, Sendable {
    public let message: String
    public let code: String?
    public var errorDescription: String? { message }
    public init(_ message: String, code: String? = nil) { self.message = message; self.code = code }
}
