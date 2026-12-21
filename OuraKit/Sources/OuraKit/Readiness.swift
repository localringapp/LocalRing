// Readiness: how recovered you are this morning, 0-100, judged against your own nights. Modelled
// on Oura's published contributors (Oura publishes no weights or formulas); each formula, its
// source; weights and baseline rules are documented inline below.
import Foundation

/// One night's numbers. Any of them may be missing.
public struct NightStats: Equatable {
    /// Start of the day the night ends in.
    public var morning: Date
    /// ln of the night's mean RMSSD (ms).
    public var lnRMSSD: Double?
    /// Lowest 30-minute average heart rate (bpm).
    public var lowestHR: Double?
    /// Mean skin temperature over the night, lowest and highest 5% trimmed (°C).
    public var temp: Double?
    /// Hours from the heart-rate low to the end of the night (Oura's recovery index).
    public var recoveryHours: Double?
    /// Hours asleep and the night's sleep score, when the ring's movement records are in.
    public var sleepHours: Double?
    public var sleepScore: Int?
    /// Minutes of the night covered by heart data.
    public var minutes: Double
    /// The whole night is downloaded. A sync that runs out of time leaves the rest for the next,
    /// and a night cut off mid-way would put the low point and waking in the wrong place.
    public var complete: Bool

    public init(morning: Date, lnRMSSD: Double? = nil, lowestHR: Double? = nil, temp: Double? = nil,
                recoveryHours: Double? = nil, sleepHours: Double? = nil, sleepScore: Int? = nil,
                minutes: Double = 0, complete: Bool = true) {
        self.morning = morning; self.lnRMSSD = lnRMSSD; self.lowestHR = lowestHR; self.temp = temp
        self.recoveryHours = recoveryHours; self.sleepHours = sleepHours; self.sleepScore = sleepScore
        self.minutes = minutes; self.complete = complete
    }

    /// Counts toward the baseline: at least 30 minutes of heart data with a resting low.
    public var isValid: Bool { minutes >= 30 && lowestHR != nil }
}

public struct Readiness: Codable, Equatable {
    public struct Contributor: Codable, Equatable {
        public var name: String
        public var score: Double
        public var detail: String
        public init(name: String, score: Double, detail: String) { self.name = name; self.score = score; self.detail = detail }
    }

    public static let minNights = 5, fullNights = 14
    public static let waitingNote = "waiting for the rest of last night from the ring"

    /// nil until there are `minNights` nights, or when last night has no data.
    public var score: Int?
    /// Valid nights so far, last night included.
    public var nights: Int
    public var contributors: [Contributor]
    /// Why there is no score, or that it is still settling, in plain words.
    public var note: String?
    /// Your usual numbers, for "against your usual" lines on the cards (optional so older
    /// snapshots decode).
    public var usual: Usual?

    public struct Usual: Codable, Equatable {
        /// Typical overnight HRV (ms) and lowest heart rate (bpm) over the earlier nights.
        public var hrv: Double?
        public var restingHR: Double?
        /// Last night's skin temperature against the 30 nights before it (°C).
        public var tempDeviation: Double?
        /// Average hours asleep over the last two weeks.
        public var sleepHours: Double?
        public init(hrv: Double? = nil, restingHR: Double? = nil, tempDeviation: Double? = nil, sleepHours: Double? = nil) {
            self.hrv = hrv; self.restingHR = restingHR; self.tempDeviation = tempDeviation; self.sleepHours = sleepHours
        }
    }

    public init(score: Int?, nights: Int, contributors: [Contributor], note: String?, usual: Usual? = nil) {
        self.score = score; self.nights = nights; self.contributors = contributors; self.note = note; self.usual = usual
    }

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

public enum ReadinessScore {
    /// Oura's own weights, recovered by open_oura from a year of exported scores (a weighted
    /// mean reproduces Oura's readiness at R² 0.97; docs/algorithms/score-weights.md there).
    /// Until 2026-11-12 these were our guesses (HRV 0.30, resting HR 0.25, temperature 0.15,
    /// the rest 0.10 each) with no sleep in them, and the score sat at 90 to 94 every morning.
    static let weights: [String: Double] = [
        "Resting heart rate": 0.17, "Previous night": 0.15, "HRV balance": 0.15, "Body temperature": 0.13,
        "Sleep balance": 0.12, "Previous day activity": 0.10, "Recovery index": 0.10, "Activity balance": 0.07,
    ]

    /// Score last night (the last of `nights`, oldest first) against the nights before it.
    /// `activeMinutes` is minutes at 3 MET or more per worn day, oldest first. `yesterdayWorn`
    /// says whether its last entry is yesterday: days the ring was off are left out of the list,
    /// so without it an older day would be shown and scored as "previous day".
    /// `fahrenheit` picks the unit of the temperature line (the ring measures in °C).
    public static func score(nights: [NightStats], activeMinutes: [Double], yesterdayWorn: Bool = true,
                             fahrenheit: Bool = Locale.current.measurementSystem == .us) -> Readiness {
        let valid = nights.filter(\.isValid)
        guard let tonight = nights.last, tonight.isValid else {
            return Readiness(score: nil, nights: valid.count, contributors: [],
                             note: valid.isEmpty ? "needs a night of wear" : "no heart data from last night yet")
        }
        let n = valid.count
        guard n >= Readiness.minNights else {
            return Readiness(score: nil, nights: n, contributors: [],
                             note: "learning your baseline: \(n) of \(Readiness.minNights) nights")
        }
        guard tonight.complete else {
            return Readiness(score: nil, nights: n, contributors: [], note: Readiness.waitingNote)
        }
        let base = Array(valid.dropLast().suffix(60))
        var parts: [Readiness.Contributor] = []
        var usual = Readiness.Usual()

        // Previous night: last night's sleep score, as Oura uses it.
        if let sleep = tonight.sleepScore, let h = tonight.sleepHours {
            parts.append(.init(name: "Previous night", score: Double(sleep),
                               detail: "sleep score \(sleep), \(SleepScoring.duration(h * 60)) asleep"))
        }
        // Sleep balance: the last two weeks of sleep against the 7 to 9 hours Oura recommends
        // (8 scores 100). Nights without sleep data are left out, not counted as zero.
        let slept = valid.suffix(14).compactMap(\.sleepHours)
        if slept.count >= 3 {
            let avg = mean(slept)
            usual.sleepHours = avg
            parts.append(.init(name: "Sleep balance",
                               score: SleepScoring.curve(avg, [(5, 20), (6, 50), (7, 80), (7.5, 92), (8, 100)]),
                               detail: "\(SleepScoring.duration(avg * 60)) a night over \(slept.count) nights"))
        }

        // HRV balance: the last two weeks (last night counts 3x, the two before it 1.5x, so a sharp
        // drop shows the next morning) against the long-term mean, in SDs. Above usual is never penalised.
        let lnBase = base.compactMap(\.lnRMSSD)
        let recentNights = Array(valid.suffix(14))
        var wSum = 0.0, wTotal = 0.0
        for (i, night) in recentNights.enumerated() {
            guard let v = night.lnRMSSD else { continue }
            let w = i == recentNights.count - 1 ? 3 : i >= recentNights.count - 3 ? 1.5 : 1
            wSum += w * v; wTotal += w
        }
        if lnBase.count >= 4, tonight.lnRMSSD != nil, wTotal > 0 {
            let recent = wSum / wTotal, m = mean(lnBase), z = (recent - m) / max(sd(lnBase), 0.10)
            usual.hrv = exp(m)
            parts.append(.init(name: "HRV balance", score: clamp(100 - 60 * max(0, -0.5 - z)),
                               detail: "\(Int(exp(recent).rounded())) ms lately, usually \(Int(exp(m).rounded()))"))
        }

        // Resting heart rate: last night's low against your usual low. A little above usual costs
        // a lot; far below usual (rare, can mean overreaching) costs a little.
        let hrBase = base.compactMap(\.lowestHR)
        if hrBase.count >= 4, let hr = tonight.lowestHR {
            let m = mean(hrBase), d = hr - m
            usual.restingHR = m
            let s: Double = d > 5 ? 40 - 8 * (d - 5) : d > 1 ? 100 - 15 * (d - 1) : d < -10 ? 100 - 6 * (-10 - d) : 100
            parts.append(.init(name: "Resting heart rate", score: clamp(s),
                               detail: "\(Int(hr.rounded())) bpm, usually \(Int(m.rounded()))"))
        }

        // Body temperature: distance from your usual night temperature; it can only lower the score.
        let tBase = base.suffix(30).compactMap(\.temp)
        if tBase.count >= 4, let t = tonight.temp {
            let dev = t - mean(tBase), a = abs(dev)
            usual.tempDeviation = dev
            let s: Double = a <= 0.3 ? 100 : a <= 0.6 ? 100 - (a - 0.3) / 0.3 * 50 : 50 - (a - 0.6) / 0.4 * 50
            parts.append(.init(name: "Body temperature", score: clamp(s), detail: temperatureDetail(dev, fahrenheit: fahrenheit)))
        }

        // Recovery index: 6 hours or more between the heart-rate low and waking is ideal.
        if let h = tonight.recoveryHours {
            parts.append(.init(name: "Recovery index", score: clamp(min(h / 6, 1) * 100),
                               detail: String(format: "low point %.1f h before waking", h)))
        }

        // Activity: yesterday, and the last two weeks, against your usual. Both too little and
        // much more than usual lower it. A yesterday without the ring has no "previous day".
        if yesterdayWorn, activeMinutes.count >= 5, let yesterday = activeMinutes.last {
            let usual = median(Array(activeMinutes.dropLast().suffix(60)))
            if usual > 0 {
                parts.append(.init(name: "Previous day activity", score: activityShape(yesterday / usual),
                                   detail: "\(Int(yesterday)) active min, usually \(Int(usual.rounded()))"))
            }
        }
        if activeMinutes.count >= 7 {
            let long = mean(Array(activeMinutes.suffix(60))), short = mean(Array(activeMinutes.suffix(14)))
            if long > 0 {
                parts.append(.init(name: "Activity balance", score: activityShape(short / long),
                                   detail: "\(Int(short.rounded())) active min a day lately, usually \(Int(long.rounded()))"))
            }
        }

        // Weighted mean over the contributors we have. A badly off HRV, resting HR or temperature
        // caps the day at "Good", whatever the rest says.
        var total = 0.0, weight = 0.0
        for p in parts { let w = weights[p.name] ?? 0; total += w * p.score; weight += w }
        guard weight > 0 else {
            return Readiness(score: nil, nights: n, contributors: parts, note: "not enough data from last night", usual: usual)
        }
        var raw = total / weight
        if parts.contains(where: { ["HRV balance", "Resting heart rate", "Body temperature"].contains($0.name) && $0.score < 40 }) {
            raw = min(raw, 84)
        }
        // Until two weeks of nights, pull the score toward 70 in proportion to the nights missing.
        let shown = 70 + (raw - 70) * min(1, Double(n) / Double(Readiness.fullNights))
        // Shown in the order of their weight.
        parts.sort { (weights[$0.name] ?? 0) > (weights[$1.name] ?? 0) }
        return Readiness(score: Int(shown.rounded()), nights: n, contributors: parts,
                         note: n < Readiness.fullNights ? "still learning: \(n) of \(Readiness.fullNights) nights" : nil,
                         usual: usual)
    }

    /// "+0.4 °C from usual", or the same difference in °F (a difference, so no 32 is added).
    /// Rounded before the sign is chosen: a hair under usual reads "0.0", not "-0.0".
    static func temperatureDetail(_ celsius: Double, fahrenheit: Bool) -> String {
        let d = ((fahrenheit ? celsius * 9 / 5 : celsius) * 10).rounded() / 10, unit = fahrenheit ? "°F" : "°C"
        return d == 0 ? "0.0 \(unit) from usual" : String(format: "%+.1f %@ from usual", d, unit)
    }

    /// 100 for half to one and a half times usual; lower either side.
    static func activityShape(_ r: Double) -> Double {
        if r > 1.5 { return clamp(100 - 40 * (r - 1.5), min: 40) }
        if r >= 0.5 { return 100 }
        if r >= 0.25 { return 70 + (r - 0.25) / 0.25 * 30 }
        return 40 + max(r, 0) / 0.25 * 30
    }

    static func clamp(_ v: Double, min lo: Double = 0) -> Double { Swift.min(100, Swift.max(lo, v)) }
    static func mean(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.reduce(0, +) / Double(v.count) }
    static func sd(_ v: [Double]) -> Double {
        guard v.count > 1 else { return 0 }
        let m = mean(v)
        return (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count - 1)).squareRoot()
    }
    static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.isEmpty ? 0 : SummaryBuilder.quantile(s, 0.5)
    }
}

/// Reads nights and activity from the store. Finished nights are cached: only the last two are
/// read again, since a later sync can still add to them.
public final class ReadinessBuilder {
    let store: Store
    let calendar: Calendar
    private var cache: [Date: NightStats] = [:]
    /// Minutes at 3 MET or more for finished days (nil: the ring was on under 6 hours), the same
    /// way: two months of activity records were read again at every refresh, on the main thread.
    private var activeCache: [Date: Double?] = [:]

    public init(store: Store, calendar: Calendar = .current) { self.store = store; self.calendar = calendar }

    public func readiness(for date: Date, days: Int = 61) throws -> Readiness {
        let today = calendar.startOfDay(for: date)
        let through = try store.downloaded()?.through
        var nights: [NightStats] = [], active: [Double] = []
        for back in stride(from: days - 1, through: 0, by: -1) {
            let day = calendar.date(byAdding: .day, value: -back, to: today)!
            if back >= 2, let cached = cache[day] { nights.append(cached); continue }
            let night = try nightStats(morning: day, downloadedThrough: through)
            if back >= 2 { cache[day] = night }
            nights.append(night)
        }
        var yesterdayWorn = false
        for back in stride(from: days, through: 1, by: -1) {
            let start = calendar.date(byAdding: .day, value: -back, to: today)!
            let minutes: Double?
            if back >= 2, let cached = activeCache[start] {
                minutes = cached
            } else {
                let met = try store.samples(Kind.met, from: start, to: calendar.date(byAdding: .day, value: 1, to: start)!)
                // Only days the ring was worn for at least 6 hours.
                minutes = met.count >= 360 ? Double(met.filter { $0.value >= 3 }.count) : nil
                if back >= 2 { activeCache[start] = minutes }
            }
            if let minutes { active.append(minutes) }
            if back == 1 { yesterdayWorn = minutes != nil }
        }
        return ReadinessScore.score(nights: nights, activeMinutes: active, yesterdayWorn: yesterdayWorn)
    }

    /// The night ending on the morning of `morning`, looked for between 18:00 the evening before
    /// and noon. The night is the ring's own bedtime record (0x76) when it has one; else the span
    /// of its HRV records (0x5d, sent during sleep), else the longest still stretch of three hours.
    /// Heart rate and HRV come from those HRV records inside the night, else from beats.
    /// `downloadedThrough` (the ring time the history is downloaded to) decides `complete`.
    public func nightStats(morning: Date, downloadedThrough: Date? = nil) throws -> NightStats {
        let from = calendar.date(byAdding: .hour, value: -6, to: morning)!
        let to = calendar.date(byAdding: .hour, value: 15, to: morning)!
        var out = NightStats(morning: morning)
        let sleep = try SleepBuilder(store: store, calendar: calendar).night(morning: morning, downloadedThrough: downloadedThrough)
        if let sleep, !sleep.ongoing {
            out.sleepHours = sleep.asleepMinutes / 60
            out.sleepScore = sleep.score
        }
        var bed = Self.mainBedtime(try store.samples(Kind.bedtime, from: from.addingTimeInterval(-12 * 3600), to: to),
                                   endingFrom: Self.ms(from), to: Self.ms(to))

        // 5-minute windows (each ends at its time) of heart rate and RMSSD.
        var windows: [(t: Int64, hr: Double, rmssd: Double?)] = []
        var ringHR = try store.samples(Kind.hrvHR, from: from, to: to)
        // The ring's sleep records running on over an hour past the bedtime's end: a record written
        // part way through the night (by a sync while asleep), not the night. Fall back to the records.
        if let b = bed, let last = ringHR.last, last.t - b.1 > 3_600_000 { bed = nil }
        if let bed { ringHR = ringHR.filter { $0.t > bed.0 && $0.t <= bed.1 + 300_000 } }
        var span: (Int64, Int64)?
        if ringHR.count >= 6 {
            let rm = Dictionary(try store.samples(Kind.hrvRMSSD, from: from, to: to).map { ($0.t, $0.value) },
                                uniquingKeysWith: { a, _ in a })
            windows = ringHR.map { ($0.t, $0.value, rm[$0.t]) }
            span = bed ?? (ringHR.first!.t - 300_000, ringHR.last!.t)
        } else if let rest = try bed ?? Self.longestRest(store.samples(Kind.met, from: from, to: to)) {
            span = rest
            let s = Date(timeIntervalSince1970: TimeInterval(rest.0) / 1000)
            let e = Date(timeIntervalSince1970: TimeInterval(rest.1) / 1000)
            let beats = (try store.samples(Kind.ibiGreen, from: s, to: e) + store.samples(Kind.ibiGB, from: s, to: e))
                .sorted { $0.t < $1.t }
            windows = Self.fiveMinuteWindows(beats)
        }
        guard let span, windows.count >= 6 else { return out }
        out.minutes = Double(windows.count * 5)
        // Over once the ring's bedtime record is in: it writes it at the first sync after waking.
        // Without it, the download must run an hour past the night's last heart record.
        if bed == nil, let through = downloadedThrough { out.complete = Self.ms(through) - span.1 >= 3_600_000 }
        // A sync while asleep makes the ring write a bedtime record that ends at the sync (seen
        // every night once background syncs ran, Nov 10 to 12): the night isn't over.
        if sleep?.ongoing == true { out.complete = false }

        // HRV from the windows with the hand still: movement stretches the ring's beat intervals.
        let rm = windows.compactMap { w in w.rmssd.map { Sample(kind: Kind.hrvRMSSD, t: w.t, value: $0) } }
        if rm.filter({ $0.value > 0 }).count >= 3 {
            let motion = try store.samples(Kind.sleepMotion, from: Date(timeIntervalSince1970: TimeInterval(span.0) / 1000 - 300),
                                           to: Date(timeIntervalSince1970: TimeInterval(span.1) / 1000 + 1))
            if let r = SleepBuilder.stillRMSSD(windows: rm, motion: motion) { out.lnRMSSD = log(r.value) }
        }

        // Lowest 30-minute average: six neighbouring windows spanning at most 40 minutes.
        var low: (hr: Double, t: Int64)?
        for i in 0...(windows.count - 6) where windows[i + 5].t - windows[i].t <= 40 * 60_000 {
            let avg = windows[i..<(i + 6)].reduce(0) { $0 + $1.hr } / 6
            if low == nil || avg < low!.hr { low = (avg, windows[i + 2].t) }
        }
        if let low {
            out.lowestHR = low.hr
            out.recoveryHours = Double(max(0, span.1 - low.t)) / 3_600_000
        }

        let temps = try store.samples(Kind.skinTemp, from: Date(timeIntervalSince1970: TimeInterval(span.0) / 1000),
                                      to: Date(timeIntervalSince1970: TimeInterval(span.1) / 1000)).map(\.value).sorted()
        if temps.count >= 10 {
            let cut = temps.count / 20
            let kept = temps[cut..<(temps.count - cut)]
            out.temp = kept.reduce(0, +) / Double(kept.count)
        }
        return out
    }

    /// The main bedtime among the ring's records (t = start, value = end, Unix ms) ending in
    /// [`from`, `to`]: records less than 30 minutes apart joined (a night split by a sync while
    /// asleep stays one night), then the longest.
    static func mainBedtime(_ records: [Sample], endingFrom from: Int64, to: Int64) -> (Int64, Int64)? {
        var joined: [(Int64, Int64)] = []
        for r in records.sorted(by: { $0.t < $1.t }) where Int64(r.value) > r.t {
            if let last = joined.last, r.t - last.1 < 30 * 60_000 {
                joined[joined.count - 1].1 = max(last.1, Int64(r.value))
            } else {
                joined.append((r.t, Int64(r.value)))
            }
        }
        return joined.filter { $0.1 >= from && $0.1 <= to }.max { $0.1 - $0.0 < $1.1 - $1.0 }
    }

    static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    /// The longest stretch of minutes at 1.5 MET or less, allowing breaks of up to 5 minutes
    /// (turning over), if it lasts at least three hours. A stand-in for sleep until sleep is decoded.
    static func longestRest(_ met: [Sample]) -> (Int64, Int64)? {
        var best: (Int64, Int64)?, start: Int64?, lastRest: Int64?
        func close() {
            if let s = start, let e = lastRest, e - s >= 3 * 3_600_000, best == nil || e - s > best!.1 - best!.0 {
                best = (s, e + 60_000)
            }
            start = nil; lastRest = nil
        }
        for m in met {
            if let l = lastRest, m.t - l > 6 * 60_000 { close() }
            if m.value <= 1.5 {
                if start == nil { start = m.t }
                lastRest = m.t
            }
        }
        close()
        return best
    }

    /// Group beats into 5-minute windows; each with 20+ beats gives a heart rate (median beat)
    /// and an RMSSD when it has enough clean neighbouring pairs.
    static func fiveMinuteWindows(_ beats: [Sample]) -> [(t: Int64, hr: Double, rmssd: Double?)] {
        var groups: [Int64: [Sample]] = [:]
        for b in beats { groups[b.t / 300_000, default: []].append(b) }
        return groups.keys.sorted().compactMap { k in
            let g = groups[k]!
            guard g.count >= 20 else { return nil }
            let r = HRV.compute(g.map { LiveBeat(ibi: Int($0.value), validity: 1) }, minPairs: 15)
            guard let hr = r.heartRate else { return nil }
            return ((k + 1) * 300_000, hr, r.rmssd)
        }
    }
}
