// Shared formatting for metrics. Pending values show a dash, never 0.
import Foundation
import OuraKit

enum Format {
    static func value(_ m: Metric, decimals: Int = 0) -> String {
        guard let v = m.value, v.isFinite else { return "–" }
        return v.formatted(.number.precision(.fractionLength(decimals)))
    }

    static func minutes(_ m: Metric) -> String {
        guard let v = m.value, v.isFinite else { return "–" }
        let mins = Int(v.rounded())
        return "\(mins / 60)h \(mins % 60)m"
    }

    /// Temperature in the user's units (°F where the region uses them). The ring reports °C.
    static func temperature(_ m: Metric) -> (metric: Metric, unit: String) {
        guard Locale.current.measurementSystem == .us else { return (m, "°C") }
        var f = m
        f.value = m.value.map { $0 * 9 / 5 + 32 }
        return (f, "°F")
    }

    /// A temperature difference (°C from the ring) with its sign, in the user's units: "+0.3°".
    static func deviation(_ celsius: Double) -> String {
        signed(Locale.current.measurementSystem == .us ? celsius * 9 / 5 : celsius) + "°"
    }

    /// A difference with its sign. It is rounded first so the sign matches the digits shown:
    /// −0.04 reads "0.0", not "−0.0".
    static func signed(_ d: Double, decimals: Int = 1) -> String {
        guard d.isFinite else { return "–" }
        let scale = pow(10, Double(decimals)), r = (d * scale).rounded() / scale
        return (r > 0 ? "+" : r < 0 ? "−" : "") + abs(r).formatted(.number.precision(.fractionLength(decimals)))
    }

    /// Metres as miles where the region uses them, else kilometres.
    static func distance(_ m: Metric) -> (metric: Metric, unit: String) {
        var out = m
        if Locale.current.measurementSystem == .us {
            out.value = m.value.map { $0 / 1609.344 }
            return (out, "mi")
        }
        out.value = m.value.map { $0 / 1000 }
        return (out, "km")
    }

    /// For tight spaces: "Now", "4 min ago", "2 h ago", "Mon", and past the last six days a date
    /// ("Dec 1"), since a weekday alone would read as this week's.
    static func short(_ d: Date?, now: Date = Date()) -> String {
        guard let d else { return "Not yet" }
        let s = now.timeIntervalSince(d)
        if s < 60 { return "Now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 { return "\(Int(s / 3600)) h ago" }
        if s < 6 * 86_400 { return d.formatted(.dateTime.weekday(.abbreviated)) }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }

    static func ago(_ d: Date?, now: Date = Date()) -> String {
        guard let d else { return "never" }
        if now.timeIntervalSince(d) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.dateTimeStyle = .named
        return f.localizedString(for: d, relativeTo: now)
    }
}

/// Keep these strings independent of the original BLE or filesystem error.
extension RingIssue {
    /// While a sync is still trying to connect.
    static let stillLooking = "Still looking for your ring. Some take a few minutes to answer. You can leave the app: it syncs by itself when the ring answers. Charging the ring usually brings it back at once."

    var offerSettings: Bool { [.denied, .staleRecord, .off].contains(self) }

    var title: String {
        switch self {
        case .cancelled: return "Pairing was cancelled"
        case .denied: return "Bluetooth access is off"
        case .inactive: return "Keep Local Ring open while pairing"
        case .staleRecord: return "The old ring is still saved"
        case .off: return "Bluetooth is turned off"
        case .unassigned: return "The ring has no pairing key"
        case .rejected: return "The ring didn’t accept this key"
        case .notFound: return "Your ring didn’t show up"
        case .interrupted: return "The connection dropped"
        case .keychain: return "The pairing key is unavailable"
        case .storage: return "Local Ring couldn’t save data"
        case .wrongRing: return "A different ring was selected"
        case .unsupported: return "Local Ring couldn’t recognize this accessory"
        case .incomplete: return "Some readings are still on the ring"
        case .unknown: return "Local Ring couldn’t finish"
        }
    }

    var guidance: String {
        switch self {
        case .cancelled: return "You can try again when your ring is on its charger."
        case .denied: return "Allow Bluetooth for Local Ring in Settings → Apps → Local Ring, then try again."
        case .inactive: return "iOS closed the pairing sheet. Stay in Local Ring while you try again."
        case .staleRecord: return "Only for a reset ring, remove its old accessory in Settings → Apps → Local Ring and its entry in Settings → Bluetooth."
        case .off: return "Turn on Bluetooth on this iPhone, then try again."
        case .unassigned: return "If this is your own unassigned ring, choose Set up a reset ring. You don’t need to reset it again."
        case .rejected: return "If you used Local Ring before, try Advanced → Earlier keys or move the pairing from your other iPhone. Don’t reset a working ring. You could lose unsynced readings."
        case .notFound: return "Local Ring keeps listening and syncs by itself when the ring answers. Readings stay on the ring until then. Charging the ring next to this iPhone usually brings it back at once."
        case .interrupted: return "Keep the ring nearby and try again with the saved key. If setup never finished on an unassigned ring, choose the reset-ring option."
        case .storage: return "Unlock this iPhone and check free space in Settings → General → iPhone Storage. Retry before removing the app or changing the pairing."
        case .keychain: return "Unlock this iPhone and try again. Don’t reset your ring or remove the app."
        case .wrongRing: return "Choose the ring already paired with this iPhone."
        case .unsupported: return "This beta supports Oura Ring 4. Check which ring you selected."
        case .incomplete: return "Keep your ring close and sync again to pick up remaining readings."
        case .unknown: return "Keep the ring next to your unlocked iPhone and try again. If this keeps happening, report which step failed in TestFlight."
        }
    }

    var summary: String { title + ". " + guidance }
}
