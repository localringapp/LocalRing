// App state and the ring worker. Bluetooth work blocks a private serial queue (never the main
// thread); results are published back on the main actor for SwiftUI.
//
// Sync model: connect, sync, disconnect (the ring pushes nothing on its own). Syncs run when the
// app opens, on pull-to-refresh, and in the background: once the app is off screen it leaves an
// armed connection request with iOS that starts 20 minutes later and completes whenever the ring
// is in range (RingLink.arm). iOS wakes or relaunches the app for it, and the app syncs (20 s at
// most, against 5 minutes for a sync the app asked for), then arms again, after about 5 minutes
// instead if that sync left history behind. The delay is what stops the ring, which advertises
// again within seconds, from being reconnected in a loop; if wakes still come faster than that,
// arming stops until the app is next opened. While the app is on screen no request is left: it
// syncs itself, and a pending request is what a sync would first have to withdraw. A failed
// connection is tried again by itself (3 attempts for a sync the app asked for, 2 in the background
// when time allows). Background refresh and an overnight processing task are the backups.
//
// Closed apps: iOS 26 relaunches an app for its Bluetooth requests after a swipe-away in the app
// switcher only if it set up its accessory with AccessorySetupKit (AccessorySetup.swift), so the
// ring is handed to it once. The app never needs an external data folder.
import BackgroundTasks
import CoreBluetooth
import Foundation
import LocalAuthentication
@preconcurrency import OuraKit
import SwiftUI
import UIKit
import WidgetKit

@MainActor
final class RingModel: ObservableObject {
    static let shared = RingModel()
    private nonisolated static var bundlePrefix: String { Bundle.main.bundleIdentifier ?? "com.example.localring" }
    nonisolated static var refreshTaskID: String { "\(bundlePrefix).sync" }
    /// Runs even after a swipe-away (Apple DTS, forum 840468), usually overnight on the charger.
    nonisolated static var processingTaskID: String { "\(bundlePrefix).process" }

    @Published private(set) var today: DaySummary = .empty(Calendar.current.startOfDay(for: Date()))
    /// Today's daytime heart-rate readings, for the chart.
    @Published private(set) var bursts: [SummaryBuilder.Burst] = []
    @Published private(set) var lastSync: Date?
    @Published private(set) var busy: String? {
        didSet { if busy == nil { ringSearch?.cancel(); ringSearch = nil; ringOutOfReach = false } }
    }
    /// A sync has waited longer for the ring than a connection normally takes. It keeps trying,
    /// for minutes, so the screen says what helps instead of only turning its spinner. (A ring that
    /// stopped answering a tester's phone came back once it was on its charger.)
    @Published private(set) var ringOutOfReach = false
    private var ringSearch: Task<Void, Never>?
    /// 221 of 224 logged connections took 10 s or less.
    private static let usualConnect: Duration = .seconds(12)
    @Published private(set) var lastError: String?
    @Published private(set) var keyFingerprint: String?
    /// Events stored (Ring, Advanced). Counted off the main thread, a moment after new events
    /// arrive: a full count reads the whole events index, over a million rows and growing.
    @Published private(set) var eventCount = 0
    /// Any event stored at all (the first-run screen).
    @Published private(set) var hasEvents = false
    /// The newest event's row. It moves whenever events arrive and costs nothing to read, so it
    /// tells a refresh that the cached nights are out of date, and a sync that it brought new events.
    private var newestEvent: Int64 = -1
    private var countTask: Task<Void, Never>?
    @Published private(set) var tagCounts: [(tag: UInt8, count: Int)] = []
    @Published private(set) var liveBattery: Int?
    @Published var profile = BodyProfile() {
        didSet {
            guard storageReady, !erasing else { return }
            save(profile, "profile")
            if profile.weightKg != oldValue.weightKg {
                appliedCalibration = appliedCalibration?.forWeight(profile.weightKg)
                calibration?.kcal = nil
                profileCheck?.cancel()
                profileCheck = Task {
                    do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                    self.updateActivity()
                }
            }
            refresh()
        }
    }
    private var profileCheck: Task<Void, Never>?
    @Published var stepGoal = 8000 { didSet { save(stepGoal, "stepGoal"); refresh() } }
    @Published var visibility = TodayVisibility() { didSet { save(visibility, "visibility"); refresh() } }
    @Published var pausedUntil: Date? { didSet { save(pausedUntil, "pausedUntil") } }
    @Published private(set) var measurement: Measurement?
    @Published private(set) var spot: [MeasureKind: SpotReading] = [:] { didSet { save(spot, "spotReadings") } }
    @Published private(set) var calibration: Calibration? { didSet { save(calibration, "calibration") } }
    @Published private(set) var appliedCalibration: Calibration? { didSet { save(appliedCalibration, "appliedCalibration") } }
    @Published private(set) var healthConnected = false { didSet { save(healthConnected, "healthConnected") } }
    @Published private(set) var lastHealthRead: Date? { didSet { save(lastHealthRead, "lastHealthRead") } }
    @Published private(set) var healthStatus: String?
    @Published private(set) var hasHealthCopies = false
    @Published private(set) var updatingHealth = false
    @Published private(set) var motionEnabled = false { didSet { save(motionEnabled, "motionEnabled") } }
    @Published private(set) var motionPending = false
    @Published private(set) var trackRides = false {
        didSet {
            guard storageReady, !erasing else { return }
            save(trackRides, "trackRides")
            if trackRides { tracker.start() } else { tracker.stop(); trackerStatus = nil }
        }
    }
    @Published private(set) var trackerStatus: String?
    @Published private(set) var lastBackgroundSync: Date? { didSet { save(lastBackgroundSync, "lastBackgroundSync") } }
    @Published private(set) var legacyCopies = false
    @Published private(set) var storageReady = false
    @Published private(set) var ownerSession = UUID()
    @Published private(set) var erasing = false
    @Published var eraseNotice: String?
    @Published private(set) var needsEraseRetry = false
    @Published var onboarded = false { didSet { save(onboarded, "onboarded") } }
    @Published var onboardingOpen = false { didSet { save(onboardingOpen, "onboardingStarted") } }
    /// Background syncs stopped by the loop guard (until the app is opened).
    @Published private(set) var backgroundPaused = false
    /// The ring is set up with AccessorySetupKit, so background syncs survive closing the app.
    @Published private(set) var accessorySetUp = false { didSet { save(accessorySetUp, "askAuthorized") } }
    /// Why iOS launched the app (from the launch options), set by the app delegate before the
    /// model is made. Neither for a launch the person made or one for a background task.
    static var launch = (bluetooth: false, location: false)

    /// How long after a sync the armed connection request starts.
    nonisolated static let backgroundInterval: TimeInterval = 20 * 60
    /// The same after a sync that ran out of time with history left. Above the loop guard's
    /// 5 minutes, so catching up can never trip it.
    nonisolated static let catchUpInterval: TimeInterval = 5 * 60 + 30
    /// Recent armed-connection wakes, for the loop guard.
    private var wakes: [Date] = []
    /// When a sync last started, whoever asked and however it ended: what wakes are spaced by.
    private var lastSyncAttempt: Date?
    /// The least time between syncs started by the ring coming into range (see `ringNearby`).
    nonisolated static let minimumGap: TimeInterval = 15 * 60
    private var syncGap: TimeInterval = RingModel.minimumGap
    /// iOS refuses delayed reconnect requests on this phone (found on iOS 27.2). Remembered per
    /// build, so each new build tries the delay once more.
    @Published private(set) var delayRefused = false
    /// Keep the ring connected between background syncs where iOS refuses the delay (Ring, Advanced).
    @Published var stayConnected = UserDefaults.standard.object(forKey: "stayConnected") as? Bool ?? true {
        didSet { UserDefaults.standard.set(stayConnected, forKey: "stayConnected") }
    }
    /// The same where iOS accepts the delay. Off unless asked for: it uses more of the ring's battery, but
    /// a ring that only answers on its charger can be connected there and then put on.
    @Published private(set) var holdAnyway = UserDefaults.standard.bool(forKey: "holdConnection")
    /// The link is left open after a sync instead of being closed.
    var keepsConnection: Bool { delayRefused ? stayConnected : holdAnyway }
    /// The last sync couldn't reach the ring. A request stays with iOS, and the ring syncs when it answers.
    @Published private(set) var waitingForRing = false
    /// How recent connections went (Ring, Advanced, Connection record).
    @Published private(set) var connectionRecord = ConnectionRecord()
    /// What the ring itself noted about its connections, for the same report.
    private var ringLog: [RingLogEntry] = []
    /// When the ring wasn't running, oldest first.
    @Published private(set) var ringStops: [RingStop] = []
    /// The last such stretch, worth telling for two days if it was long enough to miss readings.
    var recentStop: RingStop? {
        ringStops.last.flatMap { $0.duration >= 1800 && $0.to > Date().addingTimeInterval(-48 * 3600) ? $0 : nil }
    }
    /// The ring has stopped by itself lately, so silence may mean it has done so again.
    var stopsByItself: Bool { ringStops.contains { $0.duration >= 1800 && $0.to > Date().addingTimeInterval(-14 * 86_400) } }
    @Published private(set) var ringFirmware: String?
    /// The Trends tab: one point per day, oldest first.
    @Published private(set) var trend: [DayPoint] = []
    @Published private(set) var trendLoading = false
    /// What the charts are being added up for now, and what was asked for meanwhile.
    private struct TrendAsk: Equatable { let days: Int; let lastSync: Date?; let day: Date }
    private var trendRunning: TrendAsk?
    private var trendNext: TrendAsk?
    private var trendTask: Task<Void, Never>?

    private let worker = DispatchQueue(label: "ring-worker", qos: .userInitiated)
    private let health = HealthBridge()
    private let tracker = RideTracker()
    private var activityRunning = false
    private var activityAgain = false
    /// HealthKit's "done" callbacks for changes not yet read (watchHealth).
    private var healthChanged: [@Sendable () -> Void] = []
    /// Reject completions from reads that began before a disconnect or erase.
    private var healthSession = 0
    private var motionSession = 0
    private var refetchHealth = false
    private var explicitCalibration = false
    @Published private(set) var checkingActivity = false
    private var stopFlag: StopFlag?
    private var queuedMeasure: MeasureKind?
    /// Incremented when a new run starts or a running sync is cancelled for setup, so stale completions do nothing.
    private var runID = 0
    /// Nil while AccessorySetupKit is setting the ring up (no Bluetooth central may exist then).
    private var link: FrameLink?
    private var store: Store!
    /// A second connection for the screen's reads on the main thread (`Store.reader`): they never
    /// wait behind the worker's writes, which can take seconds (a merge, a re-read), and never
    /// see half of one. Nil if it didn't open; then it is tried again at the next read, and
    /// meanwhile the screen reads through `store`.
    private var reader: Store?
    /// Where the screen reads.
    private var screenStore: Store? {
        if reader == nil, let store { reader = try? store.reader() }
        return reader ?? store
    }
    private lazy var accessories = AccessorySetup()
    /// The ring still has to be handed to AccessorySetupKit (done when the app is next on screen).
    private var migrationDue = false
    /// A sync asked for while Bluetooth was down for AccessorySetupKit; it runs once Bluetooth is back.
    private var syncWhenLinkReady = false
    /// What the widget last showed, to reload it only when that changes (iOS limits reloads).
    private var widgetKey: String?
    private var widgetDirty = false
    /// Keeps finished nights cached between refreshes; reset when the store is replaced.
    private var readinessBuilder: ReadinessBuilder?
    @Published private var pairing: Store.Pairing = .none
    private var ringID: UUID? { pairing.verifiedID }
    private var pendingID: UUID? { pairing.pendingID }
    var canReselect: Bool { pendingID != nil && !isPaused && hasKey }

    static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ring.db")
    }

    private init() {
        openStore()
        NotificationCenter.default.addObserver(forName: UIApplication.significantTimeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Route points go to the store on the worker, like every other write.
        tracker.onPoints = { [weak self] session, points in
            Task { @MainActor in
                guard let self, !self.erasing, self.trackRides, self.motionEnabled, self.tracker.session == session,
                      let store = self.store else { return }
                self.worker.async { try? store.saveRoute(points) }
            }
        }
        tracker.onStatus = { [weak self] line in
            Task { @MainActor in
                guard let self, !self.erasing, self.trackRides else { return }
                self.trackerStatus = line
            }
        }
        // Also how a significant-location-change relaunch reaches the tracker.
    }

    /// Before first unlock a temporary Keychain or database error must not
    /// clear the pairing or migrate preferences onto an empty store.
    private func loadSettings(_ database: Store) throws {
        let key = try KeyStore.loadIfPresent()
        let defaults = UserDefaults.standard
        try database.migrateSettings(from: defaults, keepConnections: key != nil)
        // Discard the app's old diagnostic cache. Never follow an old bookmark
        // or open an incoming key or database on launch.
        let fm = FileManager.default
        try? database.discardLegacyDiagnostics()
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           fm.fileExists(atPath: docs.path) { try Store.protectLocalItem(docs) }
        profile = try database.preference("profile") ?? BodyProfile()
        stepGoal = try database.preference("stepGoal") ?? 8000
        visibility = try database.preference("visibility") ?? TodayVisibility()
        spot = try database.preference("spotReadings") ?? [:]
        lastBackgroundSync = try database.preference("lastBackgroundSync")
        connectionRecord = try database.preference("connectionRecord") ?? ConnectionRecord()
        ringFirmware = try? database.ringFirmware()
        healthConnected = try database.preference("healthConnected") ?? false
        lastHealthRead = try database.preference("lastHealthRead")
        hasHealthCopies = try database.hasHealthCopies()
        legacyCopies = try database.preference("legacyCopies") ?? false
        onboarded = try database.preference("onboarded") ?? false
        onboardingOpen = try database.preference("onboardingStarted") ?? false
        calibration = healthConnected ? try database.preference("calibration") : nil
        if healthConnected, let previous: Calibration = try database.preference("appliedCalibration") {
            appliedCalibration = previous.validAdjustment(at: Date(), ringSince: try database.currentRingStart(),
                                                         weight: profile.weightKg)
        }
        keyFingerprint = key.map(fingerprint)
        if key != nil {
            pausedUntil = try database.preference("pausedUntil")
            pairing = try database.pairing()
            accessorySetUp = try database.preference("askAuthorized") ?? false
        } else {
            if try database.pairing() != .none { try database.savePairing(.none) }
            pairing = .none
            try database.setLocal(false, for: "askAuthorized")
            defaults.removeObject(forKey: "askMigrationTries")
        }
        let wasDetecting = try database.preference("motionEnabled", as: Bool.self) == true
        motionEnabled = wasDetecting && MotionHistory.authorized
        let endedLegacyMotion = try database.preference("stoppedLegacyMotion", as: Bool.self) == true
        if !motionEnabled && (wasDetecting || !endedLegacyMotion) {
            try database.stopMotion()
            try database.setLocal(true, for: "stoppedLegacyMotion")
        }
        trackRides = try database.preference("trackRides") == true && motionEnabled
    }

    private func startBluetooth() {
        guard ringID != nil, hasKey, link == nil, !isPaused else { return }
        #if !targetEnvironment(simulator)
        if !accessorySetUp, UserDefaults.standard.integer(forKey: "askMigrationTries") < 2 {
            migrationDue = true
            if Self.launch.bluetooth { makeLink() }
        } else {
            makeLink()
            if let id = ringID {
                accessories.whenActive { [weak self] in
                    guard let self, self.ringID == id, !self.erasing else { return }
                    self.accessorySetUp = self.accessories.isAuthorized(id)
                }
            }
        }
        #endif
    }

    private func note(_ event: ConnectionNote.Event, _ number: Int? = nil, at date: Date = Date()) {
        guard storageReady, !erasing, !needsEraseRetry else { return }
        connectionRecord.add(event, number, at: date)
        // While the ring is being read the store can be busy for seconds; `run` saves this when it ends.
        if busy == nil { save(connectionRecord, "connectionRecord") }
    }

    /// What to send when the ring won't connect. No readings, keys or ids.
    var connectionReport: String {
        let info = Bundle.main.infoDictionary
        let refresh: String
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: refresh = "on"
        case .denied: refresh = "off"
        case .restricted: refresh = "restricted"
        @unknown default: refresh = "unknown"
        }
        let time = Date.FormatStyle(date: .abbreviated, time: .shortened)
        return connectionRecord.report(heading: [
            "Shared: \(Date().formatted(time))",
            "Local Ring \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")), iOS \(UIDevice.current.systemVersion)",
            "Ring software: \(ringFirmware ?? "unknown")",
            "Set up for background syncs: \(accessorySetUp ? "yes" : "no")",
            "Delayed requests: \(delayRefused ? "refused by iOS" : "not refused")",
            "Stay connected between syncs: \(keepsConnection ? "on" : "off")",
            "Link now: \((link as? RingLink)?.linkNow ?? "none")",
            "Last sync: \(lastSync?.formatted(time) ?? "never"), in the background: \(lastBackgroundSync?.formatted(time) ?? "never")",
            "Syncing: \(isPaused ? "paused" : backgroundPaused ? "background stopped" : "on")",
            "Background App Refresh: \(refresh). Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")",
        ], stops: ringStops, ring: ringLog)
    }

    /// Read on the worker, so a shared report never waits for the store.
    private func readRingLog() {
        guard let store else { return }
        #if DEBUG
        if Shot.state == "stopped" { return } // keeps the made-up stop on screen
        #endif
        worker.async { [weak self] in
            guard let log = try? store.ringLog(), let stops = try? store.ringStops() else { return }
            Task { @MainActor in
                guard let self, !self.erasing, self.store === store else { return }
                self.ringLog = log
                if stops != self.ringStops { self.ringStops = stops }
            }
        }
    }

    /// iOS or the person is closing the app. (Swiped away while it sleeps, it isn't told.)
    func ending() {
        note(.ending)
        if storageReady, !erasing, !needsEraseRetry { save(connectionRecord, "connectionRecord") }
    }

    func setStayConnected(_ on: Bool) {
        if delayRefused { stayConnected = on } else { holdConnection(on) }
        UserDefaults.standard.set(true, forKey: "holdChosen")
        if delayRefused { note(on ? .stayConnectedOn : .stayConnectedOff) }
        if !on, busy == nil { worker.async { [link] in link?.disarm(); link?.disconnect() } }
    }

    private func holdConnection(_ on: Bool) {
        holdAnyway = on
        UserDefaults.standard.set(on, forKey: "holdConnection")
        note(on ? .stayConnectedOn : .stayConnectedOff)
    }

    /// A ring that is hard to find again is kept connected, unless its owner has decided otherwise.
    private func holdIfHardToReach() {
        guard !holdAnyway, !delayRefused, !UserDefaults.standard.bool(forKey: "holdChosen"),
              connectionRecord.hardToReach else { return }
        holdConnection(true)
    }

    private func makeLink(selected: UUID? = nil) {
        #if !targetEnvironment(simulator)
        guard let target = selected ?? ringID ?? pendingID else { return }
        let log: (String) -> Void = { _ in }
        let ble = RingLink(restoreID: "ring-central", selectedID: target, log: log) { [weak self] event, number in
            let now = Date()
            Task { @MainActor in self?.note(event, number, at: now) }
        }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        delayRefused = UserDefaults.standard.string(forKey: "delayRefusedBuild") == build
        ble.delayRefused = delayRefused
        ble.onDelayRefused = { [weak self] _ in
            UserDefaults.standard.set(build, forKey: "delayRefusedBuild")
            Task { @MainActor in self?.delayRefused = true }
        }
        let l: FrameLink = ble
        // Set before anything else can happen: a background relaunch delivers the wake right away.
        l.onRingConnected { [weak self, weak ble] in
            Task { @MainActor in
                guard let self, let ble, self.link === ble else { return }
                self.ringNearby()
            }
        }
        link = l
        #endif
    }

    #if !targetEnvironment(simulator)
    /// Hand a ring paired the old way to AccessorySetupKit, then start Bluetooth either way.
    private func migrateThenStartLink() {
        guard let id = ringID else { makeLink(); return }
        migrationDue = false
        let tries = UserDefaults.standard.integer(forKey: "askMigrationTries") + 1
        UserDefaults.standard.set(tries, forKey: "askMigrationTries")
        busy = "Setting up"
        accessories.migrate(ringID: id) { [weak self] outcome in
            guard let self else { return }
            self.busy = nil
            switch outcome {
            case .authorized(let newID):
                if newID != id { self.lastError = "Choose your saved ring again in the Ring tab." }
            case .failed(let why):
                // Leaving the app before iOS showed its notice (550: the app went to the background)
                // doesn't count as a try. The count goes up before the move, so a move that
                // crashed the app still counts and can't repeat forever.
                let leftEarly = UIApplication.shared.applicationState != .active || why.contains("550")
                if leftEarly { UserDefaults.standard.set(tries - 1, forKey: "askMigrationTries") }
            }
            self.accessorySetUp = self.accessories.isAuthorized(id)
            self.makeLink()
            if self.syncWhenLinkReady { self.syncWhenLinkReady = false; self.sync() }
        }
    }

    /// Take Bluetooth down, show the system's accessory sheet, start Bluetooth again, then `then`
    /// with the ring's Bluetooth id (only if the ring is set up).
    private func withAccessorySheet(fresh: Bool = false, _ then: @escaping (UUID) -> Void) {
        guard busy == nil else { return }
        busy = "Setting up"
        lastError = nil
        let old = link as? RingLink
        link = nil
        // Tear down off the ring worker: if a stale sync is currently blocking the worker in a
        // Bluetooth scan, shutting down immediately unblocks it instead of waiting for its timeout.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            old?.shutdown()
            Task { @MainActor in
                guard let self else { return }
                self.accessories.setUp(fresh: fresh, replacing: self.pendingID ?? self.ringID) { [weak self] outcome in
                    guard let self else { return }
                    self.busy = nil
                    switch outcome {
                    case .authorized(let id):
                        // Reauthorization must never switch the Bluetooth link to
                        // another accessory while keeping the current pairing.
                        if !fresh, let saved = self.ringID, id != saved {
                            self.accessorySetUp = self.accessories.isAuthorized(saved)
                            self.makeLink(selected: saved)
                            self.lastError = RingIssue.wrongRing.summary
                            self.connectError = .wrongRing
                            return
                        }
                        self.accessorySetUp = self.accessories.isAuthorized(id)
                        self.makeLink(selected: id)
                        then(id)
                    case .failed(let why):
                        if let id = self.ringID {
                            self.accessorySetUp = self.accessories.isAuthorized(id)
                            self.makeLink()
                        }
                        self.connectError = RingIssue(why)
                        self.lastError = self.connectError?.summary
                    }
                }
            }
        }
    }
    #endif

    /// Ring, Advanced: set the ring up with AccessorySetupKit (when the automatic move didn't happen).
    func setUpForBackground() {
        #if !targetEnvironment(simulator)
        guard isPaired else { return }
        withAccessorySheet { [weak self] _ in self?.sync() }
        #endif
    }

    @Published private(set) var connectError: RingIssue?

    var isPaused: Bool { (pausedUntil ?? .distantPast) > Date() }
    var hasKey: Bool { keyFingerprint != nil }
    /// A sync can be asked for: paired, with a key, and not paused.
    var canSync: Bool { isPaired && hasKey && !isPaused }
    var isPaired: Bool { ringID != nil }
    /// Passive check (never triggers a permission prompt): Bluetooth is denied or restricted for this app.
    var bluetoothDenied: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        let auth = CBManager.authorization
        return auth == .denied || auth == .restricted
        #endif
    }
    #if targetEnvironment(simulator)
    let isSimulator = true
    #else
    let isSimulator = false
    #endif

    private func openStore() {
        guard !storageReady else { return }
        do {
            let database = try Store(url: Self.storeURL)
            if try database.needsEraseRetry() {
                store = database
                storageReady = true
                needsEraseRetry = true
                return
            }
            try loadSettings(database)
            store = database
            storageReady = true
            lastError = nil
            note(.appStarted, Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))
            if Self.launch.bluetooth { note(.wokenByRing) }
            startBluetooth()
            holdIfHardToReach()
            watchHealth()
            if trackRides { tracker.start() }
            refresh()
            if Self.launch.bluetooth || Self.launch.location { rearm() }
        } catch {
            lastError = "Unlock your iPhone and try again. Local Ring needs its protected storage and Keychain to open."
            return
        }
        guard let store else { return }
        reader = try? store.reader()
        // A new or changed decoder: re-read every saved event so older nights get it too.
        // Build 14: nights saved before the ring's sleep windows were read for movement get them
        // (one pass over those records only; later launches find nothing to do).
        // Both on the worker, ahead of any sync. A full re-read of months of events takes minutes;
        // on the main thread iOS would end the launch, and the next one, and so on. Meanwhile the
        // screen shows the numbers as they were (its reads never see half of the re-read), the
        // sync button says "Updating", and a sync isn't started (off screen it would only wait
        // past its time); the app syncs when it's done, if it's on screen.
        let rebuild = UserDefaults.standard.integer(forKey: "decoderVersion") < decoderVersion
        // A new install has nothing to read again: no "Updating" for it.
        let updating = rebuild && ((try? store.lastEventID()) ?? 0) > 0
        if updating {
            if busy == nil { busy = "Updating" }
        }
        let keepAlive = updating ? BackgroundWork("Updating") : nil
        worker.async { [weak self] in
            let outcome = Result { () throws -> Bool in
                if rebuild {
                    try store.decode(rebuild: true)
                    UserDefaults.standard.set(decoderVersion, forKey: "decoderVersion")
                }
                let added = try store.backfillSleepWindows()
                return rebuild || added > 0
            }
            Task { @MainActor in
                defer { keepAlive?.end() }
                guard let self else { return }
                switch outcome {
                case .success(let changed):
                    if changed { self.readinessBuilder = nil; self.refresh() }
                case .failure(let error): self.report(error)
                }
                guard updating, self.busy == "Updating" else { return }
                self.busy = nil
                if let kind = self.queuedMeasure { self.queuedMeasure = nil; self.measure(kind) }
                else if UIApplication.shared.applicationState == .active, self.isPaired,
                        (self.lastSync ?? .distantPast) < Date().addingTimeInterval(-300) { self.sync() }
            }
        }
    }

    // MARK: Summary, snapshot, widget

    func refresh() {
        guard storageReady, !erasing, !needsEraseRetry, let store = screenStore else { return }
        do {
            // A replacement ring must never inherit the previous ring’s
            // adjustment, even on the first frame after a successful sync.
            if calibration != nil || appliedCalibration != nil {
                let boundary = try store.currentRingStart()
                if calibration?.ringSince != boundary, calibration != nil { calibration = nil }
                let valid = appliedCalibration?.validAdjustment(at: Date(), ringSince: boundary, weight: profile.weightKg)
                if valid != appliedCalibration { appliedCalibration = valid }
            }
            today = try SummaryBuilder(store: store).summary(for: Date(), profile: profile, calibration: appliedCalibration)
            bursts = try SummaryBuilder(store: store).heartRateBursts(for: Date())
            // New events can fill in older nights (a sync after days away), so drop the cached ones.
            let newest = try store.lastEventID()
            if newest != newestEvent { readinessBuilder = nil }
            if readinessBuilder == nil { readinessBuilder = ReadinessBuilder(store: store) }
            today.readiness = try readinessBuilder?.readiness(for: Date())
            lastSync = try store.lastSync()
            if newest != newestEvent {
                newestEvent = newest
                hasEvents = newest > 0
                countEvents(store)
            }
            let snap = WidgetSnapshot(generated: Date(), lastSync: lastSync, stepGoal: stepGoal, today: today, visibility: visibility).forDisplay()
            try snap.save()
            widgetDirty = widgetKey != Self.widgetKey(snap)
            // Off screen, one reload at the end of each piece of work (iOS allows a few dozen a day).
            if UIApplication.shared.applicationState == .active { reloadWidget() }
            #if DEBUG
            // Screenshots of the scored card before there are 5 real nights: launch with -demoReadiness.
            // Applied after the widget snapshot so the made-up score never reaches it.
            if ProcessInfo.processInfo.arguments.contains("-demoReadiness") { today.readiness = .demo }
            // Screenshot states (Shots.swift), also after the snapshot.
            switch Shot.state {
            case "empty": today = .empty(Calendar.current.startOfDay(for: Date())); bursts = []; trend = []
            case "error": lastError = RingIssue.interrupted.summary
            case "syncing": busy = "Syncing"
            case "searching": slowSyncDemo()
            case "stopped":
                let back = Date().addingTimeInterval(-3 * 3600)
                ringStops = [RingStop(from: back.addingTimeInterval(-20 * 3600), to: back, cause: nil, batteryBefore: 99)]
            default: break
            }
            #endif
        } catch { report(error) }
    }

    /// Count the stored events off the main thread; a newer count replaces one still running.
    /// Work off the main thread reads through a connection of its own (`Store.reader`): a
    /// connection runs one statement at a time, so a long count on the screen's would hold up
    /// the screen's next read.
    private func countEvents(_ store: Store) {
        countTask?.cancel()
        countTask = Task {
            let n = try? await Task.detached(priority: .utility) { try store.reader().eventCount() }.value
            if let n, !Task.isCancelled { eventCount = n }
        }
    }

    /// The values the widget shows, rounded as it shows them (resting calories grow every minute).
    private static func widgetKey(_ s: WidgetSnapshot) -> String {
        func v(_ m: Metric?, _ step: Double = 1) -> String { m?.value.map { String(Int(($0 / step).rounded())) } ?? "-" }
        let t = s.today
        let vis = (try? JSONEncoder().encode(s.visibility)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return [v(t.steps), v(t.activeCalories), v(t.totalCalories, 10), v(t.distance, 100), v(t.activeMinutes),
                v(t.heartRate), v(t.hrv), v(t.battery), "\(s.stepGoal)", "\(s.isStale())", "\(t.day.timeIntervalSince1970)", vis]
            .joined(separator: ",")
    }

    /// Reload the widget if what it shows changed since the last reload.
    private func reloadWidget() {
        guard widgetDirty, let snap = WidgetSnapshot.load() else { return }
        widgetDirty = false
        widgetKey = Self.widgetKey(snap)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Trends

    /// What Today showed for each of the last `days` days (today included), worked out on the
    /// worker. Days before the first reading are left out. An ask that comes while one is being
    /// added up (the other range, or a sync that just landed) is done next, so the charts always
    /// end on the latest ask. If the adding up fails, the charts keep what they had.
    func loadTrend(days: Int) {
        guard store != nil, Shot.state != "empty" else { return }
        let ask = TrendAsk(days: days, lastSync: lastSync, day: today.day)
        if trendLoading {
            trendNext = ask == trendRunning ? nil : ask
            return
        }
        trendLoading = true
        trendTask = Task {
            var next: TrendAsk? = ask
            while let now = next {
                trendRunning = now
                let points = await trendPoints(days: now.days)
                guard !Task.isCancelled else { return }
                if let points { trend = points }
                next = trendNext
                trendNext = nil
            }
            trendRunning = nil
            trendLoading = false
        }
    }

    /// The same, returning once the charts are up to date (pull to refresh waits on it).
    func reloadTrend(days: Int) async {
        loadTrend(days: days)
        await trendTask?.value
    }

    /// Off the main thread, through a read-only connection: not on the worker, where it waited
    /// behind any sync in progress (minutes, when catching up).
    private func trendPoints(days: Int) async -> [DayPoint]? {
        #if DEBUG && targetEnvironment(simulator)
        if Shot.state == "illustration" {
            return (0..<days).reversed().map { index in
                DayPoint(day: Calendar.current.date(byAdding: .day, value: -index, to: .now)!,
                         steps: Double(3000 + (index % 5) * 600), kcal: Double(210 + index % 10),
                         sleepMinutes: Double(430 + index % 32), restingHR: Double(52 + index % 6),
                         hrv: 45.678, readiness: 82)
            }
        }
        #endif
        guard let store = screenStore else { return nil }
        let profile = profile, calibration = appliedCalibration
        return try? await Task.detached(priority: .userInitiated) { () -> [DayPoint] in
            let cal = Calendar.current
            let today = cal.startOfDay(for: Date())
            // Its own connection, like the event count: the screen's keeps answering meanwhile.
            let own = try store.reader()
            let summaries = SummaryBuilder(store: own), readiness = ReadinessBuilder(store: own)
            var out: [DayPoint] = []
            for back in (0..<days).reversed() {
                let day = cal.date(byAdding: .day, value: -back, to: today)!
                let s = try summaries.summary(for: day, profile: profile, calibration: calibration)
                let r = try? readiness.readiness(for: day)
                let p = DayPoint(day: day, steps: s.steps.value, kcal: s.activeCalories.value, totalKcal: s.totalCalories?.value,
                                 sleepMinutes: s.sleepMinutes.value, sleepScore: s.sleep?.score,
                                 tempDeviation: r?.usual?.tempDeviation,
                                 restingHR: s.restingHRNight?.value ?? s.restingHR.value, hrv: s.hrv.value,
                                 readiness: r?.score)
                if out.isEmpty && !p.hasData { continue }
                out.append(p)
            }
            return out
        }.value
    }

    // MARK: Ring work

    /// Why a sync runs: the app asked (open, pull, a button), the armed connection found the ring
    /// nearby, or iOS ran a background task (refresh, or the overnight processing one).
    enum SyncOrigin { case app, ringNearby, backgroundRefresh, processing }

    /// Sync now unless paused or already busy. A background wake's run is cut short to fit it.
    func sync(_ origin: SyncOrigin = .app, completion: ((Bool) -> Void)? = nil) {
        // Before anything can turn the ring's sync away (Bluetooth down, busy, paused, no key):
        // every attempt also reads Apple Health, at once and alongside the ring.
        readHealthAlongside()
        if !storageReady { openStore() }
        guard busy == nil, let store, let ringID, !isPaused else { completion?(false); return }
        if link == nil, !migrationDue, hasKey { makeLink() }
        guard let link else {
            if origin == .app { syncWhenLinkReady = true }
            completion?(false); return
        }
        guard let key = KeyStore.load() else {
            if origin == .app { lastError = "Unlock your iPhone to use the saved ring key." }
            completion?(false); return
        }
        // Decided by who asked, not by applicationState: that still reads "inactive" when the app
        // opens, which once gave the morning sync 20 s and scored readiness on half a night.
        // The ring answering while the app is on screen isn't short of time either.
        let background = origin != .app && UIApplication.shared.applicationState != .active
        lastSyncAttempt = Date()
        let myRun = runID + 1 // the number `run` gives this sync
        let keep = keepsConnection
        note(background ? .lookingInBackground : .looking)
        run("Syncing", origin: origin, completion: completion) { [weak self, link, store, ringID] log in
            let started = Date()
            let deadline = started.addingTimeInterval(background ? 20 : 300)
            // Failed connections are tried again; a background wake only while time is left.
            return try Retry.run(attempts: background ? 2 : 3, deadline: started.addingTimeInterval(background ? 25 : 300),
                                 log: log) { _ in
                Task { @MainActor in self?.lookingForRing(run: myRun) }
                var stage = SyncStep.connecting
                do {
                    try link.connect(knownID: ringID, scanSeconds: background ? 10 : 60)
                    // A failed sync always lets go, so the next attempt starts afresh.
                    var finished = false
                    defer { if !(keep && finished) { link.disconnect() } }
                    Task { @MainActor in self?.foundRing(run: myRun) }
                    let ring = Ring(link: link, log: log)
                    stage = .ringDetails
                    let id = try ring.identity()
                    stage = .history
                    let r = try ring.sync(store: store, id: id, key: key, deadline: deadline)
                    finished = true
                    return r.battery
                } catch {
                    let step = SyncStep(error.localizedDescription, during: stage).place, now = Date()
                    let code = ConnectionNote.isBluetooth(error) ? ConnectionNote.code(error) : nil
                    Task { @MainActor in
                        self?.note(.failedAt, step, at: now)
                        if let code { self?.note(.bluetoothError, code, at: now) }
                    }
                    throw error
                }
            }
        }
    }

    /// Each attempt of a sync calls this; the count runs from the first one that hasn't connected.
    private func lookingForRing(run: Int) {
        guard runID == run, busy == "Syncing", ringSearch == nil else { return }
        ringSearch = Task { [weak self] in
            try? await Task.sleep(for: Self.usualConnect)
            guard !Task.isCancelled, let self, self.runID == run, self.busy == "Syncing" else { return }
            self.ringOutOfReach = true
        }
    }

    private func foundRing(run: Int) {
        guard runID == run else { return }
        ringSearch?.cancel()
        ringSearch = nil
        ringOutOfReach = false
    }

    #if DEBUG
    private var demoStarted = false
    /// UI tests: a sync whose ring takes 20 s to answer, through the same steps as a real one.
    private func slowSyncDemo() {
        guard !demoStarted else { return }
        demoStarted = true
        let myRun = runID + 1
        run("Syncing") { [weak self] _ in
            for _ in 1...2 { // the second attempt must not start the count again
                Task { @MainActor in self?.lookingForRing(run: myRun) }
                Thread.sleep(forTimeInterval: 10)
            }
            Task { @MainActor in self?.foundRing(run: myRun) }
            Thread.sleep(forTimeInterval: 8)
            return nil
        }
    }
    #endif

    /// Start the independent Health refresh even when Bluetooth is unavailable.
    private func readHealthAlongside() {
        guard healthConnected else { return }
        Task { @MainActor in
            let keepAlive = BackgroundWork("Health with sync")
            await self.updateActivity(onlyIfHealthIsNew: true)
            self.reloadWidget()
            keepAlive.end()
        }
    }

    /// Only a user-initiated, confirmed setup may install a key. A currently
    /// scanning sync is interruptible, while a measurement or setup is not.
    var canStartPairing: Bool { storageReady && !needsEraseRetry && (busy == nil || busy == "Syncing") }

    func pair() {
        guard canStartPairing, !isSimulator else { return }
        #if !targetEnvironment(simulator)
        if busy == "Syncing" {
            runID += 1
            queuedMeasure = nil
            busy = nil
        }
        connectError = nil
        withAccessorySheet(fresh: true) { [weak self] id in
            guard let self, let database = self.store else { return }
            do {
                let state = Store.Pairing.pending(id, installing: true)
                let saved = self.pairing == state ? try KeyStore.loadIfPresent() : nil
                var key: [UInt8] = []
                try database.savePairing(state) { key = try saved ?? KeyStore.create() }
                self.keyFingerprint = fingerprint(key)
                self.pairing = state
                self.pausedUntil = nil
                self.connectSelected(id, key: key, install: true)
            } catch { self.selectionFailed(error) }
        }
        #endif
    }

    /// Authorization can succeed while the local write fails. Never leave
    /// the new Bluetooth link attached to the previous saved identifier.
    private func selectionFailed(_ error: Error) {
        let stale = link as? RingLink
        link = nil
        worker.async { stale?.shutdown() }
        connectError = RingIssue(error.localizedDescription)
        lastError = connectError?.summary
    }

    /// A successful selection is not a successful sync. Persist the paired
    /// state on the main actor only after the current run actually completed.
    private func connectSelected(_ id: UUID, key: [UInt8], install: Bool) {
        guard let link, let store, busy == nil else { return }
        let expectedRun = runID + 1
        run(install ? "Pairing" : "Connecting", completion: { [weak self] ok in
            guard let self, self.runID == expectedRun, ok else { return }
            do { try store.savePairing(.verified(id)) }
            catch { self.selectionFailed(error); return }
            self.pairing = .verified(id)
            self.connectError = nil
            self.pausedUntil = nil
            self.lastError = nil
            self.rearm()
        }) { log in
            defer { link.disconnect() }
            try Retry.run(attempts: 2, deadline: Date().addingTimeInterval(90), log: log) { _ in
                try link.connect(knownID: id, scanSeconds: 25)
            }
            guard link.peripheralID == id else { throw OuraError("Choose your ring again in the iPhone setup sheet.") }
            let ring = Ring(link: link, log: log)
            return try ring.firstSync(store: store, key: key, setup: install ? .unassigned : .reconnect).battery
        }
    }

    // MARK: Moving to a new phone

    /// Confirmed from the in-app scanner. A cancelled or malformed scan never
    /// gets here. The old credential is retained in this phone's Keychain.
    func acceptMove(_ key: [UInt8]) -> Bool {
        guard storageReady, !needsEraseRetry, busy == nil, let store else { return false }
        do { try store.savePairing(.none) { try KeyStore.replace(with: key) } }
        catch { report(error); return false }
        if let old = link as? RingLink {
            link = nil
            worker.async { old.shutdown() }
        }
        migrationDue = false
        syncWhenLinkReady = false
        accessorySetUp = false
        keyFingerprint = fingerprint(key)
        pairing = .none
        pausedUntil = nil
        lastError = nil
        connectError = nil
        return true
    }

    var earlierKeys: [[UInt8]] {
        guard !needsEraseRetry, !erasing else { return [] }
        let now = KeyStore.load()
        return KeyStore.previous().filter { $0 != now }
    }

    @discardableResult
    func useEarlierKey(_ key: [UInt8]) -> Bool {
        guard storageReady, !needsEraseRetry, busy == nil, let store else { return false }
        let state = pairing.withEarlierKey
        do { try store.savePairing(state) { try KeyStore.replace(with: key) } }
        catch { report(error); return false }
        pairing = state
        keyFingerprint = fingerprint(key)
        lastError = nil
        connectError = nil
        if !isPaused { if isPaired { sync() } else { connectExisting() } }
        return true
    }

    func releaseRing() { pauseSync(hours: 24 * 365 * 10) }

    /// A reconnect authenticates a key the ring already has. It never installs a key.
    func connectExisting(chooseAgain: Bool = false) {
        guard storageReady, !needsEraseRetry, busy == nil, !isPaused, !isSimulator else { return }
        guard let key = KeyStore.load() else { lastError = "Unlock your iPhone or set up your ring first."; return }
        connectError = nil
        #if !targetEnvironment(simulator)
        if !(chooseAgain && canReselect), let id = pendingID ?? ringID {
            if link == nil { makeLink(selected: id) }
            connectSelected(id, key: key, install: false)
            return
        }
        withAccessorySheet(fresh: true) { [weak self] id in
            guard let self, let store = self.store else { return }
            let state = Store.Pairing.pending(id, installing: self.pairing == .pending(id, installing: true))
            do { try store.savePairing(state) }
            catch { self.selectionFailed(error); return }
            self.pairing = state
            self.connectSelected(id, key: key, install: false)
        }
        #endif
    }

    // MARK: On-demand measurements (live heart rate, HRV, spot SpO2)

    /// Connect, authenticate, measure until the sheet closes (or `MeasureKind.maxSeconds`),
    /// disconnect. The number shows as soon as data arrives: HR and HRV read the live beat stream
    /// (a batch about every 10 s); SpO2 asks the ring for a spot reading and syncs every 15 s to
    /// collect its readings. The latest value is saved as the card's spot reading at the end.
    /// Asked for while a sync runs, it starts as soon as that ends.
    func measure(_ kind: MeasureKind) {
        guard busy == nil else { queuedMeasure = kind; lastError = nil; return }
        guard !isPaused else { lastError = "Syncing paused."; return }
        guard let key = KeyStore.load(), let ringID, let link, let store else {
            lastError = "Unlock your iPhone and connect your ring in the Ring tab first."
            return
        }
        let keep = keepsConnection
        let stop = StopFlag()
        stopFlag = stop
        measurement = Measurement(kind: kind, phase: "Connecting to the ring…")
        let update: (@escaping (inout Measurement) -> Void) -> Void = { [weak self] change in
            Task { @MainActor in
                guard let self, var m = self.measurement, m.kind == kind else { return }
                change(&m); self.measurement = m
            }
        }
        // A failed measurement may have left the ring in live or requested mode; the sync's
        // ensureFeatures puts it back.
        run("Measuring", completion: { [weak self] ok in if !ok { self?.sync() } }) { [weak self, link, store, ringID] log in
            try link.connect(knownID: ringID, scanSeconds: 60)
            var finished = false
            defer { if !(keep && finished) { link.disconnect() } }
            let ring = Ring(link: link, log: log)
            let id = try ring.identity()
            try ring.authenticate(key: key)
            if stop.isSet {
                // Stopped while connecting (Done, or the app went to the background). Without a
                // result an open sheet would keep saying "Connecting" with its sweep turning.
                update { if $0.result == nil { $0.result = "Stopped before the first reading." } }
                return nil
            }
            let started = Date()
            update { $0.started = started; $0.phase = kind == .spo2 ? "The first reading comes about 25 s in." : "Waiting for the first beats…" }
            var reading: SpotReading?, summary = ""
            switch kind {
            case .heartRate, .hrv:
                var beats: [LiveBeat] = []
                var hr: Double?, hrv: HRVResult?
                _ = try ring.liveBeats(seconds: MeasureKind.maxSeconds, keepGoing: { !stop.isSet }) { b in
                    beats.append(b)
                    let clean = beats.filter(\.isClean)
                    let recent = clean.suffix(8).map(\.ibi).sorted()
                    if !recent.isEmpty { hr = 60000 / Double(recent[recent.count / 2]) }
                    let (n, c, bpm) = (beats.count, clean.count, hr)
                    if kind == .heartRate {
                        let phase = bpm == nil ? "\(n) beats so far, none clean yet. Keep still." : "Live, from your last \(min(c, 8)) clean beats."
                        update { $0.value = bpm; $0.phase = phase }
                    } else {
                        let r = HRV.compute(beats, window: HRVResult.minPairs, minPairs: MeasureKind.roughPairs)
                        let pairs = HRV.compute(beats).pairs
                        if r.rmssd != nil { hrv = r }
                        let phase = r.rmssd == nil ? "Needs \(MeasureKind.roughPairs) clean beat pairs, \(pairs) so far. Keep still."
                            : pairs < HRVResult.minPairs ? "Rough until \(HRVResult.minPairs) clean beat pairs: \(pairs) so far."
                            : "Live, from your last \(HRVResult.minPairs) clean beat pairs."
                        let rough = pairs < HRVResult.minPairs
                        update { $0.value = r.rmssd; $0.rough = rough; $0.bpm = bpm; $0.phase = phase }
                    }
                }
                let total = HRV.compute(beats)
                let counts = "\(total.cleanBeats) of \(total.totalBeats) beats were clean"
                if kind == .hrv {
                    if let r = hrv, let rmssd = r.rmssd, total.pairs >= HRVResult.minPairs {
                        reading = SpotReading(value: rmssd, at: Date(), detail: "last \(r.pairs) beat pairs")
                        summary = "HRV \(Int(rmssd.rounded())) ms (RMSSD), \(counts)."
                    } else {
                        summary = "Not enough clean beats for HRV: \(total.pairs) usable pairs, \(HRVResult.minPairs) needed (\(counts)). Rest your hand flat and still, and give it a couple of minutes."
                    }
                } else if let hr {
                    reading = SpotReading(value: hr, at: Date(), detail: "last \(min(total.cleanBeats, 8)) clean beats")
                    summary = "Heart rate \(Int(hr.rounded())) bpm, \(counts)."
                } else {
                    summary = "No clean beats came through (\(total.totalBeats) in all). Keep your hand still and try again."
                }
                log(summary)
            case .spo2:
                var values: [Double] = []
                try ring.spotSpO2(maxSeconds: MeasureKind.maxSeconds, keepGoing: { !stop.isSet }) {
                    _ = try ring.sync(store: store, id: id, key: key, duringMeasurement: true)
                    let samples = try store.samples(Kind.spo2, from: started.addingTimeInterval(-5), to: Date())
                    values = samples.map(\.value)
                    guard let latest = samples.last?.value else { return }
                    let sorted = values.sorted(), median = sorted[sorted.count / 2], n = values.count
                    update { $0.value = median; $0.latest = latest; $0.phase = "Live: median of \(n) readings, updating every 15 s." }
                }
                if !stop.isSet || values.isEmpty {
                    // Ended by the time cap, or nothing yet: one last sync for readings since the last poll.
                    _ = try? ring.sync(store: store, id: id, key: key)
                    values = try store.samples(Kind.spo2, from: started.addingTimeInterval(-5), to: Date()).map(\.value)
                }
                let sorted = values.sorted()
                if sorted.isEmpty {
                    summary = "The ring didn't record an SpO2 reading yet. The first one takes about 25 s; keep your hand still and try again."
                } else {
                    let median = sorted[sorted.count / 2]
                    reading = SpotReading(value: median, at: Date(), detail: "median of \(sorted.count) readings")
                    summary = "SpO2 \(Int(median.rounded()))% (median of \(sorted.count) readings, \(Int(sorted.first!))-\(Int(sorted.last!))%)."
                }
                log(summary)
            }
            let final = reading, text = summary
            Task { @MainActor in
                guard let self else { return }
                if let final { self.spot[kind] = final }
                if self.measurement?.kind == kind { self.measurement?.result = text }
            }
            finished = true
            return nil
        }
    }

    /// Stop the running measurement; its latest value is still saved. `close` forgets it (the
    /// sheet was closed).
    func stopMeasurement(close: Bool = false) {
        stopFlag?.set()
        queuedMeasure = nil
        if close { measurement = nil }
    }

    func pauseSync(hours: Double) {
        pausedUntil = hours > 0 ? Date().addingTimeInterval(hours * 3600) : nil
        lastError = nil
        scheduleBackgroundRefresh()
        if hours > 0 { worker.async { [link] in link?.disarm(); link?.disconnect() } }
        else if ringID != nil {
            if link == nil { makeLink() }
            sync()
        }
    }

    // MARK: Background syncing

    /// A connection nobody asked for completed: the ring is in range. With a delayed request that
    /// means the delay has passed, so sync. Where iOS refuses the delay (`delayRefused`) the
    /// request completes as soon as the ring is near, so the waiting is done here: if the last
    /// attempt is recent the app lets go again, or, if "Stay connected" is on, syncs all the same,
    /// because the ring ends a link nobody signs in on after a minute (`Nearby`). A held link costs
    /// the phone nothing while the app sleeps; when it drops (out of range, or the ring ends it)
    /// iOS wakes the app, the request is left again, and the next connection lands back here.
    private func ringNearby() {
        guard !erasing else { return }
        let now = Date()
        wakes = wakes.filter { now.timeIntervalSince($0) < 300 } + [now]
        if wakes.count >= 8, !backgroundPaused {
            // A ring at the edge of range can connect and drop over and over. Stop until the app
            // is opened or a background task runs, and let the ring go.
            backgroundPaused = true
            note(.backgroundStopped)
            worker.async { [link] in link?.disarm(); link?.disconnect() }
            return
        }
        guard busy == nil else { return } // already on the ring
        guard !isPaused, !backgroundPaused, KeyStore.load() != nil, ringID != nil else {
            worker.async { [link] in link?.disarm(); link?.disconnect() }
            return
        }
        switch Nearby.next(wanted: waitingForRing || UIApplication.shared.applicationState == .active,
                           kept: keepsConnection, sinceSync: now.timeIntervalSince(lastSyncAttempt ?? .distantPast),
                           gap: syncGap) {
        case .sync: sync(.ringNearby)
        case .hold: break
        case .letGo: worker.async { [link] in link?.disarm(); link?.disconnect() }
        }
    }

    /// Leave the next armed connection request (after ring work, at a background launch, and when
    /// the app leaves the screen). Not while the app is on screen, except to listen for a ring that
    /// didn't answer. Does nothing while one waits.
    private func rearm(leaving: Bool = false) {
        guard !erasing else { return }
        // `leaving`: the scene is resigning active; applicationState may not say so yet.
        guard leaving || waitingForRing || UIApplication.shared.applicationState != .active else { return }
        guard !isPaused, !backgroundPaused, let id = ringID, KeyStore.load() != nil, let link else { return }
        // Where iOS takes the delay, no delay means: connect as soon as possible and stay connected.
        // After a try the ring didn't answer, listen at once: 20 minutes of not listening could miss it.
        let now = waitingForRing || (holdAnyway && !delayRefused)
        worker.async { [weak self, link, store] in
            // A sync that ran out of time with history left comes back sooner to finish the download,
            // as long as it got somewhere (one that keeps failing waits the usual 20 minutes).
            let d = (try? store?.downloaded()) ?? nil
            let catchUp = (d?.behind ?? 0) > 15 * 60 && (d?.added ?? 0) > 0
            Task { @MainActor [weak self] in self?.syncGap = catchUp ? Self.catchUpInterval : Self.minimumGap }
            link.arm(knownID: id, after: now ? 0 : catchUp ? Self.catchUpInterval : Self.backgroundInterval)
        }
    }

    /// The app came on screen: the loop guard resets, a delayed reconnect request is withdrawn (the app
    /// syncs itself while on screen; one already listening stays), and the ring syncs if it's been a while.
    func becameActive() {
        guard !erasing else { return }
        backgroundPaused = false
        wakes = []
        if !storageReady { openStore() }
        guard storageReady, !needsEraseRetry else { return }
        note(.opened)
        readRingLog() // before the sync, which can hold the worker for minutes
        if motionEnabled, !MotionHistory.authorized { setMotion(false) }
        if trackRides, !tracker.enabled { tracker.start() }
        refresh()
        updateActivity()
        let due = isPaired && (lastSync ?? .distantPast) < Date().addingTimeInterval(-300)
        #if !targetEnvironment(simulator)
        if migrationDue, busy == nil {
            // Hand the ring to AccessorySetupKit first (Bluetooth down meanwhile), then sync.
            syncWhenLinkReady = due
            if let old = link as? RingLink {
                link = nil
                worker.async { [weak self] in
                    old.shutdown()
                    Task { @MainActor in self?.migrateThenStartLink() }
                }
            } else {
                migrateThenStartLink()
            }
            return
        }
        #endif
        if let link { worker.async { link.disarm(keepingWait: true) } }
        if link == nil && busy == nil && canSync { makeLink() }
        if due && canSync { sync() }
    }

    /// The app is leaving the screen (the app switcher, a notification, a system sheet): leave the
    /// reconnect request now, because a swipe-away ends the app before it reaches the background.
    /// If it comes back, becameActive withdraws the request again.
    func leavingScreen() {
        scheduleBackgroundRefresh()
        rearm(leaving: true)
    }

    /// The app left the screen: leave the reconnect request (if leavingScreen didn't), schedule the
    /// backups and update the widget.
    func enteredBackground() {
        note(.leftScreen)
        scheduleBackgroundRefresh()
        rearm()
        reloadWidget()
    }

    private func run(_ label: String, origin: SyncOrigin = .app, completion: ((Bool) -> Void)? = nil,
                     _ work: @escaping (@escaping (String) -> Void) throws -> Int?) {
        runID += 1
        let myRun = runID
        busy = label
        // Show failures only for actions the person asked for.
        if origin == .app { lastError = nil }
        let keepAlive = BackgroundWork(label)
        let log: (String) -> Void = { _ in }
        worker.async { [weak self, store] in
            var ok = true, battery: Int?, failure: RingIssue?
            do {
                // Before touching the ring: a database that can't be written fails every sync.
                guard let store else { throw OuraError("Local storage is unavailable. Unlock this iPhone and try again.") }
                try Self.ready(store)
                battery = try work(log)
                store.checkpoint()
            } catch { ok = false; failure = RingIssue(error.localizedDescription) }
            Task { @MainActor in
                guard let self, self.runID == myRun else {
                    completion?(false)
                    keepAlive.end()
                    return
                }
                self.busy = nil
                if let battery { self.liveBattery = battery }
                if label == "Syncing" || label == "Connecting" || label == "Pairing" {
                    if ok { self.ringFirmware = (try? self.screenStore?.ringFirmware()) ?? self.ringFirmware }
                    self.note(ok ? .synced : .syncFailed, ok ? battery : failure?.place)
                    if ok { self.readRingLog() }
                    self.waitingForRing = label == "Syncing" && failure == .notFound
                    if ok { self.lastError = nil } // from an earlier try that the ring didn't answer
                    self.holdIfHardToReach()
                } else {
                    self.save(self.connectionRecord, "connectionRecord")
                }
                if let failure {
                    if origin == .app { self.lastError = failure.summary }
                    if label == "Connecting" || label == "Pairing" {
                        self.connectError = failure
                        // Keep the selected ID. A lost reply may have followed
                        // a successful install. A retry must reuse the key.
                    }
                    if self.measurement != nil, self.measurement?.result == nil { self.measurement?.result = failure.summary }
                }
                if ok, origin != .app {
                    if UIApplication.shared.applicationState != .active { self.lastBackgroundSync = Date() }
                }
                self.refresh()
                self.rearm()
                // The ring answered in the moment between giving up and getting here.
                if self.waitingForRing, self.link?.isConnected == true { self.sync(.ringNearby) }
                completion?(ok)
                if let kind = self.queuedMeasure { self.queuedMeasure = nil; self.measure(kind) }
                await self.updateActivity(onlyIfHealthIsNew: !ok && origin != .app)
                keepAlive.end()
            }
        }
    }

    // MARK: Erasing this iPhone

    var canErase: Bool {
        storageReady && busy == nil && !updatingHealth && !motionPending && !erasing
    }

    /// Invoked only by the confirmed destructive button. Reserve the worker
    /// before Face ID so a scene activation can't race us with a new sync.
    func eraseFromPhone() async {
        guard canErase else { return }
        erasing = true
        busy = "Erasing"
        defer { erasing = false; busy = nil }
        let context = LAContext()
        do {
            let verified = try await context.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Erase this iPhone’s Local Ring history, profile and pairing keys.")
            guard verified else { return }
        } catch {
            if let reason = error as? LAError, [.userCancel, .systemCancel, .appCancel].contains(reason.code) { return }
            eraseNotice = "Verify with Face ID, Touch ID or your iPhone passcode to erase Local Ring data. Nothing was erased."
            return
        }
        guard let store else { return }
        let keepAlive = BackgroundWork("Remove local data")
        defer { keepAlive.end() }
        // Invalidate outstanding reads before adding the erase to the same
        // queue as every other history write. No results may repopulate it.
        healthSession += 1
        explicitCalibration = false
        motionSession += 1
        runID += 1
        activityAgain = false
        profileCheck?.cancel()
        countTask?.cancel()
        trendTask?.cancel()
        health.stop()
        tracker.stop()
        let previousLink = link as? RingLink
        link = nil
        do {
            try await onWorker {
                previousLink?.shutdown()
                try store.eraseLocalHistory()
            }
        } catch {
            eraseNotice = "Local Ring couldn’t erase the local database. Your keys are still on this iPhone. Check free space, unlock your phone and try again."
            if trackRides { tracker.start() }
            watchHealth()
            startBluetooth()
            return
        }

        var didFinish = true
        do {
            try await onWorker { try store.finishLocalErase() }
        } catch { didFinish = false }

        // Discard every presentation and cached value from the old store.
        // Property observers are suspended until the reset is complete.
        pairing = .none
        keyFingerprint = nil
        needsEraseRetry = !didFinish
        accessorySetUp = false
        migrationDue = false
        syncWhenLinkReady = false
        wakes = []
        lastSyncAttempt = nil
        backgroundPaused = false
        pausedUntil = nil
        stayConnected = true
        holdAnyway = false
        waitingForRing = false
        connectionRecord = ConnectionRecord()
        ringLog = []
        ringStops = []
        ringFirmware = nil
        for name in ["holdConnection", "holdChosen", "askMigrationTries", "delayRefusedBuild", "stayConnected", "trendDays", "readinessExpanded"] {
            UserDefaults.standard.removeObject(forKey: name)
        }
        scheduleBackgroundRefresh()
        lastSync = nil
        lastBackgroundSync = nil
        lastHealthRead = nil
        lastError = nil
        connectError = nil
        healthStatus = nil
        trackerStatus = nil
        healthConnected = false
        refetchHealth = false
        hasHealthCopies = false
        motionEnabled = false
        trackRides = false
        calibration = nil
        appliedCalibration = nil
        measurement = nil
        queuedMeasure = nil
        liveBattery = nil
        profile = BodyProfile()
        stepGoal = 8000
        visibility = TodayVisibility()
        spot = [:]
        tagCounts = []
        eventCount = 0
        hasEvents = false
        newestEvent = -1
        today = .empty(Calendar.current.startOfDay(for: Date()))
        bursts = []
        legacyCopies = false
        clearCachedSummaries()
        widgetDirty = false
        WidgetCenter.shared.reloadAllTimelines()
        onboarded = false
        onboardingOpen = false
        ownerSession = UUID()
        eraseNotice = didFinish
            ? "Local history and keys were erased. Forget the ring in iPhone Bluetooth settings before handing over this phone. Apple Health, ring memory and earlier exports are unchanged."
            : "Local history was erased, but pairing keys or old files may remain. Unlock your iPhone and finish erasing before giving it away."
    }

    // MARK: Optional Apple Health and motion

    /// This on-demand view has no ongoing connection and no database writes.
    /// The viewer drops its results on exit and when the app goes off screen.
    func readSharedActivity() async throws -> (week: SharedActivityWeek, partial: Bool) {
        guard storageReady, !needsEraseRetry, !erasing, !updatingHealth else { throw CancellationError() }
        updatingHealth = true
        defer { updatingHealth = false }
        #if DEBUG && targetEnvironment(simulator)
        if Shot.screen == "sources", Shot.state == "illustration" {
            var week = SharedActivityWeek()
            for day in 0..<7 {
                guard let date = Calendar.current.date(byAdding: .day, value: day, to: week.start) else { continue }
                week.record(.steps, value: Double([3450, 7820, 5640, 9410, 8170, 6260, 4200][day]),
                            startOfInterval: date, sourceID: "sample1", name: "Example ring")
                week.record(.energy, value: Double([218, 412, 350, 510, 422, 361, 244][day]),
                            startOfInterval: date, sourceID: "sample1", name: "Example ring")
                week.record(.steps, value: 3100, startOfInterval: date, sourceID: "sample2", name: "Example watch")
            }
            return (week, false)
        }
        #endif
        guard HealthBridge.available else { throw CancellationError() }
        return try await health.sharedActivity()
    }

    func connectHealth() { Task { _ = await requestHealthAccess() } }

    @discardableResult
    func requestHealthAccess() async -> Bool {
        guard HealthBridge.available, storageReady, !needsEraseRetry, !erasing, !updatingHealth else {
            healthStatus = "Apple Health is unavailable right now. You can use your ring without it."
            return false
        }
        updatingHealth = true
        defer { updatingHealth = false }
        let generation = healthSession
        do {
            try await health.requestAccess()
            guard generation == healthSession else { return false }
            // iOS confirms only that the sheet closed. A denied or limited read
            // is indistinguishable from an empty category.
            healthConnected = true
            healthStatus = "Checking for shared readings…"
            refetchHealth = true
            watchHealth()
            updateActivity()
            return true
        } catch {
            healthStatus = "Couldn't request Apple Health access. You can try again later."
            return false
        }
    }

    func disconnectHealth() {
        guard let store, !updatingHealth else { return }
        healthSession += 1
        updatingHealth = true
        healthConnected = false
        refetchHealth = false
        explicitCalibration = false
        health.stop()
        calibration = nil
        appliedCalibration = nil
        lastHealthRead = nil
        healthStatus = nil
        Task {
            defer { updatingHealth = false }
            do {
                try await onWorker { try store.clearHealth() }
                hasHealthCopies = false
                clearCachedSummaries()
            } catch {
                healthStatus = "Reads are off. The local Health copies couldn't be removed. Please try again."
            }
        }
    }

    func setMotion(_ enabled: Bool) {
        guard storageReady, !needsEraseRetry, !erasing, !motionPending else { return }
        motionSession += 1
        if !enabled {
            trackRides = false
            motionEnabled = false
            do { try store?.stopMotion() } catch { trackerStatus = "Motion stopped. Couldn’t save this change. Try again." }
            return
        }
        guard MotionHistory.available, !MotionHistory.denied else {
            trackerStatus = "Allow Motion & Fitness in Settings to filter riding and driving."
            return
        }
        motionPending = true
        Task {
            defer { motionPending = false }
            // Trigger a permission request only from this explicit action.
            let now = Date()
            _ = try? await MotionHistory.changes(from: now.addingTimeInterval(-60), to: now)
            motionEnabled = MotionHistory.authorized
            if motionEnabled { trackerStatus = nil; updateActivity() }
            else { trackerStatus = "Motion is off. You can allow it later in Settings." }
        }
    }

    func setRoutes(_ enabled: Bool) {
        guard storageReady, !erasing, !motionPending,
              !enabled || (motionEnabled && MotionHistory.authorized) else { return }
        trackRides = enabled
    }

    func clearLocation(includingMotion: Bool) {
        guard let store, !motionPending else { return }
        motionSession += 1
        trackRides = false
        if includingMotion {
            motionEnabled = false
            calibration = nil
            appliedCalibration = nil
        }
        motionPending = true
        Task {
            defer { motionPending = false }
            do {
                try await onWorker { try store.clearLocation(includingMotion: includingMotion) }
                clearCachedSummaries()
                if includingMotion { updateActivity() }
                trackerStatus = includingMotion ? "Motion and routes removed." : "Routes removed."
            } catch { trackerStatus = "Couldn't remove the local copies. Please try again." }
        }
    }

    private func clearCachedSummaries() {
        trendTask?.cancel()
        trendRunning = nil
        trendLoading = false
        trend = []
        trendNext = nil
        readinessBuilder = nil
        widgetKey = nil
        refresh()
        reloadWidget()
    }

    func updateActivity() { Task { await updateActivity(onlyIfHealthIsNew: false) } }

    func checkCalibration() {
        guard healthConnected, !erasing else { return }
        explicitCalibration = true
        updateActivity()
    }

    /// HealthKit does not tell us which read permissions changed in Settings.
    /// Rebuild only the queried interval from the data currently visible.
    func refreshHealthHistory() {
        guard healthConnected, !erasing, !checkingActivity, !updatingHealth else { return }
        refetchHealth = true
        healthStatus = "Refreshing the last 90 days…"
        updateActivity()
    }

    private func watchHealth() {
        guard healthConnected else { return }
        health.watch { done in
            Task { @MainActor in
                let model = RingModel.shared
                guard model.healthConnected else { done(); return }
                model.healthChanged.append(done)
                guard model.healthChanged.count == 1 else { return }
                try? await Task.sleep(for: .seconds(3))
                let keepAlive = BackgroundWork("Health changed")
                // iOS woke the app anyway: use a link that is still open, if a sync is due.
                if model.keepsConnection, model.busy == nil, model.link?.isConnected == true,
                   Date().timeIntervalSince(model.lastSyncAttempt ?? .distantPast) >= model.syncGap {
                    model.sync(.ringNearby)
                }
                await model.updateActivity(onlyIfHealthIsNew: true)
                keepAlive.end()
            }
        }
    }

    /// A refresh requested during another refresh runs after it. Don't acknowledge
    /// Health deliveries until the changes (including deletions) are committed.
    private func updateActivity(onlyIfHealthIsNew: Bool) async {
        guard !activityRunning else { activityAgain = true; return }
        activityRunning = true
        checkingActivity = true
        defer {
            checkingActivity = false
            activityRunning = false
            if activityAgain {
                activityAgain = false
                updateActivity()
            } else {
                let waiting = healthChanged
                healthChanged.removeAll()
                waiting.forEach { $0() }
                reloadWidget()
            }
        }
        guard let store, storageReady, !erasing, !needsEraseRetry else { return }
        var healthChanged = false
        if healthConnected, UIApplication.shared.isProtectedDataAvailable {
            do { healthChanged = try await readHealth(store) }
            catch { healthStatus = "Couldn't read Health. Your ring can still sync. Try again after unlocking." }
        }
        guard !erasing else { return }
        if onlyIfHealthIsNew && !healthChanged && !explicitCalibration { return }
        if motionEnabled && MotionHistory.authorized {
            do { try await readMotion(store) }
            catch { trackerStatus = "Motion updates are unavailable. Ring syncing still works." }
        }
        if healthConnected, !erasing, hasHealthCopies, hasEvents {
            do { try await recalibrate(store) }
            catch { healthStatus = "Couldn't check Watch calibration. Try again after unlocking." }
        }
        refresh()
    }

    private func readMotion(_ store: Store) async throws {
        let generation = motionSession
        let now = Date()
        let last = try await onWorker { try store.lastMotionStart() }
        let from = max(last ?? .distantPast, now.addingTimeInterval(-7 * 86_400 + 60))
        guard from < now, generation == motionSession, motionEnabled else { return }
        let changes = try await MotionHistory.changes(from: from, to: now)
        guard !changes.isEmpty, generation == motionSession, motionEnabled else { return }
        try await onWorker { try store.saveMotion(changes) }
    }

    private func readHealth(_ store: Store) async throws -> Bool {
        let generation = healthSession
        let anchors: [String: Data] = refetchHealth ? [:] : try store.preference("healthAnchors") ?? [:]
        let since = Date().addingTimeInterval(-Calibrator.lookback)
        let c = try await health.changes(anchors: anchors, since: since)
        guard generation == healthSession, healthConnected else { return false }
        let changed = !c.samples.isEmpty || !c.workouts.isEmpty || !c.deleted.isEmpty
        if c.replaced || c.advanced || changed {
            try await onWorker {
                try store.applyHealth(samples: c.samples, workouts: c.workouts, deleted: c.deleted,
                                      anchors: c.anchors, replacing: c.replaced, since: since)
            }
            guard generation == healthSession, healthConnected else { return false }
            refetchHealth = false
            hasHealthCopies = try store.hasHealthCopies()
            if c.replaced || !c.deleted.isEmpty {
                calibration = nil
                appliedCalibration = nil
                clearCachedSummaries()
            }
        }
        if hasHealthCopies {
            healthStatus = changed ? "Updated from the data available in Apple Health." : "No new shared readings."
        } else {
            healthStatus = "No shared readings found. Check Health permissions if you expected data."
        }
        lastHealthRead = Date()
        return changed || c.replaced
    }

    private func recalibrate(_ store: Store) async throws {
        let profile = profile, generation = healthSession, motion = motionSession, now = Date()
        let boundary = try store.currentRingStart()
        if !explicitCalibration, let calibration,
           !calibration.needsRefresh(at: now, ringSince: boundary, weight: profile.weightKg) { return }
        explicitCalibration = false
        let cal = try await onWorker {
            try Calibrator.fit(store: store, from: now.addingTimeInterval(-Calibrator.lookback),
                               to: now, profile: profile, now: now)
        }
        guard healthConnected, generation == healthSession, motion == motionSession,
              self.profile.weightKg == profile.weightKg,
              try store.currentRingStart() == cal.ringSince else { return }
        calibration = cal
        appliedCalibration = cal.applying(previous: appliedCalibration)
    }

    private func onWorker<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in worker.async { cont.resume(with: Result { try body() }) } }
    }

    /// A ride's GPS points (read only, so straight from the main thread like the summary).
    func route(for ride: Ride) -> [RoutePoint] { (try? screenStore?.route(from: ride.start, to: ride.end)) ?? [] }

    /// Event counts per type, for Ring, Advanced, Event types. Only when that list is open: it
    /// counts every stored event, which grows by about 55,000 a day (it used to run at every refresh).
    func loadTagCounts() async {
        guard let store = screenStore else { return }
        if let counts = try? await Task.detached(priority: .userInitiated, operation: { try store.reader().eventTagCounts() }).value {
            tagCounts = counts
        }
    }

    var motionDenied: Bool { MotionHistory.denied }
    var motionAvailable: Bool { MotionHistory.available }
    var locationAlways: Bool { tracker.authorization == .authorizedAlways }

    // MARK: Background refresh

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { task in
            Task { @MainActor in RingModel.shared.handle(task, .backgroundRefresh) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processingTaskID, using: nil) { task in
            Task { @MainActor in RingModel.shared.handle(task, .processing) }
        }
    }

    func scheduleBackgroundRefresh() {
        guard canSync else {
            for id in [Self.refreshTaskID, Self.processingTaskID] {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            }
            return
        }
        let req = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        req.earliestBeginDate = Date().addingTimeInterval(30 * 60)
        try? BGTaskScheduler.shared.submit(req)
        let night = BGProcessingTaskRequest(identifier: Self.processingTaskID)
        night.earliestBeginDate = Date().addingTimeInterval(60 * 60)
        night.requiresNetworkConnectivity = false
        night.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(night)
    }

    private func handle(_ task: BGTask, _ origin: SyncOrigin) {
        scheduleBackgroundRefresh()
        note(.backgroundCheck)
        // Only a link that is up: a request still waiting for the ring stays with iOS.
        task.expirationHandler = { [link] in if link?.isConnected == true { link?.disconnect() } }
        sync(origin) { [weak self] ok in
            // Also when the sync didn't run (busy, paused): leave the reconnect request.
            self?.rearm()
            task.setTaskCompleted(success: ok)
        }
    }

    // MARK: Helpers

    /// Check that a sync can be saved first. A stale file handle can recover
    /// after a reopen. No storage statistics or raw diagnostics are needed.
    nonisolated static func ready(_ store: Store) throws {
        do { try store.check() }
        catch {
            do { try store.reopen(); try store.check() }
            catch { throw OuraError("The database isn’t writable.") }
        }
    }

    private func report(_ error: Error) {
        lastError = RingIssue(error.localizedDescription).summary
    }

    private func save<T: Encodable>(_ value: T?, _ name: String) {
        guard storageReady, !erasing, let store else { return }
        do { try store.setLocal(value, for: name) }
        catch { lastError = "Couldn't save this change on your iPhone. Check available storage and try again." }
    }
}

enum MeasureKind: String, Codable, CaseIterable, Identifiable {
    case heartRate, hrv, spo2

    /// A measurement runs until the sheet closes, at most this long.
    static let maxSeconds: Double = 300
    /// HRV shows a rough figure from this many clean beat pairs, firm from `HRVResult.minPairs`.
    static let roughPairs = 10

    var id: String { rawValue }
    var title: String { [.heartRate: "Heart rate", .hrv: "HRV", .spo2: "Blood oxygen"][self]! }
    var unit: String { [.heartRate: "bpm", .hrv: "ms", .spo2: "%"][self]! }
    var about: String {
        switch self {
        case .heartRate: return "Live from the ring: the first number shows once it sends clean beats (usually within 15 s), then refreshes about every 10 s. Rest your hand flat and keep still; tap the check mark when you have it."
        case .hrv: return "HRV needs a run of clean beats: a rough figure shows after 10 clean beat pairs and firms up at 30 (a minute or two). Sit still with your hand resting flat; movement spoils beats."
        case .spo2: return "The ring's first blood-oxygen reading takes about 25 s, then more arrive every 15 s or so. Keep your hand still; tap the check mark when you have it."
        }
    }
}

struct Measurement {
    let kind: MeasureKind
    var phase: String
    var started: Date?
    var value: Double?    // the live headline: bpm, HRV ms, or the SpO2 median so far
    var rough = false     // HRV from fewer than 30 clean beat pairs
    var bpm: Double?      // shown under HRV
    var latest: Double?   // the newest SpO2 reading
    var result: String?
}

/// One day on the Trends tab.
struct DayPoint: Identifiable, Equatable {
    let day: Date
    var steps: Double?
    var kcal: Double?
    /// Active plus resting.
    var totalKcal: Double?
    var sleepMinutes: Double?
    var sleepScore: Int?
    /// Last night's skin temperature against the 30 nights before it (°C).
    var tempDeviation: Double?
    /// Overnight when there is a night, else while sitting during the day.
    var restingHR: Double?
    var hrv: Double?
    var readiness: Int?
    var id: Date { day }
    var hasData: Bool { steps != nil || sleepMinutes != nil || restingHR != nil || hrv != nil }
}

/// The latest on-demand reading of a kind (not nightly data).
struct SpotReading: Codable {
    let value: Double
    let at: Date
    let detail: String
}

/// Keeps the app running after it leaves the screen until `end` (iOS allows about 30 s), so a
/// sync's follow-up work isn't frozen halfway.
@MainActor
final class BackgroundWork {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Set from the main thread, read by the ring worker.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
