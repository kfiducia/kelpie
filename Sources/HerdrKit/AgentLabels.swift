import Foundation

/// The per-agent marks the desktop's fleet sidebar keeps as herdr-core terminal labels, so
/// marking an agent on the phone shows on the desk and the other way round. Read the same
/// way as fleet does (`fleet-spaces/agents.js` `isUnread`/`snoozedUntil`,
/// `fleet-board/term-labels.js` `parkedNow`); written with `terminal.label`, where an empty
/// value removes the label.
public enum AgentLabels {
    /// "1": marked unread, to come back to. Opening the terminal clears it.
    public static let unread = "fleet.unread"
    /// Epoch milliseconds as a decimal string: parked until then, unless it's waiting on you.
    public static let snooze = "fleet.snooze"
    /// "1": never pushed to the phone. The row stays in the list.
    public static let mute = "herdr.mute"
    /// "<ms>:<turn>": parked (set aside) at that time and turn, until it works, waits on you
    /// or ends another turn. Written straight, as the desk's Park does (its `fleet.park` is the
    /// session asking for itself, applied when that turn ends).
    public static let settled = "fleet.settled"
    /// The last turn a person looked at, on any client (herdr-app `docs/labels.md`): a finished
    /// turn above it is news ("done"), at or below it the agent is idle. Raised on looking.
    public static let seen = "herdr.seen"
    /// `<turn>|<epoch ms>|<kind>|<text>` while the agent stands by an ask made on that turn
    /// (fleet-spaces/ask.js `activeAsk`): it asked with herdr-ask and is waiting on the answer.
    public static let ask = "fleet.ask"

    /// The ask the agent still stands by: its label names the turn it's on, and it isn't at
    /// work again. Read exactly as the Mac's sender does (`status_item::asking`), so the phone
    /// and the Live Activity count the same agents.
    public static func standingAsk(_ labels: [String: String], turn: UInt64, working: Bool)
        -> (askedAt: UInt64, text: String)? {
        guard !working, let raw = labels[ask] else { return nil }
        // Four fields, the last one the rest of the label: the text may hold `|` itself (the
        // Mac's `splitn(4, '|')`, fleet's `parts.slice(3).join("|")`). The turn must parse and
        // match, as the Mac's `parse::<u64>` does.
        let parts = raw.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, let asked = UInt64(parts[0]), asked == turn else { return nil }
        let at = UInt64(parts[1]) ?? 0
        return (at, String(parts[3]))
    }

    /// `herdr.seen` as a turn; nil when it's missing or unreadable (which isn't 0).
    public static func seenTurn(_ labels: [String: String]) -> UInt64? {
        // Read exactly as the Mac's sender does (Rust `parse::<u64>`): no trimming.
        labels[seen].flatMap { UInt64($0) }
    }

    /// Whether a stopped agent's last turn is news: by `herdr.seen` when some client shares it,
    /// else nil (the caller's own rule).
    public static func finishedUnseen(_ labels: [String: String], turn: UInt64) -> Bool? {
        seenTurn(labels).map { turn > $0 }
    }

    /// When it was parked and at which turn; nil when it isn't (fleet's `settledOf`).
    public static func settledOf(_ labels: [String: String]) -> (at: UInt64, turn: UInt64)? {
        let parts = (labels[settled] ?? "").split(separator: ":", omittingEmptySubsequences: false)
        guard let at = number(parts.first), at > 0 else { return nil }
        return (at, parts.count > 1 ? number(parts[1]) ?? 0 : 0)
    }

    /// Parked now (fleet's `parkedNow`): snoozed and not waiting on you, or settled and not
    /// back since (working, waiting on you, or a turn ended after it was parked).
    public static func parkedNow(_ labels: [String: String], working: Bool, blocked: Bool, turn: UInt64, now: Date) -> Bool {
        if snoozedUntil(labels) > ms(now) && !blocked { return true }
        guard let s = settledOf(labels) else { return false }
        return !(working || blocked || turn > s.turn)
    }

    /// Settled and not back: the settled half of `parkedNow`.
    public static func isSettled(_ labels: [String: String], working: Bool, blocked: Bool, turn: UInt64) -> Bool {
        guard let s = settledOf(labels) else { return false }
        return !(working || blocked || turn > s.turn)
    }

    /// JS `Number(x)` for a whole, positive count: nil for anything else (NaN or 0 there).
    private static func number(_ s: Substring?) -> UInt64? {
        guard let raw = s?.trimmingCharacters(in: .whitespaces), let d = Double(raw), d.isFinite, d > 0 else { return nil }
        return UInt64(min(d, Double(UInt64.max / 2)))
    }

    public static func isUnread(_ labels: [String: String]) -> Bool { labels[unread] == "1" }
    public static func isMuted(_ labels: [String: String]) -> Bool { labels[mute] == "1" }

    /// When the snooze ends, in epoch ms; 0 when there is none (or it isn't a number), as
    /// fleet's `Number(x) || 0` reads it.
    public static func snoozedUntil(_ labels: [String: String]) -> UInt64 {
        guard let raw = labels[snooze]?.trimmingCharacters(in: .whitespaces), let ms = Double(raw),
              ms.isFinite, ms > 0 else { return 0 }
        return UInt64(min(ms, Double(UInt64.max / 2)))
    }

    /// Snoozed now: the snooze hasn't ended and the agent isn't waiting on you. A blocked
    /// agent is never hidden (fleet's `parkedNow`).
    public static func isSnoozed(_ labels: [String: String], blocked: Bool, now: Date) -> Bool {
        !blocked && snoozedUntil(labels) > ms(now)
    }

    /// The snooze ran out but nobody has looked since (fleet's `woke`): news, like unread.
    public static func woke(_ labels: [String: String], now: Date) -> Bool {
        let until = snoozedUntil(labels)
        return until > 0 && until <= ms(now)
    }

    public static func ms(_ date: Date) -> UInt64 { UInt64(max(0, date.timeIntervalSince1970 * 1000)) }

    /// `terminal.label`'s parameters: only the labels that change.
    public static func params(_ terminal: String, _ changes: [String: String]) -> [String: JSONValue] {
        ["terminal": .string(terminal), "labels": .object(changes.mapValues(JSONValue.string))]
    }
}

/// What the person can do to an agent's marks, from the list or a command.
public enum AgentMark: Equatable, Sendable {
    case markUnread
    case markRead
    case snooze(until: Date)
    case unsnooze
    case mute
    case unmute
    /// Set aside until it works, waits on you or ends another turn (`fleet.settled`).
    case park
    /// Back from parked, and from a snooze too: both put it aside.
    case unpark

    /// The label writes this takes for the agent as it is now.
    public func changes(for t: Terminal, now: Date) -> [String: String] {
        changes(t.labels, now: now, turn: t.turn)
    }

    /// The label writes this takes, given the agent's labels and turn now.
    public func changes(_ labels: [String: String], now: Date, turn: UInt64) -> [String: String] {
        switch self {
        case .park: [AgentLabels.settled: "\(AgentLabels.ms(now)):\(turn)"]
        case .unpark: labels[AgentLabels.snooze] != nil ? [AgentLabels.settled: "", AgentLabels.snooze: ""] : [AgentLabels.settled: ""]
        // Unread lowers `herdr.seen` to the turn before (nothing to lower at turn 0), and read
        // raises it, so the desktop and the Live Activity count it too.
        case .markUnread: turn > 0 ? [AgentLabels.unread: "1", AgentLabels.seen: String(turn - 1)] : [AgentLabels.unread: "1"]
        // A snooze that ran out reads as unread too: reading it clears both, as looking at it
        // on the desktop does.
        case .markRead:
            (AgentLabels.woke(labels, now: now) ? [AgentLabels.unread: "", AgentLabels.snooze: ""] : [AgentLabels.unread: ""])
                .merging(Self.raiseSeen(labels, turn: turn)) { a, _ in a }
        case .snooze(let until): [AgentLabels.snooze: String(AgentLabels.ms(until))]
        case .unsnooze: [AgentLabels.snooze: ""]
        case .mute: [AgentLabels.mute: "1"]
        case .unmute: [AgentLabels.mute: ""]
        }
    }

    /// Why this can't be parked now, or nil. As on the desk, only an agent that's neither
    /// working nor waiting on you: either would bring it straight back.
    public static func parkRefusal(_ item: AttentionItem) -> String? {
        if item.attention == .needsYou { return "It's waiting on you: answer it first, or snooze it." }
        if item.status?.state == "working" { return "It's working: parking it now would bring it straight back. Snooze it instead." }
        return nil
    }

    /// The writes opening the terminal makes: clears unread and a snooze that ran out (what
    /// fleet drops when the agent gets focus). Empty when there's nothing to clear.
    /// With `turn`, it also raises `herdr.seen` to it: the person is looking.
    public static func opened(_ labels: [String: String], turn: UInt64? = nil, now: Date) -> [String: String] {
        var out: [String: String] = [:]
        if labels[AgentLabels.unread] != nil { out[AgentLabels.unread] = "" }
        if AgentLabels.woke(labels, now: now) { out[AgentLabels.snooze] = "" }
        if let turn { out.merge(raiseSeen(labels, turn: turn)) { a, _ in a } }
        return out
    }

    /// `herdr.seen=<turn>` when that raises it, or it's missing; only ever up.
    static func raiseSeen(_ labels: [String: String], turn: UInt64) -> [String: String] {
        AgentLabels.seenTurn(labels).map { $0 < turn } ?? true ? [AgentLabels.seen: String(turn)] : [:]
    }
}

/// How long to snooze for: the list's choices and what `/snooze` takes.
public enum SnoozeChoice: Equatable, Sendable {
    case thirtyMinutes, oneHour, twoHours, threeHours, tomorrow

    /// The list's choices, in order.
    public static let menu: [SnoozeChoice] = [.thirtyMinutes, .oneHour, .threeHours, .tomorrow]

    public var title: String {
        switch self {
        case .thirtyMinutes: "30 minutes"
        case .oneHour: "1 hour"
        case .twoHours: "2 hours"
        case .threeHours: "3 hours"
        case .tomorrow: "Until tomorrow 9:00"
        }
    }

    /// When it ends. Tomorrow is 9:00 the next day, as on the desktop.
    public func until(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .thirtyMinutes: now.addingTimeInterval(30 * 60)
        case .oneHour: now.addingTimeInterval(3600)
        case .twoHours: now.addingTimeInterval(2 * 3600)
        case .threeHours: now.addingTimeInterval(3 * 3600)
        case .tomorrow: SnoozeChoice.tomorrowMorning(after: now, calendar: calendar)
        }
    }

    static func tomorrowMorning(after now: Date, calendar: Calendar) -> Date {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow.addingTimeInterval(9 * 3600)
    }
}
