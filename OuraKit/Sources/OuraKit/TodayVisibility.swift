// What Today and the widget show. Each item can be shown always, only from noon (so a poor
// score doesn't greet you in the morning), or never. Hiding only changes what is shown: the data
// is still recorded and still counts toward readiness.
import Foundation

public enum TodayItem: String, Codable, CaseIterable, Identifiable {
    case readiness, steps, rides, heartRate, sleep, hrv, restingHR, spo2, breathing, skinTemp, battery
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .readiness: "Readiness"
        case .steps: "Steps and calories"
        case .rides: "Rides and workouts"
        case .heartRate: "Heart rate"
        case .hrv: "HRV"
        case .restingHR: "Resting heart rate"
        case .spo2: "Blood oxygen"
        case .sleep: "Sleep"
        case .breathing: "Breathing rate"
        case .skinTemp: "Skin temperature"
        case .battery: "Ring battery"
        }
    }
}

public enum ShowWhen: String, Codable, CaseIterable, Identifiable {
    case always, fromNoon, never
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .always: "Always"
        case .fromNoon: "From noon"
        case .never: "Never"
        }
    }
}

public struct TodayVisibility: Codable, Equatable {
    /// Items not listed are shown always.
    public var rules: [TodayItem: ShowWhen]

    public init(rules: [TodayItem: ShowWhen] = [:]) { self.rules = rules }

    public subscript(item: TodayItem) -> ShowWhen {
        get { rules[item] ?? .always }
        set { rules[item] = newValue == .always ? nil : newValue }
    }

    public func shows(_ item: TodayItem, at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        switch self[item] {
        case .always: true
        case .never: false
        case .fromNoon: calendar.component(.hour, from: date) >= 12
        }
    }

    /// The card a readiness contributor belongs to, so hiding that card also hides its row.
    public static func item(forContributor name: String) -> TodayItem? {
        switch name {
        case "HRV balance": .hrv
        case "Previous night", "Sleep balance": .sleep
        case "Resting heart rate", "Recovery index": .restingHR
        case "Body temperature": .skinTemp
        case "Previous day activity", "Activity balance": .steps
        default: name.lowercased().hasPrefix("sleep") ? .sleep : nil
        }
    }

    /// Whether any item waits for noon (the widget then needs a timeline entry at noon).
    public var hasNoonRule: Bool { rules.values.contains(.fromNoon) }
}
