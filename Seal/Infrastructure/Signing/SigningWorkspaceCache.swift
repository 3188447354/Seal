import CryptoKit
import Foundation

/// 完整签名的「解压结果」工作区缓存（2026-11-24，用户需求「准备应用根治」）。
///
/// 背景：完整重签每次都全价重付解压（真机 2026-11-24：RDR 2.88 GB 解压 67 秒），
/// 而同一源 IPA 重复签名（续签回落完整重签、安装失败重试、换目标 Bundle ID）
/// 的解压结果完全相同。
///
/// 设计与安全边界：
///  - 只缓存**解压刚完成、未做任何签名改写**的原始树；bundle ID / 显示名 / 图标 /
///    安装标记等签名相关改写（Stage B）永远在本次工作区的克隆上现做 ⇒
///    判据与「直解」完全一致，不引入任何新的签名语义；
///  - key = 源 IPA 的流式 SHA256（CryptoKit，硬件加速，2.9 GB 约数秒）；
///    manifest 存于槽位**外**（`manifest-v2.json` 与 `prepared/` 平级），
///    避免恢复时把 manifest 带进工作区、最后被打进 IPA；
///  - `FileManager.copyItem` 在 APFS 同卷走 clonefile（写时复制）⇒ 恢复秒级，
///    且签名阶段对克隆的改写不会污染缓存原件；不支持克隆的卷回退全量拷贝（慢但正确）；
///  - LRU-1：只有一个槽位，换指纹即整体替换；
///  - 空间闸门：槽位树体积 + 2 GB 余量才允许入槽，否则跳过（只影响下次命中率）；
///  - **`layoutOnly`（profile-only 续签）不经过本缓存**（该路径本就免解压重活）；
///  - 任何环节失败都静默回落全量解压，绝不影响签名正确性；坏包（无唯一主应用）
///    不入槽（入槽点在 `SigningWorkspace.prepare` 的主应用结构校验之后）。
enum SigningWorkspaceCache {
    private static let queue = DispatchQueue(label: "Seal.SigningWorkspaceCache")
    private static let manifestFileName = "manifest-v2.json"
    private static let slotDirectoryName = "prepared"
    /// 入槽后要求卷上仍保留的空闲余量。
    private static let minimumFreeHeadroom: UInt64 = 2 * 1024 * 1024 * 1024

    private struct Manifest: Codable {
        let fingerprint: String
        let createdAt: Date
    }

    private static var cacheRootURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Seal/SigningWorkspaceCache", isDirectory: true)
    }

    /// 流式计算源 IPA 的 SHA256（读失败返回 nil，调用方按「不走缓存」处理）。
    static func sourceFingerprint(of ipaURL: URL) -> String? {
        guard let stream = InputStream(url: ipaURL) else { return nil }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        let bufferSize = 1 << 20
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while !Task.isCancelled {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read < 0 { return nil }
            if read == 0 { break }
            hasher.update(data: UnsafeRawBufferPointer(start: buffer, count: read))
        }
        guard !Task.isCancelled else { return nil }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 把指纹匹配的缓存树克隆进本次工作区。成功返回 true；任何失败返回 false，
    /// 并把 `destination` 恢复成空目录，让调用方继续走全量解压。
    static func restore(fingerprint: String, into destination: URL) -> Bool {
        queue.sync {
            let fileManager = FileManager.default
            let slot = cacheRootURL.appendingPathComponent(slotDirectoryName, isDirectory: true)
            let manifestURL = cacheRootURL.appendingPathComponent(manifestFileName)
            guard
                let data = try? Data(contentsOf: manifestURL),
                let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                manifest.fingerprint == fingerprint,
                isValidPreparedTree(at: slot)
            else { return false }
            let staging = destination.deletingLastPathComponent().appendingPathComponent(
                destination.lastPathComponent + ".cache-restore",
                isDirectory: true
            )
            defer { try? fileManager.removeItem(at: staging) }
            do {
                if fileManager.fileExists(atPath: staging.path) {
                    try fileManager.removeItem(at: staging)
                }
                try fileManager.copyItem(at: slot, to: staging)
                try fileManager.removeItem(at: destination)
                try fileManager.moveItem(at: staging, to: destination)
                return true
            } catch {
                try? fileManager.removeItem(at: destination)
                try? fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                return false
            }
        }
    }

    /// 把刚解压完成、结构校验通过（唯一主应用）的原始树克隆入槽。
    /// 空间不足或任何失败都静默放弃（可下次再存），不影响当前签名。
    static func store(treeAt source: URL, fingerprint: String) {
        queue.sync {
            let fileManager = FileManager.default
            let root = cacheRootURL
            let slot = root.appendingPathComponent(slotDirectoryName, isDirectory: true)
            let manifestURL = root.appendingPathComponent(manifestFileName)
            do {
                try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
                let treeBytes = directorySize(at: source)
                let freeBytes = (try? fileManager.attributesOfFileSystem(forPath: root.path))?[
                    .systemFreeSize
                ] as? UInt64 ?? 0
                guard freeBytes > treeBytes + minimumFreeHeadroom else { return }

                // Invalidate the old fingerprint before changing the tree. A process
                // termination during the copy must leave a cache miss.
                if fileManager.fileExists(atPath: manifestURL.path) {
                    try fileManager.removeItem(at: manifestURL)
                }
                if fileManager.fileExists(atPath: slot.path) {
                    try fileManager.removeItem(at: slot)
                }
                try fileManager.copyItem(at: source, to: slot)
                let manifest = Manifest(fingerprint: fingerprint, createdAt: Date())
                try JSONEncoder().encode(manifest).write(to: manifestURL, options: [.atomic])
            } catch {
                // If invalidation itself failed, the previous tree is still intact.
                if !fileManager.fileExists(atPath: manifestURL.path) {
                    try? fileManager.removeItem(at: slot)
                }
            }
        }
    }

    /// 槽位是否仍是「一份可用的解压树」：Payload 存在且恰有一个 .app。
    private static func isValidPreparedTree(at tree: URL) -> Bool {
        let fileManager = FileManager.default
        let payload = tree.appendingPathComponent("Payload", isDirectory: true)
        guard let apps = try? fileManager.contentsOfDirectory(
            at: payload,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        return apps.filter { $0.pathExtension.lowercased() == "app" }.count == 1
    }

    private static func directorySize(at url: URL) -> UInt64 {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard
                let values = try? fileURL.resourceValues(forKeys: [.totalFileSizeKey, .isRegularFileKey]),
                values.isRegularFile == true
            else { continue }
            total += UInt64(Swift.max(0, values.totalFileSize ?? 0))
        }
        return total
    }
}
