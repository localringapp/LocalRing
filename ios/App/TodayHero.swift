// The top of Today: the 24-hour dial with readiness in its centre, one sentence on why, the three
// numbers the dial's layers stand for, and the parts of the score behind a disclosure. Whatever
// Today's settings hide is left out of the dial and the numbers alike.
import OuraKit
import SwiftUI

struct TodayHero: View {
    @EnvironmentObject var model: RingModel
    let day: DaySummary
    /// nil when there is no score yet; ignored when `shows.readiness` is false.
    let readiness: Readiness?
    let shows: (readiness: Bool, sleep: Bool, activity: Bool)
    /// How wide the dial may grow: 330 in the iPhone column, more beside the page on a large display.
    var dial: CGFloat = 330
    /// The words and numbers stand beside the dial, not under it (a pane wider than tall).
    var beside = false
    /// Scroll Today to a section ("sleep", "activity").
    let jump: (String) -> Void
    @AppStorage("readinessExpanded") private var expanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Enough nights, but none to score this morning: last night is still coming in, or missing.
    private var waiting: Bool { readiness.map { $0.score == nil && $0.nights >= Readiness.minNights } ?? false }
    private var bandColor: Color { readiness?.score.map { Theme.band(Double($0)) } ?? Theme.ink }

    var body: some View {
        Group {
            if beside {
                HStack(spacing: Theme.Space.xxl) {
                    face
                    VStack(alignment: .leading, spacing: Theme.Space.m) { words; parts }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: Theme.Space.l) { face; words; parts }.padding(.bottom, Theme.Space.l)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var face: some View {
        // The hand moves on the minute; the layers only change when the data does.
        TimelineView(.everyMinute) { ctx in
            DayDial(data: DayDialData(day: day, now: ctx.date, sleep: shows.sleep, activity: shows.activity),
                    drawsIn: true, busy: model.busy != nil) { centre }
                .animation(Theme.Motion.quick, value: model.busy != nil)
        }
        .frame(maxWidth: dial)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    @ViewBuilder
    private var words: some View {
        if shows.readiness {
            VStack(alignment: beside ? .leading : .center, spacing: Theme.Space.xs) {
                Text(readiness?.band ?? (waiting ? "Not ready yet" : "Getting to know you"))
                    .serifTitle(.title2).foregroundStyle(bandColor)
                    .accessibilityAddTraits(.isHeader)
                Text(summary).font(.subheadline).foregroundStyle(Theme.inkSecondary)
                    .multilineTextAlignment(beside ? .leading : .center).fixedSize(horizontal: false, vertical: true)
                if let note = readiness?.note, readiness?.score != nil {
                    Text(note).font(.caption).foregroundStyle(Theme.inkSecondary)
                }
            }
            .padding(.horizontal, beside ? 0 : Theme.Space.m)
        }

        if shows.sleep || shows.activity { legend }
    }

    @ViewBuilder
    private var parts: some View {
        if shows.readiness, let parts = readiness?.contributors, !parts.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                ScoreParts(parts: parts.map { ($0.name, $0.score, $0.detail) }, expanded: $expanded)
            }
        }
    }

    // MARK: Centre

    /// The centre grows with a dial larger than the iPhone's, up to half again.
    private var grow: CGFloat { min(max(dial / 330, 1), 1.5) }

    @ViewBuilder
    private var centre: some View {
        VStack(spacing: 0) {
            if shows.readiness {
                if let score = readiness?.score {
                    Text("\(score)").numeral(Theme.Size.hero * grow).foregroundStyle(Theme.ink).contentTransition(.numericText())
                    Text("Readiness").font(.caption).foregroundStyle(Theme.inkSecondary)
                } else if waiting {
                    Text("–").numeral(Theme.Size.lead * grow).foregroundStyle(Theme.inkSecondary)
                    Text("Readiness").font(.caption).foregroundStyle(Theme.inkSecondary)
                } else {
                    Text("\(readiness?.nights ?? 0)").numeral(Theme.Size.lead * grow).foregroundStyle(Theme.ink)
                    Text("of \(Readiness.minNights) nights").font(.caption).foregroundStyle(Theme.inkSecondary)
                }
            } else if shows.sleep {
                DurationText(minutes: day.sleep?.asleepMinutes ?? day.sleepMinutes.value, size: Theme.Size.panel * grow)
                Text(day.sleep == nil ? "in bed" : "asleep").font(.caption).foregroundStyle(Theme.inkSecondary)
            } else {
                Text(Format.value(day.steps)).numeral(Theme.Size.panel * grow).foregroundStyle(Theme.ink)
                Text("steps").font(.caption).foregroundStyle(Theme.inkSecondary)
            }
        }
        // The centre is a disc about half the dial wide, so its text stops growing at the largest
        // standard size; the same words are read out in full below and by VoiceOver.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .minimumScaleFactor(0.6)
        .lineLimit(1)
        .frame(maxWidth: 140 * grow)
    }

    // MARK: Legend

    /// The dial's layers as numbers. Each cell jumps to its section below.
    private var legend: some View {
        Group {
            // Three across; one under another once the text is at an accessibility size.
            if beside {
                VStack(alignment: .leading, spacing: 0) { cells(divided: false) }
            } else if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Space.m) { cells(divided: false) }
            } else {
                HStack(alignment: .top, spacing: 0) { cells(divided: true) }
            }
        }
        .padding(.vertical, beside ? 0 : Theme.Space.m)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private func cells(divided: Bool) -> some View {
        if shows.sleep {
            DialKey(title: day.sleep?.ongoing == true ? "Asleep so far" : day.sleep == nil ? "In bed" : "Asleep",
                    mark: .ring, color: Theme.sleep, row: beside, action: { jump("sleep") }) {
                DurationText(minutes: day.sleep?.asleepMinutes ?? day.sleepMinutes.value, size: Theme.Size.key)
            }
            if divided && shows.activity { divider }
        }
        if shows.activity {
            DialKey(title: "Active", mark: .bars, color: Theme.activity, row: beside, action: { jump("activity") }) {
                ValueText(text: Format.value(day.activeCalories), unit: "kcal", size: Theme.Size.key, missing: day.activeCalories.value == nil)
            }
            if divided { divider }
            DialKey(title: "Steps", mark: .none, color: Theme.activity, row: beside, action: { jump("activity") }) {
                ValueText(text: Format.value(day.steps), size: Theme.Size.key, missing: day.steps.value == nil)
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(Theme.hairline).frame(width: 1).padding(.vertical, Theme.Space.hair).padding(.horizontal, Theme.Space.m)
    }

    // MARK: Words

    /// One plain sentence: what's holding the score back, or that all is as usual.
    private var summary: String {
        guard let r = readiness else {
            return "Wear your ring tonight. A score appears after \(Readiness.minNights) nights and settles after \(Readiness.fullNights)."
        }
        guard r.score != nil else {
            if r.nights >= Readiness.minNights {
                return r.note == Readiness.waitingNote
                    ? "The rest of last night is still downloading from your ring. Your score appears when it's in."
                    : "No night from your ring yet. If you wore it, the score appears once it syncs."
            }
            return "It compares each night with your own usual. A score appears after \(Readiness.minNights) nights."
        }
        if let low = r.contributors.min(by: { $0.score < $1.score }), low.score < 70 {
            return "\(low.name) is holding it back: \(low.detail)."
        }
        return "Your recovery signals are in line with your usual."
    }

    /// The whole dial as one sentence for VoiceOver.
    private var spoken: String {
        var parts: [String] = []
        if shows.readiness {
            parts.append(readiness?.score.map { "Readiness \($0)" }
                         ?? (waiting ? "Readiness: not ready yet" : "Readiness: \(readiness?.nights ?? 0) of \(Readiness.minNights) nights so far"))
        }
        if shows.sleep, let n = day.sleep {
            parts.append("asleep \(SleepScoring.duration(n.asleepMinutes)), from \(n.bedStart.formatted(date: .omitted, time: .shortened)) to \(n.bedEnd.formatted(date: .omitted, time: .shortened))")
        }
        if shows.activity, day.steps.value != nil {
            parts.append("\(Format.value(day.steps)) steps and \(Format.value(day.activeCalories)) active calories so far")
        }
        return parts.isEmpty ? "The last 24 hours: nothing recorded yet" : "The last 24 hours. " + parts.joined(separator: ", ")
    }
}

/// One of the numbers under the dial, keyed to the layer that draws it.
private struct DialKey<Value: View>: View {
    enum Mark { case ring, bars, none }

    let title: String
    let mark: Mark
    let color: Color
    /// One line across, name then number, closed by a hairline.
    var row = false
    let action: () -> Void
    @ViewBuilder var value: Value

    var body: some View {
        Button(action: action) {
            Group {
                if row {
                    HStack(alignment: .firstTextBaseline) { name; Spacer(minLength: Theme.Space.s); value }
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) { name.frame(height: 12); value }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) { if row { Rectangle().fill(Theme.hairline).frame(height: 1) } }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the detail below")
    }

    private var name: some View {
        HStack(spacing: Theme.Space.xs) {
            switch mark {
            case .ring: Capsule().fill(color).frame(width: 12, height: 4)
            case .bars:
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach([5.0, 9, 6], id: \.self) { Capsule().fill(color).frame(width: 2.5, height: $0) }
                }
            case .none: EmptyView()
            }
            Text(title).font(row ? .subheadline : .caption).foregroundStyle(Theme.inkSecondary)
        }
    }
}

#if DEBUG
extension Readiness {
    static let demo = Readiness(score: 82, nights: 9, contributors: [
        .init(name: "Previous night", score: 78, detail: "sleep score 78, 7 h 5 m asleep"),
        .init(name: "Sleep balance", score: 84, detail: "7 h 10 m a night over 9 nights"),
        .init(name: "HRV balance", score: 92, detail: "54 ms lately, usually 50"),
        .init(name: "Resting heart rate", score: 70, detail: "58 bpm, usually 55"),
        .init(name: "Body temperature", score: 100, detail: "+0.1 °C from usual"),
        .init(name: "Recovery index", score: 85, detail: "low point 5.1 h before waking"),
        .init(name: "Previous day activity", score: 100, detail: "42 active min, usually 38"),
        .init(name: "Activity balance", score: 64, detail: "70 active min a day lately, usually 38"),
    ], note: "still learning: 9 of 14 nights")
}
#endif
