import Foundation

enum IPAVersionMetadata {
    static func text(_ value: Any?) -> String? {
        let value = (value as? String) ?? (value as? NSNumber)?.stringValue
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalize(_ info: inout [String: Any]) {
        info["CFBundleShortVersionString"] = text(info["CFBundleShortVersionString"]) ?? "1.0"
        info["CFBundleVersion"] = text(info["CFBundleVersion"]) ?? "1"
    }
}
