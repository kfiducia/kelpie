import SwiftUI

@main
struct HerdrApp: App {
    // The delegate owns the model: a notification button can launch the app before any view.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// The demo's model while the demo runs, else the real one (made only when asked for: a
    /// launch with the demo switch never makes it).
    private var model: AppModel { delegate.demo.model ?? delegate.model }
    @Environment(\.scenePhase) private var phase

    init() {
        Diagnostics.note("launch")
        StallWatch.start()
        TerminalFont.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(delegate.demo)
                // @AppStorage settings (font size, grouping, chat or terminal) follow the shown model's store.
                .defaultAppStorage(model.defaults)
                .onChange(of: phase) { old, phase in
                    Diagnostics.note("scene: \(old) → \(phase)")
                    switch phase {
                    // Coming back from the background reconnects, however iOS gets there
                    // (often background → inactive → active). Face ID's own sheet makes the
                    // app inactive → active without leaving: the model ignores that, since it
                    // never went to the background.
                    case .active: Task { await model.becameActive() }
                    // iOS closes sockets in the background anyway; close them cleanly
                    // and forget the unlocked key, so the next visit asks for Face ID.
                    case .background:
                        model.goneToBackground()
                        // The real model too, if it exists and isn't the one shown (the demo is up):
                        // nothing of it keeps its key.
                        if let real = delegate.existingModel, real !== model { real.ensurePaused() }
                    default: break
                    }
                }
                // Again when the model changes (entering or leaving the demo).
                .task(id: ObjectIdentifier(model)) { await model.becameActive() }
                // Independent of connecting: the token is registered on each machine as it connects.
                .task(id: ObjectIdentifier(model)) { await model.setUpPush() }
                // The widgets and the Live Activity follow the list.
                .glanceUpdates(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // A pairing started here keeps this screen up until it's done (the machine it adds would
        // otherwise swap in the list under it).
        if model.machines.isEmpty || model.pairing?.fromEmpty == true {
            NavigationStack { WelcomeView() }
        } else {
            InboxView()
        }
    }
}
