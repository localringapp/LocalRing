// First run: what the app is, pairing the ring, Apple Health, weight and goal. Opens only while
// no ring is paired and nothing is stored, so an existing setup never sees it; once open, it stays
// to its last page (pairing on the second page used to close it).
import OuraKit
import SwiftUI
import UIKit

struct OnboardingView: View {
    @EnvironmentObject var model: RingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var sample = false
    @State private var sources = false
    @State private var privacy = false
    /// The weight as typed, in the region's unit (lb in the US, else kg).
    @State private var weightText = ""
    @State private var weightProblem: String?
    @State private var goal = 8000
    @FocusState private var weightFocused: Bool
    @State private var requestingHealth = false
    @State private var healthNote: String?
    @State private var advanceTask: Task<Void, Never>?
    private var us: Bool { Locale.current.measurementSystem == .us }
    let finish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                ForEach(0..<5) { i in
                    Capsule().fill(i == page ? Theme.accent : Theme.hairline)
                        .frame(width: i == page ? 18 : 6, height: 6)
                }
            }
            .animation(Theme.Motion.when(reduceMotion, Theme.Motion.quick), value: page)
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(page + 1) of 5")
            .overlay(alignment: .leading) {
                if page > 0 {
                    Button("Back", systemImage: "chevron.backward") {
                        weightFocused = false
                        page -= 1
                    }
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .disabled(requestingHealth || model.busy != nil)
                }
            }
            .overlay(alignment: .trailing) {
                if page == 3, weightFocused {
                    Button("Done") { weightFocused = false }
                        .fontWeight(.semibold)
                        .frame(minWidth: 48, minHeight: 44)
                }
            }
            GeometryReader { geo in
                ScrollView {
                    screen
                        .frame(maxWidth: 560, minHeight: max(0, geo.size.height))
                        .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(page)
            }
        }
        .displayColumn()
        .background { ScreenBackground() }
        .tint(Theme.accent)
        .sheet(isPresented: $sample) { SampleDay() }
        .sheet(isPresented: $sources) { SharedActivitySheet() }
        .sheet(isPresented: $privacy) {
            NavigationStack {
                DataPrivacy()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { privacy = false } } }
            }
        }
        .onChange(of: model.isPaired) { _, paired in
            guard paired, page == 1 else { return }
            advanceTask?.cancel()
            advanceTask = Task {
                // Give a brief beat to show the checkmark before sliding to Apple Health.
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, page == 1 else { return }
                page = 2
            }
        }
        .onChange(of: page) { _, now in if now != 1 { advanceTask?.cancel() } }
        .onDisappear { advanceTask?.cancel() }
        .sensoryFeedback(.success, trigger: model.isPaired) { _, now in now }
    }

    // Keep only the active page in the hierarchy so no other field can
    // receive taps or keyboard focus when the number pad is visible.
    @ViewBuilder private var screen: some View {
        switch page {
        case 0: welcome
        case 1: pairing
        case 2: health
        case 3: you
        default: done
        }
    }

    private func step<Content: View>(_ title: String, _ text: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 22) {
            Spacer()
            content()
            VStack(spacing: Theme.Space.m) {
                Text(title).serifTitle(.largeTitle).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
                Text(text).font(.body).foregroundStyle(Theme.inkSecondary).multilineTextAlignment(.center)
            }
            .padding(.horizontal, Theme.Space.xxl)
            Spacer()
        }
    }

    private func primary(_ title: String, busy: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.s) {
                if busy { ProgressView().controlSize(.small).tint(Theme.onTint) }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .glassButton(prominent: true)
        .controlSize(.large)
        .padding(.horizontal, Theme.Space.xxl)
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline).foregroundStyle(Theme.accent)
            .frame(minHeight: 44).padding(.bottom, Theme.Space.l)
    }

    /// The day dial with a sample day on it and the ring in the middle: what the app will draw.
    private var ring: some View {
        DayDial(data: .sample, drawsIn: true) {
            Circle()
                .stroke(AngularGradient(colors: [Color(white: 0.42), Color(white: 0.88), Color(white: 0.5),
                                                 Color(white: 0.92), Color(white: 0.42)], center: .center), lineWidth: 13)
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
                .frame(width: 84, height: 84)
        }
        .frame(maxWidth: 192).aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private var welcome: some View {
        VStack(spacing: 4) {
            step("Local Ring", "Track sleep with Oura Ring 4 or view activity from Apple Health. Your readings stay on this iPhone.") { ring }
            primary("Get started") { page = 1 }
            Button("Explore a sample day") { sample = true }
                .accessibilityIdentifier("WelcomePreview")
                .frame(minHeight: 44)
            Button("Activity by app") { sources = true }
                .accessibilityHint("See shared activity without pairing a ring.")
                .frame(minHeight: 44)
            secondary("Data & Privacy") { privacy = true }
        }
    }

    private var pairing: some View {
        PairRingContent(
            primaryTitleWhenPaired: "Continue",
            onPairedContinue: {
                advanceTask?.cancel()
                page = 2
            },
            skipTitle: "Skip for now",
            onSkip: {
                advanceTask?.cancel()
                page = 2
            }
        )
    }

    private var health: some View {
        VStack {
            step("Apple Health", "Optional. Share steps, active calories, heart rate and workouts for daily totals and Watch comparisons. Local Ring never writes to Health. For a one-time look at activity from another app, choose Not now and open Activity by app in Today.") {
                Image(systemName: model.healthConnected ? "checkmark.circle" : "heart.text.square")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(model.healthConnected ? Theme.readiness : Theme.heart)
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            if let healthNote {
                Text(healthNote)
                    .font(.footnote)
                    .foregroundStyle(Theme.warning)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Space.xxl)
                    .padding(.bottom, Theme.Space.s)
            }
            primary(model.healthConnected ? "Continue" : requestingHealth ? "Connecting…" : "Connect Apple Health",
                    busy: requestingHealth) {
                if model.healthConnected {
                    page = 3
                } else {
                    healthNote = nil
                    requestingHealth = true
                    Task {
                        let ok = await model.requestHealthAccess()
                        requestingHealth = false
                        if ok { page = 3 }
                        else { healthNote = "Couldn't connect Apple Health right now. You can try again or connect it later in the Ring tab." }
                    }
                }
            }
            .disabled(requestingHealth)
            secondary("Not now") { page = 3 }.disabled(requestingHealth)
        }
    }

    private var you: some View {
        VStack(spacing: Theme.Space.l) {
            if !weightFocused {
                Spacer(minLength: Theme.Space.s)
                Text("About you").serifTitle(.largeTitle).foregroundStyle(Theme.ink)
                Text("Weight is optional. Local Ring uses it on this iPhone to estimate active calories. You can change it later.")
                    .foregroundStyle(Theme.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            // The field keeps its identity as the number pad comes and goes.
            // Keep Continue adjacent to it on the shortest displays.
            VStack(spacing: 0) {
                HStack {
                    Text("Weight").foregroundStyle(Theme.ink)
                    Spacer()
                    TextField("–", text: $weightText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100, minHeight: 44)
                        .focused($weightFocused)
                        .accessibilityLabel(us ? "Weight in pounds" : "Weight in kilograms")
                        .accessibilityIdentifier("Weight")
                        .onChange(of: weightText) { _, _ in weightProblem = nil }
                    Text(us ? "lb" : "kg").foregroundStyle(Theme.inkSecondary)
                }
                .padding(.vertical, Theme.Space.s)
                if !weightFocused {
                    Divider()
                    Stepper(value: $goal, in: 1000...30000, step: 500) {
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text("Daily step goal").font(.subheadline)
                            Text(goal.formatted()).font(.headline.monospacedDigit())
                        }
                    }
                    .padding(.vertical, Theme.Space.m)
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
            if let weightProblem {
                Text(weightProblem).font(.callout).foregroundStyle(Theme.warning)
                    .multilineTextAlignment(.center)
            }
            if !weightFocused { Spacer(minLength: Theme.Space.s) }
            Button(action: saveProfile) { Text("Continue").frame(maxWidth: .infinity) }
                .glassButton(prominent: true).controlSize(.large)
            Button("Skip") { weightFocused = false; page = 4 }
                .frame(minHeight: 44)
            if weightFocused { Spacer(minLength: 0) }
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, Theme.Space.m)
        .onAppear {
            weightText = shownWeight
            goal = model.stepGoal
            weightProblem = nil
        }
    }

    private func saveProfile() {
        let text = weightText.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { model.profile.weightKg = nil }
        else if text != shownWeight {
            guard let entered = try? Double(text, format: .number),
                  (20...400).contains(entered * kgPerUnit) else {
                weightProblem = us ? "Enter a weight from 45 to 881 lb or leave it blank."
                                   : "Enter a weight from 20 to 400 kg or leave it blank."
                return
            }
            model.profile.weightKg = entered * kgPerUnit
        }
        if model.stepGoal != goal { model.stepGoal = goal }
        weightFocused = false
        page = 4
    }

    private var kgPerUnit: Double { us ? 0.453_592_37 : 1 }
    private var shownWeight: String {
        model.profile.weightKg.map { ($0 / kgPerUnit).formatted(.number.precision(.fractionLength(0...1))) } ?? ""
    }

    private var done: some View {
        VStack {
            step(model.isPaired ? "You’re set" : "Ready to explore", model.isPaired ? "Keep your ring nearby to sync. Readiness starts after five nights of wear." : "Choose Activity by app in Today to keep your current setup, explore the sample or connect a spare ring.") {
                VStack(spacing: Theme.Space.xl) {
                    Image(systemName: "checkmark.circle").font(.system(size: 54, weight: .light)).foregroundStyle(Theme.readiness)
                        .accessibilityHidden(true)
                    VStack(spacing: 0) {
                        setupSummaryRow("Ring", ok: model.isPaired, detail: model.isPaired ? "Paired" : "Not paired yet")
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                        setupSummaryRow("Apple Health", ok: model.healthConnected, detail: model.healthConnected ? (model.hasHealthCopies ? "Reading shared data" : "Requested") : "Off")
                    }
                    .padding(.horizontal, Theme.Space.l)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
                    .padding(.horizontal, Theme.Space.xxl)
                    if !model.isPaired || !model.healthConnected {
                        Text("You can finish anything skipped anytime in the Ring tab.")
                            .font(.footnote).foregroundStyle(Theme.inkSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Space.xxl)
                    }
                }
            }
            primary("Open Today") { finish() }
            Spacer().frame(height: Theme.Space.l)
        }
    }

    private func setupSummaryRow(_ title: String, ok: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ok ? Theme.readiness : Theme.inkSecondary)
                .accessibilityHidden(true)
            Text(title).foregroundStyle(Theme.ink)
            Spacer()
            Text(detail).font(.subheadline).foregroundStyle(Theme.inkSecondary)
        }
        .padding(.vertical, Theme.Space.s)
        .accessibilityElement(children: .combine)
    }
}

/// Shared pairing sheet opened from the Ring tab (for example, on an iCloud-restored iPhone that
/// already has history so full onboarding doesn't show).
struct PairRingSheet: View {
    @EnvironmentObject var model: RingModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                PairRingContent(
                    primaryTitleWhenPaired: "Done",
                    onPairedContinue: { dismiss() },
                    skipTitle: nil,
                    onSkip: nil
                )
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .displayColumn()
            .background { ScreenBackground() }
            .navigationTitle("Set up ring")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !model.isPaired {
                    ToolbarItem(placement: .cancellationAction) { Button("Later") { dismiss() } }
                }
            }
        }
        .tint(Theme.accent)
        .sensoryFeedback(.success, trigger: model.isPaired) { _, now in now }
    }
}

/// Crystal-clear, guided setup for pairing a freshly reset Oura Ring 4 (shared by Onboarding and PairRingSheet).
struct PairRingContent: View {
    @EnvironmentObject var model: RingModel
    let primaryTitleWhenPaired: String
    let onPairedContinue: () -> Void
    let skipTitle: String?
    let onSkip: (() -> Void)?

    /// Only surface errors caused by an attempt on this screen (never stale errors from launch).
    @State private var attemptedHere = false
    @State private var moving = false
    @State private var confirmFresh = false
    @State private var btDenied = false
    @Environment(\.scenePhase) private var scenePhase

    private var activeBusy: String? {
        guard let busy = model.busy, busy == "Setting up" || busy == "Pairing" || busy == "Connecting" else { return nil }
        return busy
    }

    private var advice: RingIssue? {
        guard attemptedHere, activeBusy == nil, !model.isPaired else { return nil }
        return model.connectError
    }

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            Spacer(minLength: 0)
            Image(systemName: model.isPaired ? "checkmark.circle" : "dot.radiowaves.left.and.right")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(model.isPaired ? Theme.readiness : Theme.accent)
                .symbolEffect(.variableColor.iterative, isActive: activeBusy != nil)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)

            VStack(spacing: Theme.Space.s) {
                Text(model.isPaired ? "Your ring is paired" : "Pair your ring")
                    .serifTitle(.title)
                    .foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center)
                Text(model.isPaired
                     ? "First sync complete. Keep your ring nearby for updates."
                     : "Use your own Oura Ring 4.")
                    .font(.body)
                    .foregroundStyle(Theme.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, Theme.Space.xxl)

            if !model.isPaired {
                VStack(alignment: .leading, spacing: 0) {
                    checklistRow(1, "Check your ring", model.hasKey
                                 ? "Reconnect with your saved key. No reset needed."
                                 : "Use a spare or already reset ring.")
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    checklistRow(2, "Put it on the charger", "Turn on Bluetooth. Keep this iPhone close.")
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    checklistRow(3, "Choose your ring", "Tap Pair if asked. Wait for the first sync.")
                }
                .padding(.horizontal, Theme.Space.l)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.hairline))
                .padding(.horizontal, Theme.Space.m)

                Button("Move from another iPhone") { moving = true }
                    .frame(minHeight: 44).disabled(model.busy != nil)
                Text("Using another app? Skip pairing. A reset erases unsynced data.")
                    .font(.footnote)
                    .foregroundStyle(Theme.inkSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Space.xxl)
            }

            if btDenied && !model.isPaired {
                bluetoothWarning
            }

            if let busy = activeBusy {
                HStack(spacing: Theme.Space.s) {
                    ProgressView().controlSize(.small)
                    Text(phaseText(busy)).font(.footnote).foregroundStyle(Theme.inkSecondary)
                }
                .padding(.horizontal, Theme.Space.xxl)
            } else if let advice {
                errorCard(advice)
            }

            Spacer(minLength: Theme.Space.s)

            VStack(spacing: Theme.Space.m) {
                Button {
                    if model.isPaired {
                        onPairedContinue()
                    } else {
                        attemptedHere = true
                        if model.hasKey { model.connectExisting() } else { confirmFresh = true }
                    }
                } label: {
                    HStack(spacing: Theme.Space.s) {
                        if activeBusy != nil { ProgressView().controlSize(.small).tint(Theme.onTint) }
                        Text(primaryButtonTitle)
                    }
                    .frame(maxWidth: .infinity)
                }
                .glassButton(prominent: true)
                .controlSize(.large)
                .disabled((!model.isPaired && (!model.canStartPairing || model.isSimulator)) || btDenied)
                .padding(.horizontal, Theme.Space.xxl)

                if model.hasKey && !model.isPaired && !model.isSimulator {
                    if model.canReselect {
                        Button("Choose my ring again") {
                            attemptedHere = true
                            model.connectExisting(chooseAgain: true)
                        }
                            .font(.subheadline)
                            .frame(minHeight: 44)
                            .disabled(model.busy != nil || btDenied)
                    }
                    Button("Set up a reset ring instead") {
                        attemptedHere = true
                        confirmFresh = true
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.accent)
                    .disabled(model.busy != nil || btDenied)
                }

                if let skipTitle, let onSkip {
                    Button(skipTitle, action: onSkip)
                        .disabled(activeBusy != nil)
                        .frame(minHeight: 44)
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSecondary)
                        .padding(.bottom, Theme.Space.xl)
                } else {
                    Spacer(minLength: Theme.Space.l)
                }
            }
        }
        .sheet(isPresented: $moving) { MoveInSheet() }
        .confirmationDialog("Is this ring ready to pair?", isPresented: $confirmFresh, titleVisibility: .visible) {
            Button("Pair my unassigned ring") { model.pair() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Continue only with your own unassigned or already reset Oura Ring 4. Local Ring sets a pairing key, updates the clock and enables activity, heart rate and blood oxygen sensing. This can interrupt other apps. Don’t reset a ring to try the preview.")
        }
        .onAppear { btDenied = model.bluetoothDenied }
        .onChange(of: scenePhase) { _, phase in if phase == .active { btDenied = model.bluetoothDenied } }
    }

    private var primaryButtonTitle: String {
        if model.isPaired { return primaryTitleWhenPaired }
        if model.isSimulator { return "Requires an iPhone" }
        if let activeBusy {
            switch activeBusy {
            case "Setting up": return "Opening pairing sheet…"
            case "Pairing": return "Pairing…"
            default: return "Connecting…"
            }
        }
        if model.hasKey { return "Reconnect with saved key" }
        return advice != nil ? "Try again" : "Pair my ring"
    }

    private func phaseText(_ busy: String) -> String {
        switch busy {
        case "Setting up": return "Select Oura Ring in Apple's sheet, then tap Pair."
        case "Pairing": return "Connecting and installing this phone's key…"
        default: return "Connecting to your ring…"
        }
    }

    private func checklistRow(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            Text("\(number)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.onTint)
                .frame(width: 22, height: 22)
                .background(Theme.accent, in: Circle())
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Theme.ink)
                Text(detail).font(.footnote).foregroundStyle(Theme.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Theme.Space.m)
        .accessibilityElement(children: .combine)
    }

    private var bluetoothWarning: some View {
        VStack(spacing: Theme.Space.s) {
            Text("Bluetooth permission is off for Local Ring.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.warning)
            Text("Turn on Bluetooth in Settings → Apps → Local Ring, then come back here.")
                .font(.footnote)
                .foregroundStyle(Theme.inkSecondary)
                .multilineTextAlignment(.center)
            Button("Open Settings") { openSettings() }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.accent)
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous).strokeBorder(Theme.warning.opacity(0.4)))
        .padding(.horizontal, Theme.Space.xxl)
    }

    private func errorCard(_ advice: RingIssue) -> some View {
        VStack(spacing: Theme.Space.s) {
            Text(advice.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(advice == .cancelled ? Theme.ink : Theme.warning)
                .multilineTextAlignment(.center)
            Text(advice.guidance)
                .font(.footnote)
                .foregroundStyle(Theme.inkSecondary)
                .multilineTextAlignment(.center)
            if advice.offerSettings {
                Button("Open Settings") { openSettings() }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
            .strokeBorder(advice == .cancelled ? Theme.hairline : Theme.warning.opacity(0.4)))
        .padding(.horizontal, Theme.Space.xxl)
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
