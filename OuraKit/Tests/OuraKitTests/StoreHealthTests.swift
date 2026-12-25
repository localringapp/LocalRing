// The store's self-repair: it can tell when it takes writes, be closed and opened again without
// losing anything, and its errors carry SQLite's exact code.
import SQLite3
import XCTest
@testable import OuraKit

final class StoreHealthTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("store-health-\(UUID().uuidString)/ring.db")
    }

    func testReopenKeepsTheData() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try store.saveDevice(serial: "S1", hardware: "hw", firmware: "fw")
        try store.check()
        try store.reopen()
        try store.check()
        try store.saveDevice(serial: "S2", hardware: "hw", firmware: "fw")
        store.checkpoint()
        XCTAssertEqual(try store.eventCount(), 0)
        func size(_ path: String) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) }
        XCTAssertEqual(try size(url.path + "-wal"), 0) // emptied by the checkpoint
        XCTAssertGreaterThan(try size(url.path), 0)
    }

    func testErrorsCarryTheExactCode() throws {
        // A folder where the database should be: opening fails, and says how.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Store(url: url)) { XCTAssertTrue($0.localizedDescription.contains("(code "), $0.localizedDescription) }
    }

    func testAStoreThatLostItsFilesHealsByReopening() throws {
        // The database is replaced underneath an open connection (what a stuck connection looks like).
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try store.saveDevice(serial: "S1", hardware: "hw", firmware: "fw")
        for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + ext) }
        try store.reopen()
        try store.check()
        try store.saveDevice(serial: "S2", hardware: "hw", firmware: "fw")
    }

    func testMergesSurviveReadsFromAnotherThread() throws {
        // The screen reads the store while the worker merges. An unfinished read used to make
        // SQLite refuse to let go of the other file, and every merge after that failed.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try store.saveDevice(serial: "S1", hardware: "hw", firmware: "fw")
        let stop = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            while stop.wait(timeout: .now()) == .timedOut { _ = try? store.eventTagCounts(); _ = try? store.eventCount() }
            done.signal()
        }
        defer { stop.signal(); done.wait() }
        for i in 0..<200 {
            // A new file each time, deleted right after.
            let other = url.deletingLastPathComponent().appendingPathComponent("other.db")
            try autoreleasepool {
                let source = try Store(url: other)
                try source.saveRoute([RoutePoint(t: Date(timeIntervalSince1970: Double(i)), lat: 0, lon: 0, speed: nil, accuracy: nil)])
                source.checkpoint()
            }
            try store.merge(from: other)
            for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: other.path + ext) }
            try store.check()
        }
        XCTAssertEqual(try store.route(from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 200)).count, 200)
    }

    func testASyncGetsItsOwnRowWhileAnotherThreadWrites() throws {
        // Health and route writes come from other threads during a sync. Each insert changes
        // SQLite's "last row id", so the sync's id must be read under the same lock as its insert:
        // a wrong id files the sync's events under another sync and dates them by its anchor.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        let stop = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var i = 0
            while stop.wait(timeout: .now()) == .timedOut {
                i += 1
                try? store.saveRoute([RoutePoint(t: Date(timeIntervalSince1970: Double(i)), lat: 0, lon: 0, speed: nil, accuracy: nil)])
            }
            done.signal()
        }
        defer { stop.signal(); done.wait() }
        for i in 1...1500 {
            let id = try store.beginSync(serial: "S", cursor: 0, anchorUnix: Int64(i), anchorTicks: 10, utcOffsetMin: 0)
            XCTAssertEqual(id, Int64(i), "sync rows are numbered from 1; any other id belongs to another table's row")
            if id != Int64(i) { break }
        }
    }

    /// Runs SQL on the store's file through a second connection, to plant rows the app would never write.
    private func tamper(_ url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw OuraError("open failed") }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw OuraError(String(cString: sqlite3_errmsg(db))) }
    }

    func testDamagedRowsAreSkippedNotFatal() throws {
        // A row no ring could have sent (from a damaged or hand-made file that was merged in) used
        // to stop the app with a trap, at every launch.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        let sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: 1_790_000_000, anchorTicks: 10_000, utcOffsetMin: 0)
        let good = RingEvent(Packet(tag: 0x46, payload: le(9_000) + SyntheticEvents.temperature))
        XCTAssertEqual(try store.insert([good], serial: "S", syncID: sync, next: 9_001), 1)
        try tamper(url, """
            INSERT INTO events (serial, sync_id, tag, ring_ts, body, captured_unix) VALUES ('S', \(sync), 999, 9100, x'00', 5);
            INSERT INTO events (serial, sync_id, tag, ring_ts, body, captured_unix) VALUES ('S', \(sync), -3, 9200, x'00', 5);
            """)
        XCTAssertEqual(try store.decode(rebuild: true), [Kind.skinTemp: 1])
        XCTAssertEqual(try store.eventTagCounts().map(\.tag), [0x46])
        XCTAssertEqual(try store.eventCount(), 3, "the odd rows stay stored; they are only never decoded")

        try tamper(url, "UPDATE sync_state SET next_cursor = -7")
        XCTAssertEqual(try store.cursor(serial: "S"), 0)
        try tamper(url, "UPDATE sync_state SET next_cursor = 99999999999")
        XCTAssertEqual(try store.cursor(serial: "S"), .max, "past the ring's clock, so the next sync starts from zero")
    }

    func testTheNewestEventIDMovesWithAMerge() throws {
        // History merged from the Mac is older than the phone's own events, but its rows are still
        // numbered after them. The screen drops its cached nights when this number changes.
        let url = tempURL()
        let dir = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let phone = try Store(url: url)
        XCTAssertEqual(try phone.lastEventID(), 0)
        let own = try phone.beginSync(serial: "S", cursor: 0, anchorUnix: 2_000_000, anchorTicks: 50, utcOffsetMin: 0)
        let body = SyntheticEvents.temperature
        _ = try phone.insert([RingEvent(Packet(tag: 0x46, payload: le(40) + body))], serial: "S", syncID: own, next: 41)
        XCTAssertEqual(try phone.lastEventID(), 1)

        // The Mac's history, fetched long before.
        let macURL = dir.appendingPathComponent("mac.db")
        let mac = try Store(url: macURL)
        let old = try mac.beginSync(serial: "S", cursor: 0, anchorUnix: 1_000_000, anchorTicks: 900, utcOffsetMin: 0)
        _ = try mac.insert((1...3).map { RingEvent(Packet(tag: 0x46, payload: le(UInt32($0) * 100) + body)) }, serial: "S", syncID: old, next: 301)
        mac.checkpoint()

        XCTAssertEqual(try phone.merge(from: macURL), 3)
        XCTAssertEqual(try phone.lastEventID(), 4)
    }

    // MARK: Decode in batches, from a saved mark

    private let everything = (from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 4_000_000_000))

    /// Adds `n` temperature events (one sample each) starting at ring time `ts`, then `quiet`
    /// events that decode to nothing, as one sync.
    private func add(_ n: Int, quiet: Int = 0, from ts: UInt32, to store: Store) throws {
        let sync = try store.beginSync(serial: "S", cursor: ts, anchorUnix: 1_790_000_000 + Int64(ts) / 10, anchorTicks: ts + 5_000, utcOffsetMin: 0)
        var events: [RingEvent] = []
        for i in 0..<n { events.append(RingEvent(Packet(tag: 0x46, payload: le(ts + UInt32(i)) + SyntheticEvents.temperature))) }
        for i in 0..<quiet { events.append(RingEvent(Packet(tag: 0x43, payload: le(ts + UInt32(n + i)) + Array("hello".utf8)))) }
        XCTAssertEqual(try store.insert(events, serial: "S", syncID: sync, next: ts + UInt32(n + quiet)), n + quiet)
    }

    func testDecodeInSmallBatchesGivesEverySampleOnce() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try add(23, quiet: 4, from: 1_000, to: store)
        XCTAssertEqual(try store.decode(batch: 5), [Kind.skinTemp: 23])
        XCTAssertEqual(try store.decode(batch: 5), [:], "nothing is decoded twice")
        XCTAssertEqual(store.decodedMark, try store.lastEventID(), "events that give no samples are passed too")
        XCTAssertEqual(try store.decode(rebuild: true, batch: 5), [Kind.skinTemp: 23])
        XCTAssertEqual(try store.samples(Kind.skinTemp, from: everything.from, to: everything.to).count, 23)
        XCTAssertEqual(store.decodedMark, try store.lastEventID())
        // And the next sync's events are the only ones read.
        try add(2, from: 9_000, to: store)
        XCTAssertEqual(try store.decode(batch: 5), [Kind.skinTemp: 2])
    }

    func testAStoreFromBeforeTheMarkCarriesOnWhereItStopped() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try add(10, from: 1_000, to: store)
        try store.decode()
        try tamper(url, "DELETE FROM meta") // as an earlier build left it: samples, no mark
        XCTAssertNil(store.decodedMark)
        XCTAssertEqual(try store.decode(), [:])
        XCTAssertEqual(store.decodedMark, try store.lastEventID(), "found the slow way once, then kept")
        try add(3, from: 9_000, to: store)
        XCTAssertEqual(try store.decode(), [Kind.skinTemp: 3])
        XCTAssertEqual(try store.samples(Kind.skinTemp, from: everything.from, to: everything.to).count, 13)
    }

    func testSamplesClearedFromOutsideAreDecodedAgain() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try add(6, from: 1_000, to: store)
        try store.decode()
        try tamper(url, "DELETE FROM samples")
        XCTAssertEqual(try store.decode(), [Kind.skinTemp: 6], "the mark alone must not hide an empty table")
    }

    func testSamplesAnotherToolAddedAreNotDecodedTwice() throws {
        // The Mac's ring tool decodes into the same tables and knows nothing of the mark.
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try add(4, from: 1_000, to: store)
        try store.decode()
        let had = try store.lastEventID()
        try add(2, from: 9_000, to: store)
        try tamper(url, "INSERT INTO samples (kind, t_ms, value, event_id) SELECT '\(Kind.skinTemp)', 1, 30, id FROM events WHERE id > \(had) ORDER BY id")
        XCTAssertEqual(try store.decode(), [:])
        XCTAssertEqual(try store.samples(Kind.skinTemp, from: everything.from, to: everything.to).count, 6)
    }

    func testAWholeBatchOfDamagedRowsDoesNotStopTheRest() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        try add(12, from: 1_000, to: store)
        try tamper(url, "UPDATE events SET tag = 999 WHERE id <= 6")
        XCTAssertEqual(try store.decode(batch: 3), [Kind.skinTemp: 6])
    }
}
