import ActivityKit
import HerdrKit
import SwiftUI
import WidgetKit

extension View {
    /// Keeps the widgets and the Live Activity in step with the list, and opens their links.
    func glanceUpdates(_ model: AppModel) -> some View { modifier(GlanceUpdates(model: model)) }
}

private struct GlanceUpdates: ViewModifier {
    let model: AppModel
    @Environment(\.scenePhase) private var phase
    @AppStorage(LiveActivities.enabledKey) private var enabled = true

    func body(content: Content) -> some View {
        content
            .onChange(of: model.rows, initial: true) {
                GlanceUpdater.shared.listChanged(model, foreground: phase == .active)
            }
            .onChange(of: phase) { _, phase in
                switch phase {
                // On the way out (inactive comes first): publish now, and start the Live Activity
                // while iOS still allows it; in the background it can only be updated.
                case .inactive: GlanceUpdater.shared.leaving(model, canStart: true)
                case .background: GlanceUpdater.shared.leaving(model, canStart: false)
                case .active: GlanceUpdater.shared.listChanged(model, foreground: true)
                @unknown default: break
                }
            }
            .onChange(of: enabled) { GlanceUpdater.shared.leaving(model, canStart: phase != .background) }
            .task { GlanceUpdater.shared.attach(model) }
            .onOpenURL { url in
                guard let link = GlanceLink(url) else { return }
                Task { await model.open(link) }
            }
    }
}

extension AppModel {
    /// Every agent on every machine that's there (not an offline machine's last snapshot), keyed
    /// as a push for it would be (`core/terminal`), so one agent seen from two machines counts once.
    var glanceAgents: [Glance.Agent] {
        boards.flatMap { host, board in
            presentItems(host, board).map { item in
                let address = item.terminal.address
                let key = item.terminal.machine != nil ? address : (coreName(for: host) ?? host) + "/" + address
                return Glance.Agent(key: key, item: item)
            }
        }
    }

    /// A widget's link: the inbox is where the app opens anyway; an agent opens its terminal.
    func open(_ link: GlanceLink) async {
        guard case .agent(let core, let terminal) = link else { return }
        await connectAll()
        func find() -> Row? {
            rows.first { coreName(for: $0.machine) == core && $0.item.terminal.address == terminal }
                ?? rows.first { $0.item.terminal.address == core + "/" + terminal }
        }
        _ = await waitUntil { find() != nil }
        if let row = find() { openRequest = row }
    }
}

/// Publishes the at-a-glance snapshot: to the App Group for the widgets, and to the Live Activity.
/// A burst of feed events makes one update (see `Glance.delay`); someone new waiting goes at once.
@MainActor
final class GlanceUpdater {
    static let shared = GlanceUpdater()

    private let store = GlanceStore()
    private let activities = LiveActivities()
    /// What was last published, to skip updates that change nothing.
    private var published: GlanceState?
    private var pending: Task<Void, Never>?
    private var attached = false

    func attach(_ model: AppModel) {
        guard !attached else { return }
        attached = true
        activities.onTokens = { [weak model] update, start in model?.activityTokensChanged(update: update, start: start) }
        activities.adopt()
    }

    func listChanged(_ model: AppModel, foreground: Bool) {
        guard Self.hasLoaded(model) else { return }
        let snapshot = Glance.snapshot(model.glanceAgents, now: .now)
        guard let delay = Glance.delay(from: published, to: snapshot.state) else {
            pending?.cancel()
            pending = nil
            return
        }
        // A debounce already waiting publishes whatever is newest when it fires, so a list that
        // keeps changing still updates every couple of seconds.
        if delay > .zero, pending != nil { return }
        pending?.cancel()
        pending = Task { [weak self, weak model] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, let model else { return }
            self.pending = nil
            await self.publish(Glance.snapshot(model.glanceAgents, now: .now), canStart: foreground)
        }
    }

    /// Leaving the front (or the setting changed): publish now, freshly timed, since the counts
    /// stop moving here until the app is back (the Mac's pushes take over the Live Activity).
    func leaving(_ model: AppModel, canStart: Bool) {
        pending?.cancel()
        pending = nil
        guard Self.hasLoaded(model) else { return }
        let snapshot = Glance.snapshot(model.glanceAgents, now: .now)
        Task { await publish(snapshot, canStart: canStart) }
    }

    /// Before any machine's list has arrived (a cold launch, or nothing reachable), the counts
    /// are unknown, not zero: keep what the widgets and the activity already show. With no
    /// machines at all, zero is the truth.
    private static func hasLoaded(_ model: AppModel) -> Bool {
        !model.boards.isEmpty || model.machines.isEmpty
    }

    private func publish(_ snapshot: GlanceSnapshot, canStart: Bool) async {
        let state = snapshot.state
        if state != published {
            store.save(snapshot)
            WidgetCenter.shared.reloadAllTimelines()
        }
        published = state
        await activities.sync(state, canStart: canStart)
    }
}

/// The one Herdr Live Activity: started while the app is in front with an agent waiting or
/// working, updated with the list, ended when all is quiet. Its push tokens go to the Macs.
@MainActor
final class LiveActivities {
    static let enabledKey = "liveActivity.enabled"
    var onTokens: ((String?, String?) -> Void)?

    private var activity: Activity<HerdrActivityAttributes>?
    private var updateToken: String?
    private var startToken: String?
    private var watching: Task<Void, Never>?
    private var startTokens: Task<Void, Never>?

    private var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    /// At launch: pick up an activity from the last run (and end any extras), and listen for the
    /// push-to-start token.
    func adopt() {
        let running = Activity<HerdrActivityAttributes>.activities.filter { [.active, .stale].contains($0.activityState) }
        if let first = running.first { watch(first) }
        for extra in running.dropFirst() {
            let id = extra.id
            Task { await Self.end(id, state: nil) }
        }
        startTokens = Task { [weak self] in
            for await data in Activity<HerdrActivityAttributes>.pushToStartTokenUpdates {
                guard let self else { return }
                self.startToken = TokenHex.encode(data)
                self.report()
            }
        }
    }

    func sync(_ state: GlanceState, canStart: Bool) async {
        let running = activity.map { [.active, .stale].contains($0.activityState) } ?? false
        let canStart = canStart && ActivityAuthorizationInfo().areActivitiesEnabled
        switch LiveActivityPlan.step(enabled: enabled, state: state, running: running, canStart: canStart) {
        case .start:
            do {
                let started = try Activity.request(attributes: HerdrActivityAttributes(),
                                                   content: ActivityContent(state: state, staleDate: state.staleDate),
                                                   pushType: .token)
                watch(started)
                Diagnostics.note("live activity: started")
            } catch {
                Diagnostics.note("live activity: couldn't start: \(error)")
            }
        case .update:
            if let id = activity?.id { await Self.update(id, state: state) }
        case .end:
            if let id = activity?.id { await Self.end(id, state: state) }
            forget()
            Diagnostics.note("live activity: ended")
        case .none:
            // Dismissed from the Lock Screen, or ended by iOS: let go of it and its token.
            if !running, activity != nil { forget() }
        }
    }

    // By id, off the main actor: an Activity can't be handed across actors.
    nonisolated private static func update(_ id: String, state: GlanceState) async {
        guard let activity = Activity<HerdrActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.update(ActivityContent(state: state, staleDate: state.staleDate))
    }

    nonisolated private static func end(_ id: String, state: GlanceState?) async {
        guard let activity = Activity<HerdrActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.end(state.map { ActivityContent(state: $0, staleDate: nil) }, dismissalPolicy: .immediate)
    }

    private func watch(_ activity: Activity<HerdrActivityAttributes>) {
        self.activity = activity
        watching?.cancel()
        watching = Task { [weak self] in
            for await data in activity.pushTokenUpdates {
                guard let self, self.activity?.id == activity.id else { return }
                self.updateToken = TokenHex.encode(data)
                self.report()
            }
        }
    }

    private func forget() {
        watching?.cancel()
        watching = nil
        activity = nil
        guard updateToken != nil else { return }
        updateToken = nil
        report()
    }

    private func report() { onTokens?(updateToken, startToken) }
}

/// The setting, in the machines menu (there's no settings screen yet).
struct LiveActivityToggle: View {
    @AppStorage(LiveActivities.enabledKey) private var enabled = true

    var body: some View {
        Toggle(isOn: $enabled) { Label("Live Activity", systemImage: "platter.filled.bottom.iphone") }
    }
}
