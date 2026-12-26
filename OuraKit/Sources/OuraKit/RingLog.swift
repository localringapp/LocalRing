// What the ring itself wrote down about its connections, for finding out why one goes quiet. The ring logs
// every link: when it began, what kind of address the other side had, and when and why it ended. So it can show
// that another device had it, which the phone can't see. Read from events already saved, nothing is asked for.
// No readings, keys, serial numbers or Bluetooth addresses are taken over.
import Foundation

public struct RingLogEntry: Equatable, Sendable {
    public let date: Date
    public let text: String

    /// Nil for anything that isn't about the connection, the charger or being worn.
    ///
    /// The link records (0x5b) were worked out on one Ring 4: 1,273 of 1,289 syncs have a 03 record within
    /// the 30 s before them, each 03 is followed by an 02, and its reasons are Bluetooth's own codes. A Mac
    /// showed up with address type 0 and an iPhone with type 2.
    static func text(tag: UInt8, body: [UInt8]) -> String? {
        switch tag {
        case 0x41: return "Restarted"
        case 0x5b where body.count >= 8 && body[0] == 3: return "Connected to a device (address type \(body[1]))"
        case 0x5b where body.count >= 7 && body[0] == 2: return "Connection ended: \(reason(body[6]))"
        case 0x45:
            switch ascii(body.dropFirst()) {
            case "chg. detected": return "On the charger"
            case "chg. stopped": return "Charging stopped"
            default: return nil
            }
        case 0x53 where body.first == 1: return "Taken off"
        case 0x53 where body.first == 3: return "Put on"
        case 0x43, 0x61:
            // Its own Bluetooth notes, except the ones it writes at every link.
            let note = ascii(body[...])
            guard note.hasPrefix("ble"), note.count <= 20, !note.hasPrefix("ble_lfclk"),
                  !["blestda;0", "blestda;1"].contains(note),
                  note.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ";_-".contains($0)) }) else { return nil }
            return "Bluetooth note \(note)"
        default: return nil
        }
    }

    /// Bluetooth's reasons for the end of a link, seen from the ring.
    private static func reason(_ code: UInt8) -> String {
        let hex = String(format: "0x%02x", code)
        switch code {
        case 0x08: return "signal lost (\(hex))"
        case 0x13: return "the other device ended it (\(hex))"
        case 0x14: return "the other device was low on resources (\(hex))"
        case 0x15: return "the other device was turning off (\(hex))"
        case 0x16: return "the ring ended it (\(hex))"
        default: return "reason \(hex)"
        }
    }

    private static func ascii(_ bytes: ArraySlice<UInt8>) -> String {
        // 0x61 may put a marker byte before its text.
        String(decoding: bytes.filter { (0x20..<0x7f).contains($0) }, as: UTF8.self)
    }
}
