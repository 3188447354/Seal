import CryptoKit
import Foundation
import JavaScriptCore

/// Per-app script assignment follows StikDebug 3.4.0 ScriptStore. Only a local
/// selection can trust custom content. Links cannot run a file by name or path.
struct JITScriptLibrary: Sendable {
    enum LibraryError: LocalizedError {
        case invalidName, invalidSource, tooLarge, changed, duplicate
        var errorDescription: String? {
            switch self {
            case .invalidName: "请选择 .js 文件，文件名不能与内置脚本相同。"
            case .invalidSource: "请检查脚本语法，并使用 UTF-8 编码。"
            case .tooLarge: "请选择不超过 1 MB 的脚本。"
            case .changed: "脚本已更改或移除，请重新选择。"
            case .duplicate: "已有同名脚本，请换个名称。"
            }
        }
    }

    enum Choice: Codable, Equatable, Sendable {
        case automatic
        case bundled(String)
        case local(name: String, digest: String)

        var name: String? {
            switch self {
            case .automatic: nil
            case .bundled(let name), .local(let name, _): name
            }
        }
    }

    static let builtins = ["universal", "legacy", "Geode", "maciOS"]
    static let shared = JITScriptLibrary(directory: URL.applicationSupportDirectory
        .appending(path: "Seal/JITScripts", directoryHint: .isDirectory))
    let directory: URL
    private static let limit = 1_048_576
    private static let prefix = "seal.jit.assignment."

    static func title(_ resource: String) -> String {
        switch resource {
        case "universal": "通用脚本"
        case "legacy": "旧版脚本"
        default: resource
        }
    }

    static func assignment(for id: String, defaults: UserDefaults = .standard) -> Choice {
        guard !id.isEmpty, let data = defaults.data(forKey: prefix + id.lowercased()),
              let choice = try? JSONDecoder().decode(Choice.self, from: data) else { return .automatic }
        return choice
    }

    static func assign(_ choice: Choice, to id: String, defaults: UserDefaults = .standard) {
        guard !id.isEmpty else { return }
        let key = prefix + id.lowercased()
        if choice == .automatic { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(choice), forKey: key) }
    }

    private static func clearAssignments(named name: String, defaults: UserDefaults) {
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) {
            guard let data = value as? Data, let choice = try? JSONDecoder().decode(Choice.self, from: data),
                  case .local(let selected, _) = choice, selected == name else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    static func validName(_ name: String) -> Bool {
        name.utf8.count <= 220 && name.count > 3 && !name.hasPrefix(".") &&
        name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !name.contains("/") && !name.contains("\\") && name.rangeOfCharacter(from: .controlCharacters) == nil &&
        name.lowercased().hasSuffix(".js") && VerifiedJITScript.officialResourceName(for: name) == nil
    }

    func url(for name: String) throws -> URL {
        guard Self.validName(name) else { throw LibraryError.invalidName }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    func scripts() throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter(Self.validName).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func validate(_ source: String) throws {
        guard source.utf8.count <= limit else { throw LibraryError.tooLarge }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !source.contains("\0"),
              let context = JSGlobalContextCreate(nil),
              let script = JSStringCreateWithUTF8CString(source) else { throw LibraryError.invalidSource }
        defer { JSStringRelease(script); JSGlobalContextRelease(context) }
        guard JSCheckScriptSyntax(context, script, nil, 1, nil) else { throw LibraryError.invalidSource }
    }

    static func read(_ url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LibraryError.invalidSource }
        guard (values.fileSize ?? 0) <= limit else { throw LibraryError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw LibraryError.tooLarge }
        guard let source = String(data: data, encoding: .utf8) else { throw LibraryError.invalidSource }
        try validate(source)
        return source
    }

    func importFile(_ source: URL) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let filename = source.lastPathComponent
        guard Self.validName(filename) else { throw LibraryError.invalidName }
        let contents = try Self.read(source)
        let stem = String(filename.dropLast(3))
        var name = filename
        var index = 2
        while FileManager.default.fileExists(atPath: try url(for: name).path) {
            name = "\(stem) (\(index)).js"
            index += 1
        }
        try save(contents, named: name, replacing: false)
        return name
    }

    func save(_ source: String, named name: String, replacing: Bool,
              defaults: UserDefaults = .standard) throws {
        let destination = try url(for: name)
        try Self.validate(source)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let exists = FileManager.default.fileExists(atPath: destination.path)
        guard exists == replacing else { throw exists ? LibraryError.duplicate : LibraryError.changed }
        try Data(source.utf8).write(to: destination, options: replacing ? .atomic : .withoutOverwriting)
        if replacing { Self.clearAssignments(named: name, defaults: defaults) }
    }

    func delete(_ name: String, defaults: UserDefaults = .standard) throws {
        try FileManager.default.removeItem(at: url(for: name))
        Self.clearAssignments(named: name, defaults: defaults)
    }

    func selection(_ name: String) throws -> Choice {
        let source = try Self.read(url(for: name))
        return .local(name: name, digest: Self.digest(source))
    }

    private static func digest(_ source: String) -> String {
        Data(SHA256.hash(data: Data(source.utf8))).base64EncodedString()
    }

    func trustedSource(for choice: Choice) throws -> String {
        guard case .local(let name, let digest) = choice else { throw LibraryError.changed }
        let source = try Self.read(url(for: name))
        guard Self.digest(source) == digest else { throw LibraryError.changed }
        return source
    }
}
