// What the Lock Screen and Home Screen widgets draw. Shared with the app, which shows the same
// views in its screenshot gallery (launch argument -shot widgets), so a widget can be looked at
// without placing it on a Lock Screen. The timeline provider and the widget configurations are
// in Widget/RingWidget.swift.
import OuraKit
import SwiftUI
import WidgetKit

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    var summary: DaySummary { snapshot?.summary(at: date) ?? .empty(Calendar.current.startOfDay(for: date)) }
    var stale: Bool { snapshot?.isStale(at: date) ?? true }
    /// Settings in the app can hide items, some only until noon.
    func shows(_ item: TodayItem) -> Bool { snapshot?.visibility?.shows(item, at: date) ?? true }
    /// The last 24 hours for the dial, leaving out what the app's settings hide.
    func dial(sleep: Bool = true) -> DayDialData {
        DayDialData(day: summary, now: date, sleep: sleep && shows(.sleep), activity: shows(.steps))
    }
    /// The readiness score, when there is one and it isn't hidden.
    var score: Int? { shows(.readiness) ? summary.readiness?.score : nil }
}

private func asleep(_ s: DaySummary) -> String {
    guard let m = s.sleep?.asleepMinutes ?? s.sleepMinutes.value, m.isFinite else { return "–" }
    let mins = Int(m.rounded())
    return "\(mins / 60)h \(String(format: "%02d", mins % 60))"
}

private func num(_ m: Metric) -> String {
    guard let v = m.value, v.isFinite else { return "–" }
    return Int(v.rounded()).formatted()
}

private func num(_ m: Metric?) -> String { m.map(num) ?? "–" }

/// The widgets lead with active calories (ring, Apple Watch and iPhone merged, each minute once);
/// the total, resting included, is in the app and second in the roomier widgets.
private func calories(_ s: DaySummary) -> (value: String, label: String) {
    (num(s.activeCalories), "active kcal")
}

/// "1,985 total kcal" when the profile allows a total, else nil.
private func totalCalories(_ s: DaySummary) -> String? {
    guard let t = s.totalCalories, t.value != nil else { return nil }
    return "\(num(t)) total"
}

/// Miles where the region uses them, else kilometres.
private func distance(_ m: Metric?) -> String {
    guard let v = m?.value, v.isFinite else { return "–" }
    let us = Locale.current.measurementSystem == .us
    return (v / (us ? 1609.344 : 1000)).formatted(.number.precision(.fractionLength(1))) + (us ? " mi" : " km")
}

/// The clock that marks values older than 3 hours, with words for VoiceOver (it read "clock").
private let staleWords = "not synced for over 3 hours"
private func staleClock() -> some View { Image(systemName: "clock").accessibilityLabel(staleWords) }

private func compact(_ v: Double) -> String { v >= 1000 ? String(format: "%.1fk", v / 1000) : String(Int(v.rounded())) }

struct CircularView: View {
    let entry: Entry
    var body: some View {
        if entry.shows(.steps) {
            // The day's dial with the step count in the middle (until build 15 a plain goal gauge).
            ZStack {
                AccessoryWidgetBackground()
                DayDial(data: entry.dial(), detail: .glyph, ink: .mono) {
                    VStack(spacing: -1) {
                        Text(entry.summary.steps.value.map(compact) ?? "–")
                            .font(.system(size: 15, weight: .semibold, design: .rounded)).minimumScaleFactor(0.6).lineLimit(1)
                        Image(systemName: entry.stale ? "clock" : "figure.walk").font(.system(size: 8, weight: .semibold))
                            .accessibilityHidden(true)   // the widget's label says it (the in-app gallery still read "clock")
                    }
                    .frame(maxWidth: 30)
                }
                .padding(3)
            }
            .widgetAccentable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(num(entry.summary.steps)) steps" + (entry.stale ? ", \(staleWords)" : ""))
        } else if entry.shows(.battery) {
            Gauge(value: entry.summary.battery.value ?? 0, in: 0...100) {
                Image(systemName: "battery.100percent")
            } currentValueLabel: {
                Text(num(entry.summary.battery))
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .widgetAccentable()
        } else {
            Image(systemName: "circle.circle").font(.title2).widgetAccentable()
        }
    }
}

struct RectangularView: View {
    let entry: Entry
    var body: some View {
        let s = entry.summary
        let kcal = calories(s)
        let second = (entry.shows(.steps) ? ["\(kcal.value) \(kcal.label)"] : []) + (entry.shows(.hrv) ? ["HRV \(num(s.hrv))"] : [])
        let third = (entry.shows(.heartRate) ? ["HR \(num(s.heartRate))"] : []) + (entry.shows(.battery) ? ["ring \(num(s.battery))%"] : [])
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: entry.shows(.steps) ? "figure.walk" : "circle.circle")
                Text(entry.shows(.steps) ? "\(num(s.steps)) steps" : "Local Ring").font(.headline)
                if entry.stale { staleClock().font(.caption2) }
            }
            .widgetAccentable()
            if !second.isEmpty { Text(second.joined(separator: " · ")) }
            if !third.isEmpty { Text(third.joined(separator: " · ")).foregroundStyle(.secondary) }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InlineView: View {
    let entry: Entry
    var body: some View {
        let parts = (entry.shows(.steps) ? ["\(num(entry.summary.steps)) steps"] : [])
            + (entry.shows(.hrv) ? ["HRV \(num(entry.summary.hrv))"] : [])
        Text("\(entry.stale ? "⏱ " : "")\(parts.isEmpty ? "Local Ring" : parts.joined(separator: " · "))")
    }
}

/// A number over its label, for the foot of a Home Screen widget.
private struct Figure: View {
    let value: String
    let label: String
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(value).font(.system(size: 19, weight: .regular, design: .serif)).monospacedDigit()
                .minimumScaleFactor(0.7).lineLimit(1).foregroundStyle(Theme.ink)
            Text(label).font(.caption2).foregroundStyle(Theme.inkSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The dial for a Home Screen widget, with the readiness score (or time asleep) in the middle.
/// In the tinted and clear Home Screen modes the system recolours it, so it switches to one tone.
private struct WidgetDial: View {
    let entry: Entry
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        DayDial(data: entry.dial(), detail: .compact, ink: mode == .fullColor ? .theme : .mono) {
            VStack(spacing: -2) {
                if let score = entry.score {
                    Text("\(score)").font(.system(size: 26, weight: .regular, design: .serif)).monospacedDigit()
                } else if entry.shows(.sleep), entry.summary.sleepMinutes.value != nil || entry.summary.sleep != nil {
                    Text(asleep(entry.summary)).font(.system(size: 17, weight: .regular, design: .serif)).monospacedDigit()
                } else if entry.stale {
                    staleClock().font(.footnote)
                }
            }
            .foregroundStyle(Theme.ink)
            .minimumScaleFactor(0.6).lineLimit(1)
            .frame(maxWidth: 44)
        }
        .widgetAccentable()
    }
}

struct SmallView: View {
    let entry: Entry
    var body: some View {
        let s = entry.summary
        VStack(spacing: 6) {
            WidgetDial(entry: entry)
                .overlay(alignment: .topTrailing) {
                    if entry.stale { staleClock().font(.caption2).foregroundStyle(Theme.inkSecondary).offset(x: 18) }
                }
            if entry.shows(.steps) {
                HStack(alignment: .top) {
                    Figure(value: calories(s).value, label: "active kcal")
                    Spacer(minLength: 4)
                    Figure(value: num(s.steps), label: "steps", alignment: .trailing)
                }
            } else {
                HStack(alignment: .top) {
                    if entry.shows(.hrv) { Figure(value: num(s.hrv), label: "ms HRV") }
                    Spacer(minLength: 4)
                    if entry.shows(.heartRate) { Figure(value: num(s.heartRate), label: "bpm", alignment: .trailing) }
                }
            }
        }
        .containerBackground(Theme.background, for: .widget)
        .accessibilityElement(children: .combine)
    }
}

/// The wide Home Screen widget: the dial, and its three layers as numbers beside it.
struct MediumView: View {
    let entry: Entry
    var body: some View {
        let s = entry.summary
        HStack(spacing: 18) {
            WidgetDial(entry: entry)
            VStack(alignment: .leading, spacing: 5) {
                if entry.shows(.sleep) { row(asleep(s), s.sleep == nil ? "in bed" : "asleep", Theme.sleep) }
                if entry.shows(.steps) {
                    row(calories(s).value, "active kcal", Theme.activity)
                    row(num(s.steps), "steps", Theme.activity)
                }
                let vitals = (entry.shows(.hrv) ? ["HRV \(num(s.hrv))"] : []) + (entry.shows(.heartRate) ? ["\(num(s.heartRate)) bpm"] : [])
                    + (entry.shows(.battery) ? ["ring \(num(s.battery))%"] : [])
                if !vitals.isEmpty || entry.stale {
                    HStack(spacing: 4) {
                        if entry.stale { staleClock() }
                        Text(vitals.isEmpty ? "Not synced lately" : vitals.joined(separator: " · ")).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .font(.caption2).monospacedDigit().foregroundStyle(Theme.inkSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .containerBackground(Theme.background, for: .widget)
    }

    private func row(_ value: String, _ unit: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Capsule().fill(color).frame(width: 3, height: 14).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                .widgetAccentable()
            Text(value).font(.system(size: 21, weight: .regular, design: .serif)).monospacedDigit().foregroundStyle(Theme.ink)
                .minimumScaleFactor(0.7).lineLimit(1)
            Text(unit).font(.caption).foregroundStyle(Theme.inkSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct RingWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: Entry
    var body: some View {
        switch family {
        case .accessoryCircular: CircularView(entry: entry).containerBackground(.clear, for: .widget)
        case .accessoryRectangular: RectangularView(entry: entry).containerBackground(.clear, for: .widget)
        case .accessoryInline: InlineView(entry: entry).containerBackground(.clear, for: .widget)
        case .systemMedium: MediumView(entry: entry)
        default: SmallView(entry: entry)
        }
    }
}

// MARK: Activity

/// The day's activity on its own: active calories, steps, total calories, distance and active
/// time, from the ring, the Watch and the iPhone together (each minute counted once).
struct ActivityRectangularView: View {
    let entry: Entry
    var body: some View {
        let s = entry.summary, kcal = calories(s)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: "flame.fill")
                Text("\(kcal.value) \(kcal.label)").font(.headline)
                if entry.stale { staleClock().font(.caption2) }
            }
            .widgetAccentable()
            Text(["\(num(s.steps)) steps", totalCalories(s).map { "\($0) kcal" }].compactMap { $0 }.joined(separator: " · "))
            Text("\(distance(s.distance)) · \(num(s.activeMinutes)) min active").foregroundStyle(.secondary)
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ActivityCircularView: View {
    let entry: Entry
    var body: some View {
        let v = entry.summary.activeCalories.value
        ZStack {
            AccessoryWidgetBackground()
            // The day's activity round the edge (no sleep ring: this one is about the day).
            DayDial(data: entry.dial(sleep: false), detail: .glyph, ink: .mono) {
                VStack(spacing: -1) {
                    Text(v.map(compact) ?? "–").font(.system(size: 15, weight: .semibold, design: .rounded))
                        .minimumScaleFactor(0.6).lineLimit(1)
                    Image(systemName: entry.stale ? "clock" : "flame.fill").font(.system(size: 8, weight: .semibold))
                        .accessibilityHidden(true)   // the widget's label says it
                }
                .frame(maxWidth: 30)
            }
            .padding(3)
        }
        .widgetAccentable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(num(entry.summary.activeCalories)) active calories" + (entry.stale ? ", \(staleWords)" : ""))
    }
}

/// Two numbers the same size, active calories and steps, with the day's dial in the corner. (Until
/// build 28 it also listed total calories, distance and active time, which was too crowded
/// to read at this size; the Lock Screen rectangle and the app still have them.)
struct ActivitySmallView: View {
    let entry: Entry
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let s = entry.summary, kcal = calories(s)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                figure(kcal.value, kcal.label)
                Spacer(minLength: 4)
                DayDial(data: entry.dial(sleep: false), detail: .glyph, ink: mode == .fullColor ? .theme : .mono) {
                    if entry.stale { staleClock().font(.caption2).foregroundStyle(Theme.inkSecondary) }
                }
                .frame(width: 40, height: 40)
                .widgetAccentable()
            }
            Spacer(minLength: 0)
            figure(num(s.steps), "steps")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(Theme.background, for: .widget)
    }

    private func figure(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.system(size: 30, weight: .regular, design: .serif)).monospacedDigit()
                .minimumScaleFactor(0.6).lineLimit(1).foregroundStyle(Theme.ink)
            Text(label).font(.caption2).foregroundStyle(Theme.inkSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ActivityWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: Entry
    var body: some View {
        if !entry.shows(.steps) {
            // Hidden in the app's Today settings: say so rather than show it.
            Label("Activity hidden", systemImage: "eye.slash").font(.caption)
                .containerBackground(family == .systemSmall ? Theme.background : .clear, for: .widget)
        } else {
            switch family {
            case .accessoryCircular: ActivityCircularView(entry: entry).containerBackground(.clear, for: .widget)
            case .accessoryRectangular: ActivityRectangularView(entry: entry).containerBackground(.clear, for: .widget)
            case .accessoryInline:
                // One short line beside the date: "active kcal" cut the steps off on the Duo.
                let start = "\(entry.stale ? "⏱ " : "")\(calories(entry.summary).value)", steps = num(entry.summary.steps)
                ViewThatFits(in: .horizontal) {
                    Text("\(start) kcal · \(steps) steps")
                    Text("\(start) cal · \(steps) steps")
                    Text("\(start) · \(steps) steps")
                }
                .containerBackground(.clear, for: .widget)
            default: ActivitySmallView(entry: entry)
            }
        }
    }
}

