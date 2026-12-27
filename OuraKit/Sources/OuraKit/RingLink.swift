// BLE link and ring operations. CoreBluetooth runs on its own queue; callers block a worker
// thread on a condition (never the main thread). Same design as the Mac tool, made reusable:
// one RingLink lives for the app's lifetime (required for iOS state restoration) and can connect,
// sync and disconnect many times. The auth key is never logged; only its fingerprint.
//
// Background syncing: between syncs the app leaves an armed connection request with the system
// (`arm`): a connect that starts after a delay and then waits, without timing out, for the ring to
// be in range. iOS completes it with the app suspended, or relaunches the app for it, and
// `onRingConnected` starts a sync. The delay keeps the ring, which advertises again seconds after
// each disconnect, from being reconnected in a loop.
//
// Some iOS builds refuse delayed connect requests immediately with
// "One or more parameters were invalid", so each request is tried once and a
// request is now tried once. A refused delay is remembered (`delayRefused`) and requests are then
// left without one; the app does the waiting instead, by holding the link between syncs
// (`RingModel.ringNearby`).
//
// Handing over between requests: a sync the app asks for first withdraws any request still
// pending (an armed one, or the last sync's link still going down) and waits until iOS reports
// the ring disconnected. Callbacks that arrive late for a withdrawn request are recognised by the
// ring's state at that moment and ignored, so they can't fail the next connection.
import CoreBluetooth
import Foundation

/// A selected peripheral is a constraint, including when the system cannot
/// retrieve it after a restore. Unbound discovery belongs to the Mac CLI only.
struct RingSelection {
    let id: UUID?

    func accepts(_ candidate: UUID) -> Bool { id == nil || candidate == id }

    func pick(_ signals: [UUID: Int]) -> UUID? {
        if let id { return signals[id] == nil ? nil : id }
        return signals.max { $0.value < $1.value }?.key
    }
}

public final class RingLink: FrameLink, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let q = DispatchQueue(label: "ble")
    private var central: CBCentralManager!
    private var state: CBManagerState = .unknown
    private var candidates: [UUID: (CBPeripheral, Int)] = [:]
    private var selection: RingSelection
    private var restored: [CBPeripheral] = []
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var notifying = false
    /// A `connect` call is running (so a completed connection is its own, not a background wake).
    private var connecting = false
    /// This `connect` has asked iOS for its own connection (callbacks before that are for an old request).
    private var ownConnectIssued = false
    private var wakeHandler: (() -> Void)?
    private var missedWake = false
    /// The armed request, kept so it can be left again after Bluetooth was off (which drops it).
    private var armed: (id: UUID, delay: Double)?
    /// When the armed request was handed to iOS and whether it carried a delay. nil once it has
    /// connected or failed, so a failure can never leave it a second time.
    private var left: (at: Date, delayed: Bool)?
    private var refused = false
    private var recentLeaves: [Date] = []
    /// Called (on a private queue) the first time iOS refuses a delayed request.
    public var onDelayRefused: ((String) -> Void)?
    /// Events for the connection record. Called on any queue.
    private let note: (ConnectionNote.Event, Int?) -> Void
    /// This connection attempt already noted a ring that isn't the selected one.
    private var notedOther = false
    /// Listening for anything, not only for the ring's service.
    private var wide = false

    /// `restoreID` turns on iOS state restoration (the system relaunches the app for BLE events).
    public init(restoreID: String? = nil, selectedID: UUID? = nil, log: @escaping (String) -> Void,
                note: @escaping (ConnectionNote.Event, Int?) -> Void = { _, _ in }) {
        selection = RingSelection(id: selectedID)
        self.note = note
        super.init(log: log)
        var opts: [String: Any] = [:]
        #if os(iOS)
        if let restoreID { opts[CBCentralManagerOptionRestoreIdentifierKey] = restoreID }
        #endif
        central = CBCentralManager(delegate: self, queue: q, options: opts)
    }

    public var bluetoothState: CBManagerState { q.sync { state } }
    /// iOS won't take a delayed request here; requests are left without a delay. The app
    /// remembers it between launches and sets it again at start.
    public override var delayRefused: Bool {
        get { q.sync { refused } }
        set { q.sync { refused = newValue } }
    }
    public override var peripheralID: UUID? { q.sync { peripheral?.identifier } }
    /// For the connection report: the link as iOS sees it now, and since when a request has been waiting.
    public var linkNow: String {
        q.sync {
            guard central != nil else { return "Bluetooth not started" }
            let waiting = left.map { ", request left \(Int(Date().timeIntervalSince($0.at) / 60)) min ago" } ?? ""
            return (peripheral.map { Self.name($0.state) } ?? "not tried yet") + waiting
        }
    }

    private static func needsPairing(_ e: Error) -> Bool {
        guard let att = e as? CBATTError else { return false }
        return [.insufficientAuthentication, .insufficientEncryption, .insufficientEncryptionKeySize].contains(att.code)
    }

    static func name(_ s: CBPeripheralState) -> String {
        switch s {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnecting: return "disconnecting"
        @unknown default: return "state \(s.rawValue)"
        }
    }

    /// Connect and subscribe. Tries, in order: a peripheral handed back by state restoration,
    /// the remembered ring (`knownID`), a ring the system already holds a connection to, then a
    /// scan by service ID (the only kind of scan iOS allows in the background).
    public override func connect(knownID: UUID? = nil, scanSeconds: Double = 60) throws {
        #if os(iOS)
        guard knownID != nil else { throw OuraError("Choose your ring in the setup sheet first.") }
        #endif
        let requested = RingSelection(id: knownID)
        // The link the last run closed may still be going down; settle() waits for it.
        let closing: UUID? = q.sync { expectingDisconnect ? peripheral?.identifier : nil }
        signal {
            connected = false; linkLost = false; notifying = false; lastError = nil
            writeChar = nil; notifyChar = nil; candidates = [:]; expectingDisconnect = false
        }
        // The armed request is used up: the next one is left after this run (see `arm`).
        // One that is already listening is kept and taken over, not started afresh.
        var listening = false
        let ready: Bool = q.sync {
            guard central != nil else { return false }
            listening = left.map { !$0.delayed } ?? false
            selection = requested
            connecting = true; ownConnectIssued = false; armed = nil; left = nil; notedOther = false
            return true
        }
        guard ready else { throw OuraError("connection cancelled") }
        defer { q.sync { connecting = false } }
        try wait(10, "Bluetooth to power on") { state == .poweredOn || state == .unauthorized || state == .unsupported }
        guard bluetoothState == .poweredOn else {
            throw OuraError(bluetoothState == .unauthorized ? "Bluetooth permission is off for this app" : "Bluetooth is unavailable here")
        }
        var target: CBPeripheral? = q.sync {
            guard let central else { return nil }
            // A link iOS handed back counts only if it is the ring asked for: one from before the
            // ring was reset or set up again has another id and never connects.
            let back = restored.first { requested.accepts($0.identifier) }
            for p in restored where !requested.accepts(p.identifier) { central.cancelPeripheralConnection(p) }
            restored.removeAll()
            if let back { return back }
            if let knownID, let p = central.retrievePeripherals(withIdentifiers: [knownID]).first { return p }
            return central.retrieveConnectedPeripherals(withServices: [UUIDs.service]).first { requested.accepts($0.identifier) }
        }
        if target == nil {
            log("Scanning for an Oura ring...")
            let started: Bool = q.sync {
                guard let central else { return false }
                central.scanForPeripherals(withServices: [UUIDs.service], options: nil)
                return true
            }
            guard started else { throw OuraError("connection cancelled") }
            defer { q.sync { central?.stopScan() } }
            try wait(scanSeconds, "your ring to advertise") { candidates.keys.contains(where: requested.accepts) }
            if knownID == nil { Thread.sleep(forTimeInterval: 2) }
            target = q.sync {
                requested.pick(candidates.mapValues { $0.1 }).flatMap { candidates[$0]?.0 }
            }
        }
        guard let p = target, requested.accepts(p.identifier) else { throw OuraError("no ring found") }
        settle(p, closing: closing == p.identifier, listening: listening)
        let asked = Date()
        log("Connecting to the selected ring…")
        // A restored or system-held peripheral may already be connected, and then didConnect may
        // never fire again; mark it connected instead of waiting for a callback.
        let issued: Bool = q.sync {
            guard let central else { return false }
            peripheral = p; p.delegate = self; ownConnectIssued = true
            if p.state == .connected { signal { connected = true } }
            else if !(listening && p.state == .connecting) { central.connect(p, options: nil) }
            return true
        }
        guard issued else { throw OuraError("connection cancelled") }
        // A pending connect to a known ring waits until it is in range; cap it so a sync can fail cleanly.
        // `scanSeconds` is long only when someone is looking at the app (a background wake has no time to spare).
        do { try waitForConnection(listening: scanSeconds >= 60) } catch {
            let late = Self.timedOut(error)
            q.sync {
                // Out of time, but not out of luck: on our ring 39 of 67 waits at night took longer than
                // this, some of them many minutes. Leave the request with iOS; whoever asks next takes it
                // over, and if the ring answers first, `onRingConnected` says so.
                if late, central != nil, p.state == .connecting || p.state == .connected {
                    connecting = false
                    armed = (p.identifier, 0)
                    left = (Date(), false)
                    note(.requestLeft, 0)
                } else {
                    central?.cancelPeripheralConnection(p)
                }
            }
            throw error
        }
        note(.connected, Int(Date().timeIntervalSince(asked).rounded()))
        try prepare {
            let discovered: Bool = q.sync {
                guard central != nil else { return false }
                p.discoverServices([UUIDs.service])
                return true
            }
            guard discovered else { throw OuraError("connection cancelled") }
            try wait(30, "service discovery") { writeChar != nil && notifyChar != nil }
            // The ring requires an encrypted link, so subscribing triggers the system pairing prompt.
            for attempt in 1...3 {
                let subscribed: Bool = q.sync {
                    guard central != nil, let notifyChar else { return false }
                    // On a link kept open since the last sync they are on already, and iOS may not say so again.
                    if notifyChar.isNotifying { signal { notifying = true } }
                    p.setNotifyValue(true, for: notifyChar)
                    return true
                }
                guard subscribed else { throw OuraError("connection cancelled") }
                do { try wait(90, "notifications to turn on") { notifying }; break }
                catch where RingLink.needsPairing(error) && attempt < 3 {
                    log("Link not encrypted yet; retrying in 5 s")
                    Thread.sleep(forTimeInterval: 5)
                }
            }
        }
        log("Connected.")
    }

    /// Wait for the connection just asked for. `listening`: when it takes longer than usual, also scan. That
    /// tells a ring that is silent from one that is there and won't connect, and makes iOS listen harder.
    private func waitForConnection(listening: Bool) throws {
        let limit = 30.0, alone = 5.0, open = 8.0
        do {
            try wait(listening ? alone : limit, "the connection") { connected }
        } catch where Self.timedOut(error) {
            guard listening else { note(.noConnection, nil); throw error }
            q.sync { central?.scanForPeripherals(withServices: [UUIDs.service], options: nil) }
            defer { q.sync { wide = false; central?.stopScan() } }
            do {
                do { try wait(limit - alone - open, "the connection") { connected } } catch where Self.timedOut(error) {
                    // Last seconds: anything at all, in case the ring is there but leaves its service out.
                    q.sync {
                        wide = true
                        central?.stopScan()
                        central?.scanForPeripherals(withServices: nil, options: nil)
                    }
                    try wait(open, "the connection") { connected }
                }
            } catch where Self.timedOut(error) {
                cond.lock(); let heard = !candidates.isEmpty; cond.unlock()
                note(heard ? .heardButNoConnection : .notHeard, nil)
                throw error
            }
        }
    }

    private static func timedOut(_ error: Error) -> Bool { (error as? OuraError)?.description.hasPrefix("timed out") == true }

    /// Before connecting: withdraw a request still pending on the ring (an armed one, unless it is
    /// already `listening`) and let a
    /// link this app is closing finish going down, then wait (3 s at most) until iOS reports it
    /// disconnected. A link someone else holds (restored at launch, or the system's) is used as is.
    private func settle(_ p: CBPeripheral, closing: Bool, listening: Bool) {
        let before: CBPeripheralState = q.sync { p.state }
        if listening && before == .connecting { return }
        if before == .disconnected || (before == .connected && !closing) { return }
        q.sync { if p.state == .connecting { central?.cancelPeripheralConnection(p) } }
        let end = Date().addingTimeInterval(3)
        while Date() < end, q.sync(execute: { p.state }) != .disconnected { Thread.sleep(forTimeInterval: 0.1) }
        let after: CBPeripheralState = q.sync { p.state }
        signal { lastError = nil; linkLost = false; connected = false }
        log("The ring was \(Self.name(before)) from an earlier request; now \(Self.name(after)).")
    }

    override func transmit(_ bytes: [UInt8]) throws {
        for attempt in 1...2 {
            // An error still here belongs to an earlier step (a write that already timed out, say):
            // it must not fail this one.
            signal { writeDone = false; lastError = nil }
            // Without a link (the ring dropped it, or Bluetooth was shut down for the setup sheet)
            // this fails like any lost link instead of stopping the app.
            let sent: Bool = q.sync {
                guard let p = peripheral, let w = writeChar else { return false }
                p.writeValue(Data(bytes), for: w, type: .withResponse)
                return true
            }
            guard sent else { throw OuraError("the ring isn't connected") }
            do { try wait(30, "the write to finish") { writeDone }; return }
            catch where RingLink.needsPairing(error) && attempt < 2 { Thread.sleep(forTimeInterval: 5) }
        }
    }

    public override func disconnect() {
        q.sync {
            expectingDisconnect = true
            if let p = peripheral {
                if p.state == .connected { note(.closedByApp, nil) }
                central?.cancelPeripheralConnection(p)
            }
        }
    }

    /// Without a delay (0) iOS connects as soon as it can, and the link then stays up.
    public override func arm(knownID: UUID, after delay: Double) {
        // If the last disconnect hasn't finished yet, didDisconnect leaves the request when it does.
        q.sync {
            guard central != nil else { return }
            selection = RingSelection(id: knownID)
            armed = (knownID, delay)
            leaveRequest()
        }
    }

    /// On q. Leaves the armed request once the ring is disconnected; does nothing while one waits.
    /// `afterFailure`: called from the failure handler, which may only fall back from a refused
    /// delayed request to a plain one, once.
    private func leaveRequest(afterFailure: Bool = false) {
        guard let armed, let central, state == .poweredOn, !connecting,
              let p = central.retrievePeripherals(withIdentifiers: [armed.id]).first else { return }
        guard p.state == .disconnected else {
            if p.state == .connected { log("The ring is connected; the next request is left when it disconnects.") }
            return
        }
        if afterFailure { guard refused, left == nil else { return } }
        // Whatever else goes wrong, requests can't pile up: more than 10 in a minute stops them
        // until the app arms again (after its next sync, or when it next leaves the screen).
        let now = Date()
        recentLeaves = recentLeaves.filter { now.timeIntervalSince($0) < 60 } + [now]
        if recentLeaves.count > 10 {
            self.armed = nil; left = nil
            note(.tooManyRequests, nil)
            log("Reconnect requests came too fast (\(recentLeaves.count) in a minute); stopped until the next sync.")
            return
        }
        peripheral = p; p.delegate = self
        if refused || armed.delay <= 0 {
            left = (Date(), false)
            note(.requestLeft, 0)
            central.connect(p, options: nil)
            log("Left a reconnect request (no delay; iOS completes it when the ring is in range).")
        } else {
            left = (Date(), true)
            note(.requestLeft, Int((armed.delay / 60).rounded()))
            // A whole number of seconds: the refusal was seen with a floating-point value.
            central.connect(p, options: [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: Int(armed.delay))])
            log("Left a reconnect request for \(Int(armed.delay / 60)) min from now.")
        }
    }

    public override func disarm(keepingWait: Bool = false) {
        q.sync {
            if keepingWait, let left, !left.delayed { return }
            armed = nil; left = nil
            guard let central, let p = peripheral, p.state == .connecting, !connecting else { return }
            central.cancelPeripheralConnection(p)
            log("Withdrew the reconnect request.")
        }
    }

    /// Let the ring go and stop using Bluetooth for good: before AccessorySetupKit takes over the
    /// ring (no Bluetooth central may exist while its sheet shows). The link is unusable afterwards.
    public func shutdown() {
        signal { cancelled = true; connected = false; linkLost = true }
        q.sync {
            armed = nil; left = nil
            wakeHandler = nil
            guard let c = central else { return }
            if c.isScanning { c.stopScan() }
            for p in ([peripheral].compactMap { $0 } + restored) where p.state != .disconnected {
                c.cancelPeripheralConnection(p)
            }
            c.delegate = nil
            peripheral = nil; restored = []; candidates = [:]; writeChar = nil; notifyChar = nil
            central = nil
        }
    }

    public override func onRingConnected(_ handler: @escaping () -> Void) {
        let fire: Bool = q.sync { wakeHandler = handler; defer { missedWake = false }; return missedWake }
        if fire { q.async(execute: handler) }
    }

    /// A connection nobody is waiting for: an armed request completed, or a restored one.
    private func woke() {
        guard !connecting else { return }
        if let wakeHandler { wakeHandler() } else { missedWake = true }
    }

    // Delegate callbacks (on q)
    public func centralManagerDidUpdateState(_ c: CBCentralManager) {
        signal { state = c.state }
        note(c.state == .poweredOn ? .bluetoothOn : .bluetoothOff, nil)
        log("Bluetooth is \(["unknown", "resetting", "unsupported", "unauthorized", "off", "on"][min(Int(c.state.rawValue), 5)]).")
        guard c.state == .poweredOn else { return }
        // Relaunched for a ring that is already connected: didConnect may not come again.
        if restored.contains(where: { $0.state == .connected }) { woke() }
        // Bluetooth was off, which drops an armed request: leave it again.
        leaveRequest()
    }
    #if os(iOS)
    public func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let selected = ps.filter { selection.accepts($0.identifier) }
        for p in ps where !selection.accepts(p.identifier) { c.cancelPeripheralConnection(p) }
        for p in selected { p.delegate = self }
        signal { restored = selected }
        log("iOS handed back \(ps.count) ring link(s): \(ps.map { Self.name($0.state) }.joined(separator: ", ")).")
    }
    #endif
    public func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard c.isScanning else { return }
        guard selection.accepts(p.identifier) else {
            // Listening for anything also hears the neighbors' gadgets: there, only Oura's company number counts.
            let maker = (ad[CBAdvertisementDataManufacturerDataKey] as? Data)?.prefix(2)
            if !notedOther, !wide || maker == Data([0xb2, 0x02]) { notedOther = true; note(.otherRingHeard, nil) }
            return
        }
        if candidates[p.identifier] == nil { note(wide ? .heardWithoutService : .ringHeard, rssi.intValue) }
        signal { candidates[p.identifier] = (p, rssi.intValue) }
    }
    public func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard selection.accepts(p.identifier) else { c.cancelPeripheralConnection(p); return }
        if connecting && (!ownConnectIssued || p !== peripheral) { return }
        signal { connected = true }
        if !connecting {
            left = nil
            note(.connectedOnItsOwn, nil)
            log("The ring connected on its own (reconnect request or restored link).")
            // Hand it to the next connect() through the restored list, as with a relaunch.
            signal { if !restored.contains(where: { $0 === p }) { restored.insert(p, at: 0) } }
            woke()
        }
    }
    public func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier) else { return }
        let ns = error as NSError?
        let why = ns.map { "\($0.localizedDescription) [\($0.domain) \($0.code)]" } ?? "unknown"
        // Ours only if this run asked for a connection and nothing newer is pending on the ring.
        if connecting && ownConnectIssued && p.state == .disconnected {
            note(.connectFailed, ConnectionNote.code(error))
            signal { lastError = OuraError("connect failed: \(why)") }
            return
        }
        guard let was = left else {
            log("An earlier connection request ended (\(why)); ignored.")
            return
        }
        // The armed request failed. It is never simply left again: that spun without end when iOS
        // refused it outright. A delayed request refused within seconds means iOS won't take the
        // delay; fall back to one without, once. Anything else waits for the next `arm`.
        left = nil
        note(.requestFailed, ConnectionNote.code(error))
        let quick = Date().timeIntervalSince(was.at) < 5
        if was.delayed && quick && !refused {
            refused = true
            note(.delayRefused, nil)
            log("iOS refused the delayed reconnect request (\(why)). Leaving requests without a delay from now on.")
            onDelayRefused?(why)
            leaveRequest(afterFailure: true)
        } else if Date().timeIntervalSince(was.at) > 30 {
            // It had been waiting properly and then broke (an encryption timeout, say): wait again.
            log("The reconnect request failed (\(why)); leaving another.")
            leaveRequest()
        } else {
            log("The reconnect request failed (\(why)); the next one is left after the next sync.")
        }
    }
    public func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard selection.accepts(p.identifier), p === peripheral || restored.contains(where: { $0 === p }) else { return }
        // A late report for a withdrawn request, while this run's own link is already up: ignore.
        if connecting && p.state == .connected {
            log("A disconnect for an earlier request arrived late; ignored.")
            return
        }
        let unexpected = !expectingDisconnect
        // Only a link that was up can be lost; a withdrawn armed request also lands here.
        var wasUp = false
        signal { wasUp = connected; if connected { linkLost = true }; connected = false; restored.removeAll { $0 === p } }
        if unexpected && wasUp {
            note(.dropped, ConnectionNote.code(error))
            log("The ring disconnected\(error.map { ": \($0.localizedDescription)" } ?? "").")
        }
        signal { expectingDisconnect = false }
        // `arm` came before the disconnect finished, or a held link dropped: leave the request now.
        left = nil
        leaveRequest()
    }
    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier) else { return }
        if let error { signal { lastError = error }; return }
        guard let s = p.services?.first(where: { $0.uuid == UUIDs.service }) else {
            signal { lastError = OuraError("ring has no Oura service") }; return
        }
        p.discoverCharacteristics([UUIDs.write, UUIDs.notify], for: s)
    }
    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier) else { return }
        signal {
            if let error { lastError = error; return }
            writeChar = s.characteristics?.first { $0.uuid == UUIDs.write }
            notifyChar = s.characteristics?.first { $0.uuid == UUIDs.notify }
            if writeChar == nil || notifyChar == nil { lastError = OuraError("Oura characteristics missing") }
        }
    }
    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier), ch === notifyChar else { return }
        signal { if let error { lastError = error } else { notifying = ch.isNotifying } }
    }
    public func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier), ch === writeChar else { return }
        signal { if let error { lastError = error } else { writeDone = true } }
    }
    public func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral, selection.accepts(p.identifier), ch === notifyChar else { return }
        guard error == nil, ch.uuid == UUIDs.notify, let v = ch.value else { return }
        signal { frames.append([UInt8](v)) }
    }
}

// MARK: - Ring operations

public struct RingIdentity: Equatable {
    public let serial: String
    public let firmware: String
}

public struct SyncResult {
    public let fetched: Int
    public let added: Int
    public let battery: Int?
    public let seconds: Double
}

/// Operations on an open, subscribed link. All block the calling (worker) thread.
public struct Ring {
    public let link: FrameLink
    let log: (String) -> Void

    public init(link: FrameLink, log: @escaping (String) -> Void) { self.link = link; self.log = log }

    public func identity() throws -> RingIdentity {
        let fw = try link.request(Req.firmware, "firmware") { $0.tag == 0x09 }
        var firmware = ""
        if let p = fw.first(where: { $0.tag == 0x09 }), p.payload.count >= 18 {
            firmware = p.payload[3..<6].map(String.init).joined(separator: ".")
        }
        let sr = try link.request(Req.serial, "serial") { $0.tag == 0x19 }
        guard let p = sr.first(where: { $0.tag == 0x19 }), p.payload.first == 0,
              let s = String(bytes: p.payload.dropFirst(), encoding: .ascii)?
                  .trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces)), !s.isEmpty
        else { throw OuraError("could not read the ring's serial number") }
        return RingIdentity(serial: s, firmware: firmware)
    }

    public func authenticate(key: [UInt8]) throws {
        guard key.count == 16 else { throw OuraError("the ring key is not 16 bytes") }
        let r1 = try link.request(Req.authNonce, "auth nonce") { $0.ext == 0x2c }
        guard let p = r1.first(where: { $0.ext == 0x2c }), p.payload.count > 1 else { throw OuraError("no auth nonce from ring") }
        let enc = encryptNonce(key: key, nonce: Array(p.payload.dropFirst()))
        let r2 = try link.request(Req.authenticate(enc), "authenticate", secret: true) { $0.ext == 0x2e }
        guard let st = r2.first(where: { $0.ext == 0x2e })?.payload.dropFirst().first else { throw OuraError("no auth reply") }
        let meaning = [0: "success", 1: "wrong key", 2: "ring is factory reset (no key yet)", 3: "ring belongs to another setup"]
        guard st == 0 else { throw OuraError("auth refused: \(meaning[Int(st)] ?? "code \(st)")") }
        log("Authenticated.")
    }

    public func battery() throws -> Int {
        let r = try link.request(Req.battery, "battery") { $0.tag == 0x0d }
        guard let p = r.first(where: { $0.tag == 0x0d }), p.payload.count >= 1 else { throw OuraError("no battery reply") }
        return Int(p.payload[0])
    }

    /// Install `key` on a factory-reset ring (pairing), then authenticate with it.
    public func installKey(_ key: [UInt8]) throws {
        guard key.count == 16 else { throw OuraError("the ring key is not 16 bytes") }
        log("Saving the new pairing on the ring…")
        let r = try link.request(Req.setAuthKey(key), "install key", secret: true) { $0.tag == 0x25 }
        guard let status = r.first(where: { $0.tag == 0x25 })?.payload.first else { throw OuraError("no reply to install key") }
        guard status == 0 else { throw OuraError("ring refused the key (status \(status)). Is it factory reset?") }
        try authenticate(key: key)
    }

    /// Set up the features used in the iPhone app. Never switch on the raw
    /// optical clip sampler on a tester’s ring. Leave its existing state and
    /// any events already recorded by the ring alone.
    /// Also puts back a feature that an interrupted measurement left in live mode (3) or requested
    /// mode (2): only our measurements set those, and a requested SpO2 reading never ends by itself
    /// (2026-10-21: one stranded by a dropped link reported state 1 and kept going).
    public func ensureFeatures() throws {
        for (name, id) in [("daytime heart rate", Feature.daytimeHR), ("SpO2", Feature.spo2), ("step counting", Feature.steps),
                           ("workout heart rate", Feature.exerciseHR)] {
            let r = try link.request(Req.featureStatus(id), "status \(name)") { $0.ext == 0x21 }
            guard let p = r.first(where: { $0.ext == 0x21 }), p.payload.count >= 4 else { continue }
            let mode = p.payload[2]
            if mode == Feature.live || mode == Feature.requested {
                let s = try link.request(Req.setFeatureMode(id, Feature.automatic), "restore \(name)") { $0.ext == 0x23 }
                let ok = s.first(where: { $0.ext == 0x23 })?.payload.dropFirst(2).first == 0
                log(ok ? "Put \(name) back to automatic." : "Could not put \(name) back to automatic.")
                continue
            }
            guard mode == 0 else { continue }
            let s = try link.request(Req.setFeatureMode(id, Feature.automatic), "enable \(name)") { $0.ext == 0x23 }
            let result = s.first(where: { $0.ext == 0x23 })?.payload.dropFirst(2).first
            log(result == 0 ? "Turned on \(name)." : "Could not turn on \(name).")
        }
    }

    /// Calling code must have an explicit selection and a locally stored
    /// credential before requesting an installation. A phone transfer uses
    /// reconnect, which can never provision or reset the ring.
    public enum Setup { case unassigned, reconnect }

    public func firstSync(store: Store, key: [UInt8], setup: Setup) throws -> SyncResult {
        guard key.count == 16 else { throw OuraError("the ring key is not 16 bytes") }
        let id = try identity()
        if setup == .unassigned {
            do { try installKey(key) }
            catch {
                // It might already have saved this key before the reply was
                // lost. Prove that with the same credential before changing
                // any local cursor. Never install a second one here.
                do { try authenticate(key: key) } catch _ { throw error }
            }
            try store.resetCursor(serial: id.serial)
        } else {
            try authenticate(key: key)
        }
        return try syncAuthenticated(store: store, id: id, started: Date(), deadline: .distantFuture,
                                     duringMeasurement: false)
    }

    /// Drain new history events into the store from the persisted cursor, then decode the new ones.
    /// The order of steps is in HistorySync.swift.
    /// `deadline` stops early (cursor saved) so a short background wake ends cleanly.
    /// `duringMeasurement`: a sync in the middle of a spot SpO2 reading, on a link that is already
    /// authenticated. It skips re-authenticating, the radio mode switches and `ensureFeatures`
    /// (which would end the reading).
    public func sync(store: Store, id: RingIdentity, key: [UInt8], deadline: Date = .distantFuture,
                     duringMeasurement: Bool = false) throws -> SyncResult {
        let started = Date()
        if !duringMeasurement { try authenticate(key: key) }
        return try syncAuthenticated(store: store, id: id, started: started, deadline: deadline,
                                     duringMeasurement: duringMeasurement)
    }

    private func syncAuthenticated(store: Store, id: RingIdentity, started: Date, deadline: Date,
                                   duringMeasurement: Bool) throws -> SyncResult {
        try HistorySync(link: link, log: log, ensureFeatures: ensureFeatures)
            .run(store: store, id: id, started: started, deadline: deadline, duringMeasurement: duringMeasurement)
    }
}
