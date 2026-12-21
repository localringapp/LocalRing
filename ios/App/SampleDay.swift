// Deliberately independent of RingModel. No live readings, settings, widget
// snapshots or system permissions are involved in a preview.
import Charts
import SwiftUI

struct SampleDay: View {
    @Environment(\.dismiss) private var dismiss
    @State private var metric: Metric = .sleep
    @State private var selected: Int?

    private enum Metric: String, CaseIterable {
        case sleep = "Sleep", steps = "Steps", energy = "Active", readiness = "Score"
        var values: [Int] {
            switch self {
            case .sleep: [420, 463, 389, 431, 447, 473, 446]
            case .steps: [3900, 8100, 7200, 5670, 9230, 5180, 6420]
            case .energy: [206, 380, 312, 270, 455, 244, 310]
            case .readiness: [72, 83, 65, 76, 78, 86, 82]
            }
        }
        var color: Color {
            switch self {
            case .sleep: Theme.sleep
            case .steps, .energy: Theme.activity
            case .readiness: Theme.readiness
            }
        }
        func value(_ index: Int) -> String {
            let n = values[index]
            switch self {
            case .sleep: return "\(n / 60) h \(n % 60) min"
            case .steps: return "\(n.formatted()) steps"
            case .energy: return "\(n) kcal"
            case .readiness: return "\(n) / 100"
            }
        }
        var detail: String {
            switch self {
            case .sleep: "The blue arc shows estimated sleep. Movement helps distinguish sleep from awake time, but lying still can look like sleep."
            case .steps: "The ring estimates your steps on its own. Share Apple Health to use Watch steps and fill gaps with steps from your iPhone."
            case .energy: "The copper bars show activity through the day. Add your weight to estimate active calories. These estimates can vary considerably."
            case .readiness: "Readiness compares recent sleep and overnight signals with your usual range. It starts after five nights and settles in over two weeks."
            }
        }
    }

    private static let labels = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.xl) {
                    Text("Fictional readings • Nothing is saved").font(.subheadline).foregroundStyle(Theme.inkSecondary)
                    DayDial(data: .sample, drawsIn: true) {
                        VStack(spacing: Theme.Space.xs) {
                            Text("82").font(.system(size: 58, weight: .regular, design: .serif)).foregroundStyle(Theme.readiness)
                            Text("Readiness").font(.subheadline).foregroundStyle(Theme.inkSecondary)
                        }
                    }
                    .frame(maxWidth: 290)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Sample dial. Readiness 82, sleep 7 hours 26 minutes, 6,420 steps and 310 active calories.")
                    Picker("Measure", selection: $metric) {
                        ForEach(Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    let index = min(6, max(0, selected ?? 6))
                    VStack(alignment: .leading, spacing: Theme.Space.l) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(metric.value(index)).serifTitle(.title).foregroundStyle(metric.color)
                                .contentTransition(.numericText())
                            Spacer()
                            Text(Self.labels[index]).foregroundStyle(Theme.inkSecondary)
                        }
                        Chart(0..<7, id: \.self) { i in
                            BarMark(x: .value("Day", i), y: .value(metric.rawValue, metric.values[i]))
                                .cornerRadius(4)
                                .foregroundStyle(metric.color.opacity(index == i ? 1 : 0.44))
                                .accessibilityLabel(Self.labels[i])
                                .accessibilityValue(metric.value(i))
                        }
                        .chartXScale(domain: -0.5...6.5)
                        .chartXAxis {
                            AxisMarks(values: Array(0..<7)) { value in
                                AxisValueLabel { if let i = value.as(Int.self), (0..<7).contains(i) { Text(Self.labels[i]) } }
                            }
                        }
                        .chartYAxis(.hidden)
                        .chartXSelection(value: $selected)
                        .frame(height: 122)
                        .accessibilityHint("Drag across the week to compare days.")
                        Text(metric.detail).font(.callout).foregroundStyle(Theme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .panel()
                }
                .padding(Theme.Space.xl)
                .frame(maxWidth: 540).frame(maxWidth: .infinity)
            }
            .displayColumn()
            .background { ScreenBackground() }
            .navigationTitle("Sample day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(Theme.accent)
    }
}
