import XCTest
@testable import OuraKit

final class LocalDataTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = UUID().uuidString
    private var preferences: UserDefaults!
    private var store: Store!

    override func setUpWithError() throws {
        preferences = UserDefaults(suiteName: suite)
        store = try Store(url: directory.appendingPathComponent("local.db"))
    }

    override func tearDownWithError() throws {
        store = nil
        preferences.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    func testOnlyVerifiedPairingSurvivesAsActiveAfterRelaunch() throws {
        let first = UUID(), next = UUID()
        let reader = try store.reader()
        XCTAssertEqual(try reader.pairing(), .none)
        try store.savePairing(.verified(first))
        XCTAssertEqual(try reader.pairing().verifiedID, first)
        try store.savePairing(.pending(next, installing: true))
        XCTAssertNil(try reader.pairing().verifiedID)
        XCTAssertEqual(try reader.pairing(), .pending(next, installing: true))
        try store.savePairing(.pending(next, installing: false))
        XCTAssertEqual(try reader.pairing(), .pending(next, installing: false))
        try store.savePairing(.verified(next))
        XCTAssertEqual(try reader.pairing().verifiedID, next)
        XCTAssertNil(try reader.pairing().pendingID)
        XCTAssertNil(try reader.local("pendingInstall", as: Bool.self))
        try store.savePairing(.none)
        XCTAssertEqual(try reader.pairing(), .none)
    }

    func testChangingToAnEarlierKeyExpiresTheInstallationIntent() throws {
        let id = UUID()
        try store.savePairing(.pending(id, installing: true))
        try store.savePairing(store.pairing().withEarlierKey)
        XCTAssertEqual(try store.reader().pairing(), .pending(id, installing: false))
        XCTAssertEqual(Store.Pairing.verified(id).withEarlierKey, .verified(id))
        XCTAssertEqual(Store.Pairing.none.withEarlierKey, .none)
    }

    func testIncompleteEraseBlocksAnotherPairingEvenAfterRestart() throws {
        XCTAssertFalse(try store.needsEraseRetry())
        try store.savePairing(.verified(UUID()))
        try store.eraseLocalHistory()
        try store.reopen()
        XCTAssertTrue(try store.needsEraseRetry())
        var touchedKeychain = false
        XCTAssertThrowsError(try store.savePairing(.pending(UUID(), installing: true)) { touchedKeychain = true })
        XCTAssertFalse(touchedKeychain)
        XCTAssertEqual(try store.pairing(), .none)
        try store.eraseLocalHistory()
        try store.setLocal(nil as Bool?, for: "erasePending")
        try store.savePairing(.pending(UUID(), installing: false))
        XCTAssertFalse(try store.needsEraseRetry())
    }

    func testEraseRemovesOnlyOwnedFilesAndDoesNotFollowLinks() throws {
        let fm = FileManager.default
        let docs = directory.appendingPathComponent("Documents")
        let scratch = directory.appendingPathComponent("tmp")
        let widget = directory.appendingPathComponent("snapshot.json")
        let other = directory.appendingPathComponent("unrelated.db")
        for folder in [docs, scratch] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let allowed = [widget, directory.appendingPathComponent("diagnostics.log"),
                       docs.appendingPathComponent("import.db-wal"), docs.appendingPathComponent("import-failed.db")]
            + ["activity.db", "activity.db-shm", "diagnostics.txt", "ring-2000-01-01.db",
               "ring-2000-01-01.db-journal", "import-archive.db", "calibration.json"].map { scratch.appendingPathComponent($0) }
        let untouched = [other, docs.appendingPathComponent("other.db"), scratch.appendingPathComponent("activity.db.bak"),
                         scratch.appendingPathComponent("ring-nothing.db"), scratch.appendingPathComponent("other.json")]
        for item in allowed + untouched { try Data().write(to: item) }
        let link = docs.appendingPathComponent("ring.key")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        var erased = false
        func finish() throws {
            try store.finishLocalErase(widget: widget, documents: docs, temporary: scratch) { erased = true }
        }
        XCTAssertThrowsError(try finish(), "No history erase has been committed")
        XCTAssertTrue(fm.fileExists(atPath: widget.path))
        XCTAssertFalse(erased)
        try store.eraseLocalHistory()
        try finish()
        XCTAssertTrue(erased)
        XCTAssertFalse(try store.needsEraseRetry())
        for item in allowed + [link] { XCTAssertFalse(fm.fileExists(atPath: item.path)) }
        for item in untouched { XCTAssertTrue(fm.fileExists(atPath: item.path)) }
    }

    func testEraseKeepsRetryMarkerUntilContainersAndKeysAreCleared() throws {
        let fm = FileManager.default
        let widget = directory.appendingPathComponent("snapshot.json")
        let unexpected = widget.appendingPathComponent("keep")
        try fm.createDirectory(at: widget, withIntermediateDirectories: true)
        try Data().write(to: unexpected)
        var attempts = 0
        func finish(_ target: URL?, _ docs: URL?) throws {
            try store.finishLocalErase(widget: target, documents: docs, temporary: directory) {
                attempts += 1
                if attempts == 1 { throw OuraError("Synthetic Keychain failure") }
            }
        }
        try store.eraseLocalHistory()
        XCTAssertThrowsError(try finish(nil, directory))
        XCTAssertThrowsError(try finish(widget, nil))
        XCTAssertThrowsError(try finish(widget, directory), "Never recursively remove a directory")
        XCTAssertTrue(fm.fileExists(atPath: unexpected.path))
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(try store.needsEraseRetry())
        try fm.removeItem(at: widget)
        XCTAssertThrowsError(try finish(widget, directory))
        XCTAssertEqual(attempts, 1)
        try store.reopen()
        XCTAssertTrue(try store.needsEraseRetry())
        try finish(widget, directory)
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(try store.needsEraseRetry())
    }

    func testFailedCredentialWritesKeepPreviousPairing() throws {
        let id = UUID()
        try store.savePairing(.verified(id))
        XCTAssertThrowsError(try store.savePairing(.pending(UUID(), installing: true)) {
            throw OuraError("Keychain unavailable")
        })
        XCTAssertEqual(try store.pairing(), .verified(id))
        let reader = try store.reader()
        var touchedKeychain = false
        XCTAssertThrowsError(try reader.savePairing(.none) { touchedKeychain = true })
        XCTAssertFalse(touchedKeychain)
    }

    func testMigrationKeepsThePhoneIndependentAndIdempotent() throws {
        let original = BodyProfile(weightKg: 75)
        let id = UUID()
        preferences.set(try JSONEncoder().encode(original), forKey: "profile")
        preferences.set(id.uuidString, forKey: "ringPeripheralID")
        preferences.set(Data([1]), forKey: "exportBookmark")
        preferences.set(true, forKey: "healthConnected")
        preferences.set(Data([1]), forKey: "healthAnchors")
        try store.migrateSettings(from: preferences, keepConnections: true)
        let read = try store.reader()
        XCTAssertEqual(try read.local("profile", as: BodyProfile.self), original)
        XCTAssertEqual(try read.local("ringPeripheralID", as: UUID.self), id)
        XCTAssertEqual(try read.local("legacyCopies", as: Bool.self), true)
        XCTAssertNil(try read.local("healthAnchors", as: [String: Data].self))
        for key in ["profile", "ringPeripheralID", "exportBookmark", "healthConnected", "healthAnchors"] {
            XCTAssertNil(preferences.object(forKey: key))
        }
        try store.setLocal(BodyProfile(weightKg: 80), for: "profile")
        preferences.set(try JSONEncoder().encode(original), forKey: "profile")
        try store.migrateSettings(from: preferences, keepConnections: true)
        XCTAssertEqual(try read.local("profile", as: BodyProfile.self)?.weightKg, 80)
        let clean = try Store(url: directory.appendingPathComponent("second.db"))
        try clean.merge(from: store.url)
        XCTAssertNil(try clean.local("profile", as: BodyProfile.self))
        XCTAssertNil(try clean.local("ringPeripheralID", as: UUID.self))
    }

    func testRestoreNeverReactivatesOldPermissionsOrPairing() throws {
        preferences.set(UUID().uuidString, forKey: "ringPeripheralID")
        preferences.set(try JSONEncoder().encode(BodyProfile(weightKg: 75)), forKey: "profile")
        preferences.set(9000, forKey: "stepGoal")
        preferences.set(true, forKey: "onboarded")
        for flag in ["healthConnected", "trackRides", "ringPickedHere", "askAuthorized"] { preferences.set(true, forKey: flag) }
        try store.migrateSettings(from: preferences, keepConnections: false)
        XCTAssertNil(try store.local("ringPeripheralID", as: UUID.self))
        XCTAssertNil(try store.local("profile", as: BodyProfile.self))
        XCTAssertNil(try store.local("stepGoal", as: Int.self))
        XCTAssertEqual(try store.local("onboarded", as: Bool.self), false)
        for flag in ["healthConnected", "trackRides", "ringPickedHere", "askAuthorized"] {
            XCTAssertNil(try store.local(flag, as: Bool.self))
        }
    }

    func testFailedMigrationKeepsOriginalSettings() throws {
        let data = try JSONEncoder().encode(BodyProfile(weightKg: 72))
        preferences.set(data, forKey: "profile")
        let reader = try store.reader()
        XCTAssertThrowsError(try reader.migrateSettings(from: preferences, keepConnections: true))
        XCTAssertEqual(preferences.data(forKey: "profile"), data)
    }

    func testHealthDeletesAndResetsNeverAffectRingHistory() throws {
        let now = Date()
        let sample = HealthSample(uuid: "sample", source: HealthSource.watch, kind: HealthKind.steps,
                                  start: now, end: now.addingTimeInterval(10), value: 12)
        let workout = Workout(uuid: "workout", source: HealthSource.watch, activity: "Run",
                              start: now, end: now.addingTimeInterval(120), kcal: nil, distanceM: nil)
        let key = UUID()
        try store.setLocal(key, for: "ringPeripheralID")
        try store.setLocal(true, for: "healthConnected")
        try store.applyHealth(samples: [sample], workouts: [workout], deleted: [], anchors: [:], replacing: true)
        try store.setLocal(Calibration(computed: now), for: "appliedCalibration")
        let anchors = ["steps": Data([2])]
        try store.applyHealth(samples: [], workouts: [], deleted: ["sample"], anchors: anchors, replacing: false)
        XCTAssertTrue(try store.healthSamples(HealthKind.steps, from: now, to: now.addingTimeInterval(200)).isEmpty)
        XCTAssertEqual(try store.local("healthAnchors", as: [String: Data].self), anchors)
        XCTAssertNil(try store.local("appliedCalibration", as: Calibration.self))
        XCTAssertEqual(try store.workouts(from: now, to: now.addingTimeInterval(200)).count, 1)
        try store.clearHealth()
        XCTAssertTrue(try store.workouts(from: now, to: now.addingTimeInterval(200)).isEmpty)
        XCTAssertNil(try store.local("healthAnchors", as: [String: Data].self))
        XCTAssertNil(try store.local("healthConnected", as: Bool.self))
        XCTAssertEqual(try store.local("ringPeripheralID", as: UUID.self), key)
    }

    func testRefreshOnlyReplacesHealthWithinTheQueriedInterval() throws {
        // The store deliberately records times at millisecond resolution.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-365 * 86400)
        let added = [old, now].enumerated().map { i, when in
            HealthSample(uuid: "sample-\(i)", source: HealthSource.iphone, kind: HealthKind.steps,
                         start: when, end: when.addingTimeInterval(60), value: 100)
        }
        let workouts = [old, now].enumerated().map { i, when in
            Workout(uuid: "work-\(i)", source: HealthSource.other, activity: "Run",
                    start: when, end: when.addingTimeInterval(600), kcal: nil, distanceM: nil)
        }
        try store.applyHealth(samples: added, workouts: workouts, deleted: [], anchors: [:], replacing: false)
        try store.applyHealth(samples: [], workouts: [], deleted: [], anchors: [:], replacing: true,
                              since: now.addingTimeInterval(-Calibrator.lookback))
        let first = old.addingTimeInterval(-60), last = now.addingTimeInterval(1000)
        XCTAssertEqual(try store.healthSamples(HealthKind.steps, from: first, to: last), [added[0]])
        XCTAssertEqual(try store.workouts(from: first, to: last), [workouts[0]])
        XCTAssertTrue(try store.hasHealthCopies())
        try store.clearHealth()
        XCTAssertFalse(try store.hasHealthCopies())
    }

    func testDisablingMotionDoesNotExtendTheLastDrive() throws {
        let now = Date(timeIntervalSince1970: 1234567800)
        let driving = MotionChange(start: now.addingTimeInterval(-600), kind: .automotive, confidence: 2)
        try store.saveMotion([driving])
        try store.setLocal(true, for: "trackRides")
        try store.stopMotion(at: now)
        XCTAssertEqual(try store.local("trackRides", as: Bool.self), false)
        let nextHour = now.addingTimeInterval(3600)
        let spans = try store.motionSpans(from: driving.start, to: nextHour, now: nextHour)
        XCTAssertEqual(spans.map(\.kind), [.automotive, .unknown])
        XCTAssertEqual(spans.first?.end, now)
        try store.clearLocation(includingMotion: true)
        XCTAssertNil(try store.lastMotionStart())
    }

    func testOldSettingsWithDifferentJSONShapesDoNotLockTheHistory() throws {
        preferences.set(try JSONEncoder().encode(["weightKg": "unsupported"]), forKey: "profile")
        preferences.set(10_000, forKey: "stepGoal")
        try store.migrateSettings(from: preferences, keepConnections: true)
        XCTAssertThrowsError(try store.local("profile", as: BodyProfile.self))
        XCTAssertNil(try store.preference("profile", as: BodyProfile.self))
        XCTAssertEqual(try store.preference("stepGoal", as: Int.self), 10_000)
        try store.setLocal(BodyProfile(weightKg: 65), for: "profile")
        XCTAssertEqual(try store.preference("profile", as: BodyProfile.self)?.weightKg, 65)
    }

    func testConfirmedEraseDoesNotResurrectOldHistoryOrRestoredPreferences() throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let serial = "synthetic"
        try store.saveDevice(serial: serial, hardware: "demo", firmware: "demo")
        let sync = try store.beginSync(serial: serial, cursor: 0, anchorUnix: Int64(time.timeIntervalSince1970),
                                       anchorTicks: 1, utcOffsetMin: 0)
        _ = try store.insert([RingEvent(Packet(tag: 1, payload: [1, 0, 0, 0, 3]))], serial: serial, syncID: sync, next: 2)
        try store.endSync(id: sync, cursor: 2, newEvents: 1)
        try store.setLocal(BodyProfile(weightKg: 70), for: "profile")
        try store.setLocal(UUID(), for: "ringPeripheralID")
        try store.saveMotion([MotionChange(start: time, kind: .cycling, confidence: 2)])
        try store.saveHealth([HealthSample(uuid: "test", source: HealthSource.watch, kind: HealthKind.steps,
                                           start: time, end: time.addingTimeInterval(30), value: 70)])
        try store.saveRoute([RoutePoint(t: time, lat: 0, lon: 0, speed: nil, accuracy: 1)])
        let reader = try store.reader()
        XCTAssertThrowsError(try reader.eraseLocalHistory())
        XCTAssertEqual(try store.eventCount(), 1)
        try store.eraseLocalHistory()
        try store.eraseLocalHistory()
        preferences.set(try JSONEncoder().encode(BodyProfile(weightKg: 65)), forKey: "profile")
        try store.migrateSettings(from: preferences, keepConnections: true)
        XCTAssertNil(try reader.local("profile", as: BodyProfile.self))
        XCTAssertNil(try reader.local("ringPeripheralID", as: UUID.self))
        XCTAssertEqual(try reader.cursor(serial: serial), 0)
        XCTAssertNil(try reader.lastSync())
        XCTAssertNil(try reader.lastMotionStart())
        XCTAssertEqual(try reader.eventCount(), 0)
        XCTAssertFalse(try reader.hasHealthCopies())
        XCTAssertTrue(try reader.route(from: time, to: time.addingTimeInterval(120)).isEmpty)
    }

    func testWidgetDoesNotReceiveHiddenOrUnneededData() throws {
        var snap = WidgetSnapshot.placeholder
        snap.today.activity = ActivityExtras(stepsNotCounted: 123, stepsFromWatch: 321, kcalFromWatch: 45,
                                              rides: [], workouts: [], timeline: [1, 2])
        snap.today.spo2 = Metric(value: 99, status: .unconfirmed)
        snap.visibility = TodayVisibility(rules: [.heartRate: .never])
        let reduced = snap.forDisplay()
        XCTAssertNil(reduced.today.heartRate.value)
        XCTAssertNil(reduced.today.spo2.value)
        XCTAssertEqual(reduced.today.activity?.timeline, [1, 2])
        XCTAssertEqual(reduced.today.activity?.stepsFromWatch, 0)
        snap.visibility?[.steps] = .never
        XCTAssertNil(snap.forDisplay().today.steps.value)
        XCTAssertNil(snap.forDisplay().today.activity)
    }
}
