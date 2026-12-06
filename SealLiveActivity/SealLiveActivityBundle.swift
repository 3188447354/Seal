import SwiftUI
import WidgetKit

/// Live Activity 的视图必须住在 widget 扩展里，所以有这样一个只有一行的入口 target。
///
/// 桌面有效期组件复用同一个 WidgetKit 扩展。
@main
struct SealLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        PairingLiveActivityWidget()
        RenewalLiveActivityWidget()
        SealExpiryWidget()
        SigningOverviewWidget()
    }
}
