import XCTest
@testable import SealOfficialSource

final class OfficialSourceExpiryPlannerTests: XCTestCase {
    func testSchedulesSevenThreeOneDaysAtNoon() throws {
        let expiry = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 31, hour: 18, minute: 30
        )))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 1, hour: 9
        )))

        let plans = OfficialSourceExpiryPlanner().plans(
            expires: Int(expiry.timeIntervalSince1970), now: now, calendar: calendar
        )

        XCTAssertEqual(plans.map(\.daysBefore), [7, 3, 1])
        XCTAssertEqual(plans.map { calendar.component(.day, from: $0.fireDate) }, [24, 28, 30])
        XCTAssertEqual(plans.map { calendar.component(.hour, from: $0.fireDate) }, [12, 12, 12])
    }

    func testSkipsThresholdsAlreadyPassed() throws {
        let expiry = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 31, hour: 18, minute: 30
        )))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 29, hour: 13
        )))

        let plans = OfficialSourceExpiryPlanner().plans(
            expires: Int(expiry.timeIntervalSince1970), now: now, calendar: calendar
        )

        XCTAssertEqual(plans.map(\.daysBefore), [1])
        XCTAssertEqual(calendar.component(.day, from: plans[0].fireDate), 30)
    }

    func testPermanentAndExpiredReturnNoPlans() throws {
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 1, hour: 9
        )))
        let planner = OfficialSourceExpiryPlanner()

        XCTAssertTrue(planner.plans(expires: 0, now: now, calendar: calendar).isEmpty)
        XCTAssertTrue(planner.plans(
            expires: Int(now.addingTimeInterval(-60).timeIntervalSince1970),
            now: now,
            calendar: calendar
        ).isEmpty)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
}
