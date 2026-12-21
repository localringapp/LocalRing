// `Ring`'s real request, auth and sync code against a ring that answers from a script: a whole
// sync into a throwaway store, a sync the ring drops part way, a ring whose clock restarted, and
// a key the ring refuses.
import XCTest
@testable import OuraKit

/// A ring on the other end of the link. It holds a key, a clock and a history, and answers the
/// requests a sync makes the way Ring 4 does (layouts as in Protocol.swift).
private final class FakeRing: FrameLink {
    var key = [UInt8](repeating: 7, count: 16)
    /// The ring's clock (deciseconds since it started) when the time is set.
    var ticks: UInt32 = 1_000_000
    /// Its stored history: (tag, ring time, body), oldest first.
    var history: [(tag: UInt8, ts: UInt32, body: [UInt8])] = []
    var perFetch = 4
    /// The link drops when this fetch is asked for (1 = the first).
    var dropAtFetch: Int?
    private(set) var fetches = 0
    var allowInstallation = false
    private(set) var installs = 0
    private(set) var checkedFeatures: [UInt8] = []
    private(set) var authentications = 0
    private(set) var cursors: [UInt32] = []
    private let nonce: [UInt8] = Array(1...15)

    init() { super.init(log: { _ in }) }

    override func connect(knownID: UUID? = nil, scanSeconds: Double = 60) throws {
        signal { connected = true; linkLost = false; frames = [] }
    }

    override func transmit(_ b: [UInt8]) throws {
        if linkLost { throw OuraError("not connected") }
        for f in reply(b) { signal { frames.append(f) } }
    }

    private func reply(_ b: [UInt8]) -> [[UInt8]] {
        switch b[0] {
        case 0x08: return [Packet.encode(0x09, [1, 2, 3, 2, 10, 4] + [UInt8](repeating: 0, count: 12))]
        case 0x18: return [Packet.encode(0x19, [0] + Array((b[2] == 0x08 ? "TESTRING01" : "hw-1").utf8))]
        case 0x0c: return [Packet.encode(0x0d, [80, 0, 0])]
        case 0x16: return [Packet.encode(0x17, [0])]
        case 0x12: return [Packet.encode(0x13, le(ticks) + [0])]
        case 0x1c: return [Packet.encode(0x1d, [0])]
        case 0x28: return [Packet.encode(0x29, [0])]
        case 0x24:
            installs += 1
            guard allowInstallation else { return [Packet.encode(0x25, [1])] }
            key = Array(b.dropFirst(2))
            allowInstallation = false
            return [Packet.encode(0x25, [0])]
        case 0x2f:
            switch b[2] {
            case 0x2b: return [Packet.encode(0x2f, [0x2c] + nonce)]
            case 0x2d:
                authentications += 1
                return [Packet.encode(0x2f, [0x2e, Array(b[3...]) == encryptNonce(key: key, nonce: nonce) ? 0 : 1])]
            case 0x20:
                checkedFeatures.append(b[3])
                return [Packet.encode(0x2f, [0x21, b[3], Feature.automatic, 0])]
            case 0x03: return [Packet.encode(0x2f, [0x04])]
            default: return []
            }
        case 0x10:
            fetches += 1
            if fetches == dropAtFetch { signal { linkLost = true }; return [] }
            let start = le32(b, 2)
            cursors.append(start)
            let due = history.filter { $0.ts >= start }
            let batch = due.prefix(perFetch)
            return batch.map { Packet.encode($0.tag, le($0.ts) + $0.body) }
                + [Packet.encode(0x11, [0, 0] + le(UInt32(due.count - batch.count) * 10))]
        default: return []
        }
    }
}

final class RingSyncTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private let temp = SyntheticEvents.temperature

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try Store(url: dir.appendingPathComponent("t.db"))
    }
    override func tearDownWithError() throws { store = nil; try? FileManager.default.removeItem(at: dir) }

    /// Ten temperature records, a minute apart, the last one a minute before the ring's clock.
    private func ring(ticks: UInt32 = 1_000_000) -> FakeRing {
        let r = FakeRing()
        r.ticks = ticks
        r.history = (0..<10).map { (tag: UInt8(0x46), ts: ticks - 600 * UInt32(10 - $0), body: temp) }
        return r
    }

    private func sync(_ r: FakeRing) throws -> SyncResult {
        try r.connect()
        let ring = Ring(link: r) { _ in }
        return try ring.sync(store: store, id: try ring.identity(), key: r.key)
    }

    private func temps() throws -> [Sample] {
        try store.samples(Kind.skinTemp, from: .distantPast, to: Date().addingTimeInterval(86_400))
    }

    func testFirstSyncInstallsOnceAndAuthenticatesBeforeReading() throws {
        let r = ring()
        r.allowInstallation = true
        let key = [UInt8](repeating: 5, count: 16)
        try r.connect()
        let result = try Ring(link: r) { _ in }.firstSync(store: store, key: key, setup: .unassigned)
        XCTAssertEqual(r.installs, 1)
        XCTAssertEqual(r.authentications, 1)
        XCTAssertEqual(r.checkedFeatures, [Feature.daytimeHR, Feature.spo2, Feature.steps, Feature.exerciseHR])
        XCTAssertFalse(r.checkedFeatures.contains(Feature.ppgSampler))
        XCTAssertEqual(result.added, r.history.count)
        XCTAssertEqual(r.cursors.first, 0)
    }

    func testFailedFirstReadCanReconnectWithoutAnotherInstall() throws {
        let r = ring()
        r.allowInstallation = true
        r.dropAtFetch = 2
        try r.connect()
        let ring = Ring(link: r) { _ in }
        let key = [UInt8](repeating: 8, count: 16)
        XCTAssertThrowsError(try ring.firstSync(store: store, key: key, setup: .unassigned))
        try r.connect()
        r.dropAtFetch = nil
        let resumed = try ring.firstSync(store: store, key: key, setup: .reconnect)
        XCTAssertEqual(r.installs, 1)
        XCTAssertEqual(resumed.added + r.perFetch, r.history.count)
        XCTAssertEqual(try store.eventCount(), r.history.count)
    }

    func testRetryWhenKeyWasAlreadyInstalledCanProveOwnership() throws {
        let r = ring()
        try r.connect()
        let result = try Ring(link: r) { _ in }.firstSync(store: store, key: r.key, setup: .unassigned)
        XCTAssertEqual(r.installs, 1)
        XCTAssertEqual(r.authentications, 1)
        XCTAssertEqual(result.fetched, r.history.count)
    }

    func testReconnectNeverInstallsEvenOnAnUnassignedDevice() throws {
        let r = ring()
        r.allowInstallation = true
        try r.connect()
        let other = [UInt8](repeating: 0, count: 16)
        let link = Ring(link: r) { _ in }
        XCTAssertThrowsError(try link.firstSync(store: store, key: other, setup: .reconnect))
        XCTAssertThrowsError(try link.firstSync(store: store, key: [], setup: .unassigned))
        XCTAssertEqual(r.installs, 0)
        XCTAssertEqual(r.fetches, 0)
        XCTAssertNil(try store.lastSync())
    }

    func testRejectedInstallationDoesNotResetWorkingCursor() throws {
        let r = ring()
        _ = try sync(r)
        let before = try store.cursor(serial: "TESTRING01")
        let reads = r.fetches
        let other = [UInt8](repeating: 0, count: 16)
        let link = Ring(link: r) { _ in }
        XCTAssertThrowsError(try link.firstSync(store: store, key: other, setup: .unassigned))
        XCTAssertEqual(try store.cursor(serial: "TESTRING01"), before)
        XCTAssertEqual(r.fetches, reads)
        XCTAssertEqual(r.installs, 1)
    }

    func testAWholeSync() throws {
        let r = ring()
        let before = Date()
        let result = try sync(r)
        XCTAssertEqual(result.fetched, 10)
        XCTAssertEqual(result.added, 10)
        XCTAssertEqual(result.battery, 80)
        XCTAssertEqual(try store.eventCount(), 10)
        XCTAssertEqual(try store.cursor(serial: "TESTRING01"), r.ticks - 600 + 1, "one past the newest event")
        XCTAssertEqual(r.cursors.first, 0, "a first sync asks for everything")
        // Dated from the anchor: the newest record is a minute before the moment the clock was set.
        let decoded = try temps()
        XCTAssertEqual(decoded.count, 10)
        XCTAssertEqual(decoded.map(\.value), Array(repeating: SyntheticEvents.degrees, count: 10))
        let newest = Double(decoded.last!.t) / 1000
        XCTAssertEqual(newest, before.timeIntervalSince1970 - 60, accuracy: 5)
        XCTAssertEqual(try store.downloaded()?.added, 10)

        // Nothing new: the next sync starts at the cursor and adds nothing.
        let again = try sync(r)
        XCTAssertEqual(again.added, 0)
        XCTAssertEqual(r.cursors.last, r.ticks - 600 + 1)
        XCTAssertEqual(try store.eventCount(), 10)
    }

    func testADroppedLinkKeepsAndDecodesWhatArrived() throws {
        let r = ring()
        r.dropAtFetch = 2
        XCTAssertThrowsError(try sync(r)) { XCTAssertTrue("\($0)".contains("disconnected"), "\($0)") }
        XCTAssertEqual(try store.eventCount(), 4, "the first batch was saved")
        XCTAssertEqual(try temps().count, 4, "and shows on screen without waiting for a later sync")
        XCTAssertEqual(try store.cursor(serial: "TESTRING01"), r.history[3].ts + 1)
        XCTAssertEqual(try store.downloaded()?.added, 4, "the sync's row says how far it got")

        // The next sync carries on from there.
        r.dropAtFetch = nil
        let rest = try sync(r)
        XCTAssertEqual(rest.added, 6)
        XCTAssertEqual(try temps().count, 10)
    }

    func testARingWhoseClockRestartedIsReadFromItsStart() throws {
        _ = try sync(ring())
        // The ring restarted: its clock is far behind the saved cursor, and its history is new.
        let restarted = ring(ticks: 50_000)
        let result = try sync(restarted)
        XCTAssertEqual(restarted.cursors.first, 0)
        XCTAssertEqual(result.added, 10)
        XCTAssertEqual(try store.eventCount(), 20)
        XCTAssertEqual(try store.cursor(serial: "TESTRING01"), 50_000 - 600 + 1)
    }

    func testAKeyTheRingDoesNotKnowIsRefused() throws {
        let r = ring()
        try r.connect()
        let ring = Ring(link: r) { _ in }
        XCTAssertThrowsError(try ring.authenticate(key: [UInt8](repeating: 9, count: 16))) {
            XCTAssertEqual(($0 as? OuraError)?.description, "auth refused: wrong key")
        }
        // A key of the wrong length is turned away before it reaches the cipher (which would read past its end).
        XCTAssertThrowsError(try ring.authenticate(key: [1, 2, 3])) {
            XCTAssertEqual(($0 as? OuraError)?.description, "the ring key is not 16 bytes")
        }
        XCTAssertNoThrow(try ring.authenticate(key: r.key))
        XCTAssertEqual(try store.eventCount(), 0)
    }
}
