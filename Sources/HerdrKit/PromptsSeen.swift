import Foundation

/// Which waiting prompts the person has already seen, for the slide-in banner that announces
/// another agent needing you while you're in a terminal.
///
/// The banner is news, not a reminder: it announces a prompt once, and only one that came up
/// while the app was in front with the list loaded. A prompt counts as seen when
/// - it was already waiting when the list loaded (`insert` the snapshot's prompts),
/// - the banner showed it,
/// - its agent was opened (terminal or chat), or
/// - the list showed it while the app was in front.
///
/// A prompt leaves the set the moment a live list of its agent's machine shows it no longer
/// waiting (`prune`), so the same dialog asked again is news again. The app keeps the set
/// across launches.
public struct PromptsSeen: Equatable, Sendable {
    /// Each seen prompt, with when it was last known waiting: marked seen, or a current list
    /// showing it waiting (ms since 1970).
    public private(set) var times: [String: UInt64]
    public var keys: Set<String> { Set(times.keys) }

    /// A key no live list can judge (its machine asleep, gone, removed) is dropped after this.
    public static let maxAgeMs: UInt64 = 7 * 24 * 60 * 60 * 1000

    public init(times: [String: UInt64] = [:]) {
        self.times = times
    }

    /// These, all seen at `nowMs`.
    public init(_ keys: Set<String>, at nowMs: UInt64) {
        times = Dictionary(uniqueKeysWithValues: keys.map { ($0, nowMs) })
    }

    /// One prompt, for "seen": the agent (`Reach.key`), its turn and which dialog: the blocked
    /// record, its kind and its message (two dialogs in one turn differ there). Not the
    /// status time: an agent republishing the same status isn't a new prompt.
    ///
    /// A row waiting with no blocked record (a standing herdr-ask, once the list counts those)
    /// keys on its turn alone: an agent stands by one ask per turn.
    ///
    /// The same key comes back if the same dialog is asked again in that turn; it is news again
    /// because a prompt leaves the set as soon as it stops waiting (`prune`).
    public static func key(agent: String, item: AttentionItem) -> String {
        let turn = item.terminal.turn
        guard let blocked = item.blocked else { return "\(agent)\(agentEnd)\(turn)|ask" }
        let status = blocked.status
        return "\(agent)\(agentEnd)\(turn)|\(blocked.record ?? "")|\(status.kind ?? "")|\(fingerprint(status.msg ?? ""))"
    }

    /// One dialog as answering sees it: `key` and when it was asked. A second prompt in the
    /// same turn, with the status word unchanged, differs by its message here.
    public static func promptKey(agent: String, item: AttentionItem) -> String {
        "\(key(agent: agent, item: item))|\(item.ask?.askedAt ?? item.terminal.statusMs ?? 0)"
    }

    /// Whether `key` is another prompt of the same agent as `current`: what was kept about it
    /// is spent, and the same words asked again must not find it.
    public static func replaced(_ key: String, by current: String) -> Bool {
        key != current && key.prefix { $0 != agentEnd } == current.prefix { $0 != agentEnd }
    }

    /// Ends the agent part of a key: a character no agent name holds (a row's fallback agent,
    /// `host|t1`, has a `|`).
    static let agentEnd: Character = "\u{1F}"

    /// A short, stable stand-in for a message (FNV-1a, 64 bits), so a long question doesn't
    /// sit in the saved set. Swift's own `hashValue` changes every launch, so it won't do.
    static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    public func contains(_ key: String) -> Bool { times[key] != nil }

    /// Seen at `nowMs` (a key already seen keeps its first time). True when that's news to the
    /// set (so the caller saves it).
    @discardableResult
    public mutating func insert<S: Sequence>(_ seen: S, at nowMs: UInt64) -> Bool where S.Element == String {
        var changed = false
        for key in seen where times[key] == nil {
            times[key] = nowMs
            changed = true
        }
        return changed
    }

    /// Whether the banner has anything to offer for a waiting row. Only from a machine whose
    /// link is live and whose list has loaded this visit: back from the background, the list
    /// still holds the last visit's snapshot (links offline, no failure yet, so not "offline"),
    /// and a prompt answered on the Mac meanwhile mustn't slide in and vanish. Not one already
    /// answered here, offline, or in front of the person on a Mac.
    public static func offers(live: Bool, loadedThisVisit: Bool, offline: Bool, answered: Bool, focusedOnMac: Bool) -> Bool {
        live && loadedThisVisit && !offline && !answered && !focusedOnMac
    }

    /// One list's copy of an agent, for `prune`.
    public struct Copy: Equatable, Sendable {
        public var agent: String
        /// Its prompt's key while this copy says it waits on you; nil when it doesn't.
        public var waiting: String?
        /// The copy is current: its machine's link is live, its list loaded this visit, and the
        /// line to the agent's machine is up. Anything else is a frozen last snapshot.
        public var current: Bool
        /// From the agent's own machine's list, not relayed by another core.
        public var direct: Bool

        public init(agent: String, waiting: String?, current: Bool, direct: Bool = true) {
            self.agent = agent
            self.waiting = waiting
            self.current = current
            self.direct = direct
        }
    }

    /// Forgets a prompt as soon as it stops waiting, so the same dialog asked again later (the
    /// same permission for the next command, in the same turn) is news again: the key alone
    /// can't tell the two apart.
    ///
    /// Judged per agent's own machine (its core): a prompt goes once a current list of that
    /// core (`liveCores`, the machines whose own lists are live and loaded this visit, or a
    /// current copy relayed from it) doesn't show it waiting. Only current copies count: a
    /// frozen snapshot still showing it waiting must not keep it seen forever. A prompt whose
    /// machine no current list covers (asleep, removed, the agent gone with it) can't be
    /// judged: it's kept, for at most `maxAgeMs` since a current list last showed it waiting.
    /// A machine the phone has listed directly this visit (`reachedDirectly`) is judged by its
    /// own list only, live or not: a relayed copy may lag behind it either way, so while its
    /// direct link is down for a moment its prompts are kept. Relayed copies speak only for
    /// machines never reached directly this visit.
    /// True when anything changed (a prompt went, or a waiting one's time moved up).
    @discardableResult
    public mutating func prune(_ copies: [Copy], liveCores: Set<String>, reachedDirectly: Set<String> = [],
                               nowMs: UInt64) -> Bool {
        let direct = reachedDirectly.union(liveCores)
        let current = copies.filter { $0.current && ($0.direct || !direct.contains(Self.core(of: $0.agent))) }
        let waiting = Set(current.compactMap(\.waiting))
        let covered = liveCores.union(current.map { Self.core(of: $0.agent) })
        var changed = false
        var kept: [String: UInt64] = [:]
        for (key, at) in times {
            if waiting.contains(key) {
                // Confirmed waiting: the age counts from now, so a prompt waiting for days isn't
                // dropped (and announced again) the first time its machine blips. Written at
                // most once a `refreshMs`, not on every list change.
                let stale = nowMs > at && nowMs - at >= Self.refreshMs
                kept[key] = stale ? nowMs : at
                changed = changed || stale
            } else if covered.contains(Self.core(of: Self.agent(of: key))) {
                changed = true
            } else if at > nowMs || nowMs - at < Self.maxAgeMs {
                kept[key] = at
            } else {
                changed = true
            }
        }
        if changed { times = kept }
        return changed
    }

    /// How stale a still-waiting prompt's time may get before it's moved up to now.
    public static let refreshMs: UInt64 = 60 * 60 * 1000

    /// The agent part of a key.
    public static func agent(of key: String) -> String {
        String(key[..<(key.firstIndex(of: agentEnd) ?? key.endIndex)])
    }

    /// The machine an agent (`Reach.key`, `core/tN`) runs on: all before its last `/`.
    static func core(of agent: String) -> String {
        guard let slash = agent.lastIndex(of: "/") else { return agent }
        return String(agent[..<slash])
    }

    /// A prompt the banner could show: `waiting` is false while it isn't on offer for now (its
    /// list not live or not loaded this visit, its Mac offline, in front of the person on a Mac);
    /// `answered` once this phone answered it, which ends it for the banner.
    public struct Waiting: Equatable, Sendable {
        public var key: String
        public var agent: String
        public var waiting: Bool
        public var answered: Bool

        public init(key: String, agent: String, waiting: Bool = true, answered: Bool = false) {
            self.key = key
            self.agent = agent
            self.waiting = waiting && !answered
            self.answered = answered
        }
    }

    /// What the banner shows.
    public struct Pick: Equatable, Sendable {
        /// The prompt on the banner.
        public var key: String
        /// It wasn't on the banner a moment ago: announce it (the haptic), and mark it seen.
        public var isNew: Bool
        /// Others waiting that the banner hasn't shown yet.
        public var more: Int
        /// The card stays the banner's but out of sight for now: its prompt isn't on offer for a
        /// moment (a link blip, the list reloading after a lock, the Mac in focus). It comes
        /// back, without a second announcement, once it is.
        public var hidden = false
    }

    /// The banner's prompt, in the list's order: the one it's already `showing` until that
    /// really ends (seen by now, but staying put until put aside), else the first not seen yet.
    /// Never one for the agent `open` on screen. Nil when there's nothing to show or hold.
    ///
    /// The shown prompt ends when it leaves the seen set (it stopped waiting), this phone
    /// answered it, or its agent is open. Off offer for a moment, it's held `hidden`, unless
    /// a new prompt is waiting to be announced, which then takes the card.
    public func banner(_ prompts: [Waiting], open: String, showing: String?) -> Pick? {
        let candidates = prompts.filter { $0.waiting && $0.agent != open }
        let unseen = candidates.filter { !keys.contains($0.key) }
        if let showing, contains(showing) {
            let shown = prompts.first { $0.key == showing }
            let ended = shown.map { $0.answered || $0.agent == open } ?? false
            if !ended {
                let others = unseen.filter { $0.key != showing }
                if shown?.waiting == true { return Pick(key: showing, isNew: false, more: others.count) }
                if others.isEmpty { return Pick(key: showing, isNew: false, more: 0, hidden: true) }
            }
        }
        // On show but dropped from the seen set by a list a moment behind, and still waiting:
        // the same card, never swapped for another prompt (and announced again later).
        if let showing, candidates.contains(where: { $0.key == showing }) {
            return Pick(key: showing, isNew: false, more: unseen.filter { $0.key != showing }.count)
        }
        guard let first = unseen.first else { return nil }
        return Pick(key: first.key, isNew: true, more: unseen.count - 1)
    }
}
