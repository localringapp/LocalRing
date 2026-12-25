import Charts
import OuraKit
import SwiftUI

// Today is one sheet, not a stack of cards: the 24-hour dial on top, then sections divided by
// hairlines. A section's heading opens its history in Trends.
struct TodayView: View {
    @EnvironmentObject var model: RingModel
    @EnvironmentObject var nav: Nav
    @State private var measuring: MeasureKind?
    @State private var sample = false
    @State private var setup = false
    @State private var sources = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    /// The section at the top of the screen, so folding or unfolding the Duo (which swaps the
    /// single column for the instrument and the page) keeps your place.
    @SceneStorage("todayTop") private var top = "top"
    @State private var visible: Set<String> = []
    /// At rest at the top of the page. Beside the dial that is the Sleep section, but in the single
    /// column it must bring back the dial.
    @State private var atTop = true
    /// The scrolling sheet's height. On a short display (the Duo's outer one, or landscape) the dial
    /// shrinks so the three numbers under it stay on the first screen.
    @State private var pageHeight: CGFloat = 800

    var body: some View {
        let wide = Duo.isWide(hSize, vSize)
        NavigationStack {
            ScrollViewReader { proxy in
                let jump = { (id: String) in
                    withAnimation(Theme.Motion.when(reduceMotion, Theme.Motion.quick)) { proxy.scrollTo(id, anchor: .top) }
                }
                Group {
                    if wide, #available(iOS 27.1, *) {
                        InstrumentAndPage {
                            InstrumentPane { side, beside in
                                noon { hero(at: $0, dial: side, beside: beside, jump: jump) }
                            }
                        } page: {
                            page(hero: false, jump: jump)
                        }
                    } else {
                        page(hero: true, jump: jump).displayColumn()
                    }
                }
                .shotScroll(proxy)
                .onChange(of: wide) { _, _ in
                    let target = atTop ? "top" : top
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { proxy.scrollTo(target, anchor: .top) }
                }
            }
            .background { ScreenBackground() }
            // The system's large title, like Trends and Ring (until 2026-11-12 Today drew its own
            // header with a date line and a greeting).
            .navigationTitle("Today")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { SyncButton() } }
            .onAppear { if Shot.present == "measure" { measuring = .heartRate } }
            .sheet(isPresented: $sample) { SampleDay() }
            .sheet(isPresented: $setup) { PairRingSheet() }
            .sheet(isPresented: $sources) { SharedActivitySheet() }
            .sheet(item: $measuring) { kind in MeasureSheet(kind: kind).environmentObject(model) }
            .sensoryFeedback(.success, trigger: model.lastSync)
            .sensoryFeedback(.error, trigger: model.lastError) { _, new in new != nil }
        }
    }

    /// The scrolling sheet: on an iPhone (and the Duo's outer display) the whole of Today; on a
    /// large display, the page beside the dial.
    private func page(hero showsHero: Bool, jump: @escaping (String) -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let err = model.lastError {
                    ErrorBanner(text: err, retry: model.canSync && model.busy == nil ? { model.sync() } : nil,
                                report: model.isPaired || model.isSimulator ? model.connectionReport : nil)
                        .padding(.bottom, Theme.Space.l)
                        .transition(.opacity)
                } else if model.ringOutOfReach {
                    ErrorBanner(text: RingIssue.stillLooking)
                        .padding(.bottom, Theme.Space.l)
                        .transition(.opacity)
                }
                if model.storageReady && !model.isPaired {
                    VStack(alignment: .leading, spacing: Theme.Space.m) {
                        Text(model.hasEvents ? "Reconnect your ring" : "Choose how to start")
                            .serifTitle(.title2).foregroundStyle(Theme.ink)
                        Text(model.hasEvents ? "Your history is here. Connect your ring to keep it up to date." :
                                "Keep your usual ring app and view activity it shares with Apple Health. You can also try a sample or pair a spare Oura Ring 4.")
                            .font(.callout).foregroundStyle(Theme.inkSecondary)
                        Button("Activity by app") { sources = true }
                            .glassButton(prominent: !model.hasEvents)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Space.l) { startActions }
                            VStack(alignment: .leading, spacing: Theme.Space.s) { startActions }
                        }
                    }
                    .panel()
                    .padding(.bottom, Theme.Space.l)
                }
                noon { now in
                    if showsHero {
                        // On its side (an iPhone, or the Duo's outer display standing as a tent) the
                        // numbers go beside the dial.
                        let low = vSize == .compact
                        hero(at: now, dial: low ? min(260, max(200, pageHeight - 150)) : min(330, max(220, pageHeight - 290)),
                             beside: low, jump: jump)
                            .padding(.bottom, low ? Theme.Space.l : 0)
                            .modifier(track("top"))
                    }
                    panels(at: now, jump: jump)
                }
                footer
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.bottom, Theme.Space.xxl)
            .animation(Theme.Motion.when(reduceMotion, Theme.Motion.quick), value: model.lastError)
            .animation(Theme.Motion.when(reduceMotion, Theme.Motion.quick), value: model.ringOutOfReach)
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 4 } action: { atTop = $1 }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        .refreshable { await syncAndWait() }
    }

    /// Settings decide which sections show, and when (some only from noon). The timeline only
    /// re-renders them at noon; the clock is read when they draw.
    private func noon<V: View>(@ViewBuilder _ content: @escaping (Date) -> V) -> some View {
        TimelineView(.explicit([Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now)!])) { _ in
            VStack(alignment: .leading, spacing: 0) { content(.now) }
        }
    }

    /// Notes which sections are on screen, so the topmost can be found again after a fold.
    private func track(_ id: String) -> TrackedSection { TrackedSection(id: id, visible: $visible, top: $top) }

    @ViewBuilder
    private func hero(at now: Date, dial: CGFloat, beside: Bool = false, jump: @escaping (String) -> Void) -> some View {
        let v = model.visibility
        let show = { (item: TodayItem) in v.shows(item, at: now) }
        if show(.readiness) || show(.sleep) || show(.steps) {
            TodayHero(day: model.today,
                      readiness: model.today.readiness.map { r in
                          var r = r
                          r.contributors = r.contributors.filter { TodayVisibility.item(forContributor: $0.name).map(show) ?? true }
                          return r
                      },
                      shows: (show(.readiness), show(.sleep), show(.steps)), dial: dial, beside: beside, jump: jump)
        }
    }

    @ViewBuilder
    private func panels(at now: Date, jump: @escaping (String) -> Void) -> some View {
        let v = model.visibility
        let show = { (item: TodayItem) in v.shows(item, at: now) }
        if show(.sleep) {
            SleepPanel(day: model.today) { nav.showTrend("Sleep") }.modifier(track("sleep"))
        }
        if show(.steps) {
            ActivityPanel(day: model.today, goal: model.stepGoal) { nav.showTrend("Steps") }.modifier(track("activity"))
        }
        if show(.rides), let a = model.today.activity, !a.rides.isEmpty || !a.workouts.isEmpty {
            RidesCard(rides: a.rides, workouts: a.workouts).modifier(track("rides"))
        }
        if show(.heartRate) {
            let hr = withSpot(model.today.heartRate, .heartRate, nightly: false)
            HeartPanel(metric: hr.metric, detail: hr.detail ?? range, bursts: model.bursts,
                       resting: model.today.restingHR.note == "overnight" || !show(.restingHR) ? nil : model.today.restingHR.value,
                       history: { nav.showTrend("Resting heart rate") }) {
                measuring = .heartRate
            }
            .modifier(track("heart"))
        }
        let rows = TodayItem.allCases.filter { [.hrv, .restingHR, .spo2, .breathing, .skinTemp, .battery].contains($0) && show($0) }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                SectionLabel(title: "Vitals", link: { nav.showTrend("HRV") }) { EmptyView() }.padding(.bottom, Theme.Space.s)
                ForEach(Array(rows.enumerated()), id: \.element) { i, item in
                    if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                    vital(item)
                }
            }
            .panel()
            .modifier(track("vitals"))
        }
        if !TodayItem.allCases.contains(where: show) {
            Label("Everything is hidden for now. Choose what Today shows in Ring, Today screen.", systemImage: "eye.slash")
                .font(.footnote).foregroundStyle(Theme.inkSecondary).panel()
        }
    }

    @ViewBuilder
    private func vital(_ item: TodayItem) -> some View {
        let usual = model.today.readiness?.usual
        switch item {
        case .hrv:
            let hrv = withSpot(model.today.hrv, .hrv)
            VitalRow(title: "HRV", metric: hrv.metric, unit: "ms",
                     detail: hrv.detail ?? joined(model.today.hrv.note ?? "overnight", usual?.hrv.map { "usually \(Int($0.rounded()))" }),
                     measure: { measuring = .hrv })
        case .restingHR:
            VitalRow(title: "Resting heart rate", metric: model.today.restingHR, unit: "bpm",
                     detail: joined(restingDetail, usual?.restingHR.map { "usually \(Int($0.rounded()))" }))
        case .spo2:
            let spo2 = withSpot(model.today.spo2, .spo2)
            VitalRow(title: "Blood oxygen", metric: spo2.metric, unit: "%", detail: spo2.detail ?? "overnight",
                     measure: { measuring = .spo2 })
        case .breathing:
            let b = model.today.breathRate ?? .pending("needs a night of wear")
            VitalRow(title: "Breathing", metric: b, unit: "/min", decimals: 1,
                     detail: b.value == nil ? nil : "overnight")
        case .skinTemp:
            let t = Format.temperature(model.today.skinTemp)
            VitalRow(title: "Skin temperature", metric: t.metric, unit: t.unit, decimals: 1,
                     detail: joined(model.today.skinTemp.asOf.map { "at \($0.formatted(date: .omitted, time: .shortened))" },
                                    usual?.tempDeviation.map { "last night \(Format.deviation($0))" }))
        case .battery:
            VitalRow(title: "Ring battery", metric: batteryMetric, unit: "%",
                     detail: batteryMetric.asOf.map { "as of \(Format.ago($0))" })
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var startActions: some View {
        Button("Set up ring") { setup = true }.glassButton(prominent: model.hasEvents)
        Button("Explore a sample day") { sample = true }.frame(minHeight: 44)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if model.isPaired {
                Text(model.isPaused ? "Syncing is paused. You can resume it in Ring."
                     : "Keep the ring nearby for automatic updates. Pull down to sync now.")
            }
            Text("All readings, activity estimates and scores are for personal wellness. Accuracy hasn’t been clinically verified. Don’t use them for medical decisions.")
        }
        .font(.caption)
        .foregroundStyle(Theme.inkSecondary)
        .panel()
    }

    private var range: String? {
        guard let lo = model.today.heartRateLow.value, let hi = model.today.heartRateHigh.value else { return nil }
        return "today \(Int(lo))–\(Int(hi)) bpm"
    }

    private func joined(_ parts: String?...) -> String? {
        let p = parts.compactMap { $0 }
        return p.isEmpty ? nil : p.joined(separator: " · ")
    }

    /// Which resting figure the row shows: today's while sitting, or overnight.
    private var restingDetail: String? {
        let r = model.today.restingHR
        guard r.value != nil else { return nil }
        // The seated note ("while sitting still, 10 readings") is longer than the row needs.
        let note = r.note.map { $0.hasPrefix("while sitting") ? "sitting still" : $0 }
        if let night = model.today.restingHRNight?.value, r.note != "overnight" {
            return "\(note ?? "today") · \(Int(night.rounded())) overnight"
        }
        return note
    }

    /// The live reading from this session's sync beats the last logged one.
    private var batteryMetric: Metric {
        if let b = model.liveBattery { return Metric(value: Double(b), status: .confirmed, asOf: model.lastSync) }
        return model.today.battery
    }

    /// The nightly (or today's) value when there is one, else a spot reading taken today. For
    /// heart rate (`nightly: false`) a spot reading wins when it is newer.
    private func withSpot(_ m: Metric, _ kind: MeasureKind, nightly: Bool = true) -> (metric: Metric, detail: String?) {
        guard let s = model.spot[kind], Calendar.current.isDateInToday(s.at) else { return (m, nil) }
        if m.value != nil && (nightly || (m.asOf ?? .distantPast) > s.at) { return (m, nil) }
        let when = s.at.formatted(date: .omitted, time: .shortened)
        return (Metric(value: s.value, status: .unconfirmed, asOf: s.at), "measured at \(when)")
    }

    private func syncAndWait() async {
        await withCheckedContinuation { cont in model.sync { _ in cont.resume() } }
    }
}

/// Keeps a section's id for scrolling, and notes when it comes on or goes off screen.
struct TrackedSection: ViewModifier {
    let id: String
    @Binding var visible: Set<String>
    @Binding var top: String

    func body(content: Content) -> some View {
        content.id(id).onScrollVisibilityChange(threshold: 0.3) { on in
            if on { visible.insert(id) } else { visible.remove(id) }
            top = ["top", "sleep", "activity", "rides", "heart", "vitals"].first(where: visible.contains) ?? top
        }
    }
}

/// The sync state in the navigation bar: how long ago, and a tap to sync now.
struct SyncButton: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        Button { model.sync() } label: {
            HStack(spacing: Theme.Space.s) {
                if model.busy != nil {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: model.isPaused ? "pause.fill" : "arrow.triangle.2.circlepath")
                }
                // Re-render every 30 s so "5 min ago" keeps counting.
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text(label(at: ctx.date)).monospacedDigit()
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.inkSecondary)
            .padding(.horizontal, Theme.Space.xs)
        }
        .disabled(model.busy != nil || model.isPaused)
        .accessibilityLabel(model.busy ?? (model.isPaused ? "Syncing is paused" : "Sync now, last synced \(Format.ago(model.lastSync))"))
    }

    private func label(at now: Date) -> String {
        if let busy = model.busy { return busy }
        if model.isPaused { return "Paused" }
        return Format.short(model.lastSync, now: now)
    }
}

/// What went wrong with the last thing you asked for, quietly, at the top of Today, with a way
/// to try again when trying again can help.
struct ErrorBanner: View {
    let text: String
    var retry: (() -> Void)? = nil
    /// The connection record, offered for sharing where the failure shows.
    var report: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Label(text, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(Theme.ink)
                .symbolRenderingMode(.hierarchical)
                .fixedSize(horizontal: false, vertical: true)
            if retry != nil || report != nil {
                HStack(spacing: Theme.Space.xl) {
                    if let retry { Button("Try again", action: retry).frame(minHeight: 44).contentShape(Rectangle()) }
                    if let report { ShareLink("Send report", item: report).labelStyle(.titleOnly).frame(minHeight: 44).contentShape(Rectangle()) }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.warning)
                .padding(.vertical, -Theme.Space.m)
                .padding(.leading, 28)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.m)
        .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.cornerSmall, style: .continuous))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: Theme.cornerSmall, bottomLeadingRadius: Theme.cornerSmall)
                .fill(Theme.warning).frame(width: 3)
        }
    }
}

struct ActivityPanel: View {
    let day: DaySummary
    let goal: Int
    var history: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    private var steps: Metric { day.steps }

    var body: some View {
        let progress = (steps.value ?? 0) / Double(max(goal, 1))
        let sources = day.activity?.sources ?? []
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            SectionLabel(title: "Activity", link: history) {
                // With more than one source, the line under the numbers names them all.
                if sources == ["Apple Watch"] {
                    Label("from Apple Watch", systemImage: "applewatch").font(.caption).foregroundStyle(Theme.inkSecondary)
                } else if sources == ["iPhone"] {
                    Label("from iPhone", systemImage: "iphone").font(.caption).foregroundStyle(Theme.inkSecondary)
                }
            }
            // The steps and active calories themselves are under the dial; here is how far along
            // the goal they are, and the rest of the day's sums.
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Meter(value: progress, color: Theme.activity, height: 8)
                HStack(alignment: .firstTextBaseline) {
                    Text(steps.value == nil ? "No steps yet" : "\(Format.value(steps)) of \(goal.formatted()) steps")
                    Spacer()
                    if steps.value != nil { Text("\(Int((progress * 100).rounded()))%").monospacedDigit() }
                }
                .font(.subheadline).foregroundStyle(Theme.inkSecondary)
            }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Space.m) { stats }
            } else {
                HStack(alignment: .top, spacing: Theme.Space.l) { stats }
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if sources.count > 1 {
                    Label("From your \(ActivityExtras.words(sources)), each minute counted once", systemImage: "square.stack.3d.up")
                        .font(.caption).foregroundStyle(Theme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let e = day.activity, e.stepsNotCounted >= 1 {
                    Label("\(Int(e.stepsNotCounted.rounded()).formatted()) steps left out while riding or driving", systemImage: "bicycle")
                        .font(.caption).foregroundStyle(Theme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TrustCaption(metric: steps.value == nil ? steps : (day.activeCalories.value == nil ? day.activeCalories : steps),
                             detail: steps.status == .confirmed ? steps.note : nil)
            }
        }
        .panel()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var stats: some View {
        stat("Total calories", total, unit: "kcal")
        let d = Format.distance(day.distance ?? .pending("no activity records yet"))
        stat("Distance", d.metric, unit: d.unit, decimals: 1)
        stat("Active time", day.activeMinutes ?? .pending("no activity records yet"), unit: "min")
    }

    /// Older snapshots have no total; show active calories' state then.
    private var total: Metric { day.totalCalories ?? .pending("add your height, weight, age and sex in Settings") }

    private func stat(_ title: String, _ m: Metric, unit: String, decimals: Int = 0) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.hair) {
            Text(title).font(.caption).foregroundStyle(Theme.inkSecondary)
            ValueText(text: Format.value(m, decimals: decimals), unit: unit, size: Theme.Size.row, missing: m.value == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HeartPanel: View {
    let metric: Metric
    let detail: String?
    let bursts: [SummaryBuilder.Burst]
    let resting: Double?
    var history: (() -> Void)? = nil
    let measure: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel(title: "Heart rate", link: history) { MeasureButton(action: measure) }
            VStack(alignment: .leading, spacing: Theme.Space.hair) {
                ValueText(text: Format.value(metric), unit: "bpm", size: Theme.Size.lead, missing: metric.value == nil)
                TrustCaption(metric: metric, detail: detail)
            }
            if bursts.count >= 2 { chart }
        }
        .panel()
    }

    private var chart: some View {
        let bpms = bursts.map(\.bpm) + (resting.map { [$0] } ?? [])
        let lo = (bpms.min() ?? 50) - 8, hi = (bpms.max() ?? 100) + 6
        return Chart {
            ForEach(Array(bursts.enumerated()), id: \.offset) { _, b in
                AreaMark(x: .value("Time", b.end), yStart: .value("Floor", lo), yEnd: .value("bpm", b.bpm))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(colors: [Theme.heart.opacity(0.22), Theme.heart.opacity(0)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", b.end), y: .value("bpm", b.bpm))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(Theme.heart)
                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            if let resting {
                RuleMark(y: .value("Resting", resting))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    .foregroundStyle(Theme.inkTertiary)
                    .annotation(position: .bottom, alignment: .leading) {
                        Text("resting \(Int(resting))").font(.caption2).foregroundStyle(Theme.inkSecondary)
                    }
            }
        }
        .chartYScale(domain: lo...hi)
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 3)) { _ in
                AxisValueLabel(format: .dateTime.hour()).foregroundStyle(Theme.inkSecondary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.hairline)
                AxisValueLabel().foregroundStyle(Theme.inkSecondary)
            }
        }
        .frame(height: 120)
        .accessibilityLabel("Heart rate today, from \(Int(bursts.map(\.bpm).min() ?? 0)) to \(Int(bursts.map(\.bpm).max() ?? 0)) beats per minute")
    }
}

/// Last night's sleep: time asleep, the score, when you were asleep and awake, and what went
/// into the score. Nights from before the ring's movement records were read fall back to the
/// time in bed.
struct SleepPanel: View {
    let day: DaySummary
    var history: (() -> Void)? = nil
    @State private var expanded = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if let night = day.sleep {
                // Time asleep is under the dial; the section leads with the score and the night's shape.
                SectionLabel(title: night.ongoing ? "Sleep so far" : "Sleep", link: history) {
                    if let score = night.score, let band = night.band {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                            Text(band).font(.subheadline).foregroundStyle(Theme.inkSecondary)
                            Text("\(score)").numeral(Theme.Size.row, relativeTo: .title2).foregroundStyle(Theme.band(Double(score)))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Sleep score \(score), \(band)")
                    }
                }
                SleepBar(night: night)
                HStack {
                    Label(night.bedStart.formatted(date: .omitted, time: .shortened), systemImage: "moon.fill")
                    Spacer()
                    Label(night.bedEnd.formatted(date: .omitted, time: .shortened), systemImage: night.ongoing ? "arrow.triangle.2.circlepath" : "sun.horizon.fill")
                }
                .font(.caption.weight(.medium)).foregroundStyle(Theme.inkSecondary)
                let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.m))
                                                       : AnyLayout(HStackLayout(alignment: .top))
                row {
                    stat("In bed", SleepScoring.duration(night.inBedMinutes))
                    stat(night.wakeUps == 1 ? "Awake, once" : "Awake, \(night.wakeUps) times", SleepScoring.duration(night.awakeMinutes))
                    stat("Fell asleep in", "\(Int(night.latencyMinutes.rounded())) min")
                }
                if night.ongoing {
                    Text("You were still in bed at the last sync. Sync once you're up for the whole night.")
                        .font(.caption).foregroundStyle(Theme.inkSecondary)
                } else if !night.contributors.isEmpty {
                    ScoreParts(parts: night.contributors.map { ($0.name, $0.score, $0.detail) }, expanded: $expanded)
                }
            } else {
                SectionLabel(title: "Sleep", link: history) { EmptyView() }
                if let bed = day.bedtime {
                    HStack {
                        Label(bed.start.formatted(date: .omitted, time: .shortened), systemImage: "moon.fill")
                        Spacer()
                        Label(bed.end.formatted(date: .omitted, time: .shortened), systemImage: "sun.horizon.fill")
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(Theme.inkSecondary)
                }
                TrustCaption(metric: day.sleepMinutes)
            }
        }
        .panel()
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.hair) {
            Text(title).font(.caption).foregroundStyle(Theme.inkSecondary)
            Text(value).font(.subheadline.weight(.medium)).foregroundStyle(Theme.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The night from going to bed to getting up: filled where asleep, hollow where awake.
struct SleepBar: View {
    let night: SleepNight

    var body: some View {
        let span = max(night.bedEnd.timeIntervalSince(night.bedStart), 60)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.raised)
                ForEach(Array(night.segments.enumerated()), id: \.offset) { _, seg in
                    if seg.asleep {
                        Rectangle().fill(Theme.sleep)
                            .frame(width: max(1, geo.size.width * seg.minutes * 60 / span))
                            .offset(x: geo.size.width * seg.start.timeIntervalSince(night.bedStart) / span)
                    }
                }
            }
        }
        .frame(height: 18)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Asleep \(SleepScoring.duration(night.asleepMinutes)) of \(SleepScoring.duration(night.inBedMinutes)) in bed, awake \(night.wakeUps) times")
    }
}

/// One vital in the list: what it is, the value, and one quiet line of context. A row that can
/// be measured on demand is a button for its whole width.
struct VitalRow: View {
    let title: String
    let metric: Metric
    let unit: String
    var decimals = 0
    var detail: String? = nil
    var measure: (() -> Void)? = nil

    var body: some View {
        if let measure {
            Button(action: measure) { row }
                .buttonStyle(.plain)
                .accessibilityHint("Measures \(title) now")
        } else {
            row.accessibilityElement(children: .combine)
        }
    }

    private var row: some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: Theme.Space.hair) {
                HStack(spacing: Theme.Space.s) {
                    Text(title).font(.subheadline).foregroundStyle(Theme.ink)
                    if measure != nil {
                        Image(systemName: "waveform.path").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                            .accessibilityHidden(true)
                    }
                }
                TrustCaption(metric: metric, detail: detail)
            }
            Spacer(minLength: 8)
            ValueText(text: Format.value(metric, decimals: decimals), unit: unit, size: Theme.Size.row, missing: metric.value == nil)
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
    }
}
