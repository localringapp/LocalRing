// The sheet behind the heart rate, HRV and blood oxygen cards: starts measuring as soon as it
// opens and shows the number live as the ring sends data. Done (or leaving the app) stops the
// ring; the latest value is saved to the card.
import OuraKit
import SwiftUI

struct MeasureSheet: View {
    @EnvironmentObject var model: RingModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let kind: MeasureKind

    private var current: Measurement? { model.measurement?.kind == kind ? model.measurement : nil }
    private var color: Color { Theme.color(kind) }

    var body: some View {
        NavigationStack {
            // The dial gives way on a short display (the Duo closed or folded, an iPhone on its side),
            // and the sheet scrolls if the words still don't fit.
            GeometryReader { geo in
                let side = min(270, max(180, geo.size.height - 290))
                ScrollView {
                    VStack(spacing: 22) {
                        if let m = current {
                            dial(m, side)
                            if let result = m.result {
                                Text(result).font(.callout).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
                                Button("Measure again") { model.measure(kind) }
                                    .glassButton(prominent: true).tint(color).controlSize(.large)
                            } else {
                                Text(m.phase).font(.footnote).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(.center)
                            }
                        } else if let err = model.lastError {
                            dial(nil, side)
                            Text(err).font(.callout).foregroundStyle(Theme.warning).multilineTextAlignment(.center)
                            Button("Try again") { model.measure(kind) }.glassButton(prominent: true).tint(color)
                        } else {
                            dial(nil, side)
                            Text(model.busy.map { "Finishing: \($0.lowercased())…" } ?? "Starting…")
                                .font(.footnote).foregroundStyle(Theme.inkSecondary)
                        }
                        Text("For personal wellness only. Accuracy hasn’t been clinically verified. Don’t use this reading for medical decisions.")
                            .font(.footnote).foregroundStyle(Theme.inkSecondary)
                            .multilineTextAlignment(.center)
                        Spacer(minLength: 0)
                        Text(kind.about).font(.footnote).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .card()
                    }
                    .padding()
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .displayColumn()
            .background { ScreenBackground(tint: color) }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            // One tap when a reading lands (or fails), so you can stop looking at the screen.
            .sensoryFeedback(trigger: current?.result) { _, new in new == nil ? nil : .success }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { model.stopMeasurement(close: true); dismiss() }
                }
            }
        }
        .onAppear { if current == nil { model.measure(kind) } }
        .onDisappear { if current?.result == nil { model.stopMeasurement(close: true) } }
        .onChange(of: phase) { _, p in
            if p == .background { model.stopMeasurement() }
            // Opened during a sync, the measurement only waited in line, and leaving the app
            // dropped it: back on screen with nothing started, start it again rather than sit
            // on "Starting…".
            else if p == .active, current == nil, model.lastError == nil { model.measure(kind) }
        }
    }

    /// The live number inside the bezel dial; a bright segment circles while the ring is measuring.
    private func dial(_ m: Measurement?, _ side: CGFloat) -> some View {
        let live = m != nil && m?.result == nil
        return ZStack {
            Dial(progress: m?.value != nil && !live ? 1 : nil, color: color, lineWidth: 6) {
                VStack(spacing: Theme.Space.hair) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                        Text(m?.value.map { "\(Int($0.rounded()))" } ?? "–")
                            .numeral(Theme.Size.live)
                            .foregroundStyle(m?.rough == true || m?.value == nil ? Theme.inkTertiary : Theme.ink)
                            .contentTransition(.numericText())
                            .animation(.default, value: m?.value)
                        Text(kind.unit).font(.title3).foregroundStyle(Theme.inkSecondary)
                    }
                    if m?.rough == true, m?.value != nil {
                        Text("rough").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                    }
                    if kind == .hrv, let bpm = m?.bpm {
                        Label("\(Int(bpm.rounded())) bpm", systemImage: "heart.fill").font(.footnote).foregroundStyle(Theme.inkSecondary)
                    }
                    if kind == .spo2, let latest = m?.latest {
                        Text("latest \(Int(latest.rounded()))%").font(.footnote).foregroundStyle(Theme.inkSecondary)
                    }
                    if let started = m?.started, m?.result == nil {
                        TimelineView(.periodic(from: started, by: 1)) { ctx in
                            Text(Duration.seconds(ctx.date.timeIntervalSince(started)).formatted(.time(pattern: .minuteSecond)))
                                .font(.footnote).monospacedDigit().foregroundStyle(Theme.inkSecondary)
                        }
                    }
                }
            }
            // The sweep: a short bright arc that turns while measuring.
            Circle()
                .trim(from: 0, to: 0.12)
                .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .padding(side * 0.11)
                .rotationEffect(.degrees(live ? 360 : 0))
                .animation(live ? .linear(duration: 2.4).repeatForever(autoreverses: false) : .default, value: live)
                .opacity(live ? 1 : 0)
        }
        .frame(width: side, height: side)
        .padding(.top, Theme.Space.xl)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(m?.value.map { "\(kind.title) \(Int($0.rounded())) \(kind.unit)" } ?? "\(kind.title), waiting for a reading")
    }
}

extension Theme {
    static func color(_ kind: MeasureKind) -> Color {
        switch kind {
        case .heartRate: heart
        case .hrv: hrv
        case .spo2: oxygen
        }
    }
}
