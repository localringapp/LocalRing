// Readiness scoring on synthetic nights, plus the night-finding helpers.
import XCTest
@testable import OuraKit

final class ReadinessTests: XCTestCase {
    private let day0 = Date(timeIntervalSince1970: 1_790_000_000)

    /// `count` ordinary nights (HRV about 50 ms, low HR about 55, 34.0 °C) with small wobbles.
    private func nights(_ count: Int, temp: Bool = true) -> [NightStats] {
        var out: [NightStats] = []
        for i in 0..<count {
            let wobble = Double(i % 3) - 1
            let n = NightStats(morning: day0.addingTimeInterval(Double(i) * 86_400), lnRMSSD: log(50 + 3 * wobble),
                               lowestHR: 55 + wobble, temp: temp ? 34.0 + 0.1 * wobble : nil,
                               recoveryHours: 6.5, minutes: 420)
            out.append(n)
        }
        return out
    }
    private let active: [Double] = Array(repeating: 40, count: 30)

    private func contributor(_ r: Readiness, _ name: String) -> Double? {
        r.contributors.first { $0.name == name }?.score
    }

    func testNoScoreBeforeFiveNights() {
        let r = ReadinessScore.score(nights: nights(4), activeMinutes: active)
        XCTAssertNil(r.score)
        XCTAssertEqual(r.nights, 4)
        XCTAssertEqual(r.note, "learning your baseline: 4 of 5 nights")
        XCTAssertNil(ReadinessScore.score(nights: [], activeMinutes: active).score, "activity alone never scores")
    }

    func testNoScoreWithoutLastNight() {
        var ns = nights(20)
        ns.append(NightStats(morning: day0.addingTimeInterval(20 * 86_400)))
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertNil(r.score)
        XCTAssertEqual(r.note, "no heart data from last night yet")
    }

    func testOrdinaryNightScoresHigh() {
        let r = ReadinessScore.score(nights: nights(20), activeMinutes: active)
        XCTAssertGreaterThanOrEqual(r.score ?? 0, 85)
        XCTAssertEqual(r.band, "Optimal")
        XCTAssertEqual(r.contributors.count, 6)
        XCTAssertNil(r.note)
    }

    func testBadNightScoresLow() {
        var ns = nights(20)
        ns[19].lnRMSSD = log(30)
        ns[19].lowestHR = 63
        ns[19].temp = 34.7
        ns[19].recoveryHours = 2
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertLessThan(r.score ?? 100, 60)
        XCTAssertLessThan(contributor(r, "Resting heart rate") ?? 100, 40)
        XCTAssertLessThan(contributor(r, "Body temperature") ?? 100, 50)
        XCTAssertLessThan(contributor(r, "HRV balance") ?? 100, 100)
    }

    func testHighHRVAndLowHeartRateAreNotPenalised() {
        var ns = nights(20)
        ns[19].lnRMSSD = log(80)
        ns[19].lowestHR = 52
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertEqual(contributor(r, "HRV balance"), 100)
        XCTAssertEqual(contributor(r, "Resting heart rate"), 100)
    }

    func testEarlyScoresArePulledTowardSeventy() {
        // Five identical nights: the baseline SD is zero, so the floor decides; a perfect night
        // is shown as 70 + 30 x 5/14.
        var ns: [NightStats] = []
        for i in 0..<5 {
            ns.append(NightStats(morning: day0.addingTimeInterval(Double(i) * 86_400), lnRMSSD: log(50),
                                 lowestHR: 55, temp: 34, recoveryHours: 7, minutes: 400))
        }
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertEqual(r.score, 81)
        XCTAssertEqual(r.note, "still learning: 5 of 14 nights")
    }

    func testMissingTemperatureStillScores() {
        let r = ReadinessScore.score(nights: nights(20, temp: false), activeMinutes: active)
        XCTAssertNil(contributor(r, "Body temperature"))
        XCTAssertGreaterThanOrEqual(r.score ?? 0, 85)
    }

    func testPreviousDayActivityNeedsYesterday() {
        // Days the ring was off are left out of the list, so its last entry may be days old.
        // Without yesterday there is no "previous day"; the two-week balance still counts.
        var days = active
        days[days.count - 1] = 5 // far below the usual 40
        let worn = ReadinessScore.score(nights: nights(20), activeMinutes: days)
        XCTAssertEqual(contributor(worn, "Previous day activity") ?? 100, 55, accuracy: 0.01)
        let off = ReadinessScore.score(nights: nights(20), activeMinutes: days, yesterdayWorn: false)
        XCTAssertNil(contributor(off, "Previous day activity"), "an older day is not yesterday")
        XCTAssertNotNil(contributor(off, "Activity balance"))
        XCTAssertEqual(off.contributors.count, 5)
        XCTAssertGreaterThan(off.score ?? 0, worn.score ?? 100, "the old low day no longer pulls today down")
    }

    func testTemperatureLineUsesTheRegionsUnit() {
        var ns = nights(20)
        ns[19].temp = 34.5 // half a degree C above the usual 34.0
        func line(_ f: Bool) -> String? {
            ReadinessScore.score(nights: ns, activeMinutes: active, fahrenheit: f).contributors.first { $0.name == "Body temperature" }?.detail
        }
        XCTAssertEqual(line(false), "+0.5 °C from usual")
        XCTAssertEqual(line(true), "+0.9 °F from usual", "a difference: times 9/5, no 32 added")
        XCTAssertEqual(ReadinessScore.temperatureDetail(-0.5, fahrenheit: true), "-0.9 °F from usual")
        // A hair under usual is no change, not "-0.0".
        XCTAssertEqual(ReadinessScore.temperatureDetail(-0.04, fahrenheit: false), "0.0 °C from usual")
        XCTAssertEqual(ReadinessScore.temperatureDetail(-0.02, fahrenheit: true), "0.0 °F from usual")
        XCTAssertEqual(ReadinessScore.temperatureDetail(0.06, fahrenheit: false), "+0.1 °C from usual")
        // The score itself never depends on the unit.
        XCTAssertEqual(ReadinessScore.score(nights: ns, activeMinutes: active, fahrenheit: true).score,
                       ReadinessScore.score(nights: ns, activeMinutes: active, fahrenheit: false).score)
    }

    func testActivityShape() {
        XCTAssertEqual(ReadinessScore.activityShape(1), 100)
        XCTAssertEqual(ReadinessScore.activityShape(2.5), 60)
        XCTAssertEqual(ReadinessScore.activityShape(0.25), 70)
        XCTAssertEqual(ReadinessScore.activityShape(0), 40)
    }

    func testLongestRestFindsTheNight() {
        // 2 h still, 10 min active, then 4 h still with a 3-minute turn-over in the middle.
        var met: [Sample] = []
        var t: Int64 = 0
        func add(_ minutes: Int, _ v: Double) {
            for _ in 0..<minutes { met.append(Sample(kind: Kind.met, t: t, value: v)); t += 60_000 }
        }
        add(120, 1.0); add(10, 3.0); add(120, 0.9); add(3, 2.0); add(117, 0.9)
        let span = ReadinessBuilder.longestRest(met)
        XCTAssertEqual(span?.0, 130 * 60_000)
        XCTAssertEqual(span?.1, 370 * 60_000)
        XCTAssertNil(ReadinessBuilder.longestRest(Array(met.prefix(120))), "two hours is not a night")
    }

    func testFiveMinuteWindows() {
        // Five minutes of beats alternating 980 and 1020 ms: 60 bpm, RMSSD 40 ms.
        var beats: [Sample] = []
        var t: Int64 = 0
        var i = 0
        while t < 299_000 {
            let ibi: Int64 = i % 2 == 0 ? 980 : 1020
            t += ibi; i += 1
            if t < 300_000 { beats.append(Sample(kind: Kind.ibiGB, t: t, value: Double(ibi))) }
        }
        let w = ReadinessBuilder.fiveMinuteWindows(beats)
        XCTAssertEqual(w.count, 1)
        XCTAssertEqual(w.first?.hr ?? 0, 60, accuracy: 1.3, "median of an even count is either middle beat")
        XCTAssertEqual(w.first?.rmssd ?? 0, 40, accuracy: 0.01)
    }

    func testHalfDownloadedNightIsNotScored() {
        var ns = nights(20)
        ns[19].complete = false
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertNil(r.score)
        XCTAssertEqual(r.note, Readiness.waitingNote)
        XCTAssertEqual(r.nights, 20)
    }

    func testEveryContributorHasACardToHideWith() {
        // Hiding a card on Today also hides its readiness rows, matched by name: a renamed
        // contributor would quietly stay on screen.
        var ns = nights(20)
        for i in ns.indices { ns[i].sleepHours = 7.5; ns[i].sleepScore = 82 }
        let r = ReadinessScore.score(nights: ns, activeMinutes: active)
        XCTAssertEqual(r.contributors.count, 8)
        for c in r.contributors { XCTAssertNotNil(TodayVisibility.item(forContributor: c.name), c.name) }
    }

    func testMainBedtimeEdges() {
        let h: Int64 = 3_600_000, m: Int64 = 60_000
        func bed(_ s: Int64, _ e: Int64) -> Sample { Sample(kind: Kind.bedtime, t: s, value: Double(e)) }
        // Out of order, a damaged record that ends before it starts, and one inside another;
        // 2:31 to 3:00 is a 29-minute break, so it is joined.
        let records = [bed(27 * h, 30 * h), bed(23 * h, 26 * h + 31 * m), bed(25 * h, 24 * h), bed(24 * h, 25 * h)]
        let main = ReadinessBuilder.mainBedtime(records, endingFrom: 18 * h, to: 36 * h)
        XCTAssertEqual(main?.0, 23 * h)
        XCTAssertEqual(main?.1, 30 * h)
        // A break of 30 minutes or more splits the night, and the longer part wins.
        let split = ReadinessBuilder.mainBedtime([bed(23 * h, 24 * h), bed(24 * h + 30 * m, 30 * h)], endingFrom: 18 * h, to: 36 * h)
        XCTAssertEqual(split?.0, 24 * h + 30 * m)
        // A night ending after the window is not this morning's.
        XCTAssertNil(ReadinessBuilder.mainBedtime([bed(30 * h, 37 * h)], endingFrom: 18 * h, to: 36 * h))
    }

    func testMainBedtimeJoinsASplitNight() {
        let h: Int64 = 3_600_000
        func bed(_ s: Double, _ e: Double) -> Sample { Sample(kind: Kind.bedtime, t: Int64(s * Double(h)), value: e * Double(h)) }
        // A nap ending before the window, the night split in two by a sync, a short morning nap.
        let records = [bed(16.5, 17.8), bed(23, 27), bed(27.2, 32), bed(34, 35)]
        let main = ReadinessBuilder.mainBedtime(records, endingFrom: 18 * h, to: 36 * h)
        XCTAssertEqual(main?.0, 23 * h)
        XCTAssertEqual(main?.1, 32 * h)
        XCTAssertNil(ReadinessBuilder.mainBedtime([bed(16.5, 17.8)], endingFrom: 18 * h, to: 36 * h))
    }
}

/// The night from the store end to end: syncs that stop part way, and the ring's bedtime record.
final class NightDownloadTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var cal = Calendar(identifier: .gregorian)
    private var morning: Date!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try Store(url: dir.appendingPathComponent("t.db"))
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        morning = cal.date(from: DateComponents(year: 2026, month: 10, day: 29))!
    }
    override func tearDownWithError() throws { store = nil; try? FileManager.default.removeItem(at: dir) }

    /// Ring tick 1_000_000 (deciseconds) is noon the day before; `hour` counts from midnight (23:00 is -1).
    private func tick(_ hour: Double) -> UInt32 { UInt32(1_000_000 + Int(((hour + 12) * 3600 * 10).rounded())) }

    private func sync(at hour: Double, cursor: UInt32, _ events: [RingEvent]) throws {
        let base = morning.addingTimeInterval(-12 * 3600)
        let id = try store.beginSync(serial: "S", cursor: cursor, anchorUnix: Int64(base.timeIntervalSince1970) + Int64((hour + 12) * 3600),
                                     anchorTicks: tick(hour), utcOffsetMin: -240)
        let last = events.map(\.timestamp).max() ?? cursor
        _ = try store.insert(events, serial: "S", syncID: id, next: last + 1)
        try store.endSync(id: id, cursor: last + 1, newEvents: events.count)
        try store.decode()
    }

    /// HRV records every 30 minutes from 23:00 to 08:00, six 5-minute windows each: 60 bpm, with
    /// the night's low (50 bpm) in the record ending 02:30.
    private var records: [RingEvent] {
        stride(from: -1.0, through: 8.0, by: 0.5).map { hour in
            let bpm: UInt8 = hour == 2.5 ? 50 : 60
            return RingEvent(Packet(tag: 0x5d, payload: le(tick(hour)) + Array(repeating: [bpm, 40], count: 6).flatMap { $0 }))
        }
    }

    private func bedtime(written: Double, from start: Double, to end: Double) -> RingEvent {
        RingEvent(Packet(tag: 0x76, payload: le(tick(written)) + le(tick(start)) + le(tick(end))))
    }

    private func night() throws -> NightStats {
        try ReadinessBuilder(store: store, calendar: cal).nightStats(morning: morning, downloadedThrough: try store.downloaded()?.through)
    }

    func testNightWaitsForTheWholeDownloadThenEndsAtTheBedtimeRecord() throws {
        // The 08:15 sync stops with history left at 03:00.
        try sync(at: 8.25, cursor: 0, records.filter { $0.timestamp <= tick(3) })
        XCTAssertEqual(try store.downloaded()?.behind ?? 0, 5.25 * 3600, accuracy: 1)
        let half = try night()
        XCTAssertFalse(half.complete, "a night cut off at 03:00 is not scored")
        XCTAssertEqual(half.lowestHR ?? 0, 50, accuracy: 0.01)
        XCTAssertEqual(half.recoveryHours ?? 0, 0.75, accuracy: 0.01, "the cut-off night 'ends' at 03:00")

        // The next sync brings the rest, with the bedtime record (22:50 to 08:00) the ring writes then.
        try sync(at: 8.3, cursor: tick(3) + 1, records.filter { $0.timestamp > tick(3) } + [bedtime(written: 8.3, from: -70.0 / 60, to: 8)])
        let whole = try night()
        XCTAssertTrue(whole.complete)
        XCTAssertEqual(whole.recoveryHours ?? 0, 5.75, accuracy: 0.01, "low at 02:15 (inside the lowest half hour), waking at 08:00")
        XCTAssertEqual(whole.minutes, 110 * 5, "only windows inside the bedtime: 22:55 to 08:00")
    }

    func testABedtimeRecordFromPartWayThroughTheNightIsNotTheNight() throws {
        // A sync while asleep at 03:00 brings a bedtime record ending then; the night goes on to 08:00.
        try sync(at: 3, cursor: 0, records.filter { $0.timestamp <= tick(3) } + [bedtime(written: 3, from: -70.0 / 60, to: 3)])
        try sync(at: 8.25, cursor: tick(3) + 1, records.filter { $0.timestamp > tick(3) })
        let justAwake = try night()
        XCTAssertEqual(justAwake.recoveryHours ?? 0, 5.75, accuracy: 0.01, "the night runs on to the last HRV record")
        XCTAssertFalse(justAwake.complete, "without a bedtime record for the whole night, wait an hour past its end")

        let temp = RingEvent(Packet(tag: 0x46, payload: le(tick(9.4)) + fromHex("560A340A3908")!))
        try sync(at: 9.5, cursor: tick(8) + 1, [temp])
        XCTAssertTrue(try night().complete)
    }
}

/// Readiness from the store: whether "the previous day" really is yesterday.
final class PreviousDayFromStoreTests: XCTestCase {
    private var dir: URL!
    private var cal = Calendar(identifier: .gregorian)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Eight ordinary nights ending this morning, and the eight days before today with the ring on
    /// from 08:40 to 16:00 and 30 active minutes each. `yesterdayWorn: false` leaves yesterday's day out.
    private func readiness(yesterdayWorn: Bool) throws -> Readiness {
        let (builder, now) = try makeBuilder(yesterdayWorn: yesterdayWorn)
        return try builder.readiness(for: now)
    }

    private func makeBuilder(yesterdayWorn: Bool) throws -> (ReadinessBuilder, Date) {
        let store = try Store(url: dir.appendingPathComponent(yesterdayWorn ? "worn.db" : "off.db"))
        let today = cal.date(from: DateComponents(year: 2026, month: 10, day: 29))!
        let now = today.addingTimeInterval(10 * 3600)
        let nowTicks: UInt32 = 10_000_000
        func tick(_ d: Date) -> UInt32 { UInt32(Int(nowTicks) - Int((now.timeIntervalSince(d) * 10).rounded())) }
        let window: [UInt8] = [60, 40] // one 5-minute window: 60 bpm, RMSSD 40 ms
        var events: [RingEvent] = []
        for back in 0..<8 {
            let morning = cal.date(byAdding: .day, value: -back, to: today)!
            // The night: HRV records every half hour from 23:00 to 07:00, and its bedtime record.
            for half in stride(from: -1.0, through: 7.0, by: 0.5) {
                events.append(RingEvent(Packet(tag: 0x5d, payload: le(tick(morning.addingTimeInterval(half * 3600)))
                                               + Array(repeating: window, count: 6).flatMap { $0 })))
            }
            events.append(RingEvent(Packet(tag: 0x76, payload: le(tick(morning.addingTimeInterval(7.2 * 3600)))
                                           + le(tick(morning.addingTimeInterval(-70 * 60))) + le(tick(morning.addingTimeInterval(7 * 3600))))))
            // The day before that morning: two activity records of 200 minutes each.
            if back == 0 && !yesterdayWorn { continue }
            let day = cal.date(byAdding: .day, value: -(back + 1), to: today)!
            for (hour, active) in [(12.0, 30), (16.0, 0)] {
                let met = [UInt8](repeating: 35, count: active) + [UInt8](repeating: 12, count: 200 - active)
                events.append(RingEvent(Packet(tag: 0x50, payload: le(tick(day.addingTimeInterval(hour * 3600))) + [0] + met)))
            }
        }
        let id = try store.beginSync(serial: "S", cursor: 0, anchorUnix: Int64(now.timeIntervalSince1970), anchorTicks: nowTicks, utcOffsetMin: -240)
        _ = try store.insert(events, serial: "S", syncID: id, next: nowTicks)
        try store.endSync(id: id, cursor: nowTicks, newEvents: events.count)
        try store.decode()
        return (ReadinessBuilder(store: store, calendar: cal), now)
    }

    func testASecondReadingFromTheCacheMatchesTheFirst() throws {
        // The second call takes finished nights and days from the cache instead of the store.
        let (builder, now) = try makeBuilder(yesterdayWorn: true)
        let first = try builder.readiness(for: now), second = try builder.readiness(for: now)
        XCTAssertNotNil(first.score)
        XCTAssertEqual(first, second)
        XCTAssertNotNil(second.contributors.first { $0.name == "Activity balance" })
    }

    func testYesterdayWithTheRingOnCounts() throws {
        let r = try readiness(yesterdayWorn: true)
        XCTAssertNotNil(r.score)
        XCTAssertEqual(r.contributors.first { $0.name == "Previous day activity" }?.detail, "30 active min, usually 30")
    }

    func testADayWithoutTheRingIsNotReplacedByAnOlderOne() throws {
        // Until now the last day the ring was worn stood in for yesterday, however old it was.
        let r = try readiness(yesterdayWorn: false)
        XCTAssertNotNil(r.score)
        XCTAssertNil(r.contributors.first { $0.name == "Previous day activity" })
        XCTAssertNotNil(r.contributors.first { $0.name == "Activity balance" }, "the two-week balance needs no yesterday")
    }
}
