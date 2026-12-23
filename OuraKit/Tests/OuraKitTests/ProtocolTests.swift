// Known-answer vectors from open_oura: AES, frames, history batches and cursor validation.
// Requests, decoders and the sync have their own test files.
import XCTest
@testable import OuraKit

final class ProtocolTests: XCTestCase {
    func testAuthVector() {
        let key = fromHex("4431967d8bacc2659743142b68391d9a")!
        let nonce = fromHex("0e2d6a0a08c99b4365f458e6e97382")!
        XCTAssertEqual(hex(encryptNonce(key: key, nonce: nonce)), "a38a8772d3acb6db5c2b516dd56987c8")
        XCTAssertEqual(fingerprint(key).count, 8)
    }

    func testFrameParsing() {
        let ps = Packet.parseMany([0x0d, 0x03, 0x59, 0x00, 0x00, 0x2f, 0x02, 0x2e, 0x00])
        XCTAssertEqual(ps.count, 2)
        XCTAssertEqual(ps[0].tag, 0x0d)
        XCTAssertEqual(ps[0].payload[0], 0x59)
        XCTAssertEqual(ps[1].ext, 0x2e)
        XCTAssertEqual(ps[1].payload[1], 0)
    }

    func testHistoryBatches() throws {
        let pk = { (h: String) in Packet.parseMany(fromHex(h)!)[0] }
        let legacy = try decodeBatch([pk("43086400000074657374"), pk("1106000000000000")])
        XCTAssertEqual(legacy.events.count, 1)
        XCTAssertEqual(legacy.events[0].timestamp, 100)
        XCTAssertEqual(legacy.bytesLeft, 0)
        XCTAssertThrowsError(try decodeBatch([pk("43086400000074657374")]))
    }

    func testCursorValidation() {
        let start: UInt32 = 6_906_561
        let poisoned = [6_906_620, 2_390_248_269, 3_970_646_416, 3_970_646_462, 3_970_646_516, 3_970_646_537, 3_970_646_538]
            .map { RingEvent(Packet(tag: 0x7e, payload: le(UInt32($0)))) }
        let v = validate(Batch(events: poisoned, bytesLeft: 0), start: start)
        XCTAssertEqual(v.events.count, 1)
        XCTAssertEqual(v.next, 6_906_621)
        XCTAssertEqual(v.rejected, 6)
    }

    /// A ring that has run for more than 180 days: its history is all beyond a jump from 0.
    func testLongRunningRingIsReadFromTheStart() {
        let year: UInt32 = 365 * 24 * 3600 * 10
        let batch = Batch(events: [year - 600, year, 3_970_646_416].map { RingEvent(Packet(tag: 0x46, payload: le($0))) }, bytesLeft: 0)
        let v = validate(batch, start: 0, ringTime: year)
        XCTAssertEqual(v.events.count, 2)
        XCTAssertEqual(v.next, year + 1)
        XCTAssertEqual(v.rejected, 1, "later than the ring's own clock")
    }

    func testHexRejectsGarbage() {
        XCTAssertNil(fromHex("abc"))
        XCTAssertNil(fromHex("zz"))
        XCTAssertEqual(fromHex(" 0aff\n"), [0x0a, 0xff])
    }
}
