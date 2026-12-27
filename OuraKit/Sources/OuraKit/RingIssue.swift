import Foundation

/// Only these categories cross from Bluetooth, storage and the iOS picker
/// into the interface. Framework errors can include peripheral identifiers,
/// file paths and other details unsuitable for a feedback screenshot.
public enum RingIssue: Equatable, Sendable, CaseIterable {
    case cancelled, denied, inactive, staleRecord, off, unassigned, rejected, notFound, interrupted
    case storage, keychain, wrongRing, unsupported, incomplete, unknown

    public init(_ reason: String) {
        let m = reason.lowercased()
        func has(_ terms: String...) -> Bool { terms.contains { m.contains($0) } }
        if has("error 700", "connection cancelled") { self = .cancelled }
        else if has("error 750", "bluetooth permission") { self = .denied }
        else if has("error 550") { self = .inactive }
        else if has("couldn't remove the old ring record") { self = .staleRecord }
        else if has("bluetooth is unavailable", "bluetooth to power on") { self = .off }
        else if has("auth refused: ring is factory reset") { self = .unassigned }
        else if has("refused the key", "auth refused") { self = .rejected }
        else if has("keychain", "saved ring key", "randomness for a key") { self = .keychain }
        else if has("storage", "database", "sqlite", "disk is full") { self = .storage }
        else if has("choose your ring") { self = .wrongRing }
        else if has("no oura service", "characteristics missing") { self = .unsupported }
        else if has("error 200", "error 150", "sheet closed", "no ring found", "advertise",
                    "waiting for the connection", "no answer from ios", "connect failed") { self = .notFound }
        else if has("disconnected", "timed out", "no reply", "no auth reply", "no auth nonce",
                    "isn't connected", "no battery reply", "did not answer the clock") { self = .interrupted }
        else if has("sent no new events", "sync again to resume") { self = .incomplete }
        else { self = .unknown }
    }

    /// Its place in the list, for the connection record.
    public var place: Int { Self.allCases.firstIndex(of: self)! }
    public init?(place: Int) {
        guard Self.allCases.indices.contains(place) else { return nil }
        self = Self.allCases[place]
    }
}
