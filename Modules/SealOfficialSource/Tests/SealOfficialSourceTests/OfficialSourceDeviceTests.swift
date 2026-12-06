import XCTest
@testable import SealOfficialSource

final class OfficialSourceDeviceTests: XCTestCase {
    @MainActor
    func testMissingAndWhitespaceIdentifiersRemainUnavailable() async {
        for identifier in [nil, "", " \n\t"] as [String?] {
            let model = OfficialSourceViewModel(dependencies: .init { identifier })
            await model.refreshDevice()
            XCTAssertEqual(model.deviceStatus, .unavailable)
        }
    }

    @MainActor
    func testExistingIdentifierRecognizesDeviceWithoutPublishingTheIdentifier() async {
        let model = OfficialSourceViewModel(dependencies: .init { "synthetic-device-0001" })
        await model.refreshDevice()
        XCTAssertEqual(model.deviceStatus, .recognized)
    }

    @MainActor
    func testConcurrentRefreshesShareOneReadAndLaterRefreshCanRun() async {
        let reader = ControlledDeviceReader()
        let model = OfficialSourceViewModel(dependencies: .init { await reader.read() })
        let first = Task { await model.refreshDevice() }
        await reader.waitUntilReading()

        await model.refreshDevice()
        let count = await reader.readCount
        XCTAssertEqual(count, 1)
        await reader.finish(with: "synthetic-device-0001")
        await first.value
        XCTAssertEqual(model.deviceStatus, .recognized)

        let second = Task { await model.refreshDevice() }
        await reader.waitUntilReading()
        await reader.finish(with: nil)
        await second.value
        XCTAssertEqual(model.deviceStatus, .unavailable)
        let finalCount = await reader.readCount
        XCTAssertEqual(finalCount, 2)
    }

    @MainActor
    func testCancelledRefreshDoesNotPublishAStaleRecognitionResult() async {
        let reader = ControlledDeviceReader()
        let model = OfficialSourceViewModel(dependencies: .init { await reader.read() })
        let task = Task { await model.refreshDevice() }
        await reader.waitUntilReading()
        task.cancel()
        await reader.finish(with: "synthetic-device-0001")
        await task.value
        XCTAssertEqual(model.deviceStatus, .checking)

        let retry = Task { await model.refreshDevice() }
        await reader.waitUntilReading()
        await reader.finish(with: nil)
        await retry.value
        XCTAssertEqual(model.deviceStatus, .unavailable)
    }
}

/// Actor-isolated test fixture; no handwritten locks or unchecked Sendable state.
private actor ControlledDeviceReader {
    private(set) var readCount = 0
    private var readContinuation: CheckedContinuation<String?, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?

    func read() async -> String? {
        readCount += 1
        return await withCheckedContinuation { continuation in
            readContinuation = continuation
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilReading() async {
        guard readContinuation == nil else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func finish(with identifier: String?) {
        let continuation = readContinuation
        readContinuation = nil
        continuation?.resume(returning: identifier)
    }
}
