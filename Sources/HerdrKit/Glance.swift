import Foundation

/// "N need you · N working · N done" across every machine: what the widgets and the Live
/// Activity show. Its JSON is the Live Activity's content-state, which the Mac's sender also
/// writes (keys `needsYou`, `working`, `done`, `top`, `updatedMs`). A push through the relay adds
/// `src` and `sentMs`; the app's own updates have neither.
public struct GlanceState: Codable, Hashable, Sendable {
    public var needsYou: Int
    public var working: Int
    public var done: Int
    /// The most urgent waiting agent, at most `topLimit` characters. Only the phone fills it:
    /// Live Activity pushes aren't end-to-end encrypted, so the sender sends null.
    public var top: String?
    public var updatedMs: UInt64
    /// Who put a pushed state together: "sum" (the relay, over the Macs) or "mac" (one sender).
    public var src: String?
    /// When the relay sent it, its clock.
    public var sentMs: UInt64?

    public static let topLimit = 60
    /// After this the counts may be wrong: the app is away and no push has said otherwise.
    public static let staleAfter: TimeInterval = 15 * 60

    public init(needsYou: Int = 0, working: Int = 0, done: Int = 0, top: String? = nil, updatedMs: UInt64 = 0,
                src: String? = nil, sentMs: UInt64? = nil) {
        self.needsYou = needsYou
        self.working = working
        self.done = done
        self.top = top
        self.updatedMs = updatedMs
        self.src = src
        self.sentMs = sentMs
    }

    /// Something worth a Live Activity: an agent waiting or working. Finished ones alone aren't.
    public var hasSomethingToShow: Bool { needsYou > 0 || working > 0 }

    /// The same counts and top agent, whenever each was taken and whoever said so.
    public func sameContent(as other: GlanceState) -> Bool {
        needsYou == other.needsYou && working == other.working && done == other.done && top == other.top
    }

    public var updated: Date { Date(timeIntervalSince1970: TimeInterval(updatedMs) / 1000) }
    public var staleDate: Date { updated.addingTimeInterval(Self.staleAfter) }
    public func isStale(now: Date) -> Bool { updatedMs == 0 || now >= staleDate }
}

/// What the app shares with its widgets and notification extension (in the App Group): the
/// counted agents by key, so a push for one agent can move just that agent.
public struct GlanceSnapshot: Codable, Equatable, Sendable {
    public enum Bucket: String, Codable, Sendable { case needsYou, working, done }

    /// Every counted agent, `core/terminal` → where it's counted.
    public var agents: [String: Bucket]
    public var top: String?
    /// The top agent's key, for the widget's link straight to it.
    public var topKey: String?
    public var updatedMs: UInt64

    public init(agents: [String: Bucket] = [:], top: String? = nil, topKey: String? = nil, updatedMs: UInt64 = 0) {
        self.agents = agents
        self.top = top
        self.topKey = topKey
        self.updatedMs = updatedMs
    }

    public var state: GlanceState {
        var s = GlanceState(top: top, updatedMs: updatedMs)
        for bucket in agents.values {
            switch bucket {
            case .needsYou: s.needsYou += 1
            case .working: s.working += 1
            case .done: s.done += 1
            }
        }
        return s
    }

    /// A decrypted push moves its one agent (the notification extension, while the app is away).
    /// The sender already leaves out muted agents, and snoozed ones unless blocked.
    public mutating func apply(_ message: PushMessage, nowMs: UInt64) {
        let key = message.core + "/" + message.terminal
        // An agent standing by a herdr-ask finished its turn ("done"), but it needs you: counted
        // so, as the app and the Live Activity count it.
        let ask = message.state == "done" ? message.ask.flatMap { $0.isEmpty ? nil : $0 } : nil
        switch message.state {
        case "blocked", "done" where ask != nil:
            agents[key] = .needsYou
            // Keep the one the app picked; a new waiting agent only fills an empty slot. The top
            // agent's own push brings its current question (a herdr-ask after a dialog, say).
            if top == nil || topKey == key {
                top = Glance.clip(message.title + ": " + (ask ?? message.shownText))
                topKey = key
            }
        case "done":
            agents[key] = .done
            if topKey == key { top = nil; topKey = nil }
        case "error":
            agents[key] = nil
            if topKey == key { top = nil; topKey = nil }
        default:
            return
        }
        updatedMs = nowMs
    }
}

/// Counting agents for the glance. The labels are read here rather than from the board, so this
/// stays the same rule as the Mac's sender (see the shared contract):
/// - needs you: blocked (the terminal or a sub-agent), not muted (`herdr.mute=1`) and not snoozed;
/// - working: the terminal's own status word;
/// - done: stopped on a turn nobody has looked at (`herdr.seen`), or without that label the word "done";
/// - a snooze (`fleet.snooze`, epoch ms in the future) never hides a blocked agent.
public enum Glance {
    public struct Agent: Sendable {
        /// `core/terminal`: the same key a push for it makes.
        public var key: String
        public var item: AttentionItem
        public init(key: String, item: AttentionItem) {
            self.key = key
            self.item = item
        }
    }

    public static func isMuted(_ t: Terminal) -> Bool { t.labels["herdr.mute"] == "1" }

    public static func isSnoozed(_ t: Terminal, now: Date) -> Bool {
        guard t.blockedRecords.isEmpty, let text = t.labels["fleet.snooze"], let until = UInt64(text) else { return false }
        return Double(until) > now.timeIntervalSince1970 * 1000
    }

    public static func bucket(_ item: AttentionItem, now: Date) -> GlanceSnapshot.Bucket? {
        let t = item.terminal
        guard t.state == "live" else { return nil }
        if item.attention == .needsYou {
            // An ask the agent stands by is never hidden by a snooze, as the Mac's sender
            // counts it; only a mute keeps it off (push.rs `count_where`).
            let snoozed = item.ask == nil && isSnoozed(t, now: now)
            return isMuted(t) || snoozed ? nil : .needsYou
        }
        switch t.status?.state {
        case "working": return .working
        case nil, "error": return nil
        // Done only until someone looks: once a client shares `herdr.seen`, the turn decides
        // whatever the word (the Mac's `finished_unseen`); without it, the core's "done".
        case let word?:
            return AgentLabels.finishedUnseen(t.labels, turn: t.turn) ?? (word == "done") ? .done : nil
        }
    }

    /// The snapshot for every agent on every machine. The top agent is the one waiting longest.
    /// Two machines can report the same key and disagree: the most urgent report counts
    /// (needs you, then working, then done), in whatever order they come.
    public static func snapshot(_ agents: [Agent], now: Date) -> GlanceSnapshot {
        var out = GlanceSnapshot(updatedMs: UInt64(now.timeIntervalSince1970 * 1000))
        var waiting: [(since: UInt64, key: String, line: String)] = []
        for agent in agents {
            guard let bucket = bucket(agent.item, now: now) else { continue }
            if (out.agents[agent.key].map(urgency) ?? 0) < urgency(bucket) { out.agents[agent.key] = bucket }
            if bucket == .needsYou {
                let question = agent.item.ask?.text ?? agent.item.blocked?.status.msg ?? "Waiting on you"
                waiting.append((agent.item.terminal.statusMs ?? .max, agent.key, agent.item.terminal.displayName + ": " + question))
            }
        }
        if let first = waiting.min(by: { ($0.since, $0.key, $0.line) < ($1.since, $1.key, $1.line) }) {
            out.top = clip(first.line)
            out.topKey = first.key
        }
        return out
    }

    private static func urgency(_ bucket: GlanceSnapshot.Bucket) -> Int {
        switch bucket {
        case .needsYou: 3
        case .working: 2
        case .done: 1
        }
    }

    /// One line, at most `GlanceState.topLimit` characters, "…" if cut.
    public static func clip(_ text: String, limit: Int = GlanceState.topLimit) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)) + "…"
    }

    /// How long to wait before publishing `new`: nil when nothing changed since `old` (what was
    /// last published), zero when it should go out now (the first one, or someone new waiting),
    /// else a short debounce so a burst of feed events makes one update.
    public static func delay(from old: GlanceState?, to new: GlanceState, debounce: Duration = .seconds(2)) -> Duration? {
        guard let old else { return .zero }
        if new.sameContent(as: old) { return nil }
        if new.needsYou > old.needsYou { return .zero }
        return debounce
    }
}

/// What to do with the Live Activity for a new glance.
public enum LiveActivityPlan {
    /// `renew`: end the running one and start a fresh one.
    public enum Step: Equatable, Sendable { case none, start, update, end, renew }

    /// iOS ends an activity after about 8 hours: replace it a little before, while the app can.
    public static let renewAfterMs: UInt64 = 15 * 30 * 60 * 1000 // 7.5 hours

    /// `canStart`: iOS only lets the app start one while it's in front.
    /// `mayEnd` false: not every machine has answered, so nothing to show isn't proof of quiet.
    /// `ageMs`: of the running one, if known and it may be replaced now.
    public static func step(enabled: Bool, state: GlanceState, running: Bool, canStart: Bool, mayEnd: Bool = true,
                            ageMs: UInt64? = nil) -> Step {
        guard enabled else { return running ? .end : .none }
        guard state.hasSomethingToShow else { return running ? (mayEnd ? .end : .update) : .none }
        if running { return canStart && (ageMs ?? 0) >= renewAfterMs ? .renew : .update }
        return canStart ? .start : .none
    }
}

/// What the app may tell the Live Activity while only some machines have answered since it came
/// back. It speaks for those that answered, never from a list from before (a push knows better).
public enum GlancePublish {
    public enum Decision: Equatable, Sendable {
        /// Nothing is known well enough: leave what the activity shows.
        case keep
        /// Publish the answering machines' state; `mayEnd` only once every machine answered.
        case publish(mayEnd: Bool)
    }

    /// What the running activity says, who wrote it and how long ago.
    public struct Showing: Equatable, Sendable {
        public var needsYou: Int
        public var source: ActivityLog.Source
        public var ageMs: UInt64

        public init(needsYou: Int, source: ActivityLog.Source, ageMs: UInt64) {
            self.needsYou = needsYou
            self.source = source
            self.ageMs = ageMs
        }
    }

    /// A push this recent still speaks for a machine that hasn't answered: the relay repeats an
    /// unchanged sum every 10 minutes (its `GLANCE_REFRESH_MS`), plus slack.
    public static let pushFreshMs: UInt64 = 12 * 60 * 1000

    /// `state`: counted from the machines that answered alone. `shown`: nil with none running.
    public static func decide(state: GlanceState, machines: [String], answered: Set<String>, shown: Showing?) -> Decision {
        let silent = machines.filter { !answered.contains($0) }.count
        if silent == 0 { return .publish(mayEnd: true) }
        guard silent < machines.count else { return .keep }
        let waiting = shown?.needsYou ?? 0
        // The waiting one may be on a silent machine: a fresh push's "needs you" is not lowered.
        // Left as it is, not republished with its count, which would pass it off as the app's own.
        if let shown, shown.source != .app, shown.ageMs <= pushFreshMs, waiting > 0, state.needsYou <= waiting { return .keep }
        // With nothing to show, the silent ones may still have work: only take back a "needs you".
        if state.hasSomethingToShow || waiting > 0 { return .publish(mayEnd: false) }
        return .keep
    }

    /// When a look stops waiting: machines still silent count as unreachable, and what the others
    /// said is judged (`ActivityLog.verdict`). Not settled only if nobody at all answered.
    public static func look(machines: [String], answered: Set<String>) -> (settled: Bool, unreachable: Int) {
        let silent = machines.filter { !answered.contains($0) }.count
        return (machines.isEmpty || silent < machines.count, silent)
    }
}

/// The widgets' links into the app: `herdr://inbox`, or `herdr://agent?key=<core/terminal>`.
/// The Live Activity's is `herdr://inbox?from=activity`: still the inbox, but the app can tell.
public enum GlanceLink: Equatable, Sendable {
    case inbox
    case agent(core: String, terminal: String)

    public static let scheme = "herdr"

    /// What a tap on the Live Activity (island or Lock Screen) opens.
    public static let activityURL = URL(string: "herdr://inbox?from=activity")!

    public static func isActivityTap(_ url: URL) -> Bool {
        GlanceLink(url) == .inbox
            && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "from", value: "activity")) == true
    }

    public var url: URL {
        switch self {
        case .inbox:
            return URL(string: "herdr://inbox")!
        case .agent(let core, let terminal):
            var c = URLComponents()
            c.scheme = Self.scheme
            c.host = "agent"
            c.queryItems = [URLQueryItem(name: "key", value: core + "/" + terminal)]
            return c.url ?? URL(string: "herdr://inbox")!
        }
    }

    /// The link for a snapshot key (`core/terminal`; the terminal is what follows the core's name).
    public static func agent(key: String) -> GlanceLink {
        guard let slash = key.firstIndex(of: "/") else { return .inbox }
        return .agent(core: String(key[..<slash]), terminal: String(key[key.index(after: slash)...]))
    }

    public init?(_ url: URL) {
        guard url.scheme == Self.scheme else { return nil }
        switch url.host {
        case "inbox": self = .inbox
        case "agent":
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "key" }?.value
            guard let key, case .agent(let core, let terminal) = Self.agent(key: key), !core.isEmpty, !terminal.isEmpty else { return nil }
            self = .agent(core: core, terminal: terminal)
        default: return nil
        }
    }
}

/// The snapshot in the App Group's defaults. Small and synchronous: the notification extension
/// reads and writes it per push.
public struct GlanceStore: @unchecked Sendable {
    public static let appGroup = "group.com.kfiducia.kelpie"
    static let key = "glance.v1"
    let defaults: UserDefaults?

    public init(suiteName: String = GlanceStore.appGroup) {
        defaults = UserDefaults(suiteName: suiteName)
    }

    public func load() -> GlanceSnapshot? {
        guard let data = defaults?.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(GlanceSnapshot.self, from: data)
    }

    public func save(_ snapshot: GlanceSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults?.set(data, forKey: Self.key)
    }
}

/// APNs and ActivityKit tokens are bytes; the Macs want them as lowercase hex.
public enum TokenHex {
    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
