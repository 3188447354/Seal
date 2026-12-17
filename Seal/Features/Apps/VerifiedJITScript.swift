import Foundation
import StikJIT

/// Wraps the vendor script without changing its allocation and breakpoint handling.
enum VerifiedJITScript {
    enum Selection: Equatable, Sendable {
        case automatic
        case bundled(String)
        case unsupported
    }

    static func selection(name: String?, payload: String?, in bundle: Bundle = .main) -> Selection {
        if let payload {
            guard let resource = matchingOfficialResource(for: payload, in: bundle) else {
                return .unsupported
            }
            return .bundled(resource)
        }
        guard let name else { return .automatic }
        return officialResourceName(for: name).map(Selection.bundled) ?? .unsupported
    }

    // An explicit external request takes priority. Unknown payloads never fall through
    // to a locally selected script, and external links cannot trigger custom code.
    static func resolve(_ request: Selection?, assignment: JITScriptLibrary.Choice,
                        appName: String, bundleID: String) -> JITScriptLibrary.Choice? {
        switch request ?? .automatic {
        case .unsupported: return nil
        case .bundled(let name):
            return officialResourceName(for: name).map(JITScriptLibrary.Choice.bundled)
        case .automatic:
            switch assignment {
            case .local where request == nil: return assignment
            case .bundled(let name) where JITScriptLibrary.builtins.contains(name): return assignment
            default: return .bundled(defaultResource(for: appName, bundleIdentifier: bundleID))
            }
        }
    }

    static func defaultResource(for appName: String, bundleIdentifier: String) -> String {
        let identifier = bundleIdentifier.lowercased()
        let components = identifier.split(separator: ".")
        let hasTeamSuffix = components.last.map { suffix in
            suffix.utf8.count == 10 && suffix.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        } ?? false
        let base = hasTeamSuffix ? components.dropLast().joined(separator: ".") : identifier
        switch base {
        case "com.utmapp.utm", "com.flyinghead.flycast",
             "me.oatmealdome.dolphinios", "me.oatmealdome.dolphinios-njb",
             "me.oatmealdome.dolphinios-njb-patreon-beta", "me.oatmealdome.dolphinios-njb-debug":
            return "legacy"
        case "com.geode.launcher":
            return "Geode"
        default:
            break
        }

        switch appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "utm", "dolphinios", "flycast", "armsx2 ios": return "legacy"
        case "geode": return "Geode"
        case "macios": return "maciOS"
        default: return "universal"
        }
    }

    static func officialResourceName(for requestedName: String?) -> String? {
        switch requestedName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "universal", "universal.js", "melonx", "melonx.js": return "universal"
        case "legacy", "legacy.js": return "legacy"
        case "geode", "geode.js": return "Geode"
        case "macios", "macios.js": return "maciOS"
        default: return nil
        }
    }

    static func officialScript(named name: String) throws -> StikJIT.Script {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "StikDebugScripts") else {
            throw StikJITError.scriptUnavailable
        }
        return .custom(url)
    }

    static func matchingOfficialResource(for encodedScript: String, in bundle: Bundle = .main) -> String? {
        guard encodedScript.utf8.count <= 350_000 else { return nil }
        var normalized = encodedScript
            .replacingOccurrences(of: " ", with: "+")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = normalized.utf8.count % 4
        if padding != 0 { normalized += String(repeating: "=", count: 4 - padding) }
        guard let incoming = Data(base64Encoded: normalized), !incoming.isEmpty else { return nil }
        return JITScriptLibrary.builtins.first { name in
            guard let url = bundle.url(
                forResource: name, withExtension: "js", subdirectory: "StikDebugScripts"
            ), let bundled = try? Data(contentsOf: url) else { return false }
            return incoming == bundled
        }
    }

    static func prepare(_ script: StikJIT.Script) throws -> StikJIT.Script {
        let source: String
        switch script {
        case .universal:
            source = try bundledSource("universal")
        case .legacy:
            source = try bundledSource("legacy")
        case .custom(let url):
            source = try String(contentsOf: url, encoding: .utf8)
        case .customBase64(let encoded):
            guard let data = Data(base64Encoded: encoded), let value = String(data: data, encoding: .utf8) else {
                throw StikJITError.scriptUnavailable
            }
            source = value
        @unknown default:
            throw StikJITError.scriptUnavailable
        }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StikJITError.scriptUnavailable
        }
        return .customBase64(Data(try wrappedSource(source).utf8).base64EncodedString())
    }

    private static func bundledSource(_ name: String) throws -> String {
        guard let url = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("StikJIT.framework", isDirectory: true),
            let framework = Bundle(url: url),
            let script = framework.url(forResource: name, withExtension: "js") else {
            throw StikJITError.scriptUnavailable
        }
        return try String(contentsOf: script, encoding: .utf8)
    }

    static func wrappedSource(_ source: String) throws -> String {
        let scriptLiteral = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        return #"""
        (function(nativeSend, targetPID, report) {
            let attached = false;
            let detachAttempted = false;
            let detached = false;
            let reportedStop = false;

            function replyKind(reply) {
                if (reply === "OK") return "OK";
                if (!reply) return "empty";
                if (/^[TSEWX][0-9a-f]{2}/i.test(reply)) return reply.slice(0, 3);
                return "unexpected";
            }

            function checkedSend(command) {
                const attach = /^vAttach;([0-9a-f]+)$/i.exec(command);
                if (attach) {
                    if (attached || detached || parseInt(attach[1], 16) !== targetPID) {
                        throw new Error("Unexpected JIT attach target");
                    }
                    const reply = nativeSend(command);
                    if (reply !== "OK" && !/^[TS][0-9a-f]{2}/i.test(reply)) {
                        throw new Error("JIT attach was rejected: " + replyKind(reply));
                    }
                    attached = true;
                    report("Seal JIT attach confirmed");
                    return reply;
                }

                const detach = /^D(?:;([0-9a-f]+))?$/i.exec(command);
                if (detach) {
                    if (!attached || detached) throw new Error("JIT detach without a confirmed attach");
                    if (detach[1] && parseInt(detach[1], 16) !== targetPID) {
                        throw new Error("Unexpected JIT detach target");
                    }
                    detachAttempted = true;
                    const reply = nativeSend(command);
                    if (reply !== "OK") throw new Error("JIT detach was not confirmed: " + replyKind(reply));
                    detached = true;
                    report("Seal JIT detach confirmed");
                    return reply;
                }

                let reply = nativeSend(command);
                if (attached && /^(?:[cC]|vCont;)/.test(command) && /^[WX][0-9a-f]{2}/i.test(reply)) {
                    attached = false;
                    throw new Error("JIT target exited: " + replyKind(reply));
                }
                if (attached && !reportedStop && /^(?:[cC]|vCont;)/.test(command)) {
                    reportedStop = true;
                    report("Seal JIT first stop reply: " + replyKind(reply));
                    // A short stop reply has no register or thread fields.
                    // Query the current stop once before the script parses it.
                    if (/^S[0-9a-f]{2}$/i.test(reply)) {
                        const detailed = nativeSend("?");
                        report("Seal JIT queried stop reply: " + replyKind(detailed));
                        if (/^T[0-9a-f]{2}/i.test(detailed)) reply = detailed;
                    }
                }
                if (attached && /^(?:[cC]|vCont;)/.test(command) && !reply) {
                    throw new Error("JIT target did not return a stop reply");
                }
                return reply;
            }

            try {
                const runScript = new Function("send_command", \#(scriptLiteral));
                runScript(checkedSend);
                if (!detached) throw new Error("JIT script completed without a confirmed detach");
            } finally {
                if (attached && !detached && !detachAttempted) {
                    const reply = nativeSend("D");
                    report("Seal JIT cleanup detach: " + replyKind(reply));
                }
            }
        })(send_command, get_pid(), log);
        """#
    }
}
