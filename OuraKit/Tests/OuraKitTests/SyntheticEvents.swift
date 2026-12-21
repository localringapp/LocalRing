// Generated protocol examples for unit tests. No recordings or device IDs.
@testable import OuraKit

enum SyntheticEvents {
    // Independent sensor channels in hundredths of a degree, plus padding.
    static let degrees = 31.0
    static let temperature = Array(le(3000).prefix(2)) + Array(le(3200).prefix(2)) + [0, 0]
    static let activity: [UInt8] = [22, 10, 20, 30, 40]
    static let night: [UInt8] = [120, 0, 0, 0, 112, 0, 1, 0, 0, 0]

    static func intervals(_ values: [Int], status: UInt8 = 1) -> [UInt8] {
        values.flatMap { [UInt8($0 >> 3), (status << 3) | UInt8($0 & 7)] }
    }

    static let burst = intervals([800, 802, 798, 800, 800, 797, 803, 800])
}
