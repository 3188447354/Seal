import Foundation

enum BoxRuntimeChoiceField: String, CaseIterable, Hashable {
    case mode = "运行模式"
    case renderer = "渲染引擎"
    case architecture = "进程架构"
}

enum BoxRuntimeToggleField: String, CaseIterable, Hashable {
    case jit = "JIT（即时编译）"
    case diagnostics = "调试日志"
    case crashCapture = "崩溃捕获"
    case background = "后台运行"
}

struct BoxRuntimeOption: Identifiable, Equatable {
    let id: String
    let title: String
}

struct BoxRuntimeChoicePresentation: Equatable {
    var currentID: String?
    var options: [BoxRuntimeOption] = []

    var currentTitle: String? {
        options.first { $0.id == currentID }?.title
    }
}

enum BoxRuntimeSettingsAction: Equatable {
    case choose(BoxRuntimeChoiceField, String)
    case toggle(BoxRuntimeToggleField, Bool)
}

/// Service-supplied snapshot, not proof of applied runtime capabilities.
struct BoxRuntimeSettingsPresentation: Equatable {
    var choices: [BoxRuntimeChoiceField: BoxRuntimeChoicePresentation] = [:]
    var toggles: [BoxRuntimeToggleField: Bool] = [:]
    var editableChoices: Set<BoxRuntimeChoiceField> = []
    var editableToggles: Set<BoxRuntimeToggleField> = []
    var isolationTitle: String? = nil
    var permissionsTitle: String? = nil
    var isRunning: Bool? = nil

    func permits(_ action: BoxRuntimeSettingsAction) -> Bool {
        guard isRunning == false else { return false }
        switch action {
        case .choose(let field, let id):
            return editableChoices.contains(field) && choices[field]?.options.contains { $0.id == id } == true
        case .toggle(let field, _):
            return editableToggles.contains(field) && toggles[field] != nil
        }
    }
}
