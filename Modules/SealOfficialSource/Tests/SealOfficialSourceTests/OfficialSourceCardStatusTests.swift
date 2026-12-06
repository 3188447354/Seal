import XCTest
@testable import SealOfficialSource

final class OfficialSourceCardStatusTests: XCTestCase {
    func testMapsExplicitServerCodes() {
        XCTAssertEqual(resolve(code: "CARD_NOT_FOUND"), .notFound)
        XCTAssertEqual(resolve(code: "CARD_USED"), .used)
        XCTAssertEqual(resolve(code: "CARD_EXPIRED"), .expired)
        XCTAssertEqual(resolve(code: "CARD_FROZEN"), .frozen)
        XCTAssertEqual(resolve(code: "CARD_DISABLED"), .disabled)
        XCTAssertEqual(resolve(code: "DEVICE_MISMATCH"), .deviceMismatch)
        XCTAssertEqual(resolve(code: "RATE_LIMITED"), .rateLimited)
    }

    func testMapsChineseMessagesWhenCodeIsMissing() {
        XCTAssertEqual(resolve(message: "卡密不存在"), .notFound)
        XCTAssertEqual(resolve(message: "卡密已被使用"), .used)
        XCTAssertEqual(resolve(message: "卡密已过期"), .expired)
        XCTAssertEqual(resolve(message: "卡密已冻结"), .frozen)
        XCTAssertEqual(resolve(message: "卡密已作废"), .disabled)
        XCTAssertEqual(resolve(message: "该卡密已绑定其他设备"), .deviceMismatch)
        XCTAssertEqual(resolve(message: "操作过于频繁"), .rateLimited)
    }

    func testDoesNotClaimUnknownOrNetworkFailures() {
        XCTAssertNil(OfficialSourceCardStatusResolver.resolve(URLError(.timedOut)))
        XCTAssertNil(OfficialSourceCardStatusResolver.resolve(
            OfficialSourceError("请先在设备页完成配对，再输入卡密兑换。")
        ))
    }

    private func resolve(code: String) -> OfficialSourceCardStatus? {
        OfficialSourceCardStatusResolver.resolve(OfficialSourceError("失败", code: code))
    }

    private func resolve(message: String) -> OfficialSourceCardStatus? {
        OfficialSourceCardStatusResolver.resolve(OfficialSourceError(message))
    }
}
