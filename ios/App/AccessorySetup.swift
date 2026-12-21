// Hands the ring to AccessorySetupKit, Apple's accessory setup. From iOS 26, only apps that set up
// their Bluetooth accessory this way are brought back for it after being swiped away in the app
// switcher (TN3115 note 5; Apple DTS on the developer forums, threads 806013 and 844477). Without
// it, a swipe-away stopped background syncing until the app was opened again.
//
// A ring paired before build 11 is moved over once ("migrated", ASMigrationDisplayItem) the first
// time the app opens on screen; iOS shows a short notice, or nothing at all on iOS 26.4 and later.
// A ring set up from scratch, or again, goes through the system's accessory sheet. CoreBluetooth
// still does all the talking to the ring, but no Bluetooth central may exist while a sheet is up,
// so the model takes its link down first and starts a new one afterwards. If the move doesn't
// finish, the app carries on with Bluetooth as before (its Bluetooth permission still works) and
// Ring, Advanced offers to set the ring up again.
//
// Nothing here runs in the simulator: pairing needs a real iPhone.
import UIKit
#if !targetEnvironment(simulator)
import AccessorySetupKit
import CoreBluetooth
import OuraKit
#endif

@MainActor
final class AccessorySetup {
    enum Outcome { case authorized(UUID), failed(String) }

    #if targetEnvironment(simulator)
    func isAuthorized(_ id: UUID) -> Bool { false }
    #else
    private var session: ASAccessorySession?
    private var active = false
    private var onActive: [() -> Void] = []
    private var attempt = UUID()
    private var migrationID: UUID?
    private var pending: ((Outcome) -> Void)?
    private var timeout: Task<Void, Never>?
    /// The accessory sheet is up. Nothing may use Bluetooth until it closes, so adding the ring is
    /// only reported then (until build 19 it was reported while the sheet still showed, and the
    /// app's own connection, started underneath it, timed out).
    private var sheetUp = false
    private var throughSheet = false
    private var added: UUID?
    private var problem: String?
    /// Old accessory IDs a `fresh` setup tried to remove; never returned unless the sheet adds one again.
    private var staleIDs: Set<UUID> = []
    private var removeFailed = false

    private var authorizedIDs: Set<UUID> {
        Set(session?.accessories.filter { $0.state == .authorized }.compactMap(\.bluetoothIdentifier) ?? [])
    }

    func isAuthorized(_ id: UUID) -> Bool { authorizedIDs.contains(id) }

    private var authorizedRing: UUID? {
        let ids = authorizedIDs
        if let migrationID { return ids.contains(migrationID) ? migrationID : nil }
        return ids.count == 1 ? ids.first : nil
    }

    /// Start the session (once) and run `then` when it is active.
    func whenActive(_ then: @escaping () -> Void) {
        if active { then(); return }
        onActive.append(then)
        guard session == nil else { return }
        let s = ASAccessorySession()
        session = s
        s.activate(on: .main) { [weak self, weak s] event in
            MainActor.assumeIsolated {
                guard let self, let s, self.session === s else { return }
                self.handle(event)
            }
        }
    }

    /// Move a ring paired before AccessorySetupKit over to it (once). Reports within about
    /// `seconds`, longer while iOS shows its notice.
    func migrate(ringID: UUID, within seconds: Double = 20, _ done: @escaping (Outcome) -> Void) {
        begin(done, seconds: seconds)
        migrationID = ringID
        let token = attempt
        whenActive { [weak self] in
            guard let self, token == self.attempt, self.pending != nil else { return }
            if self.authorizedIDs.contains(ringID) { self.finish(.authorized(ringID)); return }
            let item = ASMigrationDisplayItem(name: "Oura Ring", productImage: Self.image, descriptor: Self.descriptor)
            item.peripheralIdentifier = ringID
            self.session?.showPicker(for: [item]) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard self?.attempt == token else { return }
                    self?.pickerReturned(error)
                }
            }
        }
    }

    /// The system's accessory sheet: the ring must be nearby and not connected (it advertises then).
    /// `fresh`: first remove this phone's record of the ring (one copied over by a phone transfer, or
    /// made before the ring was reset), which has no working Bluetooth pairing behind it. The sheet
    /// doesn't offer a ring that is already set up.
    func setUp(fresh: Bool, replacing: UUID?, _ done: @escaping (Outcome) -> Void) {
        begin(done, seconds: 60)
        throughSheet = true
        let token = attempt
        whenActive { [weak self] in
            guard let self, self.attempt == token, self.pending != nil else { return }
            let old = self.session?.accessories ?? []
            self.staleIDs = Set(old.compactMap(\.bluetoothIdentifier))
            // Never remove unrelated accessories. After a restore a single
            // stale authorization may be all that is available.
            let prior = old.first { $0.bluetoothIdentifier == replacing && replacing != nil }
                ?? (replacing == nil && old.count == 1 ? old.first : nil)
            guard fresh, let prior, let session = self.session else { self.showSheet(); return }
            session.removeAccessory(prior) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.attempt == token, self.pending != nil else { return }
                    self.removeFailed = error != nil
                    try? await Task.sleep(for: .seconds(1))
                    guard self.attempt == token, self.pending != nil else { return }
                    self.showSheet()
                }
            }
        }
    }

    private func showSheet() {
        let token = attempt
        let descriptor = Self.descriptor
        descriptor.supportedOptions = .bluetoothPairingLE
        let item = ASPickerDisplayItem(name: "Oura Ring", productImage: Self.image, descriptor: descriptor)
        session?.showPicker(for: [item]) { [weak self] error in
            Task { @MainActor [weak self] in
                guard self?.attempt == token else { return }
                self?.pickerReturned(error)
            }
        }
    }

    private var freshAuthorizedRing: UUID? {
        if let added { return authorizedIDs.contains(added) ? added : nil }
        let newlyAuthorized = authorizedIDs.subtracting(staleIDs)
        return newlyAuthorized.count == 1 ? newlyAuthorized.first : nil
    }

    /// The sheet has closed: give iOS a moment to let go of the ring, then report.
    private func sheetClosed() {
        restartTimeout(6)
        let token = attempt
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.attempt == token, self.pending != nil, !self.sheetUp else { return }
            if let id = self.freshAuthorizedRing { self.finish(.authorized(id)) }
            else if let problem = self.problem { self.finish(.failed(problem)) }
            else {
                // The added-accessory event may still be on its way.
                try? await Task.sleep(for: .seconds(3))
                guard self.attempt == token, self.pending != nil, !self.sheetUp else { return }
                if let id = self.freshAuthorizedRing { self.finish(.authorized(id)) }
                else if self.removeFailed {
                    self.finish(.failed("couldn't remove the old ring record — remove it in Settings, Apps, Local Ring, and forget Oura Ring in Settings, Bluetooth"))
                }
                else { self.finish(.failed("the sheet closed before the ring was added")) }
            }
        }
    }

    private func begin(_ done: @escaping (Outcome) -> Void, seconds: Double) {
        pending = done
        attempt = UUID()
        migrationID = nil
        sheetUp = false
        throughSheet = false; added = nil; problem = nil; staleIDs = []; removeFailed = false
        restartTimeout(seconds)
    }

    private func restartTimeout(_ seconds: Double?) {
        timeout?.cancel()
        guard let seconds else { timeout = nil; return }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            if let id = self.throughSheet ? self.freshAuthorizedRing : self.authorizedRing {
                self.finish(.authorized(id))
            } else {
                self.finish(.failed("no answer from iOS in time"))
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        timeout?.cancel(); timeout = nil
        guard let done = pending else { return }
        pending = nil
        attempt = UUID()
        migrationID = nil
        throughSheet = false
        done(outcome)
    }

    private func pickerReturned(_ error: Error?) {
        guard pending != nil else { return }
        if let error {
            let code = (error as NSError).code
            if throughSheet, sheetUp { problem = "error \(code)"; return } // still showing: wait for it to close
            if let id = throughSheet ? freshAuthorizedRing : authorizedRing { finish(.authorized(id)) }
            else { finish(.failed("error \(code)")) }
            return
        }
        // With the sheet, its closing decides (this can be called as soon as it shows).
        if throughSheet { return }
        // The added-accessory event may come just after; give it a moment.
        if let id = authorizedRing { finish(.authorized(id)) } else { restartTimeout(5) }
    }

    private func handle(_ event: ASAccessoryEvent) {
        switch event.eventType {
        case .activated:
            active = true
            let waiting = onActive
            onActive = []
            waiting.forEach { $0() }
        case .accessoryAdded, .migrationComplete:
            guard pending != nil else { return }
            if throughSheet {
                added = event.accessory?.bluetoothIdentifier
                if !sheetUp { sheetClosed() }
            } else if let id = authorizedRing { finish(.authorized(id)) }
        case .accessoryRemoved, .accessoryChanged:
            break
        case .pickerDidPresent:
            sheetUp = true
            if pending != nil { restartTimeout(nil) } // the person is reading it: no deadline
        case .pickerDidDismiss:
            sheetUp = false
            if pending != nil { if throughSheet { sheetClosed() } else { restartTimeout(5) } }
        case .pickerSetupFailed:
            problem = "iOS couldn’t complete Bluetooth pairing"
        case .invalidated:
            active = false
            sheetUp = false
            session = nil
            onActive.removeAll()
            finish(.failed("session ended"))
        default: break
        }
    }

    /// The service the ring advertises plus its name: both listed in Info.plist, as AccessorySetupKit requires.
    private static var descriptor: ASDiscoveryDescriptor {
        let d = ASDiscoveryDescriptor()
        d.bluetoothServiceUUID = UUIDs.service
        d.bluetoothNameSubstring = "Oura"
        return d
    }

    /// A ring drawn for the sheet (transparent background, light and dark).
    private static let image: UIImage = {
        let size = CGSize(width: 180, height: 120)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let config = UIImage.SymbolConfiguration(pointSize: 84, weight: .light)
            guard let ring = UIImage(systemName: "circle.circle", withConfiguration: config)?
                .withTintColor(UIColor(red: 0.72, green: 0.58, blue: 0.36, alpha: 1), renderingMode: .alwaysOriginal) else { return }
            ring.draw(at: CGPoint(x: (size.width - ring.size.width) / 2, y: (size.height - ring.size.height) / 2))
        }
    }()
    #endif
}
