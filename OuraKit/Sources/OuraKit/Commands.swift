// The requests the app sends to the ring, as ready-to-write bytes.
// Every layout here comes from open_oura (`protocol.rs`), except the normal stream mode, which is in its
// Ring 3 Horizon cheat sheet. Numbers are little-endian throughout.

/// Ids and modes of the ring's measuring features (open_oura: `feature` and `feature_mode`).
public enum Feature {
    public static let daytimeHR: UInt8 = 0x02
    public static let exerciseHR: UInt8 = 0x03
    public static let spo2: UInt8 = 0x04
    public static let restingHR: UInt8 = 0x08
    /// REAL_STEPS in open_oura.
    public static let steps: UInt8 = 0x0b
    /// CVA_PPG_SAMPLER in open_oura.
    public static let ppgSampler: UInt8 = 0x0d

    // Modes
    /// The ring measures by itself while worn.
    public static let automatic: UInt8 = 1
    /// Measured on demand, for example during a workout.
    public static let requested: UInt8 = 2
    /// Streamed while connected (CONNECTED_LIVE in open_oura).
    public static let live: UInt8 = 3
}

public enum Req {
    // MARK: About the ring

    /// Answered by 0x09.
    public static let firmware: [UInt8] = [0x08, 0x03, 0x00, 0x00, 0x00]
    /// Answered by 0x0d, whose first byte is the percentage.
    public static let battery: [UInt8] = Packet.encode(0x0c, [])
    /// Product slot 0x08, answered by 0x19: a status byte, then ASCII padded with NULs.
    public static let serial = productSlot(0x08)
    /// Product slot 0x18, same shape of answer as the serial.
    public static let hardware = productSlot(0x18)

    private static func productSlot(_ slot: UInt8) -> [UInt8] { Packet.encode(0x18, [slot, 0x00, 0x10]) }

    // MARK: Authentication

    /// Asks for the 15-byte challenge.
    public static let authNonce: [UInt8] = Packet.encode(0x2f, [0x2b])

    /// Sends the challenge back, encrypted with the ring's key (16 bytes).
    public static func authenticate(_ enc: [UInt8]) -> [UInt8] { Packet.encode(0x2f, [0x2d] + enc) }

    /// Gives a freshly reset ring its 16-byte key.
    public static func setAuthKey(_ key: [UInt8]) -> [UInt8] { Packet.encode(0x24, key) }

    // MARK: Features

    public static func featureStatus(_ f: UInt8) -> [UInt8] { Packet.encode(0x2f, [0x20, f]) }

    public static func setFeatureMode(_ f: UInt8, _ mode: UInt8) -> [UInt8] { Packet.encode(0x2f, [0x22, f, mode]) }

    // MARK: History

    /// Registers for the event stream, which also makes the ring ask for a shorter connection interval
    /// (open_oura: about 15 ms instead of 30). Answered by 0x17.
    public static let streamFast: [UInt8] = Packet.encode(0x16, [0x02])
    /// Back to the normal connection. Answered by 0x17.
    public static let streamNormal: [UInt8] = Packet.encode(0x16, [0x00])

    /// Sets the ring's clock: UTC seconds as 64 bits, then the time zone in signed half hours.
    /// Answered by 0x13.
    public static func setClock(unixSeconds: Int64, zoneHalfHours: Int8) -> [UInt8] {
        let seconds = withUnsafeBytes(of: unixSeconds.littleEndian, Array.init)
        return Packet.encode(0x12, seconds + [UInt8(bitPattern: zoneHalfHours)])
    }

    /// Moves the newest events from the ring's memory into the history that can be fetched.
    /// Answered by 0x29.
    public static let flush: [UInt8] = Packet.encode(0x28, [0x00])

    /// Asks for up to `max` events of every type (flags -1) from ring time `cursor` on, in tenths of a second.
    /// Answered by the events, then a 0x11 summary.
    public static func fetchHistory(from cursor: UInt32, max: UInt8 = 255) -> [UInt8] {
        Packet.encode(0x10, le(cursor) + [max] + le(UInt32.max))
    }
}
