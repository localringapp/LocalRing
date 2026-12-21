// On-demand measurements: live heart rate and
// HRV from the daytime-HR live stream, and a spot SpO2 reading on request. Each one puts the
// ring back to automatic when it ends, even after an error; `ensureFeatures` (run on every sync)
// is the backstop if the link drops before that.
import Foundation

public struct LiveBeat: Equatable {
    public let ibi: Int       // ms
    public let validity: Int  // 1 = valid; 2 decoded as nonsense on 2026-10-21; 3 unknown
    public init(ibi: Int, validity: Int) { self.ibi = ibi; self.validity = validity }
    public var isClean: Bool { validity == 1 && (300...2000).contains(ibi) }
}

/// A live daytime-HR notification `2f len 28 02 ..`: the IBI word sits at payload[6..7]
/// (12-bit milliseconds, high nibble = validity).
public func liveBeat(_ p: Packet) -> LiveBeat? {
    guard p.tag == 0x2f, p.payload.count >= 8, p.payload[0] == 0x28, p.payload[1] == Feature.daytimeHR else { return nil }
    return LiveBeat(ibi: Int(p.payload[7] & 0x0f) << 8 | Int(p.payload[6]), validity: Int(p.payload[7] >> 4))
}

public struct HRVResult: Equatable {
    public static let minPairs = 30
    public let rmssd: Double?      // ms; nil when there were too few clean beat pairs
    public let heartRate: Double?  // bpm, median of the clean beats
    public let cleanBeats: Int
    public let totalBeats: Int
    public let pairs: Int
}

public enum HRV {
    /// RMSSD over neighbouring beats that are both clean and differ by under 20% (a standard
    /// artifact rule), using the last `window` such pairs. Needs `minPairs` pairs (default
    /// `HRVResult.minPairs`), otherwise only the heart rate is given.
    public static func compute(_ beats: [LiveBeat], window: Int = .max, minPairs: Int = HRVResult.minPairs) -> HRVResult {
        var squares: [Double] = []
        for (a, b) in zip(beats, beats.dropFirst()) where a.isClean && b.isClean {
            let d = Double(b.ibi - a.ibi)
            if abs(d) < 0.2 * Double(a.ibi) { squares.append(d * d) }
        }
        squares = Array(squares.suffix(window))
        let clean = beats.filter(\.isClean).map(\.ibi).sorted()
        let hr = clean.isEmpty ? nil : 60000 / Double(clean[clean.count / 2])
        let rmssd = squares.count >= max(1, minPairs) ? (squares.reduce(0, +) / Double(squares.count)).squareRoot() : nil
        return HRVResult(rmssd: rmssd, heartRate: hr, cleanBeats: clean.count, totalBeats: beats.count, pairs: squares.count)
    }
}

extension Ring {
    @discardableResult
    func setFeatureMode(_ f: UInt8, _ mode: UInt8) throws -> Bool {
        let r = try link.request(Req.setFeatureMode(f, mode), "set mode") { $0.ext == 0x23 }
        return r.first(where: { $0.ext == 0x23 })?.payload.dropFirst(2).first == 0
    }

    /// Stream live beats for up to `seconds` (or until `keepGoing` says stop): daytime HR in live
    /// mode plus the LATEST subscription, which the Ring 4 needs before it sends anything.
    public func liveBeats(seconds: Double, keepGoing: () -> Bool = { true }, onBeat: (LiveBeat) -> Void) throws -> [LiveBeat] {
        guard try setFeatureMode(Feature.daytimeHR, Feature.live) else { throw OuraError("the ring refused live heart rate") }
        defer { _ = try? setFeatureMode(Feature.daytimeHR, Feature.automatic) }
        _ = try link.request([0x2f, 0x03, 0x26, Feature.daytimeHR, 0x02], "subscribe live HR") { $0.ext == 0x27 }
        var beats: [LiveBeat] = []
        link.listen(seconds, keepGoing: keepGoing) { frame in
            for p in Packet.parseMany(frame) { if let b = liveBeat(p) { beats.append(b); onBeat(b) } }
        }
        return beats
    }

    /// Ask for a spot SpO2 reading: SpO2 to requested mode until `keepGoing` says stop (or
    /// `maxSeconds`), then back to automatic. The ring does not end a requested session by itself
    /// (2026-10-21: it measured until the mode changed, 228 s); readings start about 25 s in. They
    /// never stream (requested mode with either subscription sent nothing), only arrive as 0x6f
    /// history events, so `poll` runs every `every` seconds to sync them in (pass
    /// `duringMeasurement: true` there, or the sync ends the reading).
    public func spotSpO2(maxSeconds: Double, every: Double = 15, keepGoing: () -> Bool = { true },
                         poll: () throws -> Void) throws {
        guard try setFeatureMode(Feature.spo2, Feature.requested) else { throw OuraError("the ring refused an SpO2 request") }
        defer { _ = try? setFeatureMode(Feature.spo2, Feature.automatic) }
        let end = Date().addingTimeInterval(maxSeconds)
        while Date() < end, keepGoing() {
            link.listen(min(every, end.timeIntervalSinceNow), keepGoing: keepGoing) { _ in }
            if !link.isConnected { throw OuraError("the ring disconnected during the SpO2 reading") }
            if keepGoing() { try poll() }
        }
    }
}
