import Combine
import Foundation

/// Retains access from the scene callback through foreground and onboarding transitions.
final class SealIncomingURL: Identifiable, Sendable {
    let id = UUID()
    let receivedAt = ContinuousClock.now
    let url: URL
    let key: URL
    private let hasSecurityScope: Bool
    private let snapshot: Task<Snapshot?, Never>?

    private final class Snapshot: Sendable {
        let url: URL
        init(_ url: URL) { self.url = url }
        deinit { SealPickedFileCopy.discard(at: url) }
    }

    var importURL: URL {
        get async { await snapshot?.value?.url ?? url }
    }

    init(_ url: URL, capture: Bool = true) {
        self.url = url
        self.key = Self.identity(url)
        hasSecurityScope = url.isFileURL && url.startAccessingSecurityScopedResource()
        // 文件提供方可能在界面可导入前撤回临时 URL。立即协调复制，失败时仍走原始 URL 的正式导入诊断。
        if capture && url.isFileURL && ["ipa", "zip"].contains(url.pathExtension.lowercased()) {
            if let clone = SealPickedFileCopy.cloneTemporaryArchive(url) {
                let saved = Snapshot(clone)
                snapshot = Task { saved }
            } else {
                snapshot = Task.detached(priority: .userInitiated) {
                    guard let copy = try? SealPickedFileCopy.stageSharedArchive(url) else { return nil }
                    return Snapshot(copy)
                }
            }
        } else {
            snapshot = nil
        }
    }

    static func identity(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        // UIKit and the Inbox scan can supply different URL metadata for one file.
        let path = url.standardizedFileURL.path
        let canonical = path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
        return URL(fileURLWithPath: canonical, isDirectory: false)
    }

    deinit {
        snapshot?.cancel()
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

@MainActor
final class SealIncomingURLQueue: ObservableObject {
    static let shared = SealIncomingURLQueue(temporaryInbox: Bundle.main.bundleIdentifier.map {
        FileManager.default.temporaryDirectory.appending(path: $0 + "-Inbox", directoryHint: .isDirectory)
    })
    @Published private(set) var requests: [SealIncomingURL] = []
    private var importing = Set<URL>()
    private var recoveringInbox = false
    private var acceptedUntil: [String: ContinuousClock.Instant] = [:]
    private let duplicateWindow: Duration
    private var seenDuringScan = Set<URL>()
    var diagnostic: ((String) -> Void)?
    var isPickingFile: () -> Bool = { false }
    // A picker owns its temporary Inbox copies through the last staging callback.
    // Weak ownership also handles views removed while the picker is onscreen.
    private let activePickers = NSHashTable<AnyObject>.weakObjects()
    func beginPickingFiles(_ owner: AnyObject) { activePickers.add(owner) }
    func endPickingFiles(_ owner: AnyObject) { activePickers.remove(owner) }
    var temporaryInboxReserved: Bool { activePickers.anyObject != nil || isPickingFile() }
    private let inbox: URL
    private let temporaryInbox: URL?

    init(inbox: URL = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory),
         temporaryInbox: URL? = nil, duplicateWindow: Duration = .seconds(3)) {
        self.duplicateWindow = duplicateWindow
        self.inbox = inbox
        self.temporaryInbox = temporaryInbox
    }

    func enqueue(_ url: URL, via origin: String = "打开文件") {
        let key = SealIncomingURL.identity(url)
        guard !importing.contains(key),
              !requests.contains(where: { $0.key == key }) else { return }
        // Documents/Inbox 已是应用自己的副本。临时收件箱可能随时被清空，仍需先保存。
        let inInbox = url.isFileURL && SealIncomingURL.identity(url.deletingLastPathComponent()) == SealIncomingURL.identity(inbox)
        requests.append(SealIncomingURL(url, capture: !inInbox))
        if recoveringInbox { seenDuringScan.insert(key) }
        if url.isFileURL {
            let kind = ["ipa", "zip"].contains(url.pathExtension.lowercased()) ? url.pathExtension.lowercased() : "其他"
            diagnostic?("外部分享入队，来源=\(origin)，类型=\(kind)，队列=\(requests.count)")
        }
    }

    func take(at index: Int) -> SealIncomingURL {
        let request = requests.remove(at: index)
        if request.url.isFileURL { importing.insert(request.key) }
        return request
    }

    /// 同一次系统分享可能同时带来打开文件的 URL 和另一份 Inbox 副本。
    /// 路径去重覆盖同一文件，内容去重只覆盖短时间内已接收的外部交付。
    func importOnce(_ request: SealIncomingURL, perform: @MainActor (URL) async -> Bool) async -> Bool {
        let url = await request.importURL
        guard url.isFileURL, ["ipa", "zip"].contains(url.pathExtension.lowercased()) else {
            let accepted = await perform(url)
            finish(request, accepted: accepted)
            return accepted
        }
        // 使用收到请求的时刻，避免上一份停留在确认页时令排队副本过期。
        acceptedUntil = acceptedUntil.filter { $0.value >= request.receivedAt }
        let digest = Task.detached(priority: .utility) {
            try? AppFileStore.streamingSHA256(url: url)
        }
        // 常规首次交付与暂存并行。已有候选时先比完整摘要，不能仅凭文件名或大小丢弃。
        if !acceptedUntil.isEmpty, let hash = await digest.value, acceptedUntil[hash] != nil {
            diagnostic?("外部分享合并重复交付，内容与刚接收的文件相同")
            finish(request, accepted: true)
            return false
        }
        let accepted = await perform(url)
        if !accepted { digest.cancel() }
        if let hash = await digest.value, accepted {
            acceptedUntil[hash] = ContinuousClock.now.advanced(by: duplicateWindow)
        }
        finish(request, accepted: accepted)
        return accepted
    }

    func finish(_ request: SealIncomingURL, accepted: Bool) {
        importing.remove(request.key)
        if recoveringInbox { seenDuringScan.insert(request.key) }
        guard accepted, request.url.isFileURL else { return }
        let parent = request.url.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard parent == inbox.resolvingSymlinksInPath().path
                || parent == temporaryInbox?.resolvingSymlinksInPath().path else { return }
        // Delete only the Inbox entry, never the target of a symlink.
        try? FileManager.default.removeItem(at: request.url)
    }

    func recoverInbox() {
        guard !recoveringInbox else { return }
        recoveringInbox = true
        seenDuringScan = importing.union(requests.map(\.key))
        Task {
            defer { recoveringInbox = false; seenDuringScan.removeAll() }
            // 手动选文件也会借用临时收件箱，选择器工作期间由它独占该目录。
            let folders = [inbox, temporaryInboxReserved ? nil : temporaryInbox].compactMap { $0 }
            // 有的提供方先唤起应用，随后才写入 Inbox。仅在这次唤起后短暂补查。
            for delay in [0, 350, 1_150, 2_500] {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled else { return }
                for folder in folders {
                    if folder == temporaryInbox && temporaryInboxReserved { continue }
                    let files = await Task.detached(priority: .utility) {
                        Self.deliveredArchives(in: folder)
                    }.value
                    if folder == temporaryInbox && temporaryInboxReserved { continue }
                    for file in files where !seenDuringScan.contains(SealIncomingURL.identity(file)) {
                        enqueue(file, via: folder == temporaryInbox ? "临时收件箱" : "文稿收件箱")
                    }
                }
            }
            diagnostic?("外部分享收件箱检查结束，已见文件=\(seenDuringScan.filter(\.isFileURL).count)，待处理=\(requests.count)")
        }
    }

    private nonisolated static func deliveredArchives(in folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
              ) else { return [] }
        return files.filter { url in
            guard ["ipa", "zip"].contains(url.pathExtension.lowercased()),
                  let flags = try? url.resourceValues(forKeys: keys) else { return false }
            return flags.isRegularFile == true && flags.isSymbolicLink != true && (flags.fileSize ?? 0) > 0
        }
    }
}
