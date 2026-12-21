// Generated live frames test the packet layout and validity flags.
import XCTest
@testable import OuraKit

final class MeasureTests: XCTestCase {
    func testLiveFrameFieldsAndInvalidFrames() {
        func frame(_ interval: Int, quality: UInt8, feature: UInt8 = Feature.daytimeHR) -> [UInt8] {
            let low = UInt8(truncatingIfNeeded: interval)
            let high = (quality << 4) | UInt8(interval >> 8)
            return Packet.encode(0x2f, [0x28, feature, 0, 0, 0, 0, low, high])
        }
        func beat(_ bytes: [UInt8]) -> LiveBeat? {
            Packet.parseMany(bytes).compactMap(liveBeat).first
        }
        for (interval, quality) in [(800, UInt8(1)), (1503, 0), (999, 3), (1301, 15)] {
            XCTAssertEqual(beat(frame(interval, quality: quality)), LiveBeat(ibi: interval, validity: Int(quality)))
        }
        XCTAssertNil(beat(frame(800, quality: 1, feature: Feature.steps)))
        XCTAssertNil(beat(Packet.encode(0x2f, [0x28, Feature.daytimeHR])))
        XCTAssertFalse(LiveBeat(ibi: 1000, validity: 0).isClean)
    }

    func testHRVNeedsEnoughCleanPairs() {
        let few = (0..<10).map { LiveBeat(ibi: 800 + ($0 % 2) * 40, validity: 1) }
        let r = HRV.compute(few)
        XCTAssertNil(r.rmssd)
        XCTAssertEqual(r.pairs, 9)
        XCTAssertEqual(r.heartRate!, 60000.0 / 840, accuracy: 0.01)
    }

    func testHRVSkipsDirtyBeatsAndArtifacts() {
        // Alternating 800/840 ms: every successive difference is 40 ms, so RMSSD = 40.
        var beats = (0..<40).map { LiveBeat(ibi: 800 + ($0 % 2) * 40, validity: 1) }
        beats.insert(LiveBeat(ibi: 400, validity: 2), at: 20)   // invalid: breaks two pairs
        beats.insert(LiveBeat(ibi: 1300, validity: 1), at: 30)  // clean but a >20% jump: dropped
        let r = HRV.compute(beats)
        XCTAssertEqual(r.rmssd!, 40, accuracy: 0.001)
        XCTAssertEqual(r.totalBeats, 42)
        XCTAssertEqual(r.cleanBeats, 41)
        XCTAssertEqual(r.pairs, 37)
    }

    func testHRVWindowUsesOnlyTheLatestPairs() {
        // 40 beats differing by 40 ms, then 31 differing by 20 ms: a 30-pair window sees only the calm stretch.
        let beats = (0..<40).map { LiveBeat(ibi: 800 + ($0 % 2) * 40, validity: 1) }
            + (0..<31).map { LiveBeat(ibi: 900 + ($0 % 2) * 20, validity: 1) }
        let r = HRV.compute(beats, window: 30)
        XCTAssertEqual(r.rmssd!, 20, accuracy: 0.001)
        XCTAssertEqual(r.pairs, 30)
        // A rough early figure from fewer pairs, when asked for.
        XCTAssertEqual(HRV.compute(Array(beats.prefix(11)), window: 30, minPairs: 10).rmssd!, 40, accuracy: 0.001)
    }
}
