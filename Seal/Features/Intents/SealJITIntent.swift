import AppIntents
import Foundation

/// Uses Seal's live container and the same operation lease and installed identity as the drawer.
struct SealJITApp: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "可调试应用")
    static let defaultQuery = SealJITAppQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { .init(title: "\(name)", subtitle: "\(id)") }
}

struct SealJITAppQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [SealJITApp] {
        guard !identifiers.isEmpty, let model = SealAppEnvironment.container?.appsViewModel else { return [] }
        await model.load()
        // A saved shortcut may run before the drawer opens. Only check its own local targets.
        let requested = Set(identifiers)
        for record in model.installedApps where requested.contains(JITEligibility.Install(record).bundleID) {
            try Task.checkCancellation()
            await model.refreshLocalJITPermission(for: record)
        }
        let apps = eligibleApps(in: model)
        return identifiers.compactMap { id in apps.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [SealJITApp] {
        try await suggestedEntities().filter {
            string.isEmpty || $0.name.localizedCaseInsensitiveContains(string) || $0.id.localizedCaseInsensitiveContains(string)
        }
    }

    @MainActor
    func suggestedEntities() async throws -> [SealJITApp] {
        guard let model = SealAppEnvironment.container?.appsViewModel else { return [] }
        await model.load()
        return eligibleApps(in: model).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @MainActor
    private func eligibleApps(in model: AppsViewModel) -> [SealJITApp] {
        var seen: Set<String> = []
        return model.installedApps.compactMap { app in
            let id = JITEligibility.Install(app).bundleID
            guard model.canOfferJIT(for: app), seen.insert(id.lowercased()).inserted else { return nil }
            return SealJITApp(id: id, name: app.displayName)
        }
    }
}

struct SealEnableJITIntent: AppIntent {
    static let title: LocalizedStringResource = "启用 JIT"
    static let openAppWhenRun = true
    @Parameter(title: "应用") var app: SealJITApp

    static var parameterSummary: some ParameterSummary {
        Summary("为\(\.$app)启用 JIT")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let model = SealAppEnvironment.container?.appsViewModel else {
            throw JITIntentError("请先打开 Seal。")
        }
        await model.load()
        guard let target = model.installedApps.first(where: { JITEligibility.Install($0).bundleID == app.id }) else {
            throw JITIntentError("请在快捷指令中重新选择已安装的应用。")
        }
        try Task.checkCancellation()
        if let failure = await model.enableJIT(bundleIdentifier: app.id, appName: target.displayName,
                                               expectedInstall: JITEligibility.Install(target)) {
            throw JITIntentError(failure.title + "。" + failure.recovery)
        }
        return .result(value: "\(target.displayName) 已完成 JIT 调试。")
    }

    private struct JITIntentError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
