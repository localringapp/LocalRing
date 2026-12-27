// Riding and driving minutes, Watch minutes, rides and calibration, on a throwaway database.
import SQLite3
import XCTest
@testable import OuraKit

final class ActivityTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var cal = Calendar(identifier: .gregorian)
    /// Ring tick 1,000,000 is 2026-10-22 08:00 local; one minute is 600 ticks.
    private var base: Date!
    private var sync: Int64 = 0

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try Store(url: dir.appendingPathComponent("t.db"))
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        base = cal.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 8))!
        sync = try store.beginSync(serial: "S", cursor: 0, anchorUnix: Int64(base.timeIntervalSince1970),
                                   anchorTicks: 1_000_000, utcOffsetMin: -240)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func at(_ minute: Double) -> Date { base.addingTimeInterval(minute * 60) }

    /// One activity record per minute in [from, to): `steps` and `met` each minute.
    private func ring(_ from: Int, _ to: Int, steps: (Int) -> Int, met: (Int) -> Double) throws {
        let events = (from..<to).map { m -> RingEvent in
            let ticks = UInt32(1_000_000 + (m + 1) * 600) // the record ends at the end of its minute
            return RingEvent(Packet(tag: 0x50, payload: le(ticks) + [UInt8(steps(m)), UInt8(met(m) * 10)]))
        }
        _ = try store.insert(events, serial: "S", syncID: sync, next: UInt32(1_000_000 + to * 600 + 1))
        try store.decode()
    }

    private func motion(_ changes: [(Double, MotionKind, Int)]) throws {
        try store.saveMotion(changes.map { MotionChange(start: at($0.0), kind: $0.1, confidence: $0.2) })
    }

    private func watch(_ kind: String, _ from: Double, _ to: Double, _ value: Double, source: String = HealthSource.watch) -> HealthSample {
        HealthSample(uuid: UUID().uuidString, source: source, kind: kind, start: at(from), end: at(to), value: value)
    }

    private func day(_ calibration: Calibration? = nil, kg: Double? = 70) throws -> ActivityDay {
        try ActivityBuilder(store: store).day(from: at(0), to: at(600), profile: BodyProfile(weightKg: kg),
                                              calibration: calibration, now: at(600))
    }

    func testRouteNeedsFreshCyclingAndStartsOnlyAfterOptIn() {
        var window = CyclingWindow()
        let now = Date()
        func allows(_ t: Date, _ accuracy: Double = 5) -> Bool {
            window.allows(timestamp: t, accuracy: accuracy, at: now)
        }
        XCTAssertFalse(allows(now))
        window.observe(MotionChange(start: now, kind: .cycling, confidence: 0), at: now)
        XCTAssertFalse(allows(now))
        window.observe(MotionChange(start: now, kind: .cycling, confidence: 2), at: now)
        XCTAssertTrue(allows(now))
        XCTAssertFalse(allows(now.addingTimeInterval(-5)))
        XCTAssertFalse(allows(now.addingTimeInterval(1)))
        XCTAssertFalse(allows(now, -1))
        XCTAssertFalse(allows(now, .nan))
        XCTAssertFalse(allows(now, 51))
        let later = now.addingTimeInterval(181)
        XCTAssertFalse(window.allows(timestamp: later, accuracy: 5, at: later))
        // The same unchanged classification can be confirmed with fresh history.
        window.observe(MotionChange(start: now, kind: .cycling, confidence: 2), at: later)
        XCTAssertTrue(window.allows(timestamp: later, accuracy: 5, at: later))
        window.observe(nil, at: later)
        XCTAssertFalse(window.isCurrent(at: later))
    }

    func testDrivingAndStaleMotionCannotExtendARoute() {
        let now = Date(), later = now.addingTimeInterval(20)
        for kind in [MotionKind.automotive, .walking, .stationary, .running, .unknown] {
            var window = CyclingWindow()
            let old = MotionChange(start: now, kind: .cycling, confidence: 2)
            window.observe(old, at: now)
            window.observe(MotionChange(start: later, kind: kind, confidence: 1), at: later)
            window.observe(old, at: later)
            XCTAssertNil(window.began)
            XCTAssertFalse(window.allows(timestamp: later, accuracy: 5, at: later))
        }
    }

    func testRideMinutesDontCountSteps() throws {
        // An hour at 90 a minute: walking 0-20, cycling 20-45, then still.
        try ring(0, 60, steps: { _ in 90 }, met: { _ in 4 })
        try motion([(0, .walking, 2), (20, .cycling, 2), (45, .stationary, 2)])
        // GPS along the ride: 1 km due north, a point a minute from 20 to 44.
        try store.saveRoute((0...24).map { i in
            RoutePoint(t: at(20 + Double(i)), lat: 41.3 + Double(i) * 0.009 / 24, lon: -72.9, speed: 0.67, accuracy: 5)
        })
        let d = try day()
        XCTAssertEqual(d.steps, 35 * 90 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(d.stepsNotCounted, 25 * 90 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(d.kcal ?? 0, 60 * ActivityBuilder.ringKcal(met: 4, kg: 70) * Calibrator.defaultKcalScale, accuracy: 0.01, "riding still burns")
        XCTAssertEqual(d.rides.count, 1)
        let r = try XCTUnwrap(d.rides.first)
        XCTAssertEqual(r.start, at(20)); XCTAssertEqual(r.end, at(45)); XCTAssertFalse(r.guessed)
        XCTAssertEqual(r.stepsNotCounted, 25 * 90 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(r.distanceM ?? 0, 1000, accuracy: 5)
        XCTAssertEqual(r.maxSpeed, 0.67)
    }

    func testLowConfidenceAndShortStretches() throws {
        try ring(0, 60, steps: { _ in 10 }, met: { _ in 2 })
        // Low-confidence cycling doesn't mask; 5 minutes of real cycling masks but isn't a ride.
        try motion([(0, .cycling, 0), (30, .cycling, 2), (35, .walking, 2)])
        let d = try day()
        XCTAssertEqual(d.stepsNotCounted, 50 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(d.rides, [])
    }

    func testDrivingMasksButOnlyEffortMakesARide() throws {
        // A car (sitting, 1.2 MET) 0-20, then the e-bike the phone also calls driving (4 MET) 30-50.
        try ring(0, 60, steps: { $0 < 20 ? 8 : 80 }, met: { $0 < 20 ? 1.2 : 4 })
        try motion([(0, .automotive, 2), (20, .walking, 1), (30, .automotive, 1), (50, .stationary, 2)])
        let d = try day()
        XCTAssertEqual(d.stepsNotCounted, (20 * 8 + 20 * 80) * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(d.rides.map(\.guessed), [true])
        XCTAssertEqual(d.rides.first?.start, at(30))
    }

    func testRideJoinsShortGaps() throws {
        try ring(0, 40, steps: { _ in 60 }, met: { _ in 4 })
        // Six minutes of cycling, a 2-minute stop, six more: one 14-minute ride.
        try motion([(0, .cycling, 2), (6, .stationary, 1), (8, .cycling, 2), (14, .walking, 2)])
        XCTAssertEqual(try day().rides.map(\.minutes), [14])
    }

    func testCyclingAndDrivingRidesDontOverlap() throws {
        // An e-bike the phone calls cycling, then driving, then cycling, then driving (4 MET all
        // along). Cycling joins into 0-14 and driving into 10-30: they overlap by 4 minutes.
        try ring(0, 40, steps: { _ in 60 }, met: { _ in 4 })
        try motion([(0, .cycling, 2), (10, .automotive, 2), (12, .cycling, 2), (14, .automotive, 2), (30, .walking, 2)])
        let rides = try day().rides
        XCTAssertEqual(rides.map(\.start), [at(0), at(14)], "the overlap stays with the cycling ride")
        XCTAssertEqual(rides.map(\.end), [at(14), at(30)])
        XCTAssertEqual(rides.map(\.guessed), [false, true])
    }

    func testACarAfterTheBikeIsJudgedOnItsOwn() throws {
        // An e-bike 0-18 (4 MET), then a car 18-28 (1.2 MET). From minute 8 the phone flickers
        // between cycling and driving (gaps of 3 minutes or less), so cycling joins into 0-18 and
        // driving into 8-28: 2.6 MET on average with the bike minutes, 1.2 without. The car is
        // judged on its own minutes, so it is no guessed ride.
        try ring(0, 40, steps: { $0 < 18 ? 80 : 5 }, met: { $0 < 18 ? 4 : 1.2 })
        try motion([(0, .cycling, 2), (8, .automotive, 2), (9, .cycling, 2), (11, .automotive, 2), (12, .cycling, 2),
                    (14, .automotive, 2), (15, .cycling, 2), (18, .automotive, 2), (28, .stationary, 2)])
        let rides = try day().rides
        XCTAssertEqual(rides.map(\.guessed), [false])
        XCTAssertEqual(rides.map(\.end), [at(18)])
    }

    func testACyclingRideInsideADrivingStretchIsCutOut() throws {
        // Driving and cycling taking turns every few minutes: cycling joins into 5-18, driving
        // into 0-30 around it. What is left of the driving is 0-5 (too short) and 18-30.
        try ring(0, 40, steps: { _ in 60 }, met: { _ in 4 })
        try motion([(0, .automotive, 2), (5, .cycling, 2), (8, .automotive, 2), (10, .cycling, 2), (13, .automotive, 2),
                    (15, .cycling, 2), (18, .automotive, 2), (30, .walking, 2)])
        let rides = try day().rides
        XCTAssertEqual(rides.map(\.start), [at(5), at(18)])
        XCTAssertEqual(rides.map(\.end), [at(18), at(30)])
        XCTAssertEqual(rides.map(\.guessed), [false, true])
    }

    func testWatchMinutesReplaceTheRing() throws {
        try ring(0, 30, steps: { _ in 50 }, met: { _ in 3 })
        // The Watch, worn 0-10: kcal in uneven intervals, and 400 steps.
        try store.saveHealth([watch(HealthKind.kcal, 0, 3.5, 7), watch(HealthKind.kcal, 3.5, 10, 13),
                              watch(HealthKind.steps, 2, 6, 400)])
        let d = try day()
        XCTAssertEqual(d.kcalFromWatch, 20, accuracy: 1e-9)
        XCTAssertEqual(d.stepsFromWatch, 400, accuracy: 1e-9)
        XCTAssertEqual(d.steps, 400 + 20 * 50 * Calibrator.defaultStepScale, accuracy: 1e-9, "ring steps only where the Watch wasn't worn")
        XCTAssertEqual(d.kcal ?? 0, 20 + 20 * ActivityBuilder.ringKcal(met: 3, kg: 70) * Calibrator.defaultKcalScale, accuracy: 1e-9)
        XCTAssertEqual(d.minutes.filter(\.watch).count, 10)
    }

    /// Regression: a strength workout recorded on Apple Watch must count toward active calories.
    /// The numbers were right once read; the app just hadn't read Health again after the Watch
    /// handed the workout to the phone. This pins the arithmetic: a workout that arrives after the
    /// day was first added up lands in active calories, total and all, the next time it is.
    func testAWatchWorkoutArrivingLaterLandsInActiveCalories() throws {
        // Ring on all day at rest-ish effort; the Watch goes on only for a 40-minute workout.
        try ring(0, 420, steps: { _ in 2 }, met: { _ in 1.2 })
        let before = try day()
        let ringOnly = 420 * ActivityBuilder.ringKcal(met: 1.2, kg: 70) * Calibrator.defaultKcalScale
        XCTAssertEqual(before.kcal ?? 0, ringOnly, accuracy: 0.01)
        XCTAssertEqual(before.kcalFromWatch, 0)

        // The Watch's samples reach the phone afterwards: 280 kcal over minutes 300 to 340, in
        // 10-second pieces as the Watch writes them in a workout, plus the workout itself.
        var samples: [HealthSample] = []
        for i in 0..<240 { samples.append(watch(HealthKind.kcal, 300 + Double(i) / 6, 300 + Double(i + 1) / 6, 280.0 / 240)) }
        samples.append(watch(HealthKind.hr, 300, 300, 120))
        try store.saveHealth(samples)
        try store.saveWorkouts([Workout(uuid: UUID().uuidString, source: HealthSource.watch, activity: "Strength training",
                                        start: at(300), end: at(340), kcal: 280, distanceM: nil)])
        let after = try day()
        XCTAssertEqual(after.kcalFromWatch, 280, accuracy: 0.01)
        // The ring's 40 minutes are replaced, never added on top.
        XCTAssertEqual(after.kcal ?? 0, ringOnly - 40 * ActivityBuilder.ringKcal(met: 1.2, kg: 70) * Calibrator.defaultKcalScale + 280, accuracy: 0.01)
        XCTAssertEqual(after.workouts.map(\.activity), ["Strength training"])

        // And in the day's summary, which is what Today and the Lock Screen show.
        let profile = BodyProfile(weightKg: 70, heightCm: 175, age: 30, sex: .male)
        let s = try SummaryBuilder(store: store, calendar: cal).summary(for: at(350), profile: profile, calibration: nil, now: at(350))
        XCTAssertGreaterThan(s.activeCalories.value ?? 0, 280)
        XCTAssertEqual((s.totalCalories?.value ?? 0) - (s.restingCalories?.value ?? 0), s.activeCalories.value ?? -1, accuracy: 0.5)

        // The day's shape for the 24-hour dial: 96 quarter hours from midnight that add up to the
        // active calories, with the workout (13:00 to 13:40) the tallest part.
        let line = try XCTUnwrap(s.activity?.timeline)
        XCTAssertEqual(line.count, 96)
        XCTAssertEqual(line.reduce(0, +), s.activeCalories.value ?? -1, accuracy: 3)
        XCTAssertEqual(line.firstIndex(of: line.max() ?? 0).map { $0 / 4 }, 13)
        XCTAssertEqual(line[0..<32].reduce(0, +), 0, "nothing before the ring's first minute at 08:00")
    }

    func testWatchHeartRateMeansWornEvenWithoutCalories() throws {
        // The ring at a desk all hour: 10 "steps" a minute at 1.8 MET.
        try ring(0, 60, steps: { _ in 10 }, met: { _ in 1.8 })
        // The Watch: calories only 0-3, heart rate at 0, 8, 16 and 25 (gaps up to 9 minutes), then
        // a lone reading at 50 (25 minutes on: it came off in between).
        try store.saveHealth([watch(HealthKind.kcal, 0, 3, 6), watch(HealthKind.steps, 10, 10.05, 4)]
                             + [0, 8, 16, 25, 50].map { watch(HealthKind.hr, $0, $0, 80) })
        let d = try day()
        let worn = d.minutes.filter(\.watch).map { Int(($0.t - Int64(at(0).timeIntervalSince1970 * 1000)) / 60_000) }
        XCTAssertEqual(worn, Array(0...25) + [50], "the quiet stretch between readings is the Watch's, the long gap isn't")
        XCTAssertEqual(d.stepsFromWatch, 4, accuracy: 1e-9)
        XCTAssertEqual(d.steps, 4 + 33 * 10 * Calibrator.defaultStepScale, accuracy: 1e-9, "no ring desk steps while the Watch was on")
        XCTAssertEqual(d.kcal ?? 0, 6 + 33 * ActivityBuilder.ringKcal(met: 1.8, kg: 70) * Calibrator.defaultKcalScale, accuracy: 1e-9)
    }

    func testIPhoneFillsOnlyMinutesNeitherWore() throws {
        // The ring 0-30; the phone counts 10 a minute 20-60, and says cycling 50-60; the Watch 40-45.
        try ring(0, 30, steps: { _ in 20 }, met: { _ in 2 })
        try motion([(0, .walking, 2), (50, .cycling, 2), (60, .stationary, 2)])
        try store.saveHealth([watch(HealthKind.steps, 20, 60, 400, source: HealthSource.iphone),
                              watch(HealthKind.kcal, 40, 45, 10), watch(HealthKind.steps, 40, 45, 30)])
        let d = try day()
        XCTAssertEqual(d.stepsFromPhone, 15 * 10, accuracy: 1e-9, "30-40 and 45-50: not the ring's minutes, not the Watch's, not riding")
        XCTAssertEqual(d.steps, 30 * 20 * Calibrator.defaultStepScale + 30 + 150, accuracy: 1e-9)
        XCTAssertEqual(d.stepsNotCounted, 100, accuracy: 1e-9, "the phone's steps while riding are left out too")
        XCTAssertEqual(d.minutes.filter { $0.source == .phone }.count, 25)
        XCTAssertTrue(d.minutes.filter { $0.source == .phone }.allSatisfy { $0.kcal == nil }, "the phone gives no calories")
        XCTAssertTrue(d.ringWorn)
    }

    func testRestingTotalDistanceAndActiveMinutes() throws {
        // 20 minutes walking briskly (5 raw ring MET -> >3 MET after default scale), 40 at a desk (1.5 MET); 100 steps a minute walking.
        try ring(0, 60, steps: { $0 < 20 ? 100 : 0 }, met: { $0 < 20 ? 5 : 1.5 })
        let profile = BodyProfile(weightKg: 80, heightCm: 180, age: 40, sex: .male)
        // Half a day in: from the start of the window to 12 hours later.
        let d = try ActivityBuilder(store: store).day(from: at(0), to: at(1440), profile: profile, calibration: nil, now: at(720))
        let bmr: Double = 10 * 80 + 6.25 * 180 - 5 * 40 + 5
        XCTAssertEqual(profile.restingKcalPerDay ?? 0, bmr, accuracy: 1e-9)
        XCTAssertEqual(d.restingKcal ?? 0, bmr / 2, accuracy: 1e-6, "resting counts every minute so far, worn or not")
        let active = (20 * ActivityBuilder.ringKcal(met: 5, kg: 80) + 40 * ActivityBuilder.ringKcal(met: 1.5, kg: 80)) * Calibrator.defaultKcalScale
        XCTAssertEqual(d.kcal ?? 0, active, accuracy: 1e-9)
        XCTAssertEqual(d.totalKcal ?? 0, active + bmr / 2, accuracy: 1e-6)
        XCTAssertEqual(d.activeMinutes, 20)
        let stride: Double = 1.8 * 0.415
        XCTAssertEqual(d.distanceM ?? 0, 2000 * Calibrator.defaultStepScale * stride, accuracy: 1e-6)
        let none = try ActivityBuilder(store: store).day(from: at(0), to: at(1440), profile: BodyProfile(weightKg: 80),
                                                         calibration: nil, now: at(720))
        XCTAssertNil(none.restingKcal); XCTAssertNil(none.totalKcal); XCTAssertNil(none.distanceM)
        XCTAssertEqual(none.activeMinutes, 20)
    }

    func testSourcesInWords() {
        XCTAssertEqual(ActivityExtras.words(["ring"]), "ring")
        XCTAssertEqual(ActivityExtras.words(["ring", "Apple Watch"]), "ring and Apple Watch")
        XCTAssertEqual(ActivityExtras.words(["ring", "Apple Watch", "iPhone"]), "ring, Apple Watch and iPhone")
        let e = ActivityExtras(stepsNotCounted: 0, stepsFromWatch: 0, kcalFromWatch: 0, rides: [], workouts: [],
                               stepsFromPhone: 900, ringWorn: false)
        XCTAssertEqual(e.sources, ["iPhone"])
    }

    func testPerMinuteSpreadsByOverlap() {
        let m = ActivityBuilder.perMinute([watch(HealthKind.kcal, 0.5, 2.5, 4)])
        let t0 = Int64(at(0).timeIntervalSince1970 * 1000)
        XCTAssertEqual(m[t0], 1); XCTAssertEqual(m[t0 + 60_000], 2); XCTAssertEqual(m[t0 + 120_000], 1)
    }

    func testPartialHealthAccessNeverZerosAnotherMetric() throws {
        try ring(0, 30, steps: { _ in 20 }, met: { _ in 3 })
        let baseline = try day()
        try store.saveHealth([watch(HealthKind.hr, 0, 0, 70), watch(HealthKind.hr, 10, 10, 70)])
        XCTAssertEqual(try day(), baseline)
        let steps = watch(HealthKind.steps, 0, 10, 100)
        try store.saveHealth([steps])
        XCTAssertEqual(try day().steps, 100 + 19 * 20 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(try day().kcal, baseline.kcal)
        try store.deleteHealth(uuids: [steps.uuid])
        try store.saveHealth([watch(HealthKind.kcal, 0, 10, 50)])
        let energy = try day()
        XCTAssertEqual(energy.steps, baseline.steps)
        XCTAssertEqual(energy.kcalFromWatch, 50)
        XCTAssertEqual(energy.kcal ?? 0, 50 + 19 * ActivityBuilder.ringKcal(met: 3, kg: 70) * Calibrator.defaultKcalScale, accuracy: 0.001)
    }

    func testSharedMinutesMustCoincideAndFinish() throws {
        try ring(0, 10, steps: { _ in 30 }, met: { _ in 3 })
        try ring(15, 45, steps: { _ in 30 }, met: { _ in 3 })
        try store.saveHealth([watch(HealthKind.kcal, 5, 45, 90)])
        let windows = try Calibrator.windows(store: store, from: at(0), to: at(45),
                                              profile: BodyProfile(weightKg: 70), now: at(42))
        XCTAssertEqual(windows.map(\.watchWorn), [false, true])
    }

    func testCalibrationFindsTheScale() throws {
        // Three hours worn together. The ring counts half what the Watch does, window by window.
        let pattern = [0, 10, 40, 80, 20, 0, 60, 90, 30, 5, 70, 15]
        for day in 0..<3 {
            let start = day * 1440
            try ring(start, start + 60, steps: { pattern[day * 4 + ($0 - start) / 15] },
                     met: { 1 + Double(pattern[day * 4 + ($0 - start) / 15]) / 10 })
        }
        var hs: [HealthSample] = []
        for minute in 0..<180 {
            let m = minute / 60 * 1440 + minute % 60
            hs.append(watch(HealthKind.kcal, Double(m), Double(m + 1), Double(pattern[minute / 15]) / 10 * 3.5 * 70 / 200))
            if pattern[minute / 15] > 0 { hs.append(watch(HealthKind.steps, Double(m), Double(m + 1), Double(pattern[minute / 15] * 2))) }
        }
        try store.saveHealth(hs)
        let c = try Calibrator.fit(store: store, from: at(0), to: at(3000), profile: BodyProfile(weightKg: 70), now: at(3000))
        XCTAssertEqual(c.steps?.activeDays, 3)
        let steps = try XCTUnwrap(c.steps)
        XCTAssertEqual(steps.scale, 2, accuracy: 1e-9)
        XCTAssertEqual(steps.r, 1, accuracy: 1e-9)
        XCTAssertEqual(steps.windows, 12)
        XCTAssertTrue(c.stepsPass)
        XCTAssertEqual(c.kcal?.scale ?? 0, 1, accuracy: 1e-6)
        XCTAssertTrue(c.kcalPass)

        // Once it passes, ring minutes get the scale (here, an hour the Watch wasn't worn).
        try ring(200, 260, steps: { _ in 10 }, met: { _ in 1 })
        let later = try ActivityBuilder(store: store).day(from: at(200), to: at(600), profile: BodyProfile(weightKg: 70),
                                                          calibration: c, now: at(600))
        XCTAssertEqual(later.steps, 60 * 10 * 2, accuracy: 1e-9)
        let s = try SummaryBuilder(store: store, calendar: cal).summary(for: at(0), profile: BodyProfile(weightKg: 70), calibration: c)
        XCTAssertEqual(s.steps.status, .confirmed)
        XCTAssertEqual(s.steps.note, "calibrated against your Apple Watch")
    }

    func testFitRejectsOneDayExtremesAndInvalidInput() throws {
        let pairs = (1...12).map { (Double($0 * 30), Double($0 * 20)) }
        let single = pairs.indices.map { at(Double($0) * 15) }
        let repeated = pairs.indices.map { at(Double($0) * 1440) }
        let one = Calibrator.fitLine(pairs, dates: single)
        let many = Calibrator.fitLine(pairs, dates: repeated)
        XCTAssertFalse(Calibration(computed: at(400), steps: one).stepsPass)
        XCTAssertTrue(Calibration(computed: at(20_000), steps: many).stepsPass)
        let extreme = Calibrator.fitLine(pairs.map { ($0.0, $0.1 * 10) }, dates: repeated)
        XCTAssertFalse(Calibration(computed: at(20_000), steps: extreme).stepsPass)
        XCTAssertNil(Calibrator.fitLine([(100, 50), (200, .infinity)]))
        XCTAssertNil(Calibrator.fitLine([(100, 50), (200, -1)]))
        XCTAssertNil(Calibrator.fitLine([(100, 50), (.nan, 0)]))
        let energy = try XCTUnwrap(Calibrator.fitLine([(100, 50), (400, 150)], matchTotals: true))
        XCTAssertEqual(energy.scale, 0.4, accuracy: 1e-10)
    }

    func testRetainedCalibrationTracksOriginWeightAndAge() throws {
        let pairs = (1...12).map { (Double($0 * 30), Double($0 * 20)) }
        let dates = pairs.indices.map { at(Double($0) * 1440) }
        let fit = try XCTUnwrap(Calibrator.fitLine(pairs, dates: dates))
        var old = Calibration(computed: at(20_000), steps: fit, kcal: fit)
        old.weightKg = 70
        var current = Calibration(computed: at(21_000))
        current.weightKg = 70
        XCTAssertEqual(current.applying(previous: old)?.kcal?.lastOverlap, dates.last)
        current.weightKg = 75
        XCTAssertEqual(current.applying(previous: old)?.steps, fit)
        XCTAssertNil(current.applying(previous: old)?.kcal)
        XCTAssertNil(old.forWeight(nil)?.kcal)
        current.ringSince = at(20_500)
        XCTAssertNil(current.applying(previous: old))
        current.ringSince = nil
        current.computed = dates.last!.addingTimeInterval(Calibrator.lookback + 1)
        XCTAssertNil(current.applying(previous: old))
    }

    func testAutomaticChecksAreBoundedWithoutLettingStaleAdjustmentsThrough() throws {
        let pairs = (1...12).map { (Double($0 * 30), Double($0 * 20)) }
        let dates = pairs.indices.map { at(Double($0) * 1440) }
        let fit = try XCTUnwrap(Calibrator.fitLine(pairs, dates: dates))
        let now = try XCTUnwrap(dates.last).addingTimeInterval(900)
        var c = Calibration(computed: now, steps: fit, kcal: fit)
        c.weightKg = 72
        XCTAssertFalse(c.needsRefresh(at: now.addingTimeInterval(300), ringSince: nil, weight: 72))
        XCTAssertTrue(c.needsRefresh(at: now.addingTimeInterval(21_600), ringSince: nil, weight: 72))
        XCTAssertTrue(c.needsRefresh(at: now, ringSince: now, weight: 72))
        XCTAssertTrue(c.needsRefresh(at: now, ringSince: nil, weight: 78))
        XCTAssertEqual(c.validAdjustment(at: now, ringSince: nil, weight: 72), c)
        XCTAssertNil(c.validAdjustment(at: now, ringSince: nil, weight: 78)?.kcal)
        XCTAssertNil(c.validAdjustment(at: now, ringSince: now, weight: 72))
        XCTAssertNil(c.validAdjustment(at: now.addingTimeInterval(Calibrator.lookback), ringSince: nil, weight: 72))
        XCTAssertNil(c.validAdjustment(at: now.addingTimeInterval(-300), ringSince: nil, weight: 72))
    }

    func testRingSwitchUsesMostRecentSuccessfulRun() throws {
        func record(_ serial: String, _ minute: Double, finished: Bool = true) throws {
            let id = try store.beginSync(serial: serial, cursor: 0, anchorUnix: Int64(at(minute).timeIntervalSince1970),
                                         anchorTicks: 1, utcOffsetMin: 0)
            if finished { try store.endSync(id: id, cursor: 5, newEvents: 2) }
        }
        try record("A", 0)
        try record("B", 5, finished: false)
        XCTAssertNil(try store.currentRingStart())
        try record("B", 10)
        try record("B", 15)
        try record("A", 2)
        XCTAssertEqual(try store.currentRingStart(), at(10))
        try record("A", 25)
        XCTAssertEqual(try store.currentRingStart(), at(25))
    }

    func testCalibrationRejectsUnrelatedCounts() throws {
        // The ring's number doesn't follow the Watch at all (desk-time "steps").
        let ringP = [12, 12, 12, 12, 13, 12, 12, 12, 12, 12, 13, 12], watchP = [0, 400, 0, 900, 0, 50, 700, 0, 0, 300, 0, 1000]
        try ring(0, 180, steps: { ringP[$0 / 15] }, met: { _ in 1.3 })
        var hs: [HealthSample] = []
        for w in 0..<12 {
            hs.append(watch(HealthKind.kcal, Double(w * 15), Double(w * 15 + 15), 5))
            if watchP[w] > 0 { hs.append(watch(HealthKind.steps, Double(w * 15), Double(w * 15 + 15), Double(watchP[w]))) }
        }
        try store.saveHealth(hs)
        let c = try Calibrator.fit(store: store, from: at(0), to: at(600), profile: BodyProfile(weightKg: 70), now: at(600))
        XCTAssertLessThan(c.steps?.r ?? 1, 0.7)
        XCTAssertFalse(c.stepsPass)
    }

    func testCalibrationSkipsRidesAndUnwornTime() throws {
        try ring(0, 60, steps: { _ in 50 }, met: { _ in 3 })
        try motion([(0, .cycling, 2), (60, .stationary, 2)])
        try store.saveHealth((0..<60).map { watch(HealthKind.kcal, Double($0), Double($0 + 1), 1) })
        let c = try Calibrator.fit(store: store, from: at(0), to: at(600), profile: BodyProfile(weightKg: 70), now: at(600))
        XCTAssertNil(c.steps, "riding windows don't count toward the step fit")
        XCTAssertEqual(c.kcal?.windows, 4)
    }

    func testMotionSpansClipAndRunToNow() throws {
        try motion([(-30, .walking, 2), (10, .cycling, 1)])
        let spans = try store.motionSpans(from: at(0), to: at(60), now: at(40))
        XCTAssertEqual(spans, [MotionSpan(start: at(0), end: at(10), kind: .walking, confidence: 2),
                               MotionSpan(start: at(10), end: at(40), kind: .cycling, confidence: 1)])
    }

    func testPhoneTablesTravelInAMerge() throws {
        try ring(0, 5, steps: { _ in 1 }, met: { _ in 1 })
        try motion([(1, .walking, 2)])
        try store.saveHealth([watch(HealthKind.kcal, 1, 2, 3)])
        try store.saveWorkouts([Workout(uuid: "w", source: HealthSource.watch, activity: "Strength training",
                                        start: at(1), end: at(3), kcal: 40, distanceM: nil)])
        try store.saveRoute([RoutePoint(t: at(2), lat: 1, lon: 2, speed: nil, accuracy: nil)])
        let copy = try Store(url: dir.appendingPathComponent("copy.db"))
        try copy.merge(from: store.url)
        XCTAssertEqual(try copy.motionSpans(from: at(0), to: at(5), now: at(5)).count, 1)
        XCTAssertEqual(try copy.healthSamples(HealthKind.kcal, from: at(0), to: at(5)).count, 1)
        XCTAssertEqual(try copy.workouts(from: at(0), to: at(5)).map(\.kcal), [40])
        XCTAssertEqual(try copy.route(from: at(0), to: at(5)).count, 1)

        // A Mac history file has none of these tables; merging it still works.
        store.checkpoint() // so the one file holds everything
        XCTAssertEqual(try copy.merge(from: try stripped(store.url)), 0, "same events again; no error over the missing tables")
    }

    /// A copy of `url` with the phone tables dropped (ring-only archive).
    private func stripped(_ url: URL) throws -> URL {
        let out = dir.appendingPathComponent("stripped.db")
        try FileManager.default.copyItem(at: url, to: out)
        var db: OpaquePointer?
        sqlite3_open(out.path, &db)
        for t in Store.phoneTables { sqlite3_exec(db, "DROP TABLE \(t)", nil, nil, nil) }
        sqlite3_close(db)
        return out
    }

    func testFitLineScaleAndAgreement() throws {
        // The Watch counts 72% of the ring's steps, window by window.
        let f = try XCTUnwrap(Calibrator.fitLine([(100, 72), (200, 144), (50, 36)]))
        XCTAssertEqual(f.scale, 0.72, accuracy: 1e-9)
        XCTAssertEqual(f.r, 1, accuracy: 1e-9)
        XCTAssertEqual(f.windows, 3)
        XCTAssertEqual(f.ringTotal, 350)
        XCTAssertEqual(f.referenceTotal, 252)
        // Too little to fit, or a ring that counted nothing: no fit, not a division by zero.
        XCTAssertNil(Calibrator.fitLine([(100, 72)]))
        XCTAssertNil(Calibrator.fitLine([(0, 72), (0, 50)]))
        // A reference that never changes shows no agreement: r is 0, not NaN.
        let flat = try XCTUnwrap(Calibrator.fitLine([(100, 50), (200, 50)]))
        XCTAssertEqual(flat.r, 0)
        XCTAssertTrue(flat.scale.isFinite)
    }

    func testDefaultScalesApplyUntilPersonalCalibrationPassesAndOverrideIndependently() throws {
        // 20 minutes from an earlier ring (0-20), 20 minutes from the current ring (20-40).
        try ring(0, 40, steps: { _ in 100 }, met: { _ in 4 })
        let rawKcalPerMin = ActivityBuilder.ringKcal(met: 4, kg: 70)

        // Without calibration, default Ring 4 scales apply to all ring minutes.
        let uncalibrated = try day()
        XCTAssertEqual(uncalibrated.steps, 40 * 100 * Calibrator.defaultStepScale, accuracy: 1e-9)
        XCTAssertEqual(uncalibrated.kcal ?? 0, 40 * rawKcalPerMin * Calibrator.defaultKcalScale, accuracy: 1e-9)
        let uncalSummary = try SummaryBuilder(store: store, calendar: cal).summary(for: at(0), profile: BodyProfile(weightKg: 70))
        XCTAssertEqual(uncalSummary.steps.status, .unconfirmed)
        XCTAssertTrue(uncalSummary.steps.note?.contains("default scale") == true)

        // A calibration that passes for steps (0.90) but NOT calories, starting at minute 20:
        // minutes 0-20 (before ringSince) keep default scales; minutes 20-40 use 0.90 for steps
        // and still fall back to default 0.65 for calories.
        let stepPairs = (1...12).map { (Double($0 * 30), Double($0 * 27)) } // exact 0.90 scale, total ref > 1000
        let dates = stepPairs.indices.map { at(Double($0) * 1440) }
        let passingSteps = try XCTUnwrap(Calibrator.fitLine(stepPairs, dates: dates))
        let failingKcal = try XCTUnwrap(Calibrator.fitLine([(10, 10), (20, 20)], dates: [at(0), at(15)], matchTotals: true))
        var partial = Calibration(computed: at(20_000), steps: passingSteps, kcal: failingKcal)
        partial.ringSince = at(20)
        partial.weightKg = 70
        XCTAssertTrue(partial.stepsPass)
        XCTAssertFalse(partial.kcalPass)

        let mixed = try day(partial)
        XCTAssertEqual(mixed.steps, 20 * 100 * Calibrator.defaultStepScale + 20 * 100 * 0.90, accuracy: 1e-9)
        XCTAssertEqual(mixed.kcal ?? 0, 40 * rawKcalPerMin * Calibrator.defaultKcalScale, accuracy: 1e-9)
    }
}
