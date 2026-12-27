// When the ring wasn't running, and what that does to the dates of its events.
//
// The ring stamps events with a count of tenths of a second. The count is kept through a restart, but it stands
// still while the ring is off. An event is dated by counting back from the sync that fetched it, so everything
// written before such a stop came out too late by as long as the ring was off, which can be a day.
//
// Two things show a stop. Between two syncs the count falls behind the real time. And as it starts, the ring
// writes its own calendar clock (0x42) one tick before its restart record (0x41). On our ring that clock ran on
// through hours with an empty battery and was right to 1.3 s at all eight restarts that had one, so it says
// when the ring came back, also with several restarts between two syncs.
import Foundation

/// Why the ring started: the first four bytes of 0x41. The bits are those of the ring's chip (Infineon PSoC 6,
/// `cy_syslib.h`), and fit our ring: 0 after an empty battery, the watchdog each time it had hung for 10 s,
/// and a restart by its software at a factory reset.
public struct RestartCause: Equatable, Sendable {
    public let code: UInt32

    init(code: UInt32) { self.code = code }
    init?(_ body: [UInt8]) {
        guard body.count >= 4 else { return nil }
        code = le32(body, 0)
    }

    public var text: String {
        let hex = "0x" + String(code, radix: 16)
        if code == 0 { return "power came back (\(hex))" }
        if code & 0x40000 != 0 { return "woke from being switched off (\(hex))" }
        if code & 0x1 != 0 { return "it hung and its watchdog restarted it (\(hex))" }
        if code & 0x6 != 0 { return "a fault in its software (\(hex))" }
        if code & 0x10 != 0 { return "its software restarted it (\(hex))" }
        return "reason \(hex)"
    }
}

/// A stretch in which the ring wasn't running, so nothing was recorded.
public struct RingStop: Equatable, Sendable {
    /// The last moment its count reached. It may have run a little longer: what it hadn't saved is lost.
    public let from: Date
    public let to: Date
    /// Nil if the restart record is damaged.
    public let cause: RestartCause?
    /// The last battery level the ring noted before it stopped.
    public var batteryBefore: Int?

    public init(from: Date, to: Date, cause: RestartCause?, batteryBefore: Int? = nil) {
        self.from = from; self.to = to; self.cause = cause; self.batteryBefore = batteryBefore
    }

    public var duration: TimeInterval { to.timeIntervalSince(from) }

    /// "26 h 15 min", "4 min".
    static func text(_ duration: TimeInterval) -> String {
        let minutes = Int((duration / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Dates the events of every sync, with the stops taken into account.
struct RingClock {
    /// `readTo`: how far this sync read the history (ring ticks); nil if it was cut off.
    struct Sync { let id: Int64, serial: String, unix: Int64, ticks: Int64, readTo: Int64? }
    /// `ownUnix`: the ring's own calendar clock at that moment. It has none until a phone has set it.
    struct Restart { let syncID: Int64, ticks: Int64, ownUnix: Int64?, cause: RestartCause? }

    /// Shorter differences are the two clocks drifting (up to 12 s between syncs on our ring, and 0.01% over
    /// days) or a watchdog restart (10 s), and matter to no reading.
    private static let shortest: Int64 = 60_000
    private static let drift = 0.0002
    /// After losing power the count can come back a little below the last one seen. Further back, it is a new
    /// count (a factory reset), which says nothing about the old one.
    private static let newCount: Int64 = 36_000
    /// A sync that read everything ends within seconds of its own start.
    private static let unread: Int64 = 1_200

    private struct Correction { let before: Int64, lost: Int64 }
    /// By sync id; only the syncs that have any.
    private var corrections: [Int64: [Correction]] = [:]
    private struct Place: Hashable { let sync: Int64, ticks: Int64 }
    private var restartedAfter: [Place: RingStop] = [:]
    /// Oldest first.
    private(set) var stops: [RingStop] = []

    /// `syncs` ordered by ring and then by time.
    init(syncs: [Sync], restarts: [Restart]) {
        guard syncs.count > 1 else { return }
        // Syncs that share one unbroken count, and how far the history has been read by then or later.
        var run = [Int](repeating: 0, count: syncs.count)
        for i in 1..<syncs.count {
            let same = syncs[i].serial == syncs[i - 1].serial && syncs[i].ticks >= syncs[i - 1].ticks - Self.newCount
            run[i] = same ? run[i - 1] : run[i - 1] + 1
        }
        var read = syncs.map { $0.readTo ?? .min }
        for i in (0..<syncs.count - 1).reversed() where run[i] == run[i + 1] { read[i] = max(read[i], read[i + 1]) }
        let place = Dictionary(syncs.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })

        for i in 1..<syncs.count where run[i] == run[i - 1] {
            let last = syncs[i - 1], next = syncs[i]
            let real = (next.unix - last.unix) * 1000
            let missing = real - (next.ticks - last.ticks) * 100
            let shortest = max(Self.shortest, Int64(Double(real) * Self.drift))
            guard missing >= shortest else { continue }

            let between = restarts.filter { r in
                guard let fetched = place[r.syncID], fetched >= i, run[fetched] == run[i],
                      r.ticks <= next.ticks, r.ticks >= last.ticks - Self.newCount else { return false }
                return r.ownUnix.map { ($0 >= last.unix - 60) && ($0 <= next.unix + 60) } ?? true
            }.sorted { $0.ticks < $1.ticks }

            // From one known moment to the next: how far the count fell behind is how long the ring was off.
            var found: [(restart: Restart, lost: Int64, back: Int64)] = []
            var known = (ticks: last.ticks, ms: last.unix * 1000)
            for r in between {
                guard let own = r.ownUnix.map({ $0 * 1000 }) else { continue }
                let lost = own - known.ms - (r.ticks - known.ticks) * 100
                if lost >= shortest { found.append((r, lost, own)) }
                known = (r.ticks, own)
            }
            var rest = missing - found.reduce(0) { $0 + $1.lost }
            if rest >= shortest, read[i] < next.ticks - Self.unread {
                // The restart hasn't been read yet, and the ring sends its history in order: all there is of it
                // was written before the stop.
                correct(from: i, syncs, run, Correction(before: next.ticks, lost: rest))
                rest = 0
            }
            if rest >= shortest, let r = between.last {
                // No calendar clock to go by. The last restart is the likeliest: the ring is put on its charger,
                // starts, and is synced.
                let earlier = found.last?.restart.ticks == r.ticks ? found.removeLast().lost : 0
                found.append((r, rest + earlier, next.unix * 1000 - (next.ticks - r.ticks) * 100))
            }
            // Without a restart it was the phone's clock that was changed: nothing to correct.
            for (r, lost, back) in found {
                correct(from: i, syncs, run, Correction(before: r.ticks, lost: lost))
                let stop = RingStop(from: Self.date(back - lost), to: Self.date(back), cause: r.cause)
                stops.append(stop)
                restartedAfter[Place(sync: r.syncID, ticks: r.ticks)] = stop
            }
        }
        stops.sort { $0.to < $1.to }
    }

    private mutating func correct(from first: Int, _ syncs: [Sync], _ run: [Int], _ c: Correction) {
        for i in first..<syncs.count {
            guard run[i] == run[first] else { break }
            corrections[syncs[i].id, default: []].append(c)
        }
    }

    /// The time of a ring timestamp in Unix ms, for an event fetched by `sync`, which began at `unix` with the
    /// ring's count at `anchor`.
    func ms(_ ticks: Int64, sync: Int64, unix: Int64, anchor: Int64) -> Int64 {
        let t = eventTime(ringTicks: ticks, anchorUnix: unix, anchorTicks: anchor)
        guard let known = corrections[sync] else { return t }
        return known.reduce(t) { ticks < $1.before ? $0 - $1.lost : $0 }
    }

    /// The stop that the restart recorded at `ticks` ended.
    func stop(before ticks: Int64, sync: Int64) -> RingStop? { restartedAfter[Place(sync: sync, ticks: ticks)] }

    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) }
}
