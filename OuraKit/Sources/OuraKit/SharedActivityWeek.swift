// Daily HealthKit totals, held only for the lifetime of the source viewer.
// These values must never enter the ring, training, widget or history tables.
import Foundation

public struct SharedActivityWeek: Sendable {
    public enum Metric: String, Sendable { case steps, energy }

    public struct Day: Identifiable, Sendable {
        public let id: Date
        public fileprivate(set) var steps: Double?
        public fileprivate(set) var energy: Double?
    }

    public struct Source: Identifiable, Sendable {
        public let id = UUID()
        public let name: String
        public fileprivate(set) var days: [Day]
    }

    public let start: Date
    public let end: Date
    private let calendar: Calendar
    private let days: [Day]
    private var grouped: [String: Source] = [:]

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.calendar = calendar
        let today = calendar.startOfDay(for: now)
        days = (0..<7).compactMap {
            calendar.date(byAdding: .day, value: -$0, to: today).map {
                Day(id: calendar.startOfDay(for: $0))
            }
        }
        start = days.last?.id ?? today
        end = now
    }

    // A displayed name needn't be unique. Keep the source identity private
    // and use a fresh view ID for each source, even when two names match.
    public var sources: [Source] {
        grouped.keys.sorted {
            let order = (grouped[$0]?.name ?? "").localizedCaseInsensitiveCompare(grouped[$1]?.name ?? "")
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }.compactMap { grouped[$0] }
    }

    /// One sum per source, metric and calendar day. HealthKit already computed
    /// the sum. A repeated callback can replace it but can never add it again.
    public mutating func record(_ metric: Metric, value: Double, startOfInterval day: Date,
                                sourceID: String, name: String) {
        guard value.isFinite, value >= 0, !sourceID.isEmpty, day >= start, day <= end,
              let index = days.firstIndex(where: { calendar.isDate($0.id, inSameDayAs: day) }) else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var source = grouped[sourceID] ?? Source(name: label.isEmpty ? "Health source" : label, days: days)
        switch metric {
        case .steps: source.days[index].steps = value
        case .energy: source.days[index].energy = value
        }
        grouped[sourceID] = source
    }
}
