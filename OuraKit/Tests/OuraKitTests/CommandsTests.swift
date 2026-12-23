import XCTest
@testable import OuraKit

final class CommandsTests: XCTestCase {
    func testRequestsMatchKnownBytes() {
        // Expected values: open_oura's protocol tests and its Ring 3 cheat sheet.
        XCTAssertEqual(hex(Req.firmware), "0803000000")
        XCTAssertEqual(hex(Req.battery), "0c00")
        XCTAssertEqual(hex(Req.serial), "1803080010")
        XCTAssertEqual(hex(Req.hardware), "1803180010")
        XCTAssertEqual(hex(Req.authNonce), "2f012b")
        XCTAssertEqual(hex(Req.streamFast), "160102")
        XCTAssertEqual(hex(Req.streamNormal), "160100")
        XCTAssertEqual(hex(Req.flush), "280100")
        XCTAssertEqual(hex(Req.featureStatus(Feature.daytimeHR)), "2f022002")
        XCTAssertEqual(hex(Req.setFeatureMode(Feature.daytimeHR, Feature.live)), "2f03220203")
    }

    func testKeyAndAuthenticationCarrySixteenBytes() {
        let bytes = [UInt8](0..<16)
        XCTAssertEqual(hex(Req.setAuthKey(bytes)), "2410000102030405060708090a0b0c0d0e0f")
        XCTAssertEqual(hex(Req.authenticate(bytes)), "2f112d000102030405060708090a0b0c0d0e0f")
    }

    func testClockHoldsSecondsAndSignedZone() {
        XCTAssertEqual(hex(Req.setClock(unixSeconds: 1_700_000_000, zoneHalfHours: 2)), "120900f153650000000002")
        XCTAssertEqual(hex(Req.setClock(unixSeconds: 1_700_000_000, zoneHalfHours: -6)), "120900f1536500000000fa")
    }

    func testFetchHistory() {
        XCTAssertEqual(hex(Req.fetchHistory(from: 0, max: 8)), "10090000000008ffffffff")
        XCTAssertEqual(hex(Req.fetchHistory(from: 0x0102_0304)), "100904030201ffffffffff")
    }

    func testFeatureNumbers() {
        XCTAssertEqual([Feature.daytimeHR, Feature.exerciseHR, Feature.spo2, Feature.restingHR, Feature.steps,
                        Feature.ppgSampler], [2, 3, 4, 8, 11, 13])
        XCTAssertEqual([Feature.automatic, Feature.requested, Feature.live], [1, 2, 3])
    }
}
