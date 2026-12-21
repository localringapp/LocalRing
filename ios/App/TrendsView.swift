// The Trends tab: the last week or month, one panel per metric, each with its average and a
// chart. Touch a chart to read a single day.
import Charts
import OuraKit
import SwiftUI

struct TrendsView: View {
    @EnvironmentObject var model: RingModel
    @EnvironmentObject var nav: Nav
    @AppStorage("trendDays") private var days = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    /// Where the Duo folds through the charts, when it does.
    @State private var fold: CGRect?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Picker("Period", selection: $days) {
                        Text("Week").tag(7)
                        Text("Month").tag(30)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: Duo.isWide(hSize, vSize) ? 360 : .infinity, alignment: .leading)
                    .padding(.bottom, Theme.Space.l)

                    let t = model.trend
                    if t.isEmpty {
                        VStack(spacing: Theme.Space.m) {
                            if model.trendLoading { ProgressView() }
                            Text(model.trendLoading ? "Adding up your days…" : "Trends fill in as the days go by. Wear your ring and they'll start tomorrow.")
                                .font(.subheadline).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                        .panel()
                    } else {
                        if Duo.isWide(hSize, vSize) {
                            // Nine charts and the note make five even rows.
                            FoldColumns(fold: fold) { charts(t); note }.readsFold(into: $fold)
                        } else {
                            charts(t)
                            note
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.xl)
                .padding(.bottom, Theme.Space.xxl)
            }
            .scrollIndicators(.hidden)
            .displayColumn()
            .shotScroll(proxy)
            // Today's section headings land here: scroll to the metric they asked for.
            // On the first visit the charts are still being added up, so wait for them.
            .onChange(of: nav.trendFocus, initial: true) { _, _ in focus(proxy) }
            .onChange(of: model.trend.isEmpty) { _, _ in focus(proxy) }
            }
            .background { ScreenBackground() }
            .navigationTitle("Trends")
            .refreshable { await model.reloadTrend(days: days) }
        }
        .onAppear { model.loadTrend(days: days) }
        .onChange(of: days) { _, d in model.loadTrend(days: d) }
        .onChange(of: model.lastSync) { _, _ in model.loadTrend(days: days) }
        // A new day (the app opened the next morning, or left open past midnight).
        .onChange(of: model.today.day) { _, _ in model.loadTrend(days: days) }
    }
}

extension TrendsView {
    fileprivate var note: some View {
        Text("Days use your current adjustments with available Watch readings and iPhone steps for gaps. Active calories are estimates. Averages for steps and calories exclude the current day. Sleep is estimated from movement in bed, or time in bed if movement is missing. Resting heart rate and HRV use overnight readings when available. Skin temperature compares each night with the previous 30.")
            .font(.caption).foregroundStyle(Theme.inkSecondary).panel()
    }

    /// One chart per metric: a column on an iPhone, two columns around the fold on a large display.
    @ViewBuilder
    fileprivate func charts(_ t: [DayPoint]) -> some View {
        TrendPanel(title: "Readiness", color: Theme.readiness, unit: "average", style: .line,
                   points: t.map { ($0.day, $0.readiness.map(Double.init)) }) { "\(Int($0.rounded()))" }
        TrendPanel(title: "Sleep", color: Theme.sleep, unit: "a night", style: .bars,
                   points: t.map { ($0.day, $0.sleepMinutes.map { $0 / 60 }) }, axisUnit: "h") { h in
            let m = Int((h * 60).rounded()); return "\(m / 60)h \(String(format: "%02d", m % 60))m"
        }
        TrendPanel(title: "Sleep score", color: Theme.sleep, unit: "average", style: .line,
                   points: t.map { ($0.day, $0.sleepScore.map(Double.init)) }) { "\(Int($0.rounded()))" }
        TrendPanel(title: "Steps", color: Theme.activity, unit: "steps a day", style: .bars,
                   points: t.map { ($0.day, $0.steps) }, goal: Double(model.stepGoal), partialToday: true) { Int($0.rounded()).formatted() }
        TrendPanel(title: "Total calories", color: Theme.activity, unit: "kcal a day", style: .bars,
                   points: t.map { ($0.day, $0.totalKcal) }, partialToday: true) { Int($0.rounded()).formatted() }
        TrendPanel(title: "Active calories", color: Theme.activity, unit: "kcal a day", style: .bars,
                   points: t.map { ($0.day, $0.kcal) }, partialToday: true) { Int($0.rounded()).formatted() }
        TrendPanel(title: "Resting heart rate", color: Theme.resting, unit: "bpm", style: .line,
                   points: t.map { ($0.day, $0.restingHR) }) { "\(Int($0.rounded()))" }
        TrendPanel(title: "HRV", color: Theme.hrv, unit: "ms overnight", style: .line,
                   points: t.map { ($0.day, $0.hrv) }) { "\(Int($0.rounded()))" }
        TrendPanel(title: "Skin temperature", color: Theme.temp, unit: "against your usual", style: .line,
                   points: t.map { ($0.day, $0.tempDeviation.map { Locale.current.measurementSystem == .us ? $0 * 9 / 5 : $0 }) },
                   zeroLine: true) { Format.signed($0) + "°" }
    }

    /// Scroll to the metric Today asked for, once its chart exists.
    fileprivate func focus(_ proxy: ScrollViewProxy) {
        guard let focus = nav.trendFocus, !model.trend.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            withAnimation(Theme.Motion.when(reduceMotion, Theme.Motion.quick)) { proxy.scrollTo(focus, anchor: .top) }
            nav.trendFocus = nil
        }
    }
}

struct TrendPanel: View {
    enum Style { case bars, line }

    let title: String
    let color: Color
    let unit: String
    let style: Style
    let points: [(Date, Double?)]
    var goal: Double? = nil
    /// A day's running total (steps, calories): today isn't over, so it stays out of the average
    /// (it pulled the average down every morning). Its bar is still drawn.
    var partialToday = false
    /// A dashed line at zero, for values that are differences from your usual.
    var zeroLine = false
    /// A unit after each number on the value axis ("h" for hours of sleep).
    var axisUnit: String? = nil
    let format: (Double) -> String
    @State private var selected: Date?

    var body: some View {
        let values = points.compactMap(\.1)
        let finished = (partialToday ? points.filter { !Calendar.current.isDateInToday($0.0) } : points).compactMap(\.1)
        let averaged = finished.isEmpty ? values : finished
        let picked = selected.flatMap { s in points.first { Calendar.current.isDate($0.0, inSameDayAs: s) } }
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel(title: title) {
                if let picked {
                    Text(picked.0.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                        .font(.caption).foregroundStyle(Theme.inkSecondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                if let picked {
                    Text(picked.1.map(format) ?? "–").numeral(Theme.Size.panel).foregroundStyle(picked.1 == nil ? Theme.inkTertiary : Theme.ink)
                    Text(unit == "average" ? "" : unit.replacingOccurrences(of: " a day", with: ""))
                        .font(.subheadline).foregroundStyle(Theme.inkSecondary)
                } else if values.isEmpty {
                    Text("–").numeral(Theme.Size.panel).foregroundStyle(Theme.inkTertiary)
                    Text("no data yet").font(.subheadline).foregroundStyle(Theme.inkSecondary)
                } else {
                    Text(format(averaged.reduce(0, +) / Double(averaged.count))).numeral(Theme.Size.panel).foregroundStyle(Theme.ink)
                    Text(unit == "average" ? "average" : "\(unit), average").font(.subheadline).foregroundStyle(Theme.inkSecondary)
                }
            }
            if !values.isEmpty { chart(values) }
        }
        .panel()
        .id(title)
        // A light tick each time the finger crosses into another day.
        .sensoryFeedback(.selection, trigger: picked?.0)
    }

    private func chart(_ values: [Double]) -> some View {
        let lo = min(values.min() ?? 0, zeroLine ? 0 : .infinity), hi = max(values.max() ?? 1, goal ?? (zeroLine ? 0 : -.infinity))
        let pad = style == .line ? max((hi - lo) * 0.25, zeroLine ? 0.2 : 1) : 0
        return Chart {
            ForEach(points, id: \.0) { day, value in
                if let value {
                    switch style {
                    case .bars:
                        BarMark(x: .value("Day", day, unit: .day), y: .value(title, value), width: .ratio(0.56))
                            .foregroundStyle(isSelected(day) || selected == nil ? color : color.opacity(0.35))
                            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3, style: .continuous))
                    case .line:
                        LineMark(x: .value("Day", day, unit: .day), y: .value(title, value))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        PointMark(x: .value("Day", day, unit: .day), y: .value(title, value))
                            .foregroundStyle(color)
                            .symbolSize(isSelected(day) ? 70 : 22)
                    }
                }
            }
            if zeroLine {
                RuleMark(y: .value("Usual", 0))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    .foregroundStyle(Theme.inkTertiary)
            }
            if let goal {
                RuleMark(y: .value("Goal", goal))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    .foregroundStyle(Theme.inkTertiary)
            }
        }
        .chartXSelection(value: $selected)
        // The whole period, even where a metric has no days yet.
        .chartXScale(domain: (points.first?.0 ?? .now)...(points.last.map { Calendar.current.date(byAdding: .day, value: 1, to: $0.0)! } ?? .now))
        .chartYScale(domain: (style == .line ? lo - pad : 0)...(hi + pad))
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: points.count > 10 ? 7 : 1)) { _ in
                AxisValueLabel(format: points.count > 10 ? .dateTime.month(.abbreviated).day() : .dateTime.weekday(.narrow))
                    .foregroundStyle(Theme.inkSecondary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.hairline)
                if let axisUnit, let v = mark.as(Double.self) {
                    AxisValueLabel { Text("\(Int(v.rounded())) \(axisUnit)") }.foregroundStyle(Theme.inkSecondary)
                } else {
                    AxisValueLabel().foregroundStyle(Theme.inkSecondary)
                }
            }
        }
        .frame(height: 130)
        // One element per day, laid out over the day's column. Left to itself the chart merges a
        // month into week-long ranges of raw numbers. The goal is in the chart's own label.
        .accessibilityChildren {
            HStack(spacing: 0) {
                ForEach(points, id: \.0) { day, value in
                    if let value {
                        Rectangle()
                            .accessibilityLabel(spokenDay(day))
                            .accessibilityValue(spoken(value))
                    } else {
                        Rectangle().accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityLabel("\(title) chart, \(values.count) days\(goal.map { ", goal \(spoken($0))" } ?? "")")
    }

    // VoiceOver reads each day as the panel shows it ("Tuesday, December 2", "7h 24m a night"),
    // not the chart's raw number (sleep in decimal hours, temperature as a long decimal).
    private func spokenDay(_ day: Date) -> String { day.formatted(.dateTime.weekday(.wide).month(.wide).day()) }
    private func spoken(_ value: Double) -> String {
        let u = unit == "average" ? "" : unit.replacingOccurrences(of: " a day", with: "")
        return u.isEmpty ? format(value) : "\(format(value)) \(u)"
    }

    private func isSelected(_ day: Date) -> Bool {
        selected.map { Calendar.current.isDate($0, inSameDayAs: day) } ?? false
    }
}
