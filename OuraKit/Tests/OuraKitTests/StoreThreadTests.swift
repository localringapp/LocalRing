// The store used from two threads at once, as the app does: the ring worker writes while the
// screen reads. Transactions must not run into each other, and the screen's reads (through
// `reader()`) see only finished work and never wait for the writer.
import XCTest
@testable import OuraKit

final class StoreThreadTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("store-threads-\(UUID().uuidString)")
        store = try Store(url: dir.appendingPathComponent("ring.db"))
    }
    override func tearDownWithError() throws { store = nil; try? FileManager.default.removeItem(at: dir) }

    private func point(_ i: Int) -> RoutePoint {
        RoutePoint(t: day.addingTimeInterval(Double(i)), lat: 41.3, lon: -72.9, speed: nil, accuracy: 5)
    }
    private func points(in s: Store) throws -> Int { try s.route(from: day, to: day.addingTimeInterval(86_400)).count }

    func testTransactionsFromTwoThreadsDoNotCollide() throws {
        // SQLite keeps one transaction per connection. Without the lock held across a whole
        // transaction, the second thread's BEGIN failed ("cannot start a transaction within a
        // transaction") or its rows joined the first thread's transaction.
        var failures: [String] = []
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 4) { thread in
            for i in 0..<50 {
                do { try store.saveRoute([point(thread * 1000 + i * 2), point(thread * 1000 + i * 2 + 1)]) } catch {
                    lock.lock(); failures.append("\(error)"); lock.unlock()
                }
            }
        }
        XCTAssertEqual(failures, [])
        XCTAssertEqual(try points(in: store), 4 * 50 * 2)
    }

    func testATransactionInsideAnotherJoinsIt() throws {
        try store.transaction {
            try store.saveRoute([point(1)])
            try store.saveRoute([point(2)])
        }
        XCTAssertEqual(try points(in: store), 2)
        // And a failure anywhere inside undoes all of it.
        XCTAssertThrowsError(try store.transaction {
            try store.saveRoute([point(3)])
            throw OuraError("stop")
        })
        XCTAssertEqual(try points(in: store), 2)
    }

    func testTheReaderSeesOnlyFinishedWork() throws {
        try store.saveRoute([point(1)])
        let reader = try store.reader()
        XCTAssertTrue(reader.readOnly)
        XCTAssertEqual(try points(in: reader), 1)
        try store.transaction {
            try store.saveRoute([point(2), point(3)])
            XCTAssertEqual(try points(in: store), 3, "the writer sees its own work")
            XCTAssertEqual(try points(in: reader), 1, "the screen doesn't see half a write")
        }
        XCTAssertEqual(try points(in: reader), 3, "and sees it once it is done")
    }

    func testTheReaderDoesNotWaitForTheWriter() throws {
        try store.saveRoute([point(1)])
        let reader = try store.reader()
        let inside = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "writer done")
        DispatchQueue.global().async { [store] in
            // A long write (a merge, a full decode) holding the writer's connection.
            try? store!.transaction {
                try store!.saveRoute([self.point(2)])
                inside.signal()
                _ = release.wait(timeout: .now() + 10)
            }
            finished.fulfill()
        }
        XCTAssertEqual(inside.wait(timeout: .now() + 5), .success)
        let started = Date()
        XCTAssertEqual(try points(in: reader), 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "the read didn't wait for the write")
        release.signal()
        wait(for: [finished], timeout: 10)
        XCTAssertEqual(try points(in: reader), 2)
    }

    func testTheReaderRefusesWrites() throws {
        let reader = try store.reader()
        XCTAssertThrowsError(try reader.saveRoute([point(1)]))
        XCTAssertEqual(try points(in: store), 0)
    }
}
