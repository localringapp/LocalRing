// An optional read-only route for people who want to keep their ring in
// its current app. No Bluetooth, archive import or background Health setup.
import Charts
import OuraKit
import SwiftUI

/// The same one-time read from first launch and Today. Dismiss without
/// completing setup, requesting Bluetooth or enabling background Health.
struct SharedActivitySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SharedActivityView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

struct SharedActivityView: View {
    @EnvironmentObject private var model: RingModel
    @Environment(\.scenePhase) private var phase
    @State private var request: UUID?
    @State private var sources: [SharedActivityWeek.Source] = []
    @State private var selected: UUID?
    @State private var status: String?
    @State private var finished = false
    @State private var showEnergy = false
    @State private var readAt: Date?

    private var source: SharedActivityWeek.Source? { sources.first { $0.id == selected } ?? sources.first }
    private var loading: Bool { request != nil }

    var body: some View {
        List {
            if let source {
                Section {
                    if sources.count > 1 {
                        Picker("Source", selection: Binding(
                            get: { selected ?? source.id },
                            set: { selected = $0 }
                        )) {
                            ForEach(Array(sources.enumerated()), id: \.element.id) { i, item in
                                Text(verbatim: title(item, index: i)).tag(item.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("Activity source")
                    } else {
                        Text(verbatim: source.name).font(.headline)
                    }
                    Picker("Metric", selection: $showEnergy) {
                        Text("Steps").tag(false)
                        Text("Active kcal").tag(true)
                    }
                    .pickerStyle(.segmented)
                    graph(source.days)
                } header: { SettingsHeader("Last seven days") }
                .panelRows()
                Section {
                    ForEach(source.days) { day in
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                dateLabel(day)
                                Spacer(minLength: 8)
                                readings(day)
                            }.fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 4) { dateLabel(day); readings(day) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } footer: {
                    Text("A dash means no reading was shared. Sources may cover the same activity. Compare them separately.")
                }
                .panelRows()
            } else if finished && !loading {
                Section {
                    Text("No shared activity yet").serifTitle(.title2)
                    Text("Sync your usual app. Check that it writes steps or active energy to Apple Health and that Local Ring can read them. In Health, tap your profile and open Apps.")
                }
                .panelRows()
            }
            Section {
                if !finished {
                    Image(systemName: "heart.text.square")
                        .font(.system(size: 32, weight: .light)).foregroundStyle(Theme.heart)
                        .accessibilityHidden(true)
                    Text("Keep your existing setup").serifTitle(.title2)
                    Text("Leave your ring connected to its usual app. If that app shares steps or active energy with Apple Health, you can see the last seven days here. No Bluetooth setup or reset is needed.")
                }
                if let status { Text(status).foregroundStyle(Theme.warning) }
                if let readAt {
                    Text("Checked \(readAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(Theme.inkSecondary)
                }
                if loading {
                    ProgressView("Checking Apple Health…")
                } else {
                    Button(finished ? "Refresh activity" : "View shared activity") { request = UUID() }
                        .disabled(model.updatingHealth || model.erasing)
                        .frame(minHeight: 44)
                }
            } footer: {
                Text("This view reads only steps and active energy. It keeps the results on screen until you leave. They stay separate from Today, personal calibration and the optional ongoing Health connection. Local Ring never writes to Health.")
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Activity by app")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .task(id: request) {
            guard let id = request else { return }
            await load(id)
        }
        .onChange(of: phase) { _, new in
            // The system permission dialog can briefly make us inactive.
            // Clear displayed results immediately, even on a quick app switch.
            if new == .background || (new == .inactive && finished) { clear() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            clear()
        }
        .onDisappear { clear() }
    }

    private func title(_ source: SharedActivityWeek.Source, index: Int) -> String {
        sources.filter { $0.name == source.name }.count > 1 ? "\(source.name) (\(index + 1))" : source.name
    }

    private func dateLabel(_ day: SharedActivityWeek.Day) -> some View {
        Text(day.id, format: .dateTime.weekday().day().month()).font(.subheadline.weight(.medium))
            .fixedSize(horizontal: true, vertical: false)
    }

    private func readings(_ day: SharedActivityWeek.Day) -> some View {
        let steps = day.steps?.formatted(.number.precision(.fractionLength(0))) ?? "–"
        let energy = day.energy?.formatted(.number.precision(.fractionLength(0))) ?? "–"
        return Text("\(steps) steps  ·  \(energy) kcal").monospacedDigit().font(.subheadline)
            .foregroundStyle(Theme.inkSecondary)
    }

    @ViewBuilder private func graph(_ days: [SharedActivityWeek.Day]) -> some View {
        let chronological = Array(days.reversed())
        // Use an unambiguous axis even in locales where weekday
        // abbreviations coincide. Dates in one week have unique day numbers.
        let names = chronological.map { $0.id.formatted(.dateTime.day()) }
        if days.contains(where: { (showEnergy ? $0.energy : $0.steps) != nil }) {
            Chart(chronological) { day in
                if let value = showEnergy ? day.energy : day.steps {
                    BarMark(x: .value("Day", day.id.formatted(.dateTime.day())),
                            y: .value(showEnergy ? "Active kcal" : "Steps", value))
                        .foregroundStyle(showEnergy ? Theme.activity : Theme.accent)
                        .cornerRadius(3)
                }
            }
            .chartXScale(domain: names)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 130)
            .padding(.vertical, 6)
            // Every day and both values are read in the accessible rows below.
            .accessibilityHidden(true)
        } else {
            Text(showEnergy ? "No active energy shared by this source." : "No steps shared by this source.")
                .font(.callout).foregroundStyle(Theme.inkSecondary)
        }
    }

    @MainActor private func load(_ id: UUID) async {
        status = nil
        let previous = source?.name
        sources = []
        selected = nil
        readAt = nil
        defer { if request == id { request = nil } }
        do {
            let result = try await model.readSharedActivity()
            guard request == id, !Task.isCancelled, phase != .background else { return }
            sources = result.week.sources
            let matching = sources.filter { $0.name == previous }
            selected = (matching.count == 1 ? matching.first : sources.first)?.id
            readAt = result.week.end
            finished = true
            if result.partial { status = "One activity type was unavailable. Check sharing or try again." }
            showEnergy = source?.days.contains { $0.steps != nil } == false
        } catch {
            guard request == id, !Task.isCancelled else { return }
            finished = false
            status = "Can’t read Apple Health. Unlock this iPhone and check Health access for Local Ring."
        }
    }

    private func clear() {
        request = nil
        sources = []
        selected = nil
        status = nil
        finished = false
        readAt = nil
        showEnergy = false
    }
}
