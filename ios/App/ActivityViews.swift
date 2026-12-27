// Rides and workouts on Today, a ride's route, and the ring-versus-Watch calibration screen.
import MapKit
import OuraKit
import SwiftUI

enum Units {
    static func distance(_ metres: Double) -> String {
        let us = Locale.current.measurementSystem == .us
        return (metres / (us ? 1609.344 : 1000)).formatted(.number.precision(.fractionLength(1))) + (us ? " mi" : " km")
    }
    static func speed(_ metresPerSecond: Double) -> String {
        let us = Locale.current.measurementSystem == .us
        return (metresPerSecond * (us ? 2.236_94 : 3.6)).formatted(.number.precision(.fractionLength(0))) + (us ? " mph" : " km/h")
    }
    static func span(_ a: Date, _ b: Date) -> String {
        "\(a.formatted(date: .omitted, time: .shortened))–\(b.formatted(date: .omitted, time: .shortened)) · \(Int((b.timeIntervalSince(a) / 60).rounded())) min"
    }
}

/// Today's rides (from the phone's motion history) and workouts (from the Watch, through Health).
struct RidesCard: View {
    @EnvironmentObject var model: RingModel
    let rides: [Ride]
    let workouts: [Workout]
    @State private var open: Ride?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel("Rides and workouts")
            ForEach(Array(rides.enumerated()), id: \.element.id) { i, r in
                if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                Button { open = r } label: { rideRow(r) }.buttonStyle(.plain)
            }
            ForEach(workouts) { w in
                if !rides.isEmpty || w.id != workouts.first?.id { Rectangle().fill(Theme.hairline).frame(height: 1) }
                workoutRow(w)
            }
        }
        .panel()
        .sheet(item: $open) { r in RideDetail(ride: r, route: model.route(for: r)) }
    }

    private func rideRow(_ r: Ride) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            icon("bicycle", Theme.activity)
            VStack(alignment: .leading, spacing: Theme.Space.hair) {
                Text(r.guessed ? "Ride (probably the e-bike)" : "Ride").font(.body.weight(.medium)).foregroundStyle(Theme.ink)
                Text(Units.span(r.start, r.end)).font(.caption).foregroundStyle(Theme.inkSecondary)
                if !details(r).isEmpty { Text(details(r)).font(.caption).foregroundStyle(Theme.inkSecondary) }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.inkTertiary).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the route and the numbers")
    }

    private func details(_ r: Ride) -> String {
        var parts: [String] = []
        if let d = r.distanceM { parts.append(Units.distance(d)) }
        if let v = r.avgSpeed { parts.append("avg \(Units.speed(v))") }
        if let k = r.kcal { parts.append("\(Int(k.rounded())) kcal") }
        return parts.joined(separator: " · ")
    }

    private func workoutRow(_ w: Workout) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            icon(w.source == HealthSource.watch ? "applewatch" : "heart.text.square", Theme.heart)
            VStack(alignment: .leading, spacing: Theme.Space.hair) {
                Text(w.activity).font(.body.weight(.medium)).foregroundStyle(Theme.ink)
                Text(Units.span(w.start, w.end)).font(.caption).foregroundStyle(Theme.inkSecondary)
                Text([w.kcal.map { "\(Int($0.rounded())) kcal" }, w.distanceM.map(Units.distance), w.source == HealthSource.watch ? "Apple Watch" : "Apple Health"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(Theme.inkSecondary)
            }
            Spacer()
        }
        // One stop for VoiceOver, not three.
        .accessibilityElement(children: .combine)
    }

    private func icon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).font(.subheadline.weight(.semibold)).foregroundStyle(color)
            .frame(width: 36, height: 36).background(color.opacity(0.12), in: Circle())
            .accessibilityHidden(true) // decoration: the row's words say what it is
    }
}

/// Project the recorded coordinates locally. No tile requests or map service
/// are needed to see the ride. Wrap longitudes around the first point.
private struct RouteTrace: View {
    let points: [CLLocationCoordinate2D]

    var body: some View {
        Canvas { context, size in
            guard let first = points.first, size.width > 40, size.height > 40 else { return }
            let origin = MKMapPoint(first)
            let world = MKMapRect.world.size.width
            let positions = points.map { position -> CGPoint in
                let p = MKMapPoint(position)
                return CGPoint(x: (p.x - origin.x).remainder(dividingBy: world), y: p.y - origin.y)
            }
            let xs = positions.map(\.x), ys = positions.map(\.y)
            let left = xs.min() ?? 0, top = ys.min() ?? 0
            let w = (xs.max() ?? 0) - left, h = (ys.max() ?? 0) - top
            let scale = min((size.width - 40) / max(1, w), (size.height - 40) / max(1, h))
            let trace = positions.map {
                CGPoint(x: size.width / 2 + ($0.x - left - w / 2) * scale,
                        y: size.height / 2 + ($0.y - top - h / 2) * scale)
            }
            var path = Path()
            path.addLines(trace)
            context.stroke(path, with: .color(Theme.activity), style: .init(lineWidth: 3, lineCap: .round, lineJoin: .round))
            if let start = trace.first, let end = trace.last {
                let circle = Path(ellipseIn: CGRect(x: start.x - 6, y: start.y - 6, width: 12, height: 12))
                context.fill(circle, with: .color(Theme.surface))
                context.stroke(circle, with: .color(Theme.ink), lineWidth: 2)
                let square = CGRect(x: end.x - 4, y: end.y - 4, width: 8, height: 8)
                context.fill(Path(square), with: .color(Theme.ink))
            }
        }
        .frame(height: 216)
        .accessibilityLabel("Ride outline. North is up. The circle is the start and the square is the finish.")
    }
}

struct RideDetail: View {
    let ride: Ride
    let route: [RoutePoint]
    @State private var showMap = false

    private var coordinates: [CLLocationCoordinate2D] {
        route.compactMap { point in
            let c = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon)
            return CLLocationCoordinate2DIsValid(c) ? c : nil
        }
    }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let points = coordinates
                if points.count >= 2 {
                    Section {
                        if showMap {
                            Map {
                                MapPolyline(coordinates: points)
                                    .stroke(Theme.activity, lineWidth: 4)
                            }
                            .frame(height: 280)
                            .listRowInsets(EdgeInsets())
                            .accessibilityLabel("Map of the ride")
                        } else {
                            RouteTrace(points: points)
                        }
                        Button(showMap ? "Show offline outline" : "Load Apple map") { showMap.toggle() }
                    } header: { SettingsHeader(showMap ? "Apple Maps" : "Offline route") } footer: {
                        Text("The outline stays on this iPhone. Apple Maps may receive the area shown when you load the map.")
                    }
                    .panelRows()
                }
                Section {
                    DetailRow(label: "Time", value: Units.span(ride.start, ride.end))
                    if let d = ride.distanceM { DetailRow(label: "Distance", value: Units.distance(d)) }
                    if let v = ride.avgSpeed { DetailRow(label: "Average speed", value: Units.speed(v)) }
                    if let v = ride.maxSpeed { DetailRow(label: "Top speed", value: Units.speed(v)) }
                    if let k = ride.kcal { DetailRow(label: "Active calories", value: "\(Int(k.rounded()))") }
                    DetailRow(label: "Ring steps left out", value: Int(ride.stepsNotCounted.rounded()).formatted())
                } footer: {
                    Text(ride.guessed
                         ? "Your phone called this driving, but the ring showed effort the whole way, so it counts as a ride."
                         : points.count < 2 ? "No saved route for this ride. You can turn on route recording in Ring → Rides."
                         : "From your iPhone's motion history and GPS.")
                }
                .panelRows()
            }
            .settingsPage()
            .navigationTitle("Ride")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } } }
        }
    }
}

/// How the ring compares with the Watch: whether its steps and calories can be trusted, and the
/// correction in use.
struct CalibrationView: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        List {
            let c = model.calibration
            Section {
                Text("Local Ring uses the Apple Watch readings you share, with ring estimates for gaps and iPhone steps when neither device has readings. For personal adjustments, wear both during your usual activities and share Watch steps and active energy. Calories can still differ considerably.")
                    .font(.subheadline).foregroundStyle(Theme.inkSecondary)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            Section {
                fitRows(c?.steps, pass: c?.stepsPass == true, unit: "steps")
            } header: { SettingsHeader("Steps") } footer: {
                Text("Local Ring compares finished 15-minute periods with at least 10 minutes of overlap. Each adjustment needs at least 8 periods, activity on 3 days and a reasonable scale. Steps also need 1,000 Watch steps and correlation of at least 0.7. Detected riding and driving are excluded.")
            }
            .panelRows()
            Section {
                if model.profile.weightKg == nil {
                    Text("Add your weight in Ring to estimate active calories.").foregroundStyle(Theme.inkSecondary)
                } else {
                    fitRows(c?.kcal, pass: c?.kcalPass == true, unit: "kcal")
                }
            } header: { SettingsHeader("Active calories") } footer: {
                Text("Active calories need at least 50 Watch kcal and correlation of 0.6 or higher. Shared workout periods are excluded from this comparison.")
            }
            .panelRows()
            Section {
                if let c, c.hrPairs > 0, let d = c.hrDiff {
                    DetailRow(label: "Readings compared", value: "\(c.hrPairs)")
                    DetailRow(label: "Ring vs Watch", value: "\(Format.signed(d, decimals: 0)) bpm (median)")
                } else {
                    Text("No ring reading has a Watch reading at the same time yet.").foregroundStyle(Theme.inkSecondary)
                }
            } header: {
                SettingsHeader("Heart rate")
            } footer: {
                Text("This comparison is for context only. Local Ring never adjusts heart rate.")
            }
            .panelRows()
            Section {
                if let f = c?.phoneSteps {
                    DetailRow(label: "Ring vs iPhone", value: "\(Int(f.ringTotal.rounded()).formatted()) vs \(Int(f.referenceTotal.rounded()).formatted())")
                    DetailRow(label: "How closely they match", value: "r \(f.r.formatted(.number.precision(.fractionLength(2))))")
                    DetailRow(label: "Time compared", value: "\(f.minutes / 60) h \(f.minutes % 60) m")
                } else {
                    Text("No stretches where your iPhone counted steps yet.").foregroundStyle(Theme.inkSecondary)
                }
            } header: { SettingsHeader("iPhone steps") } footer: {
                Text("Only periods with at least 50 iPhone steps are shown. Local Ring uses the Watch for corrections.")
            }
            .panelRows()
            Section {
                let a = model.appliedCalibration
                let stepScale = (a?.stepsPass == true ? a?.steps?.scale : nil)
                let kcalScale = (a?.kcalPass == true ? a?.kcal?.scale : nil)
                DetailRow(label: "Steps", value: stepScale.map { "ring × \($0.formatted(.number.precision(.fractionLength(2))))" }
                          ?? "ring × \(Calibrator.defaultStepScale.formatted(.number.precision(.fractionLength(2)))) (default)")
                DetailRow(label: "Calories", value: kcalScale.map { "ring × \($0.formatted(.number.precision(.fractionLength(2))))" }
                          ?? "ring × \(Calibrator.defaultKcalScale.formatted(.number.precision(.fractionLength(2)))) (default)")
                if let a {
                    DetailRow(label: "Last checked", value: a.computed.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("Using default Ring 4 scales until shared Watch activity qualifies.")
                        .font(.footnote).foregroundStyle(Theme.inkSecondary)
                }
                if model.checkingActivity { ProgressView("Checking…") }
                else { Button("Check again") { model.checkCalibration() }.disabled(!model.healthConnected) }
            } header: { SettingsHeader("In use") } footer: {
                Text(model.healthConnected
                     ? "Local Ring checks up to 90 days on this iPhone about every six hours while in use, or when you ask. A previous adjustment can remain active through gaps in wear. It expires when its last overlap is more than 90 days old. Local Ring never writes to Apple Health."
                     : "Connect Apple Health first (Ring, Apple Health).")
            }
            .panelRows()
        }
        .settingsPage()
        .navigationTitle("Calibration")
    }

    @ViewBuilder
    private func fitRows(_ f: Calibration.Fit?, pass: Bool, unit: String) -> some View {
        if let f {
            HStack {
                Text(pass ? "Meets criteria" : "Still learning").foregroundStyle(pass ? Theme.readiness : Theme.inkSecondary)
                Spacer()
                Image(systemName: pass ? "checkmark.seal.fill" : "hourglass").foregroundStyle(pass ? Theme.readiness : Theme.inkTertiary)
                    .accessibilityHidden(true)
            }
            DetailRow(label: "Ring vs Watch", value: "\(Int(f.ringTotal.rounded()).formatted()) vs \(Int(f.referenceTotal.rounded()).formatted()) \(unit)")
            DetailRow(label: "How closely they match", value: "r \(f.r.formatted(.number.precision(.fractionLength(2))))")
            DetailRow(label: "Estimated scale", value: "× \(f.scale.formatted(.number.precision(.fractionLength(2))))")
            if let days = f.activeDays { DetailRow(label: "Active days", value: String(days)) }
            if let last = f.lastOverlap { DetailRow(label: "Last overlap", value: last.formatted(date: .abbreviated, time: .omitted)) }
            DetailRow(label: "Time together", value: "\(f.minutes / 60) h \(f.minutes % 60) m")
        } else {
            Text("No qualifying periods yet. Keep wearing both devices and check your Health sharing settings.").foregroundStyle(Theme.inkSecondary)
        }
    }
}
