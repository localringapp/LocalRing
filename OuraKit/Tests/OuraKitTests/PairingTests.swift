import XCTest
@testable import OuraKit

final class PairingTests: XCTestCase {
    func testPairingFailuresHaveSafeRecoveryCategories() {
        let cases: [(String, RingIssue)] = [
            ("error 700", .cancelled), ("error 750", .denied), ("error 550", .inactive),
            ("couldn't remove the old ring record", .staleRecord), ("Bluetooth is unavailable", .off),
            ("auth refused: ring is factory reset (no key yet)", .unassigned),
            ("ring refused the key", .rejected), ("auth refused", .rejected),
            ("connect failed: synthetic device", .notFound), ("ring disconnected", .interrupted),
            ("Keychain save failed", .keychain), ("database error: synthetic path", .storage),
            ("ring has no Oura service", .unsupported), ("choose your ring again", .wrongRing),
            ("the ring has 512 bytes of history left but sent no new events", .incomplete), ("sync again to resume", .incomplete),
            ("the ring did not answer the clock with its own time", .interrupted), ("unknown synthetic device detail", .unknown)
        ]
        for (message, issue) in cases {
            XCTAssertEqual(RingIssue(message), issue)
            XCTAssertFalse(String(describing: RingIssue(message)).contains("synthetic"))
        }
    }

    func testSelectionNeverFallsBackToADifferentPeripheral() {
        let target = UUID(), other = UUID()
        let selection = RingSelection(id: target)
        XCTAssertFalse(selection.accepts(other))
        XCTAssertNil(selection.pick([other: -20]))
        XCTAssertEqual(selection.pick([other: -20, target: -80]), target)
        XCTAssertEqual(RingSelection(id: nil).pick([other: -20, target: -80]), other)
    }

    func testPhoneMoveIsBoundToTheReceivingSheet() throws {
        let first = PhoneTransfer.Receiver(), second = PhoneTransfer.Receiver()
        let credential = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let message = try PhoneTransfer.response(to: first.request, key: credential)
        XCTAssertFalse(first.request.contains(":"))
        XCTAssertFalse(message.contains(":"))
        XCTAssertEqual(try PhoneTransfer.recipientLabel(first.request).count, 8)
        XCTAssertTrue(try first.open(message) == credential)
        XCTAssertThrowsError(try second.open(message))
        XCTAssertThrowsError(try first.open(first.request))
        XCTAssertThrowsError(try first.open(String(message.dropLast())))
        XCTAssertThrowsError(try PhoneTransfer.response(to: message, key: credential))
        XCTAssertThrowsError(try PhoneTransfer.response(to: first.request, key: []))
        XCTAssertThrowsError(try PhoneTransfer.recipientLabel("https://example.invalid"))
    }
}
