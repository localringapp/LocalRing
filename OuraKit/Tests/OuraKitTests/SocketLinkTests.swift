// SocketLink against a fake Mac relay on loopback: connect, a request and its reply frames, relay
// errors, and the ring dropping mid-session.
import Darwin
import XCTest
@testable import OuraKit

/// A one-client relay that answers each `W` line with whatever `reply` returns.
private final class FakeRelay {
    let port: UInt16
    private let listener: Int32
    var reply: (String) -> [String] = { _ in ["A"] }
    var greeting = ["C 00000000-0000-0000-0000-0000000000AA -60"]

    init() throws {
        let l = socket(AF_INET, SOCK_STREAM, 0)
        listener = l
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p -> Int32 in
                Darwin.bind(l, p, len); return getsockname(l, p, &len)
            }
        }
        port = UInt16(bigEndian: addr.sin_port)
        guard Darwin.listen(l, 1) == 0 else { throw OuraError("listen failed") }
        Thread { [self] in serveOne() }.start()
    }

    deinit { close(listener) }

    private func serveOne() {
        let c = accept(listener, nil, nil)
        guard c >= 0 else { return }
        func say(_ l: String) { _ = (l + "\n").withCString { Darwin.write(c, $0, strlen($0)) } }
        greeting.forEach(say)
        var buf = [UInt8](repeating: 0, count: 1024), line: [UInt8] = []
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { break }
            for b in buf[0..<n] {
                if b != 0x0a { line.append(b); continue }
                reply(String(decoding: line, as: UTF8.self)).forEach(say)
                line.removeAll()
            }
        }
        close(c)
    }
}

final class SocketLinkTests: XCTestCase {
    func testRequestRoundTrip() throws {
        let relay = try FakeRelay()
        var writes: [String] = []
        relay.reply = { l in writes.append(l); return ["A", "N 0d0164"] } // battery reply: 100%
        let link = SocketLink(port: relay.port) { _ in }
        try link.connect(scanSeconds: 1)
        XCTAssertEqual(link.peripheralID?.uuidString, "00000000-0000-0000-0000-0000000000AA")
        XCTAssertEqual(try Ring(link: link) { _ in }.battery(), 100)
        XCTAssertEqual(writes, ["W " + hex(Req.battery)])
        link.disconnect()
        XCTAssertFalse(link.isConnected)
    }

    func testRelayErrorDuringConnect() throws {
        let relay = try FakeRelay()
        relay.greeting = ["E no ring found"]
        let link = SocketLink(port: relay.port) { _ in }
        XCTAssertThrowsError(try link.connect(scanSeconds: 1)) { e in
            XCTAssertEqual((e as? OuraError)?.description, "Mac relay: no ring found")
        }
    }

    func testRingDropsMidRequest() throws {
        let relay = try FakeRelay()
        relay.reply = { _ in ["A", "D"] }
        let link = SocketLink(port: relay.port) { _ in }
        let dropped = expectation(description: "unexpected disconnect reported")
        link.onUnexpectedDisconnect = { dropped.fulfill() }
        try link.connect(scanSeconds: 1)
        XCTAssertThrowsError(try link.request(Req.battery, "battery", quiet: 5) { $0.tag == 0x0d })
        wait(for: [dropped], timeout: 2)
    }

    func testNoRelay() {
        let link = SocketLink(port: 1) { _ in }
        XCTAssertThrowsError(try link.connect(scanSeconds: 1))
    }
}
