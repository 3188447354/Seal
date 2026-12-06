import Foundation

public struct OfficialSourceExpiryPlan: Equatable, Sendable {
    public let daysBefore: Int
    public let fireDate: Date

    public init(daysBefore: Int, fireDate: Date) {
        self.daysBefore = daysBefore
        self.fireDate = fireDate
    }
}

/// 把服务端返回的到期时间换算成本地提醒时间；纯值计算，便于测试。
public struct OfficialSourceExpiryPlanner: Sendable {
    public static let thresholds = [7, 3, 1]

    public init() {}

    public func plans(expires: Int, now: Date = Date(), calendar: Calendar = .current) -> [OfficialSourceExpiryPlan] {
        guard expires > 0 else { return [] }
        let expiry = Date(timeIntervalSince1970: TimeInterval(expires))
        guard expiry > now else { return [] }

        return Self.thresholds.compactMap { daysBefore in
            guard let day = calendar.date(byAdding: .day, value: -daysBefore, to: expiry) else { return nil }
            var components = calendar.dateComponents([.year, .month, .day], from: day)
            components.hour = 12
            components.minute = 0
            components.second = 0
            guard let fireDate = calendar.date(from: components), fireDate > now else { return nil }
            return OfficialSourceExpiryPlan(daysBefore: daysBefore, fireDate: fireDate)
        }
    }
}
