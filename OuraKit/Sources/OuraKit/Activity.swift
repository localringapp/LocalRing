// Activity minute by minute: the ring's steps and calories, with the phone's view of what you
// were doing (riding or driving minutes don't count steps), Apple Watch data where you wore it
// (those minutes use the Watch's numbers, so nothing is counted twice) and the iPhone's steps
// where neither was worn. Resting calories, distance and active minutes come from those minutes
// and the body profile. Rides come from the phone's motion history, and a calibration compares
// the ring with the Watch over the same time.
// Activity aggregation, Watch comparison, and per-wearer calibration.
import Foundation

/// What the iPhone's motion chip says you were doing.
public enum MotionKind: String, Codable, CaseIterable {
    case stationary, walking, running, cycling, automotive, unknown
}

/// One activity change from the motion chip; it lasts until the next one starts.
/// Confidence: 0 low, 1 medium, 2 high.
public struct MotionChange: Equatable {
    public let start: Date
    public let kind: MotionKind
    public let confidence: Int
    public init(start: Date, kind: MotionKind, confidence: Int) { self.start = start; self.kind = kind; self.confidence = confidence }
}

/// Eligibility for a GPS batch. A movement or speed reading on its own
/// never authorizes collection. Recheck motion during long, steady rides.
/// A replayed or out-of-order motion sample mustn't undo a newer stop.
public struct CyclingWindow {
    public private(set) var began: Date?
    public private(set) var lastChange: Date?
    private var confirmed: Date?
    public init() {}

    public mutating func observe(_ activity: MotionChange?, at now: Date) {
        guard let activity, activity.start <= now else {
            began = nil
            confirmed = nil
            return
        }
        if let lastChange, activity.start < lastChange { return }
        lastChange = activity.start
        guard activity.kind == .cycling, activity.confidence >= 1 else {
            began = nil
            confirmed = nil
            return
        }
        if began == nil { began = now }
        confirmed = now
    }

    public func isCurrent(at now: Date) -> Bool {
        guard let confirmed else { return false }
        return (0...180).contains(now.timeIntervalSince(confirmed))
    }

    public func allows(timestamp: Date, accuracy: Double, at now: Date) -> Bool {
        guard let began, timestamp >= began, timestamp <= now, (0...50).contains(accuracy) else { return false }
        return isCurrent(at: now)
    }
}

public struct MotionSpan: Equatable {
    public let start: Date
    public let end: Date
    public let kind: MotionKind
    public let confidence: Int
    public init(start: Date, end: Date, kind: MotionKind, confidence: Int) {
        self.start = start; self.end = end; self.kind = kind; self.confidence = confidence
    }
}

/// Where a Health sample came from.
public enum HealthSource {
    public static let watch = "watch", iphone = "iphone", other = "other"
}

/// Health sample kinds kept in the store.
public enum HealthKind {
    public static let steps = "steps", kcal = "kcal", hr = "hr"
}

/// A Health sample from another source: `value` covers the whole interval (steps, kcal) or is a rate (hr).
public struct HealthSample: Equatable {
    public let uuid: String
    public let source: String
    public let kind: String
    public let start: Date
    public let end: Date
    public let value: Double
    public init(uuid: String, source: String, kind: String, start: Date, end: Date, value: Double) {
        self.uuid = uuid; self.source = source; self.kind = kind; self.start = start; self.end = end; self.value = value
    }
}

/// A workout another app or device saved to Health (the Watch at the gym).
public struct Workout: Codable, Equatable, Identifiable {
    public let uuid: String
    public let source: String
    /// A readable activity name ("Strength training").
    public let activity: String
    public let start: Date
    public let end: Date
    public let kcal: Double?
    public let distanceM: Double?
    public var id: String { uuid }
    public init(uuid: String, source: String, activity: String, start: Date, end: Date, kcal: Double?, distanceM: Double?) {
        self.uuid = uuid; self.source = source; self.activity = activity; self.start = start; self.end = end
        self.kcal = kcal; self.distanceM = distanceM
    }
}

public struct RoutePoint: Codable, Equatable {
    public let t: Date
    public let lat: Double
    public let lon: Double
    /// Metres per second, nil when GPS didn't give one.
    public let speed: Double?
    public let accuracy: Double?
    public init(t: Date, lat: Double, lon: Double, speed: Double?, accuracy: Double?) {
        self.t = t; self.lat = lat; self.lon = lon; self.speed = speed; self.accuracy = accuracy
    }
}

/// A bike ride found in the phone's motion history.
public struct Ride: Codable, Equatable, Identifiable {
    public let start: Date
    public let end: Date
    /// The phone called it driving, but the ring showed effort: probably the e-bike.
    public let guessed: Bool
    public let kcal: Double?
    /// Ring steps in the ride that were left out of the day's total.
    public let stepsNotCounted: Double
    public let distanceM: Double?
    public let avgSpeed: Double?
    public let maxSpeed: Double?
    public var id: Date { start }
    public var minutes: Double { end.timeIntervalSince(start) / 60 }
}

/// Which rides go to Apple Health, and when. Apart from HealthKit so it can be tested.
public enum RideLog {
    /// A ride is saved once it has been over this long: the phone's motion history runs a few minutes behind.
    public static let settle: TimeInterval = 600

    /// The rides to save now, out of those found in a window that starts at `windowStart`: over
    /// for 10 minutes, not saved before (`saved` holds saved rides' start times, Unix seconds),
    /// and whole. A ride that begins exactly where the window does was cut by it: it began
    /// earlier, and was saved whole while the window still held all of it. Saving the cut piece as
    /// well put a second, overlapping workout in Health the day after any ride that ran past midnight.
    public static func due(_ rides: [Ride], windowStart: Date, now: Date, saved: Set<Double>) -> [Ride] {
        rides.filter {
            $0.end < now.addingTimeInterval(-settle) && $0.start > windowStart && !saved.contains($0.start.timeIntervalSince1970)
        }
    }

    /// The saved start times worth keeping: nothing from more than a day before the window can come up again.
    public static func pruned(_ saved: Set<Double>, windowStart: Date) -> Set<Double> {
        saved.filter { $0 >= windowStart.timeIntervalSince1970 - 86_400 }
    }
}

/// How the ring compares with the Apple Watch (and the iPhone) over the same time.
public struct Calibration: Codable, Equatable {
    public struct Fit: Codable, Equatable {
        /// Multiply the ring's number by this to match the reference.
        public let scale: Double
        /// How closely the two follow each other, window by window (Pearson r).
        public let r: Double
        /// 15-minute windows both covered.
        public let windows: Int
        public let ringTotal: Double
        public let referenceTotal: Double
        /// Optional for older saved fits. A single long session can't establish a personal correction.
        public var activeDays: Int?
        public var lastOverlap: Date?
        public var minutes: Int { windows * Calibrator.window }

        fileprivate func qualifies(minimum: Double, agreement: Double) -> Bool {
            windows >= 8 && (activeDays ?? 0) >= 3 && referenceTotal >= minimum &&
                ringTotal.isFinite && ringTotal > 0 && referenceTotal.isFinite &&
                (agreement...1).contains(r) && (0.25...2.5).contains(scale)
        }
    }
    public var computed: Date
    public var steps: Fit?
    public var kcal: Fit?
    /// Steps against the iPhone, for windows where the phone counted some (it isn't always carried).
    public var phoneSteps: Fit?
    /// Ring heart-rate readings with a Watch reading at the same time: count and median difference (ring minus Watch).
    public var hrPairs: Int
    public var hrDiff: Double?
    /// The first connection after changing rings. Never store a serial in preferences.
    public var ringSince: Date?
    /// A change to the weight used in the energy equation requires a new fit.
    public var weightKg: Double?

    public init(computed: Date, steps: Fit? = nil, kcal: Fit? = nil, phoneSteps: Fit? = nil, hrPairs: Int = 0, hrDiff: Double? = nil) {
        self.computed = computed; self.steps = steps; self.kcal = kcal; self.phoneSteps = phoneSteps
        self.hrPairs = hrPairs; self.hrDiff = hrDiff
    }

    public var stepsPass: Bool { steps?.qualifies(minimum: 1000, agreement: 0.7) == true }
    public var kcalPass: Bool { kcal?.qualifies(minimum: 50, agreement: 0.6) == true }

    /// Keep an accepted result through a gap in wear, but never carry it to
    /// another ring, across a profile edit, or indefinitely past its evidence.
    public func applying(previous: Calibration?) -> Calibration? {
        let old = previous?.ringSince == ringSince ? previous : nil
        func retained(_ fit: Fit?) -> Fit? {
            guard let last = fit?.lastOverlap, last >= computed.addingTimeInterval(-Calibrator.lookback),
                  last <= computed else { return nil }
            return fit
        }
        var result = self
        result.steps = stepsPass ? steps : retained(old?.stepsPass == true ? old?.steps : nil)
        result.kcal = kcalPass ? kcal : retained(old?.kcalPass == true && old?.weightKg == weightKg ? old?.kcal : nil)
        return result.steps == nil && result.kcal == nil ? nil : result
    }

    /// Limit full history scans. An explicit check, deletion, changed ring
    /// or weight bypasses the normal six-hour interval. Daily totals still
    /// incorporate new readings immediately.
    public func needsRefresh(at now: Date, ringSince boundary: Date?, weight: Double?) -> Bool {
        ringSince != boundary || weightKg != weight || computed > now || now.timeIntervalSince(computed) >= 6 * 3600
    }

    /// Check an already-accepted adjustment without advancing its check
    /// time. A suspended phone may wake after its evidence has expired.
    public func validAdjustment(at now: Date, ringSince boundary: Date?, weight: Double?) -> Calibration? {
        guard ringSince == boundary, computed <= now else { return nil }
        var result = self
        func valid(_ f: Fit?) -> Bool {
            guard let last = f?.lastOverlap else { return false }
            return (now.addingTimeInterval(-Calibrator.lookback)...now).contains(last)
        }
        if !stepsPass || !valid(steps) { result.steps = nil }
        if !kcalPass || !valid(kcal) || weightKg != weight { result.kcal = nil }
        result.weightKg = weight
        return result.steps == nil && result.kcal == nil ? nil : result
    }

    public func forWeight(_ weight: Double?) -> Calibration? {
        if weightKg == weight { return self }
        var updated = self
        updated.weightKg = weight
        updated.kcal = nil
        return updated.steps == nil ? nil : updated
    }
}

/// One minute of the day, after the mask and the Watch.
public struct ActivityMinute: Equatable {
    public let t: Int64
    public let steps: Double
    /// Active calories; nil when nothing measured them (no weight set, or only the iPhone).
    public let kcal: Double?
    /// The phone says riding or driving: ring (or iPhone) steps left out.
    public let masked: Bool
    /// Choose one source for each metric. Health may expose only one of them.
    public let source: MinuteSource
    public let energySource: MinuteSource?
    public let hasSteps: Bool
    public var watch: Bool { source == .watch || energySource == .watch }

    public init(t: Int64, steps: Double, kcal: Double?, masked: Bool, source: MinuteSource,
                energySource: MinuteSource? = nil, hasSteps: Bool = true) {
        self.energySource = kcal == nil ? nil : (energySource ?? source)
        self.hasSteps = hasSteps
        self.t = t; self.steps = steps; self.kcal = kcal; self.masked = masked; self.source = source
    }
}

/// The Watch wins wherever it was worn; then the ring; the iPhone only fills minutes neither logged.
public enum MinuteSource: String, Codable { case watch, ring, phone }

public struct ActivityDay: Equatable {
    public var minutes: [ActivityMinute] = []
    public var steps: Double = 0
    public var stepsNotCounted: Double = 0
    public var stepsFromWatch: Double = 0
    public var stepsFromPhone: Double = 0
    /// Nil when nothing gives calories (no weight set and no Watch minutes).
    public var kcal: Double?
    public var kcalFromWatch: Double = 0
    /// Resting calories from midnight (or `from`) to now (or the end), from the body profile; nil
    /// without weight, height, age and sex.
    public var restingKcal: Double?
    /// Minutes at 3 MET or more (active calories of 0.035 kcal per kg or more); nil without a weight.
    public var activeMinutes: Int?
    /// Steps times the stride from height; nil without a height.
    public var distanceM: Double?
    /// The ring logged at least one minute (its minutes may still have gone to the Watch).
    public var ringWorn = false
    public var rides: [Ride] = []
    public var workouts: [Workout] = []
    /// Any minutes at all (ring, Watch or iPhone).
    public var hasData: Bool { !minutes.isEmpty }
    /// Active plus resting.
    public var totalKcal: Double? { kcal.flatMap { k in restingKcal.map { k + $0 } } }
    public var noRingMinutes: Bool { !minutes.contains { $0.source == .ring || $0.energySource == .ring } }
}

/// Where a moment sits on the 24-hour dial: turns from the midnight that starts `day` (0.25 =
/// 06:00, 0.5 = noon), read off the wall clock. Counting elapsed seconds instead put everything
/// after 2 AM an hour off on the two days a year the clocks change (the hand pointed at 5 at
/// 6 PM in spring). The day before is negative, the day after 1 or more. In the hour the clocks
/// go back, both passes through it land on the same stretch of the dial.
public enum DialClock {
    public static func turn(_ date: Date, day: Date, calendar: Calendar = .current) -> Double {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: calendar.startOfDay(for: date)).day ?? 0
        let c = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let wholeSeconds = (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
        let seconds = Double(wholeSeconds) + Double(c.nanosecond ?? 0) / 1e9
        return Double(days) + seconds / 86_400
    }
}

/// Today's extras for the summary and the Today screen.
public struct ActivityExtras: Codable, Equatable {
    public var stepsNotCounted: Double
    public var stepsFromWatch: Double
    public var kcalFromWatch: Double
    public var rides: [Ride]
    public var workouts: [Workout]
    /// Optional so snapshots written before it still decode.
    public var stepsFromPhone: Double?
    /// Whether the ring logged anything (false on days it wasn't worn); optional for older snapshots.
    public var ringWorn: Bool?
    /// The day's shape for the 24-hour dial: effort in each quarter hour from midnight (96 values,
    /// see `timeline(of:from:)`). Optional so snapshots written before it still decode.
    public var timeline: [Double]?

    public init(stepsNotCounted: Double, stepsFromWatch: Double, kcalFromWatch: Double, rides: [Ride], workouts: [Workout],
                stepsFromPhone: Double? = nil, ringWorn: Bool? = nil, timeline: [Double]? = nil) {
        self.stepsNotCounted = stepsNotCounted; self.stepsFromWatch = stepsFromWatch; self.kcalFromWatch = kcalFromWatch
        self.rides = rides; self.workouts = workouts; self.stepsFromPhone = stepsFromPhone; self.ringWorn = ringWorn
        self.timeline = timeline
    }

    /// Effort per quarter hour of the day starting at `start`: active calories where a minute has
    /// them, else its steps at 0.04 kcal a step (a walking step for an average adult), so a walk
    /// counted only by the iPhone still shows. Rounded to one decimal to keep the snapshot small.
    /// Quarter hours of the wall clock (`DialClock`), as the dial draws them: on the days the
    /// clocks change, an afternoon walk lands at its own time, not an hour off.
    public static func timeline(of minutes: [ActivityMinute], from start: Date, calendar: Calendar = .current) -> [Double] {
        var out = [Double](repeating: 0, count: 96)
        for m in minutes {
            let turn = DialClock.turn(Date(timeIntervalSince1970: TimeInterval(m.t) / 1000), day: start, calendar: calendar)
            guard turn >= 0, turn < 1 else { continue }
            // Through whole seconds, so 13:00 can't land in 12:45's quarter by a rounding hair.
            out[min(95, Int((turn * 86_400).rounded()) / 900)] += m.kcal ?? m.steps * 0.04
        }
        return out.map { ($0 * 10).rounded() / 10 }
    }

    /// Which devices today's numbers came from ("ring", "Apple Watch", "iPhone").
    public var sources: [String] {
        var names: [String] = []
        if ringWorn ?? true { names.append("ring") }
        if stepsFromWatch > 0 || kcalFromWatch > 0 { names.append("Apple Watch") }
        if (stepsFromPhone ?? 0) >= 1 { names.append("iPhone") }
        return names
    }

    /// The sources in words: "ring and Apple Watch", "ring, Apple Watch and iPhone".
    public static func words(_ names: [String]) -> String {
        names.count <= 1 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}

public extension BodyProfile {
    /// Resting calories a day (Mifflin-St Jeor, the formula most trackers start from); nil
    /// without weight, height, age and sex.
    var restingKcalPerDay: Double? {
        guard let kg = weightKg, kg > 0, let cm = heightCm, cm > 0, let age, age > 0, let sex else { return nil }
        return 10 * kg + 6.25 * cm - 5 * Double(age) + (sex == .male ? 5 : -161)
    }

    /// Metres per step from height (the usual 0.415 of height for men, 0.413 for women).
    var strideM: Double? {
        guard let cm = heightCm, cm > 0 else { return nil }
        let k = sex == .female ? 0.413 : sex == .male ? 0.415 : 0.414
        return cm / 100 * k
    }
}

public struct ActivityBuilder {
    let store: Store
    public init(store: Store) { self.store = store }

    static let minute: Int64 = 60_000

    /// Masked (riding or driving) intervals: medium confidence or better.
    static func masked(_ spans: [MotionSpan]) -> [MotionSpan] {
        spans.filter { ($0.kind == .cycling || $0.kind == .automotive) && $0.confidence >= 1 }
    }

    /// A minute belongs to a stretch when its middle falls inside it (the same rule as the mask).
    static func within(_ t: Int64, _ a: Int64, _ b: Int64) -> Bool { t + minute / 2 >= a && t + minute / 2 < b }

    static func inside(_ t: Int64, _ spans: [MotionSpan]) -> Bool {
        let mid = Date(timeIntervalSince1970: TimeInterval(t + minute / 2) / 1000)
        return spans.contains { $0.start <= mid && mid < $0.end }
    }

    /// Spread interval samples (steps, kcal) evenly over the minutes they cover, by overlap.
    static func perMinute(_ samples: [HealthSample]) -> [Int64: Double] {
        var out: [Int64: Double] = [:]
        for s in samples {
            let a = Int64(s.start.timeIntervalSince1970 * 1000), b = max(Int64(s.end.timeIntervalSince1970 * 1000), a)
            if b == a { out[a - a % minute, default: 0] += s.value; continue }
            var m = a - a % minute
            while m < b {
                let overlap = min(b, m + minute) - max(a, m)
                out[m, default: 0] += s.value * Double(overlap) / Double(b - a)
                m += minute
            }
        }
        return out
    }

    static func ringKcal(met: Double, kg: Double) -> Double { max(met - 1, 0) * 3.5 * kg / 200 }

    /// Two Watch heart-rate readings this close (or closer) mean it was worn in between. The Watch
    /// reads heart rate every few minutes while worn, but can go 20 to 40 minutes at a desk without
    /// writing any calories (2026-10-23: 203 such minutes); gaps of 20 minutes or less covered 99%
    /// of the gaps between its readings, longer ones are mostly the Watch coming off.
    static let watchHRBridge: Int64 = 20 * minute

    /// Minutes the Watch was on the wrist: any Watch calories or steps in them, or Watch heart-rate
    /// readings no more than `watchHRBridge` apart on either side.
    static func watchWorn(kcal: [Int64: Double], steps: [Int64: Double], hr: [HealthSample]) -> Set<Int64> {
        var worn = Set(kcal.keys).union(steps.keys)
        let times = hr.map { Int64($0.start.timeIntervalSince1970 * 1000) }.sorted()
        for t in times { worn.insert(t - t % minute) }
        for (a, b) in zip(times, times.dropFirst()) where b - a <= watchHRBridge {
            var m = a - a % minute
            while m <= b { worn.insert(m); m += minute }
        }
        return worn
    }

    /// Prefer Watch measurements, then ring estimates, then phone steps. Never use a
    /// heart-rate reading as evidence of zero activity for a missing Health category.
    public func day(from start: Date, to end: Date, profile: BodyProfile, calibration: Calibration?, now: Date = Date()) throws -> ActivityDay {
        var ringSteps: [Int64: Double] = [:], ringMET: [Int64: Double] = [:]
        for s in try store.samples(Kind.steps, from: start, to: end) { ringSteps[s.t - s.t % Self.minute, default: 0] += s.value }
        for s in try store.samples(Kind.met, from: start, to: end) { ringMET[s.t - s.t % Self.minute] = s.value }
        let spans = try store.motionSpans(from: start, to: end, now: now)
        let mask = Self.masked(spans)
        let watchKcal = Self.perMinute(try store.healthSamples(HealthKind.kcal, source: HealthSource.watch, from: start, to: end))
        let watchSteps = Self.perMinute(try store.healthSamples(HealthKind.steps, source: HealthSource.watch, from: start, to: end))
        let watchHR = try store.healthSamples(HealthKind.hr, source: HealthSource.watch,
                                              from: start.addingTimeInterval(-TimeInterval(Self.watchHRBridge / 1000)),
                                              to: end.addingTimeInterval(TimeInterval(Self.watchHRBridge / 1000)))
        let worn = Self.watchWorn(kcal: watchKcal, steps: watchSteps, hr: watchHR)
        // Only the iPhone's steps: its calorie rows are other apps' entries, not measurements.
        let phoneSteps = Self.perMinute(try store.healthSamples(HealthKind.steps, source: HealthSource.iphone, from: start, to: end))
        let lo = Int64(start.timeIntervalSince1970 * 1000), hi = Int64(end.timeIntervalSince1970 * 1000)

        // Calibration applies only once it passes; until then the ring's own numbers stand.
        let usable = calibration?.forWeight(profile.weightKg)
        let stepScale = usable?.stepsPass == true ? usable?.steps?.scale ?? 1 : 1
        let kcalScale = usable?.kcalPass == true ? usable?.kcal?.scale ?? 1 : 1
        let cutoff = usable?.ringSince.map { Int64($0.timeIntervalSince1970 * 1000) } ?? Int64.min
        let kg = profile.weightKg.flatMap { $0 > 0 ? $0 : nil }

        var d = ActivityDay()
        let minutes = Set(ringSteps.keys).union(ringMET.keys).union(worn).union(phoneSteps.keys)
        // HealthKit can't tell us if a read was declined. Only fill quiet Watch
        // minutes with zero when we have evidence for that metric in this interval.
        let hasWatchSteps = watchSteps.keys.contains { $0 >= lo && $0 < hi }
        let hasWatchEnergy = watchKcal.keys.contains { $0 >= lo && $0 < hi }
        for t in minutes.sorted() where t >= lo && t < hi {
            let useWatchSteps = worn.contains(t) && hasWatchSteps
            let useWatchEnergy = worn.contains(t) && hasWatchEnergy
            let onRing = ringSteps[t] != nil || ringMET[t] != nil
            let onPhone = (phoneSteps[t] ?? 0) > 0
            guard onRing || useWatchSteps || useWatchEnergy || onPhone else { continue }
            let source: MinuteSource = useWatchSteps ? .watch : onRing ? .ring : onPhone ? .phone : .watch
            let raw: Double
            switch source {
            case .watch: raw = watchSteps[t] ?? 0
            case .ring: raw = (ringSteps[t] ?? 0) * (t >= cutoff ? stepScale : 1)
            case .phone: raw = phoneSteps[t] ?? 0
            }
            let masked = source != .watch && Self.inside(t, mask)
            let steps = masked ? 0 : raw
            if masked { d.stepsNotCounted += raw }
            if source == .watch { d.stepsFromWatch += steps }
            if source == .phone { d.stepsFromPhone += steps }

            let kcal: Double?
            if useWatchEnergy {
                kcal = watchKcal[t] ?? 0
                d.kcalFromWatch += kcal ?? 0
            } else {
                kcal = kg.flatMap { kg in ringMET[t].map { Self.ringKcal(met: $0, kg: kg) * (t >= cutoff ? kcalScale : 1) } }
            }
            if let kcal { d.kcal = (d.kcal ?? 0) + kcal }
            d.minutes.append(ActivityMinute(t: t, steps: steps, kcal: kcal, masked: masked, source: source,
                                            energySource: useWatchEnergy ? .watch : .ring,
                                            hasSteps: useWatchSteps || onRing || onPhone))
            d.steps += steps
        }
        d.ringWorn = ringMET.keys.contains { $0 >= lo && $0 < hi } || ringSteps.keys.contains { $0 >= lo && $0 < hi }
        if let kg { d.activeMinutes = d.minutes.filter { ($0.kcal ?? 0) >= Self.activeKcalPerMinute(kg: kg) }.count }
        if let perDay = profile.restingKcalPerDay {
            let elapsed = max(0, min(end, now).timeIntervalSince(start))
            d.restingKcal = perDay * elapsed / 86_400
        }
        d.distanceM = profile.strideM.map { d.steps * $0 }
        d.rides = try rides(spans, minutes: d.minutes, ringSteps: ringSteps, ringMET: ringMET, stepScale: stepScale, cutoff: cutoff)
        d.workouts = try store.workouts(from: start, to: end)
        return d
    }

    /// Active calories in a minute at 3 MET: (3 - 1) x 3.5 x kg / 200.
    static func activeKcalPerMinute(kg: Double) -> Double { ringKcal(met: 3, kg: kg) }

    /// Join spans of one kind separated by gaps of up to 3 minutes.
    static func joined(_ spans: [MotionSpan], _ keep: (MotionSpan) -> Bool) -> [(start: Date, end: Date)] {
        var out: [(start: Date, end: Date)] = []
        for s in spans where keep(s) {
            if let last = out.last, s.start.timeIntervalSince(last.end) <= 180 { out[out.count - 1].end = max(last.end, s.end) }
            else { out.append((s.start, s.end)) }
        }
        return out
    }

    /// Rides: cycling for 10 minutes or more. A 10-minute "driving" stretch counts as a guessed
    /// ride only when the ring shows effort throughout (5+ minutes logged, average 2.5 MET or more):
    /// sitting in a car reads about 1 to 1.5.
    func rides(_ spans: [MotionSpan], minutes: [ActivityMinute], ringSteps: [Int64: Double],
               ringMET: [Int64: Double], stepScale: Double, cutoff: Int64) throws -> [Ride] {
        var segments: [(start: Date, end: Date, guessed: Bool)] = []
        let cycling = Self.joined(spans, { $0.kind == .cycling && $0.confidence >= 1 })
        for seg in cycling { segments.append((seg.start, seg.end, false)) }
        let cyclingRides = cycling.filter { $0.end.timeIntervalSince($0.start) >= 600 }
        for seg in Self.joined(spans, { $0.kind == .automotive && $0.confidence >= 1 }) {
            // The phone often calls one e-bike ride cycling part of the way and driving the rest, and
            // joining each kind over 3-minute gaps can make the two overlap, at an end or with the
            // cycling ride inside. The shared minutes stay with the cycling ride and the guessed
            // stretch keeps what is left on either side (a piece under 10 minutes is no ride), so no
            // minute is in two rides or two Health workouts. The effort test runs on each piece, so
            // a car drive straight after a few e-bike minutes is not lifted by them.
            var pieces = [(start: seg.start, end: seg.end)]
            for c in cyclingRides {
                pieces = pieces.flatMap { p -> [(start: Date, end: Date)] in
                    guard c.start < p.end, p.start < c.end else { return [p] }
                    let sides: [(start: Date, end: Date)] = [(p.start, c.start), (c.end, p.end)]
                    return sides.filter { $0.end > $0.start }
                }
            }
            for p in pieces {
                let a = Int64(p.start.timeIntervalSince1970 * 1000), b = Int64(p.end.timeIntervalSince1970 * 1000)
                let mets: [Double] = ringMET.filter { Self.within($0.key, a, b) }.map(\.value)
                if mets.count >= 5, mets.reduce(0, +) / Double(mets.count) >= 2.5 { segments.append((p.start, p.end, true)) }
            }
        }
        var out: [Ride] = []
        for seg in segments.sorted(by: { $0.start < $1.start }) where seg.end.timeIntervalSince(seg.start) >= 600 {
            let a = Int64(seg.start.timeIntervalSince1970 * 1000), b = Int64(seg.end.timeIntervalSince1970 * 1000)
            let kcals: [Double] = minutes.filter { Self.within($0.t, a, b) }.compactMap(\.kcal)
            let ringIn: [Double] = ringSteps.filter { Self.within($0.key, a, b) }.map { $0.value * ($0.key >= cutoff ? stepScale : 1) }
            let pts = try store.route(from: seg.start, to: seg.end).filter { ($0.accuracy ?? 0) <= 50 }
            var dist = 0.0
            for (p, q) in zip(pts, pts.dropFirst()) { dist += Self.metres(p, q) }
            let speeds: [Double] = pts.compactMap(\.speed).filter { $0 >= 0 }
            let secs = seg.end.timeIntervalSince(seg.start)
            let moved = pts.count >= 2
            out.append(Ride(start: seg.start, end: seg.end, guessed: seg.guessed, kcal: kcals.isEmpty ? nil : kcals.reduce(0, +),
                            stepsNotCounted: ringIn.reduce(0, +), distanceM: moved ? dist : nil,
                            avgSpeed: moved && secs > 0 ? dist / secs : nil, maxSpeed: speeds.max()))
        }
        return out
    }

    /// Great-circle distance in metres.
    static func metres(_ p: RoutePoint, _ q: RoutePoint) -> Double {
        let r = 6_371_000.0, rad = Double.pi / 180
        let dLat = (q.lat - p.lat) * rad, dLon = (q.lon - p.lon) * rad
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(p.lat * rad) * cos(q.lat * rad) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }
}

/// Compares the ring with the Watch over time both were worn, in 15-minute windows (the ring's
/// step counts are spread over each record's minutes, so single minutes are noise).
public enum Calibrator {
    public static let window = 15
    public static let lookback: TimeInterval = 90 * 86_400

    /// A 15-minute window the ring was worn (10 or more of its minutes logged), with what each source counted.
    public struct Window: Equatable {
        public let start: Date
        public let ringSteps: Double
        /// From the ring's activity level; nil without a weight.
        public let ringKcal: Double?
        /// At least 10 of the very same minutes had ring MET and Watch energy.
        public let watchWorn: Bool
        public let watchSteps: Double
        public let watchKcal: Double
        public let phoneSteps: Double
        /// Overlaps riding or driving (the phone's motion history).
        public let ridingOrDriving: Bool
        /// Overlaps a workout the Watch recorded.
        public let inWorkout: Bool
    }

    public static func windows(store: Store, from start: Date, to end: Date, profile: BodyProfile, now: Date = Date()) throws -> [Window] {
        let w = Int64(window) * ActivityBuilder.minute
        func bucket(_ t: Int64) -> Int64 { t - t % w }
        func sums(_ m: [Int64: Double]) -> [Int64: Double] { m.reduce(into: [:]) { $0[bucket($1.key), default: 0] += $1.value } }
        func coverage(_ m: [Int64: Double]) -> [Int64: Int] { m.keys.reduce(into: [:]) { $0[bucket($1), default: 0] += 1 } }

        var ringSteps: [Int64: Double] = [:], ringMET: [Int64: Double] = [:]
        for s in try store.samples(Kind.steps, from: start, to: end) { ringSteps[s.t - s.t % ActivityBuilder.minute, default: 0] += s.value }
        for s in try store.samples(Kind.met, from: start, to: end) { ringMET[s.t - s.t % ActivityBuilder.minute] = s.value }
        let watchKcalMin = ActivityBuilder.perMinute(try store.healthSamples(HealthKind.kcal, source: HealthSource.watch, from: start, to: end))
        let watchSteps = sums(ActivityBuilder.perMinute(try store.healthSamples(HealthKind.steps, source: HealthSource.watch, from: start, to: end)))
        let phoneSteps = sums(ActivityBuilder.perMinute(try store.healthSamples(HealthKind.steps, source: HealthSource.iphone, from: start, to: end)))
        let ringCover = coverage(ringMET), watchCover = coverage(watchKcalMin.filter { ringMET[$0.key] != nil })
        let mask = ActivityBuilder.masked(try store.motionSpans(from: start, to: end, now: now))
        let workouts = try store.workouts(from: start, to: end)
        let ringStepsW = sums(ringSteps), watchKcal = sums(watchKcalMin)
        let ringKcal = profile.weightKg.flatMap { $0 > 0 ? $0 : nil }.map { kg in sums(ringMET.mapValues { ActivityBuilder.ringKcal(met: $0, kg: kg) }) }

        func overlaps(_ a: Date, _ intervals: [(Date, Date)]) -> Bool {
            let z = a.addingTimeInterval(TimeInterval(window * 60))
            return intervals.contains { $0.0 < z && a < $0.1 }
        }
        let masked = mask.map { ($0.start, $0.end) }, inWorkout = workouts.map { ($0.start, $0.end) }
        let lo = Int64(start.timeIntervalSince1970 * 1000)
        let hi = Int64(min(end, now).timeIntervalSince1970 * 1000)
        return ringCover.keys.filter { $0 >= lo && $0 + w <= hi && (ringCover[$0] ?? 0) >= 10 }.sorted().map { b in
            let a = Date(timeIntervalSince1970: TimeInterval(b) / 1000)
            return Window(start: a, ringSteps: ringStepsW[b] ?? 0, ringKcal: ringKcal.map { $0[b] ?? 0 },
                          watchWorn: (watchCover[b] ?? 0) >= 10, watchSteps: watchSteps[b] ?? 0, watchKcal: watchKcal[b] ?? 0,
                          phoneSteps: phoneSteps[b] ?? 0, ridingOrDriving: overlaps(a, masked), inWorkout: overlaps(a, inWorkout))
        }
    }

    public static func fit(store: Store, from start: Date, to end: Date, profile: BodyProfile, now: Date = Date()) throws -> Calibration {
        let boundary = try store.currentRingStart()
        let start = max(start, boundary ?? start)
        let all = try windows(store: store, from: start, to: end, profile: profile, now: now)
        let shared = all.filter(\.watchWorn)
        let steps = shared.filter { !$0.ridingOrDriving }
        let energy = shared.filter { !$0.inWorkout }
        let kcalFit = profile.weightKg.map { $0 > 0 } == true
            ? fitLine(energy.map { ($0.ringKcal ?? 0, $0.watchKcal) }, dates: energy.map(\.start), matchTotals: true) : nil
        // The phone only where it counted something: it is often on a desk while the ring is worn.
        let phonePairs = all.filter { $0.phoneSteps >= 50 && !$0.ridingOrDriving }.map { ($0.ringSteps, $0.phoneSteps) }

        // Heart rate: each ring burst against Watch readings within a minute of it.
        let watchHR = try store.healthSamples(HealthKind.hr, source: HealthSource.watch, from: start, to: end)
        var diffs: [Double] = [], first = 0
        for b in SummaryBuilder.bursts(try store.samples(Kind.ibiGreen, from: start, to: end)) {
            // Both inputs are chronological. Don't rescan months of Watch samples for each burst.
            let from = b.start.addingTimeInterval(-60), to = b.end.addingTimeInterval(60)
            while first < watchHR.count && watchHR[first].start < from { first += 1 }
            let near = watchHR[first...].prefix { $0.start <= to }.map(\.value).sorted()
            if !near.isEmpty { diffs.append(b.bpm - near[near.count / 2]) }
        }
        diffs.sort()
        var result = Calibration(computed: now,
                                 steps: fitLine(steps.map { ($0.ringSteps, $0.watchSteps) }, dates: steps.map(\.start)),
                                 kcal: kcalFit, phoneSteps: fitLine(phonePairs),
                                 hrPairs: diffs.count, hrDiff: diffs.isEmpty ? nil : diffs[diffs.count / 2])
        result.ringSince = boundary
        result.weightKg = profile.weightKg
        return result
    }

    /// Steps keep the through-origin fit. For energy, fit the cumulative total so that
    /// high-effort windows don't dominate the correction. Both still need agreement.
    static func fitLine(_ pairs: [(Double, Double)], dates: [Date] = [], matchTotals: Bool = false) -> Calibration.Fit? {
        guard pairs.count >= 2, dates.isEmpty || dates.count == pairs.count,
              pairs.allSatisfy({ $0.0 >= 0 && $0.1 >= 0 && $0.0.isFinite && $0.1.isFinite }) else { return nil }
        let n = Double(pairs.count)
        let sx = pairs.map(\.0).reduce(0, +), sy = pairs.map(\.1).reduce(0, +)
        let sxx = pairs.map { $0.0 * $0.0 }.reduce(0, +), sxy = pairs.map { $0.0 * $0.1 }.reduce(0, +)
        let syy = pairs.map { $0.1 * $0.1 }.reduce(0, +)
        guard sxx > 0, [sx, sy, sxx, sxy, syy].allSatisfy(\.isFinite) else { return nil }
        let cov = sxy - sx * sy / n, vx = sxx - sx * sx / n, vy = syy - sy * sy / n
        let r = vx > 0 && vy > 0 ? cov / (vx * vy).squareRoot() : 0
        let scale = matchTotals ? sy / sx : sxy / sxx
        guard scale.isFinite, r.isFinite else { return nil }
        let active = zip(dates, pairs).compactMap { date, values in
            values.0 > 0 && values.1 > 0 ? date : nil
        }
        let days = Set(active.map { Int(floor($0.timeIntervalSince1970 / 86_400)) })
        return Calibration.Fit(scale: scale, r: min(max(r, -1), 1), windows: pairs.count, ringTotal: sx,
                               referenceTotal: sy, activeDays: days.count, lastOverlap: active.max())
    }
}
