// Sleep: asleep or awake for every half minute in bed, the night's totals, and a 0-100 score.
// The ring gives a bedtime period (0x76) and, about every 30 s while it thinks you are resting,
// a record with how long the hand moved in that window (0x6a). Ring 4 does not stage sleep
// itself and Oura's staging model is not ours to use, so this is movement-based scoring, the way
// sleep studies score a wrist recorder: still means asleep, sustained movement means awake.
// Lying awake without moving therefore counts as sleep. Deep and REM are not estimated: a rule
// built from breathing and heart rate alone is unreliable without ground-truth staging,
// so Local Ring reports total sleep and movement-based awake periods instead.
import Foundation

public struct SleepNight: Codable, Equatable {
    public struct Segment: Codable, Equatable {
        public var start: Date
        public var minutes: Double
        public var asleep: Bool
        public init(start: Date, minutes: Double, asleep: Bool) { self.start = start; self.minutes = minutes; self.asleep = asleep }
    }

    public struct Contributor: Codable, Equatable {
        public var name: String
        public var score: Double
        public var detail: String
        public init(name: String, score: Double, detail: String) { self.name = name; self.score = score; self.detail = detail }
    }

    /// The ring's bedtime period.
    public var bedStart: Date
    public var bedEnd: Date
    /// First of ten unbroken minutes asleep, and the end of the last such stretch.
    public var asleepStart: Date
    public var asleepEnd: Date
    public var asleepMinutes: Double
    /// Awake between falling asleep and the final waking.
    public var awakeMinutes: Double
    /// From going to bed to falling asleep.
    public var latencyMinutes: Double
    /// Times awake between falling asleep and the final waking.
    public var wakeUps: Int
    /// Asleep and awake stretches from bedtime to getting up, for the night's bar.
    public var segments: [Segment]
    /// The ring was still in bed and still at the last sync: the night isn't over.
    public var ongoing: Bool
    public var score: Int?
    public var contributors: [Contributor]

    public var inBedMinutes: Double { bedEnd.timeIntervalSince(bedStart) / 60 }
    /// Share of the time in bed spent asleep, 0-1.
    public var efficiency: Double { inBedMinutes > 0 ? min(1, asleepMinutes / inBedMinutes) : 0 }
    /// Halfway between falling asleep and waking.
    public var midpoint: Date { asleepStart.addingTimeInterval(asleepEnd.timeIntervalSince(asleepStart) / 2) }

    /// Oura's bands.
    public var band: String? {
        guard let score else { return nil }
        switch score {
        case 85...: return "Optimal"
        case 70..<85: return "Good"
        case 60..<70: return "Fair"
        default: return "Pay attention"
        }
    }
}

public enum SleepScoring {
    /// One ~30 s window: when it ends and how many quarter-seconds the hand moved in it (0-119).
    public struct Epoch: Equatable {
        public var t: Int64
        public var motion: Double
        public init(t: Int64, motion: Double) { self.t = t; self.motion = motion }
    }

    // Movement that counts as awake: 5 s within one window, or 15 s within the surrounding five
    // minutes. Without a reference night to tune against, these thresholds give a
    // median 7.2 h asleep of 9.2 h in bed and 74 minutes awake after falling asleep.
    static let epochMotion = 20.0, windowMotion = 60.0
    /// A stretch of sleep shorter than this between two awake stretches counts as awake
    /// (Webster's rescoring rule for wrist recorders, in half minutes).
    static let islandEpochs = 6
    /// Ten unbroken minutes asleep mark falling asleep (the usual "persistent sleep" rule).
    static let onsetEpochs = 20

    /// Awake (true) or asleep for each epoch.
    public static func awake(_ epochs: [Epoch]) -> [Bool] {
        let n = epochs.count
        guard n > 0 else { return [] }
        var prefix = [0.0]
        for e in epochs { prefix.append(prefix.last! + e.motion) }
        var w = (0..<n).map { i -> Bool in
            let lo = max(0, i - 5), hi = min(n, i + 5)
            return epochs[i].motion >= epochMotion || prefix[hi] - prefix[lo] >= windowMotion
        }
        var i = 0
        while i < n {
            guard !w[i] else { i += 1; continue }
            var j = i
            while j < n, !w[j] { j += 1 }
            if i > 0, j < n, j - i < islandEpochs { for k in i..<j { w[k] = true } }
            i = j
        }
        return w
    }

    /// Score a night from the epochs inside the ring's bedtime period. nil when there are too few
    /// epochs or no ten unbroken minutes of sleep.
    public static func night(bedStart: Int64, bedEnd: Int64, epochs all: [Epoch], downloadedThrough: Int64? = nil,
                             calendar: Calendar = .current) -> SleepNight? {
        let epochs = all.filter { $0.t > bedStart && $0.t <= bedEnd + 30_000 }
        guard epochs.count >= 2 * onsetEpochs else { return nil }
        let w = awake(epochs)
        // Falling asleep: the first of `onsetEpochs` asleep in a row. Waking: the end of the last such run.
        var onset: Int?, last: Int?, run = 0
        for i in w.indices {
            run = w[i] ? 0 : run + 1
            if run >= onsetEpochs {
                if onset == nil { onset = i - onsetEpochs + 1 }
                last = i
            }
        }
        guard let onset, let last else { return nil }
        // Each epoch covers the time since the one before it; a gap in the records (ring off the
        // finger, or out of bed) counts as awake.
        func span(_ i: Int) -> (start: Int64, asleepMs: Int64, awakeMs: Int64) {
            let start = i == 0 ? max(bedStart, epochs[0].t - 30_000) : epochs[i - 1].t
            let length = epochs[i].t - start
            if length > 90_000 { return (start, w[i] ? 0 : 30_000, length - (w[i] ? 0 : 30_000)) }
            return (start, w[i] ? 0 : length, w[i] ? length : 0)
        }
        var asleep: Int64 = 0, awakeInside: Int64 = 0, wakeUps = 0
        var segments: [SleepNight.Segment] = []
        func add(_ start: Int64, _ ms: Int64, _ isAsleep: Bool) {
            guard ms > 0 else { return }
            if let l = segments.last, l.asleep == isAsleep {
                segments[segments.count - 1].minutes += Double(ms) / 60_000
            } else {
                segments.append(.init(start: Date(timeIntervalSince1970: Double(start) / 1000), minutes: Double(ms) / 60_000, asleep: isAsleep))
            }
        }
        add(bedStart, max(0, span(0).start - bedStart), false)
        for i in epochs.indices {
            let s = span(i)
            // A gap's awake part comes first: the ring was off before this epoch.
            add(s.start, s.awakeMs, false)
            add(s.start + s.awakeMs, s.asleepMs, true)
            if i >= onset && i <= last {
                asleep += s.asleepMs
                // A gap just before falling asleep is still before sleep: it counted as awake time
                // inside the night (with no wake-up) and moved the start of sleep back to the gap.
                if i > onset { awakeInside += s.awakeMs }
                // Awake after being asleep. A gap in the records (the ring off the finger) is awake
                // time, so it is a wake-up too: such a night read "awake 20 m in 0 wake-ups".
                if (w[i] || s.awakeMs > 0) && i > onset && !w[i - 1] { wakeUps += 1 }
            }
            // Dozing before the first or after the last ten-minute stretch is shown but not counted.
        }
        add(epochs.last!.t, max(0, bedEnd - epochs.last!.t), false)
        let first = span(onset), startMs = first.start + first.awakeMs, endMs = epochs[last].t
        // Still asleep at the last sync: the record ends where the download did and the last ten
        // minutes were still. (The final record ends when you got up, some time before the sync.)
        var ongoing = false
        if let through = downloadedThrough, through - bedEnd < 180_000 {
            ongoing = last >= epochs.count - 2
        }
        var night = SleepNight(bedStart: Date(timeIntervalSince1970: Double(bedStart) / 1000),
                               bedEnd: Date(timeIntervalSince1970: Double(bedEnd) / 1000),
                               asleepStart: Date(timeIntervalSince1970: Double(startMs) / 1000),
                               asleepEnd: Date(timeIntervalSince1970: Double(endMs) / 1000),
                               asleepMinutes: Double(asleep) / 60_000, awakeMinutes: Double(awakeInside) / 60_000,
                               latencyMinutes: Double(max(0, startMs - bedStart)) / 60_000, wakeUps: wakeUps,
                               segments: segments, ongoing: ongoing, score: nil, contributors: [])
        if !ongoing { (night.score, night.contributors) = score(night, calendar: calendar) }
        return night
    }

    // MARK: Score

    /// Oura's sleep score is a weighted mean of seven contributors: total sleep 35, restfulness
    /// 15, efficiency, REM, deep, latency and timing 10 each (recovered by open_oura from a year
    /// of exports, R² 0.999). Without stages, the five we can measure keep their weights.
    static let weights: [(String, Double)] = [
        ("Total sleep", 35), ("Restfulness", 15), ("Efficiency", 10), ("Time to fall asleep", 10), ("Timing", 10),
    ]

    /// The curves are ours, anchored on what Oura publishes: 7 to 9 hours is the target, 85%
    /// efficiency or more is good, 15 to 20 minutes to fall asleep is ideal and under 5 can mean
    /// overtired, and a midpoint between midnight and 3 am scores best. Two fixed points come
    /// from open_oura's worked example (7 h 51 m scores 83, 91% efficiency scores 96).
    static func score(_ n: SleepNight, calendar: Calendar) -> (Int, [SleepNight.Contributor]) {
        let hours = n.asleepMinutes / 60
        let total = curve(hours, [(3, 0), (5, 25), (6, 50), (7, 70), (7.85, 83), (9, 100)])
        let period = n.asleepMinutes + n.awakeMinutes
        let awakeShare = period > 0 ? n.awakeMinutes / period : 0
        let restful = curve(awakeShare, [(0.03, 100), (0.08, 90), (0.15, 70), (0.25, 45), (0.40, 10)])
        let eff = curve(n.efficiency * 100, [(60, 0), (70, 30), (75, 50), (85, 80), (91, 96), (95, 100)])
        let latency = curve(n.latencyMinutes, [(0, 75), (5, 95), (10, 100), (20, 100), (30, 85), (45, 65), (60, 45), (90, 20)])
        let c = calendar.dateComponents([.hour, .minute], from: n.midpoint)
        var mid = Double(c.hour ?? 3) + Double(c.minute ?? 0) / 60
        if mid >= 15 { mid -= 24 } // evenings count as before midnight
        // Best from 1:30 to 3:30, either side of Oura's "midnight to 3 am".
        let off = mid < 1.5 ? 1.5 - mid : mid > 3.5 ? mid - 3.5 : 0
        let timing = curve(off, [(0, 100), (1, 85), (2, 60), (4, 20)])
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.dateFormat = "h:mm a"
        let parts: [SleepNight.Contributor] = [
            .init(name: "Total sleep", score: total, detail: duration(n.asleepMinutes) + " asleep"),
            .init(name: "Restfulness", score: restful,
                  detail: "awake \(duration(n.awakeMinutes)) in \(n.wakeUps) wake-up\(n.wakeUps == 1 ? "" : "s")"),
            .init(name: "Efficiency", score: eff, detail: "\(Int((n.efficiency * 100).rounded()))% of \(duration(n.inBedMinutes)) in bed"),
            .init(name: "Time to fall asleep", score: latency, detail: "\(Int(n.latencyMinutes.rounded())) min"),
            .init(name: "Timing", score: timing, detail: "midpoint \(f.string(from: n.midpoint))"),
        ]
        var sum = 0.0, weight = 0.0
        for (p, w) in zip(parts, weights) { sum += p.score * w.1; weight += w.1 }
        return (Int((sum / weight).rounded()), parts)
    }

    /// Straight lines between the points; flat beyond the ends.
    static func curve(_ x: Double, _ pts: [(Double, Double)]) -> Double {
        guard let first = pts.first, let last = pts.last else { return 0 }
        if x <= first.0 { return first.1 }
        if x >= last.0 { return last.1 }
        for (a, b) in zip(pts, pts.dropFirst()) where x <= b.0 {
            return a.1 + (b.1 - a.1) * (x - a.0) / (b.0 - a.0)
        }
        return last.1
    }

    public static func duration(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return m >= 60 ? "\(m / 60) h \(m % 60) m" : "\(m) m"
    }
}

/// Reads a night's sleep from the store.
public struct SleepBuilder {
    let store: Store
    let calendar: Calendar

    public init(store: Store, calendar: Calendar = .current) { self.store = store; self.calendar = calendar }

    /// The main sleep ending on the morning of `morning` (its bedtime period ends between 18:00
    /// the evening before and 15:00), or nil without a bedtime record or movement records.
    public func night(morning: Date, downloadedThrough: Date? = nil) throws -> SleepNight? {
        let from = calendar.date(byAdding: .hour, value: -6, to: morning)!
        let to = calendar.date(byAdding: .hour, value: 15, to: morning)!
        let records = try store.samples(Kind.bedtime, from: from.addingTimeInterval(-12 * 3600), to: to)
        guard let bed = ReadinessBuilder.mainBedtime(records, endingFrom: ReadinessBuilder.ms(from), to: ReadinessBuilder.ms(to)) else { return nil }
        let epochs = try store.samples(Kind.sleepMotion, from: Date(timeIntervalSince1970: Double(bed.0) / 1000),
                                       to: Date(timeIntervalSince1970: Double(bed.1) / 1000 + 60))
            .map { SleepScoring.Epoch(t: $0.t, motion: $0.value) }
        return SleepScoring.night(bedStart: bed.0, bedEnd: bed.1, epochs: epochs,
                                  downloadedThrough: downloadedThrough.map(ReadinessBuilder.ms), calendar: calendar)
    }

    /// Mean overnight RMSSD over the 5-minute windows with the hand still (1 s of movement or
    /// less), falling back to every window when fewer than six are still. Movement stretches the
    /// ring's beat intervals: windows with 15 s or more of movement typically read a
    /// median 49 ms against 29 ms when still, and the plain mean ran about a quarter high.
    public static func stillRMSSD(windows: [Sample], motion: [Sample]) -> (value: Double, still: Bool)? {
        let all = windows.map(\.value).filter { $0 > 0 }
        guard !all.isEmpty else { return nil }
        let times = motion.map(\.t)
        var prefix = [0.0]
        for m in motion { prefix.append(prefix.last! + m.value) }
        func index(_ t: Int64) -> Int { // first motion sample after t
            var lo = 0, hi = times.count
            while lo < hi { let mid = (lo + hi) / 2; if times[mid] <= t { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        var still: [Double] = []
        for wdw in windows where wdw.value > 0 {
            let a = index(wdw.t - 300_000), b = index(wdw.t)
            if b - a >= 8, prefix[b] - prefix[a] <= 4 { still.append(wdw.value) }
        }
        if still.count >= 6 { return (still.reduce(0, +) / Double(still.count), true) }
        return (all.reduce(0, +) / Double(all.count), false)
    }
}
