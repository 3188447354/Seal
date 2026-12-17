import CryptoKit
import SwiftUI

struct AutomaticRenewalShortcutImportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var localFile: URL?
    @State private var failure: String?

    var body: some View {
        if let localFile {
            ShareSheet(activityItems: [localFile])
                .ignoresSafeArea()
        } else if let failure {
            SealDrawer(title: "无法添加快捷指令", heightTier: .notice) {
                Text(failure)
                    .foregroundStyle(.secondary)
            } footer: {
                Button("知道了") { dismiss() }
                    .sealPrimaryAction(cornerRadius: 14)
            }
        } else {
            ProgressView()
                .task {
                    do {
                        guard let file = try AutomaticRenewalShortcut.prepareShareFile() else {
                            failure = "请更新 Seal 后，重新添加「Seal 自动续签」。"
                            return
                        }
                        localFile = file
                    } catch {
                        failure = "请检查可用存储空间，再重新添加「Seal 自动续签」。"
                    }
                }
        }
    }
}

extension AutomaticRenewalShortcut {
    static func bundledFile(in bundle: Bundle = .main) -> URL? {
        func file(for identifier: String) -> URL? {
            let key = SHA256.hash(data: Data(identifier.lowercased().utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard let folder = bundle.resourceURL?.appending(path: "RenewalShortcuts/\(key)") else {
                return nil
            }
            let manager = FileManager.default
            for stem in ["SealRenewal", name] {
                let file = folder.appending(path: stem + ".shortcut")
                if manager.isReadableFile(atPath: file.path),
                   (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    return file
                }
            }
            // 旧包的中文名经部分解压工具转码。只在对应标识目录内识别唯一的已封装文件。
            let candidates = (try? manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ))?.filter { $0.pathExtension.lowercased() == "shortcut" }
            guard let candidates, candidates.count == 1, let file = candidates.first,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: 4)) == Data("AEA1".utf8) ? file : nil
        }

        // App Intent 动作绑定 Bundle ID。重签后优先匹配当前标识，缺少专用文件时仅使用原版。
        let original = BundleIDPolicy.canonicalSealBundleIdentifier(bundle: bundle)
        if let current = bundle.bundleIdentifier, current != original, let match = file(for: current) {
            return match
        }
        return file(for: original)
    }

    // IPA 内只使用 ASCII 文件名。分享时恢复用户看到的名称，保留 Apple 签名文件的全部字节。
    static func prepareShareFile(in bundle: Bundle = .main,
                                 temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> URL? {
        guard let source = bundledFile(in: bundle) else { return nil }
        let data = try Data(contentsOf: source)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let folder = temporaryDirectory.appending(path: "SealRenewalShortcut/\(digest)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: name + ".shortcut")
        try data.write(to: destination, options: .atomic)
        return destination
    }
}
