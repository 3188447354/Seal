import Foundation

/// 协议元数据：生效日期、标题统一在这里，不要在多个 View 里手写。
/// 文档展示版本与同意门禁分别管理；AgreementVersion.current 决定是否需要重新确认。
enum AgreementMetadata {
    static let effectiveDate = "2026.11.26"
    /// 隐私政策
    enum Privacy {
        static let displayVersion = 3
        static let effectiveDate = AgreementMetadata.effectiveDate
        static let title = "隐私政策"
    }

    /// 用户协议
    enum Terms {
        static let effectiveDate = AgreementMetadata.effectiveDate
        static let title = "用户协议"
    }
}
