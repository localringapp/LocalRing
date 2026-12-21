// Known-answer vectors carried over from the Mac tool's selfTest(): open_oura (AES, history
// batches, cursor validation) and Gadgetbridge's OuraHistoryImportTest (event decoders).
import XCTest
@testable import OuraKit

final class ProtocolTests: XCTestCase {
    func testAuthVector() {
        let key = fromHex("4431967d8bacc2659743142b68391d9a")!
        let nonce = fromHex("0e2d6a0a08c99b4365f458e6e97382")!
        XCTAssertEqual(hex(encryptNonce(key: key, nonce: nonce)), "a38a8772d3acb6db5c2b516dd56987c8")
        XCTAssertEqual(fingerprint(key).count, 8)
    }

    func testRequestEncoding() {
        let key = fromHex("4431967d8bacc2659743142b68391d9a")!
        XCTAssertEqual(Req.setAuthKey(key), [0x24, 0x10] + key)
        XCTAssertEqual(Req.authNonce, [0x2f, 0x01, 0x2b])
        XCTAssertEqual(Req.authenticate(key), [0x2f, 0x11, 0x2d] + key)
        XCTAssertEqual(Req.battery, [0x0c, 0x00])
        XCTAssertEqual(Req.setFeatureMode(Feature.spo2, Feature.automatic), [0x2f, 0x03, 0x22, 0x04, 0x01])
        XCTAssertEqual(Req.getEvent(0x0102, 255, -1), [0x10, 0x09, 0x02, 0x01, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff])
        XCTAssertEqual(Req.setTime(0x0102, halfHours: -8), [0x12, 0x09, 0x02, 0x01, 0, 0, 0, 0, 0, 0, 0xf8])
        XCTAssertEqual(Req.radioMode(2), [0x16, 0x01, 0x02])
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

    func testHexRejectsGarbage() {
        XCTAssertNil(fromHex("abc"))
        XCTAssertNil(fromHex("zz"))
        XCTAssertEqual(fromHex(" 0aff\n"), [0x0a, 0xff])
    }
}

final class DecoderTests: XCTestCase {
    private func d(_ tag: UInt8, _ h: String, _ t: Int64) -> [Sample] { decodeEvent(tag: tag, body: fromHex(h)!, t: t) }

    func testActivity() {
        let act = d(0x50, "481211130f2b", 600_000)
        XCTAssertEqual(act.filter { $0.kind == Kind.steps }.map(\.value), [15, 15, 14, 14, 14])
        XCTAssertEqual(act.filter { $0.kind == Kind.met }.map { Int(($0.value * 10).rounded()) }, [18, 17, 19, 15, 43])
        XCTAssertEqual(act.filter { $0.kind == Kind.met }.map(\.t), [300_000, 360_000, 420_000, 480_000, 540_000])
    }

    func testHRV() {
        let hrv = d(0x5d, "3a473a383a333c283d2a0000", 1_800_000).filter { $0.kind == Kind.hrvRMSSD }
        XCTAssertEqual(hrv.map(\.value), [71, 56, 51, 40, 42])
        XCTAssertEqual(hrv.map(\.t), [300_000, 600_000, 900_000, 1_200_000, 1_500_000])
    }

    func testBeatsBothLayouts() {
        let gb = d(0x60, "8b90958e848860908896969509e1", 0).filter { $0.kind == Kind.ibiGB }
        XCTAssertEqual(gb.map(\.value), [1112, 1152, 1192, 1136, 1056, 1088, 768])
        XCTAssertEqual(gb.last?.t, 0)
        XCTAssertEqual(gb.first?.t, -(768 + 1088 + 1056 + 1136 + 1192 + 1152))
        XCTAssertEqual(d(0x60, "3e5d0000000000aaaaaaaaaaaaaa", 0).filter { $0.kind == Kind.ibiGB }.map(\.value), [496, 744])
        XCTAssertEqual(d(0x60, "8b90958e848860908896969509e1", 0).filter { $0.kind == Kind.ibiOO }.map(\.value),
                       [1112, 1152, 1196, 1138, 1062, 1093])
    }

    func testTemperatureBatteryWear() {
        XCTAssertEqual(d(0x46, "ce0d420ece0b", 0), [Sample(kind: Kind.skinTemp, t: 0, value: 35.92)])
        XCTAssertEqual(d(0x43, "626174743a203937", 0), [Sample(kind: Kind.battery, t: 0, value: 97)])
        XCTAssertTrue(d(0x43, hex(Array("fea off".utf8)), 0).isEmpty)
        XCTAssertEqual(d(0x53, "013339393933", 0), [Sample(kind: Kind.worn, t: 0, value: 0)])
        XCTAssertEqual(d(0x53, "03343130", 0), [Sample(kind: Kind.worn, t: 0, value: 1)])
    }

    func testBatteryLines() {
        func batt(_ text: String) -> [Double] { decodeEvent(tag: 0x43, body: Array(text.utf8), t: 0).map(\.value) }
        XCTAssertEqual(batt("batt: 100"), [100])
        XCTAssertEqual(batt("batt: 0"), [0])
        XCTAssertEqual(batt("batt: 97\n"), [97], "a line end after the number is fine")
        XCTAssertEqual(batt("batt: 97\0"), [97])
        XCTAssertEqual(batt("batt: -5"), [], "a percent is never negative")
        XCTAssertEqual(batt("batt: 250"), [])
        XCTAssertEqual(batt("batt: 9x"), [])
        XCTAssertEqual(batt("batt: "), [])
    }

    func testSpO2() {
        // Header byte, then one percent a second ending at t; a trailing 0xff means more follows.
        // Readings outside 50 to 100 are dropped but keep their place in time.
        XCTAssertEqual(d(0x6f, "01616228ff", 10_000), [Sample(kind: Kind.spo2, t: 8_000, value: 97),
                                                     Sample(kind: Kind.spo2, t: 9_000, value: 98)])
        XCTAssertEqual(d(0x6f, "016162", 10_000), [Sample(kind: Kind.spo2, t: 9_000, value: 97),
                                                 Sample(kind: Kind.spo2, t: 10_000, value: 98)])
        XCTAssertEqual(d(0x6f, "01", 10_000), [], "too short")
    }

    func testEventTime() {
        // Two real syncs: anchors 1755 s apart, 17556 ticks apart.
        XCTAssertEqual(eventTime(ringTicks: 700_955, anchorUnix: 1_792_597_985, anchorTicks: 683_399),
                       1_792_599_740_600)
    }
}
