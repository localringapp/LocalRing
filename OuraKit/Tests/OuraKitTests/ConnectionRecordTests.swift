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

    func testAFailedTrySaysWhichStep() {
        func step(_ text: String) -> SyncStep { SyncStep(text, during: .history) }
        XCTAssertEqual(step("timed out after 30 s waiting for the connection"), .connecting)
        XCTAssertEqual(step("timed out after 30 s waiting for service discovery"), .services)
        XCTAssertEqual(step("timed out after 90 s waiting for notifications to turn on"), .notifications)
        XCTAssertEqual(step("timed out after 30 s waiting for the write to finish"), .writing)
        XCTAssertEqual(step("firmware: the ring disconnected"), .ringDetails)
        XCTAssertEqual(step("auth refused: wrong key"), .signIn)
        XCTAssertEqual(step("clock: the ring disconnected"), .clock)
        XCTAssertEqual(step("status SpO2: the ring disconnected"), .features)
        // Bluetooth's own words don't say where the sync was.
        XCTAssertEqual(step("The connection has timed out unexpectedly."), .history)
        XCTAssertEqual(SyncStep("The specified device has disconnected from us.", during: .ringDetails), .ringDetails)
        for s in SyncStep.allCases { XCTAssertEqual(SyncStep(place: s.place), s) }
        XCTAssertNil(SyncStep(place: 99))
        XCTAssertTrue(ConnectionNote.isBluetooth(NSError(domain: "CBErrorDomain", code: 6)))
        XCTAssertFalse(ConnectionNote.isBluetooth(OuraError("no ring found")))
    }

    /// Nothing new may change what counts as a ring that is hard to reach.
    func testOpeningTheAppDoesNotHideAMiss() {
        let missed = RingIssue.notFound.place
        var record = ConnectionRecord()
        for _ in 1...2 {
            record.add(.opened); record.add(.looking); record.add(.notHeard)
            record.add(.failedAt, SyncStep.connecting.place); record.add(.syncFailed, missed); record.add(.leftScreen)
        }
        XCTAssertTrue(record.hardToReach)
        for event in ConnectionNote.Event.allCases { record.add(event, 1) }
        XCTAssertFalse(record.report(heading: []).contains("unknown"))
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
