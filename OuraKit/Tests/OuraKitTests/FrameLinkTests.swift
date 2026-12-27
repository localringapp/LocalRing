// FrameLink's request and wait loops, against a link that answers each write from a list.
import XCTest
@testable import OuraKit

private final class ScriptLink: FrameLink {
    /// The frames sent back for each write, in order.
    var replies: [[[UInt8]]] = []
    var dropOnWrite = false
    var closed = 0
    override func disconnect() { closed += 1; signal { connected = false } }
    init() { super.init(log: { _ in }) }
    override func transmit(_ b: [UInt8]) throws {
        if dropOnWrite { signal { linkLost = true }; return }
        let r = replies.isEmpty ? [] : replies.removeFirst()
        for f in r { signal { frames.append(f) } }
    }
}

final class FrameLinkTests: XCTestCase {
    func testARequestEndsAtItsTerminalPacket() throws {
        let l = ScriptLink()
        // Two packets in one frame, then the terminal one, then one after it.
        l.replies = [[Packet.encode(0x11, [1]) + Packet.encode(0x12, [2]), Packet.encode(0x13, [3]), Packet.encode(0x14, [4])]]
        let start = Date()
        let got = try l.request([0x10], "test", quiet: 10) { $0.tag == 0x13 }
        XCTAssertEqual(got.map(\.tag), [0x11, 0x12, 0x13])
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "it stops at the terminal packet, not after the quiet time")
    }

    func testAQuietLinkEndsTheRequestWithWhatCame() throws {
        let l = ScriptLink()
        l.replies = [[Packet.encode(0x11, [1])]]
        let got = try l.request([0x10], "test", quiet: 0.2) { _ in false }
        XCTAssertEqual(got.map(\.tag), [0x11])
    }

    func testALostLinkThrows() {
        let l = ScriptLink(); l.dropOnWrite = true
        XCTAssertThrowsError(try l.request([0x10], "test", quiet: 10) { _ in false })
        XCTAssertFalse(l.isConnected)
    }

    func testFramesLeftFromTheLastRequestAreDropped() throws {
        let l = ScriptLink()
        l.replies = [[Packet.encode(0x11, [1]), Packet.encode(0x15, [5])], [Packet.encode(0x13, [3])]]
        _ = try l.request([0x10], "first", quiet: 10) { $0.tag == 0x11 }
        // 0x15 came after the first request's last packet: the next request doesn't see it.
        let got = try l.request([0x10], "second", quiet: 10) { $0.tag == 0x13 }
        XCTAssertEqual(got.map(\.tag), [0x13])
    }

    func testWaitThrowsAnErrorOnceAndTimesOut() {
        let l = ScriptLink()
        l.signal { l.lastError = OuraError("boom") }
        XCTAssertThrowsError(try l.wait(1, "x") { true })
        XCTAssertNoThrow(try l.wait(1, "x") { true }, "the error is cleared once thrown")
        let start = Date()
        XCTAssertThrowsError(try l.wait(0.2, "nothing") { false })
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testCancelledWaitStopsAtOnce() {
        let l = ScriptLink()
        l.signal { l.cancelled = true }
        let start = Date()
        XCTAssertThrowsError(try l.wait(5, "nothing") { false }) {
            XCTAssertEqual($0.localizedDescription, "connection cancelled")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    /// The ring connects but never shows its service. The link used to stay up, so each new try ran on the
    /// same stuck link, and no request could be left for later.
    func testALinkThatNeverGetsReadyIsLetGo() throws {
        let l = ScriptLink()
        l.signal { l.connected = true }
        XCTAssertThrowsError(try l.prepare { try l.wait(0.1, "service discovery") { false } }) {
            XCTAssertEqual($0.localizedDescription, "timed out after 0 s waiting for service discovery", "the reason is kept")
        }
        XCTAssertEqual(l.closed, 1)
        XCTAssertFalse(l.isConnected)

        l.signal { l.connected = true }
        try l.prepare { try l.wait(0.1, "service discovery") { true } }
        XCTAssertEqual(l.closed, 1, "a link that is ready stays up")
        XCTAssertTrue(l.isConnected)
    }
}
