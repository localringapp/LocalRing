// Lock Screen and Home Screen widgets: the ring summary, and the day's activity (active calories,
// steps, distance, active time) from the ring, Watch and iPhone together. They only read the
// snapshot the app writes after each sync; a missing value shows a dash, and data older than
// 3 hours gets a clock badge.
import OuraKit
import SwiftUI
import WidgetKit

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snapshot: .placeholder) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: Date(), snapshot: context.isPreview ? .placeholder : WidgetSnapshot.load()))
    }

    /// The app reloads timelines after every sync. Between syncs, entries at the stale point and
    /// at midnight let the widget mark old data and drop yesterday's totals on its own.
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let snap = WidgetSnapshot.load(), now = Date()
        // Every quarter hour, so the dial's hand keeps time between reloads.
        var dates = [now] + (1...4).map { now.addingTimeInterval(Double($0) * 900) }
        if let last = snap?.lastSync { dates.append(last.addingTimeInterval(3 * 3600 + 60)) }
        dates.append(Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))!)
        if snap?.visibility?.hasNoonRule == true {
            dates.append(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: now)!)
        }
        let entries = dates.filter { $0 >= now }.sorted().map { Entry(date: $0, snapshot: snap) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

struct ActivityWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RingActivity", provider: Provider()) { ActivityWidgetView(entry: $0).privacySensitive() }
            .configurationDisplayName("Activity")
            .description("Active calories, steps, distance and active time, from your ring, Apple Watch and iPhone together.")
            .supportedFamilies([.accessoryRectangular, .accessoryCircular, .accessoryInline, .systemSmall])
    }
}

@main
struct RingWidgets: WidgetBundle {
    var body: some Widget {
        RingWidget()
        ActivityWidget()
    }
}

struct RingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RingSummary", provider: Provider()) { RingWidgetView(entry: $0).privacySensitive() }
            .configurationDisplayName("Local Ring summary")
            .description("Your last 24 hours on one dial: sleep, activity and readiness.")
            .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .systemSmall, .systemMedium])
    }
}
