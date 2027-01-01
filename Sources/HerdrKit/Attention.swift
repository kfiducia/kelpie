import Foundation

/// How much an agent needs the person, most urgent first.
public enum Attention: Int, Comparable, Sendable {
    /// Waiting on a permission, a question or a login.
    case needsYou = 0
    case error = 1
    /// Finished a turn the person hasn't looked at yet.
    case doneUnseen = 2
    case working = 3
    case idle = 4

    public static func < (a: Attention, b: Attention) -> Bool { a.rawValue < b.rawValue }
}

/// An ask the agent still stands by (herdr-ask): what it asked and when it asked.
public struct Ask: Equatable, Sendable {
    public var askedAt: UInt64
    public var text: String

    public init(askedAt: UInt64, text: String) {
        self.askedAt = askedAt
        self.text = text
    }
}

/// A blocked status record: the root (`record` nil) or a sub-agent's.
public struct BlockedRecord: Equatable, Sendable {
    public var record: String?
    public var status: AgentStatus
}

/// One row of the phone's list.
public struct AttentionItem: Equatable, Sendable, Identifiable {
    public var terminal: Terminal
    public var attention: Attention
    /// The status that decided it: the root, or the blocked sub-agent's record.
    public var status: AgentStatus?
    /// For a needs-you row: which record is waiting.
    public var blocked: BlockedRecord?
    /// For a needs-you row waiting on an ask (herdr-ask): what it asked, and when. The row
    /// has no `blocked` record then: the reply goes to the terminal as a normal message.
    public var ask: Ask?
    /// Marked unread (`fleet.unread`), or a snooze that ran out unseen: shown with a dot.
    public var unread = false
    /// Snoozed until then (`fleet.snooze`); nil when it isn't, and always nil while it waits on you.
    public var snoozedUntil: Date?
    /// Never pushed to the phone (`herdr.mute`).
    public var muted = false
    /// Parked by hand (`fleet.settled`) and not back since; nil when it isn't.
    public var parkedAt: Date?
    public var id: String { terminal.address }
    public var isSnoozed: Bool { snoozedUntil != nil }
    public var isParked: Bool { parkedAt != nil }
    /// Out of the way, in the folded section: parked or snoozed (fleet's `parkedNow`).
    public var isAside: Bool { isSnoozed || isParked }

    /// The folded section's order, as the desk's: snoozed first, soonest back first; then
    /// parked, the latest parked first.
    public static func asideOrder(_ a: AttentionItem, _ b: AttentionItem) -> Bool {
        switch (a.snoozedUntil, b.snoozedUntil) {
        case let (x?, y?): return (x, a.id) < (y, b.id)
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil):
            let (x, y) = (a.parkedAt ?? .distantPast, b.parkedAt ?? .distantPast)
            return x != y ? x > y : a.id < b.id
        }
    }
}

/// Every terminal the event feed has told us about, and which turns the person has seen.
///
/// Feed it the snapshot from `events.subscribe` and then each notification;
/// read `items` for the list, most urgent first. When `unknown` is not empty,
/// fetch those terminals with `terminal.get` and `upsert` them; when
/// `needsResubscribe` is set, the feed can't be trusted any more.
public struct AttentionBoard: Sendable {
    public private(set) var terminals: [String: Terminal] = [:]
    /// The turn of each terminal the person last looked at.
    public var seenTurns: [String: UInt64] = [:]
    /// Terminals whose facts the feed didn't give or the board couldn't read.
    public private(set) var unknown: Set<String> = []
    /// The feed sent a fresh snapshot the board couldn't read: subscribe again.
    public private(set) var needsResubscribe = false
    private var seq: UInt64 = 0

    public init() {}

    public mutating func apply(_ snapshot: Snapshot) {
        terminals = Dictionary(snapshot.terminals.map { ($0.address, $0) }, uniquingKeysWith: { _, new in new })
        unknown = []
        needsResubscribe = false
        seq = snapshot.seq
        seenTurns = seenTurns.filter { terminals[$0.key] != nil }
        // Whatever was already finished when we first looked isn't news.
        for t in snapshot.terminals where seenTurns[t.address] == nil {
            seenTurns[t.address] = t.turn
        }
    }

    public mutating func upsert(_ terminal: Terminal) {
        terminals[terminal.address] = terminal
        unknown.remove(terminal.address)
        if seenTurns[terminal.address] == nil { seenTurns[terminal.address] = terminal.turn }
    }

    /// Applies one notification from the feed. Returns false for one it skipped.
    @discardableResult
    public mutating func apply(_ note: CoreNotification) -> Bool {
        switch note.method {
        case "event":
            guard let event = try? note.params.decode(CoreEvent.self) else { return false }
            return apply(event)
        case "missed":
            // The feed fell behind and sent a fresh snapshot.
            guard let snapshot = try? note.params.decode(Snapshot.self) else {
                needsResubscribe = true
                return false
            }
            apply(snapshot)
            return true
        default:
            return false // heartbeat and anything newer
        }
    }

    @discardableResult
    public mutating func apply(_ event: CoreEvent) -> Bool {
        guard event.seq > seq, let address = event.terminal else { return false }
        seq = event.seq
        let data = event.data ?? .null
        if event.type == "removed" {
            forget(address)
            return true
        }
        if event.type == "created", let terminal = try? data.decode(Terminal.self) {
            upsert(terminal)
            return true
        }
        guard var t = terminals[address] else {
            unknown.insert(address)
            return false
        }
        switch event.type {
        case "status":
            // A status the board can't read must not quietly drop a waiting
            // agent: keep the old one and have the terminal fetched again.
            if let status = data["status"] {
                if status.isNull { t.status = nil }
                else if let s = try? status.decode(AgentStatus.self) { t.status = s }
                else { unknown.insert(address) }
            }
            if let records = data["records"] {
                if let r = try? records.decode([String: AgentStatus].self) { t.records = r }
                else { unknown.insert(address) }
            }
            if let ms = data["status_ms"]?.number { t.statusMs = UInt64(ms) }
        case "turn":
            if let turn = data["turn"]?.number ?? data.number { t.turn = UInt64(turn) }
        case "finished":
            t.state = "finished"
            t.status = nil
            t.records = [:]
            t.foreground = nil
        case "foreground":
            // What runs in it now (null: nothing the core could read). Only for its tile, so one
            // the board can't read just leaves the tile as it was.
            if data.isNull { t.foreground = nil }
            else if let fg = try? data.decode(Foreground.self) { t.foreground = fg }
            else { return false }
        case "lost", "restarted", "keep":
            // A kept terminal comes back in place after it's lost: fetch its facts.
            unknown.insert(address)
            return true
        case "title":
            if let title = data["title"]?.string ?? data.string { t.title = title }
        case "labels":
            if let labels = try? (data["labels"] ?? data).decode([String: String].self) { t.labels = labels }
        case "size":
            if let cols = data["cols"]?.number { t.cols = Int(cols) }
            if let rows = data["rows"]?.number { t.rows = Int(rows) }
        default:
            return false
        }
        terminals[address] = t
        return true
    }

    /// A terminal the core no longer has (as a `removed` event would say).
    public mutating func forget(_ address: String) {
        terminals[address] = nil
        seenTurns[address] = nil
        unknown.remove(address)
    }

    /// The person looked at this terminal: its finished turn is no longer news.
    public mutating func markSeen(_ address: String) {
        if let t = terminals[address] { seenTurns[address] = t.turn }
    }

    public func item(for t: Terminal) -> AttentionItem { item(for: t, now: Date()) }

    /// One row, with its marks read as of `now` (a snooze runs out by the clock).
    public func item(for t: Terminal, now: Date) -> AttentionItem {
        var item = attentionItem(for: t)
        let marks = t.labels
        item.muted = AgentLabels.isMuted(marks)
        item.unread = AgentLabels.isUnread(marks) || AgentLabels.woke(marks, now: now)
        let blocked = item.attention == .needsYou
        if AgentLabels.isSnoozed(marks, blocked: blocked, now: now) {
            item.snoozedUntil = Date(timeIntervalSince1970: Double(AgentLabels.snoozedUntil(marks)) / 1000)
        }
        if AgentLabels.isSettled(marks, working: t.status?.state == "working", blocked: blocked, turn: t.turn),
           let s = AgentLabels.settledOf(marks) {
            item.parkedAt = Date(timeIntervalSince1970: Double(s.at) / 1000)
        }
        // Unread sorts with the finished ones; working, waiting or failed stay where they are.
        if item.unread, item.attention == .idle { item.attention = .doneUnseen }
        return item
    }

    private func attentionItem(for t: Terminal) -> AttentionItem {
        // A blocked sub-agent blocks the whole terminal.
        if let blocked = t.blockedRecords.first {
            return AttentionItem(terminal: t, attention: .needsYou, status: blocked.status,
                                 blocked: BlockedRecord(record: blocked.record, status: blocked.status))
        }
        // An agent that asked with herdr-ask and still stands by it waits on you too, as the
        // Mac's menu bar and the Live Activity already count it (status_item::asking).
        if let ask = AgentLabels.standingAsk(t.labels, turn: t.turn, working: t.status?.state == "working") {
            return AttentionItem(terminal: t, attention: .needsYou, status: t.status,
                                 ask: Ask(askedAt: ask.askedAt, text: ask.text))
        }
        let attention: Attention = switch t.status?.state {
        case "error": .error
        case "working": .working
        // A shared `herdr.seen` decides (looked at on any client); without one, this phone's own.
        case "done", "idle":
            AgentLabels.finishedUnseen(t.labels, turn: t.turn) ?? (t.turn > (seenTurns[t.address] ?? 0)) ? .doneUnseen : .idle
        default: .idle
        }
        return AttentionItem(terminal: t, attention: attention, status: t.status, blocked: nil)
    }

    /// Live agents (terminals whose program reports a status), most urgent first.
    public var items: [AttentionItem] { items(now: Date()) }

    /// Live agents as of `now`, most urgent first. Parked and snoozed ones are in the list too
    /// (`isAside`), for a section of their own.
    public func items(now: Date) -> [AttentionItem] {
        terminals.values
            .filter { $0.state == "live" && ($0.status != nil || !$0.records.isEmpty) }
            .map { item(for: $0, now: now) }
            .sorted { ($0.attention, $0.terminal.address) < ($1.attention, $1.terminal.address) }
    }

    /// Waiting on you. A parked or snoozed agent never counts, and one that's waiting is never
    /// parked or snoozed.
    public var needsYouCount: Int { items.filter { $0.attention == .needsYou && !$0.isAside }.count }

    /// Labels set here, shown at once rather than when the feed's `labels` event comes back
    /// (which then says the same). An empty value removes the label, as `terminal.label` does.
    public mutating func setLabels(_ changes: [String: String], on address: String) {
        guard var t = terminals[address] else { return }
        for (key, value) in changes { t.labels[key] = value.isEmpty ? nil : value }
        terminals[address] = t
    }
}
