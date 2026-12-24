// What `Ring` needs from a connection: write a request and collect the reply frames. The real
// one is `RingLink` (CoreBluetooth). The iOS simulator has no Bluetooth, so there `SocketLink`
// reaches the ring through the Mac (`ring.sh serve`), running the same request, auth and sync code.
// Callers block a worker thread on a condition (never the main thread).
import Foundation

public class FrameLink: NSObject {
    let cond = NSCondition()
    var connected = false, linkLost = false, writeDone = false, cancelled = false
    var lastError: Error?
    var frames: [[UInt8]] = []
    var expectingDisconnect = false
    let log: (String) -> Void
    /// Off during sync: history frames are bulky and not useful in the log.
    public var logFrames = false
    /// Called when the ring disconnects on its own (not after `disconnect()`).
    public var onUnexpectedDisconnect: (() -> Void)?

    init(log: @escaping (String) -> Void) { self.log = log }

    func signal(_ change: () -> Void) { cond.lock(); change(); cond.broadcast(); cond.unlock() }

    /// Block until `done`, an error, a lost link, or the timeout.
    func wait(_ seconds: Double, _ what: String, _ done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        cond.lock(); defer { cond.unlock() }
        while true {
            if let e = lastError { lastError = nil; throw e }
            if cancelled { throw OuraError("connection cancelled") }
            if done() { return }
            if linkLost { throw OuraError("\(what): the ring disconnected") }
            if Date() >= deadline { throw OuraError("timed out after \(Int(seconds)) s waiting for \(what)") }
            _ = cond.wait(until: deadline)
        }
    }

    /// Connect and subscribe to the ring's notifications.
    public func connect(knownID: UUID? = nil, scanSeconds: Double = 60) throws { fatalError("subclass") }
    public func disconnect() {}
    /// Leave a connection request with the system that starts after `delay` seconds (0: at once) and completes
    /// whenever the ring is in range, even with the app suspended or relaunched in the background.
    /// `onRingConnected` reports it. Only the Bluetooth link does this; elsewhere it does nothing.
    public func arm(knownID: UUID, after delay: Double) {}
    /// iOS refuses delayed requests on this phone, so `arm` leaves them without a delay and the
    /// app holds the link between syncs. Only the Bluetooth link can say so.
    public var delayRefused: Bool { get { false } set {} }
    /// Withdraw a request left by `arm`. `keepingWait`: only a delayed one. A request that is already
    /// listening for the ring stays, because a ring can take minutes to answer.
    public func disarm(keepingWait: Bool = false) {}
    /// Called (on a private queue) when an armed request connects, or iOS hands back a connected
    /// ring at a background relaunch, while no `connect` is running. Set once, early: a wake that
    /// arrives before the handler is set is reported when it is.
    public func onRingConnected(_ handler: @escaping () -> Void) {}
    /// The connected ring's CoreBluetooth id; remembered by the app for quick reconnects.
    public var peripheralID: UUID? { nil }
    public var isConnected: Bool { cond.lock(); defer { cond.unlock() }; return connected && !linkLost }
    /// Send one frame and wait until the ring acknowledged the write.
    func transmit(_ bytes: [UInt8]) throws { fatalError("subclass") }

    /// Collect notifications without sending anything, for up to `seconds` or until `keepGoing`
    /// returns false (checked about once a second). A lost link ends the wait early without
    /// throwing, so a measurement can use what arrived; check `isConnected` afterwards.
    public func listen(_ seconds: Double, keepGoing: () -> Bool = { true }, onFrame: ([UInt8]) -> Void) {
        signal { frames.removeAll() }
        let end = Date().addingTimeInterval(seconds)
        var idx = 0
        cond.lock(); defer { cond.unlock() }
        while Date() < end && keepGoing() {
            while idx < frames.count {
                let f = frames[idx]; idx += 1
                if logFrames { log("← \(hex(f))") }
                cond.unlock(); onFrame(f); cond.lock()
            }
            if linkLost || cancelled { return }
            _ = cond.wait(until: min(end, Date().addingTimeInterval(1)))
        }
    }

    /// Write a request, then collect frames until one matches `terminal` or the link is quiet for `quiet` s.
    public func request(_ bytes: [UInt8], _ label: String, secret: Bool = false, quiet: Double = 1.5,
                        terminal: (Packet) -> Bool) throws -> [Packet] {
        signal { frames.removeAll() }
        if logFrames { log("→ \(label): " + (secret ? "[\(bytes.count) bytes, hidden]" : hex(bytes))) }
        try transmit(bytes)
        var got: [Packet] = [], idx = 0, lastFrame = Date()
        cond.lock(); defer { cond.unlock() }
        while true {
            while idx < frames.count {
                let f = frames[idx]; idx += 1; lastFrame = Date()
                if logFrames { log("← \(hex(f))") }
                let ps = Packet.parseMany(f)
                got += ps
                if ps.contains(where: terminal) { return got }
            }
            if cancelled { throw OuraError("connection cancelled") }
            if linkLost { throw OuraError("\(label): the ring disconnected") }
            let deadline = lastFrame.addingTimeInterval(quiet)
            if Date() >= deadline { return got }
            _ = cond.wait(until: deadline)
        }
    }
}
