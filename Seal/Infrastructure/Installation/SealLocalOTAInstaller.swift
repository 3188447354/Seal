import Foundation
import Network
import Security
import UIKit

/// Retains the listener and the IPA until iOS finishes reading or its lease expires.
@MainActor
final class SealLocalOTAInstaller {
    static let shared = SealLocalOTAInstaller()
    nonisolated static let installHostname = "install-loop.mjorb.eu.cc"

    struct Handoff: Sendable {
        let id: UUID
        let url: URL
    }

    struct ManifestAccessFailure: Sendable {
        let reason: String
        var isTransient = false
    }

    private struct Identity: Decodable, Sendable {
        let hostname: String
        let p12: Data
        let password: String
    }

    private final class Session {
        let handoff: Handoff
        let createdAt = Date()
        let sourceKey: String
        let bundleID: String
        let host: SealLoopbackOTAHost
        let file: URL
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        var expiry: Task<Void, Never>?
        var submitted = false
        var detached = false

        init(handoff: Handoff, sourceKey: String, bundleID: String, host: SealLoopbackOTAHost, file: URL) {
            self.handoff = handoff
            self.sourceKey = sourceKey
            self.bundleID = bundleID
            self.host = host
            self.file = file
        }
    }

    var logStore: SealLogStore?
    var onInstallIdentityRecovered: (() -> Void)?
    private var sessions: [UUID: Session] = [:]
    private var preparing: [String: Task<Handoff, Error>] = [:]
    private var completedTransfers: [String: TimeInterval] = [:]
    private var identityRefresh: Task<Identity, Error>?
    private var identityRecoveryMonitor: NWPathMonitor?

    nonisolated static let identityUnavailableCode = "SEAL-OTA-HTTPS-001"

    func prepare(
        ipa: URL, bundleID: String, build: String, title: String, artifactSHA256: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Handoff {
        let sourceKey = bundleID + "|" + artifactSHA256.lowercased()
        if let existing = sessions.values.first(where: { $0.sourceKey == sourceKey }) {
            existing.host.observeProgress(onProgress)
            trace("复用供包会话：\(bundleID)，任务 \(existing.handoff.id)")
            return existing.handoff
        }
        if let work = preparing[sourceKey] { return try await work.value }
        let work = Task {
            try await createSession(ipa: ipa, bundleID: bundleID, build: build, title: title,
                                    sourceKey: sourceKey, onProgress: onProgress)
        }
        preparing[sourceKey] = work
        defer { preparing.removeValue(forKey: sourceKey) }
        let handoff = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        if Task.isCancelled {
            cancel(handoff.id)
            throw CancellationError()
        }
        return handoff
    }

    private func createSession(
        ipa: URL, bundleID: String, build: String, title: String, sourceKey: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Handoff {
        let config: Identity
        if let local = try? await Self.loadIdentity(allowNetwork: false) {
            config = local
            prefetchIdentityIfNeeded()
        } else {
            do {
                config = try await beginIdentityRefresh().value
            } catch {
                try Task.checkCancellation()
                observeInstallIdentityRecovery()
                throw error
            }
        }
        try Task.checkCancellation()
        let id = UUID()
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("SealLocalOTA-\(id).ipa")
        let host = try SealLoopbackOTAHost(p12: config.p12, password: config.password, host: config.hostname)
        do {
            try FileManager.default.linkItem(at: ipa, to: copy)
            let url = try await Task.detached(priority: .userInitiated) {
                try await host.publish(ipa: copy, bundleIdentifier: bundleID, version: build,
                                       build: build, title: title, progress: onProgress)
            }.value
            try Task.checkCancellation()
            let handoff = Handoff(id: id, url: url)
            sessions[id] = Session(handoff: handoff, sourceKey: sourceKey, bundleID: bundleID, host: host, file: copy)
            trace("开始供包：\(bundleID)，任务 \(id)")
            let store = logStore
            Task.detached {
                let resolution = SealInstallDNSResolution.lookup(config.hostname)
                try? await store?.append(
                    category: .installation, level: resolution == .loopback ? .info : .warning,
                    message: "OTA DNS 观测：主机 \(config.hostname)，\(resolution.diagnostic)；实际供包只监听本机回环。",
                    code: "SEAL-OTA-DNS"
                )
            }
            return handoff
        } catch {
            host.stop()
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    func prefetchIdentityIfNeeded() {
        if identityRecoveryMonitor != nil {
            recoverInstallIdentityIfPossible()
        } else {
            _ = beginIdentityRefresh()
        }
    }

    func observeInstallIdentityRecovery() {
        guard identityRecoveryMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.recoverInstallIdentityIfPossible() }
        }
        identityRecoveryMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "Seal.OTAInstallIdentity"))
    }

    private func recoverInstallIdentityIfPossible() {
        guard identityRecoveryMonitor != nil, UIApplication.shared.applicationState == .active else { return }
        let refresh = beginIdentityRefresh()
        Task { [weak self] in
            guard (try? await refresh.value) != nil, let self, let monitor = self.identityRecoveryMonitor else { return }
            monitor.cancel()
            self.identityRecoveryMonitor = nil
            self.onInstallIdentityRecovered?()
        }
    }

    func stopObservingInstallIdentityRecovery() {
        identityRecoveryMonitor?.cancel()
        identityRecoveryMonitor = nil
    }

    private func beginIdentityRefresh() -> Task<Identity, Error> {
        if let identityRefresh { return identityRefresh }
        let refresh = Task { [weak self] in
            defer { self?.identityRefresh = nil }
            return try await Self.loadIdentity(allowNetwork: true)
        }
        identityRefresh = refresh
        return refresh
    }

    private nonisolated static func loadIdentity(allowNetwork: Bool) async throws -> Identity {
        let hostname = installHostname
        let directory = URL.applicationSupportDirectory.appending(path: "SealLocalOTA", directoryHint: .isDirectory)
        let storage = directory.appending(path: "SealLoopbackTLS.json")
        let legacy = URL.cachesDirectory.appending(path: "SealLoopbackTLS.json")
        let decoder = JSONDecoder()
        func verified(_ data: Data?) -> Identity? {
            guard let data, data.count <= 64 * 1024,
                  let config = try? decoder.decode(Identity.self, from: data),
                  config.hostname == hostname, !config.p12.isEmpty else { return nil }
            var items: CFArray?
            var options: [String: Any] = [kSecImportExportPassphrase as String: config.password]
            if #available(iOS 18, *) { options[kSecImportToMemoryOnly as String] = true }
            guard SecPKCS12Import(config.p12 as CFData, options as CFDictionary, &items) == errSecSuccess,
                  let item = (items as? [[String: Any]])?.first,
                  let chain = item[kSecImportItemCertChain as String] as? [SecCertificate],
                  !chain.isEmpty else { return nil }
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, hostname as CFString), &trust) == errSecSuccess,
                  let trust, SecTrustEvaluateWithError(trust, nil) else { return nil }
            return config
        }
        let storedIdentity = verified(try? Data(contentsOf: storage))
        let cached = storedIdentity ?? verified(try? Data(contentsOf: legacy))
        let cachedURL = storedIdentity != nil ? storage : legacy
        let cacheDate = try? cachedURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let cached, let cacheDate, !allowNetwork || Date().timeIntervalSince(cacheDate) < 86_400 {
            return cached
        }
        guard allowNetwork else {
            if let cached { return cached }
            throw Self.failure("本机暂未缓存安装所需的 HTTPS 凭证。")
        }
        var failureDetail = "下载的 HTTPS 凭证未通过格式、主机名或证书信任校验。"
        let feed = URL(string: "https://zs.mjorb.eu.cc/seal-loopback-tls.json")!
        do {
            var request = URLRequest(url: feed, timeoutInterval: 5)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if (response as? HTTPURLResponse)?.statusCode == 200, response.url == feed {
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 64 * 1024 else { break }
                    data.append(byte)
                }
                if let fresh = verified(data) {
                    do {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        var privateDirectory = directory
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try privateDirectory.setResourceValues(values)
                        try data.write(to: storage, options: [.atomic, .completeFileProtection])
                    } catch {
                        try? data.write(to: legacy, options: [.atomic, .completeFileProtection])
                    }
                    return fresh
                }
            } else {
                failureDetail = "HTTPS 凭证服务响应异常（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）。"
            }
        } catch {
            try Task.checkCancellation()
            failureDetail = "下载 HTTPS 凭证失败（\((error as NSError).domain) \((error as NSError).code)）。"
        }
        if let cached { return cached }
        throw ImportFailure(
            title: "请联网后继续安装",
            reason: failureDetail,
            recovery: "联网后继续安装",
            code: Self.identityUnavailableCode,
            action: .reinstallFromSignedArtifact
        )
    }

    /// Probe the real HTTPS manifest, including TLS and the current VPN route.
    /// Opening itms-services alone does not establish that iOS can fetch it.
    func manifestAccessFailure(_ handoff: Handoff) async -> ManifestAccessFailure? {
        guard sessions[handoff.id] != nil,
              let components = URLComponents(url: handoff.url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let manifestURL = URL(string: value) else { return .init(reason: "安装会话已结束。") }
        var request = URLRequest(url: manifestURL, timeoutInterval: 4)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(for: request)
            let expected = manifestURL.deletingLastPathComponent().lastPathComponent
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == manifestURL,
                  http.value(forHTTPHeaderField: "X-Seal-Install-Session") == expected else {
                trace("本机 HTTPS 清单检查未返回当前任务的清单。", level: .warning)
                return .init(reason: "当前网络未能读取本机 HTTPS 安装清单。")
            }
            trace("本机 HTTPS 清单可访问：任务 \(handoff.id)")
            return nil
        } catch {
            if Task.isCancelled { return .init(reason: "操作已取消。") }
            let detail = "本机 HTTPS 安装清单不可达（\((error as NSError).code)），请检查当前 VPN 的 DNS 或回环地址路由。"
            trace(detail, level: .warning)
            let code = (error as? URLError)?.code
            let isTransient = switch code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: true
            default: false
            }
            return .init(reason: detail, isTransient: isTransient)
        }
    }

    func open(_ handoff: Handoff) async -> Bool {
        guard let current = sessions[handoff.id] else { return false }
        if current.backgroundTask == .invalid {
            current.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Seal local IPA delivery") { [weak self] in
                Task { @MainActor in self?.cancel(handoff.id) }
            }
        }
        let opened = await UIApplication.shared.open(handoff.url)
        guard opened, sessions[handoff.id] != nil else {
            cancel(handoff.id)
            return false
        }
        current.submitted = true
        current.detached = false
        trace("已提交系统安装链接，等待清单请求：\(current.bundleID)，任务 \(handoff.id)")
        current.expiry?.cancel()
        current.expiry = Task { [weak self] in
            let delivered = await current.host.waitForTransfer(
                timeout: InstallRecoveryJournalEntry.confirmationGrace, extendsWhileReceiving: true
            )
            guard !Task.isCancelled else { return }
            if delivered {
                self?.completedTransfers[current.sourceKey] = ProcessInfo.processInfo.systemUptime
                self?.trace("传输完成：\(current.bundleID)，任务 \(handoff.id)")
                NotificationCenter.default.post(name: .sealLocalOTADeliveryFinished, object: nil)
                // 只有本机供包覆盖了完整字节范围才允许交接。不能在打开链接时中断 HTTPS。
                if SelfInstallAutoBackground.shouldReturnHomeForLocalOTA(
                    target: current.bundleID, running: Bundle.main.bundleIdentifier,
                    submitted: current.submitted, delivered: delivered, detached: current.detached
                ), self?.sessions[handoff.id] === current {
                    await SelfInstallAutoBackground.returnHomeAfterLocalOTA(logStore: self?.logStore) {
                        !current.detached && self?.sessions[handoff.id] === current
                    }
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            } else {
                self?.trace("供包等待结束：\(current.bundleID)，已请求 IPA=\(current.host.servedIPA)，任务 \(handoff.id)", level: .warning)
            }
            self?.cancel(handoff.id)
        }
        return true
    }

    /// Installation is already owned by iOS. Closing Seal's UI must not remove
    /// a file iOS is reading, and it must not prevent another app from installing.
    func detach(bundleID: String) {
        for session in sessions.values where session.bundleID == bundleID {
            session.detached = true
            trace("用户结束前台等待，供包独立收尾：\(bundleID)，任务 \(session.handoff.id)")
        }
    }

    func hasSubmitted(bundleID: String, artifactSHA256: String) -> Bool {
        let sourceKey = bundleID + "|" + artifactSHA256.lowercased()
        let now = ProcessInfo.processInfo.systemUptime
        completedTransfers = completedTransfers.filter { now - $0.value < InstallRecoveryJournalEntry.confirmationGrace }
        return completedTransfers[sourceKey] != nil
            || sessions.values.contains { $0.sourceKey == sourceKey && $0.submitted }
    }

    func isSupplyingInstallation(for bundleID: String) -> Bool {
        sessions.values.contains { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    func confirmInstalled(bundleID: String) {
        for session in sessions.values where session.bundleID == bundleID {
            trace("已确认安装，回收供包会话：\(bundleID)，任务 \(session.handoff.id)")
            session.expiry?.cancel()
            let id = session.handoff.id
            session.expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.cancel(id)
            }
        }
    }

    nonisolated static func failure(_ reason: String) -> ImportFailure {
        ImportFailure(title: "安装未提交", reason: reason,
                      recovery: "重试安装", code: "SEAL-OTA-001")
    }

    func cancel(_ id: UUID) {
        guard let current = sessions.removeValue(forKey: id) else { return }
        current.expiry?.cancel()
        let delivery = current.host.deliveryDescription
        current.host.stop()
        try? FileManager.default.removeItem(at: current.file)
        if current.backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(current.backgroundTask)
        }
        trace("供包会话已释放：\(current.bundleID)，任务 \(id)。\(delivery)")
    }

    private func trace(_ message: String, level: SealLogEntry.Level = .info) {
        let store = logStore
        Task { try? await store?.append(category: .installation, level: level, message: message, code: "SEAL-OTA-SESSION") }
    }
}
