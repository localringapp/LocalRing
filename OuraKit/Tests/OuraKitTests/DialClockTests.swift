// The 24-hour dial reads the wall clock, also on the two days a year the clocks change
// (New York: forward on 2026-03-08, back on 2026-11-01, both at 2 AM).
import XCTest
@testable import OuraKit

final class DialClockTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testAnOrdinaryDay() {
        let day = at(2026, 12, 9, 12)
        XCTAssertEqual(DialClock.turn(at(2026, 12, 9, 0), day: day, calendar: cal), 0, accuracy: 1e-9)
        XCTAssertEqual(DialClock.turn(at(2026, 12, 9, 6), day: day, calendar: cal), 0.25, accuracy: 1e-9)
        XCTAssertEqual(DialClock.turn(at(2026, 12, 9, 18), day: day, calendar: cal), 0.75, accuracy: 1e-9)
        // Last night's bedtime sits before midnight, tomorrow's first hours after a full turn.
        XCTAssertEqual(DialClock.turn(at(2026, 12, 8, 22, 30), day: day, calendar: cal), -1.5 / 24, accuracy: 1e-9)
        XCTAssertEqual(DialClock.turn(at(2026, 12, 10, 3), day: day, calendar: cal), 1 + 3.0 / 24, accuracy: 1e-9)
    }

    func testTheDaysTheClocksChange() {
        // Spring: 17 hours after midnight it is 6 PM. Elapsed time put the hand at 5.
        let spring = at(2026, 3, 8, 12)
        XCTAssertEqual(DialClock.turn(at(2026, 3, 8, 18), day: spring, calendar: cal), 0.75, accuracy: 1e-9)
        XCTAssertEqual(DialClock.turn(at(2026, 3, 8, 3), day: spring, calendar: cal), 3.0 / 24, accuracy: 1e-9)
        XCTAssertEqual(DialClock.turn(at(2026, 3, 7, 23), day: spring, calendar: cal), -1.0 / 24, accuracy: 1e-9)
        // Autumn: 19 hours after midnight it is 6 PM. Elapsed time put the hand at 7.
        let autumn = at(2026, 11, 1, 12)
        XCTAssertEqual(DialClock.turn(at(2026, 11, 1, 18), day: autumn, calendar: cal), 0.75, accuracy: 1e-9)
        // 11:30 PM, an hour past what elapsed time would call the end of the day, is still on the dial.
        XCTAssertLessThan(DialClock.turn(at(2026, 11, 1, 23, 30), day: autumn, calendar: cal), 1)
    }

    func testTheDialsQuarterHoursFollowTheWallClock() {
        // A 15-minute walk at 1 PM on the spring day: the quarter hour at 1 PM (index 52), not
        // noon (index 48, where 12 hours after midnight put it).
        let start = cal.startOfDay(for: at(2026, 3, 8, 12))
        let walk = (0..<15).map { i in
            ActivityMinute(t: Int64(at(2026, 3, 8, 13, i).timeIntervalSince1970 * 1000), steps: 100, kcal: 4, masked: false, source: .ring)
        }
        let line = ActivityExtras.timeline(of: walk, from: start, calendar: cal)
        XCTAssertEqual(line.count, 96)
        XCTAssertEqual(line[52], 60, accuracy: 1e-9)
        XCTAssertEqual(line.reduce(0, +), 60, accuracy: 1e-9)
        // The minutes of the day before and after are left out.
        let edges = [at(2026, 3, 7, 23, 59), at(2026, 3, 9, 0)].map {
            ActivityMinute(t: Int64($0.timeIntervalSince1970 * 1000), steps: 0, kcal: 5, masked: false, source: .ring)
        }
        XCTAssertEqual(ActivityExtras.timeline(of: edges, from: start, calendar: cal).reduce(0, +), 0)
        // Steps alone count at 0.04 kcal each; the last minute of the day lands in the last quarter.
        let late = ActivityMinute(t: Int64(at(2026, 3, 8, 23, 59).timeIntervalSince1970 * 1000), steps: 50, kcal: nil, masked: false, source: .phone)
        XCTAssertEqual(ActivityExtras.timeline(of: [late], from: start, calendar: cal)[95], 2, accuracy: 1e-9)
    }
}
