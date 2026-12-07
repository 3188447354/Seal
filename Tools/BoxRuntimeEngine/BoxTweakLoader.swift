import Foundation

/// Explicitly enabled, developer-owned dylibs inside the immutable prepared
/// Guest copy. Does not inject into another installed app or change dyld policy.
enum BoxTweakLoader {
    static func validate(_ ids: [UUID], prepared: BoxPreparedIPA, module: URL) throws -> [URL] {
        guard ids.count <= 64, Set(ids).count == ids.count else {
            throw BoxJITLess.Failure("插件运行清单无效。")
        }
        let bundle = prepared.bundle
        return try ids.map { id in
            let path = BoxLiveProcess.pluginPath(id)
            guard let image = bundle.embeddedLibraries.first(where: { $0.relativePath == path }),
                  image.hasSignature else {
                throw BoxJITLess.Failure("未找到已校验的签名插件：\(id.uuidString)")
            }
            let url = try BoxSandbox.regular(bundle.appURL.resolvingSymlinksInPath().appendingPathComponent(path))
            guard url != module.resolvingSymlinksInPath() else {
                throw BoxJITLess.Failure("插件不能重复声明 Guest 入口模块。")
            }
            return url
        }
    }
}
