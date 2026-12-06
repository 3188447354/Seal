import XCTest
@testable import SealOfficialSource

final class OfficialSourceExpiryPreviewTests: XCTestCase {
    func testNewAccessFollowsSelectedPlanDays() {
        let now = 1_800_000_000
        for days in [30, 90, 365] {
            let plan = OfficialSourcePlan(id: "test", name: "test", days: days, price: "1.00")
            XCTAssertEqual(plan.previewExpiry(entitlement: nil, now: now), now + days * 86_400)
        }
    }
    func testRenewalPreservesRemainingTime() {
        let plan = OfficialSourcePlan(id: "30", name: "月度", days: 30, price: "1.00")
        let access = OfficialSourceEntitlement(ok: true, active: true, expires: 1_800_100_000)
        XCTAssertEqual(plan.previewExpiry(entitlement: access, now: 1_800_000_000), 1_800_100_000 + 30 * 86_400)
    }
    func testExpiredAccessStartsFromNow() {
        let plan = OfficialSourcePlan(id: "90", name: "季度", days: 90, price: "2.00")
        let access = OfficialSourceEntitlement(ok: true, active: false, expires: 1_700_000_000)
        XCTAssertEqual(plan.previewExpiry(entitlement: access, now: 1_800_000_000), 1_800_000_000 + 90 * 86_400)
    }
    func testPermanentAccessIsNeverShortened() {
        let plan = OfficialSourcePlan(id: "30", name: "月度", days: 30, price: "1.00")
        XCTAssertNil(plan.previewExpiry(entitlement: .init(ok: true, active: true, expires: 0), now: 1_800_000_000))
        let permanent = OfficialSourcePlan(id: "forever", name: "永久", days: 0, price: "9.00")
        XCTAssertNil(permanent.previewExpiry(entitlement: nil, now: 1_800_000_000))
    }
}
