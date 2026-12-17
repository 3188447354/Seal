import Foundation

enum SealUsageConsent: String {
    case undecided, allowed, declined

    static let key = "seal.usage.consent.v1"
    static let title = "共享分析"
    static let invitation = "通过共享分析数据，帮助我们持续改进 Seal 的功能与体验。"
    static let detailLink = "关于分析与隐私…"
    static let detailTitle = "关于 Seal 分析与隐私"
    static let detailParagraphs = [
        "Seal 分析旨在帮助我们了解 App 的使用情况，并改善产品体验。",
        "开启共享后，Seal 会在每天首次打开时向开发者发送使用日期、Seal 版本、iOS 主版本、签名方式和随机生成的安装标识。安装标识用于去重，分析明细最多保留 180 天。",
        "分析数据仅用于产品分析与改进，不包含你的 Apple ID、密码、设备唯一标识符（UDID）、签名证书、私钥、个人文件及应用列表。",
        "你可以随时在「关于 Seal」中关闭「\(title)」。关闭后不影响 Seal 的正常使用。"
    ]
    static let details = detailParagraphs.joined(separator: "\n\n")

    var isSharing: Bool {
        get { self == .allowed }
        set { self = newValue ? .allowed : .declined }
    }

    enum Action: Equatable { case none, ask, details, report }

    func action(available: Bool, foreground: Bool, idle: Bool, details: Bool) -> Action {
        guard available, foreground else { return .none }
        switch self {
        case .declined: return .none
        case .allowed: return .report
        case .undecided: return idle ? (details ? .details : .ask) : .none
        }
    }
}

/// The reporting boundary only accepts coarse categories, never an app record or signing material.
actor SealUsageStatistics {
    enum SigningKind: String, Codable { case account, certificate, unknown }
    struct Report: Codable, Equatable {
        let installation: UUID
        let day: Int
        let version: String
        let system: Int
        let signing: SigningKind
    }

    private struct Receipt: Codable {
        let installation: UUID
        var acknowledgedDay: Int?
    }

    static let shared = SealUsageStatistics()
    private let directory: URL
    private var inFlight = false

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("UsageStatistics", isDirectory: true)) {
        self.directory = directory
    }

    static func day(_ date: Date) -> Int {
        Int(floor((date.timeIntervalSince1970 + 8 * 3600) / 86400))
    }

    func record(
        now: Date = Date(), version: String, system: Int, signing: SigningKind,
        allowed: @Sendable () -> Bool = { UserDefaults.standard.string(forKey: SealUsageConsent.key) == SealUsageConsent.allowed.rawValue },
        send: @Sendable (Report, Bool) async throws -> Bool = SealUsageStatistics.submit
    ) async {
        guard !inFlight, !Task.isCancelled, allowed() else { return }
        inFlight = true
        defer { inFlight = false }
        let date = Self.day(now)
        let file = directory.appendingPathComponent("receipt.json")
        do {
            var receipt: Receipt
            if FileManager.default.fileExists(atPath: file.path) {
                receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: file))
            } else {
                var folder = directory
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                receipt = Receipt(installation: UUID())
                // Persist before the request, so a lost reply cannot create another installation.
                try JSONEncoder().encode(receipt).write(to: file, options: [.atomic, .completeFileProtection])
            }
            guard receipt.acknowledgedDay != date, !Task.isCancelled, allowed() else { return }
            let body = Report(installation: receipt.installation, day: date, version: version,
                              system: system, signing: signing)
            guard try await send(body, receipt.acknowledgedDay == nil) else { return }
            receipt.acknowledgedDay = date
            try JSONEncoder().encode(receipt).write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            // Optional metrics never block startup or trigger alerts, retries, or diagnostic logging.
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func submit(_ report: Report, first: Bool) async throws -> Bool {
        let url = URL(string: "https://zs.mjorb.eu.cc/seal-admin.php?action=" + (first ? "usage-first" : "usage-day"))!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Seal", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(report)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        try Task.checkCancellation()
        let (_, response) = try await session.data(for: request, delegate: NoRedirect())
        return (response as? HTTPURLResponse)?.statusCode == 204 && response.url == url
    }
}
