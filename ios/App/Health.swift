// Optional read-only integration. HealthKit deliberately doesn't report whether a
// user granted any particular read. Empty results are a normal, supported state.
import Foundation
import HealthKit
import OuraKit

final class HealthBridge: @unchecked Sendable {
    private let hk = HKHealthStore()
    static var available: Bool { HKHealthStore.isHealthDataAvailable() }

    private let steps = HKQuantityType(.stepCount), kcal = HKQuantityType(.activeEnergyBurned)
    private let hr = HKQuantityType(.heartRate)
    private var readTypes: Set<HKObjectType> { [steps, kcal, hr, HKObjectType.workoutType()] }
    private let bpm = HKUnit.count().unitDivided(by: .minute())

    func requestAccess() async throws {
        try await hk.requestAuthorization(toShare: [], read: readTypes)
    }

    /// A separate, user-initiated look at Health totals. Ask for just these
    /// two types. Never attach an observer, write, store or train on these data.
    func sharedActivity() async throws -> (week: SharedActivityWeek, partial: Bool) {
        try await hk.requestAuthorization(toShare: [], read: [steps, kcal])
        try Task.checkCancellation()
        var week = SharedActivityWeek()
        let filter = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: week.start, end: week.end),
            NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(from: HKSource.default()))
        ])
        let requested: [(SharedActivityWeek.Metric, HKQuantityType, HKUnit)] = [
            (.steps, steps, .count()), (.energy, kcal, .kilocalorie())
        ]
        var partial = false
        for (metric, type, unit) in requested {
            let descriptor = HKStatisticsCollectionQueryDescriptor(
                predicate: .quantitySample(type: type, predicate: filter),
                options: [.cumulativeSum, .separateBySource], anchorDate: week.start,
                intervalComponents: DateComponents(day: 1))
            do {
                let days = try await descriptor.result(for: hk)
                try Task.checkCancellation()
                for day in days.statistics() {
                    for source in day.sources ?? [] {
                        guard let quantity = day.sumQuantity(for: source) else { continue }
                        week.record(metric, value: quantity.doubleValue(for: unit), startOfInterval: day.startDate,
                                    sourceID: source.bundleIdentifier, name: source.name)
                    }
                }
            } catch let error as HKError where error.code == .errorNoData {
                // Absent and unshared records are indistinguishable to the reader.
                continue
            } catch {
                try Task.checkCancellation()
                if partial { throw error }
                partial = true
            }
        }
        return (week, partial)
    }

    private var observers: [HKObserverQuery] = []

    private var observedTypes: [HKSampleType] { [steps, kcal, hr, HKObjectType.workoutType()] }

    func stop() {
        observers.forEach { hk.stop($0) }
        observers.removeAll()
        for type in observedTypes { hk.disableBackgroundDelivery(for: type) { _, _ in } }
    }

    // HealthKit owns the callback. The observer transfers it once to the
    // main actor, where a successful commit or cancellation completes it.
    private struct Delivery: @unchecked Sendable {
        let complete: () -> Void
    }

    /// Call the completion only when local changes have been processed.
    func watch(_ changed: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        guard Self.available, observers.isEmpty else { return }
        // Exclude this app’s samples from earlier versions.
        let notMine = NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(from: HKSource.default()))
        for type in observedTypes {
            let q = HKObserverQuery(sampleType: type, predicate: notMine) { _, done, error in
                if error != nil { done(); return }
                let delivery = Delivery(complete: done)
                changed { delivery.complete() }
            }
            hk.execute(q)
            observers.append(q)
            // Needs the background-delivery entitlement; without it this fails and the watcher
            // still works while the app is running.
            hk.enableBackgroundDelivery(for: type, frequency: .immediate) { _, _ in }
        }
    }

    // MARK: Reading

    struct Changes {
        var samples: [HealthSample] = []
        var workouts: [Workout] = []
        var deleted: [String] = []
        var anchors: [String: Data] = [:]
        var replaced = false
        var advanced = false
    }

    /// Anchored updates are committed together with their cursors.
    func changes(anchors: [String: Data], since: Date) async throws -> Changes {
        let notMine = NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(from: HKSource.default()))
        let recent = HKQuery.predicateForSamples(withStart: since, end: nil)
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [notMine, recent])
        // If one cursor is missing or obsolete, read all four categories
        // from the same boundary. Discarding only part of the cursors can
        // leave deletions in that category invisible forever.
        let keys = [HealthKind.steps, HealthKind.kcal, HealthKind.hr, "workouts"]
        var cursors: [String: HKQueryAnchor] = [:]
        for key in keys {
            if let data = anchors[key] {
                cursors[key] = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
            }
        }
        if cursors.count != keys.count { cursors.removeAll() }
        var out = Changes()
        out.replaced = cursors.isEmpty
        for (kind, type, unit) in [(HealthKind.steps, steps, HKUnit.count()), (HealthKind.kcal, kcal, .kilocalorie()), (HealthKind.hr, hr, bpm)] {
            let anchor = cursors[kind]
            let q = HKAnchoredObjectQueryDescriptor(predicates: [.quantitySample(type: type, predicate: predicate)], anchor: anchor)
            let r = try await q.result(for: hk)
            // Advance even when every new sample was filtered out.
            if !r.addedSamples.isEmpty { out.advanced = true }
            out.samples += r.addedSamples.compactMap { s in
                let source = Self.source(s)
                let value = s.quantity.doubleValue(for: unit)
                guard source == HealthSource.watch || (source == HealthSource.iphone && kind == HealthKind.steps),
                      s.metadata?[HKMetadataKeyWasUserEntered] as? Bool != true,
                      s.startDate <= s.endDate, s.endDate.timeIntervalSince(s.startDate) <= 86_400,
                      value.isFinite, value >= 0, value < 1_000_000 else { return nil }
                return HealthSample(uuid: s.uuid.uuidString, source: source, kind: kind, start: s.startDate, end: s.endDate,
                                    value: value)
            }
            out.deleted += r.deletedObjects.map(\.uuid.uuidString)
            out.anchors[kind] = try NSKeyedArchiver.archivedData(withRootObject: r.newAnchor, requiringSecureCoding: true)
        }
        let anchor = cursors["workouts"]
        let q = HKAnchoredObjectQueryDescriptor(predicates: [.workout(predicate)], anchor: anchor)
        let r = try await q.result(for: hk)
        out.workouts = r.addedSamples.map { w in
            Workout(uuid: w.uuid.uuidString, source: Self.source(w), activity: Self.name(w.workoutActivityType),
                    start: w.startDate, end: w.endDate,
                    kcal: w.statistics(for: kcal)?.sumQuantity()?.doubleValue(for: .kilocalorie()),
                    distanceM: w.totalDistance?.doubleValue(for: .meter()))
        }
        out.deleted += r.deletedObjects.map(\.uuid.uuidString)
        out.anchors["workouts"] = try NSKeyedArchiver.archivedData(withRootObject: r.newAnchor, requiringSecureCoding: true)
        return out
    }

    static func source(_ s: HKSample) -> String {
        // Third-party apps can run on an iPhone or Watch too. Their workouts
        // are useful context, but never a reference sensor for calibration.
        guard s.sourceRevision.source.bundleIdentifier.hasPrefix("com.apple.") else { return HealthSource.other }
        let model = s.device?.model ?? "", product = s.sourceRevision.productType ?? ""
        if model == "Watch" || product.hasPrefix("Watch") { return HealthSource.watch }
        if model == "iPhone" || product.hasPrefix("iPhone") { return HealthSource.iphone }
        return HealthSource.other
    }

    static func name(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .traditionalStrengthTraining, .functionalStrengthTraining: "Strength training"
        case .highIntensityIntervalTraining: "HIIT"
        case .cycling: "Cycling"
        case .running: "Run"
        case .walking: "Walk"
        case .hiking: "Hike"
        case .swimming: "Swim"
        case .rowing: "Rowing"
        case .elliptical: "Elliptical"
        case .stairClimbing, .stairs: "Stairs"
        case .yoga: "Yoga"
        case .coreTraining: "Core training"
        case .crossTraining, .mixedCardio: "Cardio"
        default: "Workout"
        }
    }
}
