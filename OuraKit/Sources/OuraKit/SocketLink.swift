// Loopback client for the standalone Mac protocol tests. Neither the
// physical iPhone nor the simulator connects to a computer for readings.
//
// Wire format, one ASCII line each. App to Mac: `W <hex>` (write a frame). Mac to app:
// `C <ring uuid> <rssi>` (ring connected and subscribed), `N <hex>` (notification), `A` (write
// acknowledged), `E <message>` (error), `D` (ring disconnected). The Mac connects to the ring when
// the app connects and disconnects when it hangs up, like a real sync.
#if os(macOS)
import Darwin
import Foundation

public final class SocketLink: FrameLink {
    public static let defaultPort: UInt16 = 47880
    private let port: UInt16
    private let fdLock = NSLock()
    private var fd: Int32 = -1
    private var session = 0
    private var ring: UUID?

    public init(port: UInt16 = SocketLink.defaultPort, log: @escaping (String) -> Void) {
        self.port = port
        super.init(log: log)
    }

    public override var peripheralID: UUID? { cond.lock(); defer { cond.unlock() }; return ring }

    public override func connect(knownID: UUID? = nil, scanSeconds: Double = 60) throws {
        disconnect()
        var current = 0
        signal {
            session += 1; current = session
            connected = false; linkLost = false; lastError = nil; frames = []; expectingDisconnect = false
        }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw OuraError("socket: \(String(cString: strerror(errno)))") }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else {
            close(s)
            throw OuraError("No Mac relay on port \(port). On the Mac, run tools/ring-cli/ring.sh serve")
        }
        fdLock.lock(); fd = s; fdLock.unlock()
        log("Reached the Mac relay; it is connecting to the ring...")
        Thread { [weak self] in self?.readLoop(s, session: current) }.start()
        // The relay scans for up to 60 s, connects and subscribes, and retries once.
        try wait(scanSeconds + 180, "the Mac relay to reach the ring") { connected }
        log("Connected.")
    }

    public override func disconnect() {
        fdLock.lock(); defer { fdLock.unlock() }
        guard fd >= 0 else { return }
        signal { expectingDisconnect = true; connected = false }
        shutdown(fd, SHUT_RDWR) // the reader sees EOF and closes the socket
        fd = -1
    }

    override func transmit(_ bytes: [UInt8]) throws {
        signal { writeDone = false }
        try send("W \(hex(bytes))\n")
        try wait(30, "the write to finish") { writeDone }
    }

    private func send(_ text: String) throws {
        fdLock.lock(); defer { fdLock.unlock() }
        guard fd >= 0 else { throw OuraError("not connected to the Mac relay") }
        let data = Array(text.utf8)
        var off = 0
        while off < data.count {
            let n = data[off...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n <= 0 { throw OuraError("lost the Mac relay") }
            off += n
        }
    }

    private func readLoop(_ s: Int32, session mine: Int) {
        var buf = [UInt8](repeating: 0, count: 4096), line: [UInt8] = []
        reading: while true {
            let n = read(s, &buf, buf.count)
            if n <= 0 { break }
            for b in buf[0..<n] {
                guard b == 0x0a else { line.append(b); continue }
                if !handle(String(decoding: line, as: UTF8.self)) { break reading }
                line.removeAll()
            }
        }
        fdLock.lock(); if fd == s { fd = -1 }; fdLock.unlock()
        close(s)
        var unexpected = false
        signal {
            guard session == mine else { return } // a newer connection owns the state now
            unexpected = !expectingDisconnect
            linkLost = true; connected = false
        }
        if unexpected { onUnexpectedDisconnect?() }
    }

    /// Returns false when the relay says the ring is gone.
    private func handle(_ line: String) -> Bool {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = parts.count > 1 ? parts[1] : ""
        switch parts.first {
        case "C":
            let f = rest.split(separator: " ").map(String.init)
            signal { ring = f.first.flatMap(UUID.init(uuidString:)); connected = true }
            if f.count > 1 { log("The Mac relay reached the ring at \(f[1]) dBm.") }
        case "N":
            if let b = fromHex(rest) { signal { frames.append(b) } }
        case "A":
            signal { writeDone = true }
        case "E":
            signal { lastError = OuraError("Mac relay: \(rest)") }
        case "D":
            return false
        default:
            break
        }
        return true
    }
}
#endif
