// The app's signature piece: the last 24 hours on one clock face. Midnight is at the top and noon
// at the bottom, so the night sits across the top and the day runs down the right and back up the
// left. Inner ring: when you were asleep. Outer bars: how active each quarter hour was. A brass
// hand marks now. Today, both Home Screen widgets and the Lock Screen draw this same dial.
//
// Only the last 24 hours are drawn: a 22:30 bedtime last night fades out as tonight's 22:30
// arrives, so it can never be read as tonight.
import OuraKit
import SwiftUI

/// What the dial draws, in turns of the clock (0 = midnight at the top, 0.25 = 06:00, clockwise).
/// A start before midnight is negative.
struct DayDialData: Equatable {
    struct Arc: Equatable {
        var start: Double
        var length: Double
    }

    var asleep: [Arc] = []
    /// Bedtime to getting up; the gaps in `asleep` inside it are the times awake.
    var inBed: Arc?
    /// 0 to 1 for each quarter hour from midnight; empty when there is no activity to draw.
    var effort: [Double] = []
    var now: Double = 0

    var isEmpty: Bool { asleep.isEmpty && inBed == nil && !effort.contains { $0 > 0 } }

    init() {}

    init(day: DaySummary, now: Date, sleep showSleep: Bool = true, activity showActivity: Bool = true,
         calendar: Calendar = .current) {
        // By the wall clock (`DialClock`), so on the days the clocks change the hand still points
        // at the time the phone shows.
        func turn(_ d: Date) -> Double { DialClock.turn(d, day: now, calendar: calendar) }
        self.now = turn(now)
        // One turn of the dial back from now, by the calendar (23 or 25 hours on the change days).
        let oldest = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        func arc(_ a: Date, _ b: Date) -> Arc? {
            let s = max(a, oldest), e = min(b, now)
            guard e > s else { return nil }
            let start = turn(s), length = turn(e) - start
            return length > 0 ? Arc(start: start, length: length) : nil
        }
        if showSleep {
            if let n = day.sleep {
                inBed = arc(n.bedStart, n.bedEnd)
                asleep = n.segments.filter(\.asleep).compactMap { arc($0.start, $0.start.addingTimeInterval($0.minutes * 60)) }
            } else if let b = day.bedtime {
                // A night from before the ring's movement records: only the time in bed is known.
                inBed = arc(b.start, b.end)
            }
        }
        if showActivity, let line = day.activity?.timeline, calendar.isDate(day.day, inSameDayAs: now) {
            // Against the day's own busiest quarter hour, but never less than a gentle walk (12 kcal),
            // so a day at a desk doesn't draw as a day of full bars. Square root: small efforts stay visible.
            let top = max(line.max() ?? 0, 12)
            effort = line.map { max(0, $0 / top).squareRoot() }
        }
    }
}

/// The dial's colours. `theme` in the app and Home Screen widgets; `mono` where the system
/// recolours everything (Lock Screen, tinted Home Screen), so the layers differ by weight alone.
struct DayDialInk {
    var sleep: Color
    var activity: Color
    var hand: Color
    var tick: Color
    var track: Color
    var label: Color

    static let theme = DayDialInk(sleep: Theme.sleep, activity: Theme.activity, hand: Theme.accent,
                                  tick: Theme.inkTertiary, track: Theme.hairline, label: Theme.inkSecondary)
    static let mono = DayDialInk(sleep: .white, activity: .white.opacity(0.8), hand: .white,
                                 tick: .white.opacity(0.45), track: .white.opacity(0.2), label: .white.opacity(0.7))
}

enum DayDialDetail {
    /// Today: hour ticks, quarter-hour bars, labels at midnight, 6, noon and 18.
    case full
    /// A Home Screen widget: half-hour bars, four ticks.
    case compact
    /// A Lock Screen circle: hourly bars, no ticks.
    case glyph
}

struct DayDial<Center: View>: View {
    let data: DayDialData
    var detail: DayDialDetail = .full
    var ink: DayDialInk = .theme
    /// Draw the day in on first appearance (never in a widget, never under Reduce Motion).
    var drawsIn = false
    /// A light circling the bezel while the ring is being read.
    var busy = false
    @ViewBuilder var center: Center
    @State private var reveal = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = drawsIn && !reduceMotion ? reveal : 1
        ZStack {
            if busy && !reduceMotion {
                // One turn every 2 seconds, on the track the activity bars stand on.
                TimelineView(.animation) { ctx in
                    DayDialFace(data: data, reveal: shown, detail: detail, ink: ink,
                                comet: ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2)
                }
            } else {
                DayDialFace(data: data, reveal: shown, detail: detail, ink: ink)
            }
            center
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear {
            guard drawsIn, reveal == 0 else { return }
            withAnimation(.easeInOut(duration: 1.1).delay(0.15)) { reveal = 1 }
        }
    }
}

extension DayDial where Center == EmptyView {
    init(data: DayDialData, detail: DayDialDetail = .full, ink: DayDialInk = .theme) {
        self.init(data: data, detail: detail, ink: ink) { EmptyView() }
    }
}

/// The drawing itself. `reveal` runs 0 to 1: a sweep from bedtime round to now.
private struct DayDialFace: View, Animatable {
    var data: DayDialData
    var reveal: Double
    var detail: DayDialDetail
    var ink: DayDialInk
    /// Where the syncing light is, in turns; nil when nothing is being read.
    var comet: Double? = nil

    var animatableData: Double {
        get { reveal }
        set { reveal = newValue }
    }

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let full = detail == .full
            let R = min(size.width, size.height) / 2 - (full ? 16 : 0)
            func point(_ turn: Double, _ r: CGFloat) -> CGPoint {
                let a = turn * 2 * .pi - .pi / 2
                return CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
            }
            func arc(_ start: Double, _ length: Double, _ r: CGFloat) -> Path {
                var p = Path()
                p.addArc(center: c, radius: r, startAngle: .radians(start * 2 * .pi - .pi / 2),
                         endAngle: .radians((start + length) * 2 * .pi - .pi / 2), clockwise: false)
                return p
            }
            func line(_ turn: Double, _ r0: CGFloat, _ r1: CGFloat) -> Path {
                var p = Path()
                p.move(to: point(turn, r0)); p.addLine(to: point(turn, r1))
                return p
            }

            // Where each layer sits, as shares of the radius.
            let barBase = R * (full ? 0.74 : detail == .compact ? 0.74 : 0.74)
            let barMax = R * (full ? 0.19 : detail == .compact ? 0.24 : 0.26)
            let sleepR = R * (full ? 0.64 : detail == .compact ? 0.60 : 0.56)
            let sleepW = R * (full ? 0.075 : detail == .compact ? 0.11 : 0.14)

            // The sweep: from bedtime (or midnight) round to now.
            let origin = min(data.inBed?.start ?? data.asleep.first?.start ?? 0, 0)
            let edge = origin + reveal * max(data.now - origin, 0.25)

            // Bezel: an hour tick each hour, longer at midnight, 6, noon and 18.
            if detail != .glyph {
                for h in 0..<24 where full || h % 6 == 0 {
                    let major = h % 6 == 0
                    ctx.stroke(line(Double(h) / 24, R - (major ? (full ? 7 : 3) : 4), R),
                               with: .color(major ? ink.tick : ink.tick.opacity(0.55)), lineWidth: major ? 1.5 : 1)
                }
            }
            if full {
                let h12 = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current)?.contains("a") ?? false
                let labels: [(Double, Text)] = [
                    (0, Text(Image(systemName: "moon.fill"))), (0.25, Text(h12 ? "6a" : "06")),
                    (0.5, Text(Image(systemName: "sun.max.fill"))), (0.75, Text(h12 ? "6p" : "18")),
                ]
                for (turn, text) in labels {
                    ctx.draw(text.font(.system(size: 10, weight: .medium)).foregroundStyle(ink.label), at: point(turn, R + 10))
                }
            }

            // Activity: one bar per quarter hour (fewer where the dial is small), growing outward.
            ctx.stroke(arc(0, 1, barBase - (full ? 3 : 2)), with: .color(ink.track), lineWidth: 1)
            let per = full ? 1 : detail == .compact ? 2 : 4
            let slots = data.effort.count / per
            if slots > 0 {
                let width = max(1.5, 2 * .pi * barBase / CGFloat(slots) * 0.56)
                for i in 0..<slots {
                    let v = data.effort[(i * per)..<(i * per + per)].max() ?? 0
                    let turn = (Double(i) + 0.5) / Double(slots)
                    // Nothing is drawn for the time in bed: turning over isn't activity, and the
                    // night belongs to the sleep ring.
                    if let bed = data.inBed, turn > bed.start, turn < bed.start + bed.length { continue }
                    guard v > 0.05, turn <= edge else { continue }
                    let grown = min(1, (edge - turn) / 0.05)
                    ctx.stroke(line(turn, barBase, barBase + max(0.5, barMax * v * grown)), with: .color(ink.activity),
                               style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
            }

            // Sleep: a quiet ring for the time in bed, solid where asleep.
            ctx.stroke(arc(0, 1, sleepR), with: .color(ink.track), lineWidth: 1)
            if let bed = data.inBed, edge > bed.start {
                ctx.stroke(arc(bed.start, min(bed.length, edge - bed.start), sleepR), with: .color(ink.sleep.opacity(0.28)),
                           style: StrokeStyle(lineWidth: sleepW, lineCap: .round))
            }
            for a in data.asleep where edge > a.start {
                ctx.stroke(arc(a.start, min(a.length, edge - a.start), sleepR), with: .color(ink.sleep),
                           style: StrokeStyle(lineWidth: sleepW, lineCap: a.length > 0.004 ? .round : .butt))
            }

            // Syncing: a light with a fading tail, circling the bars' track.
            if let comet {
                for i in 0..<8 {
                    ctx.stroke(arc(comet - Double(i) * 0.012, 0.012, barBase - (full ? 3 : 2)),
                               with: .color(ink.hand.opacity(1 - Double(i) / 8)),
                               style: StrokeStyle(lineWidth: full ? 3 : 1.5, lineCap: i == 0 ? .round : .butt))
                }
            }

            // Now.
            let shown = min(1, max(0, (reveal - 0.8) / 0.2))
            if shown > 0 {
                var hand = ctx
                hand.opacity = shown
                hand.stroke(line(data.now, sleepR - sleepW / 2 - 3, R), with: .color(ink.hand),
                            style: StrokeStyle(lineWidth: full ? 1.5 : 1.2, lineCap: .round))
                let dot = full ? 3.0 : 2.0, p = point(data.now, R)
                hand.fill(Path(ellipseIn: CGRect(x: p.x - dot, y: p.y - dot, width: dot * 2, height: dot * 2)), with: .color(ink.hand))
            }
        }
    }
}
