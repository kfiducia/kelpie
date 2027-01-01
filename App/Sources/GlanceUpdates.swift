import ActivityKit
import HerdrKit
import SwiftUI
import WidgetKit

extension View {
    /// Keeps the widgets and the Live Activity in step with the list, and opens their links.
    /// Never for the demo: its made-up list must not reach the widgets or a Live Activity.
    @ViewBuilder func glanceUpdates(_ model: AppModel) -> some View {
        if model.isDemo { self } else { modifier(GlanceUpdates(model: model)) }
    }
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
            // A machine's list can arrive unchanged from before: publish on arrival all the same.
            .onChange(of: model.listedThisVisit) {
                GlanceUpdater.shared.listChanged(model, foreground: phase == .active)
            }
            .onChange(of: phase) { old, phase in
                switch phase {
                // On the way out (inactive comes first): publish now, and start the Live Activity
                // while iOS still allows it; in the background it can only be updated. On the way
                // back in, inactive must not publish: the lists are from before.
                case .inactive:
                    if old == .background { GlanceUpdater.shared.foregrounded(model) }
                    else { GlanceUpdater.shared.leaving(model, canStart: true) }
                case .background:
                    // May do nothing if the model has already dropped its lists (the two
                    // handlers run in no set order): the inactive step before it has published.
                    GlanceUpdater.shared.leaving(model, canStart: false)
                    GlanceUpdater.shared.backgrounded()
                case .active: GlanceUpdater.shared.cameToFront(model)
                @unknown default: break
                }
            }
            .onChange(of: enabled) { GlanceUpdater.shared.leaving(model, canStart: phase != .background) }
            .task { GlanceUpdater.shared.foregrounded(model) }
            .onOpenURL { url in
                if GlanceLink.isActivityTap(url) { GlanceUpdater.shared.activityTapped() }
                guard let link = GlanceLink(url) else { return }
                Task { await model.open(link) }
            }
    }
}

extension AppModel {
    /// Every agent on every machine that's there (not an offline machine's last snapshot), keyed
    /// as a push for it would be (`core/terminal`), so one agent seen from two machines counts once.
    var glanceAgents: [Glance.Agent] { glanceAgents(in: boards) }

    func glanceAgents(in boards: [String: AttentionBoard]) -> [Glance.Agent] {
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

    private let log = ActivityLogStore()
    /// What the activity shows has been looked at since the app was last in the background.
    private var looked = false
    private var lookedBefore = false
    private var comparing: Task<Void, Never>?
    /// Whether every machine had answered when `published` was: when that changes, publish again.
    private var publishedComplete = false
    /// What the widgets were last given.
    private var saved: GlanceState?
    /// A tap on the Live Activity whose link arrived before the look.
    private var tappedMs: UInt64?
    /// How long a look waits for every machine to answer.
    private static let settleLimit: Duration = .seconds(15)

    private static var nowMs: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    func attach(_ model: AppModel) {
        guard !attached else { return }
        attached = true
        activities.onTokens = { [weak model] update, start in model?.activityTokensChanged(update: update, start: start) }
        activities.onContent = { [weak self] shown in self?.contentChanged(shown) }
        activities.onPublished = { [log] step, state in
            log.append(.published(step: step, counts: .init(state), updatedMs: state.updatedMs), atMs: Self.nowMs)
        }
        activities.adopt()
    }

    /// First time in front this visit (launch, or back from the background): log what the activity
    /// shows before anything is published over it, then compare it with the machines' lists.
    func foregrounded(_ model: AppModel) {
        // Before `attach`, which dismisses the extras: the log is to show what was there.
        let found = looked ? [] : activities.found
        attach(model)
        guard !looked, UIApplication.shared.applicationState != .background else { return }
        looked = true
        log.append(.activities(found), atMs: Self.nowMs)
        var trigger: ActivityLog.Trigger = lookedBefore ? .foreground : .launch
        lookedBefore = true
        if let tapped = tappedMs, Self.nowMs <= tapped + 5000 { trigger = .island }
        tappedMs = nil
        published = nil
        let shown = activities.shown.map { record($0, trigger: trigger) }
        comparing?.cancel()
        comparing = shown.map { shown in
            Task { [weak self, weak model] in
                guard let self, let model else { return }
                await self.compare(model, with: shown)
            }
        }
    }

    /// The scene is active: whatever a push did to the activity meanwhile, publish over it again.
    func cameToFront(_ model: AppModel) {
        foregrounded(model)
        published = nil
        listChanged(model, foreground: true)
    }

    func backgrounded() {
        looked = false
        comparing?.cancel()
        comparing = nil
    }

    func activityTapped() {
        var entries = log.load()
        if entries.tagIslandTap(nowMs: Self.nowMs) { log.save(entries) } else { tappedMs = Self.nowMs }
    }

    private func record(_ shown: LiveActivities.Shown, trigger: ActivityLog.Trigger) -> ActivityLog.Shown {
        let source = ActivityLog.source(of: shown.state, publishedUpdatedMs: log.load().publishedUpdatedMs)
        let entry = ActivityLog.Shown(state: shown.state, stale: shown.stale, activityState: shown.activityState,
                                      source: source, trigger: trigger)
        log.append(.shown(entry), atMs: Self.nowMs)
        return entry
    }

    /// The activity's content changed while the app runs: logged when someone else wrote it.
    private func contentChanged(_ shown: LiveActivities.Shown) {
        let entries = log.load()
        guard ActivityLog.source(of: shown.state, publishedUpdatedMs: entries.publishedUpdatedMs) != .app,
              !entries.alreadyShown(shown.state) else { return }
        _ = record(shown, trigger: .whileRunning)
    }

    /// Waits for the machines to list their agents, then logs what was true and how that
    /// compares with what was shown.
    private func compare(_ model: AppModel, with shown: ActivityLog.Shown) async {
        let start = ContinuousClock.now
        await Self.waitForLists(model)
        // Left again before the lists were in: nothing to say.
        guard !Task.isCancelled else { return }
        let look = GlancePublish.look(machines: model.machines.map(\.host), answered: model.listedThisVisit)
        let truth = Self.answeredSnapshot(model).state
        let waited = (ContinuousClock.now - start).components
        let counts = ActivityLog.Counts(truth)
        log.append(.truth(.init(counts: counts, machines: model.machines.count - look.unreachable,
                                unreachable: look.unreachable, settled: look.settled,
                                waitedMs: UInt64(waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000))),
                   atMs: Self.nowMs)
        let result = ActivityLog.verdict(shown: shown.counts, truth: counts, settled: look.settled, unreachable: look.unreachable)
        let age = shown.ageMs(nowMs: Self.nowMs)
        log.append(.verdict(.init(result: result, shownAgeMs: age, source: shown.source)), atMs: Self.nowMs)
        Diagnostics.note("live activity: \(result.rawValue), shown needs \(shown.counts.needsYou) from \(shown.source.rawValue), "
                         + "\(age / 1000)s old, truth needs \(counts.needsYou)")
    }

    /// Until every machine has answered or failed, or the limit: a connect may still be running
    /// then (`ReconnectPolicy.connectLimit` is longer), and counts as unreachable.
    private static func waitForLists(_ model: AppModel) async {
        let deadline = ContinuousClock.now + settleLimit
        while !model.machines.allSatisfy({ model.listedThisVisit.contains($0.host) || model.failedThisVisit.contains($0.host) }) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// The counts of the machines that answered this visit, and nothing from before.
    private static func answeredSnapshot(_ model: AppModel) -> GlanceSnapshot {
        Glance.snapshot(model.glanceAgents(in: model.boards.filter { model.listedThisVisit.contains($0.key) }), now: .now)
    }

    func listChanged(_ model: AppModel, foreground: Bool) {
        foregrounded(model)
        guard Self.hasLoaded(model) else { return }
        if publishedComplete != Self.complete(model) { published = nil }
        let snapshot = Self.answeredSnapshot(model)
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
            await self.publish(model, canStart: foreground)
        }
    }

    /// Leaving the front (or the setting changed): publish now, freshly timed, since the counts
    /// stop moving here until the app is back (the Mac's pushes take over the Live Activity).
    func leaving(_ model: AppModel, canStart: Bool) {
        pending?.cancel()
        pending = nil
        // Switched off: end it, however little has loaded.
        if !LiveActivities.enabled { Task { await activities.sync(GlanceState(), canStart: false) } }
        guard Self.hasLoaded(model) else { return }
        Task { await publish(model, canStart: canStart) }
    }

    /// Before any machine's list has arrived (a cold launch, or nothing reachable), the counts
    /// are unknown, not zero: keep what the widgets and the activity already show. With no
    /// machines at all, zero is the truth.
    private static func hasLoaded(_ model: AppModel) -> Bool {
        !model.listedThisVisit.isEmpty || model.machines.isEmpty
    }

    private static func complete(_ model: AppModel) -> Bool {
        model.machines.allSatisfy { model.listedThisVisit.contains($0.host) }
    }

    /// The widgets keep a silent machine's last list, so its absence isn't written down as quiet.
    /// The activity, which pushes also write, gets only what answered (`GlancePublish`).
    private func publish(_ model: AppModel, canStart: Bool) async {
        let all = Glance.snapshot(model.glanceAgents, now: .now)
        if all.state != saved {
            saved = all.state
            store.save(all)
            WidgetCenter.shared.reloadAllTimelines()
        }
        let state = Self.answeredSnapshot(model).state
        published = state
        publishedComplete = Self.complete(model)
        // Extras and ended ones go before judging what's shown.
        await activities.reconcile()
        let published = log.load().publishedUpdatedMs
        let showing = activities.shown.map { shown in
            let source = ActivityLog.source(of: shown.state, publishedUpdatedMs: published)
            let age = ActivityLog.Shown(state: shown.state, stale: shown.stale, activityState: shown.activityState,
                                        source: source, trigger: .whileRunning).ageMs(nowMs: Self.nowMs)
            return GlancePublish.Showing(needsYou: shown.state.needsYou, source: source, ageMs: age)
        }
        switch GlancePublish.decide(state: state, machines: model.machines.map(\.host), answered: model.listedThisVisit,
                                    shown: showing) {
        case .keep: break
        case .publish(let mayEnd): await activities.sync(state, canStart: canStart, mayEnd: mayEnd)
        }
    }
}

/// The one Herdr Live Activity: started while the app is in front with an agent waiting or
/// working, updated with the list, ended when all is quiet. Its push tokens go to the Macs.
@MainActor
final class LiveActivities {
    static let enabledKey = "liveActivity.enabled"
    /// What an activity is showing.
    struct Shown {
        var state: GlanceState
        var stale: Bool
        var activityState: String
    }

    var onTokens: ((String?, String?) -> Void)?
    var onContent: ((Shown) -> Void)?
    /// The app's own start, update or end, just before it's asked of the system.
    var onPublished: ((String, GlanceState) -> Void)?

    private var activity: Activity<HerdrActivityAttributes>?
    private var updateToken: String?
    private var startToken: String?
    private var watching: Task<Void, Never>?
    private var startTokens: Task<Void, Never>?
    private var contents: Task<Void, Never>?
    private let starts = LiveActivityStarts()
    /// Being replaced: as good as ended, though the system may still call them active.
    private var retiring: Set<String> = []

    private static var nowMs: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// The running activity in use, if any.
    var shown: Shown? {
        guard let id = cleanup().keep,
              let current = Activity<HerdrActivityAttributes>.activities.first(where: { $0.id == id }) else { return nil }
        return Self.shown(current.content, state: current.activityState)
    }

    /// Every activity the system has, for the log.
    var found: [ActivityLog.Seen] {
        Activity<HerdrActivityAttributes>.activities.map {
            ActivityLog.Seen(activityID: $0.id, state: String(describing: $0.activityState),
                             ageMs: starts.ageMs($0.id, nowMs: Self.nowMs))
        }
    }

    private func cleanup() -> LiveActivityCleanup {
        let items = Activity<HerdrActivityAttributes>.activities.map { activity in
            let phase: LiveActivityCleanup.Phase = switch activity.activityState {
            case .active: .active
            case .stale: .stale
            case .ended: .ended
            case .dismissed: .dismissed
            default: .other
            }
            return LiveActivityCleanup.Item(id: activity.id, phase: retiring.contains(activity.id) ? .ended : phase,
                                            ageMs: starts.ageMs(activity.id, nowMs: Self.nowMs))
        }
        return LiveActivityCleanup.plan(items, watched: self.activity?.id)
    }

    private static func shown(_ content: ActivityContent<GlanceState>, state: ActivityState) -> Shown {
        let stale = state == .stale || content.staleDate.map { $0 <= .now } == true
        return Shown(state: content.state, stale: stale, activityState: String(describing: state))
    }

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// At launch: pick up an activity from the last run (and dismiss the others), and listen for
    /// the push-to-start token.
    func adopt() {
        let dismiss = follow()
        Task { await Self.dismiss(dismiss) }
        startTokens = Task { [weak self] in
            for await data in Activity<HerdrActivityAttributes>.pushToStartTokenUpdates {
                guard let self else { return }
                self.startToken = TokenHex.encode(data)
                self.report()
            }
        }
    }

    /// Only the app starts activities (the Macs can't, by push), but the system may hold more
    /// than the one being watched: one from before the app lost track of it, or one iOS ended
    /// that is still on the Lock Screen. Watches the one to keep and returns the rest.
    private func follow() -> [String] {
        let plan = cleanup()
        if let keep = plan.keep {
            if keep != activity?.id,
               let found = Activity<HerdrActivityAttributes>.activities.first(where: { $0.id == keep }) { watch(found) }
        } else if let activity, retiring.contains(activity.id) || ![.active, .stale].contains(activity.activityState) {
            // Dismissed from the Lock Screen, or ended by iOS: let go of it and its token.
            forget()
        }
        return plan.dismiss
    }

    /// Returns once the extras are gone, so a start that follows never stacks a second one.
    func reconcile() async {
        await Self.dismiss(follow())
    }

    func sync(_ state: GlanceState, canStart: Bool, mayEnd: Bool = true) async {
        await reconcile()
        // No await from here to `Activity.request`: two syncs must not both start one.
        let running = activity.map { [.active, .stale].contains($0.activityState) } ?? false
        let canStart = canStart && ActivityAuthorizationInfo().areActivitiesEnabled
        // Replaced only when truly in front: on the way out the start could come too late.
        let age = UIApplication.shared.applicationState == .active
            ? activity.flatMap { starts.ageMs($0.id, nowMs: Self.nowMs) } : nil
        switch LiveActivityPlan.step(enabled: Self.enabled, state: state, running: running, canStart: canStart, mayEnd: mayEnd,
                                     ageMs: age) {
        case .renew:
            guard let id = activity?.id else { return }
            // The new one first: if iOS refuses it, the old one stays.
            if start(state, replacing: id) {
                await Self.dismiss([id])
            } else {
                onPublished?("update", state)
                await Self.update(id, state: state)
            }
        case .start:
            _ = start(state)
        case .update:
            if let id = activity?.id {
                onPublished?("update", state)
                await Self.update(id, state: state)
            }
        case .end:
            if let id = activity?.id {
                onPublished?("end", state)
                await Self.end(id, state: state)
            }
            forget()
            Diagnostics.note("live activity: ended")
        case .none:
            break
        }
    }

    /// Asks for a new activity and watches it; `old` is retired only if iOS grants it.
    private func start(_ state: GlanceState, replacing old: String? = nil) -> Bool {
        do {
            let started = try Activity.request(attributes: HerdrActivityAttributes(),
                                               content: ActivityContent(state: state, staleDate: state.staleDate),
                                               pushType: .token)
            starts.record(started.id, atMs: Self.nowMs, existing: Activity<HerdrActivityAttributes>.activities.map(\.id))
            if let old {
                retiring.insert(old)
                // The old one's token goes with it; the new one's follows.
                forget()
            }
            watch(started)
            onPublished?("start", state)
            Diagnostics.note(old == nil ? "live activity: started" : "live activity: replaced an old one")
            return true
        } catch {
            Diagnostics.note("live activity: couldn't start: \(error)")
            return false
        }
    }

    nonisolated private static func dismiss(_ ids: [String]) async {
        for id in ids { await end(id, state: nil) }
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
        contents?.cancel()
        contents = Task { [weak self] in
            for await content in activity.contentUpdates {
                guard let self, self.activity?.id == activity.id else { return }
                self.onContent?(Self.shown(content, state: activity.activityState))
            }
        }
    }

    private func forget() {
        watching?.cancel()
        watching = nil
        contents?.cancel()
        contents = nil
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
