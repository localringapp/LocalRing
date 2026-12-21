// Daily summary: the numbers the app and the widget show. Every metric says how far to trust
// it, so nothing unverified is shown as fact and a missing value is never shown as 0.
import Foundation

public enum MetricStatus: String, Codable {
    /// Activity and summary decoding for stored ring events.
    case confirmed
    /// A value exists but the decoding is not yet checked against a known reference.
    case unconfirmed
    /// No value yet: waiting on data (a night of wear) or input (body stats).
    case pending
}

public struct Metric: Codable, Equatable {
    public var value: Double?
    public var status: MetricStatus
    public var asOf: Date?
    /// Why it is pending or unconfirmed, in plain words.
    public var note: String?

    public init(value: Double?, status: MetricStatus, asOf: Date? = nil, note: String? = nil) {
        self.value = value; self.status = status; self.asOf = asOf; self.note = note
    }
    public static func pending(_ note: String) -> Metric { Metric(value: nil, status: .pending, note: note) }
}

public struct BodyProfile: Codable, Equatable {
    public enum Sex: String, Codable, CaseIterable { case male, female }
    public var weightKg: Double?
    public var heightCm: Double?
    public var age: Int?
    public var sex: Sex?
    public init(weightKg: Double? = nil, heightCm: Double? = nil, age: Int? = nil, sex: Sex? = nil) {
        self.weightKg = weightKg; self.heightCm = heightCm; self.age = age; self.sex = sex
    }

    // What a person typed, made safe to keep: nothing, zero, a negative or a non-number clears the
    // field; anything else is held to a range a person can have, so a slip of the thumb can't turn
    // calories and distance into nonsense (and a huge number can't crash the age field).
    public static func plausibleWeight(kg: Double?) -> Double? { plausible(kg, 20...400) }
    public static func plausibleHeight(cm: Double?) -> Double? { plausible(cm, 90...250) }
    public static func plausibleAge(_ years: Double?) -> Int? { plausible(years, 5...120).map { Int($0) } }

    private static func plausible(_ v: Double?, _ range: ClosedRange<Double>) -> Double? {
        guard let v, v.isFinite, v > 0 else { return nil }
        return min(max(v, range.lowerBound), range.upperBound)
    }
}

/// When the ring says you went to bed and got up.
public struct BedPeriod: Codable, Equatable {
    public var start: Date
    public var end: Date
    public init(start: Date, end: Date) { self.start = start; self.end = end }
}

public struct DaySummary: Codable, Equatable {
    public var day: Date
    public var steps: Metric
    public var activeCalories: Metric
    /// Active plus resting calories so far today. This and the next three are optional so older
    /// snapshots still decode.
    public var totalCalories: Metric?
    /// Resting calories so far today, from weight, height, age and sex.
    public var restingCalories: Metric?
    /// Metres, from steps and height.
    public var distance: Metric?
    /// Minutes at 3 MET or more (a brisk walk or harder).
    public var activeMinutes: Metric?
    /// Median of the most recent daytime heart-rate burst.
    public var heartRate: Metric
    public var heartRateLow: Metric
    public var heartRateHigh: Metric
    /// Today's seated resting heart rate when there is one, else the night's (`note` says which).
    public var restingHR: Metric
    /// The night's resting heart rate; optional so snapshots written before it still decode.
    public var restingHRNight: Metric?
    public var hrv: Metric
    /// Minutes asleep last night (`sleep`), or minutes in bed when the ring sent a bedtime record
    /// but no movement records. `note` says which.
    public var sleepMinutes: Metric
    /// Last night asleep and awake, with its score; optional so older snapshots decode.
    public var sleep: SleepNight?
    /// Last night's bedtime record; optional so older snapshots decode.
    public var bedtime: BedPeriod?
    /// Median breaths per minute while in bed last night; optional so older snapshots decode.
    public var breathRate: Metric?
    public var spo2: Metric
    public var skinTemp: Metric
    public var battery: Metric
    /// This morning's readiness; set by the app from `ReadinessBuilder` (optional so older snapshots decode).
    public var readiness: Readiness?
    /// Steps left out (riding, driving), Watch shares, rides and workouts (optional so older snapshots decode).
    public var activity: ActivityExtras?

    public static func empty(_ day: Date) -> DaySummary {
        let p = Metric.pending("no data yet")
        return DaySummary(day: day, steps: p, activeCalories: p, heartRate: p, heartRateLow: p, heartRateHigh: p,
                          restingHR: p, restingHRNight: nil, hrv: p, sleepMinutes: p, sleep: nil, bedtime: nil, breathRate: nil, spo2: p, skinTemp: p, battery: p,
                          readiness: nil)
    }
}

public struct SummaryBuilder {
    let store: Store
    let calendar: Calendar

    public init(store: Store, calendar: Calendar = .current) { self.store = store; self.calendar = calendar }

    /// Summary for the local calendar day containing `date`. Night metrics (HRV, resting HR,
    /// SpO2) use the night ending that morning: 18:00 the evening before until noon.
    public func summary(for date: Date, profile: BodyProfile = BodyProfile(), calibration: Calibration? = nil,
                        now: Date = Date()) throws -> DaySummary {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        let nightStart = calendar.date(byAdding: .hour, value: -6, to: start)!
        let nightEnd = calendar.date(byAdding: .hour, value: 12, to: start)!
        var s = DaySummary.empty(start)

        // Steps and active calories, minute by minute: the ring's (steps from Gadgetbridge's byte 0
        // of each activity record; calories from MET minutes, (MET - 1) x 3.5 x kg / 200 per minute),
        // minus riding and driving minutes, the Watch's own numbers wherever it was worn, and the
        // iPhone's steps where neither was.
        let act = try ActivityBuilder(store: store).day(from: start, to: end, profile: profile, calibration: calibration, now: now)
        let asOf = act.minutes.last.map { Date(timeIntervalSince1970: TimeInterval($0.t) / 1000 + 60) }
        // Without ring minutes the numbers are Apple's own, so the ring's calibration doesn't matter.
        let apple = !act.minutes.contains { $0.source == .ring }
        let watchKcal = !act.minutes.contains { $0.energySource == .ring }
        let eligible = calibration.flatMap { start >= ($0.ringSince ?? .distantPast) ? $0.forWeight(profile.weightKg) : nil }
        let appleSources = [act.stepsFromWatch > 0 ? "Apple Watch" : nil,
                            act.stepsFromPhone >= 1 ? "iPhone" : nil].compactMap { $0 }
        let appleNote = appleSources.isEmpty ? "from Apple Health" : "from your " + ActivityExtras.words(appleSources)
        let notCalibrated = "ring estimate • optional Watch calibration takes several days of shared wear"
        if !act.minutes.contains(where: \.hasSteps) {
            s.steps = .pending("no activity records yet")
        } else if eligible?.stepsPass == true || apple {
            s.steps = Metric(value: act.steps, status: .confirmed, asOf: asOf,
                             note: apple ? appleNote : "calibrated against your Apple Watch")
        } else {
            s.steps = Metric(value: act.steps, status: .unconfirmed, asOf: asOf, note: notCalibrated)
        }
        let kcalOK = eligible?.kcalPass == true || watchKcal
        let kcalNote = kcalOK ? (watchKcal ? "from your Apple Watch" : "estimate adjusted using your Apple Watch") : notCalibrated
        let hasWeight = profile.weightKg.map { $0 > 0 } == true
        if let kcal = act.kcal {
            s.activeCalories = Metric(value: kcal, status: watchKcal ? .confirmed : .unconfirmed, asOf: asOf, note: kcalNote)
        } else {
            s.activeCalories = !act.hasData ? .pending("no activity records yet")
                : !hasWeight ? .pending("add your weight in Settings") : .pending("needs the ring or your Apple Watch")
        }
        // Resting calories count every minute, worn or not, up to now; the total follows the
        // active figure's trust, since the resting part is the standard formula either way.
        let elapsedTo = min(end, now)
        if let resting = act.restingKcal {
            s.restingCalories = Metric(value: resting, status: .unconfirmed, asOf: elapsedTo, note: "from your height, weight and age")
            s.totalCalories = act.kcal.map {
                Metric(value: $0 + resting, status: .unconfirmed, asOf: elapsedTo,
                       note: "active \(Int($0.rounded()).formatted()) + resting \(Int(resting.rounded()).formatted())")
            } ?? s.activeCalories
        } else {
            let p = Metric.pending("add your height, weight, age and sex in Settings")
            s.restingCalories = p
            s.totalCalories = act.hasData ? p : s.activeCalories
        }
        if let m = act.distanceM {
            s.distance = s.steps.value != nil ? Metric(value: m, status: .unconfirmed, asOf: asOf, note: "from your steps and height") : s.steps
        } else {
            s.distance = act.hasData ? .pending("add your height in Settings") : s.steps
        }
        if let n = act.activeMinutes, act.hasData, act.kcal != nil {
            s.activeMinutes = Metric(value: Double(n), status: .unconfirmed, asOf: asOf,
                                     note: "a brisk walk or harder")
        } else {
            s.activeMinutes = s.activeCalories.value == nil ? s.activeCalories : .pending("add your weight in Settings")
        }
        s.activity = ActivityExtras(stepsNotCounted: act.stepsNotCounted, stepsFromWatch: act.stepsFromWatch,
                                    kcalFromWatch: act.kcalFromWatch, rides: act.rides, workouts: act.workouts,
                                    stepsFromPhone: act.stepsFromPhone, ringWorn: act.ringWorn,
                                    timeline: act.hasData ? ActivityExtras.timeline(of: act.minutes, from: start, calendar: calendar) : nil)

        // Daytime heart rate: the ring measures in ~1-minute bursts; each burst's median beat interval.
        let bursts = try heartRateBursts(for: date)
        if let last = bursts.last {
            s.heartRate = Metric(value: last.bpm, status: .confirmed, asOf: last.end)
            let bpms = bursts.map(\.bpm)
            s.heartRateLow = Metric(value: bpms.min(), status: .confirmed, asOf: last.end)
            s.heartRateHigh = Metric(value: bpms.max(), status: .confirmed, asOf: last.end)
        } else {
            s.heartRate = .pending("no heart-rate readings yet today")
            s.heartRateLow = s.heartRate; s.heartRateHigh = s.heartRate
        }

        // Last night: asleep and awake from the ring's bedtime period and movement records.
        let through = try store.downloaded()?.through
        s.sleep = try SleepBuilder(store: store, calendar: calendar).night(morning: start, downloadedThrough: through)
        // Overnight HRV: the ring's 5-minute readings while in bed, the ones with the hand still.
        let hrvFrom = s.sleep?.bedStart ?? nightStart, hrvTo = s.sleep?.bedEnd.addingTimeInterval(300) ?? nightEnd
        let hrv = try store.samples(Kind.hrvRMSSD, from: hrvFrom, to: hrvTo)
        let motion = try store.samples(Kind.sleepMotion, from: hrvFrom.addingTimeInterval(-300), to: hrvTo)
        if let r = SleepBuilder.stillRMSSD(windows: hrv, motion: motion) {
            s.hrv = Metric(value: r.value, status: .unconfirmed, asOf: time(hrv.last),
                           note: r.still ? "overnight, while still" : "overnight")
        } else {
            s.hrv = .pending("needs a night of wear")
        }
        let nightHR = try store.samples(Kind.hrvHR, from: nightStart, to: nightEnd).map(\.value).sorted()
        let night = nightHR.isEmpty ? nil
            : Metric(value: Self.quantile(nightHR, 0.1), status: .unconfirmed, note: "overnight")
        s.restingHRNight = night
        if let seated = Self.seatedResting(bursts) {
            s.restingHR = seated
        } else {
            s.restingHR = night ?? .pending("needs a few minutes sitting still")
        }
        let spo2 = try store.samples(Kind.spo2, from: nightStart, to: nightEnd).map(\.value).sorted()
        s.spo2 = spo2.isEmpty ? .pending("needs a night of wear")
            : Metric(value: Self.quantile(spo2, 0.5), status: .unconfirmed, note: "first nights are being checked")
        // Time asleep; without movement records, the ring's own bedtime record (the longest one
        // that starts in the night window) as time in bed.
        let beds = try store.samples(Kind.bedtime, from: nightStart, to: nightEnd)
        if let n = s.sleep {
            s.bedtime = BedPeriod(start: n.bedStart, end: n.bedEnd)
            s.sleepMinutes = Metric(value: n.asleepMinutes, status: .unconfirmed, asOf: n.asleepEnd,
                                    note: n.ongoing ? "so far; still in bed at the last sync" : "asleep, from movement")
        } else if let b = beds.max(by: { $0.value - Double($0.t) < $1.value - Double($1.t) }) {
            let bed = BedPeriod(start: Date(timeIntervalSince1970: TimeInterval(b.t) / 1000),
                                end: Date(timeIntervalSince1970: b.value / 1000))
            s.bedtime = bed
            s.sleepMinutes = Metric(value: bed.end.timeIntervalSince(bed.start) / 60, status: .unconfirmed, asOf: bed.end,
                                    note: "time in bed; checked on one night")
        } else {
            s.sleepMinutes = .pending("needs a night of wear")
        }
        // Breathing: the ring's ~30 s sleep windows, while in bed (else the night window).
        let breaths = try store.samples(Kind.breath, from: s.bedtime?.start ?? nightStart, to: s.bedtime?.end ?? nightEnd)
            .map(\.value).sorted()
        s.breathRate = breaths.count < 20 ? .pending("needs a night of wear")
            : Metric(value: Self.quantile(breaths, 0.5), status: .unconfirmed, asOf: s.bedtime?.end,
                     note: "overnight; checked on one night")

        if let t = try store.samples(Kind.skinTemp, from: start, to: end).last {
            s.skinTemp = Metric(value: t.value, status: .confirmed, asOf: time(t))
        } else {
            s.skinTemp = .pending("no temperature readings yet today")
        }
        if let b = try store.latest(Kind.battery) {
            s.battery = Metric(value: b.value, status: .confirmed, asOf: time(b))
        } else {
            s.battery = .pending("no battery reading yet")
        }
        return s
    }

    public struct Burst: Equatable {
        public let start: Date
        public let end: Date
        public let bpm: Double
        public let beats: Int
        /// Taken while sitting still (see `markStill`).
        public var still = false
    }

    /// Today's daytime heart-rate bursts, each marked still or not.
    public func heartRateBursts(for date: Date) throws -> [Burst] {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        let met = try store.samples(Kind.met, from: start.addingTimeInterval(-600), to: end)
        return Self.markStill(Self.bursts(try store.samples(Kind.ibiGreen, from: start, to: end)), met: met)
    }

    /// Still means sitting or lying quietly: every activity minute from 5 minutes before the burst
    /// to its end is at most 1.5 MET (the standard sedentary cutoff), and at least 3 such minutes
    /// were logged, so a gap in the records doesn't pass as stillness. A single spike disqualifies
    /// a burst: on 2026-10-21 that removed two bursts of 101 and 103 bpm whose windows otherwise
    /// typically read around 1.2-1.3.
    public static func markStill(_ bursts: [Burst], met: [Sample]) -> [Burst] {
        bursts.map { b in
            let from = Int64(b.start.timeIntervalSince1970 * 1000) - 5 * 60_000
            let to = Int64(b.end.timeIntervalSince1970 * 1000)
            let window = met.filter { $0.t >= from && $0.t <= to }
            var out = b
            out.still = window.count >= 3 && window.allSatisfy { $0.value <= 1.5 }
            return out
        }
    }

    /// Resting heart rate while awake: the mean of the lowest three still bursts (two are enough).
    /// Unverified, since it rests on the activity levels, which are still under check.
    public static func seatedResting(_ bursts: [Burst]) -> Metric? {
        let still = bursts.filter(\.still)
        guard still.count >= 2 else { return nil }
        let lowest = still.map(\.bpm).sorted().prefix(3)
        return Metric(value: (lowest.reduce(0, +) / Double(lowest.count)).rounded(), status: .unconfirmed,
                      asOf: still.map(\.end).max(), note: "while sitting still, \(still.count) readings")
    }

    /// Group beat samples into bursts (gaps over 2 minutes split them); keep bursts of 10+ beats.
    public static func bursts(_ beats: [Sample]) -> [Burst] {
        var out: [Burst] = [], cur: [Sample] = []
        func flush() {
            if cur.count >= 10 {
                let ibis = cur.map(\.value).sorted()
                out.append(Burst(start: Date(timeIntervalSince1970: TimeInterval(cur.first!.t) / 1000),
                                 end: Date(timeIntervalSince1970: TimeInterval(cur.last!.t) / 1000),
                                 bpm: (60_000 / quantile(ibis, 0.5)).rounded(), beats: cur.count))
            }
            cur = []
        }
        for b in beats {
            if let last = cur.last, b.t - last.t > 120_000 { flush() }
            cur.append(b)
        }
        flush()
        return out
    }

    static func quantile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return .nan }
        let pos = q * Double(sorted.count - 1), lo = Int(pos), hi = min(lo + 1, sorted.count - 1)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - Double(lo))
    }

    private func time(_ s: Sample?) -> Date? { s.map { Date(timeIntervalSince1970: TimeInterval($0.t) / 1000) } }
}
