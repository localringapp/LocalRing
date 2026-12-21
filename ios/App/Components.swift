// The building blocks every screen shares: section labels, the bezel dial, meters, a number with
// its unit, and the caption that says how far to trust a value.
import OuraKit
import SwiftUI

/// The heading of a section, with an optional accessory on the right. A serif heading in ink.
/// With a `link` the heading is a button with a small chevron: on Today it opens that metric's
/// history in Trends, one tap instead of a tab switch and a scroll.
struct SectionLabel<Trailing: View>: View {
    let title: String
    var link: (() -> Void)? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let link {
                Button(action: link) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        heading
                        Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(Theme.inkTertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .accessibilityHint("Opens its history in Trends")
            } else {
                heading
            }
            Spacer(minLength: 8)
            trailing
        }
    }

    private var heading: some View {
        Text(title)
            .font(.system(.title3, design: .serif, weight: .medium))
            .foregroundStyle(Theme.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

extension SectionLabel where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// A watch-bezel dial: 60 tick marks round the edge and an arc for progress, with anything in the middle.
struct Dial<Center: View>: View {
    /// 0 to 1; nil leaves the track empty.
    var progress: Double?
    var color: Color
    var lineWidth: CGFloat = 9
    @ViewBuilder var center: Center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let d = max(0, min(geo.size.width, geo.size.height))
            let inset = d * 0.11
            ZStack {
                Canvas { ctx, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2), r = min(size.width, size.height) / 2
                    for i in 0..<60 {
                        let major = i % 5 == 0
                        let a = Double(i) / 60 * 2 * .pi - .pi / 2
                        let outer = r - 1, inner = r - (major ? d * 0.055 : d * 0.03)
                        var p = Path()
                        p.move(to: CGPoint(x: c.x + cos(a) * inner, y: c.y + sin(a) * inner))
                        p.addLine(to: CGPoint(x: c.x + cos(a) * outer, y: c.y + sin(a) * outer))
                        ctx.stroke(p, with: .color(major ? Theme.inkTertiary : Theme.hairline), lineWidth: major ? 1.5 : 1)
                    }
                }
                Circle().stroke(color.opacity(0.15), lineWidth: lineWidth).padding(inset)
                Circle()
                    .trim(from: 0, to: max(0.0001, min(progress ?? 0, 1)))
                    .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(inset)
                    .opacity((progress ?? 0) > 0 ? 1 : 0)
                center
            }
            .frame(width: d, height: d)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
        .animation(Theme.Motion.when(reduceMotion, Theme.Motion.settle), value: progress)
    }
}

/// A thin bar filled toward a target.
struct Meter: View {
    var value: Double
    var color: Color
    var height: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.raised)
                Capsule().fill(color)
                    .frame(width: max(height, geo.size.width * min(max(value, 0), 1)))
                    .opacity(value > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .animation(Theme.Motion.when(reduceMotion, Theme.Motion.settle), value: value)
    }
}

/// A big serif number with its unit beside it; a missing value shows a dash, never 0.
struct ValueText: View {
    let text: String
    var unit: String? = nil
    var size: CGFloat = Theme.Size.lead
    var missing = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            Text(text)
                .numeral(size)
                .foregroundStyle(missing ? Theme.inkTertiary : Theme.ink)
                .contentTransition(.numericText())
            if let unit, !missing {
                Text(unit).font(.subheadline).foregroundStyle(Theme.inkSecondary)
            }
        }
    }
}

/// "7h 12m" with the letters smaller than the numbers.
struct DurationText: View {
    let minutes: Double?
    var size: CGFloat = Theme.Size.lead

    var body: some View {
        if let minutes, minutes.isFinite {
            let m = Int(minutes.rounded())
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.hair) {
                Text("\(m / 60)").numeral(size)
                Text("h").font(.subheadline).foregroundStyle(Theme.inkSecondary)
                Text(String(format: "%02d", m % 60)).numeral(size).padding(.leading, Theme.Space.xs)
                Text("m").font(.subheadline).foregroundStyle(Theme.inkSecondary)
            }
            .foregroundStyle(Theme.ink)
        } else {
            Text("–").numeral(size).foregroundStyle(Theme.inkTertiary)
        }
    }
}

/// A day for the dial where there is none to show yet (the welcome screen): a night's sleep, a
/// morning walk, a workout after lunch.
extension DayDialData {
    static var sample: DayDialData {
        var d = DayDialData()
        d.inBed = Arc(start: -0.06, length: 0.335)
        d.asleep = [Arc(start: -0.05, length: 0.12), Arc(start: 0.075, length: 0.09), Arc(start: 0.17, length: 0.1)]
        d.effort = (0..<96).map { (i: Int) -> Double in
            switch i {
            case 30...33: [0.5, 0.7, 0.6, 0.3][i - 30]
            case 36...50: [0.15, 0.1, 0.25, 0.1, 0.2][i % 5]
            case 52...55: [0.8, 1, 0.9, 0.6][i - 52]
            case 56...66: [0.2, 0.1, 0.3, 0.15][i % 4]
            default: 0
            }
        }
        d.now = 0.7
        return d
    }
}

/// One quiet line under a value: what a missing value waits for, or the detail that goes with
/// it. (It used to add "estimate" to every unchecked value, which put the word on nearly every
/// panel; Ring, About says once which numbers are estimates.)
struct TrustCaption: View {
    let metric: Metric
    var detail: String? = nil

    var body: some View {
        let parts: [String] = {
            switch metric.status {
            case .confirmed, .unconfirmed: return [detail].compactMap { $0 }
            case .pending: return [metric.note ?? "waiting for data"]
            }
        }()
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(Theme.inkSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One part of a score: its name and score, what was measured under it, and a thin bar. (The
/// measurement used to share the name's line and shrank to fit; long ones were hard to read.)
struct ScorePartRow: View {
    let name: String
    let score: Double
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.subheadline).foregroundStyle(Theme.ink)
                Spacer(minLength: Theme.Space.s)
                Text("\(Int(score.rounded()))").font(.system(.subheadline, design: .serif)).monospacedDigit()
                    .foregroundStyle(Theme.inkSecondary)
            }
            Meter(value: score / 100, color: Theme.band(score), height: 4)
            Text(detail).font(.caption).foregroundStyle(Theme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name): \(detail), \(Int(score.rounded())) out of 100")
    }
}

/// "What goes into it": the parts of a score behind a disclosure.
struct ScoreParts: View {
    let parts: [(name: String, score: Double, detail: String)]
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(Theme.Motion.when(reduceMotion, Theme.Motion.quick)) { expanded.toggle() }
        } label: {
            HStack {
                Text(expanded ? "Hide what goes into it" : "What goes into it")
                Spacer()
                Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .sensoryFeedback(.selection, trigger: expanded)
        if expanded {
            VStack(spacing: Theme.Space.l) {
                ForEach(parts, id: \.name) { ScorePartRow(name: $0.name, score: $0.score, detail: $0.detail) }
            }
            .transition(.opacity)
        }
    }
}

/// The small round button that starts an on-demand measurement.
struct MeasureButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Measure", systemImage: "waveform.path")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
        }
        .glassButton()
        .controlSize(.small)
    }
}

/// The heading of a section in a settings list, in the same serif face and ink as a panel's
/// heading, so Today's cards and the Ring tab's lists read as one app.
struct SettingsHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(.headline, design: .serif, weight: .medium))
            .foregroundStyle(Theme.ink)
            .textCase(nil)
            .padding(.bottom, Theme.Space.hair)
    }
}

/// A plain-language label and value row for detail sheets and settings.
struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(Theme.ink)
            Spacer(minLength: 12)
            Text(value).foregroundStyle(Theme.inkSecondary).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
