import SwiftUI

/// Available before any system permission and from the Ring tab.
struct DataPrivacy: View {
    @EnvironmentObject private var model: RingModel
    @State private var confirmErase = false

    var body: some View {
        List {
            Section {
                Label("Stored on this iPhone", systemImage: "lock.iphone").font(.headline)
                Text("Local Ring connects directly over Bluetooth. Your readings, settings and estimates are processed here. Local Ring has no account, server, ads or tracking. The developer cannot see your readings or restore them for you.")
                Text("Pairing an unassigned ring saves a new key. Sync updates the ring’s clock and can turn on steps, heart rate and blood oxygen sensing. These settings can affect battery life and other apps.")
                Text("Local Ring excludes its history and profile from iPhone backups. The pairing key stays in this iPhone’s Keychain. If you change phones, use Advanced → Move to a new iPhone before giving up the old one. Only the pairing key transfers.")
                if model.legacyCopies {
                    Text("An older version used a shared folder. Local Ring has stopped updating it. Check Files for previous copies and remove any you no longer need.")
                        .foregroundStyle(Theme.warning)
                }
            } header: { SettingsHeader("Storage") }
            .panelRows()

            Section {
                Text("Activity by app is a one-time view of shared steps and active energy. It reads seven days and discards results when you leave. Connecting Apple Health separately lets Local Ring save the types you allow for activity totals, Watch comparisons and workouts. It does not write to Health. Apple manages any syncing of your original Health records separately.")
                Text("Motion & Fitness helps exclude riding and driving from steps. Route recording is a separate choice. It can use background location to record suspected bicycle rides. Detection can make mistakes. You can view the outline offline. Loading a map can send the area shown to Apple Maps.")
                Text("Camera access is only for scanning a transfer code in Local Ring. No photos are saved. You verify the transfer on your old phone with Face ID, Touch ID or your passcode.")
                Text("Widgets read a limited summary in local shared storage. Choose what appears under Ring → Today screen. Anyone who can see an unlocked Home or Lock Screen may see your widgets.")
            } header: { SettingsHeader("Your choices") }
            .panelRows()

            Section {
                Text("Local history stays until you remove it. Under Ring, disconnect Health to remove imported readings and adjustments, or delete saved routes and motion. Turn off permissions in iPhone Settings. Changes here do not delete your originals in Apple Health.")
                Text("Deleting Local Ring removes its app data from this iPhone. Offloading keeps data. Keychain items can survive deletion. Previous exports, feedback and records written by earlier versions of Local Ring to Health are separate.")
                Button("Open iPhone Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            } header: { SettingsHeader("Control your data") }
            .panelRows()

            Section {
                Text("If you installed Local Ring through TestFlight, Apple shares crash reports, basic usage and any feedback you send with the developer. If you built it from source, nothing is sent. Leave personal readings, transfer codes, routes and private screenshots out of feedback and public reports.")
                Text("Local Ring keeps a short connection record: when it looked for your ring, signal strength, ring battery and error codes. It has no health readings or keys. It stays on this iPhone unless you share it from Advanced.")
                Text("Local Ring is an independent wellness app for adults. Measurements and scores are estimates. Don’t use them to make medical decisions.")
            } header: { SettingsHeader("Feedback and crash reports") }
            .panelRows()

            Section {
                Text("Changing phones? Move the pairing first. If you erase the only key, you may need to reset the ring and lose unsynced readings.")
                Button("Erase Local Ring data on this iPhone", role: .destructive) { confirmErase = true }
                    .disabled(!model.canErase)
                    .alert("Erase Local Ring on this iPhone?", isPresented: $confirmErase) {
                        Button("Erase data and pairing keys", role: .destructive) {
                            Task { await model.eraseFromPhone() }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This permanently deletes your local history, profile, routes, Health copies and all pairing keys. Losing the only key can require a factory reset. Your ring, Apple Health and previous exports are unchanged.")
                    }
                if let message = model.eraseNotice {
                    Text(message).foregroundStyle(Theme.warning)
                }
                if model.erasing { ProgressView("Erasing local data…") }
                else if !model.canErase { Text("Wait for the current task to finish to erase your data.") }
            } header: { SettingsHeader("Erase local data") }
            .panelRows()
        }
        .font(.callout)
        .settingsPage()
        .navigationTitle("Data & Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Never let a key left over from a partially completed erase be used
/// for setup, sync or a transfer. Retry requires owner verification again.
struct EraseRecoveryView: View {
    @EnvironmentObject private var model: RingModel

    var body: some View {
        ContentUnavailableView {
            Label("Finish erasing Local Ring", systemImage: "lock.iphone")
        } description: {
            Text("Local history was erased. Pairing keys or old files may still be on this iPhone. Verify again to finish removing them before setup.")
        } actions: {
            if model.erasing {
                ProgressView()
            } else {
                Button("Finish erasing", role: .destructive) {
                    Task { await model.eraseFromPhone() }
                }
                .disabled(!model.canErase)
            }
        }
        .displayColumn()
        .background { ScreenBackground() }
    }
}
