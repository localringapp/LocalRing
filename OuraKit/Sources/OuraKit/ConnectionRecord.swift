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
        /// iOS started the app for the ring, not its owner.
        case wokenByRing
        case opened, leftScreen, backgroundCheck, ending
        /// The number is the `SyncStep` that failed. Noted for each try; `syncFailed` only for the last one.
        case failedAt
        /// Bluetooth's own reason for a failed try. The number is its error code.
        case bluetoothError
        /// Heard only when listening for anything at all: the ring is there but doesn't name its service.
        case heardWithoutService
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
        case .wokenByRing: return "iOS started the app for the ring"
        case .opened: return "App opened"
        case .leftScreen: return "App left the screen"
        case .backgroundCheck: return "iOS gave the app time in the background"
        case .ending: return "App closed"
        case .failedAt: return "This try stopped at: \(number.flatMap(SyncStep.init(place:)).map { "\($0)" } ?? "unknown")"
        case .bluetoothError: return "Bluetooth’s reason: \(code)"
        case .heardWithoutService: return "Heard the ring without its service (\(n) dBm)"
        }
    }

    static let attOffset = 1000

    /// The error came from Bluetooth itself, not from this app.
    public static func isBluetooth(_ error: Error) -> Bool { (error as NSError).domain.hasPrefix("CB") }

    /// Bluetooth's own code. Codes of the attribute protocol overlap with the others, so they are moved up.
    public static func code(_ error: Error?) -> Int? {
        guard let error = error as NSError? else { return nil }
        return error.domain == "CBATTErrorDomain" ? attOffset + error.code : error.code
    }
}

/// Where in a sync a try stopped. Worked out from our own error texts, so no text itself is kept.
/// Add new steps at the end: saved records store their position.
public enum SyncStep: CaseIterable, Equatable, Sendable {
    case bluetooth, finding, connecting, services, notifications, writing
    case ringDetails, signIn, clock, features, history, storage, other

    /// `stage`: where the caller was, for an error that doesn't say (Bluetooth's own).
    public init(_ reason: String, during stage: SyncStep) {
        let m = reason.lowercased()
        func has(_ terms: String...) -> Bool { terms.contains { m.contains($0) } }
        if has("bluetooth to power on", "bluetooth permission", "bluetooth is unavailable") { self = .bluetooth }
        else if has("to advertise", "no ring found") { self = .finding }
        else if has("waiting for the connection", "the connection:", "connect failed") { self = .connecting }
        else if has("service discovery", "no oura service", "characteristics missing") { self = .services }
        else if has("notifications to turn on") { self = .notifications }
        else if has("the write to finish") { self = .writing }
        else if has("firmware:", "serial:", "serial number", "hardware:", "battery:") { self = .ringDetails }
        else if has("auth nonce", "authenticate:", "auth refused", "no auth reply") { self = .signIn }
        else if has("clock") { self = .clock }
        else if has("status ", "enable ", "restore ") && has("the ring disconnected") { self = .features }
        else if has("history") { self = .history }
        else if has("storage", "database", "sqlite", "disk is full") { self = .storage }
        else { self = stage }
    }

    public var place: Int { Self.allCases.firstIndex(of: self)! }
    public init?(place: Int) {
        guard Self.allCases.indices.contains(place) else { return nil }
        self = Self.allCases[place]
    }
}

public struct ConnectionRecord: Codable, Equatable, Sendable {
    public static let limit = 500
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

    /// For sharing: `heading` lines, when the ring wasn't running, then the notes, newest first, then what the
    /// ring noted itself.
    public func report(heading: [String], stops: [RingStop] = [], ring: [RingLogEntry] = [],
                       timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "MMM d HH:mm:ss"
        let lines = notes.reversed().map { n in
            "\(f.string(from: n.first))  \(n.text)" + (n.count > 1 ? " (\(n.count) times, last \(f.string(from: n.last)))" : "")
        }
        let own = ring.isEmpty ? [] : ["", "The ring’s own log, up to the last sync"]
            + ring.reversed().map { "\(f.string(from: $0.date))  \($0.text)" }
        let off = stops.isEmpty ? [] : ["", "The ring wasn’t running"] + stops.suffix(20).reversed().map { stop in
            "\(f.string(from: stop.from)) to \(f.string(from: stop.to)), \(RingStop.text(stop.duration)). "
                + "Battery before: \(stop.batteryBefore.map { "\($0)%" } ?? "unknown"). "
                + "Restart: \(stop.cause?.text ?? "unknown")"
        }
        return (heading + off + [""] + (lines.isEmpty ? ["Nothing recorded yet."] : lines) + own).joined(separator: "\n")
    }
}
