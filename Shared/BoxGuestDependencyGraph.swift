import Foundation

/// A bounded, read-only dependency inventory. System paths are classified but
/// not resolved against dyld's shared cache. This does not grant code execution.
struct BoxGuestDependencySummary: Codable, Equatable, Sendable {
    let architecture: String
    let bundledImages: Int
    let systemReferences: Int
    let missingRequired: Int
    let missingWeak: Int
}

enum BoxGuestDependencyGraph {
    private struct Visit: Hashable {
        let path: String
        let runpaths: [String]
    }
    private enum Target {
        case bundled(URL)
        case system(String)
        case missing
    }

    static func inspect(bundle: URL, executable: URL, images: [BoxGuestImageInfo],
                        cancelled: () -> Bool = { false }) throws -> [BoxGuestDependencySummary] {
        let root = bundle.standardizedFileURL.resolvingSymlinksInPath()
        let main = executable.standardizedFileURL.resolvingSymlinksInPath()
        guard main.path.hasPrefix(root.path + "/"), !images.isEmpty,
              images.count <= 64 else { throw BoxLiveProcessError.archiveRejected }
        return try images.map { image in
            try inspectArchitecture(root: root, main: main, image: image, cancelled: cancelled)
        }
    }

    private static func inspectArchitecture(root: URL, main: URL, image: BoxGuestImageInfo,
                                            cancelled: () -> Bool) throws -> BoxGuestDependencySummary {
        var pending: [(URL, BoxGuestImageInfo, [String])] = [(main, image, [])]
        var visited = Set<Visit>()
        var bundled = Set<String>()
        var system = Set<String>()
        var required = Set<String>()
        var weak = Set<String>()
        var parsed: [String: BoxGuestImageInfo] = [:]
        var edges = 0
        while let (url, current, inherited) = pending.popLast() {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let local = current.runpaths.compactMap {
                expand($0, loader: url, main: main)
            }.filter { isInside($0, root: root) || isSystem($0.path) }.map(\.path)
            // Nearest loader runpaths precede inherited ones. Keep stable order
            // and remove duplicates to terminate ordinary dependency cycles.
            var seen = Set<String>()
            let runpaths = (local + inherited).filter { seen.insert($0).inserted }
            guard runpaths.count <= 256 else { throw BoxLiveProcessError.archiveRejected }
            let visit = Visit(path: url.path, runpaths: runpaths)
            guard visited.insert(visit).inserted else { continue }
            guard visited.count <= 512 else { throw BoxLiveProcessError.archiveRejected }
            for dependency in current.dependencies {
                edges += 1
                guard edges <= 8192 else { throw BoxLiveProcessError.archiveRejected }
                if cancelled() { throw CancellationError() }
                let key = url.path + "\u{0}" + dependency
                let target = try resolve(dependency, loader: url, main: main, root: root, runpaths: runpaths)
                switch target {
                case .system(let path):
                    system.insert(path)
                case .missing:
                    // If a name is both strong and weak in one image, treat it
                    // as strong: the inspector records weak-only names below.
                    if current.weakDependencies.contains(dependency) {
                        weak.insert(key)
                    } else {
                        required.insert(key)
                    }
                case .bundled(let library):
                    var next: BoxGuestImageInfo
                    if let cached = parsed[library.path] {
                        next = cached
                    } else {
                        let candidates = try BoxGuestImageInspector.inspect(library, library: true)
                        guard let matched = candidates.first(where: { $0.architecture == image.architecture })
                                ?? (image.architecture == "arm64e" ? candidates.first(where: { $0.architecture == "arm64" }) : nil) else {
                            throw BoxLiveProcessError.archiveRejected
                        }
                        next = matched
                        parsed[library.path] = matched
                    }
                    bundled.insert(library.path)
                    pending.append((library, next, runpaths))
                }
            }
        }
        return .init(architecture: image.architecture, bundledImages: bundled.count,
                     systemReferences: system.count, missingRequired: required.count,
                     missingWeak: weak.subtracting(required).count)
    }

    private static func isInside(_ url: URL, root: URL) -> Bool {
        url.path == root.path || url.path.hasPrefix(root.path + "/")
    }

    private static func isSystem(_ path: String) -> Bool {
        path == "/usr/lib" || path.hasPrefix("/usr/lib/")
            || path == "/System/Library" || path.hasPrefix("/System/Library/")
    }

    private static func expand(_ path: String, loader: URL, main: URL) -> URL? {
        if path == "@loader_path" { return loader.deletingLastPathComponent() }
        if path == "@executable_path" { return main.deletingLastPathComponent() }
        if path.hasPrefix("@loader_path/") {
            return loader.deletingLastPathComponent().appendingPathComponent(String(path.dropFirst(13))).standardizedFileURL
        }
        if path.hasPrefix("@executable_path/") {
            return main.deletingLastPathComponent().appendingPathComponent(String(path.dropFirst(17))).standardizedFileURL
        }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        return nil
    }

    private static func resolve(_ path: String, loader: URL, main: URL, root: URL,
                                runpaths: [String]) throws -> Target {
        let candidates: [URL]
        if path.hasPrefix("@rpath/") {
            let tail = String(path.dropFirst(7))
            guard !tail.isEmpty, !tail.hasPrefix("/") else { return .missing }
            candidates = runpaths.map { URL(fileURLWithPath: $0).appendingPathComponent(tail).standardizedFileURL }
        } else {
            candidates = expand(path, loader: loader, main: main).map { [$0] } ?? []
        }
        for candidate in candidates {
            // System-cache availability cannot be established here. Report
            // these separately instead of claiming an actual dyld resolution.
            if isSystem(candidate.path) { return .system(candidate.path) }
            guard isInside(candidate, root: root), candidate != root else { continue }
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            let real = candidate.resolvingSymlinksInPath()
            let values = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard real.path == candidate.path, isInside(real, root: root),
                  values.isRegularFile == true, values.isSymbolicLink == false else {
                throw BoxLiveProcessError.archiveRejected
            }
            return .bundled(real)
        }
        return .missing
    }
}
