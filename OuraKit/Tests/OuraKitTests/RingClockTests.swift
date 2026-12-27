import XCTest
@testable import OuraKit

/// A ring that stops and starts again, with made-up times. Ticks are tenths of a second.
final class RingClockTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    /// The real time at which the ring's count was 0, had it never stopped.
    private let zero: Int64 = 1_800_000_000
    private let hour: Int64 = 3600

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try Store(url: dir.appendingPathComponent("t.db"))
    }
    override func tearDownWithError() throws { store = nil; try FileManager.default.removeItem(at: dir) }

    private func event(_ tag: UInt8, _ ticks: Int64, _ body: [UInt8]) -> RingEvent {
        RingEvent(Packet(tag: tag, payload: le(UInt32(ticks)) + body))
    }
    private func worn(_ ticks: Int64) -> RingEvent { event(0x53, ticks, [3]) }
    private func battery(_ ticks: Int64, _ level: Int) -> RingEvent { event(0x43, ticks, Array("batt: \(level)".utf8)) }
    /// What the ring writes as it starts: its calendar clock (if it has one) and the restart record.
    private func restart(_ ticks: Int64, at unix: Int64?, cause: UInt32 = 0) -> [RingEvent] {
        (unix.map { [event(0x42, ticks - 1, le(UInt32($0)) + [0, 0, 0, 0, 0xf6])] } ?? [])
            + [event(0x41, ticks, le(cause) + [0x30, 2, 10, 4, 1, 0, 1, 2, 0, 0])]
    }
    /// One sync at `unix`, with the ring's count at `ticks`. `to`: how far it read, the whole history unless given.
    @discardableResult
    private func sync(_ unix: Int64, _ ticks: Int64, _ events: [RingEvent], to: Int64? = nil, serial: String = "S") throws -> Int64 {
        let id = try store.beginSync(serial: serial, cursor: 0, anchorUnix: unix, anchorTicks: UInt32(ticks), utcOffsetMin: 0)
        let next = UInt32(to ?? ticks)
        let added = try store.insert(events, serial: serial, syncID: id, next: next)
        try store.endSync(id: id, cursor: next, newEvents: added)
        try store.decode()
        return id
    }
    /// When the "put on" events happened, in seconds after `zero`.
    private func times() throws -> [Double] {
        try store.samples(Kind.worn, from: .distantPast.addingTimeInterval(1e9), to: Date(timeIntervalSince1970: 4e9))
            .map { Double($0.t) / 1000 - Double(zero) }
    }
    private func check(_ expected: [Int64], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try times(), expected.map(Double.init), file: file, line: line)
        try store.decode(rebuild: true)
        XCTAssertEqual(try times(), expected.map(Double.init), "after reading everything again", file: file, line: line)
    }

    /// On for 4 more minutes after a sync, off for a day, then started and synced.
    func testEventsFromBeforeAStopKeepTheirTime() throws {
        let off = 26 * hour + 900
        try sync(zero + 1000, 10_000, [battery(9_000, 99)])
        try sync(zero + 1300 + off, 13_000, [worn(12_000)] + restart(12_500, at: zero + 1250 + off) + [worn(12_600)])
        try check([1200, 1260 + off])
        let stop = try XCTUnwrap(try store.ringStops().first)
        XCTAssertEqual(try store.ringStops().count, 1)
        XCTAssertEqual(stop.from, Date(timeIntervalSince1970: Double(zero + 1250)))
        XCTAssertEqual(stop.to, Date(timeIntervalSince1970: Double(zero + 1250 + off)))
        XCTAssertEqual(stop.batteryBefore, 99)
        XCTAssertEqual(stop.cause?.code, 0)
        XCTAssertEqual(RingStop.text(stop.duration), "26 h 15 min")
    }

    /// After losing power the count can come back below the one the last sync saw.
    func testACountThatComesBackALittleLower() throws {
        try sync(zero + 1000, 10_000, [worn(9_990)])
        try sync(zero + 11 * hour, 10_500, [worn(9_930)] + restart(9_940, at: zero + 11 * hour - 56) + [worn(9_950)])
        try check([993, 999, 11 * hour - 55])
    }

    func testTwoStopsBetweenTwoSyncsAreToldApart() throws {
        try sync(zero, 10_000, [])
        // Off for 2 h after 100 s, on for 1000 s, off for 5 h, then synced after 100 s.
        let first = 100 + 2 * hour, second = first + 1000 + 5 * hour
        try sync(zero + second + 100, 22_000, [worn(10_500)] + restart(11_000, at: zero + first) + [worn(15_000)]
                 + restart(21_000, at: zero + second, cause: 1) + [worn(21_500)])
        XCTAssertEqual(try times(), [50, Double(first + 400), Double(second + 50)])
        XCTAssertEqual(try store.ringStops().map(\.duration), [Double(2 * hour), Double(5 * hour)])
    }

    /// Cut off before the restart was read: what did arrive was written before the stop, and stays put when the
    /// next sync brings the rest.
    func testAStopWhoseRestartIsStillOnTheRing() throws {
        try sync(zero, 10_000, [])
        try sync(zero + 9 * hour, 50_000, [worn(20_000)], to: 20_001)
        XCTAssertEqual(try times(), [1000])
        XCTAssertEqual(try store.ringStops(), [], "not known yet when it was")
        let back = zero + 9 * hour - 1000 // 10,000 ticks before the sync
        try sync(zero + 9 * hour + 60, 50_600, [worn(30_000)] + restart(40_000, at: back) + [worn(45_000)])
        try check([1000, 2000, 9 * hour - 500])
        XCTAssertEqual(try store.ringStops().first?.duration, Double(9 * hour - 4000))
    }

    func testARestartWithoutACalendarClockGetsTheWholeStop() throws {
        try sync(zero, 10_000, [])
        try sync(zero + 5 * hour, 20_000, [worn(12_000)] + restart(15_000, at: nil) + [worn(16_000)])
        try check([200, 5 * hour - 400])
    }

    /// Later syncs carry the stop too: events they bring from before it are moved, the rest isn't.
    func testLaterSyncsAreNotMoved() throws {
        try sync(zero, 10_000, [])
        try sync(zero + 5 * hour, 20_000, restart(15_000, at: zero + 5 * hour - 500))
        try sync(zero + 6 * hour, 56_000, [worn(14_000), worn(50_000)])
        try check([400, 6 * hour - 600])
    }

    func testWhatIsNotAStopChangesNothing() throws {
        // A watchdog restart loses 10 s.
        try sync(zero, 10_000, [])
        try sync(zero + 1010, 20_000, [worn(12_000)] + restart(15_000, at: zero + 510, cause: 1))
        // The phone's date was set a day ahead: no restart, no stop.
        try sync(zero + 1110 + 24 * hour, 21_000, [worn(20_500)])
        XCTAssertEqual(try times(), [210, Double(1060 + 24 * hour)])
        XCTAssertEqual(try store.ringStops(), [])
    }

    func testAFactoryResetStartsANewCount() throws {
        try sync(zero, 5_000_000, [worn(4_999_000)])
        try sync(zero + 10 * hour, 6_000, [worn(3_000)] + restart(5_000, at: zero + 10 * hour - 100, cause: 0x10) + [worn(5_500)])
        try check([-100, 10 * hour - 300, 10 * hour - 50])
        XCTAssertEqual(try store.ringStops(), [])
    }

    func testAnotherRingIsLeftAlone() throws {
        try sync(zero, 10_000, [])
        try sync(zero + 5 * hour, 20_000, restart(15_000, at: zero + 5 * hour - 500))
        try sync(zero + 5 * hour, 20_000, [worn(12_000)], serial: "OTHER")
        try check([5 * hour - 800])
    }

    /// A night recorded across a stop: each end by its own side of it. A day off in between is no night.
    func testABedtimeAcrossAStop() throws {
        func night(off: Int64) throws -> [Sample] {
            store = try Store(url: dir.appendingPathComponent("\(off).db"))
            try sync(zero, 10_000, [])
            try sync(zero + 1000 + off, 20_000, restart(15_000, at: zero + 500 + off)
                     + [event(0x76, 16_000, le(UInt32(11_000)) + le(UInt32(15_500)))])
            return try store.samples(Kind.bedtime, from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 4e9))
        }
        XCTAssertEqual(try night(off: 2 * hour), [Sample(kind: Kind.bedtime, t: (zero + 100) * 1000, value: Double(zero + 550 + 2 * hour) * 1000)])
        XCTAssertEqual(try night(off: 25 * hour), [])
    }

    func testTheReportSaysWhenAndWhy() throws {
        let off = 26 * hour + 900
        try sync(zero + 1000, 10_000, [battery(9_000, 99), battery(9_100, 97), battery(9_900, 94)])
        try sync(zero + 1300 + off, 13_000, restart(12_500, at: zero + 1250 + off)
                 + [event(0x43, 12_508, Array("bc 0x66".utf8)), event(0x43, 12_540, Array("ini%;30;3312".utf8)),
                    battery(12_550, 30)])
        let report = ConnectionRecord().report(heading: ["Heading"], stops: try store.ringStops(), ring: try store.ringLog(),
                                               timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(report, """
            Heading

            The ring wasn’t running
            Jan 15 08:20:50 to Jan 16 10:35:50, 26 h 15 min. Battery before: 94%. Restart: power came back (0x0)

            Nothing recorded yet.

            The ring’s own log, up to the last sync
            Jan 16 10:35:55  Battery 30%
            Jan 16 10:35:54  Battery gauge started again at 30%, 3312 mV
            Jan 16 10:35:50  Start number 102
            Jan 16 10:35:50  Restarted: power came back (0x0), after not running for 26 h 15 min
            Jan 15 08:16:30  Battery 94%
            Jan 15 08:15:00  Battery 99%
            """)
    }

    func testRestartCauses() {
        XCTAssertEqual(RestartCause([1, 0, 0, 0, 0x30])?.text, "it hung and its watchdog restarted it (0x1)")
        XCTAssertEqual(RestartCause([0x10, 0, 0, 0])?.text, "its software restarted it (0x10)")
        XCTAssertEqual(RestartCause([0, 0, 4, 0])?.text, "woke from being switched off (0x40000)")
        XCTAssertEqual(RestartCause([2, 0, 0, 0])?.text, "a fault in its software (0x2)")
        XCTAssertEqual(RestartCause([0, 1, 0, 0])?.text, "reason 0x100")
        XCTAssertNil(RestartCause([0, 0, 0]))
        XCTAssertEqual(RingLogEntry.text(tag: 0x41, body: []), "Restarted")
        for damaged in ["bc 0x", "bc 0xzz", "ini%;130;3312", "ini%;30", "ini%;30;x"] {
            XCTAssertNil(RingLogEntry.text(tag: 0x43, body: Array(damaged.utf8)), damaged)
        }
    }
}
