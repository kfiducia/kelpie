import HerdrKit
import Observation
import SwiftUI

/// Whether the app is showing the demo (`Demo`): a separate model, built only on purpose.
///
/// It is entered from the "Try the demo" button (after a confirmation) or by a launch switch
/// (`-KelpieDemo`, or `KELPIE_DEMO=1`), and never any other way. While it runs the real model is
/// paused (its connections closed, its key forgotten), and a launch with the switch never makes the
/// real model at all.
@MainActor @Observable
final class DemoSession {
    /// The demo's model while it runs; nil otherwise.
    private(set) var model: AppModel?
    /// Started by the launch switch: there is no real model to go back to.
    let launchedWithSwitch: Bool
    /// The real model held paused while the button-started demo runs.
    private weak var paused: AppModel?
    /// "Add a machine" was chosen inside the demo: once back in the real app, open the scanner.
    var addMachineAfterExit = false

    init(arguments: [String] = ProcessInfo.processInfo.arguments,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        launchedWithSwitch = Demo.requested(arguments: arguments, environment: environment)
        if launchedWithSwitch { model = AppModel.makeDemo() }
    }

    /// Said when a lock-screen button is used while the demo runs: nothing real is answered.
    static let notAnsweredNotice = "Nothing was answered: Kelpie was showing the demo. Leave the demo, then answer in the app."

    var canExit: Bool { model != nil && !launchedWithSwitch }

    /// Pauses `real` (nothing of it runs meanwhile) and starts the demo.
    func enter(leaving real: AppModel) {
        guard model == nil, !real.isDemo else { return }
        real.goneToBackground()
        paused = real
        model = AppModel.makeDemo()
    }

    /// Back to the real model, which the app picks up again as it comes to the front.
    /// The real model is held paused meanwhile and again here (backstop: whatever woke it during the demo,
    /// its key is forgotten before the app picks it up).
    func exit() {
        guard canExit, let demo = model else { return }
        demo.goneToBackground()
        paused?.ensurePaused()
        model = nil
        ModelDefaults.clearDemo()
    }
}

/// What the person is told before the demo starts, and the button that starts it.
private struct TryDemoDialog: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(DemoSession.self) private var demo
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Try the demo?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Start the demo") { demo.enter(leaving: model) }
                .accessibilityIdentifier("start-demo")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The demo shows made-up agents on made-up machines. It never connects to your machines, and you can leave it from the machines menu.")
        }
    }
}

extension View {
    func tryDemoDialog(isPresented: Binding<Bool>) -> some View {
        modifier(TryDemoDialog(isPresented: isPresented))
    }
}

/// The first row of the list while the demo runs: plain words that it isn't real.
struct DemoBanner: View {
    @Environment(DemoSession.self) private var demo

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "play.circle.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Demo").font(.headline)
                Text("Made-up agents. Nothing here is real or connected.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if demo.canExit {
                Button("Exit") { demo.exit() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("exit-demo")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("demo-banner")
    }
}
