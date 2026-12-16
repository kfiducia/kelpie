import Foundation

/// "N need you · N working · N done" across every machine: what the widgets and the Live
/// Activity show. Its JSON is the Live Activity's content-state, which the Mac's sender also
/// writes (keys exactly `needsYou`, `working`, `done`, `top`, `updatedMs`).
public struct GlanceState: Codable, Hashable, Sendable {
    public var needsYou: Int
    public var working: Int
    public var done: Int
    /// The most urgent waiting agent, at most `topLimit` characters. Only the phone fills it:
    /// Live Activity pushes aren't end-to-end encrypted, so the sender sends null.
    public var top: String?
    public var updatedMs: UInt64

    public static let topLimit = 60
    /// After this the counts may be wrong: the app is away and no push has said otherwise.
    public static let staleAfter: TimeInterval = 15 * 60

    public init(needsYou: Int = 0, working: Int = 0, done: Int = 0, top: String? = nil, updatedMs: UInt64 = 0) {
        self.needsYou = needsYou
        self.working = working
        self.done = done
        self.top = top
        self.updatedMs = updatedMs
    }

    /// Something worth a Live Activity: an agent waiting or working. Finished ones alone aren't.
    public var hasSomethingToShow: Bool { needsYou > 0 || working > 0 }

    /// The same counts and top agent, whenever each was taken.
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
        switch message.state {
        case "blocked":
            agents[key] = .needsYou
            // Keep the one the app picked; a new waiting agent only fills an empty slot.
            if top == nil {
                top = Glance.clip(message.title + ": " + message.shownText)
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
            return isMuted(t) || isSnoozed(t, now: now) ? nil : .needsYou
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
    public static func snapshot(_ agents: [Agent], now: Date) -> GlanceSnapshot {
        var out = GlanceSnapshot(updatedMs: UInt64(now.timeIntervalSince1970 * 1000))
        var waiting: [Agent] = []
        for agent in agents {
            guard let bucket = bucket(agent.item, now: now) else { continue }
            out.agents[agent.key] = bucket
            if bucket == .needsYou { waiting.append(agent) }
        }
        if let first = waiting.min(by: { ($0.item.terminal.statusMs ?? .max, $0.key) < ($1.item.terminal.statusMs ?? .max, $1.key) }) {
            let question = first.item.blocked?.status.msg ?? "Waiting on you"
            out.top = clip(first.item.terminal.displayName + ": " + question)
            out.topKey = first.key
        }
        return out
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
    public enum Step: Equatable, Sendable { case none, start, update, end }

    /// `canStart`: iOS only lets the app start one while it's in front.
    public static func step(enabled: Bool, state: GlanceState, running: Bool, canStart: Bool) -> Step {
        guard enabled, state.hasSomethingToShow else { return running ? .end : .none }
        if running { return .update }
        return canStart ? .start : .none
    }
}

/// The widgets' links into the app: `herdr://inbox`, or `herdr://agent?key=<core/terminal>`.
public enum GlanceLink: Equatable, Sendable {
    case inbox
    case agent(core: String, terminal: String)

    public static let scheme = "herdr"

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
