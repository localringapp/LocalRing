// The numbers typed into "You" (Ring tab): held to what a person can be before they are kept.
import XCTest
@testable import OuraKit

final class ProfileTests: XCTestCase {
    func testWeightAndHeight() {
        XCTAssertEqual(BodyProfile.plausibleWeight(kg: 81.6), 81.6)
        XCTAssertEqual(BodyProfile.plausibleWeight(kg: 5000), 400, "a slip of the thumb is held to the top of the range")
        XCTAssertEqual(BodyProfile.plausibleWeight(kg: 1), 20)
        XCTAssertEqual(BodyProfile.plausibleHeight(cm: 180), 180)
        XCTAssertEqual(BodyProfile.plausibleHeight(cm: 3), 90)
        XCTAssertEqual(BodyProfile.plausibleHeight(cm: 1000), 250)
    }

    func testNothingZeroOrNotANumberClearsTheField() {
        for v: Double? in [nil, 0, -70, .nan, .infinity] {
            XCTAssertNil(BodyProfile.plausibleWeight(kg: v))
            XCTAssertNil(BodyProfile.plausibleHeight(cm: v))
            XCTAssertNil(BodyProfile.plausibleAge(v))
        }
    }

    func testAge() {
        XCTAssertEqual(BodyProfile.plausibleAge(41.7), 41)
        XCTAssertEqual(BodyProfile.plausibleAge(2), 5)
        // A number too big for an Int used to stop the app the moment the field was left.
        XCTAssertEqual(BodyProfile.plausibleAge(1e30), 120)
    }
}
