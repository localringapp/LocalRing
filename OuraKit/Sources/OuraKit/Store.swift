// Local SQLite event store: raw ring events, decoded samples, sync anchors, and optional Health copies.
// dropped into the app (simulator replay) and analysis scripts read either one.
import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class Store {
    private var db: OpaquePointer?
    public let url: URL
    /// Held around every SQLite call, so `reopen` can swap the connection between two of them,
    /// and around each whole transaction, so no other thread's statement lands inside one.
    private let gate = NSRecursiveLock()
    /// A connection made by `reader()`: it only reads.
    public let readOnly: Bool

    /// Opens (creating if needed) the database at `url`. On iOS the file is readable after the
    /// first unlock, so background Bluetooth wakes can write to it while the phone is locked.
    public convenience init(url: URL) throws { try self.init(url: url, readOnly: false) }

    private init(url: URL, readOnly: Bool) throws {
        self.url = url
        self.readOnly = readOnly
        if !readOnly {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            #if os(iOS)
            // Keep the whole app-owned support directory off device backups,
            // including any new SQLite journals and migration sidecars.
            try Self.protectLocalItem(dir)
            #endif
        }
        try open()
    }

    #if os(iOS)
    public static func protectLocalItem(_ item: URL) throws {
        var url = item
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                               ofItemAtPath: url.path)
    }
    #endif

    /// A second connection to the same file, for reading on another thread (the screen) while
    /// this one writes on its own. It sees only finished transactions, never half of a sync, and
    /// it never waits for one: a long write here (a merge, a decode) used to hold up every read
    /// on the one connection, and so the screen. Any write through it fails.
    public func reader() throws -> Store { try Store(url: url, readOnly: true) }

    /// On gate (or in init). Opens the connection; on failure none is left open.
    private func open() throws {
        var fresh: OpaquePointer?
        guard sqlite3_open_v2(url.path, &fresh, SQLITE_OPEN_READWRITE | (readOnly ? 0 : SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let why = Self.describe(fresh)
            sqlite3_close_v2(fresh)
            throw OuraError("could not open the database: \(why)")
        }
        db = fresh
        if readOnly {
            // The writer made the tables and the write-ahead files; this one only reads (and says so
            // to SQLite, so a stray write is refused instead of racing the writer).
            sqlite3_busy_timeout(db, 5000)
            sqlite3_extended_result_codes(db, 1)
            try exec("PRAGMA query_only = 1")
            return
        }
        #if os(iOS)
        try Self.protectLocalItem(url)
        #else
        chmod(url.path, 0o600)
        #endif
        sqlite3_busy_timeout(db, 5000)
        sqlite3_extended_result_codes(db, 1)
        // The write-ahead file is cut back to 8 MB after a checkpoint instead of staying at its
        // largest size for good (a full re-decode once left it at 77 MB).
        try exec("PRAGMA journal_mode=WAL; PRAGMA journal_size_limit=8388608;" + Self.schema)
        #if os(iOS)
        try exec("PRAGMA secure_delete=ON")
        for ext in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + ext) {
            try Self.protectLocalItem(URL(fileURLWithPath: url.path + ext))
        }
        #endif
    }

    /// SQLite's message with its exact code and the system's own error behind it, e.g.
    /// "disk I/O error (code 3338, system error 28: No space left on device)".
    private static func describe(_ db: OpaquePointer?) -> String {
        guard let db else { return "out of memory" }
        var text = "\(String(cString: sqlite3_errmsg(db))) (code \(sqlite3_extended_errcode(db))"
        let sys = sqlite3_system_errno(db)
        if sys != 0 { text += ", system error \(sys): \(String(cString: strerror(sys)))" }
        return text + ")"
    }

    /// Whether a write can start: catches a connection that has stopped working.
    public func check() throws {
        gate.lock(); defer { gate.unlock() }
        try exec("BEGIN IMMEDIATE")
        try exec("ROLLBACK")
    }

    /// Close the connection and open a new one (after `check` failed). Call it between pieces of
    /// work on the queue that writes, never inside a transaction; reads on other threads wait.
    public func reopen() throws {
        gate.lock(); defer { gate.unlock() }
        sqlite3_close_v2(db)
        db = nil
        try open()
    }

    /// Let go of the attached database "x". If SQLite refuses (it does while any statement on this
    /// connection is unfinished), a new connection is the only way to drop it: left attached,
    /// it makes every later merge fail.
    private func detach() {
        if (try? exec("DETACH DATABASE x")) == nil { try? reopen() }
    }

    /// Fold the write-ahead file back into the database and empty it. Best effort.
    public func checkpoint() {
        gate.lock(); defer { gate.unlock() }
        guard db != nil else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    /// The tables, without the journal mode.
    static let schema = """
        CREATE TABLE IF NOT EXISTS device (serial TEXT PRIMARY KEY, hardware_id TEXT, firmware TEXT,
            updated_unix INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS sync_state (serial TEXT PRIMARY KEY, next_cursor INTEGER NOT NULL,
            last_sync_unix INTEGER NOT NULL);
        -- One row per sync. anchor_unix/anchor_ticks pair the clock we set with the ring's tick
        -- count at that moment; events are dated with the anchor of the sync that fetched them, less
        -- any time the ring was off in between (RingClock).
        CREATE TABLE IF NOT EXISTS syncs (id INTEGER PRIMARY KEY AUTOINCREMENT, serial TEXT NOT NULL,
            started_unix INTEGER NOT NULL, anchor_unix INTEGER, anchor_ticks INTEGER, utc_offset_min INTEGER,
            cursor_before INTEGER NOT NULL, cursor_after INTEGER, new_events INTEGER);
        CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY AUTOINCREMENT, serial TEXT NOT NULL,
            sync_id INTEGER NOT NULL REFERENCES syncs(id), tag INTEGER NOT NULL, ring_ts INTEGER NOT NULL,
            body BLOB NOT NULL, captured_unix INTEGER NOT NULL, UNIQUE(serial, tag, ring_ts, body));
        CREATE INDEX IF NOT EXISTS idx_events_tag_ts ON events(tag, ring_ts);
        -- Derived; rebuilt from events. t_ms is Unix ms.
        CREATE TABLE IF NOT EXISTS samples (kind TEXT NOT NULL, t_ms INTEGER NOT NULL, value REAL NOT NULL,
            event_id INTEGER NOT NULL REFERENCES events(id));
        CREATE INDEX IF NOT EXISTS idx_samples_kind_t ON samples(kind, t_ms);
        -- Numbers the store keeps about itself. decoded_through: the newest event `decode` has read.
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value INTEGER NOT NULL);
        -- Local to one installation. Excluded from all history exports and merges.
        CREATE TABLE IF NOT EXISTS local_state (key TEXT PRIMARY KEY, body BLOB NOT NULL);
        -- From the phone, not the ring (so never rebuilt by decode). The motion chip's activity
        -- changes: each runs until the next one starts.
        CREATE TABLE IF NOT EXISTS phone_motion (start_ms INTEGER PRIMARY KEY, kind TEXT NOT NULL,
            confidence INTEGER NOT NULL);
        -- Apple Health samples from other sources (the Watch, the iPhone), for calibration and so
        -- Watch minutes are never counted twice. kind: steps, kcal, hr.
        CREATE TABLE IF NOT EXISTS health_samples (uuid TEXT PRIMARY KEY, source TEXT NOT NULL, kind TEXT NOT NULL,
            start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, value REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_health_kind_t ON health_samples(kind, start_ms);
        CREATE TABLE IF NOT EXISTS workouts (uuid TEXT PRIMARY KEY, source TEXT NOT NULL, activity TEXT NOT NULL,
            start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, kcal REAL, distance_m REAL);
        -- GPS points recorded while riding.
        CREATE TABLE IF NOT EXISTS route (t_ms INTEGER PRIMARY KEY, lat REAL NOT NULL, lon REAL NOT NULL,
            speed REAL, accuracy REAL);
        """

    /// The phone-side tables (a merge copies each one the other file has).
    static let phoneTables = ["phone_motion", "health_samples", "workouts", "route"]

    deinit { sqlite3_close_v2(db) }

    private func exec(_ sql: String) throws {
        gate.lock(); defer { gate.unlock() }
        guard db != nil else { throw OuraError("sqlite: the database isn't open") }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            sqlite3_free(err)
            throw OuraError("sqlite: \(Self.describe(db))")
        }
    }

    /// Prepare, bind (Int64, Double, String or [UInt8]) and step one statement.
    @discardableResult
    private func run(_ sql: String, _ args: [Any?], row: ((OpaquePointer) -> Void)? = nil) throws -> Int {
        gate.lock(); defer { gate.unlock() }
        guard db != nil else { throw OuraError("sqlite: the database isn't open") }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw OuraError("sqlite prepare failed: \(Self.describe(db))")
        }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Int64: sqlite3_bind_int64(st, idx, v)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as String: sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT)
            case let v as [UInt8] where v.isEmpty: sqlite3_bind_zeroblob(st, idx, 0)
            case let v as [UInt8]: v.withUnsafeBytes { _ = sqlite3_bind_blob(st, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            default: sqlite3_bind_null(st, idx)
            }
        }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { row?(st!); continue }
            guard rc == SQLITE_DONE else { throw OuraError("sqlite step failed: \(Self.describe(db))") }
            return Int(sqlite3_changes(db))
        }
    }

    /// Runs `body` in one write transaction. The gate is held throughout: SQLite keeps one
    /// transaction per connection, so another thread's statement in between would join this one
    /// (and be rolled back with it), and its own transaction would fail to begin. A transaction
    /// started inside another (on the same thread, the only one that can) simply joins it.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        gate.lock(); defer { gate.unlock() }
        if inTransaction { return try body() }
        try exec("BEGIN IMMEDIATE")
        inTransaction = true
        defer { inTransaction = false }
        do {
            let r = try body()
            try exec("COMMIT")
            return r
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
    /// On gate.
    private var inTransaction = false

    // MARK: Private settings and optional sources

    public func local<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T? {
        var payload: Data?
        try run("SELECT body FROM local_state WHERE key = ?", [name]) { row in
            if let bytes = sqlite3_column_blob(row, 0) {
                payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
            }
        }
        guard let payload else { return nil }
        return try JSONDecoder().decode(type, from: payload)
    }

    /// Optional preferences can outlive the schema that encoded them. Allow
    /// an individual unreadable value to fall back to its default. Never treat
    /// a locked store or a failed database query as a missing setting.
    public func preference<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T? {
        do { return try local(name, as: type) }
        catch is DecodingError { return nil }
    }

    public func setLocal<T: Encodable>(_ value: T?, for name: String) throws {
        if let value {
            let data = try JSONEncoder().encode(value)
            try run("INSERT OR REPLACE INTO local_state VALUES (?, ?)", [name, [UInt8](data)])
        } else {
            try run("DELETE FROM local_state WHERE key = ?", [name])
        }
    }

    /// Only a verified selection can reconnect in the background. A pending
    /// installation keeps its own retry intent, separate from a transferred
    /// key that may only be used for authentication.
    public enum Pairing: Equatable {
        case none
        case pending(UUID, installing: Bool)
        case verified(UUID)

        public var verifiedID: UUID? {
            if case let .verified(id) = self { return id }
            return nil
        }

        public var pendingID: UUID? {
            if case let .pending(id, _) = self { return id }
            return nil
        }

        /// A different saved key may prove an existing connection, never
        /// continue the interrupted installation of the key it replaced.
        public var withEarlierKey: Pairing {
            if let pendingID { return .pending(pendingID, installing: false) }
            return self
        }
    }

    public func pairing() throws -> Pairing {
        if let id: UUID = try preference("pendingRing") {
            return .pending(id, installing: try preference("pendingInstall") ?? false)
        }
        if let id: UUID = try preference("ringPeripheralID") { return .verified(id) }
        return .none
    }

    /// Keep a single durable target even if the app closes mid-setup. Check
    /// SQLite writes before touching Keychain and roll them back on failure.
    /// A failed commit after the Keychain write is recoverable through Earlier
    /// keys. No credential or fingerprint is written into this database.
    public func savePairing(_ state: Pairing, saveCredential: () throws -> Void = {}) throws {
        try transaction {
            guard try !needsEraseRetry() else { throw OuraError("Finish erasing this iPhone first.") }
            try setLocal(state.verifiedID, for: "ringPeripheralID")
            try setLocal(state.pendingID, for: "pendingRing")
            if case let .pending(_, installing) = state {
                try setLocal(installing, for: "pendingInstall")
            } else {
                try setLocal(nil as Bool?, for: "pendingInstall")
            }
            try saveCredential()
        }
    }

    /// Only discard the old copy after the transaction commits. A crash between
    /// commit and cleanup mustn't put an older setting back on the next launch.
    public func migrateSettings(from defaults: UserDefaults, keepConnections: Bool) throws {
        let encoded = ["profile", "spotReadings", "visibility"]
        let obsolete = ["exportBookmark", "exportFolder", "lastExport", "exportedThrough", "exportBackTo",
                        "healthWrittenThrough", "savedRides", "healthAnchors", "calibration", "appliedCalibration"]
        let flags = ["healthConnected", "trackRides", "askAuthorized"]
        let setup = ["onboardingStarted", "onboarded", "ringPickedHere"]
        let dates = ["pausedUntil", "lastBackgroundSync"]
        try transaction {
            guard try local("settingsMigrated", as: Bool.self) != true else { return }
            let hasHistory = try lastEventID() > 0
            // A restored preferences file is not evidence that the local
            // database or the old phone's credentials came with it.
            let started = defaults.bool(forKey: "onboardingStarted") && !defaults.bool(forKey: "onboarded")
            try setLocal(started, for: "onboardingStarted")
            try setLocal(!started && (hasHistory || (keepConnections && defaults.bool(forKey: "onboarded"))), for: "onboarded")
            for key in encoded where keepConnections || hasHistory {
                if let bytes = defaults.data(forKey: key),
                   (try? JSONSerialization.jsonObject(with: bytes)) != nil {
                    try run("INSERT OR IGNORE INTO local_state VALUES (?, ?)", [key, [UInt8](bytes)])
                }
            }
            if (keepConnections || hasHistory), let value = defaults.object(forKey: "stepGoal") as? Int,
               (1000...30000).contains(value) { try setLocal(value, for: "stepGoal") }
            if keepConnections {
                if let id = defaults.string(forKey: "ringPeripheralID").flatMap(UUID.init) {
                    try setLocal(id, for: "ringPeripheralID")
                }
                for key in flags where defaults.bool(forKey: key) { try setLocal(true, for: key) }
                for key in dates {
                    if let date = defaults.object(forKey: key) as? Date { try setLocal(date, for: key) }
                }
                if defaults.bool(forKey: "trackRides") { try setLocal(true, for: "motionEnabled") }
            }
            if defaults.object(forKey: "exportBookmark") != nil { try setLocal(true, for: "legacyCopies") }
            // Anchors now cover a longer interval. Replay Health once by UUID.
            // Old fits lack evidence dates and must be recomputed on this device.
            try setLocal(true, for: "settingsMigrated")
        }
        let retired = encoded + obsolete + flags + dates + setup
        for key in retired + ["stepGoal", "ringPeripheralID"] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Apply all Health changes and their new cursors together. Deletions or a fresh
    /// read invalidate retained adjustments, including when there are no additions.
    public func applyHealth(samples: [HealthSample], workouts: [Workout], deleted: [String],
                            anchors: [String: Data], replacing: Bool, since: Date? = nil) throws {
        try transaction {
            if replacing, let since {
                // A new HealthKit cursor only replaces what was fetched. Older
                // history is kept until the user explicitly removes it.
                for table in ["health_samples", "workouts"] {
                    try run("DELETE FROM \(table) WHERE end_ms >= ?", [Self.ms(since)])
                }
            } else if replacing {
                try exec("DELETE FROM health_samples; DELETE FROM workouts")
            }
            if replacing || !deleted.isEmpty { try clearCalibration() }
            try saveHealth(samples)
            try saveWorkouts(workouts)
            try deleteHealth(uuids: deleted)
            try setLocal(anchors, for: "healthAnchors")
        }
    }

    public func clearCalibration() throws {
        try run("DELETE FROM local_state WHERE key IN ('calibration','appliedCalibration')", [])
    }

    /// These methods remove only local copies. The ring history and Apple
    /// Health originals belong to their respective owners.
    public func hasHealthCopies() throws -> Bool {
        var found = false
        try run("SELECT 1 WHERE EXISTS (SELECT 1 FROM health_samples) OR EXISTS (SELECT 1 FROM workouts)", []) { _ in found = true }
        return found
    }

    public func clearHealth() throws {
        try transaction {
            try exec("DELETE FROM health_samples; DELETE FROM workouts")
            try run("DELETE FROM local_state WHERE key IN ('healthAnchors','healthConnected','lastHealthRead')", [])
            try clearCalibration()
        }
        checkpoint()
    }

    public func clearLocation(includingMotion: Bool) throws {
        try transaction {
            try exec("DELETE FROM route")
            try setLocal(false, for: "trackRides")
            if includingMotion {
                try exec("DELETE FROM phone_motion")
                try setLocal(false, for: "motionEnabled")
                try clearCalibration()
            }
        }
        checkpoint()
    }

    /// The erase spans the history, widget, legacy files and Keychain.
    /// Never offer a leftover key as a new pairing while cleanup is pending.
    public func needsEraseRetry() throws -> Bool {
        try local("erasePending", as: Bool.self) == true
    }

    /// Only after explicit confirmation. Commit all local deletion together.
    /// Keep the migration marker so stale preferences cannot refill an empty
    /// database. Leave credential deletion to the separate Keychain step.
    public func eraseLocalHistory() throws {
        try transaction {
            try exec("""
                DELETE FROM samples;
                DELETE FROM events;
                DELETE FROM syncs;
                DELETE FROM sync_state;
                DELETE FROM device;
                DELETE FROM phone_motion;
                DELETE FROM health_samples;
                DELETE FROM workouts;
                DELETE FROM route;
                DELETE FROM meta;
                DELETE FROM local_state;
                DELETE FROM sqlite_sequence WHERE name IN ('events','syncs');
                """)
            try setLocal(true, for: "settingsMigrated")
            try setLocal(true, for: "erasePending")
        }
        checkpoint()
    }

    // MARK: Sync bookkeeping

    public func saveDevice(serial: String, hardware: String, firmware: String) throws {
        try run("""
            INSERT INTO device VALUES (?, ?, ?, ?) ON CONFLICT(serial) DO UPDATE SET
            hardware_id=excluded.hardware_id, firmware=excluded.firmware, updated_unix=excluded.updated_unix
            """, [serial, hardware, firmware, Int64(Date().timeIntervalSince1970)])
    }

    /// The software version the ring gave at its last sync.
    public func ringFirmware() throws -> String? {
        var version: String?
        try run("SELECT firmware FROM device ORDER BY updated_unix DESC LIMIT 1", []) { row in
            version = sqlite3_column_text(row, 0).map { String(cString: $0) }
        }
        return version.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The first successful sync in the current run of one ring. Old database
    /// imports can have newer row IDs, so order by the sync clock. With one ring
    /// all its history is eligible, including data from before the first sync.
    public func currentRingStart() throws -> Date? {
        var boundary: Date?
        try run("""
            WITH finished AS (
                SELECT serial, anchor_unix AS t FROM syncs
                WHERE cursor_after IS NOT NULL AND anchor_unix IS NOT NULL
            ), current AS (SELECT serial FROM finished ORDER BY t DESC LIMIT 1)
            SELECT MIN(t) FROM finished
            WHERE t > (SELECT MAX(t) FROM finished WHERE serial <> (SELECT serial FROM current))
            """, []) { row in
            if sqlite3_column_type(row, 0) != SQLITE_NULL {
                boundary = Date(timeIntervalSince1970: sqlite3_column_double(row, 0))
            }
        }
        return boundary
    }

    public func cursor(serial: String) throws -> UInt32 {
        var c: UInt32 = 0
        // Clamped: a damaged or hand-edited row must not crash the app at every sync.
        try run("SELECT next_cursor FROM sync_state WHERE serial = ?", [serial]) { c = UInt32(clamping: sqlite3_column_int64($0, 0)) }
        return c
    }

    /// Start over from the ring's first event (after a factory reset; re-pulled events are ignored as duplicates).
    public func resetCursor(serial: String) throws {
        try run("UPDATE sync_state SET next_cursor = 0 WHERE serial = ?", [serial])
    }

    public func beginSync(serial: String, cursor: UInt32, anchorUnix: Int64, anchorTicks: UInt32, utcOffsetMin: Int) throws -> Int64 {
        // One lock around the insert and reading its id: an insert from another thread in between
        // (a Health or route write) would hand back that row's id, and this sync's events would be
        // filed under the wrong sync and dated by the wrong anchor.
        gate.lock(); defer { gate.unlock() }
        try run("""
            INSERT INTO syncs (serial, started_unix, anchor_unix, anchor_ticks, utc_offset_min, cursor_before)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [serial, Int64(Date().timeIntervalSince1970), anchorUnix, Int64(anchorTicks), Int64(utcOffsetMin), Int64(cursor)])
        return sqlite3_last_insert_rowid(db)
    }

    public func endSync(id: Int64, cursor: UInt32, newEvents: Int) throws {
        try run("UPDATE syncs SET cursor_after = ?, new_events = ? WHERE id = ?", [Int64(cursor), Int64(newEvents), id])
    }

    /// Store a batch and advance the cursor in one transaction. Returns rows actually added.
    public func insert(_ events: [RingEvent], serial: String, syncID: Int64, next: UInt32) throws -> Int {
        let now = Int64(Date().timeIntervalSince1970)
        return try transaction {
            var added = 0
            for e in events {
                added += try run("""
                    INSERT OR IGNORE INTO events (serial, sync_id, tag, ring_ts, body, captured_unix) VALUES (?, ?, ?, ?, ?, ?)
                    """, [serial, syncID, Int64(e.tag), Int64(e.timestamp), e.body, now])
            }
            try run("""
                INSERT INTO sync_state VALUES (?, ?, ?) ON CONFLICT(serial) DO UPDATE SET
                next_cursor=excluded.next_cursor, last_sync_unix=excluded.last_sync_unix
                """, [serial, Int64(next), now])
            return added
        }
    }

    /// When the last sync that reached the ring finished (nil if never).
    public func lastSync() throws -> Date? {
        var t: Int64?
        try run("SELECT MAX(last_sync_unix) FROM sync_state", []) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { t = sqlite3_column_int64($0, 0) }
        }
        return t.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    /// How far the history is downloaded: the ring time the latest sync got up to, how far short
    /// of the ring's clock it stopped (a sync that ran out of time leaves the rest for the next one),
    /// and how many events it added.
    public func downloaded() throws -> (through: Date, behind: TimeInterval, added: Int)? {
        var r: (Date, TimeInterval, Int)?
        try run("""
            SELECT anchor_unix, anchor_ticks, cursor_after, IFNULL(new_events, 0) FROM syncs
            WHERE cursor_after IS NOT NULL AND anchor_ticks IS NOT NULL ORDER BY started_unix DESC, id DESC LIMIT 1
            """, []) {
            let unix = sqlite3_column_int64($0, 0), ticks = sqlite3_column_int64($0, 1), cursor = sqlite3_column_int64($0, 2)
            r = (Self.date(eventTime(ringTicks: cursor, anchorUnix: unix, anchorTicks: ticks)), max(0, Double(ticks - cursor) / 10),
                 Int(sqlite3_column_int64($0, 3)))
        }
        return r
    }

    public func eventCount() throws -> Int {
        var n = 0
        try run("SELECT COUNT(*) FROM events", []) { n = Int(sqlite3_column_int64($0, 0)) }
        return n
    }

    // MARK: Decoding

    /// Events read and decoded at a time. All at once held every event body in memory, which a
    /// large merge, or a re-decode of months of wear, can't afford on a phone.
    public static let decodeBatch = 20_000
    private static let decodedKey = "decoded_through"

    /// Decode events not yet in `samples` (or all of them with `rebuild`, after a decoder change).
    /// Returns sample counts per kind added.
    ///
    /// New events are taken a batch at a time, each in its own transaction: what has landed is
    /// kept, and the next call carries on after it. A rebuild is all or nothing: cut off part way,
    /// the samples that were there stay.
    @discardableResult
    public func decode(rebuild: Bool = false, batch: Int = Store.decodeBatch) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        let clock = try ringClock()
        if rebuild {
            try transaction {
                try exec("DELETE FROM samples")
                var after: Int64 = 0
                while let last = try decodeBatch(after: after, limit: batch, clock: clock, counts: &counts) { after = last }
                try setMeta(Self.decodedKey, after)
            }
            return counts
        }
        let (start, saved) = try decodedThrough()
        var after = start, marked = saved
        while true {
            let last: Int64? = try transaction {
                guard let last = try decodeBatch(after: after, limit: batch, clock: clock, counts: &counts) else { return nil }
                try setMeta(Self.decodedKey, last)
                return last
            }
            guard let last else { break }
            after = last
            marked = last
        }
        if marked != after { try setMeta(Self.decodedKey, after) }
        return counts
    }

    /// How to date this store's events. Reads one row per sync and the few restart records, so not for the
    /// main thread.
    func ringClock() throws -> RingClock {
        var syncs: [RingClock.Sync] = [], restarts: [RingClock.Restart] = []
        try run("""
            SELECT id, serial, anchor_unix, anchor_ticks, cursor_after FROM syncs
            WHERE anchor_unix IS NOT NULL AND anchor_ticks IS NOT NULL ORDER BY serial, anchor_unix, id
            """, []) { st in
            syncs.append(.init(id: sqlite3_column_int64(st, 0),
                               serial: sqlite3_column_text(st, 1).map { String(cString: $0) } ?? "",
                               unix: sqlite3_column_int64(st, 2), ticks: sqlite3_column_int64(st, 3),
                               readTo: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(st, 4)))
        }
        // 0x42, written just before the restart record: Unix seconds (8 bytes), then the time zone.
        try run("""
            SELECT r.sync_id, r.ring_ts, r.body, (SELECT c.body FROM events c WHERE c.tag = 66 AND c.serial = r.serial
                AND c.ring_ts BETWEEN r.ring_ts - 5 AND r.ring_ts - 1 ORDER BY c.ring_ts DESC, c.id DESC LIMIT 1)
            FROM events r WHERE r.tag = 65
            """, []) { st in
            let own = Self.blob(st, 3)
            restarts.append(.init(syncID: sqlite3_column_int64(st, 0), ticks: sqlite3_column_int64(st, 1),
                                  ownUnix: own.count >= 8 && own[4..<8].allSatisfy { $0 == 0 } ? Int64(le32(own, 0)) : nil,
                                  cause: RestartCause(Self.blob(st, 2))))
        }
        return RingClock(syncs: syncs, restarts: restarts)
    }

    private static func blob(_ st: OpaquePointer, _ column: Int32) -> [UInt8] {
        let n = Int(sqlite3_column_bytes(st, column))
        return n > 0 ? [UInt8](UnsafeRawBufferPointer(start: sqlite3_column_blob(st, column), count: n)) : []
    }

    /// When the ring wasn't running, oldest first. Not for the main thread.
    public func ringStops() throws -> [RingStop] {
        try ringClock().stops.map { stop in
            var stop = stop
            try run("SELECT value FROM samples WHERE kind = ? AND t_ms <= ? ORDER BY t_ms DESC LIMIT 1",
                    [Kind.battery, Self.ms(stop.from)]) { stop.batteryBefore = Int(sqlite3_column_double($0, 0)) }
            return stop
        }
    }

    /// The ring's own notes about its connections, charge and restarts, oldest first. Looks only at the newest
    /// `rows` events (a few days), so it takes no longer as the history grows; not for the main thread.
    public func ringLog(rows: Int = 200_000, limit: Int = 500) throws -> [RingLogEntry] {
        let clock = try ringClock()
        var found: [(entry: RingLogEntry, tag: UInt8, battery: Int?)] = []
        // `+e.tag` keeps SQLite on the row range; by tag it would read years of debug lines.
        try run("""
            SELECT e.tag, e.ring_ts, e.body, s.anchor_unix, s.anchor_ticks, e.sync_id FROM events e
            JOIN syncs s ON s.id = e.sync_id WHERE s.anchor_ticks IS NOT NULL
            AND e.id > (SELECT IFNULL(MAX(id), 0) FROM events) - ? AND +e.tag IN (65, 67, 69, 83, 91, 97)
            """, [Int64(rows)]) { st in
            guard let tag = UInt8(exactly: sqlite3_column_int64(st, 0)) else { return }
            let body = Self.blob(st, 2)
            let battery = RingLogEntry.battery(tag: tag, body: body)
            guard var text = battery.map({ "Battery \($0)%" }) ?? RingLogEntry.text(tag: tag, body: body) else { return }
            let ticks = sqlite3_column_int64(st, 1), sync = sqlite3_column_int64(st, 5)
            if tag == 0x41, let stop = clock.stop(before: ticks, sync: sync) {
                text += ", after not running for " + RingStop.text(stop.duration)
            }
            let ms = clock.ms(ticks, sync: sync, unix: sqlite3_column_int64(st, 3), anchor: sqlite3_column_int64(st, 4))
            found.append((RingLogEntry(date: Self.date(ms), text: text), tag, battery))
        }
        // The level is noted all day long: only every change of 5% is worth a line, and the first after a restart.
        var shown: Int?
        let entries = found.sorted { $0.entry.date < $1.entry.date }.filter { line in
            if line.tag == 0x41 { shown = nil }
            guard let level = line.battery else { return true }
            if let shown, abs(level - shown) < 5 { return false }
            shown = level
            return true
        }
        return entries.suffix(limit).map(\.entry)
    }

    /// Decode up to `limit` dated events after row `after` into samples. Returns the last event
    /// row read (nil when there were none), whether or not it gave any samples.
    private func decodeBatch(after: Int64, limit: Int, clock: RingClock, counts: inout [String: Int]) throws -> Int64? {
        var rows: [(id: Int64, tag: UInt8, ts: Int64, body: [UInt8], unix: Int64, ticks: Int64, sync: Int64)] = []
        var last: Int64?
        try run("""
            SELECT e.id, e.tag, e.ring_ts, e.body, s.anchor_unix, s.anchor_ticks, s.id FROM events e
            JOIN syncs s ON s.id = e.sync_id WHERE s.anchor_ticks IS NOT NULL AND e.id > ? ORDER BY e.id LIMIT ?
            """, [after, Int64(max(limit, 1))]) { st in
            last = sqlite3_column_int64(st, 0)
            let n = Int(sqlite3_column_bytes(st, 3))
            let body = n > 0 ? [UInt8](UnsafeRawBufferPointer(start: sqlite3_column_blob(st, 3), count: n)) : []
            // A tag that is not a byte can't have come from the ring (a damaged or foreign file): skip it.
            guard let tag = UInt8(exactly: sqlite3_column_int64(st, 1)) else { return }
            rows.append((sqlite3_column_int64(st, 0), tag, sqlite3_column_int64(st, 2),
                         body, sqlite3_column_int64(st, 4), sqlite3_column_int64(st, 5), sqlite3_column_int64(st, 6)))
        }
        for r in rows {
            let time = { clock.ms($0, sync: r.sync, unix: r.unix, anchor: r.ticks) }
            for s in decodeEvent(tag: r.tag, body: r.body, t: time(r.ts), ticks: r.ts, time: time) {
                try run("INSERT INTO samples (kind, t_ms, value, event_id) VALUES (?, ?, ?, ?)", [s.kind, s.t, s.value, r.id])
                counts[s.kind, default: 0] += 1
            }
        }
        return last
    }

    /// The event row `decode` carries on after, and the mark as saved (nil for a store that has none yet).
    ///
    /// The mark is kept in `meta`. It used to be worked out as the newest event among the samples,
    /// which reads every sample: a fifth of a second after three weeks of wear, growing with every
    /// day, at every sync. Trailing events that give no samples were also read again each time.
    private func decodedThrough() throws -> (start: Int64, saved: Int64?) {
        var saved: Int64?
        try run("SELECT value FROM meta WHERE key = ?", [Self.decodedKey]) { saved = sqlite3_column_int64($0, 0) }
        // No samples at all (a new store, or one whose samples were cleared from outside): from the start.
        var newest: Int64?
        try run("SELECT event_id FROM samples ORDER BY rowid DESC LIMIT 1", []) { newest = sqlite3_column_int64($0, 0) }
        guard let newest else { return (0, saved) }
        if let saved {
            // The newest sample row too: the Mac's ring tool adds samples without keeping the mark.
            return (max(saved, newest), saved)
        }
        // A store from before the mark was kept: find it the old way, once.
        var scanned: Int64 = 0
        try run("SELECT COALESCE(MAX(event_id), 0) FROM samples", []) { scanned = sqlite3_column_int64($0, 0) }
        return (scanned, nil)
    }

    /// The saved decode mark (tests).
    var decodedMark: Int64? {
        var v: Int64?
        _ = try? run("SELECT value FROM meta WHERE key = ?", [Self.decodedKey]) { v = sqlite3_column_int64($0, 0) }
        return v
    }

    private func setMeta(_ key: String, _ value: Int64) throws {
        try run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
    }

    /// Stores decoded before the sleep-window kinds existed have `breath` samples but no
    /// movement ones: decode the sleep windows (0x6a, about a thousand a night) again. Everything
    /// else is left alone, so this takes a second where a full rebuild of a year of events would
    /// take minutes. Safe to call every launch: it does nothing once the kinds are there, and it
    /// runs in one transaction, so being killed part way leaves the store as it was.
    @discardableResult
    public func backfillSleepWindows() throws -> Int {
        var have = 0, breaths = 0
        try run("SELECT COUNT(*) FROM (SELECT 1 FROM samples WHERE kind = ? LIMIT 1)", [Kind.sleepMotion]) { have = Int(sqlite3_column_int64($0, 0)) }
        try run("SELECT COUNT(*) FROM (SELECT 1 FROM samples WHERE kind = ? LIMIT 1)", [Kind.breath]) { breaths = Int(sqlite3_column_int64($0, 0)) }
        guard have == 0, breaths > 0 else { return 0 }
        let clock = try ringClock()
        var rows: [(id: Int64, ts: Int64, body: [UInt8], unix: Int64, ticks: Int64, sync: Int64)] = []
        try run("""
            SELECT e.id, e.ring_ts, e.body, s.anchor_unix, s.anchor_ticks, s.id FROM events e
            JOIN syncs s ON s.id = e.sync_id WHERE s.anchor_ticks IS NOT NULL AND e.tag = 106 ORDER BY e.id
            """, []) { st in
            let n = Int(sqlite3_column_bytes(st, 2))
            let body = n > 0 ? [UInt8](UnsafeRawBufferPointer(start: sqlite3_column_blob(st, 2), count: n)) : []
            rows.append((sqlite3_column_int64(st, 0), sqlite3_column_int64(st, 1), body, sqlite3_column_int64(st, 3),
                         sqlite3_column_int64(st, 4), sqlite3_column_int64(st, 5)))
        }
        var added = 0
        try transaction {
            for kind in [Kind.breath, Kind.sleepMotion, Kind.sleepHR] { try run("DELETE FROM samples WHERE kind = ?", [kind]) { _ in } }
            for r in rows {
                let t = clock.ms(r.ts, sync: r.sync, unix: r.unix, anchor: r.ticks)
                for s in decodeEvent(tag: 0x6a, body: r.body, t: t, ticks: r.ts) {
                    try run("INSERT INTO samples (kind, t_ms, value, event_id) VALUES (?, ?, ?, ?)", [s.kind, s.t, s.value, r.id])
                    added += 1
                }
            }
        }
        return added
    }

    /// Drops every sample of the given kinds (tests use it to make a store as an older build left it).
    func deleteSamples(kinds: [String]) throws {
        for kind in kinds { try run("DELETE FROM samples WHERE kind = ?", [kind]) { _ in } }
    }

    // MARK: Queries

    /// Samples of one kind in [from, to), oldest first.
    public func samples(_ kind: String, from: Date, to: Date) throws -> [Sample] {
        var out: [Sample] = []
        try run("SELECT t_ms, value FROM samples WHERE kind = ? AND t_ms >= ? AND t_ms < ? ORDER BY t_ms",
                [kind, Int64(from.timeIntervalSince1970 * 1000), Int64(to.timeIntervalSince1970 * 1000)]) {
            out.append(Sample(kind: kind, t: sqlite3_column_int64($0, 0), value: sqlite3_column_double($0, 1)))
        }
        return out
    }

    /// The most recent sample of a kind, if any.
    public func latest(_ kind: String) throws -> Sample? {
        var s: Sample?
        try run("SELECT t_ms, value FROM samples WHERE kind = ? ORDER BY t_ms DESC LIMIT 1", [kind]) {
            s = Sample(kind: kind, t: sqlite3_column_int64($0, 0), value: sqlite3_column_double($0, 1))
        }
        return s
    }

    /// When the oldest and newest stored events were fetched (Unix seconds), if there are any.
    public func capturedRange() throws -> (first: Int64, last: Int64)? {
        var r: (Int64, Int64)?
        try run("SELECT MIN(captured_unix), MAX(captured_unix) FROM events", []) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { r = (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)) }
        }
        return r
    }

    /// The newest event's row id (0 when there are none). It grows with every event
    /// added, by a sync or a merge.
    public func lastEventID() throws -> Int64 {
        var id: Int64 = 0
        try run("SELECT COALESCE(MAX(id), 0) FROM events", []) { id = sqlite3_column_int64($0, 0) }
        return id
    }

    #if os(macOS)
    /// Merge another database with this schema into this one (the Mac's history, say): its sync
    /// rows are matched on (serial, started_unix) or added, its events are added under the matching
    /// sync and skipped if already here. Never replaces anything, and this store's own sync cursor
    /// stays as it is. Returns the number of events added; run `decode()` afterwards.
    @discardableResult
    public func merge(from url: URL) throws -> Int {
        gate.lock(); defer { gate.unlock() } // the attached file is this call's alone, start to end
        try run("ATTACH DATABASE ? AS x", [url.path])
        defer { detach() }
        let before = try eventCount()
        try transaction {
            try exec("""
                CREATE TEMP TABLE IF NOT EXISTS syncmap (old INTEGER PRIMARY KEY, new INTEGER NOT NULL);
                DELETE FROM syncmap;
                INSERT INTO syncs (serial, started_unix, anchor_unix, anchor_ticks, utc_offset_min, cursor_before,
                                   cursor_after, new_events)
                    SELECT serial, started_unix, anchor_unix, anchor_ticks, utc_offset_min, cursor_before, cursor_after,
                           new_events FROM x.syncs xs
                    WHERE NOT EXISTS (SELECT 1 FROM syncs s WHERE s.serial = xs.serial AND s.started_unix = xs.started_unix)
                    ORDER BY xs.id;
                INSERT INTO syncmap SELECT xs.id, (SELECT MIN(s.id) FROM syncs s WHERE s.serial = xs.serial
                                                   AND s.started_unix = xs.started_unix) FROM x.syncs xs;
                INSERT OR IGNORE INTO events (serial, sync_id, tag, ring_ts, body, captured_unix)
                    SELECT e.serial, m.new, e.tag, e.ring_ts, e.body, e.captured_unix FROM x.events e
                    JOIN syncmap m ON m.old = e.sync_id ORDER BY e.id;
                INSERT OR IGNORE INTO device SELECT * FROM x.device;
                """)
            // Files from the Mac predate the phone tables.
            for table in Self.phoneTables {
                var present = false
                try run("SELECT 1 FROM x.sqlite_master WHERE type = 'table' AND name = ?", [table]) { _ in present = true }
                if present { try exec("INSERT OR IGNORE INTO \(table) SELECT * FROM x.\(table)") }
            }
        }
        return try eventCount() - before
    }

    #endif

    /// Count of stored events per tag (for the debug screen: which event types the ring sends).
    public func eventTagCounts() throws -> [(tag: UInt8, count: Int)] {
        var out: [(UInt8, Int)] = []
        try run("SELECT tag, COUNT(*) FROM events GROUP BY tag ORDER BY tag", []) {
            guard let tag = UInt8(exactly: sqlite3_column_int64($0, 0)) else { return }
            out.append((tag, Int(sqlite3_column_int64($0, 1))))
        }
        return out
    }
}

// MARK: Phone-side data (motion, Apple Health, GPS)

extension Store {
    private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) }
    private static func optDouble(_ st: OpaquePointer, _ i: Int32) -> Double? {
        sqlite3_column_type(st, i) == SQLITE_NULL ? nil : sqlite3_column_double(st, i)
    }

    public func saveMotion(_ changes: [MotionChange]) throws {
        try transaction {
            for c in changes {
                try run("INSERT OR REPLACE INTO phone_motion VALUES (?, ?, ?)", [Self.ms(c.start), c.kind.rawValue, Int64(c.confidence)])
            }
        }
    }

    /// Terminate an open riding/driving span when motion is disabled. A
    /// subsequent permission denial must not mask future days of walking.
    public func stopMotion(at now: Date = .now) throws {
        try transaction {
            try setLocal(false, for: "motionEnabled")
            try setLocal(false, for: "trackRides")
            guard try lastMotionStart() != nil else { return }
            try saveMotion([MotionChange(start: now, kind: .unknown, confidence: 0)])
        }
    }

    public func lastMotionStart() throws -> Date? {
        var t: Int64?
        try run("SELECT MAX(start_ms) FROM phone_motion", []) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { t = sqlite3_column_int64($0, 0) }
        }
        return t.map(Self.date)
    }

    /// Spans overlapping [from, to), clipped to it. Each change runs until the next; the latest
    /// one runs until `now`.
    public func motionSpans(from: Date, to: Date, now: Date = Date()) throws -> [MotionSpan] {
        var rows: [(Int64, MotionKind, Int)] = []
        try run("""
            SELECT start_ms, kind, confidence FROM phone_motion
            WHERE start_ms >= COALESCE((SELECT MAX(start_ms) FROM phone_motion WHERE start_ms <= ?), ?) AND start_ms < ?
            ORDER BY start_ms
            """, [Self.ms(from), Self.ms(from), Self.ms(to)]) { st in
            let kind = MotionKind(rawValue: String(cString: sqlite3_column_text(st, 1))) ?? .unknown
            rows.append((sqlite3_column_int64(st, 0), kind, Int(sqlite3_column_int64(st, 2))))
        }
        var next: Int64?
        try run("SELECT MIN(start_ms) FROM phone_motion WHERE start_ms >= ?", [Self.ms(to)]) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL { next = sqlite3_column_int64($0, 0) }
        }
        let last = min(next ?? Self.ms(now), Self.ms(to))
        return rows.enumerated().compactMap { i, r in
            let end = i + 1 < rows.count ? rows[i + 1].0 : last
            let a = max(r.0, Self.ms(from)), b = min(end, Self.ms(to))
            return b > a ? MotionSpan(start: Self.date(a), end: Self.date(b), kind: r.1, confidence: r.2) : nil
        }
    }

    public func saveHealth(_ samples: [HealthSample]) throws {
        try transaction {
            for s in samples {
                try run("INSERT OR REPLACE INTO health_samples VALUES (?, ?, ?, ?, ?, ?)",
                        [s.uuid, s.source, s.kind, Self.ms(s.start), Self.ms(s.end), s.value])
            }
        }
    }

    /// Forget samples (and workouts) deleted from Health.
    public func deleteHealth(uuids: [String]) throws {
        try transaction {
            for u in uuids {
                try run("DELETE FROM health_samples WHERE uuid = ?", [u])
                try run("DELETE FROM workouts WHERE uuid = ?", [u])
            }
        }
    }

    /// Samples of a kind (from one source, or all) that overlap [from, to), oldest first.
    public func healthSamples(_ kind: String, source: String? = nil, from: Date, to: Date) throws -> [HealthSample] {
        var out: [HealthSample] = []
        try run("""
            SELECT uuid, source, start_ms, end_ms, value FROM health_samples
            WHERE kind = ? AND (? IS NULL OR source = ?) AND start_ms < ? AND end_ms >= ? ORDER BY start_ms
            """, [kind, source, source, Self.ms(to), Self.ms(from)]) { st in
            out.append(HealthSample(uuid: String(cString: sqlite3_column_text(st, 0)), source: String(cString: sqlite3_column_text(st, 1)),
                                    kind: kind, start: Self.date(sqlite3_column_int64(st, 2)), end: Self.date(sqlite3_column_int64(st, 3)),
                                    value: sqlite3_column_double(st, 4)))
        }
        return out
    }

    public func saveWorkouts(_ workouts: [Workout]) throws {
        try transaction {
            for w in workouts {
                try run("INSERT OR REPLACE INTO workouts VALUES (?, ?, ?, ?, ?, ?, ?)",
                        [w.uuid, w.source, w.activity, Self.ms(w.start), Self.ms(w.end), w.kcal, w.distanceM])
            }
        }
    }

    /// Workouts that overlap [from, to), oldest first.
    public func workouts(from: Date, to: Date) throws -> [Workout] {
        var out: [Workout] = []
        try run("SELECT uuid, source, activity, start_ms, end_ms, kcal, distance_m FROM workouts WHERE start_ms < ? AND end_ms > ? ORDER BY start_ms",
                [Self.ms(to), Self.ms(from)]) { st in
            out.append(Workout(uuid: String(cString: sqlite3_column_text(st, 0)), source: String(cString: sqlite3_column_text(st, 1)),
                               activity: String(cString: sqlite3_column_text(st, 2)), start: Self.date(sqlite3_column_int64(st, 3)),
                               end: Self.date(sqlite3_column_int64(st, 4)), kcal: Self.optDouble(st, 5), distanceM: Self.optDouble(st, 6)))
        }
        return out
    }

    public func saveRoute(_ points: [RoutePoint]) throws {
        try transaction {
            for p in points {
                try run("INSERT OR IGNORE INTO route VALUES (?, ?, ?, ?, ?)", [Self.ms(p.t), p.lat, p.lon, p.speed, p.accuracy])
            }
        }
    }

    public func route(from: Date, to: Date) throws -> [RoutePoint] {
        var out: [RoutePoint] = []
        try run("SELECT t_ms, lat, lon, speed, accuracy FROM route WHERE t_ms >= ? AND t_ms < ? ORDER BY t_ms",
                [Self.ms(from), Self.ms(to)]) { st in
            out.append(RoutePoint(t: Self.date(sqlite3_column_int64(st, 0)), lat: sqlite3_column_double(st, 1),
                                  lon: sqlite3_column_double(st, 2), speed: Self.optDouble(st, 3), accuracy: Self.optDouble(st, 4)))
        }
        return out
    }
}
