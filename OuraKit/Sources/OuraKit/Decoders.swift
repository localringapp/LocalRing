// Turns the raw body of a history event into dated samples.
// Byte layouts come from open_oura (`events.rs`); where something was measured on our own Ring 4, the comment
// says "our ring". Every decoder checks the length before it reads, so no input can crash it.

import Foundation

/// A decoded reading. `t` is Unix ms; for windowed events it is the end of the window
/// (minute data: the start of that minute).
public struct Sample: Equatable {
    public let kind: String
    public let t: Int64
    public let value: Double
    public init(kind: String, t: Int64, value: Double) { self.kind = kind; self.t = t; self.value = value }
}

/// Bump when a decoder changes or a new one is added, so stores re-decode their saved events.
/// 4: events from before the ring stopped are no longer dated too late (`RingClock`).
public let decoderVersion = 4

/// Sample kinds written by `decodeEvent`.
public enum Kind {
    public static let met = "met"
    public static let steps = "steps"
    public static let hrvHR = "hrv_hr"
    public static let hrvRMSSD = "hrv_rmssd"
    public static let ibi = "ibi"
    public static let ibiGreen = "ibi_green"
    public static let skinTemp = "temp_skin"
    public static let worn = "worn"
    public static let battery = "battery"
    public static let spo2 = "spo2"
    /// Breaths per minute, one per ~30 s sleep window.
    public static let breath = "breath"
    /// From the same windows: hand movement (0-119) and the window's average heart rate (bpm).
    /// `Store.backfillSleepWindows` fills them in for events decoded before they were added.
    public static let sleepMotion = "sleep_motion"
    public static let sleepHR = "sleep_hr"
    /// A bedtime period: `t` = when it starts, `value` = when it ends (both Unix ms).
    public static let bedtime = "bedtime"
}

func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }

/// The time of a ring timestamp in Unix ms, given one moment known on both clocks: `anchorUnix` in Unix
/// seconds and `anchorTicks` in ring ticks (tenths of a second since the ring started).
public func eventTime(ringTicks: Int64, anchorUnix: Int64, anchorTicks: Int64) -> Int64 {
    anchorUnix * 1000 + ticksToMs(ringTicks - anchorTicks)
}

private func ticksToMs(_ ticks: Int64) -> Int64 { ticks * 100 }

/// - Parameters:
///   - t: the event's time in Unix ms.
///   - ticks: the event's own ring timestamp; only the bedtime event needs it.
///   - time: dates another ring timestamp (Unix ms), for a ring that stopped in between. Without it, by the
///     distance from `ticks`.
/// - Returns: the samples, oldest first; none for an unknown tag or a body that makes no sense.
public func decodeEvent(tag: UInt8, body: [UInt8], t: Int64, ticks: Int64? = nil,
                        time: ((Int64) -> Int64)? = nil) -> [Sample] {
    switch tag {
    case 0x43: return batteryLine(body, t)
    case 0x46: return skinTemperature(body, t)
    case 0x50: return activity(body, t)
    case 0x53: return wear(body, t)
    case 0x5d: return hrv(body, t)
    case 0x60: return beatsWithAmplitude(body, t)
    case 0x6a: return sleepWindow(body, t)
    case 0x6f: return oxygen(body, t)
    case 0x76: return bedtime(body, t, ticks, time)
    case 0x80: return greenBeats(body, t)
    default: return []
    }
}

// MARK: - Activity

/// 0x50: a first byte, then one MET byte per minute.
/// Our ring: the first byte (open_oura's "state") counts the steps over the whole record. Which minute they
/// fell in is unknown, so each minute gets an equal share.
private func activity(_ body: [UInt8], _ t: Int64) -> [Sample] {
    guard body.count >= 2 else { return [] }
    let minutes = body.dropFirst()
    let share = Double(body[0]) / Double(minutes.count)
    let start = t - Int64(minutes.count) * 60_000
    return minutes.enumerated().flatMap { i, byte in
        let minute = start + Int64(i) * 60_000
        return [Sample(kind: Kind.met, t: minute, value: met(byte)),
                Sample(kind: Kind.steps, t: minute, value: share)]
    }
}

/// open_oura's scale: steps of 0.1 below 128, then steps of 0.2 from 12.8 up. Worked out in whole tenths so
/// the results are clean decimals.
private func met(_ byte: UInt8) -> Double {
    let b = Int(byte)
    return Double(b < 128 ? b : 128 + (b - 128) * 2) / 10
}

// MARK: - Heart

/// 0x5d: pairs of heart rate and RMSSD, one pair per five minutes. Zero means no reading.
private func hrv(_ body: [UInt8], _ t: Int64) -> [Sample] {
    guard body.count.isMultiple(of: 2) else { return [] }
    let windows = body.count / 2
    var out: [Sample] = []
    for i in 0..<windows {
        let end = t - Int64(windows - 1 - i) * 300_000
        let rate = body[2 * i], rmssd = body[2 * i + 1]
        if rate > 0 { out.append(Sample(kind: Kind.hrvHR, t: end, value: Double(rate))) }
        if rmssd > 0 { out.append(Sample(kind: Kind.hrvRMSSD, t: end, value: Double(rmssd))) }
    }
    return out
}

private struct Beat {
    let ms: Int
    var trusted = true
}

/// Dates beats by walking back from `t`, where the last one ends. Every interval takes up its time, also one
/// that is not reported because it is untrusted or outside 300 to 2000 ms. An empty slot (0) takes none.
private func dated(_ beats: [Beat], kind: String, endingAt t: Int64) -> [Sample] {
    var end = t
    var out: [Sample] = []
    for beat in beats.reversed() {
        if beat.trusted, (300...2000).contains(beat.ms) {
            out.append(Sample(kind: kind, t: end, value: Double(beat.ms)))
        }
        end -= Int64(beat.ms)
    }
    return out.reversed()
}

/// 0x60: always 14 bytes holding six 11-bit intervals. For beat `i`, byte `i` has bits 3 to 10, byte `6 + i`
/// has bit 0 (its other bits are the pulse amplitude), and bits 1 and 2 are packed four beats to a byte from
/// byte 12, highest bits first. Our ring confirms byte 6 is not a seventh beat.
private func beatsWithAmplitude(_ body: [UInt8], _ t: Int64) -> [Sample] {
    guard body.count == 14 else { return [] }
    let beats = (0..<6).map { i -> Beat in
        let middle = Int(body[12 + i / 4]) >> (6 - 2 * (i % 4)) & 0b11
        return Beat(ms: Int(body[i]) << 3 | middle << 1 | Int(body[6 + i]) & 1)
    }
    return dated(beats, kind: Kind.ibi, endingAt: t)
}

/// 0x80: two bytes a beat from the green light. The first has bits 3 to 10 of the interval, the second bits
/// 0 to 2 and, in its bits 3 and 4, the quality. Only quality 1 is good. A leftover odd byte is ignored.
private func greenBeats(_ body: [UInt8], _ t: Int64) -> [Sample] {
    let beats = (0..<body.count / 2).map { i -> Beat in
        let high = Int(body[2 * i]), low = Int(body[2 * i + 1])
        return Beat(ms: high << 3 | low & 0b111, trusted: low >> 3 & 0b11 == 1)
    }
    return dated(beats, kind: Kind.ibiGreen, endingAt: t)
}

// MARK: - Temperature, wear, battery, oxygen

/// 0x46: signed 16-bit hundredths of a degree, one per channel. As in open_oura, a value no sensor can give
/// (outside -40 to 85 °C) voids the whole record.
/// Our ring: channels one and two follow the skin and the third the outside of the ring. A mean under 20 °C is
/// a ring lying about.
private func skinTemperature(_ body: [UInt8], _ t: Int64) -> [Sample] {
    guard body.count >= 4, body.count.isMultiple(of: 2) else { return [] }
    let channels = stride(from: 0, to: body.count, by: 2).map { Int(Int16(truncatingIfNeeded: u16(body, $0))) }
    guard channels.allSatisfy({ (-4000...8500).contains($0) }) else { return [] }
    let mean = Double(channels[0] + channels[1]) / 200
    return (20...45).contains(mean) ? [Sample(kind: Kind.skinTemp, t: t, value: mean)] : []
}

/// 0x53: a state byte, then text. Our ring: 1 = taken off, 3 = put on; 8 is rare and its meaning unknown.
private func wear(_ body: [UInt8], _ t: Int64) -> [Sample] {
    switch body.first {
    case 1: return [Sample(kind: Kind.worn, t: t, value: 0)]
    case 3: return [Sample(kind: Kind.worn, t: t, value: 1)]
    default: return []
    }
}

/// 0x43: a line of debug text. Our ring reports its charge as `batt: 87` among many other lines, so anything
/// that is not exactly that is left alone.
private func batteryLine(_ body: [UInt8], _ t: Int64) -> [Sample] {
    let padding: Set<UInt8> = [0x00, 0x0a, 0x0d]
    let line = body.prefix((body.lastIndex { !padding.contains($0) } ?? -1) + 1)
    let label = Array("batt: ".utf8)
    let digits = line.dropFirst(label.count)
    guard line.starts(with: label), (1...3).contains(digits.count),
          digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return [] }
    let percent = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    return percent <= 100 ? [Sample(kind: Kind.battery, t: t, value: Double(percent))] : []
}

/// 0x6f: a header byte, then one percentage per second. A 0xff at the end says the series goes on; it is not a
/// second of its own.
private func oxygen(_ body: [UInt8], _ t: Int64) -> [Sample] {
    var seconds = body.dropFirst()
    if seconds.last == 0xff { seconds.removeLast() }
    return zip(seconds, (0..<seconds.count).reversed()).compactMap { percent, secondsBefore in
        (50...100).contains(percent)
            ? Sample(kind: Kind.spo2, t: t - Int64(secondsBefore) * 1000, value: Double(percent)) : nil
    }
}

// MARK: - Sleep

/// 0x6a: heart rate in halves (byte 0), breaths a minute in eighths (byte 4), motion count (byte 6) and sleep
/// state (byte 7) for one window. The ring's own parser refuses a motion count from 120 up or a state outside
/// 0 to 2, and so do we.
private func sleepWindow(_ body: [UInt8], _ t: Int64) -> [Sample] {
    guard body.count >= 10, body[6] < 120, body[7] < 3 else { return [] }
    let rate = Double(body[0]) / 2, breath = Double(body[4]) / 8
    var out: [Sample] = []
    if (4...40).contains(breath) { out.append(Sample(kind: Kind.breath, t: t, value: breath)) }
    out.append(Sample(kind: Kind.sleepMotion, t: t, value: Double(body[6])))
    if (30...220).contains(rate) { out.append(Sample(kind: Kind.sleepHR, t: t, value: rate)) }
    return out
}

/// 0x76: start and end of the night as two ring timestamps, dated by their distance from the event's own unless
/// `time` knows better. The sample sits at the start and its value is the end, in Unix ms.
private func bedtime(_ body: [UInt8], _ t: Int64, _ ticks: Int64?, _ time: ((Int64) -> Int64)?) -> [Sample] {
    guard let ticks, body.count >= 8 else { return [] }
    let start = Int64(le32(body, 0)), end = Int64(le32(body, 4))
    let day: Int64 = 24 * 3600 * 10
    guard end > start, end - start < day else { return [] }
    let at = time ?? { t + ticksToMs($0 - ticks) }
    // A ring that was off for a day in between was not in bed all that time.
    guard at(end) > at(start), at(end) - at(start) < ticksToMs(day) else { return [] }
    return [Sample(kind: Kind.bedtime, t: at(start), value: Double(at(end)))]
}
