import AVFoundation
import HerdrKit
import SwiftUI
import UIKit
import VisionKit

/// First run, no machines: Add a machine (the scanner), then Try the demo.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(DemoSession.self) private var demo
    @State private var scanning = false
    @State private var byHand = false
    @State private var tryingDemo = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Kelpie").font(.largeTitle.bold())
                    Text("Your Herdr agents on this phone: what needs you, and a terminal when you want one.")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }
            Section {
                // The launch switch's demo has no way out, so nothing here could be added.
                if !demo.launchedWithSwitch {
                    Button { scanning = true } label: { Label("Add a machine", systemImage: "qrcode.viewfinder") }
                        .accessibilityIdentifier("add-machine")
                }
                Button { tryingDemo = true } label: { Label("Try the demo", systemImage: "play.circle") }
                    .accessibilityIdentifier("try-demo")
            } footer: {
                Text("On the machine, run kelpie-pair and scan the code it shows. No Herdr machine to hand? The demo runs the whole app on made-up agents.")
            }
            if !demo.launchedWithSwitch {
                Section {
                    Button("Enter by hand") { byHand = true }
                        .accessibilityIdentifier("enter-by-hand")
                } footer: {
                    Text("Add this phone's key to the machine's authorized_keys yourself, then type its address.")
                }
            }
        }
        .navigationTitle("Welcome")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $scanning) { AddMachineView() }
        .navigationDestination(isPresented: $byHand) { SetupView() }
        .tryDemoDialog(isPresented: $tryingDemo)
        // "Add a machine" from inside the demo left it: open the scanner here.
        .task(id: demo.addMachineAfterExit) {
            if demo.addMachineAfterExit {
                demo.addMachineAfterExit = false
                scanning = true
            }
        }
    }
}

/// The scanner screen: "On the machine, run kelpie-pair", the camera, Paste code, Enter by hand.
struct AddMachineView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Shown in a sheet (from the machines menu): a Close button.
    var showsClose = false
    @State private var camera = CameraAccess.current
    @State private var problem: String?
    @State private var copied = false
    @State private var byHand = false

    var body: some View {
        @Bindable var model = model
        List {
            Section {
                Text("On the machine, run kelpie-pair").font(.headline)
                Text("It shows a code. Point the camera at it, or copy it there and paste it here.")
                    .font(.callout).foregroundStyle(.secondary)
                Button {
                    UIPasteboard.general.string = PairingScreen.helperCommands
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy the commands to build it", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .accessibilityIdentifier("copy-pair-commands")
            } footer: {
                Text("In a checkout of the Kelpie source: \(PairingScreen.helperCommands.replacingOccurrences(of: "\n", with: ", then "))")
            }

            Section {
                scanner
                    .frame(height: 300)
                    .listRowInsets(EdgeInsets())
            }

            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }

            Section {
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in read(strings.first ?? "") }
                }
                .accessibilityIdentifier("paste-code")
                Button("Enter by hand") { byHand = true }
                    .accessibilityIdentifier("enter-by-hand")
            } footer: {
                Text("Enter by hand shows this phone's key to add to the machine's authorized_keys yourself.")
            }
        }
        .navigationTitle("Add a machine")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsClose { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .navigationDestination(isPresented: $byHand) { SetupView() }
        .navigationDestination(isPresented: Binding(get: { model.pairing != nil }, set: { if !$0 { model.closePairing() } })) {
            PairingView()
        }
        .task {
            if camera == .undetermined { camera = await CameraAccess.request() }
        }
    }

    @ViewBuilder private var scanner: some View {
        switch camera {
        case .allowed where QRScanner.canScan:
            // Paused while a code is being looked at, so one QR is read once.
            QRScanner(paused: model.pairing != nil) { read($0) }
                .accessibilityIdentifier("qr-scanner")
        case .allowed:
            unavailable("This device can't scan codes. Copy the code on the machine (kelpie-pair --text) and use Paste code.")
        case .undetermined:
            unavailable("Waiting for camera access...")
        case .denied:
            unavailable("Kelpie can't use the camera. Allow it in Settings, Kelpie, Camera, or copy the code on the machine (kelpie-pair --text) and use Paste code.")
        }
    }

    private func unavailable(_ words: String) -> some View {
        Text(words)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
    }

    private func read(_ text: String) {
        guard model.pairing == nil else { return }
        switch PairingScreen.read(text, now: Int(Date().timeIntervalSince1970)) {
        case .success(let code):
            problem = nil
            model.beginPairing(code)
        case .failure(let refusal):
            problem = refusal.message
        }
    }
}

/// Camera permission, as the scanner screen needs to know it.
enum CameraAccess: Equatable {
    case allowed, denied, undetermined

    static var current: CameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .allowed
        case .notDetermined: .undetermined
        default: .denied
        }
    }

    static func request() async -> CameraAccess {
        await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
    }
}

/// VisionKit's scanner, QR only, reacting only to strings that start `KELPIE-PAIR:`.
struct QRScanner: UIViewControllerRepresentable {
    var paused: Bool
    var found: (String) -> Void

    static var canScan: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                                recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.found = found
        if paused {
            if scanner.isScanning { scanner.stopScanning() }
        } else if !scanner.isScanning {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var found: (String) -> Void
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                // A stray QR does nothing.
                guard case .barcode(let code) = item, let text = code.payloadStringValue, PairingScreen.isCandidate(text) else { continue }
                found(text)
                return
            }
        }
    }
}

/// What will happen, the code to type, and how it ended.
struct PairingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let state = model.pairing {
                content(state)
            }
        }
        .navigationTitle("Pair")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.pairing?.isRunning == true)
        .onDisappear {
            // Leaving the screen before it's done cancels it (the machine takes that as declined).
            if model.pairing?.isRunning == true || model.pairing?.stage == .review { model.closePairing() }
        }
    }

    @ViewBuilder private func content(_ state: PairingState) -> some View {
        let code = state.code
        List {
            switch state.stage {
            case .review:
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let now = Int(context.date.timeIntervalSince1970)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(PairingScreen.question(code, now: now)).font(.headline)
                            Text(PairingScreen.gives(code)).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Button("Pair") { model.startPairing() }
                        .bold()
                        .accessibilityIdentifier("pair")
                    Button("Cancel", role: .cancel) { model.closePairing() }
                } footer: {
                    Text("This phone's public key goes to \(code.name), limited to Herdr (hc connect). Nothing is added until you type the code this phone shows next on the machine.")
                }
            case .askReplace(_, let message, _):
                Section { Text(message) }
                Section {
                    Button("Replace") { model.replaceAndContinue() }
                    Button("Cancel", role: .cancel) { model.declineReplace() }
                }
            case .working(let words):
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(words)
                    }
                    Button("Cancel", role: .cancel) { model.closePairing() }
                }
            case .confirm(let sas):
                Section {
                    VStack(spacing: 16) {
                        Text("Type this on the machine").font(.headline)
                        Text(PairingSAS.display(sas))
                            .font(.system(size: 56, weight: .bold, design: .monospaced))
                            .accessibilityIdentifier("pairing-sas")
                        Text(PairingScreen.typeThis(sas))
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } footer: {
                    Text("Only you can see this code. If kelpie-pair didn't ask for one, someone else may have used the code: cancel.")
                }
                Section {
                    Button("Cancel", role: .cancel) { model.closePairing() }
                }
            case .finishing:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Connecting to \(code.name) with this phone's key...")
                    }
                }
            case .finished(let message, let host, let connected):
                Section {
                    Label(message, systemImage: connected ? "checkmark.circle" : "exclamationmark.triangle")
                }
                if connected {
                    Section {
                        NavigationLink {
                            DiscoverView(via: host, showsDone: false)
                        } label: {
                            Label("Add the machines \(code.name) knows", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    } footer: {
                        Text("One code is enough: \(code.name) puts this phone's key on the machines it knows.")
                    }
                }
                Section {
                    Button("Done") { model.closePairing() }
                        .accessibilityIdentifier("pairing-done")
                }
            case .stopped(let message):
                Section {
                    Label(message, systemImage: "xmark.octagon")
                }
                Section {
                    Button("Done") { model.closePairing() }
                        .accessibilityIdentifier("pairing-done")
                }
            }
        }
    }
}
