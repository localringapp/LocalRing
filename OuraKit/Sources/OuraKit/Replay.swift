// The numbers the app would have shown each morning, for every day in a store. Used by the
// `replay` tool (tools/replay.sh) to compare algorithms on real nights.
import Foundation

public enum Replay {
    public static let header = ["day", "in_bed_h", "asleep_h", "awake_min", "latency_min", "sleep_score", "hrv_ms", "resting_hr_night", "breaths", "spo2",
                                "readiness", "note", "contributors"]

    public static func nights(store: Store, profile: BodyProfile, calibration: Calibration?,
                              calendar: Calendar = .current) throws -> [[String]] {
        guard let range = try store.capturedRange() else { return [] }
        let first = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(range.first)))
        let last = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(range.last)))
        try store.backfillSleepWindows()
        let summaries = SummaryBuilder(store: store, calendar: calendar)
        let readiness = ReadinessBuilder(store: store, calendar: calendar)
        let f = DateFormatter()
        f.calendar = calendar; f.dateFormat = "yyyy-MM-dd"
        func n(_ m: Metric?, _ digits: Int = 0) -> String { m?.value.map { String(format: "%.\(digits)f", $0) } ?? "" }
        var out: [[String]] = []
        var day = first
        while day <= last {
            // Noon: the morning's numbers are in, as when the app is opened late morning.
            let now = calendar.date(byAdding: .hour, value: 12, to: day)!
            let s = try summaries.summary(for: day, profile: profile, calibration: calibration, now: now)
            let r = try readiness.readiness(for: day)
            let parts = r.contributors.map { "\($0.name) \(Int($0.score.rounded()))" }.joined(separator: "; ")
            out.append([f.string(from: day), s.bedtime.map { String(format: "%.2f", $0.end.timeIntervalSince($0.start) / 3600) } ?? "",
                        s.sleep.map { String(format: "%.2f", $0.asleepMinutes / 60) } ?? "",
                        s.sleep.map { String(format: "%.0f", $0.awakeMinutes) } ?? "",
                        s.sleep.map { String(format: "%.0f", $0.latencyMinutes) } ?? "",
                        s.sleep?.score.map(String.init) ?? "",
                        n(s.hrv), n(s.restingHRNight), n(s.breathRate, 1), n(s.spo2),
                        r.score.map(String.init) ?? "", (r.note ?? "").replacingOccurrences(of: ",", with: ";"), parts])
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        return out
    }
}
