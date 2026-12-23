// Ring wire protocol: frames, history batches and auth. The requests are in Commands.swift.
//
// Spec: Th0rgal/open_oura @ e57c43ce5fe0 (crates/oura-protocol, crates/oura-link).
import CommonCrypto
import CoreBluetooth
import CryptoKit
import Foundation

public struct OuraError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ d: String) { description = d }
    public var errorDescription: String? { description }
}

public func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

public func fromHex(_ s: String) -> [UInt8]? {
    let t = Array(s.trimmingCharacters(in: .whitespacesAndNewlines))
    guard t.count % 2 == 0 else { return nil }
    var out: [UInt8] = []
    for i in stride(from: 0, to: t.count, by: 2) {
        guard let b = UInt8(String(t[i...i + 1]), radix: 16) else { return nil }
        out.append(b)
    }
    return out
}

public enum UUIDs {
    public static let service = CBUUID(string: "98ED0001-A541-11E4-B6A0-0002A5D5C51B")
    public static let write = CBUUID(string: "98ED0002-A541-11E4-B6A0-0002A5D5C51B")
    public static let notify = CBUUID(string: "98ED0003-A541-11E4-B6A0-0002A5D5C51B")
}

/// One `tag | length | payload` frame. Extended ops ride under tag 0x2f with the op in payload[0].
public struct Packet: Equatable {
    public let tag: UInt8
    public let payload: [UInt8]
    public var ext: UInt8? { tag == 0x2f ? payload.first : nil }

    public init(tag: UInt8, payload: [UInt8]) { self.tag = tag; self.payload = payload }

    public static func encode(_ tag: UInt8, _ payload: [UInt8]) -> [UInt8] { [tag, UInt8(payload.count)] + payload }

    /// A notification can carry several frames back to back; fall back to a lenient single parse.
    public static func parseMany(_ frame: [UInt8]) -> [Packet] {
        var out: [Packet] = []
        var i = 0
        while i + 2 <= frame.count {
            let end = i + 2 + Int(frame[i + 1])
            if end > frame.count { break }
            out.append(Packet(tag: frame[i], payload: Array(frame[(i + 2)..<end])))
            i = end
        }
        if out.isEmpty, frame.count >= 2 {
            out.append(Packet(tag: frame[0], payload: Array(frame[2...].prefix(Int(frame[1])))))
        }
        return out
    }
}

func le(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}
func saturatingAdd(_ a: UInt32, _ b: UInt32) -> UInt32 { a > UInt32.max - b ? UInt32.max : a + b }

// MARK: - History batches

/// A history event (tag >= 0x41): ring timestamp in deciseconds since boot, body kept raw.
public struct RingEvent: Equatable {
    public let tag: UInt8
    public let timestamp: UInt32
    public let body: [UInt8]

    public init(_ p: Packet) {
        tag = p.tag
        timestamp = p.payload.count >= 4 ? le32(p.payload, 0) : 0
        body = p.payload.count > 4 ? Array(p.payload[4...]) : []
    }
}

public struct Batch {
    public var events: [RingEvent]
    public var bytesLeft: UInt32
}

/// Decode one fetch. The 0x11 summary is the ring's batch terminator, so a batch without
/// one means the link dropped mid-batch. (Ring 4 answers only the legacy fetch.)
public func decodeBatch(_ packets: [Packet]) throws -> Batch {
    var bytesLeft: UInt32?, events: [RingEvent] = []
    for p in packets {
        if p.tag == 0x11, p.payload.count >= 6 {
            bytesLeft = le32(p.payload, 2)
        } else if p.tag >= 0x41 {
            events.append(RingEvent(p))
        }
    }
    guard let bytesLeft else { throw OuraError("event batch ended without a summary (\(packets.count) packets); sync again to resume") }
    return Batch(events: events, bytesLeft: bytesLeft)
}

/// Drop replayed events (older than the cursor) and impossible times, which would otherwise poison
/// the persisted cursor. Nothing can be later than the ring's own clock, `ringTime` (with a day to
/// spare for a long sync). Without it: a jump of more than 180 days.
public func validate(_ b: Batch, start: UInt32, ringTime: UInt32? = nil)
    -> (events: [RingEvent], next: UInt32, rejected: Int, replayed: Int) {
    let limit = ringTime.map { saturatingAdd($0, 24 * 3600 * 10) } ?? saturatingAdd(start, 180 * 24 * 3600 * 10)
    var maxTs = start, rejected = 0, replayed = 0
    let ok = b.events.filter { e in
        if e.timestamp < start { replayed += 1; return false }
        if e.timestamp <= limit { maxTs = max(maxTs, e.timestamp); return true }
        rejected += 1; return false
    }
    return (ok, ok.isEmpty ? start : saturatingAdd(maxTs, 1), rejected, replayed)
}

// MARK: - Auth

/// AES-128-ECB over the nonce padded to one block with byte (16 - n), as the ring expects.
public func encryptNonce(key: [UInt8], nonce: [UInt8]) -> [UInt8] {
    // CCCrypt reads 16 key bytes whatever the array holds: a shorter one would read past its end.
    precondition(key.count == 16, "a ring key is 16 bytes")
    let n = min(nonce.count, 16)
    let block = Array(nonce.prefix(n)) + [UInt8](repeating: UInt8(16 - n), count: 16 - n)
    var out = [UInt8](repeating: 0, count: 16 + kCCBlockSizeAES128)
    var moved = 0
    let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                         key, 16, nil, block, 16, &out, out.count, &moved)
    precondition(status == kCCSuccess && moved == 16, "AES failed")
    return Array(out.prefix(16))
}

/// Short SHA-256 fingerprint: the only form of the key that may be shown or logged.
public func fingerprint(_ key: [UInt8]) -> String { String(hex(Array(SHA256.hash(data: Data(key)))).prefix(8)) }
