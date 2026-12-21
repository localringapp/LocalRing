// The iPhone's motion chip: what you were doing, read back after the fact (it keeps 7 days), and
// GPS while riding. The motion history needs no background running; the ride tracker wakes on
// significant location changes, and records GPS only while the phone reports cycling.
import CoreLocation
import CoreMotion
import Foundation
import OuraKit

enum MotionHistory {
    static var authorized: Bool { CMMotionActivityManager.authorizationStatus() == .authorized }
    static var available: Bool { CMMotionActivityManager.isActivityAvailable() }
    static var denied: Bool {
        let s = CMMotionActivityManager.authorizationStatus()
        return s == .denied || s == .restricted
    }
    private static let manager = CMMotionActivityManager()

    /// Activity changes in [from, to). The first call asks for Motion & Fitness access.
    static func changes(from: Date, to: Date) async throws -> [MotionChange] {
        try await withCheckedThrowingContinuation { cont in
            manager.queryActivityStarting(from: from, to: to, to: OperationQueue()) { acts, error in
                if let error = error as NSError? {
                    // No samples in the range comes back as CMErrorUnknown (Apple's docs); no chip, as not available.
                    let none = [CMErrorUnknown, CMErrorMotionActivityNotAvailable].map { Int($0.rawValue) }
                    if error.domain == CMErrorDomain, none.contains(error.code) { cont.resume(returning: []) }
                    else { cont.resume(throwing: error) }
                    return
                }
                cont.resume(returning: (acts ?? []).map(change))
            }
        }
    }

    /// Several flags can be on at once; the most specific wins.
    static func kind(_ a: CMMotionActivity) -> MotionKind {
        if a.automotive { return .automotive }
        if a.cycling { return .cycling }
        if a.running { return .running }
        if a.walking { return .walking }
        if a.stationary { return .stationary }
        return .unknown
    }

    static func change(_ a: CMMotionActivity) -> MotionChange {
        MotionChange(start: a.startDate, kind: kind(a), confidence: a.confidence.rawValue)
    }
}

/// Location is opt-in. Only cycling can start a route and a driving
/// classification ends it, even when speeds look like a bicycle.
final class RideTracker: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let lm = CLLocationManager()
    private let motion = CMMotionActivityManager()
    private var tracking = false
    private var window = CyclingWindow()
    private(set) var session = UUID()
    private var recheck: UUID?
    private var expiry: Task<Void, Never>?
    private var buffer: [RoutePoint] = []
    /// The caller checks the session before scheduling a write.
    var onPoints: (UUID, [RoutePoint]) -> Void = { _, _ in }
    var onStatus: (String) -> Void = { _ in }

    private(set) var enabled = false
    private var requestedAlways = false

    override init() {
        super.init()
        lm.delegate = self
        lm.activityType = .fitness
        lm.pausesLocationUpdatesAutomatically = false
        lm.desiredAccuracy = kCLLocationAccuracyBest
        lm.distanceFilter = 10
    }

    var authorization: CLAuthorizationStatus { lm.authorizationStatus }

    /// Ask for location (iOS asks "While Using" first and offers "Always" later) and start watching.
    func start() {
        guard MotionHistory.authorized else { stop(); return }
        enabled = true
        switch lm.authorizationStatus {
        case .notDetermined: lm.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            if !requestedAlways { requestedAlways = true; lm.requestAlwaysAuthorization() }
            watch()
        case .authorizedAlways: watch()
        default: stop(); onStatus("Location is off for Local Ring. Turn it on in Settings, Privacy, Location Services.")
        }
    }

    func stop() {
        enabled = false
        session = UUID()
        recheck = nil
        window = CyclingWindow()
        buffer = []
        lm.stopMonitoringSignificantLocationChanges()
        endTracking()
        motion.stopActivityUpdates()
    }

    private func watch() {
        if authorization == .authorizedAlways { lm.startMonitoringSignificantLocationChanges() }
        let token = UUID()
        session = token
        recheck = nil
        motion.startActivityUpdates(to: .main) { [weak self] activity in
            guard let self, self.enabled, self.session == token else { return }
            // A live classification takes priority over a pending query.
            self.recheck = nil
            self.consider(activity.map(MotionHistory.change))
        }
    }

    private func consider(_ observation: MotionChange?) {
        guard enabled, MotionHistory.authorized else { stop(); return }
        let now = Date()
        window.observe(observation, at: now)
        if window.isCurrent(at: now) {
            if !tracking { beginTracking() }
            if tracking { scheduleCheck() }
        } else { endTracking() }
    }

    /// Location batches can stop arriving when the rider comes to a halt.
    /// A fresh observation replaces this timer. If Motion never answers, stop GPS.
    private func scheduleCheck() {
        expiry?.cancel()
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(150)) } catch { return }
            guard !Task.isCancelled, self?.tracking == true else { return }
            self?.recheckMotion(at: Date())
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard !Task.isCancelled, let self, self.tracking else { return }
            self.recheck = nil
            self.consider(nil)
        }
    }

    /// Core Motion reports changes, so it can be quiet during a steady ride.
    /// Check back to the last change. Discard queries overtaken by a live event,
    /// a permission change or a user turning the feature off and on.
    private func recheckMotion(at now: Date) {
        guard recheck == nil else { return }
        let token = UUID()
        recheck = token
        let earliest = now.addingTimeInterval(-7 * 86400 + 60)
        let lastStart = tracking ? window.lastChange?.addingTimeInterval(-1) : nil
        let start = max(earliest, min(now.addingTimeInterval(-300), lastStart ?? now))
        Task { @MainActor [weak self] in
            let recent = try? await MotionHistory.changes(from: start, to: now)
            guard let self, self.recheck == token, self.enabled else { return }
            self.recheck = nil
            self.consider(recent?.last)
        }
    }

    private func beginTracking() {
        guard lm.authorizationStatus == .authorizedAlways || lm.authorizationStatus == .authorizedWhenInUse else { return }
        tracking = true
        lm.allowsBackgroundLocationUpdates = true
        lm.showsBackgroundLocationIndicator = true
        lm.startUpdatingLocation()
        onStatus("Recording a route.")
    }

    private func endTracking() {
        expiry?.cancel()
        expiry = nil
        guard tracking else { return }
        tracking = false
        lm.stopUpdatingLocation()
        lm.allowsBackgroundLocationUpdates = false
        flush()
        onStatus("Stopped recording.")
    }

    private func flush() {
        guard !buffer.isEmpty else { return }
        let points = buffer
        buffer = []
        onPoints(session, points)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard enabled else { return }
        if manager.authorizationStatus != .authorizedAlways { lm.stopMonitoringSignificantLocationChanges() }
        start()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard enabled, MotionHistory.authorized,
              authorization == .authorizedAlways || authorization == .authorizedWhenInUse else { stop(); return }
        let now = Date()
        // A significant-change wake can trigger a motion check. It never
        // goes straight to disk. Skip a stale batch while reconfirming.
        guard tracking, window.isCurrent(at: now) else { recheckMotion(at: now); return }
        buffer += locations.filter {
            CLLocationCoordinate2DIsValid($0.coordinate)
                && window.allows(timestamp: $0.timestamp, accuracy: $0.horizontalAccuracy, at: now)
        }.map {
            RoutePoint(t: $0.timestamp, lat: $0.coordinate.latitude, lon: $0.coordinate.longitude,
                       speed: $0.speed >= 0 && $0.speed.isFinite ? $0.speed : nil, accuracy: $0.horizontalAccuracy)
        }
        if buffer.count >= 30 || (buffer.first.map { now.timeIntervalSince($0.t) > 60 } ?? false) { flush() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard enabled else { return }
        if (error as? CLError)?.code == .denied { stop() }
        onStatus("Location is unavailable. Check the location permission for Local Ring in Settings.")
    }
}
