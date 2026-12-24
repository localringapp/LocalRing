// A short history of how the connection to the ring went, for finding out why it fails on someone
// else's phone. It is a fixed list of events with a number at most: no free text, readings, keys,
// serial numbers or Bluetooth ids can get in. Kept in the store's local state, so erasing the
// app's data removes it, and it leaves the phone only if its owner shares it.
import Foundation

public struct ConnectionNote: Codable, Equatable, Identifiable, Sendable {
    public enum Event: String, Codable, CaseIterable, Sendable {
        case appStarted, bluetoothOn, bluetoothOff
        case looking, lookingInBackground
        /// Heard while a connection was being waited for. The number is the signal in dBm.
        case ringHeard
        case otherRingHeard
        /// The wait ran out: the ring was never heard, or it was heard and still didn't connect.
        case notHeard, heardButNoConnection, noConnection
        /// The number is how many seconds it took.
        case connected
        case connectedOnItsOwn
        /// The number is Bluetooth's error code.
        case connectFailed, requestFailed, dropped
        case closedByApp
        /// The number is the delay in minutes.
        case requestLeft
        case delayRefused, tooManyRequests, backgroundStopped
        /// The number is the ring's battery percentage.
        case synced
        /// The number is the `RingIssue`'s place in its list.
        case syncFailed
        case stayConnectedOn, stayConnectedOff
    }

    public let event: Event
    public let number: Int?
    public let first: Date
    public var last: Date
    public var count = 1
    public var id: String { "\(event.rawValue) \(first.timeIntervalSince1970)" }

    public var text: String {
        let n = number.map(String.init) ?? "?"
        let code = number.map { $0 >= Self.attOffset ? "ATT error \($0 - Self.attOffset)" : "error \($0)" } ?? "no error given"
        switch event {
        case .appStarted: return "App started (build \(n))"
        case .bluetoothOn: return "Bluetooth is on"
        case .bluetoothOff: return "Bluetooth is not available"
        case .looking: return "Looking for the ring"
        case .lookingInBackground: return "Looking for the ring in the background"
        case .ringHeard: return "Heard the ring (\(n) dBm)"
        case .otherRingHeard: return "Heard a ring this iPhone doesn’t recognize"
        case .notHeard: return "No connection: the ring was never heard"
        case .heardButNoConnection: return "No connection, although the ring was heard"
        case .noConnection: return "No connection in time"
        case .connected: return "Connected after \(n) s"
        case .connectedOnItsOwn: return "The ring connected on its own"
        case .connectFailed: return "Connecting failed (\(code))"
        case .requestFailed: return "The waiting request failed (\(code))"
        case .dropped: return "The connection dropped (\(code))"
        case .closedByApp: return "Local Ring closed the connection"
        case .requestLeft: return number == 0 ? "Waiting for the ring" : "Waiting for the ring, starting in \(n) min"
        case .delayRefused: return "iOS refused a delayed request"
        case .tooManyRequests: return "Too many requests, stopped until the next sync"
        case .backgroundStopped: return "Background syncs stopped until the app is opened"
        case .synced: return "Synced (ring battery \(n)%)"
        case .syncFailed: return "Sync failed: \(number.flatMap(RingIssue.init(place:)).map { "\($0)" } ?? "unknown")"
        case .stayConnectedOn: return "Stay connected turned on"
        case .stayConnectedOff: return "Stay connected turned off"
        }
    }

    static let attOffset = 1000

    /// Bluetooth's own code. Codes of the attribute protocol overlap with the others, so they are moved up.
    static func code(_ error: Error?) -> Int? {
        guard let error = error as NSError? else { return nil }
        return error.domain == "CBATTErrorDomain" ? attOffset + error.code : error.code
    }
}

public struct ConnectionRecord: Codable, Equatable, Sendable {
    public static let limit = 300
    /// Oldest first.
    public private(set) var notes: [ConnectionNote] = []

    public init() {}

    /// Someone had the app open and the ring still couldn't be reached, at least twice on record. Such a
    /// ring is better kept connected than found again each time. (Failures in the background say little:
    /// the ring may simply be in another room.)
    public var hardToReach: Bool {
        var asked = false, misses = 0
        for note in notes {
            switch note.event {
            case .looking: asked = true
            case .lookingInBackground: asked = false
            case .syncFailed where asked && note.number == RingIssue.notFound.place: misses += note.count
            default: break
            }
        }
        return misses >= 2
    }

    /// The same thing happening again in a row is counted, not listed again.
    public mutating func add(_ event: ConnectionNote.Event, _ number: Int? = nil, at date: Date = Date()) {
        if let last = notes.last, last.event == event, last.number == number {
            notes[notes.count - 1].last = date
            notes[notes.count - 1].count += 1
            return
        }
        notes.append(ConnectionNote(event: event, number: number, first: date, last: date))
        if notes.count > Self.limit { notes.removeFirst(notes.count - Self.limit) }
    }

    /// For sharing: `heading` lines, then the notes, newest first.
    public func report(heading: [String], timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "MMM d HH:mm:ss"
        let lines = notes.reversed().map { n in
            "\(f.string(from: n.first))  \(n.text)" + (n.count > 1 ? " (\(n.count) times, last \(f.string(from: n.last)))" : "")
        }
        return (heading + [""] + (lines.isEmpty ? ["Nothing recorded yet."] : lines)).joined(separator: "\n")
    }
}
