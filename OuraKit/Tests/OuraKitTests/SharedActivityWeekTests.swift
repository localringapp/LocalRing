import XCTest
@testable import OuraKit

final class SharedActivityWeekTests: XCTestCase {
    func testNeverCombineSourcesOrRepeatSums() throws {
        var view = SharedActivityWeek()
        for label in ["first", "another"] {
            view.record(.steps, value: 200, startOfInterval: view.start, sourceID: label, name: "Tracker")
        }
        view.record(.steps, value: 300, startOfInterval: view.start, sourceID: "first", name: "Tracker")
        view.record(.energy, value: 0, startOfInterval: view.start, sourceID: "first", name: "Tracker")
        let sources = view.sources
        XCTAssertEqual(sources.count, 2)
        XCTAssertNotEqual(sources[0].id, sources[1].id)
        let separate = try XCTUnwrap(sources[0].days.last)
        XCTAssertEqual(separate.steps, 200)
        XCTAssertNil(separate.energy)
        let updated = try XCTUnwrap(sources[1].days.last)
        XCTAssertEqual(updated.steps, 300)
        XCTAssertEqual(updated.energy, 0)
        XCTAssertNil(sources[1].days.first?.steps)
    }

    func testSevenLocalDatesAcrossDaylightSavingChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for month in [3, 11] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: month,
                                                                      day: month == 3 ? 11 : 4, hour: 9)))
            var view = SharedActivityWeek(now: date, calendar: calendar)
            view.record(.energy, value: 5, startOfInterval: view.start, sourceID: "a", name: "A")
            view.record(.steps, value: 2, startOfInterval: date, sourceID: "a", name: "A")
            let days = try XCTUnwrap(view.sources.first?.days)
            XCTAssertEqual(days.count, 7)
            XCTAssertEqual(Set(days.map(\.id)).count, 7)
            XCTAssertEqual(days.first?.steps, 2)
            XCTAssertEqual(days.last?.energy, 5)
            XCTAssertTrue(days.allSatisfy { calendar.startOfDay(for: $0.id) == $0.id })
            XCTAssertEqual(calendar.dateComponents([.day], from: view.start, to: date).day, 6)
        }
    }

    func testIgnoreInvalidInputsAndKeepMissingValuesMissing() throws {
        var week = SharedActivityWeek()
        for v in [-1, Double.nan, .infinity] {
            week.record(.energy, value: v, startOfInterval: week.start, sourceID: "a", name: "Test")
        }
        for day in [week.start.addingTimeInterval(-1), week.end.addingTimeInterval(1)] {
            week.record(.energy, value: 1, startOfInterval: day, sourceID: "a", name: "Test")
        }
        XCTAssertTrue(week.sources.isEmpty)
        week.record(.energy, value: 1, startOfInterval: week.start, sourceID: "a", name: " ")
        let source = try XCTUnwrap(week.sources.first)
        XCTAssertEqual(source.name, "Health source")
        XCTAssertTrue(source.days.allSatisfy { $0.steps == nil })
    }
}
