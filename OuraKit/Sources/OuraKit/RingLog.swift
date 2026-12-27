// What the ring itself wrote down about its connections, for finding out why one goes quiet. The ring logs
// every link: when it began, what kind of address the other side had, and when and why it ended. So it can show
// that another device had it, which the phone can't see. It also logs why it restarted and how its battery was,
// which tells a ring that lost power from one whose software crashed. Read from events already saved, nothing is
// asked for. No health readings, keys, serial numbers or Bluetooth addresses are taken over.
import Foundation

public struct RingLogEntry: Equatable, Sendable {
    public let date: Date
    public let text: String

    /// Nil for anything that isn't about the connection, the charger, a restart or being worn.
    ///
    /// The link records (0x5b) were worked out on one Ring 4: 1,273 of 1,289 syncs have a 03 record within
    /// the 30 s before them, each 03 is followed by an 02, and its reasons are Bluetooth's own codes. A Mac
    /// showed up with address type 0 and an iPhone with type 2.
    static func text(tag: UInt8, body: [UInt8]) -> String? {
        switch tag {
        case 0x41: return RestartCause(body).map { "Restarted: \($0.text)" } ?? "Restarted"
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
            let note = ascii(body[...])
            if tag == 0x43, let start = start(note) { return start }
            // Its own Bluetooth notes, except the ones it writes at every link.
            guard note.hasPrefix("ble"), note.count <= 20, !note.hasPrefix("ble_lfclk"),
                  !["blestda;0", "blestda;1"].contains(note),
                  note.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ";_-".contains($0)) }) else { return nil }
            return "Bluetooth note \(note)"
        default: return nil
        }
    }

    /// Two of the lines the ring writes as it starts. `bc 0x66` counts its starts, so a gap shows starts whose
    /// notes were lost. `ini%;30;3312`, only after the battery gauge lost power: the charge the gauge starts at
    /// and the battery's voltage. Our ring gave 3312 mV after an empty battery and 4055 mV at 86%.
    private static func start(_ note: String) -> String? {
        if note.hasPrefix("bc 0x"), let count = UInt32(note.dropFirst(5), radix: 16) { return "Start number \(count)" }
        let parts = note.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "ini%", let percent = Int(parts[1]), let millivolts = Int(parts[2]),
              (0...100).contains(percent), (0...9999).contains(millivolts) else { return nil }
        return "Battery gauge started again at \(percent)%, \(millivolts) mV"
    }

    /// The battery level, if that is what the ring noted.
    static func battery(tag: UInt8, body: [UInt8]) -> Int? {
        guard tag == 0x43, let level = decodeEvent(tag: tag, body: body, t: 0).first, level.kind == Kind.battery else { return nil }
        return Int(level.value)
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
