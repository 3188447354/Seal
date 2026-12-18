import Foundation

/// Per-guest runtime settings (MJ approved 2026-12-18), persisted in
/// host UserDefaults and mirrored into the active container's
/// LCContainerInfo.plist for the guest-process toggles
/// (diagnostics/crash capture). Only settings with real behaviour
/// exist here: run mode switches multitask/classic at launch,
/// background keep-alive decides whether returning home hides or
/// closes the guest, diagnostics gates detailed box.log lines from
/// the guest bootstrap/plugin loader, crash capture installs the
/// uncaught-exception recorder. Renderer/architecture/JIT rows were
/// removed instead of faking them.
struct BoxRuntimeSettings: Codable, Equatable, Sendable {
    var mode: String = "multitask" // multitask | classic
    var backgroundKeepAlive: Bool = true
    var diagnostics: Bool = false
    var crashCapture: Bool = true
}

enum BoxRuntimeSettingsStore {
    private static func key(_ appID: UUID) -> String {
        "box.runtimeSettings." + appID.uuidString
    }

    static func load(appID: UUID) -> BoxRuntimeSettings {
        guard let data = UserDefaults.standard.data(forKey: key(appID)),
              let settings = try? JSONDecoder().decode(
                BoxRuntimeSettings.self, from: data)
        else { return BoxRuntimeSettings() }
        return settings
    }

    static func save(_ settings: BoxRuntimeSettings, appID: UUID) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: key(appID))
        }
    }

    static func presentation(appID: UUID, isRunning: Bool)
        -> BoxRuntimeSettingsPresentation {
        let settings = load(appID: appID)
        return BoxRuntimeSettingsPresentation(
            choices: [.mode: .init(
                currentID: settings.mode,
                options: [.init(id: "multitask", title: "多任务"),
                          .init(id: "classic", title: "经典")])],
            toggles: [.background: settings.backgroundKeepAlive,
                      .diagnostics: settings.diagnostics,
                      .crashCapture: settings.crashCapture],
            editableChoices: [.mode],
            editableToggles: [.background, .diagnostics, .crashCapture],
            isolationTitle: "当前容器隔离",
            permissionsTitle: "系统默认",
            isRunning: isRunning)
    }

    @discardableResult
    static func apply(_ action: BoxRuntimeSettingsAction, appID: UUID)
        -> BoxRuntimeSettings {
        var settings = load(appID: appID)
        switch action {
        case .choose(.mode, let id) where id == "multitask" || id == "classic":
            settings.mode = id
        case .choose:
            break
        case .toggle(.background, let value):
            settings.backgroundKeepAlive = value
        case .toggle(.diagnostics, let value):
            settings.diagnostics = value
        case .toggle(.crashCapture, let value):
            settings.crashCapture = value
        }
        save(settings, appID: appID)
        BoxLog.write("runtime settings app=\(appID) mode=\(settings.mode) "
            + "background=\(settings.backgroundKeepAlive) "
            + "diagnostics=\(settings.diagnostics) crash=\(settings.crashCapture)")
        return settings
    }
}
