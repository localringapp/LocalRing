// A phone move is an in-person, two-way exchange. Both phones stay in Ring.
// No URL, clipboard, image file, network, or plaintext credential in either QR.
import AVFoundation
import CoreImage.CIFilterBuiltins
import LocalAuthentication
import OuraKit
import SwiftUI
import VisionKit

private struct TransferQR: View {
    let message: String
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured

    private var code: UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(message.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    var body: some View {
        if captured {
            Text("Stop screen sharing or recording to see the transfer code.")
        } else if phase == .active, let code {
            Image(uiImage: code).interpolation(.none).resizable().scaledToFit()
                .padding(Theme.Space.xl)
                .frame(maxWidth: 290)
                .background(.white, in: RoundedRectangle(cornerRadius: Theme.corner))
                .accessibilityLabel("Private transfer code for your other iPhone")
                .privacySensitive()
        } else {
            ProgressView().frame(height: 200)
        }
    }
}

private struct TransferScanner: UIViewControllerRepresentable {
    let receive: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(receive) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        Task { @MainActor [weak scanner, weak coordinator = context.coordinator] in
            do { try scanner?.startScanning() } catch { coordinator?.finish(nil) }
        }
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
        scanner.delegate = nil
        coordinator.receive = nil
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var receive: ((String?) -> Void)?
        init(_ receive: @escaping (String?) -> Void) { self.receive = receive }
        func finish(_ result: String?) {
            let callback = receive
            receive = nil
            callback?(result)
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                    scanner.stopScanning()
                    finish(text)
                    return
                }
            }
        }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish(nil)
        }
    }
}

struct MoveInSheet: View {
    var body: some View { TransferSheet(sending: false) }
}

struct MoveOutSheet: View {
    var body: some View { TransferSheet(sending: true) }
}

private struct TransferSheet: View {
    let sending: Bool
    @EnvironmentObject private var model: RingModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var receiver: PhoneTransfer.Receiver?
    @State private var request: String?
    @State private var reply: String?
    @State private var candidate: [UInt8]?
    @State private var imported = false
    @State private var scanning = false
    @State private var working = false
    @State private var problem: String?
    @State private var session = UUID()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.xl) {
                    if scanning {
                        Text("Point this iPhone at the code in Local Ring on your other iPhone.")
                        TransferScanner { value in
                            scanning = false
                            scanResult(value)
                        }
                        .frame(height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
                        Button("Stop scanning") { scanning = false }
                    } else if sending {
                        send
                    } else {
                        receive
                    }
                    if let problem {
                        Text(problem).font(.callout).foregroundStyle(Theme.warning)
                        if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                            Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                        }
                    }
                    if working { ProgressView() }
                    if !imported {
                        Text("Use both iPhones together with the latest version of Local Ring. Only the pairing key moves. History and settings stay on this phone. Keep the codes private.")
                            .font(.footnote).foregroundStyle(Theme.inkSecondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(Theme.Space.xxl)
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity)
            }
            .displayColumn()
            .background { ScreenBackground() }
            .navigationTitle(sending ? "Move to a new iPhone" : "Move to this iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(imported ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .tint(Theme.accent)
        .task(id: session) {
            if !sending && !imported { receiver = PhoneTransfer.Receiver() }
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            if !imported { reset() }
        }
        .onChange(of: phase) { _, new in if new == .background, !imported { reset() } }
        .onDisappear { receiver = nil; candidate = nil; request = nil; reply = nil; session = UUID() }
        .interactiveDismissDisabled(working)
    }

    @ViewBuilder private var send: some View {
        if let reply {
            Text("Scan this with your new iPhone").serifTitle(.title2)
            TransferQR(message: reply)
            Text("On the new iPhone, tap Scan reply and accept the transfer. Then pause this phone before connecting there.")
            primary("Pause this iPhone") { model.releaseRing(); dismiss() }
        } else if let request {
            Text("Check both screens").serifTitle(.title2)
            recipientLabel(request)
            Text("Only continue if the same letters and numbers appear on the new iPhone in your hand.")
            primary("They match • Verify and continue") { authorize(request) }
            Button("Scan again") { self.request = nil }
        } else {
            Text("Start on the new iPhone").serifTitle(.title2)
            Text("Open Local Ring there and choose Move from another iPhone. Scan the code it shows with this phone.")
            primary("Scan new iPhone") { scan() }
        }
    }

    @ViewBuilder private var receive: some View {
        if imported {
            Text(model.isPaired ? "Your ring is connected" : "Pairing key saved").serifTitle(.title2)
            if model.isPaired {
                Text("You can sync from this iPhone now.")
                primary("Done") { dismiss() }
            } else {
                Text("On the old phone, tap Pause this iPhone. Put the ring on its charger nearby. Choose it when iOS asks.")
                if let reason = model.connectError { Text(reason.summary).foregroundStyle(Theme.warning) }
                primary(model.busy ?? "Connect ring") { model.connectExisting() }
                if model.canReselect, model.connectError != nil {
                    Button("Choose my ring again") { model.connectExisting(chooseAgain: true) }
                        .disabled(model.busy != nil)
                }
            }
        } else if let candidate {
            Text("Use this pairing key?").serifTitle(.title2)
            Text(model.hasKey ? "The current key will be set aside under Earlier keys. Your history stays here." : "Local Ring will save it to the Keychain on this iPhone.")
            primary("Save pairing key") {
                guard model.acceptMove(candidate) else { problem = model.lastError ?? "Wait for the current sync to finish and try again."; return }
                self.candidate = nil
                receiver = nil
                imported = true
                problem = nil
            }
        } else if let receiver {
            Text("Show this to your old iPhone").serifTitle(.title2)
            Text("On that phone, open Local Ring → Advanced → Move to a new iPhone. Scan this code there and check the letters and numbers match.")
            TransferQR(message: receiver.request)
            recipientLabel(receiver.request)
            primary("Scan reply") { scan() }
        }
    }

    private func recipientLabel(_ request: String) -> some View {
        Text((try? PhoneTransfer.recipientLabel(request)) ?? "").font(.title3.monospaced().bold()).tracking(3)
    }

    private func primary(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Text(title).frame(maxWidth: .infinity) }
            .glassButton(prominent: true).controlSize(.large)
            .disabled(working || model.busy != nil)
    }

    private func scan() {
        problem = nil
        guard DataScannerViewController.isSupported else {
            problem = "This iPhone can't scan transfer codes. You can cancel and keep using your current phone."
            return
        }
        working = true
        let id = session
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard id == session else { return }
            working = false
            if granted && DataScannerViewController.isAvailable { scanning = true }
            else { problem = "Allow camera access in Settings and make sure the camera is available." }
        }
    }

    private func scanResult(_ text: String?) {
        guard let text else { problem = "The camera is unavailable. Try again."; return }
        do {
            if sending {
                _ = try PhoneTransfer.recipientLabel(text)
                request = text
            } else if let receiver {
                candidate = try receiver.open(text)
            }
        } catch { problem = "That code doesn't match this step. Scan the code on the other iPhone in Local Ring." }
    }

    private func authorize(_ request: String) {
        problem = nil
        working = true
        let id = session
        Task {
            defer { if id == session { working = false } }
            do {
                let verified = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                    localizedReason: "Allow the new iPhone to connect to your ring.")
                guard id == session, verified, !model.erasing, !model.needsEraseRetry, model.hasKey,
                      let key = try KeyStore.loadIfPresent() else { return }
                reply = try PhoneTransfer.response(to: request, key: key)
            } catch {
                if id == session { problem = "Couldn't verify the transfer. Make sure this iPhone has a passcode and try again." }
            }
        }
    }

    private func reset() {
        receiver = nil
        candidate = nil
        request = nil
        reply = nil
        working = false
        scanning = false
        problem = "The transfer ended. Start again with both phones together."
        session = UUID()
    }
}
