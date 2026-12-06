import Foundation

enum SynchronousDDIDownloader {
    static func download(to paths: DDIPaths,
                         progress: @escaping (Double, String) -> Void) throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let items = DDIDownloadCatalog.items(for: paths)
        let total = Double(items.count)
        for (index, item) in items.enumerated() {
            progress(Double(index) / total, "Downloading \(item.name)...")
            try download(item, session: session)
            progress(Double(index + 1) / total, "\(item.name) ready")
        }
        if DDIMountMethod.current == .personalized {
            try paths.removeCryptexOnlyFiles()
        }
    }

    private static func download(_ item: DDIDownloadItem, session: URLSession) throws {
        var failures: [String] = []
        for url in item.urls {
            let semaphore = DispatchSemaphore(value: 0)
            let result = DownloadResult()
            let task = session.downloadTask(with: url) { temporary, response, error in
                defer { semaphore.signal() }
                do {
                    if let error { throw error }
                    guard let temporary else { throw StikJITError.ddiDownload("invalid response") }
                    try item.install(temporary, response: response, from: url)
                } catch {
                    result.error = error
                }
            }
            task.resume()
            semaphore.wait()
            guard let error = result.error else { return }
            failures.append(item.failure(at: url, error: error))
            if !(error is URLError) && !(error is StikJITError) { break }
        }
        throw StikJITError.ddiDownload(failures.joined(separator: " | "))
    }
}

private final class DownloadResult: @unchecked Sendable {
    var error: Error?
}
