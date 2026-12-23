import XCTest
@testable import OuraKit

final class DecodersTests: XCTestCase {
    private let t: Int64 = 1_700_000_000_000

    private func decode(_ tag: UInt8, _ body: [UInt8], ticks: Int64? = nil) -> [Sample] {
        decodeEvent(tag: tag, body: body, t: t, ticks: ticks)
    }

    /// A sample dated `before` ms ahead of the event.
    private func s(_ kind: String, _ before: Int64, _ value: Double) -> Sample {
        Sample(kind: kind, t: t - before, value: value)
    }

    func testEventTime() {
        XCTAssertEqual(eventTime(ringTicks: 1_000, anchorUnix: 1_700_000_000, anchorTicks: 1_000), 1_700_000_000_000)
        XCTAssertEqual(eventTime(ringTicks: 985, anchorUnix: 1_700_000_000, anchorTicks: 1_000), 1_699_999_998_500)
        XCTAssertEqual(eventTime(ringTicks: 1_001, anchorUnix: 1_700_000_000, anchorTicks: 1_000), 1_700_000_000_100)
    }

    // MARK: Activity

    func testActivityIsDatedAtTheStartOfEachMinuteAndSharesTheSteps() {
        // 90 steps over four minutes; the MET bytes cover both halves of the scale and its edge.
        let out = decode(0x50, [90, 10, 127, 128, 144])
        XCTAssertEqual(out.filter { $0.kind == Kind.met },
                       [s("met", 240_000, 1.0), s("met", 180_000, 12.7), s("met", 120_000, 12.8), s("met", 60_000, 16.0)])
        XCTAssertEqual(out.filter { $0.kind == Kind.steps },
                       [240_000, 180_000, 120_000, 60_000].map { s("steps", $0, 22.5) })
    }

    func testActivityMinutesAddUpToTheCount() {
        let steps = decode(0x50, [100] + [UInt8](repeating: 20, count: 7)).filter { $0.kind == Kind.steps }
        XCTAssertEqual(steps.count, 7)
        XCTAssertEqual(steps.reduce(0) { $0 + $1.value }, 100, accuracy: 1e-9)
    }

    func testStillActivityHasZeroSteps() {
        XCTAssertEqual(decode(0x50, [0, 9]), [s("met", 60_000, 0.9), s("steps", 60_000, 0)])
        XCTAssertEqual(decode(0x50, [7]), [])
    }

    // MARK: Heart

    func testHRVWindowsAndMissingReadings() {
        XCTAssertEqual(decode(0x5d, [60, 40, 0, 45, 58, 0]), [
            s("hrv_hr", 600_000, 60), s("hrv_rmssd", 600_000, 40), s("hrv_rmssd", 300_000, 45), s("hrv_hr", 0, 58),
        ])
        XCTAssertEqual(decode(0x5d, [60, 40, 62]), [])
    }

    // Intervals 800, 1257, 805, 1002, 903 and 300. High bits: 100, 157, 100, 125, 112, 37. Bits 1-2: 0, 0, 2, 1
    // give byte 12 = 00001001; 3, 2 give byte 13 = 1110 and an amplitude scale of 5. Bit 0 sits in 0x50/0x51.
    private let sixBeats: [UInt8] = [100, 157, 100, 125, 112, 37, 0x50, 0x51, 0x51, 0x50, 0x51, 0x50, 0x09, 0xe5]

    func testSixBeats() {
        XCTAssertEqual(decode(0x60, sixBeats), [
            s("ibi", 4267, 800), s("ibi", 3010, 1257), s("ibi", 2205, 805), s("ibi", 1203, 1002), s("ibi", 300, 903),
            s("ibi", 0, 300),
        ])
        XCTAssertEqual(decode(0x60, Array(sixBeats.dropLast())), [])
        XCTAssertEqual(decode(0x60, sixBeats + [0]), [])
    }

    func testOddBeatTakesItsTimeAndEmptySlotTakesNone() {
        // 800, 800, 200 (too short), 800, then two empty slots.
        XCTAssertEqual(decode(0x60, [100, 100, 25, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
                       [s("ibi", 1800, 800), s("ibi", 1000, 800), s("ibi", 0, 800)])
    }

    func testGreenBeatsFromOpenOurasCapture() {
        let out = decode(0x80, fromHex("9d09940b9d0d9a099a09a62e946e")!)
        XCTAssertEqual(out.map(\.value), [1257, 1187, 1261, 1233, 1233, 1334, 1190])
        XCTAssertEqual(out.last?.t, t)
        XCTAssertEqual(out[5].t, t - 1190)
        XCTAssertEqual(out[0].t, t - (1187 + 1261 + 1233 + 1233 + 1334 + 1190))
        XCTAssertTrue(out.allSatisfy { $0.kind == "ibi_green" })
    }

    func testGreenBeatsOfOtherQualityOnlyTakeTime() {
        // 1000 good, 1000 quality 0, 1000 quality 3, 2047 good but too long, 1000 good, and a stray byte.
        XCTAssertEqual(decode(0x80, [125, 0x08, 125, 0x00, 125, 0x18, 255, 0x0f, 125, 0x08, 9]),
                       [s("ibi_green", 5047, 1000), s("ibi_green", 0, 1000)])
    }

    // MARK: Temperature, wear, battery, oxygen

    /// Little-endian hundredths of a degree.
    private func temperatures(_ hundredths: Int16...) -> [UInt8] {
        hundredths.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    func testSkinTemperatureIsTheMeanOfTheFirstTwoChannels() {
        XCTAssertEqual(decode(0x46, temperatures(3320, 3400, 2750)), [s("temp_skin", 0, 33.6)])
        // open_oura's capture: 33.56 and 30.52 come first.
        XCTAssertEqual(decode(0x46, fromHex("1c0dec0b8d0aa90e1f0dae0c9c0c")!), [s("temp_skin", 0, 32.04)])
    }

    func testSkinTemperatureLimits() {
        XCTAssertEqual(decode(0x46, temperatures(2000, 2000, 2000)).map(\.value), [20])
        XCTAssertEqual(decode(0x46, temperatures(4500, 4500, 2000)).map(\.value), [45])
        XCTAssertEqual(decode(0x46, temperatures(1999, 2000, 2000)), [])
        XCTAssertEqual(decode(0x46, temperatures(4501, 4500, 2000)), [])
        XCTAssertEqual(decode(0x46, temperatures(-500, -400, -600)), [])
        XCTAssertEqual(decode(0x46, temperatures(3300, 3300, 32767)), [])
        XCTAssertEqual(decode(0x46, temperatures(3300)), [])
        XCTAssertEqual(decode(0x46, temperatures(3300, 3300) + [1]), [])
    }

    func testWear() {
        XCTAssertEqual(decode(0x53, [1]), [s("worn", 0, 0)])
        XCTAssertEqual(decode(0x53, [3] + Array("on".utf8)), [s("worn", 0, 1)])
        XCTAssertEqual(decode(0x53, [8]), [])
        XCTAssertEqual(decode(0x53, []), [])
    }

    func testBatteryLine() {
        func line(_ text: String) -> [Double] { decode(0x43, Array(text.utf8)).map(\.value) }
        XCTAssertEqual(decode(0x43, Array("batt: 87".utf8)), [s("battery", 0, 87)])
        XCTAssertEqual(line("batt: 0"), [0])
        XCTAssertEqual(line("batt: 100\0\0\0"), [100])
        XCTAssertEqual(line("batt: 42\r\n"), [42])
        for other in ["batt: 101", "batt: ", "batt:87", "batt: 87%", "batt: 87 mV", "xbatt: 87", "batt: -5", "batt: +5",
                      "batt: 8\u{0}7", "batt: 0087", "batt", "", "\0\0", "git;abc"] {
            XCTAssertEqual(line(other), [], other)
        }
    }

    func testOxygenPerSecond() {
        // 101 and 49 are not reported but keep their second; the closing 0xff has none.
        XCTAssertEqual(decode(0x6f, [0, 97, 101, 49, 50, 100, 0xff]),
                       [s("spo2", 4000, 97), s("spo2", 1000, 50), s("spo2", 0, 100)])
        XCTAssertEqual(decode(0x6f, [0, 97, 96]), [s("spo2", 1000, 97), s("spo2", 0, 96)])
        XCTAssertEqual(decode(0x6f, [0, 0xff]), [])
        XCTAssertEqual(decode(0x6f, [97]), [])
    }

    // MARK: Sleep

    func testSleepWindow() {
        // open_oura's test body: 52 bpm, 14 breaths, 3 movements.
        XCTAssertEqual(decode(0x6a, [104, 0xfd, 16, 8, 112, 100, 3, 1, 0x00, 0x80]),
                       [s("breath", 0, 14), s("sleep_motion", 0, 3), s("sleep_hr", 0, 52)])
    }

    func testSleepWindowLimits() {
        func window(rate: UInt8, breath: UInt8, motion: UInt8 = 0, state: UInt8 = 0) -> [String] {
            decode(0x6a, [rate, 0, 0, 0, breath, 0, motion, state, 0, 0]).map(\.kind)
        }
        XCTAssertEqual(window(rate: 60, breath: 32), ["breath", "sleep_motion", "sleep_hr"])
        XCTAssertEqual(window(rate: 59, breath: 31), ["sleep_motion"])
        XCTAssertEqual(window(rate: 0, breath: 0), ["sleep_motion"])
        // The byte cannot reach 40 breaths: its highest value is 31.9.
        XCTAssertEqual(window(rate: 0, breath: 0xff), ["breath", "sleep_motion"])
        XCTAssertEqual(window(rate: 100, breath: 100, motion: 119, state: 2).count, 3)
        XCTAssertEqual(window(rate: 100, breath: 100, motion: 120), [])
        XCTAssertEqual(window(rate: 100, breath: 100, state: 3), [])
        XCTAssertEqual(window(rate: 100, breath: 100, state: 0xff), [])
        XCTAssertEqual(decode(0x6a, [UInt8](repeating: 0, count: 9)), [])
    }

    func testBedtime() {
        // open_oura's capture: 6,371,188 to 6,633,190. The event itself comes 100 s after the end.
        let body = fromHex("74376100e6366500")!
        XCTAssertEqual(decode(0x76, body, ticks: 6_634_190),
                       [Sample(kind: "bedtime", t: t - 26_300_200, value: Double(t - 100_000))])
        XCTAssertEqual(decode(0x76, body), [])
        XCTAssertEqual(decode(0x76, Array(body.dropLast()), ticks: 6_634_190), [])
    }

    func testBedtimeLength() {
        func night(_ start: UInt32, _ end: UInt32) -> Int { decode(0x76, le(start) + le(end), ticks: 1_000_000).count }
        XCTAssertEqual(night(1000, 1000), 0)
        XCTAssertEqual(night(1001, 1000), 0)
        XCTAssertEqual(night(1000, 1001), 1)
        XCTAssertEqual(night(1000, 1000 + 863_999), 1)
        XCTAssertEqual(night(1000, 1000 + 864_000), 0)
        XCTAssertEqual(night(0, .max), 0)
    }

    // MARK: Anything else

    func testUnknownTagGivesNothing() {
        XCTAssertEqual(decode(0x47, [1, 2, 3, 4, 5, 6]), [])
    }

    func testNoBytesCrashIt() {
        var random = SystemRandomNumberGenerator()
        for tag in UInt8.min...UInt8.max {
            for length in Array(0...32) + [251] {
                let bodies: [[UInt8]] = [[UInt8](repeating: 0, count: length), [UInt8](repeating: 0xff, count: length)]
                    + (0..<20).map { _ in (0..<length).map { _ in UInt8.random(in: 0...255, using: &random) } }
                for body in bodies {
                    for ticks in [nil, 0, Int64(UInt32.max)] {
                        let out = decode(tag, body, ticks: ticks)
                        XCTAssertTrue(out.allSatisfy { $0.value.isFinite }, "tag \(tag), body \(hex(body))")
                    }
                }
            }
        }
    }
}
