import SwiftUI

@main
struct HerdrApp: App {
    // The delegate owns the model: a notification button can launch the app before any view.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var model: AppModel { delegate.model }
    @Environment(\.scenePhase) private var phase

    init() {
        Diagnostics.note("launch")
        TerminalFont.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onChange(of: phase) { old, phase in
                    switch phase {
                    // Coming back from the background reconnects, however iOS gets there
                    // (often background → inactive → active). Face ID's own sheet makes the
                    // app inactive → active without leaving: the model ignores that, since it
                    // never went to the background.
                    case .active: Task { await model.becameActive() }
                    // iOS closes sockets in the background anyway; close them cleanly
                    // and forget the unlocked key, so the next visit asks for Face ID.
                    case .background: model.goneToBackground()
                    default: break
                    }
                }
                .task { await model.becameActive() }
                // Independent of connecting: the token is registered on each machine as it connects.
                .task { await model.setUpPush() }
                // The widgets and the Live Activity follow the list.
                .glanceUpdates(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.machines.isEmpty {
            NavigationStack { SetupView() }
        } else {
            InboxView()
        }
    }
}
