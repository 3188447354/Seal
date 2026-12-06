import Foundation

/// 只在用户上拉到实际列表底部时显示；回看、惯性、程序滚动均不触发。
public struct SourceListEndHintState: Equatable, Sendable {
    public private(set) var isVisible = false
    public private(set) var pullDistance: Double = 0
    public init() {}
    public mutating func update(offset: Double, remaining: Double, dragging: Bool,
                                velocityY: Double, reachedLastPage: Bool) {
        guard reachedLastPage, dragging, offset > 0, remaining <= 2, velocityY <= 1 else {
            self = Self(); return
        }
        if velocityY < -1 { isVisible = true }
        pullDistance = isVisible ? min(80, max(0, -remaining)) : 0
    }
}
