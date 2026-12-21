// Sleep scoring on made-up nights: asleep and awake from movement, the night's totals, the
// score, the still-window HRV, and the one-off backfill of older stores.
import XCTest
@testable import OuraKit

final class SleepTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    /// 23:00 on 2026-10-21, in ms.
    private var bed: Int64 { Int64(cal.date(from: DateComponents(year: 2026, month: 10, day: 21, hour: 23))!.timeIntervalSince1970 * 1000) }

    /// One epoch every 30 s for `hours`; `moving` gives the movement (quarter seconds) at each minute in bed.
    private func epochs(hours: Double, moving: (Double) -> Double) -> [SleepScoring.Epoch] {
        (1...Int(hours * 120)).map { i in
            SleepScoring.Epoch(t: bed + Int64(i) * 30_000, motion: moving(Double(i) / 2))
        }
    }

    func testQuietNight() throws {
        // Restless for the first 15 minutes, then still until 7:00.
        let e = epochs(hours: 8) { $0 <= 15 ? 40 : 0 }
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: e, calendar: cal))
        XCTAssertEqual(n.latencyMinutes, 15, accuracy: 3)
        XCTAssertEqual(n.asleepMinutes, 465, accuracy: 4)
        XCTAssertEqual(n.awakeMinutes, 0, accuracy: 0.01)
        XCTAssertEqual(n.wakeUps, 0)
        XCTAssertFalse(n.ongoing)
        XCTAssertGreaterThan(n.efficiency, 0.95)
        // 7 h 45 m, asleep in 15, midpoint about 3:07: a good night.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(n.score), 85)
        XCTAssertEqual(n.band, "Optimal")
        XCTAssertEqual(n.contributors.map(\.name), ["Total sleep", "Restfulness", "Efficiency", "Time to fall asleep", "Timing"])
        XCTAssertEqual(n.segments.first?.asleep, false)
        XCTAssertEqual(n.segments.reduce(0) { $0 + $1.minutes }, 480, accuracy: 1)
    }

    func testWakeUpInTheNight() throws {
        // Up and about from 3 h to 3 h 20 m in.
        let e = epochs(hours: 8) { (180..<200).contains($0) ? 60 : 0 }
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: e, calendar: cal))
        XCTAssertEqual(n.wakeUps, 1)
        XCTAssertEqual(n.awakeMinutes, 20, accuracy: 6) // the 5-minute window widens it a little
        XCTAssertEqual(n.asleepMinutes + n.awakeMinutes, 480, accuracy: 2)
        let quiet = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: epochs(hours: 8) { _ in 0 }, calendar: cal))
        XCTAssertLessThan(try XCTUnwrap(n.score), try XCTUnwrap(quiet.score))
    }

    func testTheRingOffInTheNightIsAWakeUp() throws {
        // A still night with the ring off from 3:00 to 3:20 (no records then). The gap counts as
        // awake, and as one wake-up: it read "awake 20 m in 0 wake-ups".
        let e = epochs(hours: 8) { _ in 0 }.filter { !((bed + 3 * 3_600_000 + 1)..<(bed + 3 * 3_600_000 + 20 * 60_000)).contains($0.t) }
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: e, calendar: cal))
        XCTAssertEqual(n.wakeUps, 1)
        XCTAssertEqual(n.awakeMinutes, 19.5, accuracy: 0.01, "the first half minute after the gap is the epoch's own, asleep")
        XCTAssertEqual(n.asleepMinutes + n.awakeMinutes, 480, accuracy: 0.01)
        XCTAssertEqual(n.segments.map(\.asleep), [true, false, true])
        XCTAssertEqual(n.segments[1].minutes, 19.5, accuracy: 0.01)
        XCTAssertEqual(n.segments[1].start, Date(timeIntervalSince1970: Double(bed + 3 * 3_600_000) / 1000))
        // A missed record or two (a minute or less) is no gap.
        let two = epochs(hours: 8) { _ in 0 }.filter { $0.t != bed + 3 * 3_600_000 + 30_000 && $0.t != bed + 3 * 3_600_000 + 60_000 }
        let m = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: two, calendar: cal))
        XCTAssertEqual(m.wakeUps, 0)
        XCTAssertEqual(m.awakeMinutes, 0, accuracy: 0.01)
    }

    func testTheRingOffBeforeFallingAsleepIsNotInTheNight() throws {
        // Restless for the first half hour, the ring off from 0:30 to 0:50, then still until 8:00.
        // Sleep starts after the gap: it read "asleep from 0:30, awake 20 m in 0 wake-ups".
        let e = epochs(hours: 8) { $0 <= 27.5 ? 40 : $0 == 30 ? 20 : 0 }
            .filter { !((bed + 30 * 60_000 + 1)..<(bed + 50 * 60_000)).contains($0.t) }
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: bed + 8 * 3_600_000, epochs: e, calendar: cal))
        XCTAssertEqual(n.asleepStart, Date(timeIntervalSince1970: Double(bed + 50 * 60_000 - 30_000) / 1000))
        XCTAssertEqual(n.latencyMinutes, 49.5, accuracy: 0.01)
        XCTAssertEqual(n.awakeMinutes, 0, accuracy: 0.01)
        XCTAssertEqual(n.wakeUps, 0)
        XCTAssertEqual(n.asleepMinutes, 480 - 49.5, accuracy: 0.01)
    }

    func testOneTwitchIsNotAWakeUp() {
        // Two seconds of movement once an hour.
        let w = SleepScoring.awake(epochs(hours: 4) { $0.truncatingRemainder(dividingBy: 60) == 0 ? 8 : 0 })
        XCTAssertFalse(w.contains(true))
    }

    func testAShortStillStretchBetweenMovementStaysAwake() {
        // Moving, two still minutes, moving again: the still part is too short to be sleep.
        let w = SleepScoring.awake(epochs(hours: 2) { (30..<40).contains($0) || (42..<52).contains($0) ? 60 : 0 })
        XCTAssertTrue(w[Int(40.5 * 2)], "minute 41 sits between two awake stretches")
        XCTAssertFalse(w[Int(80 * 2)])
    }

    func testTimingAroundMidnight() throws {
        // Eight still hours in bed starting at 19:00, 23:00 and 3:00: midpoints about 23:00, 3:00
        // and 7:00. An evening midpoint is before the best window (1:30 to 3:30), not 20 hours after it.
        func timing(startingHoursAfter23 h: Int64) throws -> Double {
            let start = bed + h * 3_600_000
            let e = epochs(hours: 8) { _ in 0 }.map { SleepScoring.Epoch(t: $0.t + h * 3_600_000, motion: $0.motion) }
            let n = try XCTUnwrap(SleepScoring.night(bedStart: start, bedEnd: start + 8 * 3_600_000, epochs: e, calendar: cal))
            return try XCTUnwrap(n.contributors.first { $0.name == "Timing" }).score
        }
        XCTAssertEqual(try timing(startingHoursAfter23: -4), 50, accuracy: 0.5, "2.5 h early")
        XCTAssertEqual(try timing(startingHoursAfter23: 0), 100, accuracy: 0.5)
        XCTAssertEqual(try timing(startingHoursAfter23: 4), 30, accuracy: 0.5, "3.5 h late")
    }

    func testShortNightScoresLow() throws {
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed + 4 * 3_600_000, bedEnd: bed + 8 * 3_600_000,
                                                 epochs: epochs(hours: 8) { _ in 0 }, calendar: cal))
        XCTAssertEqual(n.asleepMinutes, 240, accuracy: 2)
        XCTAssertLessThan(try XCTUnwrap(n.score), 60)
    }

    func testStillAsleepAtTheSyncIsOngoingAndUnscored() throws {
        let end = bed + 5 * 3_600_000
        let e = epochs(hours: 5) { _ in 0 }
        let n = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: end, epochs: e, downloadedThrough: end + 60_000, calendar: cal))
        XCTAssertTrue(n.ongoing)
        XCTAssertNil(n.score)
        // The same record read hours later is the whole night.
        let later = try XCTUnwrap(SleepScoring.night(bedStart: bed, bedEnd: end, epochs: e, downloadedThrough: end + 3 * 3_600_000, calendar: cal))
        XCTAssertFalse(later.ongoing)
        XCTAssertNotNil(later.score)
    }

    func testTooFewRecordsIsNoNight() {
        XCTAssertNil(SleepScoring.night(bedStart: bed, bedEnd: bed + 3_600_000, epochs: Array(epochs(hours: 1) { _ in 0 }.prefix(30)), calendar: cal))
        XCTAssertNil(SleepScoring.night(bedStart: bed, bedEnd: bed + 3_600_000, epochs: epochs(hours: 1) { _ in 60 }, calendar: cal),
                     "moving the whole time: never asleep")
    }

    func testCurve() {
        let pts: [(Double, Double)] = [(5, 25), (6, 50), (7, 70)]
        XCTAssertEqual(SleepScoring.curve(4, pts), 25)
        XCTAssertEqual(SleepScoring.curve(5.5, pts), 37.5)
        XCTAssertEqual(SleepScoring.curve(9, pts), 70)
    }

    func testStillRMSSDLeavesOutMovingWindows() throws {
        // Ten 5-minute windows: 30 ms while still, 60 ms in the three with movement.
        var windows: [Sample] = [], motion: [Sample] = []
        for i in 0..<10 {
            let end = bed + Int64(i + 1) * 300_000
            let moving = i % 4 == 3
            windows.append(Sample(kind: Kind.hrvRMSSD, t: end, value: moving ? 60 : 30))
            for k in 1...10 { motion.append(Sample(kind: Kind.sleepMotion, t: end - 300_000 + Int64(k) * 30_000 - 1, value: moving ? 12 : 0)) }
        }
        let r = try XCTUnwrap(SleepBuilder.stillRMSSD(windows: windows, motion: motion))
        XCTAssertEqual(r.value, 30, accuracy: 0.001)
        XCTAssertTrue(r.still)
        // Without movement records every window counts.
        let plain = try XCTUnwrap(SleepBuilder.stillRMSSD(windows: windows, motion: []))
        XCTAssertEqual(plain.value, 36, accuracy: 0.001)
        XCTAssertFalse(plain.still)
    }

    func testBackfillAddsMovementToAnOlderStoreOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sleep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: 1_790_000_000, anchorTicks: 1_000_000, utcOffsetMin: -240)
        var events: [RingEvent] = []
        for i in 0..<50 { events.append(RingEvent(Packet(tag: 0x6a, payload: le(UInt32(900_000 + i * 300)) + fromHex("8C002C128017\(i == 7 ? "30" : "00")010000")!))) }
        _ = try store.insert(events, serial: "S", syncID: sync, next: 51)
        try store.decode()
        // A store as build 13 left it: breathing only.
        try store.deleteSamples(kinds: [Kind.sleepMotion, Kind.sleepHR])
        let from = Date(timeIntervalSince1970: 0), to = Date(timeIntervalSince1970: 4_000_000_000)
        XCTAssertEqual(try store.samples(Kind.sleepMotion, from: from, to: to).count, 0)
        let breathsBefore = try store.samples(Kind.breath, from: from, to: to)

        XCTAssertGreaterThan(try store.backfillSleepWindows(), 0)
        let motion = try store.samples(Kind.sleepMotion, from: from, to: to)
        XCTAssertEqual(motion.count, 50)
        XCTAssertEqual(motion[7].value, 48)
        XCTAssertEqual(try store.samples(Kind.sleepHR, from: from, to: to).first?.value, 70)
        XCTAssertEqual(try store.samples(Kind.breath, from: from, to: to), breathsBefore, "breathing is unchanged")
        XCTAssertEqual(try store.backfillSleepWindows(), 0, "nothing to do the second time")
        // New events after the backfill still decode once.
        _ = try store.insert([RingEvent(Packet(tag: 0x6a, payload: le(UInt32(990_000)) + fromHex("8C002C12801700010000")!))], serial: "S", syncID: sync, next: 52)
        try store.decode()
        XCTAssertEqual(try store.samples(Kind.sleepMotion, from: from, to: to).count, 51)
    }
}
