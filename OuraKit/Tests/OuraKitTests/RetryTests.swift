// Retrying a ring connection: which failures are tried again, how many times, and not past the
// time a background wake has.
import CoreBluetooth
import SQLite3
import XCTest
@testable import OuraKit

final class RetryTests: XCTestCase {
    func testWhichFailuresAreWorthRetrying() {
        XCTAssertTrue(Retry.worthRetrying(OuraError("timed out after 30 s waiting for the connection")))
        XCTAssertTrue(Retry.worthRetrying(OuraError("connect failed: The connection has timed out unexpectedly.")))
        XCTAssertTrue(Retry.worthRetrying(OuraError("service discovery: the ring disconnected")))
        XCTAssertTrue(Retry.worthRetrying(CBError(.connectionTimeout)))
        XCTAssertFalse(Retry.worthRetrying(OuraError("auth refused: wrong key")))
        XCTAssertFalse(Retry.worthRetrying(OuraError("Bluetooth permission is off for this app")))
        XCTAssertFalse(Retry.worthRetrying(OuraError("Bluetooth is unavailable here")))
        XCTAssertFalse(Retry.worthRetrying(CBError(.peerRemovedPairingInformation)))
        // A damaged key stays damaged: no point connecting three times to find that out again.
        XCTAssertFalse(Retry.worthRetrying(OuraError("the ring key is not 16 bytes")))
        // A cancelled connection stops immediately (for example when the user starts fresh pairing).
        XCTAssertFalse(Retry.worthRetrying(OuraError("connection cancelled")))
        // SQLite's own words for a full phone, as Store reports them.
        XCTAssertFalse(Retry.worthRetrying(OuraError("sqlite step failed: \(String(cString: sqlite3_errstr(SQLITE_FULL)))")))
    }

    /// The words `RingLink.connect` ends with when Bluetooth is switched off. They read as "The connection
    /// dropped", after three tries of 10 s.
    func testBluetoothSwitchedOffIsSaidAndNotTriedAgain() {
        let l = FrameLink(log: { _ in })
        XCTAssertThrowsError(try l.wait(0.1, "Bluetooth to power on") { false }) {
            XCTAssertEqual(RingIssue($0.localizedDescription), .off)
            XCTAssertFalse(Retry.worthRetrying($0))
        }
        XCTAssertEqual(RingIssue("timed out after 30 s waiting for service discovery"), .interrupted)
    }

    func testTriesAgainUntilItWorks() throws {
        var calls = 0, lines: [String] = []
        let r = try Retry.run(attempts: 3, deadline: Date().addingTimeInterval(60), pause: 0, log: { lines.append($0) }) { n -> Int in
            calls += 1
            if n < 3 { throw OuraError("timed out after 30 s waiting for the connection") }
            return 42
        }
        XCTAssertEqual(r, 42)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(lines.count, 2)
    }

    func testStopsAfterTheLastAttempt() {
        var calls = 0
        XCTAssertThrowsError(try Retry.run(attempts: 2, deadline: Date().addingTimeInterval(60), pause: 0, log: { _ in }) { _ in
            calls += 1
            throw OuraError("fetch: the ring disconnected")
        })
        XCTAssertEqual(calls, 2)
    }

    func testAFinalFailureIsReportedAtOnce() {
        var calls = 0
        XCTAssertThrowsError(try Retry.run(attempts: 3, deadline: Date().addingTimeInterval(60), pause: 0, log: { _ in }) { _ in
            calls += 1
            throw OuraError("auth refused: wrong key")
        }) { XCTAssertEqual($0.localizedDescription, "auth refused: wrong key") }
        XCTAssertEqual(calls, 1)
    }

    func testNoNewAttemptWithoutTimeLeft() {
        // A background wake with 10 s left doesn't start another connection.
        var calls = 0
        XCTAssertThrowsError(try Retry.run(attempts: 3, deadline: Date().addingTimeInterval(10), minimumLeft: 15, pause: 0,
                                           log: { _ in }) { _ in
            calls += 1
            throw OuraError("timed out after 30 s waiting for the connection")
        })
        XCTAssertEqual(calls, 1)
    }

    /// A kept link nobody signs in on is ended by the ring after a minute, again and again.
    func testARingThatConnectsByItselfIsSyncedOnAKeptLink() {
        func next(_ since: TimeInterval, kept: Bool = true, wanted: Bool = false) -> Nearby {
            Nearby.next(wanted: wanted, kept: kept, sinceSync: since, gap: 900)
        }
        XCTAssertEqual(next(110), .sync)
        XCTAssertEqual(next(59), .sync)
        XCTAssertEqual(next(5), .hold, "not in a loop with a sync that keeps failing")
        XCTAssertEqual(next(110, kept: false), .letGo)
        XCTAssertEqual(next(900, kept: false), .sync)
        XCTAssertEqual(next(5, kept: false, wanted: true), .sync)
        XCTAssertEqual(next(.infinity), .sync)
    }
}
