// What Today and the widget show.
import XCTest
@testable import OuraKit

final class TodayVisibilityTests: XCTestCase {
    func testRules() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let morning = cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 8))!
        let afternoon = cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 12, minute: 1))!
        var v = TodayVisibility()
        v[.readiness] = .fromNoon
        v[.battery] = .never
        XCTAssertFalse(v.shows(.readiness, at: morning, calendar: cal))
        XCTAssertTrue(v.shows(.readiness, at: afternoon, calendar: cal))
        XCTAssertFalse(v.shows(.battery, at: afternoon, calendar: cal))
        XCTAssertTrue(v.shows(.steps, at: morning, calendar: cal), "unlisted items show")
        XCTAssertTrue(v.hasNoonRule)

        v[.battery] = .always
        XCTAssertNil(v.rules[.battery], "always is the default, not stored")

        let data = try JSONEncoder().encode(v)
        XCTAssertEqual(try JSONDecoder().decode(TodayVisibility.self, from: data), v)
        XCTAssertEqual(TodayVisibility.item(forContributor: "HRV balance"), .hrv)
        XCTAssertEqual(TodayVisibility.item(forContributor: "Sleep balance"), .sleep)
    }
}
