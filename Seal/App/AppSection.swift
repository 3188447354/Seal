import Foundation

enum AppSection: String, CaseIterable, Hashable {
    case apps
    case sources
    #if DEBUG || BOX_RUNTIME_TEST
    case container
    #endif
    case settings

    var title: String {
        switch self {
        case .apps: "应用"
        case .sources: "源"
        #if DEBUG || BOX_RUNTIME_TEST
        case .container: "Box"
        #endif
        case .settings: "我的"
        }
    }

    var systemImage: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .sources: "square.stack.3d.up"
        #if DEBUG || BOX_RUNTIME_TEST
        case .container: "shippingbox"
        #endif
        case .settings: "person.crop.circle"
        }
    }
}
