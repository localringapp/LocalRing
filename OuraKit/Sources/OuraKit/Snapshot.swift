// The widget's only data source: a small JSON file the app writes into the shared App Group
// after each sync. Widgets can't hold a Bluetooth connection or open the event database.
import Foundation

public enum AppGroup {
    /// Configured via `RingAppGroupID` in Info.plist so self-builds can use their own App Group;
    /// falls back to the default identifier when unset (for example in unit tests).
    public static let id: String = {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "RingAppGroupID") as? String, !configured.isEmpty {
            return configured
        }
        return "group.com.example.localring"
    }()
    public static var container: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) }
}

public struct WidgetSnapshot: Codable, Equatable {
    public var generated: Date
    /// When the app last finished a sync with the ring (nil if never).
    public var lastSync: Date?
    public var stepGoal: Int
    public var today: DaySummary
    /// What to leave out; optional so snapshots written before it still decode.
    public var visibility: TodayVisibility?

    public init(generated: Date, lastSync: Date?, stepGoal: Int, today: DaySummary, visibility: TodayVisibility? = nil) {
        self.generated = generated; self.lastSync = lastSync; self.stepGoal = stepGoal; self.today = today
        self.visibility = visibility
    }

    /// Older than 3 hours: the widget still shows the values but marks them as old.
    public func isStale(at now: Date = Date()) -> Bool {
        guard let lastSync else { return true }
        return now.timeIntervalSince(lastSync) > 3 * 3600
    }

    /// The summary only counts for its own day; after midnight the widget shows "no data yet"
    /// rather than yesterday's totals.
    public func summary(at now: Date = Date(), calendar: Calendar = .current) -> DaySummary {
        calendar.isDate(today.day, inSameDayAs: now) ? today : .empty(calendar.startOfDay(for: now))
    }

    public static var fileURL: URL? { AppGroup.container?.appendingPathComponent("snapshot.json") }

    public static func load(from url: URL? = fileURL) -> WidgetSnapshot? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return try? d.decode(WidgetSnapshot.self, from: data)
    }

    /// Keep only data a widget actually renders. In particular, the shared
    /// container never needs workout details, rides or the readiness breakdown.
    public func forDisplay() -> WidgetSnapshot {
        var snapshot = self
        var d = DaySummary.empty(today.day)
        let rules = visibility ?? TodayVisibility()
        if rules[.steps] != .never {
            d.steps = today.steps
            d.activeCalories = today.activeCalories
            d.totalCalories = today.totalCalories
            d.distance = today.distance
            d.activeMinutes = today.activeMinutes
            if let timeline = today.activity?.timeline {
                d.activity = ActivityExtras(stepsNotCounted: 0, stepsFromWatch: 0, kcalFromWatch: 0,
                                           rides: [], workouts: [], timeline: timeline)
            }
        } else {
            snapshot.stepGoal = 0
        }
        if rules[.readiness] != .never {
            d.readiness = today.readiness
            d.readiness?.contributors = []
            d.readiness?.note = nil
            d.readiness?.usual = nil
        }
        if rules[.sleep] != .never {
            d.sleepMinutes = today.sleepMinutes
            d.sleep = today.sleep
            d.sleep?.contributors = []
            d.bedtime = today.bedtime
        }
        if rules[.heartRate] != .never { d.heartRate = today.heartRate }
        if rules[.hrv] != .never { d.hrv = today.hrv }
        if rules[.battery] != .never { d.battery = today.battery }
        snapshot.today = d
        return snapshot
    }

    public func save(to url: URL? = fileURL) throws {
        guard let url else { throw OuraError("App Group container unavailable") }
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #if os(iOS)
        do { try Store.protectLocalItem(url) }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        #endif
    }

    public static let placeholder: WidgetSnapshot = {
        var s = DaySummary.empty(Calendar.current.startOfDay(for: Date()))
        s.steps = Metric(value: 6420, status: .unconfirmed)
        s.activeCalories = Metric(value: 310, status: .unconfirmed)
        s.totalCalories = Metric(value: 1_520, status: .unconfirmed)
        s.distance = Metric(value: 4_850, status: .unconfirmed)
        s.activeMinutes = Metric(value: 24, status: .unconfirmed)
        s.hrv = Metric(value: 48, status: .unconfirmed)
        s.heartRate = Metric(value: 72, status: .confirmed)
        s.battery = Metric(value: 80, status: .confirmed)
        return WidgetSnapshot(generated: Date(), lastSync: Date(), stepGoal: 8000, today: s)
    }()
}
