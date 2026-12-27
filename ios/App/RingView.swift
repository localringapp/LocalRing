// Device settings, privacy, optional data sources and pairing recovery.
import OuraKit
import SwiftUI

struct RingView: View {
    @EnvironmentObject var model: RingModel
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @State private var stacked = false
    @State private var sample = false
    @FocusState private var editing: String?
    @State private var clearEntry = 0

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Group {
                    // On a large display the ring stands beside its settings.
                    if Duo.isWide(hSize, vSize), #available(iOS 27.1, *) {
                        InstrumentAndPage {
                            InstrumentPane { side, beside in RingHero(size: min(side, 300), beside: beside) }
                        } page: {
                            settings(hero: false)
                        }
                    } else {
                        settings(hero: true).displayColumn()
                    }
                }
                .shotScroll(proxy)
            }
            .background { ScreenBackground() }
            .navigationTitle("Ring")
            .safeAreaInset(edge: .bottom) {
                if editing != nil {
                    HStack {
                        Button("Clear") { clearEntry += 1 }.frame(minHeight: 44)
                        Spacer()
                        Button("Done") { editing = nil }.fontWeight(.semibold).frame(minHeight: 44)
                    }
                    .padding(.horizontal, Theme.Space.xl)
                    .frame(maxWidth: 480)
                    .displayColumn()
                    .frame(height: 50)
                    .background(.regularMaterial)
                }
            }
            .sheet(isPresented: $sample) { SampleDay() }
        }
    }

    private func settings(hero: Bool) -> some View {
        List {
            if hero {
                Section {
                    RingHero(beside: vSize == .compact)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                }
            }
            Section {
                Button { sample = true } label: { Label("Explore a sample day", systemImage: "sun.horizon") }
                NavigationLink { DataPrivacy() } label: { Label("Data & Privacy", systemImage: "hand.raised") }
            } footer: {
                if model.legacyCopies { Text("Previous shared folders no longer update. Check Data & Privacy for details.") }
            }
            .panelRows()
            ProfileSection(editing: $editing, clearEntry: clearEntry)
            Section {
                NavigationLink { TodayLayoutView() } label: {
                    Label("Today screen", systemImage: "square.text.square")
                }
            } footer: {
                Text("Choose what Today and the Lock Screen widget show, and hide a score until noon.")
            }
            .panelRows()
            HealthSection().id("health")
            RidesSection()
            Section {
                NavigationLink { AdvancedView() } label: { Label("Advanced", systemImage: "wrench.and.screwdriver") }
                NavigationLink { AboutView() } label: { Label("About", systemImage: "info.circle") }
            }
            .panelRows()
        }
        .scrollContentBackground(.hidden)
        // Under the ring the list spans the display and would lose its side margins.
        .contentMargins(.horizontal, stacked && !hero ? Theme.Space.xl : nil, for: .scrollContent)
        .onGeometryChange(for: Bool.self) { $0.size.width > 560 } action: { stacked = $0 }
    }
}

/// The ring drawn as a titanium band inside a bezel dial whose arc is the battery, with sync state.
struct RingHero: View {
    @EnvironmentObject var model: RingModel
    /// The drawing's size: 180 at the top of the list, larger beside it on a large display.
    var size: CGFloat = 180
    /// The words stand beside the ring, not under it (a pane wider than tall).
    var beside = false
    @State private var showPairSheet = false

    var body: some View {
        let battery = model.liveBattery ?? model.today.battery.value.map(Int.init)
        let layout = beside ? AnyLayout(HStackLayout(spacing: Theme.Space.xxl)) : AnyLayout(VStackLayout(spacing: Theme.Space.l))
        layout {
            Dial(progress: battery.map { Double($0) / 100 }, color: (battery ?? 100) < 20 ? Theme.warning : Theme.battery, lineWidth: 5 * size / 180) {
                Circle()
                    .stroke(AngularGradient(colors: [Color(white: 0.42), Color(white: 0.88), Color(white: 0.5),
                                                     Color(white: 0.92), Color(white: 0.42)], center: .center),
                            lineWidth: 15 * size / 180)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 3)
                    .padding(40 * size / 180)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            VStack(alignment: beside ? .leading : .center, spacing: Theme.Space.l) {
                VStack(alignment: beside ? .leading : .center, spacing: Theme.Space.xs) {
                    Text("Oura Ring 4").serifTitle(.title2).foregroundStyle(Theme.ink)
                    Text(battery.map { "\($0)% battery" } ?? "Battery unknown")
                        .font(.subheadline).foregroundStyle(Theme.inkSecondary)
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        Text(status(at: ctx.date)).font(.caption).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(beside ? .leading : .center)
                    }
                }
                // No button when syncing isn't possible (not paired, no key, paused): a
                // disabled glass button washes out to an unreadable ghost, and the line above already
                // says why. While a sync runs the button stays solid and shows what it is doing.
                if model.canSync {
                    Button {
                        model.sync()
                    } label: {
                        HStack(spacing: Theme.Space.s) {
                            if model.busy != nil { ProgressView().controlSize(.small).tint(Theme.onTint) }
                            Text(model.busy.map { "\($0)…" } ?? "Sync now").frame(minWidth: 140)
                        }
                    }
                    .glassButton(prominent: true)
                    .controlSize(.large)
                    .allowsHitTesting(model.busy == nil)
                } else if model.isPaused {
                    Button("Resume syncing") { model.pauseSync(hours: 0) }.glassButton(prominent: true)
                } else if !model.isPaired || !model.hasKey {
                    Button {
                        showPairSheet = true
                    } label: {
                        HStack(spacing: Theme.Space.s) {
                            if model.busy != nil { ProgressView().controlSize(.small).tint(Theme.onTint) }
                            Text(model.busy.map { "\($0)…" } ?? "Set up ring").frame(minWidth: 140)
                        }
                    }
                    .glassButton(prominent: true)
                    .controlSize(.large)
                    .allowsHitTesting(model.canStartPairing)
                }
                if let err = model.lastError ?? (model.ringOutOfReach ? RingIssue.stillLooking : nil) {
                    Text(err).font(.footnote).foregroundStyle(Theme.warning).multilineTextAlignment(.center)
                }
                if let stop = model.recentStop {
                    Text("Your ring wasn’t running from \(Self.moment(stop.from)) to \(Self.moment(stop.to)), so it has no readings from then.")
                        .font(.footnote).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(beside ? .leading : .center)
                }
                if model.isPaired || model.isSimulator, model.lastError != nil || model.waitingForRing || model.recentStop != nil {
                    ShareLink("Send report", item: model.connectionReport).labelStyle(.titleOnly)
                        .font(.footnote.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
                }
            }
            .frame(maxWidth: beside ? 260 : nil, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Space.l)
        .padding(.horizontal, Theme.Space.l)
        .sheet(isPresented: $showPairSheet) { PairRingSheet().environmentObject(model) }
    }

    private static func moment(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    private func status(at now: Date) -> String {
        if model.isSimulator { return "Pairing needs a physical iPhone" }
        if !model.isPaired { return "Not set up on this iPhone yet" }
        if !model.hasKey { return "No ring key on this iPhone yet" }
        if model.isPaused { return "Syncing is paused on this iPhone" }
        var lines = ["Synced \(Format.ago(model.lastSync, now: now))"]
        if model.waitingForRing {
            lines.append(model.stopsByItself ? "Listening for your ring. It may have stopped running: charging it starts it again."
                : "Listening for your ring. It syncs when the ring answers.")
        } else if model.backgroundPaused {
            lines.append("Background syncs are off until you open the app")
        } else if model.isPaired && !model.accessorySetUp && !model.isSimulator {
            lines.append("Background syncs stop if you close the app: see Advanced")
        } else if let bg = model.lastBackgroundSync {
            lines.append("Last synced on its own \(Format.ago(bg, now: now))")
        } else {
            lines.append("Syncs on its own when it's nearby")
        }
        return lines.joined(separator: "\n")
    }
}

/// Body details for calories (weight is enough for active calories) and the step goal.
/// Entered in the region's units (lb and in in the US, kg and cm elsewhere), stored metric.
struct ProfileSection: View {
    @EnvironmentObject var model: RingModel
    let editing: FocusState<String?>.Binding
    let clearEntry: Int
    private var us: Bool { Locale.current.measurementSystem == .us }

    var body: some View {
        // Pounds or kilograms, inches or centimetres, per entered unit.
        let kgPer = us ? 0.453_592_37 : 1, cmPer = us ? 2.54 : 1
        Section {
            numberField("Weight", unit: us ? "lb" : "kg",
                        valid: { (20...400).contains($0 * kgPer) },
                        guidance: us ? "Use 45 to 881 lb." : "Use 20 to 400 kg.", value: Binding(
                get: { model.profile.weightKg.map { $0 / kgPer } },
                set: { model.profile.weightKg = BodyProfile.plausibleWeight(kg: $0.map { $0 * kgPer }) }))
            numberField("Height", unit: us ? "in" : "cm",
                        valid: { (90...250).contains($0 * cmPer) },
                        guidance: us ? "Use 36 to 98 in." : "Use 90 to 250 cm.", value: Binding(
                get: { model.profile.heightCm.map { $0 / cmPer } },
                set: { model.profile.heightCm = BodyProfile.plausibleHeight(cm: $0.map { $0 * cmPer }) }))
            numberField("Age", unit: "", valid: { (5...120).contains($0) && $0.rounded() == $0 },
                        guidance: "Enter your age in whole years, up to 120.", value: Binding(
                get: { model.profile.age.map(Double.init) },
                set: { model.profile.age = BodyProfile.plausibleAge($0) }))
            Picker("Sex", selection: Binding(get: { model.profile.sex }, set: { model.profile.sex = $0 })) {
                Text("Not set").tag(BodyProfile.Sex?.none)
                ForEach(BodyProfile.Sex.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Optional($0)) }
            }
            Stepper(value: $model.stepGoal, in: 1000...30000, step: 500) {
                DetailRow(label: "Daily step goal", value: model.stepGoal.formatted())
            }
        } header: {
            SettingsHeader("You")
        } footer: {
            Text("Optional. Weight helps estimate active calories, height helps estimate distance, and the full profile allows an estimate of resting calories. Clear any entry to remove it.")
        }
        .panelRows()
    }

    private func numberField(_ label: String, unit: String, valid: @escaping (Double) -> Bool,
                             guidance: String, value: Binding<Double?>) -> some View {
        HStack {
            Text(label)
            Spacer()
            NumberEntry(label: label, value: value, focus: editing, clearEntry: clearEntry, valid: valid, guidance: guidance)
                .onAppear { if Shot.present == "keyboard", label == "Weight" { editing.wrappedValue = label } }
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 90)
                .foregroundStyle(Theme.inkSecondary)
            if !unit.isEmpty { Text(unit).foregroundStyle(Theme.inkSecondary) }
        }
    }
}

/// A number typed on the number pad. What is typed is kept when the field lets go (Done, or
/// another field) and when the screen goes away with the keyboard still up: a field bound
/// straight to a number kept it only when it let go, so switching tabs mid-entry dropped it.
/// Not at every digit: each change of the profile adds the day up again.
private struct NumberEntry: View {
    @EnvironmentObject private var model: RingModel
    @State private var editingSession: UUID?
    @State private var invalid = false
    let label: String
    @Binding var value: Double?
    var focus: FocusState<String?>.Binding
    let clearEntry: Int
    let valid: (Double) -> Bool
    let guidance: String
    // With no draft the field reads the current model directly. Focus and
    // navigation callbacks can arrive together. Only a real edit commits.
    @State private var draft: String?

    var body: some View {
        TextField("–", text: Binding(
            get: { draft ?? Self.shown(value) },
            set: { draft = $0 }
        ))
            .keyboardType(.decimalPad)
            .focused(focus, equals: label)
            .accessibilityIdentifier(label)   // for ios/UITests
            .onAppear { editingSession = model.ownerSession }
            .onChange(of: clearEntry) { _, _ in if focus.wrappedValue == label { draft = "" } }
            .onChange(of: focus.wrappedValue) { was, now in if was == label, now != label { commit() } }
            .onDisappear { commit() }
            .alert("Check your \(label.lowercased())", isPresented: $invalid) {
                Button("OK") {}
            } message: {
                Text("\(guidance) Your previous entry is unchanged. Use Clear to remove it.")
            }
    }

    /// Text that still shows the stored number changes nothing (a pound-to-kilogram round trip
    /// would nudge it); text that isn't a number puts the stored one back.
    private func commit() {
        guard let text = draft else { return }
        draft = nil
        guard editingSession == model.ownerSession, !model.erasing, text != Self.shown(value) else { return }
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            value = nil
        } else if let typed = try? Double(text, format: .number), valid(typed) {
            value = typed
        } else {
            invalid = true
        }
    }

    private static func shown(_ v: Double?) -> String {
        v.map { $0.formatted(.number.precision(.fractionLength(0...1))) } ?? ""
    }
}

struct HealthSection: View {
    @EnvironmentObject var model: RingModel
    @State private var disconnect = false

    var body: some View {
        Section {
            NavigationLink { SharedActivityView() } label: {
                Label("Activity by app", systemImage: "chart.bar.xaxis")
            }
            if model.healthConnected {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    DetailRow(label: "Last check", value: Format.ago(model.lastHealthRead, now: ctx.date))
                }
                NavigationLink { CalibrationView() } label: {
                    DetailRow(label: "Calibration", value: calibrationSummary)
                }
                Button("Check for new readings") { model.updateActivity() }
                    .disabled(model.updatingHealth || model.checkingActivity)
                Button("Refresh last 90 days") { model.refreshHealthHistory() }
                    .disabled(model.updatingHealth || model.checkingActivity)
                Text("After changing Health permissions, refresh to replace the last 90 days with what’s shared now. To clear older copies too, remove Health data below.")
                    .font(.footnote).foregroundStyle(Theme.inkSecondary)
            } else {
                Button("Connect Apple Health") { model.connectHealth() }
                    .disabled(model.updatingHealth)
            }
            if let status = model.healthStatus {
                Text(status).font(.footnote).foregroundStyle(Theme.inkSecondary)
            }
            if model.healthConnected || model.hasHealthCopies {
                Button("Remove Health data from Local Ring", role: .destructive) { disconnect = true }
                    .disabled(model.updatingHealth)
                    .confirmationDialog("Disconnect Apple Health?", isPresented: $disconnect, titleVisibility: .visible) {
                        Button("Disconnect and remove local copies", role: .destructive) { model.disconnectHealth() }
                    } message: {
                        Text("Local Ring will remove its copies of Health readings, workouts and personal corrections. Your ring readings and the originals in Apple Health will stay intact.")
                    }
            }
        } header: { SettingsHeader("Apple Health") } footer: {
            Text("Optional and read-only. Use your Watch for personal comparisons and your iPhone for step gaps. To change or revoke access, open Health → your profile → Apps → Local Ring.")
        }
        .panelRows()
    }

    private var calibrationSummary: String {
        guard let c = model.appliedCalibration, c.stepsPass || c.kcalPass else { return "default" }
        return [c.stepsPass ? "steps" : nil, c.kcalPass ? "calories" : nil].compactMap { $0 }.joined(separator: " and ")
    }
}

struct RidesSection: View {
    @EnvironmentObject var model: RingModel
    @State private var clear = false
    @State private var routes = false

    var body: some View {
        Section {
            Toggle("Detect rides and driving", isOn: Binding(get: { model.motionEnabled }, set: model.setMotion))
                .disabled(model.motionPending || (!model.motionAvailable && !model.motionEnabled))
            if model.motionEnabled {
                Toggle("Record bike routes", isOn: Binding(get: { model.trackRides }, set: { on in
                    if on { routes = true } else { model.setRoutes(false) }
                }))
                .disabled(model.motionPending)
                .confirmationDialog("Record ride locations?", isPresented: $routes, titleVisibility: .visible) {
                    Button("Enable route recording") { model.setRoutes(true) }
                } message: {
                    Text("When this iPhone detects cycling, Local Ring can save your path, speed and distance here, even in the background. Detection can mistake other travel for cycling.")
                }
                if model.trackRides {
                    DetailRow(label: "Location", value: model.locationAlways ? "Always" : "needs Always")
                }
            }
            if model.motionDenied || (model.trackRides && !model.locationAlways) {
                Button("Open iPhone Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            }
            if let status = model.trackerStatus { Text(status).font(.footnote).foregroundStyle(Theme.inkSecondary) }
            Button("Remove saved routes or motion", role: .destructive) { clear = true }
                .disabled(model.motionPending)
                .confirmationDialog("Remove local history?", isPresented: $clear, titleVisibility: .visible) {
                    Button("Remove routes only", role: .destructive) { model.clearLocation(includingMotion: false) }
                    Button("Remove routes and motion", role: .destructive) { model.clearLocation(includingMotion: true) }
                } message: {
                    Text("Recording will stop for each type you remove. Deleting motion may change step estimates. This can’t be undone.")
                }
        } header: { SettingsHeader("Rides") } footer: {
            Text("Optional. Motion helps exclude driving and cycling from steps. Route recording needs location access while using Local Ring, then Always for background rides. Turning it off keeps existing routes until you remove them.")
        }
        .tint(Theme.accent)
        .panelRows()
    }
}

struct TodayLayoutView: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        List {
            Section {
                ForEach(TodayItem.allCases) { item in
                    Picker(item.title, selection: Binding(get: { model.visibility[item] }, set: { model.visibility[item] = $0 })) {
                        ForEach(ShowWhen.allCases) { Text($0.title).tag($0) }
                    }
                }
            } footer: {
                Text("“From noon” keeps a score out of your morning. Hidden items also leave the Lock Screen widget and the readiness breakdown; they're still recorded and still count toward readiness.")
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Today screen")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AdvancedView: View {
    @EnvironmentObject var model: RingModel
    @State private var confirmPair = false
    @State private var movingOut = false
    @State private var movingIn = false
    @State private var hasEarlierKeys = false

    var body: some View {
        List {
            Section {
                if model.hasKey {
                    Button("Move to a new iPhone") { movingOut = true }
                        .disabled(model.busy != nil)
                }
                Button("Move from another iPhone") { movingIn = true }
                    .disabled(model.busy != nil)
                if hasEarlierKeys { NavigationLink("Earlier keys") { EarlierKeysView() } }
            } header: { SettingsHeader("Change phones") } footer: {
                Text("Both phones need this version of Local Ring. The pairing key moves directly between them. Readings and settings stay on their original phone.")
            }
            .panelRows()
            Section {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    DetailRow(label: "Last background sync", value: Format.ago(model.lastBackgroundSync, now: ctx.date))
                }
                DetailRow(label: "Status", value: !model.isPaired ? "no ring" : model.isPaused ? "paused" : model.backgroundPaused ? "open app to resume" : "enabled")
                if model.isPaired || model.isSimulator {
                    Toggle("Stay connected between syncs", isOn: Binding(get: { model.keepsConnection },
                                                                         set: { model.setStayConnected($0) }))
                        .disabled(model.busy != nil)
                }
                if model.isPaired && !model.isSimulator {
                    if !model.accessorySetUp {
                        Button("Set up background sync") { model.setUpForBackground() }.disabled(model.busy != nil)
                    }
                    if model.isPaused {
                        Button("Resume syncing") { model.pauseSync(hours: 0) }
                    } else {
                        Button("Pause for two hours") { model.pauseSync(hours: 2) }.disabled(model.busy != nil)
                    }
                }
            } header: { SettingsHeader("Background sync") } footer: {
                Text("Keep the ring nearby and Bluetooth on. iOS determines when Local Ring can sync in the background. Open Local Ring to check for new readings. Local Ring turns on Stay connected by itself if your ring is hard to reach. It can use more ring battery.")
            }
            .panelRows()
            Section {
                DetailRow(label: "Ring software", value: model.ringFirmware ?? "not read yet")
                NavigationLink("Connection record") { ConnectionRecordView() }
            } header: { SettingsHeader("Connection") } footer: {
                Text("If your ring won’t connect, the record shows what happened.")
            }
            .panelRows()
            Section {
                if model.hasKey {
                    Button("Reconnect with saved key") { model.connectExisting() }
                        .disabled(model.busy != nil || model.isPaused || model.isSimulator)
                }
                if model.canReselect {
                    Button("Choose my ring again") { model.connectExisting(chooseAgain: true) }
                        .disabled(model.busy != nil || model.isSimulator)
                }
                Button("Set up a reset ring") { confirmPair = true }
                    .disabled(!model.canStartPairing || model.isSimulator)
                    .confirmationDialog("Pair an unassigned Oura Ring 4?", isPresented: $confirmPair, titleVisibility: .visible) {
                        Button("Pair my ring") { model.pair() }
                    } message: {
                        Text("Only use your own unassigned or already reset ring. This replaces the current pairing, sets the clock and enables activity, heart rate and blood oxygen sensing. It can interrupt other apps. History stays here. A reset erases unsynced readings.")
                    }
                if let error = model.connectError { Text(error.summary).foregroundStyle(Theme.warning) }
                if let busy = model.busy { Text(busy + "…").foregroundStyle(Theme.inkSecondary) }
            } header: { SettingsHeader("Pairing") } footer: {
                Text("A ring can connect to one device at a time. For a fresh pairing, keep it blinking blue on its charger near this iPhone. Choose it in the setup sheet and wait for the first sync.")
            }
            .panelRows()
            Section {
                DetailRow(label: "Events stored", value: model.eventCount.formatted())
                NavigationLink("Event types") { EventTypesView() }
            } header: { SettingsHeader("Local storage") }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $movingOut) { MoveOutSheet() }
        .sheet(isPresented: $movingIn) { MoveInSheet() }
        .onAppear { hasEarlierKeys = !model.earlierKeys.isEmpty }
        .onChange(of: model.keyFingerprint) { hasEarlierKeys = !model.earlierKeys.isEmpty }
    }
}

struct EarlierKeysView: View {
    @EnvironmentObject var model: RingModel
    @Environment(\.dismiss) private var dismiss
    @State private var keys: [[UInt8]] = []
    @State private var chosen: [UInt8]?

    var body: some View {
        List {
            Section {
                ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                    Button { chosen = key } label: { DetailRow(label: "Previous key \(index + 1)", value: "Use") }
                        .disabled(model.busy != nil)
                }
                if let busy = model.busy {
                    Text("Wait for \(busy.lowercased()) to finish.").font(.footnote).foregroundStyle(Theme.inkSecondary)
                }
            } footer: {
                Text("Newest first. If a transfer or setup changed the key, you can try an earlier one without resetting the ring. Local Ring keeps the current key so you can switch back.")
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Earlier keys")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { keys = model.earlierKeys }
        .confirmationDialog("Use this key again?", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
                            titleVisibility: .visible, presenting: chosen) { key in
            Button("Use it and connect") {
                // Busy (a sync started meanwhile): nothing changed, so the screen stays.
                if model.useEarlierKey(key) { dismiss() }
            }
        } message: { _ in
            Text("The key in use now is set aside, so you can switch back here.")
        }
    }
}

/// Recent connection events, to share when the ring won't connect.
struct ConnectionRecordView: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        List {
            Section {
                ShareLink(item: model.connectionReport) { Label("Share record", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("Times, signal strength, ring battery and error codes from recent connections, when the app was open, the app, iOS and ring software versions, and the iPhone settings that affect syncing. What you share also has the ring’s own notes: when it connected, charged, restarted or wasn’t running, its battery level, and when it was put on or taken off. It has no health readings, keys or serial numbers. It stays on this iPhone unless you share it.")
            }
            .panelRows()
            Section {
                if model.connectionRecord.notes.isEmpty {
                    Text("Nothing recorded yet").foregroundStyle(Theme.inkSecondary)
                }
                ForEach(model.connectionRecord.notes.reversed()) { note in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(note.text).foregroundStyle(Theme.ink)
                        Text(note.last.formatted(date: .abbreviated, time: .standard) + (note.count > 1 ? ", \(note.count) times" : ""))
                            .font(.footnote).foregroundStyle(Theme.inkSecondary).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: { SettingsHeader("Newest first") }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Connection record")
    }
}

struct EventTypesView: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        List {
            ForEach(model.tagCounts, id: \.tag) { t in
                DetailRow(label: String(format: "0x%02x", t.tag), value: t.count.formatted()).font(.body.monospaced())
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Event types")
        .task { await model.loadTagCounts() }
    }
}

struct AboutView: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: Theme.Space.m) {
                    Image(systemName: "circle.circle").font(.system(size: 44, weight: .light)).foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                    Text("Local Ring").serifTitle(.title).foregroundStyle(Theme.ink)
                    Text("Version \(version)").font(.footnote).foregroundStyle(Theme.inkSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.s)
                .listRowBackground(Color.clear)
            }
            Section {
                NavigationLink("Data & Privacy") { DataPrivacy() }
                Text("Local Ring connects to your ring over Bluetooth and keeps its readings on this iPhone. Apple Health is optional and read-only. There’s no Local Ring account, server or tracking.")
                    .font(.subheadline).foregroundStyle(Theme.inkSecondary)
            } header: {
                SettingsHeader("Your data")
            }
            .panelRows()
            Section {
                Text("Movement helps estimate sleep, so lying awake and still can count as asleep. Local Ring does not estimate REM or deep sleep. Readiness compares overnight signals with your recent history. Ring steps and active calories start with default Oura Ring 4 scaling, and with enough time wearing both devices Local Ring can personalize them using your own Apple Watch. Calories in particular can vary considerably.")
                    .font(.subheadline).foregroundStyle(Theme.inkSecondary)
            } header: {
                SettingsHeader("How the numbers are made")
            }
            .panelRows()
            Section {
                Text("For personal wellness only. Do not use readings to diagnose or treat a medical condition. Local Ring is independent of Oura. Oura Ring is a trademark of Oura Health Oy.")
                    .font(.subheadline).foregroundStyle(Theme.inkSecondary)
            } header: {
                SettingsHeader("Good to know")
            }
            .panelRows()
            Section {
                Text("Local Ring is open source under GNU AGPL-3.0-or-later. The ring’s protocol comes from open_oura (MIT) by Thomas Marchand.")
                    .font(.subheadline).foregroundStyle(Theme.inkSecondary)
                if let url = Bundle.main.url(forResource: "OpenOuraLicense", withExtension: "txt"),
                   let terms = try? String(contentsOf: url, encoding: .utf8) {
                    NavigationLink("open_oura • MIT License") {
                        ScrollView {
                            Text(terms).font(.callout).textSelection(.enabled)
                                .padding(Theme.Space.xl).frame(maxWidth: 600)
                        }
                        .displayColumn()
                        .navigationTitle("open_oura")
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            } header: {
                SettingsHeader("Thanks")
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
