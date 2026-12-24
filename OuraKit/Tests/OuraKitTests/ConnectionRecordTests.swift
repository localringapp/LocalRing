import XCTest
@testable import OuraKit

final class ConnectionRecordTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testRepeatsAreCountedAndOldNotesFallOff() {
        var record = ConnectionRecord()
        record.add(.notHeard, at: start)
        record.add(.notHeard, at: start.addingTimeInterval(60))
        XCTAssertEqual(record.notes.count, 1)
        XCTAssertEqual(record.notes[0].count, 2)
        XCTAssertEqual(record.notes[0].last, start.addingTimeInterval(60))
        record.add(.dropped, 6, at: start)
        record.add(.dropped, 7, at: start)
        XCTAssertEqual(record.notes.count, 3, "Another error code is another event")
        for i in 0..<(ConnectionRecord.limit * 2) { record.add(.connected, i, at: start) }
        XCTAssertEqual(record.notes.count, ConnectionRecord.limit)
        XCTAssertEqual(record.notes.last?.number, ConnectionRecord.limit * 2 - 1)
    }

    func testARingMissedTwiceWithTheAppOpenIsHardToReach() {
        let missed = RingIssue.notFound.place
        var record = ConnectionRecord()
        for _ in 1...5 { record.add(.lookingInBackground); record.add(.syncFailed, missed) }
        XCTAssertFalse(record.hardToReach, "Out of range in the background is ordinary")
        record.add(.looking); record.add(.syncFailed, RingIssue.interrupted.place)
        record.add(.looking); record.add(.notHeard); record.add(.syncFailed, missed)
        XCTAssertFalse(record.hardToReach)
        record.add(.synced, 71)
        record.add(.looking); record.add(.notHeard); record.add(.syncFailed, missed)
        XCTAssertTrue(record.hardToReach)
    }

    func testReportIsNewestFirst() {
        var record = ConnectionRecord()
        record.add(.looking, at: start)
        record.add(.notHeard, at: start.addingTimeInterval(30))
        let report = record.report(heading: ["Heading"], timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(report, """
            Heading

            Jan 15 08:00:30  No connection: the ring was never heard
            Jan 15 08:00:00  Looking for the ring
            """)
        XCTAssertTrue(ConnectionRecord().report(heading: []).contains("Nothing recorded yet."))
    }

    func testErrorsKeepOnlyTheirCode() {
        let secret = [NSLocalizedDescriptionKey: "synthetic device detail"]
        let link = ConnectionNote.code(NSError(domain: "CBErrorDomain", code: 14, userInfo: secret))
        let att = ConnectionNote.code(NSError(domain: "CBATTErrorDomain", code: 14, userInfo: secret))
        XCTAssertEqual(link, 14)
        XCTAssertNotEqual(link, att)
        XCTAssertNil(ConnectionNote.code(nil))
        var record = ConnectionRecord()
        record.add(.connectFailed, link); record.add(.connectFailed, att)
        let report = record.report(heading: [])
        XCTAssertTrue(report.contains("(error 14)") && report.contains("(ATT error 14)"))
        XCTAssertFalse(report.contains("synthetic"))
        for issue in RingIssue.allCases { XCTAssertEqual(RingIssue(place: issue.place), issue) }
        XCTAssertNil(RingIssue(place: 99))
    }

    func testEraseRemovesTheRecordAndTheRingSoftware() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appendingPathComponent("ring.db"))
        var record = ConnectionRecord()
        record.add(.synced, 80, at: start)
        try store.setLocal(record, for: "connectionRecord")
        XCTAssertNil(try store.ringFirmware())
        try store.saveDevice(serial: "synthetic", hardware: "h", firmware: "2.13.1")
        XCTAssertEqual(try store.ringFirmware(), "2.13.1")
        XCTAssertEqual(try store.preference("connectionRecord", as: ConnectionRecord.self), record)
        try store.eraseLocalHistory()
        XCTAssertNil(try store.preference("connectionRecord", as: ConnectionRecord.self))
        XCTAssertNil(try store.ringFirmware())
    }
}
