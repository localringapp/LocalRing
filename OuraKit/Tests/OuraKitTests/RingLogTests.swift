import XCTest
@testable import OuraKit

final class RingLogTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func event(_ tag: UInt8, _ ticks: UInt32, _ body: [UInt8]) -> RingEvent {
        let time = (0..<4).map { UInt8(truncatingIfNeeded: ticks >> (8 * $0)) }
        return RingEvent(Packet(tag: tag, payload: time + body))
    }
    /// A made-up address, to see that it stays out.
    private let begin: [UInt8] = [3, 2, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0x4f, 0, 0]
    private func end(_ reason: UInt8) -> [UInt8] { [2, 0, 3, 0, 0, 0, reason, 0x0e, 0, 4, 7, 0] }

    func testTheRingsOwnLogIsDatedAndEndsUpInTheReport() throws {
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        let sync = try store.beginSync(serial: "SECRET", cursor: 0, anchorUnix: 1_800_000_000, anchorTicks: 10_000, utcOffsetMin: 0)
        _ = try store.insert([
            event(0x5b, 9_000, begin), event(0x43, 9_010, Array("blestda;1".utf8)), event(0x5b, 9_100, end(0x16)),
            event(0x45, 9_200, [1] + Array("chg. stopped".utf8)), event(0x43, 9_300, Array("batt: 75".utf8)),
        ], serial: "SECRET", syncID: sync, next: 9_301)
        let log = try store.ringLog()
        XCTAssertEqual(log.map(\.text), ["Connected to a device (address type 2)",
                                         "Connection ended: the ring ended it (0x16)", "Charging stopped", "Battery 75%"])
        XCTAssertEqual(log.first?.date, Date(timeIntervalSince1970: 1_800_000_000 - 100))

        let report = ConnectionRecord().report(heading: [], ring: log, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(report.hasSuffix("""
            The ring’s own log, up to the last sync
            Jan 15 07:58:50  Battery 75%
            Jan 15 07:58:40  Charging stopped
            Jan 15 07:58:30  Connection ended: the ring ended it (0x16)
            Jan 15 07:58:20  Connected to a device (address type 2)
            """), report)
        for hidden in ["SECRET", "aa", "bb:cc"] { XCTAssertFalse(report.contains(hidden), hidden) }
    }

    func testOnlyTheNewestEventsAreRead() throws {
        let store = try Store(url: dir.appendingPathComponent("t.db"))
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: 1_800_000_000, anchorTicks: 10_000, utcOffsetMin: 0)
        _ = try store.insert((0..<20).map { event(0x5b, 1_000 + $0, begin) }, serial: "S", syncID: sync, next: 1_020)
        XCTAssertEqual(try store.ringLog(rows: 5).count, 5)
        XCTAssertEqual(try store.ringLog(limit: 3).count, 3)
        XCTAssertEqual(try Store(url: dir.appendingPathComponent("empty.db")).ringLog(), [])
    }

    func testDamagedOrUnrelatedEventsAreLeftOut() {
        for tag: UInt8 in [0x43, 0x45, 0x53, 0x5b, 0x61, 0x80] { XCTAssertNil(RingLogEntry.text(tag: tag, body: [])) }
        XCTAssertNil(RingLogEntry.text(tag: 0x5b, body: [2, 0, 3]))
        XCTAssertNil(RingLogEntry.text(tag: 0x5b, body: [4, 0xfb, 0, 0xfb, 0, 0, 0, 0]))
        XCTAssertNil(RingLogEntry.text(tag: 0x61, body: Array("ble_lfclk;3".utf8)))
        XCTAssertNil(RingLogEntry.text(tag: 0x43, body: Array("ble someone's text".utf8)))
        XCTAssertEqual(RingLogEntry.text(tag: 0x43, body: Array("blestda;15".utf8)), "Bluetooth note blestda;15")
        XCTAssertEqual(RingLogEntry.text(tag: 0x5b, body: end(0x3e)), "Connection ended: reason 0x3e")
    }
}
