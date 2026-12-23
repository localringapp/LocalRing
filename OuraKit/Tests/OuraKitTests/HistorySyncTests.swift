import XCTest
@testable import OuraKit

/// A ring that answers from a script and keeps a list of everything that happened, in order.
private final class FakeLink: RequestLink {
    let diary: Diary
    /// Answers by request name (see `name`); `nil` in the list means no answer. Fetches use up `batches`.
    var answers: [String: [Packet]?] = [
        "hardware": [Packet(tag: 0x19, payload: [0] + Array("TEST_04".utf8) + [0, 0])],
        "battery": [Packet(tag: 0x0d, payload: [76, 0, 0, 0, 0, 0])],
        "stream on": [Packet(tag: 0x17, payload: [0])],
        "stream off": [Packet(tag: 0x17, payload: [0])],
        "clock": [Packet(tag: 0x13, payload: le(50_000) + [0])],
        "flush": [Packet(tag: 0x29, payload: [0])],
    ]
    var batches: [[Packet]?] = []
    var clockRequest: [UInt8] = []
    var fetchQuiet: [Double] = []

    init(_ diary: Diary) { self.diary = diary }

    private func name(_ bytes: [UInt8]) -> String {
        switch bytes[0] {
        case 0x18: return "hardware"
        case 0x0c: return "battery"
        case 0x16: return bytes[2] == 2 ? "stream on" : "stream off"
        case 0x12: return "clock"
        case 0x28: return "flush"
        case 0x10: return "fetch \(le32(bytes, 2))"
        default: return "unexpected \(hex(bytes))"
        }
    }

    func request(_ bytes: [UInt8], _ label: String, secret: Bool, quiet: Double,
                 terminal: (Packet) -> Bool) throws -> [Packet] {
        let name = name(bytes)
        diary.lines.append(name)
        if name == "clock" { clockRequest = bytes }
        var reply: [Packet]?
        if name.hasPrefix("fetch") {
            fetchQuiet.append(quiet)
            XCTAssertEqual(bytes[6], 255)
            reply = batches.isEmpty ? nil : batches.removeFirst()
        } else {
            reply = answers[name] ?? nil
        }
        guard let reply else { throw OuraError("no answer to \(name)") }
        XCTAssertTrue(reply.contains(where: terminal) || name == "clock", "\(name) would have waited in vain")
        return reply
    }
}

private final class Diary { var lines: [String] = [] }

private final class MemoryStore: HistoryStore {
    let diary: Diary
    var savedCursor: UInt32 = 0
    var events: [RingEvent] = []
    var device: [String] = []
    var begun: (cursor: UInt32, unix: Int64, ticks: UInt32, offset: Int)?
    var ended: (id: Int64, cursor: UInt32, new: Int)?
    var insertFailsAt: Int?
    var endError: Error?
    var decodeError: Error?
    private var inserts = 0

    init(_ diary: Diary) { self.diary = diary }

    func saveDevice(serial: String, hardware: String, firmware: String) { device = [serial, hardware, firmware] }
    func cursor(serial: String) -> UInt32 { savedCursor }
    func beginSync(serial: String, cursor: UInt32, anchorUnix: Int64, anchorTicks: UInt32, utcOffsetMin: Int) -> Int64 {
        diary.lines.append("begin")
        begun = (cursor, anchorUnix, anchorTicks, utcOffsetMin)
        return 7
    }
    func endSync(id: Int64, cursor: UInt32, newEvents: Int) throws {
        diary.lines.append("end")
        XCTAssertNil(ended, "ended twice")
        ended = (id, cursor, newEvents)
        if let endError { throw endError }
    }
    func insert(_ new: [RingEvent], serial: String, syncID: Int64, next: UInt32) throws -> Int {
        XCTAssertEqual(syncID, 7)
        inserts += 1
        if inserts == insertFailsAt { throw OuraError("disk full") }
        diary.lines.append("save \(new.count) next \(next)")
        let unknown = new.filter { !events.contains($0) }
        events += unknown
        savedCursor = next
        return unknown.count
    }
    func decodeNew() throws {
        diary.lines.append("decode")
        if let decodeError { throw decodeError }
    }
}

final class HistorySyncTests: XCTestCase {
    private let diary = Diary()
    private lazy var link = FakeLink(diary)
    private lazy var store = MemoryStore(diary)
    private var logged: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_700_000_000.75)
    private var zone = TimeZone(secondsFromGMT: 3600)!
    private var featuresError: Error?

    private func event(_ ticks: UInt32) -> Packet { Packet(tag: 0x53, payload: le(ticks) + [3]) }

    private func batch<S: Sequence>(_ ticks: S, left: UInt32 = 0) -> [Packet] where S.Element == UInt32 {
        let events = ticks.map(event)
        return events + [Packet(tag: 0x11, payload: [UInt8(truncatingIfNeeded: events.count), 0] + le(left))]
    }

    @discardableResult
    private func sync(deadline: Double = 60, duringMeasurement: Bool = false) throws -> SyncResult {
        let sync = HistorySync(link: link, log: { self.logged.append($0) }, ensureFeatures: {
            self.diary.lines.append("features")
            if let error = self.featuresError { throw error }
        })
        sync.now = { self.clock }
        sync.timeZone = { self.zone }
        return try sync.run(store: store, id: RingIdentity(serial: "S1", firmware: "9.9.9"),
                            started: clock.addingTimeInterval(-2), deadline: clock.addingTimeInterval(deadline),
                            duringMeasurement: duringMeasurement)
    }

    private func assertFails(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try sync(), file: file, line: line) {
            XCTAssertTrue("\($0)".contains(text), "\($0)", file: file, line: line)
        }
    }

    // MARK: The usual course

    func testWholeSyncInOrder() throws {
        // A backlog of two full batches, then the end. Only the first fetch and those after "0 left" are flushed.
        link.batches = [batch(1...255, left: 9000), batch(256...510), batch([])]
        let result = try sync()
        XCTAssertEqual(diary.lines, [
            "hardware", "battery", "stream on", "clock", "begin", "features",
            "flush", "fetch 0", "save 255 next 256",
            "fetch 256", "save 255 next 511",
            "flush", "fetch 511",
            "stream off", "end", "decode",
        ])
        XCTAssertEqual(result.fetched, 510)
        XCTAssertEqual(result.added, 510)
        XCTAssertEqual(result.battery, 76)
        XCTAssertEqual(result.seconds, 2, accuracy: 0.001)
        XCTAssertEqual(store.device, ["S1", "TEST_04", "9.9.9"])
        XCTAssertEqual(store.ended?.cursor, 511)
        XCTAssertEqual(store.ended?.new, 510)
        XCTAssertEqual(link.fetchQuiet, [6, 6, 6])
        XCTAssertEqual(logged, ["Sync done: 510 events fetched, 510 new, 2.0 s"])
    }

    func testOnlyUnknownEventsCountAsNew() throws {
        store.events = [RingEvent(event(10))]
        link.batches = [batch([10, 11]), batch([])]
        let result = try sync()
        XCTAssertEqual(result.fetched, 2)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(store.ended?.new, 1)
    }

    func testClockAndAnchor() throws {
        link.batches = [batch([])]
        zone = TimeZone(secondsFromGMT: -(3 * 3600 + 900))! // -3:15, rounded down to -3:30
        try sync()
        XCTAssertEqual(link.clockRequest, Req.setClock(unixSeconds: 1_700_000_000, zoneHalfHours: -7))
        XCTAssertEqual(store.begun?.unix, 1_700_000_000)
        XCTAssertEqual(store.begun?.ticks, 50_000)
        XCTAssertEqual(store.begun?.offset, -195)
    }

    func testQuarterHourZoneEastIsRoundedDown() throws {
        link.batches = [batch([])]
        zone = TimeZone(secondsFromGMT: 5 * 3600 + 45 * 60)!
        try sync()
        XCTAssertEqual(link.clockRequest.last, 11)
        XCTAssertEqual(store.begun?.offset, 345)
    }

    func testGoesOnFromTheSavedCursor() throws {
        store.savedCursor = 50_000
        link.batches = [batch([])]
        try sync()
        XCTAssertTrue(diary.lines.contains("fetch 50000"))
        XCTAssertEqual(store.begun?.cursor, 50_000)
        XCTAssertEqual(store.ended?.cursor, 50_000)
        XCTAssertEqual(logged.count, 1)
    }

    func testRestartedRingIsReadFromTheStart() throws {
        store.savedCursor = 50_001
        link.batches = [batch([5]), batch([])]
        try sync()
        XCTAssertTrue(diary.lines.contains("fetch 0"))
        XCTAssertEqual(store.begun?.cursor, 0)
        XCTAssertEqual(store.ended?.cursor, 6)
        XCTAssertTrue(logged.contains { $0.contains("restarted") })
    }

    func testDuringAMeasurementStreamAndFeaturesAreLeftAlone() throws {
        link.batches = [batch([5]), batch([])]
        try sync(duringMeasurement: true)
        XCTAssertFalse(diary.lines.contains { $0.hasPrefix("stream") || $0 == "features" })
        XCTAssertEqual(store.events.count, 1)
    }

    // MARK: When the ring is empty

    func testReplayedTailEndsTheSync() throws {
        link.batches = [batch([10, 11, 12]), batch([11, 12])]
        XCTAssertEqual(try sync().fetched, 3)
        XCTAssertEqual(store.ended?.cursor, 13)
    }

    func testStopsAfterThreeSmallTails() throws {
        link.batches = (1...9).map { batch([UInt32($0)]) }
        XCTAssertEqual(try sync().fetched, 3)
        XCTAssertEqual(store.ended?.cursor, 4)
    }

    func testABigBatchStartsTheTailCountAgain() throws {
        // 31 events are a tail, 32 are not.
        link.batches = [batch(1...31), batch(32...62), batch(63...94), batch([95]), batch([96]), batch([97]), batch([98])]
        XCTAssertEqual(try sync().fetched, 97)
        XCTAssertEqual(link.batches.count, 1)
    }

    func testBytesLeftWithoutEventsIsAnError() {
        link.batches = [batch([10], left: 500), batch([10], left: 500)]
        assertFails("500 bytes")
        XCTAssertEqual(Array(diary.lines.suffix(3)), ["stream off", "end", "decode"])
        XCTAssertEqual(store.ended?.cursor, 11)
    }

    func testImpossibleTimesAreDroppedAndLogged() throws {
        link.batches = [batch([10, 3_970_646_416]), batch([])]
        XCTAssertEqual(try sync().fetched, 1)
        XCTAssertEqual(store.ended?.cursor, 11)
        XCTAssertTrue(logged.contains { $0.contains("Dropped 1") })
    }

    // MARK: Out of time

    func testDeadlineAlreadyPast() throws {
        XCTAssertEqual(try sync(deadline: -1).fetched, 0)
        XCTAssertFalse(diary.lines.contains { $0.hasPrefix("fetch") || $0 == "flush" })
        XCTAssertEqual(Array(diary.lines.suffix(3)), ["stream off", "end", "decode"])
    }

    func testDeadlineBetweenBatchesKeepsWhatWasSaved() throws {
        link.batches = [batch(1...255, left: 9000), batch(256...510)]
        let start = clock
        let sync = HistorySync(link: link, log: { self.logged.append($0) }, ensureFeatures: {})
        // Time runs out as soon as the first batch has been saved.
        sync.now = { self.store.events.isEmpty ? start : start.addingTimeInterval(100) }
        let result = try sync.run(store: store, id: RingIdentity(serial: "S1", firmware: "9.9.9"), started: start,
                                  deadline: start.addingTimeInterval(60), duringMeasurement: false)
        XCTAssertEqual(result.fetched, 255)
        XCTAssertEqual(store.ended?.cursor, 256)
        XCTAssertEqual(link.batches.count, 1)
    }

    // MARK: Failures

    func testSmallFailuresDoNotStopTheSync() throws {
        for name in ["battery", "stream on", "stream off", "flush"] { link.answers[name] = .some(nil) }
        link.batches = [batch([5]), batch([])]
        let result = try sync()
        XCTAssertNil(result.battery)
        XCTAssertEqual(result.fetched, 1)
        XCTAssertTrue(diary.lines.contains("stream off"))
    }

    func testImpossibleBatteryIsNotReported() throws {
        link.answers["battery"] = [Packet(tag: 0x0d, payload: [200])]
        link.batches = [batch([])]
        XCTAssertNil(try sync().battery)
    }

    func testClockWithoutUsableReplyIsAnError() {
        link.answers["clock"] = [Packet(tag: 0x13, payload: [1, 2, 3])]
        assertFails("clock")
        XCTAssertEqual(diary.lines, ["hardware", "battery", "stream on", "clock", "stream off"])
        XCTAssertNil(store.ended)
    }

    func testNoAnswerToTheClockIsAnError() {
        link.answers["clock"] = .some(nil)
        assertFails("no answer to clock")
        XCTAssertEqual(diary.lines.last, "stream off")
    }

    func testFeatureErrorEndsTheSyncTidily() {
        featuresError = OuraError("feature refused")
        assertFails("feature refused")
        XCTAssertEqual(Array(diary.lines.suffix(3)), ["features", "stream off", "end"])
    }

    func testDroppedLinkBeforeAnythingWasSaved() {
        link.batches = [nil]
        assertFails("no answer to fetch 0")
        XCTAssertEqual(store.ended?.new, 0)
        XCTAssertFalse(diary.lines.contains("decode"))
    }

    func testDroppedLinkAfterABatchKeepsAndDecodesIt() {
        link.batches = [batch(1...255, left: 9000), nil]
        assertFails("no answer to fetch 256")
        XCTAssertEqual(store.savedCursor, 256)
        XCTAssertEqual(store.ended?.cursor, 256)
        XCTAssertEqual(store.ended?.new, 255)
        XCTAssertEqual(diary.lines.filter { $0 == "decode" }.count, 1)
        XCTAssertTrue(logged.last!.contains("255 events fetched, 255 new"))
    }

    func testFailedSaveDoesNotMoveTheCursor() {
        store.insertFailsAt = 2
        link.batches = [batch(1...255, left: 9000), batch(256...510)]
        assertFails("disk full")
        XCTAssertEqual(store.ended?.cursor, 256)
        XCTAssertEqual(store.ended?.new, 255)
    }

    func testLaterErrorsDoNotHideTheFirst() {
        store.endError = OuraError("end broke")
        store.decodeError = OuraError("decode broke")
        link.batches = [batch(1...255, left: 9000), nil]
        assertFails("no answer to fetch 256")
        XCTAssertTrue(diary.lines.contains("decode"))
        XCTAssertTrue(logged.contains { $0.contains("end broke") })
        XCTAssertTrue(logged.contains { $0.contains("decode broke") })
    }

    func testDecodeErrorOnItsOwnIsReported() {
        store.decodeError = OuraError("decode broke")
        link.batches = [batch([])]
        assertFails("decode broke")
        XCTAssertNotNil(store.ended)
    }
}
