// Trying a ring connection again by itself. Bluetooth links fail now and then for reasons that
// are gone a second later (the ring busy advertising, a request still being withdrawn, a dropped
// link), so a sync the user asked for gets a few attempts before it reports an error. Some
// failures won't fix themselves (the ring refused the key, Bluetooth is off or not allowed, the
// ring forgot this phone's pairing, the phone's storage is full) and are reported straight away.
import CoreBluetooth
import Foundation

public enum Retry {
    /// Whether trying again straight away could help.
    public static func worthRetrying(_ error: Error) -> Bool {
        if let cb = error as? CBError, cb.code == .peerRemovedPairingInformation { return false }
        let text = error.localizedDescription.lowercased()
        let final = ["auth refused", "bluetooth permission is off", "bluetooth is unavailable", "bluetooth to power on",
                     "ring refused the key", "peer removed pairing", "ring key is not 16 bytes",
                     "connection cancelled", "database or disk is full"]
        return !final.contains { text.contains($0) }
    }

    /// Run `body` (given the attempt number, from 1) until it succeeds, it fails in a way that
    /// won't fix itself, `attempts` are used up, or less than `minimumLeft` seconds remain before
    /// `deadline`. Waits `pause` seconds between attempts. Rethrows the last error.
    public static func run<T>(attempts: Int, deadline: Date, minimumLeft: TimeInterval = 15, pause: TimeInterval = 2,
                              log: (String) -> Void, _ body: (Int) throws -> T) throws -> T {
        var attempt = 1
        while true {
            do { return try body(attempt) } catch {
                let left = deadline.timeIntervalSinceNow - pause
                guard attempt < attempts, worthRetrying(error), left >= minimumLeft else {
                    if attempt > 1 { log("Gave up after \(attempt) attempts.") }
                    throw error
                }
                log("Attempt \(attempt) failed (\(error.localizedDescription)); trying again.")
                if pause > 0 { Thread.sleep(forTimeInterval: pause) }
                attempt += 1
            }
        }
    }
}

/// What to do with a ring that has just connected by itself.
public enum Nearby: Equatable, Sendable {
    case sync, hold, letGo

    /// The ring hangs up after 59 to 60 s on a link nobody signs in on (8 of 8 on record, Bluetooth
    /// error 7) and connects again at once, all day long. So a link that is kept is synced on right away,
    /// however recent the last sync was; those stay up much longer.
    /// - Parameters:
    ///   - wanted: a sync is due whatever the time (the app is on screen, or the last try missed the ring).
    ///   - kept: the link stays open between syncs.
    ///   - sinceSync: seconds since the last sync started, however it ended.
    ///   - gap: the least time between syncs on links that aren't kept.
    public static func next(wanted: Bool, kept: Bool, sinceSync: TimeInterval, gap: TimeInterval) -> Nearby {
        if wanted || sinceSync >= gap { return .sync }
        guard kept else { return .letGo }
        // Not straight after the last try: one that keeps failing would run in a loop. The ring's own minute
        // is the pause then.
        return sinceSync >= 30 ? .sync : .hold
    }
}
