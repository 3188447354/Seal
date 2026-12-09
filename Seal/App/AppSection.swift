import Foundation

enum AppSection: String, CaseIterable, Hashable {
    case sources
    case apps
    case box
    case settings

    var title: String {
        switch self {
        case .apps: "应用"
        case .sources: "源"
        case .box: "Box"
        case .settings: "我的"
        }
    }

    var systemImage: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .sources: "square.stack.3d.up"
        case .box: "shippingbox.fill"
        case .settings: "person.crop.circle"
        }
    }
}
