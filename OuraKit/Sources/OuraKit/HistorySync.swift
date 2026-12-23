// Fetches the ring's stored history and saves it.
// The order of commands and the rules for flushing and stopping follow open_oura (`setup_app_stream` and
// `drain_events` in client.rs, sync-orchestration.md) for a Ring 4, using the legacy fetch only.
import Foundation

/// The part of a connection a sync uses (`FrameLink`; a scripted one in tests).
protocol RequestLink: AnyObject {
    func request(_ bytes: [UInt8], _ label: String, secret: Bool, quiet: Double, terminal: (Packet) -> Bool) throws -> [Packet]
}
extension RequestLink {
    func request(_ bytes: [UInt8], _ label: String, quiet: Double = 1.5, _ terminal: (Packet) -> Bool) throws -> [Packet] {
        try request(bytes, label, secret: false, quiet: quiet, terminal: terminal)
    }
}
extension FrameLink: RequestLink {}

/// The part of the store a sync uses (`Store`; one in memory in tests).
protocol HistoryStore: AnyObject {
    func saveDevice(serial: String, hardware: String, firmware: String) throws
    func cursor(serial: String) throws -> UInt32
    func beginSync(serial: String, cursor: UInt32, anchorUnix: Int64, anchorTicks: UInt32, utcOffsetMin: Int) throws -> Int64
    func endSync(id: Int64, cursor: UInt32, newEvents: Int) throws
    /// Saves the events and the cursor together; returns how many were new.
    func insert(_ events: [RingEvent], serial: String, syncID: Int64, next: UInt32) throws -> Int
    func decodeNew() throws
}
extension Store: HistoryStore {
    func decodeNew() throws { try decode() }
}

final class HistorySync {
    /// A batch smaller than this, with nothing left behind it, is only what the ring wrote meanwhile.
    private static let tailSize = 32
    /// How many such batches to take before calling it done: a ring can keep writing a few events per pass.
    private static let maxTails = 3

    private let link: RequestLink
    private let log: (String) -> Void
    private let ensureFeatures: () throws -> Void

    // Replaced in tests.
    var now: () -> Date = { Date() }
    var timeZone: () -> TimeZone = { .current }

    init(link: RequestLink, log: @escaping (String) -> Void, ensureFeatures: @escaping () throws -> Void) {
        self.link = link
        self.log = log
        self.ensureFeatures = ensureFeatures
    }

    /// What has been saved so far. Kept outside the fetching code so it survives an error there.
    private struct Progress {
        var syncID: Int64?
        var cursor: UInt32 = 0
        /// The ring's clock at the start: no event can be later than this.
        var ringTime: UInt32 = 0
        var fetched = 0
        var added = 0
    }

    /// Runs one sync over a connected, authenticated link. Everything saved before an error stays saved, and the
    /// next sync goes on from there.
    func run(store: HistoryStore, id: RingIdentity, started: Date, deadline: Date,
                    duringMeasurement: Bool) throws -> SyncResult {
        try store.saveDevice(serial: id.serial, hardware: readHardware(), firmware: id.firmware)
        let battery = readBattery()

        var progress = Progress()
        var failure: Error?
        if !duringMeasurement { setStream(Req.streamFast, "stream on") }
        do {
            try begin(store, id, &progress)
            if !duringMeasurement { try ensureFeatures() }
            try drain(store, id, deadline, &progress)
        } catch {
            failure = error
        }
        // Before the work on the phone below, so the fast link lasts no longer than it is used. Also when
        // turning it on seemed to fail: the ring may have obeyed and only its answer been lost.
        if !duringMeasurement { setStream(Req.streamNormal, "stream off") }

        let worthDecoding = failure == nil || progress.fetched > 0
        // The first error is the one worth reporting; a later one is only logged.
        func attempt(_ what: String, _ work: () throws -> Void) {
            do { try work() } catch {
                if failure == nil { failure = error } else { log("\(what) failed too: \(error)") }
            }
        }
        if let syncID = progress.syncID {
            attempt("Closing the sync") {
                try store.endSync(id: syncID, cursor: progress.cursor, newEvents: progress.added)
            }
        }
        if worthDecoding { attempt("Decoding") { try store.decodeNew() } }

        let seconds = now().timeIntervalSince(started)
        log("Sync \(failure == nil ? "done" : "stopped by an error"): \(progress.fetched) events fetched, "
            + "\(progress.added) new, \(String(format: "%.1f", seconds)) s")
        if let failure { throw failure }
        return SyncResult(fetched: progress.fetched, added: progress.added, battery: battery, seconds: seconds)
    }

    // MARK: - Before the history

    private func answer(to request: [UInt8], _ label: String, tag: UInt8) throws -> Packet? {
        try link.request(request, label) { $0.tag == tag }.first { $0.tag == tag }
    }

    /// The answer is a status byte and then ASCII padded with NULs (Ring 3 cheat sheet). A name that cannot be
    /// read is no reason to leave the history on the ring; a link that does not answer is.
    private func readHardware() throws -> String {
        let payload = try answer(to: Req.hardware, "hardware", tag: 0x19)?.payload ?? []
        let text = payload.dropFirst().prefix { (0x20..<0x7f).contains($0) }
        if text.isEmpty { log("The ring gave no readable hardware id") }
        return String(decoding: text, as: UTF8.self)
    }

    private func readBattery() -> Int? {
        do {
            if let percent = try answer(to: Req.battery, "battery", tag: 0x0d)?.payload.first, percent <= 100 {
                return Int(percent)
            }
            log("The ring gave no usable battery level")
        } catch {
            log("Battery not read: \(error)")
        }
        return nil
    }

    /// Only speed (and battery) depends on the stream mode, so a failure is logged and no more.
    private func setStream(_ request: [UInt8], _ label: String) {
        do { _ = try answer(to: request, label, tag: 0x17) } catch { log("Setting \(label) failed: \(error)") }
    }

    /// Sets the ring's clock, and opens the sync with the two clocks' reading of that moment.
    private func begin(_ store: HistoryStore, _ id: RingIdentity, _ progress: inout Progress) throws {
        let moment = now()
        let unix = Int64(moment.timeIntervalSince1970.rounded(.down))
        let offset = timeZone().secondsFromGMT(for: moment)
        let halfHours = Int8(clamping: Int((Double(offset) / 1800).rounded(.down)))
        let reply = try answer(to: Req.setClock(unixSeconds: unix, zoneHalfHours: halfHours), "clock", tag: 0x13)
        // Our ring: the first four bytes of the answer are its own time.
        guard let reply, reply.payload.count >= 4 else {
            throw OuraError("the ring did not answer the clock with its own time")
        }
        let ringTime = le32(reply.payload, 0)

        var cursor = try store.cursor(serial: id.serial)
        if cursor > ringTime {
            log("The ring has restarted (its time is \(ringTime), we had read up to \(cursor)); reading from the start")
            cursor = 0
        }
        progress.cursor = cursor
        progress.ringTime = ringTime
        progress.syncID = try store.beginSync(serial: id.serial, cursor: cursor, anchorUnix: unix,
                                              anchorTicks: ringTime, utcOffsetMin: offset / 60)
    }

    // MARK: - The history

    private func drain(_ store: HistoryStore, _ id: RingIdentity, _ deadline: Date, _ progress: inout Progress) throws {
        guard let syncID = progress.syncID else { return }
        // Once at the start, and again whenever the ring says it has nothing left: that is where the events
        // still in its memory belong. Batches in between need none.
        var needsFlush = true
        var tails = 0
        while true {
            guard now() < deadline else {
                log("Out of time; the next sync goes on from here")
                return
            }
            if needsFlush { flush() }

            let start = progress.cursor
            let packets = try link.request(Req.fetchHistory(from: start), "history", quiet: 6) { $0.tag == 0x11 }
            let batch = try decodeBatch(packets)
            let (events, next, rejected, replayed) = validate(batch, start: start, ringTime: progress.ringTime)
            if rejected > 0 { log("Dropped \(rejected) events with impossible times") }
            if !events.isEmpty {
                progress.added += try store.insert(events, serial: id.serial, syncID: syncID, next: next)
                progress.fetched += events.count
                progress.cursor = next
            }

            let ringIsEmpty = batch.bytesLeft == 0
            guard next > start else {
                if ringIsEmpty { return }
                throw OuraError("the ring has \(batch.bytesLeft) bytes of history left but sent no new events "
                    + "(\(rejected) impossible, \(replayed) already read)")
            }
            // Zero bytes left is not proof: some rings say so and still have more. Go on until a batch brings
            // nothing new, or only a trickle several times in a row.
            tails = ringIsEmpty && events.count < Self.tailSize ? tails + 1 : 0
            if tails == Self.maxTails { return }
            needsFlush = ringIsEmpty
        }
    }

    /// open_oura carries on when the ring stays silent here. Without a flush only the newest events are missing,
    /// and they come with the next sync. If the link is gone, the fetch that follows reports it.
    private func flush() {
        do { _ = try answer(to: Req.flush, "flush", tag: 0x29) } catch { log("Flush failed: \(error)") }
    }
}
