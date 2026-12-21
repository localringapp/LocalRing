// Event decoding: raw history event -> dated samples.
import Foundation

/// A decoded reading. `t` is Unix ms; for windowed events it is the end of the window
/// (minute data: the start of that minute).
public struct Sample: Equatable {
    public let kind: String
    public let t: Int64
    public let value: Double
    public init(kind: String, t: Int64, value: Double) { self.kind = kind; self.t = t; self.value = value }
}

/// Sample kinds written by `decodeEvent`.
public enum Kind {
    public static let met = "met", steps = "steps", hrvHR = "hrv_hr", hrvRMSSD = "hrv_rmssd"
    public static let ibiGB = "ibi_gb", ibiOO = "ibi_oo", ibiGreen = "ibi_green"
    public static let skinTemp = "temp_skin", worn = "worn", battery = "battery", spo2 = "spo2"
    /// Breaths per minute, one per ~30 s sleep window.
    public static let breath = "breath"
    /// From the same ~30 s sleep windows: quarter-seconds of hand movement (0-119) and the
    /// window's average heart rate (bpm). Added 2026-11-12; `Store.backfillSleepWindows` fills
    /// them in for events decoded before that.
    public static let sleepMotion = "sleep_motion", sleepHR = "sleep_hr"
    /// A bedtime period: `t` = when it starts, `value` = when it ends (both Unix ms).
    public static let bedtime = "bedtime"
}

/// Bump when a decoder changes or a new one is added, so stores re-decode their saved events.
public let decoderVersion = 2

/// Unix ms of a ring timestamp, from the anchor of the sync that fetched it (ticks are deciseconds).
public func eventTime(ringTicks: Int64, anchorUnix: Int64, anchorTicks: Int64) -> Int64 {
    anchorUnix * 1000 + (ringTicks - anchorTicks) * 100
}

func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }

/// Place beat intervals back in time from `end` (the end of the last beat), keeping plausible ones.
func beats(_ kind: String, _ ibis: [Int], end: Int64) -> [Sample] {
    var out: [Sample] = [], t = end
    for ibi in ibis.reversed() {
        if (300...2000).contains(ibi) { out.append(Sample(kind: kind, t: t, value: Double(ibi))) }
        t -= Int64(ibi)
    }
    return out.reversed()
}

/// Decode one event into samples. `t` is the event's Unix ms and `ticks` its ring timestamp
/// (needed by events that carry other ring times). Layouts per tag, with sources:
/// GB = Gadgetbridge PR #6086 (Ring 4), OO = open_oura events.rs. Where they disagree both
/// readings are kept under different kinds until real data settles it.
public func decodeEvent(tag: UInt8, body b: [UInt8], t: Int64, ticks: Int64? = nil) -> [Sample] {
    switch tag {
    case 0x50 where b.count >= 2:
        // activity_information (GB): [steps u8][one MET byte per minute], last minute ends at t.
        // OO reads byte 0 as a "state"; GB's step reading is the one tested on Ring 4.
        let bins = b.count - 1, steps = Int(b[0])
        return (0..<bins).flatMap { i -> [Sample] in
            let start = t - Int64(bins - i) * 60_000
            let m = Int(b[1 + i]), met = m < 128 ? Double(m) / 10 : 12.8 + Double(m - 128) * 0.2
            let share = steps / bins + (i < steps % bins ? 1 : 0)
            return [Sample(kind: Kind.met, t: start, value: met), Sample(kind: Kind.steps, t: start, value: Double(share))]
        }
    case 0x5d where b.count >= 2:
        // hrv_event (GB, OO agree): [hr bpm u8][RMSSD ms u8] per 5-min window, last ends at t; 0 = none.
        let w = b.count / 2
        return (0..<w).flatMap { i -> [Sample] in
            let ti = t - Int64(w - 1 - i) * 300_000, hr = b[2 * i], rmssd = b[2 * i + 1]
            return (hr > 0 ? [Sample(kind: Kind.hrvHR, t: ti, value: Double(hr))] : [])
                + (rmssd > 0 ? [Sample(kind: Kind.hrvRMSSD, t: ti, value: Double(rmssd))] : [])
        }
    case 0x60 where b.count == 14:
        // ibi_and_amplitude_event. GB: 7 beats in 8 ms units (bytes 0-6). OO: 6 beats with
        // extra low bits from bytes 6-13. Kept as "ibi_gb" and "ibi_oo".
        let gb = b[0..<7].filter { $0 != 0 }.map { Int($0) * 8 }
        // OO's extra bits for beat k: two from byte 12 or 13, one from byte 6 + k.
        let hi: [UInt8] = [(b[12] >> 5) & 6, (b[12] >> 3) & 6, (b[12] >> 1) & 6, (b[12] & 3) << 1,
                           (b[13] >> 5) & 6, (b[13] >> 3) & 6]
        let oo = (0..<6).map { k -> Int in Int(b[6 + k] & 1) | Int(b[k]) << 3 | Int(hi[k]) }.filter { $0 > 7 }
        return beats(Kind.ibiGB, gb, end: t) + beats(Kind.ibiOO, oo, end: t)
    case 0x80 where b.count >= 2:
        // green_ibi_quality_event (OO): 2-byte samples, ibi = (b1 & 7) | b0 << 3, quality = (b1 >> 3) & 3.
        var good: [Int] = []
        for i in stride(from: 0, to: b.count - 1, by: 2) where (b[i + 1] >> 3) & 3 == 1 {
            good.append(Int(b[i + 1] & 7) | Int(b[i]) << 3)
        }
        return beats(Kind.ibiGreen, good, end: t)
    case 0x46 where b.count >= 4:
        // temp_event (GB): u16 hundredths of a degree C; the first two are skin side.
        let v = Double(u16(b, 0) + u16(b, 2)) / 200
        return (20...45).contains(v) ? [Sample(kind: Kind.skinTemp, t: t, value: v)] : []
    case 0x53 where !b.isEmpty:
        // wear_event (GB): state 0x01 = off, 0x03 = on.
        guard b[0] == 1 || b[0] == 3 else { return [] }
        return [Sample(kind: Kind.worn, t: t, value: b[0] == 3 ? 1 : 0)]
    case 0x43:
        // debug_event text; "batt: NN" lines carry the battery percent (GB).
        // A line end or padding after the number is fine; anything else, or a value that is not
        // a percent (0 to 100), is not a battery line.
        guard let s = String(bytes: b, encoding: .ascii), s.hasPrefix("batt: "),
              let p = Int(s.dropFirst(6).trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))),
              (0...100).contains(p) else { return [] }
        return [Sample(kind: Kind.battery, t: t, value: Double(p))]
    case 0x6f where b.count >= 2:
        // spo2_event (OO): header byte then one % per sample (1 Hz assumed, ending at t); trailing 0xff = continued.
        let vals = Array(b[1...].prefix(b.last == 0xff ? b.count - 2 : b.count - 1))
        return vals.enumerated().compactMap { i, v in
            (50...100).contains(v) ? Sample(kind: Kind.spo2, t: t - Int64(vals.count - 1 - i) * 1000, value: Double(v)) : nil
        }
    case 0x6a where b.count >= 10:
        // sleep_period_information_2 (OO): one ~30 s sleep window; byte 4 = breaths/min x 8.
        // OO's native range checks (motion < 120, state 0-2) reject corrupt frames.
        guard b[6] < 120, b[7] < 3 else { return [] }
        // Byte 0 = average heart rate x 2, byte 6 = movement count.
        let br = Double(b[4]) / 8, hr = Double(b[0]) / 2
        return ((4...40).contains(br) ? [Sample(kind: Kind.breath, t: t, value: br)] : [])
            + [Sample(kind: Kind.sleepMotion, t: t, value: Double(b[6]))]
            + ((30...220).contains(hr) ? [Sample(kind: Kind.sleepHR, t: t, value: hr)] : [])
    case 0x76 where b.count >= 8:
        // bedtime_period (OO): start and end as u32 ring ticks (deciseconds).
        guard let ticks else { return [] }
        let start = Int64(u16(b, 0) | u16(b, 2) << 16), end = Int64(u16(b, 4) | u16(b, 6) << 16)
        guard end > start, end - start < 24 * 36_000 else { return [] }
        return [Sample(kind: Kind.bedtime, t: t + (start - ticks) * 100, value: Double(t + (end - ticks) * 100))]
    default:
        return []
    }
}
