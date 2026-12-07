import Foundation

/// Resolve only archive-validated guest libraries. No host filesystem
/// lookup, arbitrary dlsym, or host pointer is exposed to the interpreter.
enum GuestImageGraph {
    struct Image {
        let url: URL
        let slice: IPAPluginMachO.Slice
        var dependencies: [Int32] = []
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func make(_ bundle: BoxArchiveInspection.PreparedBundle) throws -> [Image] {
        let root = bundle.appURL.standardizedFileURL
        let rootPath = root.path
        let allowed = Set(bundle.embeddedLibraries.filter { $0.architectures.contains("arm64") }.map(\.relativePath))
        func select(_ url: URL, type: UInt64) throws -> IPAPluginMachO.Slice {
            let slices = try IPAPluginMachO.read(url, fileType: type, ignoringLegacyArchitectures: true)
            guard let slice = slices.first(where: { IPAPluginMachO.isDeviceIOS($0) && IPAPluginMachO.architectureName($0) == "arm64" }) else {
                throw Failure("缺少标准 ARM64 切片：\(url.lastPathComponent)")
            }
            return slice
        }
        let main = bundle.executableURL.standardizedFileURL
        var images = [Image(url: main, slice: try select(main, type: 2))]
        var indices = [main.path: 0]
        var inherited: [[URL]] = [[]]
        // Only these exact system install names map to a small, implemented
        // guest-memory ABI; no system dylib is loaded into the extension.
        let systemNames: Set<String> = [
            "/usr/lib/libSystem.B.dylib", "/usr/lib/libSystem.dylib",
            "/usr/lib/system/libsystem_c.dylib", "/usr/lib/system/libsystem_platform.dylib"
        ]
        let objcNames: Set<String> = [
            "/usr/lib/libobjc.A.dylib", "/usr/lib/libobjc.dylib",
            "/System/Library/Frameworks/Foundation.framework/Foundation"
        ]
        func inside(_ url: URL) -> Bool {
            url.standardizedFileURL.path.hasPrefix(rootPath + "/")
        }
        func expand(_ path: String, loader: URL) -> URL? {
            let bases: [(String, URL)] = [
                ("@loader_path/", loader.deletingLastPathComponent()),
                ("@executable_path/", main.deletingLastPathComponent())
            ]
            for (prefix, base) in bases where path.hasPrefix(prefix) {
                let result = base.appendingPathComponent(String(path.dropFirst(prefix.count))).standardizedFileURL
                if result.path == rootPath || inside(result) { return result }
            }
            if path == "@loader_path" { return loader.deletingLastPathComponent() }
            if path == "@executable_path" { return main.deletingLastPathComponent() }
            return nil
        }
        var i = 0
        while i < images.count {
            let image = images[i]
            let local = image.slice.commands.compactMap(IPAPluginMachO.rpathPath).compactMap { expand($0, loader: image.url) }
            let search = local + inherited[i]
            var targets: [Int32] = []
            for command in image.slice.commands {
                guard let name = IPAPluginMachO.libraryPath(command) else { continue }
                let weak = IPAPluginMachO.requiredLibraryPath(command) == nil
                if systemNames.contains(name) { targets.append(-1); continue }
                if objcNames.contains(name) { targets.append(-3); continue }
                let candidates: [URL]
                if name.hasPrefix("@rpath/") {
                    let tail = String(name.dropFirst("@rpath/".count))
                    candidates = search.map { $0.appendingPathComponent(tail).standardizedFileURL }
                } else if let url = expand(name, loader: image.url) {
                    candidates = [url]
                } else { candidates = [] }
                let valid = candidates.filter { url in
                    guard inside(url) else { return false }
                    let relative = String(url.path.dropFirst(rootPath.count + 1))
                    return allowed.contains(relative)
                }
                guard let url = valid.first else {
                    if weak { targets.append(-2); continue }
                    throw Failure("未接入的动态库：\(name)")
                }
                if let index = indices[url.path] {
                    targets.append(Int32(index))
                } else {
                    guard images.count < 32 else { throw Failure("动态库数量超出运行限制。") }
                    let index = images.count
                    images.append(Image(url: url, slice: try select(url, type: 6)))
                    indices[url.path] = index
                    inherited.append(search)
                    targets.append(Int32(index))
                }
            }
            images[i].dependencies = targets
            i += 1
        }
        return images
    }
}
