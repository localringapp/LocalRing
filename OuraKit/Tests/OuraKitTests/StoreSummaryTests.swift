// Exercise the shipping decoder with constructed packets only.
import SQLite3
import XCTest
@testable import OuraKit

final class SyntheticVectorTests: XCTestCase {
    func testConstructedEvents() {
        func d(_ tag: UInt8, _ body: [UInt8]) -> [Sample] {
            decodeEvent(tag: tag, body: body, t: 0)
        }
        XCTAssertEqual(d(0x46, SyntheticEvents.temperature).map(\.value), [SyntheticEvents.degrees])
        XCTAssertEqual(d(0x53, [3]).map(\.value), [1])
        XCTAssertEqual(d(0x53, [1]).map(\.value), [0])
        let intervals = [800, 855, 801, 990, 1002, 812, 765]
        XCTAssertEqual(d(0x80, SyntheticEvents.intervals(intervals)).map(\.value), intervals.map(Double.init))
        let mixed = SyntheticEvents.intervals([805], status: 3) + SyntheticEvents.intervals([1100])
        XCTAssertEqual(d(0x80, mixed).map(\.value), [1100])
        let act = d(0x50, SyntheticEvents.activity)
        XCTAssertEqual(act.filter { $0.kind == Kind.steps }.map(\.value), [5.5, 5.5, 5.5, 5.5])
        XCTAssertEqual(act.filter { $0.kind == Kind.met }.map(\.value), [1, 2, 3, 4])
        XCTAssertEqual(d(0x50, [0, 129]).first?.value ?? 0, 13, accuracy: 0.001)
        XCTAssertEqual(d(0x6a, SyntheticEvents.night), [Sample(kind: Kind.breath, t: 0, value: 14),
                                                        Sample(kind: Kind.sleepMotion, t: 0, value: 1),
                                                        Sample(kind: Kind.sleepHR, t: 0, value: 60)])
        let body = le(10_000) + le(46_000)
        let bed = decodeEvent(tag: 0x76, body: body, t: 0, ticks: 50_000)
        XCTAssertEqual(bed, [Sample(kind: Kind.bedtime, t: -4_000_000, value: -400_000)])
        XCTAssertTrue(d(0x76, body).isEmpty, "A bed interval requires a clock anchor")
        XCTAssertTrue(decodeEvent(tag: 0x76, body: le(1) + le(1), t: 0, ticks: 1).isEmpty)
    }
}

final class StoreSummaryTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// An event whose payload is `[ring ts u32][body]`, as it arrives on the wire.
    private func ev(_ tag: UInt8, _ ts: UInt32, _ body: String) -> RingEvent {
        RingEvent(Packet(tag: tag, payload: le(ts) + fromHex(body)!))
    }

    func testSyncDecodeAndSummarize() throws {
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        // Anchor: ring tick 10_000 is 2026-10-21 12:00 local.
        let noon = cal.date(from: DateComponents(year: 2026, month: 10, day: 21, hour: 12))!
        let anchorUnix = Int64(noon.timeIntervalSince1970), anchorTicks: UInt32 = 10_000
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: anchorUnix, anchorTicks: anchorTicks, utcOffsetMin: -240)
        let beats = hex(SyntheticEvents.burst)
        let events = [ev(0x80, anchorTicks - 300, beats), ev(0x80, anchorTicks - 150, beats),
                      ev(0x50, anchorTicks - 50, hex(SyntheticEvents.activity)),
                      ev(0x46, anchorTicks - 20, hex(SyntheticEvents.temperature)),
                      ev(0x43, anchorTicks - 10, hex(Array("batt: 75".utf8)))]
        let added = try store.insert(events, serial: "S", syncID: sync, next: 9_701)
        XCTAssertEqual(added, 5)
        XCTAssertEqual(try store.insert(events, serial: "S", syncID: sync, next: 9_701), 0, "duplicates ignored")
        XCTAssertEqual(try store.cursor(serial: "S"), 9_701)

        let counts = try store.decode()
        XCTAssertEqual(counts[Kind.ibiGreen], 16)
        XCTAssertEqual(try store.decode(), [:], "incremental decode adds nothing new")
        XCTAssertEqual(try store.decode(rebuild: true)[Kind.ibiGreen], 16)

        let s = try SummaryBuilder(store: store, calendar: cal).summary(for: noon, profile: BodyProfile(weightKg: 70))
        XCTAssertEqual(s.steps.value, 22)
        XCTAssertEqual(s.steps.status, .unconfirmed)
        XCTAssertEqual(s.heartRate.status, .confirmed)
        XCTAssertEqual(s.heartRate.value ?? 0, 75, accuracy: 0.01)
        XCTAssertEqual(s.skinTemp.value, SyntheticEvents.degrees)
        XCTAssertEqual(s.battery.value, 75)
        XCTAssertEqual(s.activeCalories.value ?? 0, 6.0 * 3.5 * 70 / 200, accuracy: 0.01)
        XCTAssertEqual(s.hrv.status, .pending)
        XCTAssertEqual(s.sleepMinutes.status, .pending)
        XCTAssertNil(s.hrv.value, "pending is never shown as a number")

        let noWeight = try SummaryBuilder(store: store, calendar: cal).summary(for: noon)
        XCTAssertEqual(noWeight.activeCalories.status, .pending)

        // A day's export is a complete store of its own: decoding it gives the same samples.
        let range = try XCTUnwrap(try store.capturedRange())
        let file = dir.appendingPathComponent("export.db")
        XCTAssertEqual(try store.exportEvents(capturedFrom: range.first, to: range.last + 1, into: file), 5)
        XCTAssertEqual(try store.exportEvents(capturedFrom: range.last + 1, to: range.last + 86_400,
                                              into: dir.appendingPathComponent("empty.db")), 0)
        let copy = try Store(url: file)
        XCTAssertEqual(try copy.eventCount(), 5)
        XCTAssertEqual(try copy.decode()[Kind.ibiGreen], 16)
        XCTAssertEqual(try store.exportEvents(capturedFrom: range.first, to: range.last + 1, into: file), 5, "overwrites")

        // Merging it into a store with history of its own (a phone after a reset) adds, never replaces.
        let phone = try Store(url: dir.appendingPathComponent("local.db"))
        let own = try phone.beginSync(serial: "S", cursor: 0, anchorUnix: anchorUnix + 86_400, anchorTicks: 50, utcOffsetMin: -240)
        _ = try phone.insert([ev(0x46, 40, hex(SyntheticEvents.temperature))], serial: "S", syncID: own, next: 41)
        XCTAssertEqual(try phone.merge(from: file), 5)
        XCTAssertEqual(try phone.merge(from: file), 0, "a second drop adds nothing")
        XCTAssertEqual(try phone.eventCount(), 6)
        XCTAssertEqual(try phone.cursor(serial: "S"), 41, "the phone keeps its own cursor")
        XCTAssertEqual(try phone.decode()[Kind.ibiGreen], 16)
    }

    func testBedtimeAndBreathing() throws {
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        // Ring tick 1,000,000 is 2026-10-22 12:00; one hour is 36,000 ticks.
        let noon = cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 12))!
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: Int64(noon.timeIntervalSince1970),
                                       anchorTicks: 1_000_000, utcOffsetMin: -240)
        let hour: UInt32 = 36_000
        // In bed midnight to 8:00, recorded at noon; 30 sleep windows at 16/min from 1:00, one at 12/min.
        var events = [ev(0x76, 1_000_000, hex(le(1_000_000 - 12 * hour) + le(1_000_000 - 4 * hour)))]
        for i in 0..<30 { events.append(ev(0x6a, 1_000_000 - 11 * hour + UInt32(i) * 300, hex(SyntheticEvents.night))) }
        events.append(ev(0x6a, 1_000_000 - 10 * hour, hex(SyntheticEvents.night)))
        _ = try store.insert(events, serial: "S", syncID: sync, next: 1_000_001)
        try store.decode()

        let s = try SummaryBuilder(store: store, calendar: cal).summary(for: noon)
        XCTAssertEqual(s.bedtime?.start, cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 0)))
        XCTAssertEqual(s.bedtime?.end, cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 8)))
        XCTAssertEqual(s.sleepMinutes.value, 480)
        XCTAssertEqual(s.breathRate?.value, 14)
        XCTAssertEqual(s.breathRate?.status, .unconfirmed)

        let dayBefore = try SummaryBuilder(store: store, calendar: cal).summary(for: noon.addingTimeInterval(-86_400))
        XCTAssertNil(dayBefore.bedtime)
        XCTAssertEqual(dayBefore.breathRate?.status, .pending)
    }

    func testReplayGivesOneFullRowADay() throws {
        // tools/replay.sh's numbers: one row a day, as many columns as the header, empty when unknown.
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(try Replay.nights(store: store, profile: BodyProfile(), calibration: nil, calendar: cal).count, 0)
        // In bed midnight to 8:00 on Oct 22, recorded at noon (as in testBedtimeAndBreathing).
        let noon = cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 12))!
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: Int64(noon.timeIntervalSince1970),
                                       anchorTicks: 1_000_000, utcOffsetMin: -240)
        let hour: UInt32 = 36_000
        _ = try store.insert([ev(0x76, 1_000_000, hex(le(1_000_000 - 12 * hour) + le(1_000_000 - 4 * hour)))],
                             serial: "S", syncID: sync, next: 1_000_001)
        // Replay runs over the days the events were downloaded (not the days they describe), so
        // date the download to that noon, as a sync that day would.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("t.db").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE events SET captured_unix = \(Int64(noon.timeIntervalSince1970))", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try store.decode()
        let rows = try Replay.nights(store: store, profile: BodyProfile(), calibration: nil, calendar: cal)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.count, Replay.header.count)
        XCTAssertEqual(rows.first?[0], "2026-10-22")
        XCTAssertEqual(rows.first?[1], "8.00")
        XCTAssertEqual(rows.first?[2], "", "no movement records, so no time asleep")
    }

    func testBurstsSplitOnGaps() {
        let mk = { (t: Int64) in Sample(kind: Kind.ibiGreen, t: t, value: 800) }
        let a = (0..<12).map { mk(Int64($0) * 800) }
        let b = (0..<5).map { mk(600_000 + Int64($0) * 800) } // too short to count
        let c = (0..<10).map { mk(1_200_000 + Int64($0) * 800) }
        let bursts = SummaryBuilder.bursts(a + b + c)
        XCTAssertEqual(bursts.map(\.beats), [12, 10])
        XCTAssertEqual(bursts.first?.bpm, 75)
    }

    func testSeatedRestingNeedsStillMinutes() {
        let minute: Int64 = 60_000
        // Four bursts of 12 beats at 20, 40, 60 and 80 minutes: 75, 70, 100 and 60 bpm.
        let starts: [(Int64, Double)] = [(20 * minute, 800), (40 * minute, 857), (60 * minute, 600), (80 * minute, 1000)]
        var beats: [Sample] = []
        for (start, ibi) in starts {
            for i in 0..<12 { beats.append(Sample(kind: Kind.ibiGreen, t: start + Int64(i) * 1000, value: ibi)) }
        }
        func met(_ m: Int64, _ v: Double) -> Sample { Sample(kind: Kind.met, t: m * minute, value: v) }
        var activity: [Sample] = (14...21).map { met($0, 1.2) }    // still before the first burst
        activity += (34...41).map { met($0, $0 == 37 ? 2.1 : 1.3) } // one spike before the second
        activity += (54...61).map { met($0, 1.2) }                  // still before the third
        activity.append(met(80, 1.2))                               // too few minutes logged before the fourth
        let bursts = SummaryBuilder.markStill(SummaryBuilder.bursts(beats), met: activity)
        XCTAssertEqual(bursts.map { $0.bpm }, [75, 70, 100, 60])
        XCTAssertEqual(bursts.map { $0.still }, [true, false, true, false])
        let r = SummaryBuilder.seatedResting(bursts)
        XCTAssertEqual(r?.value, 88, "mean of the still bursts, 75 and 100, rounded")
        XCTAssertEqual(r?.status, .unconfirmed)
        XCTAssertNil(SummaryBuilder.seatedResting(Array(bursts.prefix(2))), "one still burst is not enough")
    }

    func testSnapshotRoundTripAndStaleness() throws {
        let url = dir.appendingPathComponent("snap.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snap = WidgetSnapshot.placeholder
        try snap.save(to: url)
        let back = try XCTUnwrap(WidgetSnapshot.load(from: url))
        XCTAssertEqual(back.today.steps, snap.today.steps)
        XCTAssertFalse(back.isStale(at: snap.lastSync!.addingTimeInterval(3600)))
        XCTAssertTrue(back.isStale(at: snap.lastSync!.addingTimeInterval(4 * 3600)))
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date())!
        XCTAssertEqual(back.summary(at: tomorrow).steps.status, .pending, "yesterday's totals are not shown today")
        XCTAssertEqual(back.today.totalCalories, snap.today.totalCalories)
    }

    func testSnapshotFromBeforeTotalsStillDecodes() throws {
        // A snapshot an older build wrote: no total, distance or active minutes, and activity extras
        // without the iPhone's share.
        var snap = WidgetSnapshot.placeholder
        snap.today.activity = ActivityExtras(stepsNotCounted: 0, stepsFromWatch: 10, kcalFromWatch: 1, rides: [], workouts: [])
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try e.encode(snap)) as? [String: Any])
        var today = try XCTUnwrap(json["today"] as? [String: Any])
        for k in ["totalCalories", "restingCalories", "distance", "activeMinutes"] { today.removeValue(forKey: k) }
        json["today"] = today
        let url = dir.appendingPathComponent("old.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let back = try XCTUnwrap(WidgetSnapshot.load(from: url))
        XCTAssertNil(back.today.totalCalories)
        XCTAssertEqual(back.today.activity?.sources, ["ring", "Apple Watch"])
    }

    func testPhoneOnlyDayIsApplesCount() throws {
        // No ring records today, only the iPhone's steps: shown as a real count, not "not calibrated".
        let store = try Store(url: dir.appendingPathComponent("p.db"))
        let day0 = Calendar.current.startOfDay(for: Date())
        try store.saveHealth([HealthSample(uuid: "p", source: HealthSource.iphone, kind: HealthKind.steps,
                                           start: day0.addingTimeInterval(3600), end: day0.addingTimeInterval(4200), value: 1200)])
        let s = try SummaryBuilder(store: store).summary(for: day0, profile: BodyProfile(weightKg: 80, heightCm: 180, age: 40, sex: .male),
                                                         now: day0.addingTimeInterval(6 * 3600))
        XCTAssertEqual(s.steps.value ?? 0, 1200, accuracy: 1e-6)
        XCTAssertEqual(s.steps.status, MetricStatus.confirmed)
        XCTAssertEqual(s.steps.note, "from your iPhone")
        XCTAssertEqual(s.activeCalories.note, "needs the ring or your Apple Watch")
        let bmr: Double = 10 * 80 + 6.25 * 180 - 5 * 40 + 5
        XCTAssertEqual(s.restingCalories?.value ?? 0, bmr / 4, accuracy: 0.5)
        XCTAssertNil(s.totalCalories?.value, "no total without active calories")
        let stride: Double = 1.8 * 0.415
        XCTAssertEqual(s.distance?.value ?? 0, 1200 * stride, accuracy: 1e-6)
        XCTAssertEqual(s.activity?.sources, ["iPhone"])
    }
}
