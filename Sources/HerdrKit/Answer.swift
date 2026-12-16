import Foundation

/// What the person chose for a waiting agent.
public enum Answer: Equatable, Sendable {
    /// Take the dialog's highlighted choice (Enter). In Claude Code's permission
    /// dialog that is "Yes". Only for `permission` dialogs.
    case approve
    /// Dismiss the dialog (Esc). In Claude Code that declines and stops the turn.
    /// Only for `permission` dialogs.
    case deny
    /// Type a reply and press Enter. Only for `question` dialogs.
    case reply(String)
    /// Press an option's number in the menu on screen (see `Choices`), and nothing else: no Enter,
    /// so a number that only moved the cursor can't confirm whatever asks next. `key` is the
    /// question the person saw (`Choices.key`); the screen must still ask it, word for word
    /// (`Choices.sameQuestion`: where its lines wrap doesn't count).
    case choose(Int, key: String)

    /// The dialog kind this answer is meant for. Enter on a question picks its
    /// default option, and a reply typed into a permission dialog ends in Enter,
    /// which approves — so each answer only goes to its own kind.
    /// A choice is checked against the screen instead, so it fits either kind.
    var kind: String? {
        switch self {
        case .approve, .deny: "permission"
        case .reply: "question"
        case .choose: nil
        }
    }
}

public enum AnswerError: Error, Equatable, Sendable {
    /// The agent is no longer waiting on the dialog the person answered:
    /// it moved on, or shows something else now. Nothing was typed.
    case stale(now: AgentStatus?)
    /// This answer doesn't fit this kind of dialog (see `Answer.kind`).
    case wrongKind(expected: String, dialog: String?)
    /// This dialog was already answered, or an answer to it is on its way.
    case alreadyAnswered
    /// A typed reply, but the screen shows a menu: its Enter would pick the option under the
    /// cursor. Nothing was typed.
    case menuShown
}

/// In words, for any place that shows one as it is (not "AnswerError error 2").
extension AnswerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .stale: "That prompt changed before your answer went through. Nothing was typed."
        case .wrongKind: "That answer doesn't fit this prompt. Nothing was typed."
        case .alreadyAnswered: "An answer to this prompt already went from this phone, and may not have arrived. Nothing more was typed: open the terminal to check."
        case .menuShown: "It's showing a menu now: pick an option, or open the terminal to answer. Nothing was typed."
        }
    }
}

/// The dialog the person saw when they chose. The answer is only typed if the
/// agent still shows exactly this dialog.
public struct Asked: Hashable, Sendable {
    public var terminal: String
    public var turn: UInt64
    /// When the terminal's status word last changed. A new dialog changes it
    /// even when the turn and the message stay the same.
    public var statusMs: UInt64?
    /// Which status record was blocked: nil for the root, else the record id.
    public var record: String?
    public var kind: String?
    public var msg: String?

    public init(terminal: String, turn: UInt64, statusMs: UInt64?, record: String? = nil, kind: String?, msg: String?) {
        self.terminal = terminal
        self.turn = turn
        self.statusMs = statusMs
        self.record = record
        self.kind = kind
        self.msg = msg
    }

    /// The dialog a needs-you row shows; nil for a row that isn't waiting.
    public init?(_ item: AttentionItem) {
        guard item.attention == .needsYou, let blocked = item.blocked else { return nil }
        self.init(terminal: item.terminal.address, turn: item.terminal.turn, statusMs: item.terminal.statusMs,
                  record: blocked.record, kind: blocked.status.kind, msg: blocked.status.msg)
    }
}

extension Terminal {
    /// The blocked status records: the root (`record` nil) first, then sub-agents by id.
    public var blockedRecords: [(record: String?, status: AgentStatus)] {
        var out: [(String?, AgentStatus)] = []
        if let status, status.isBlocked { out.append((nil, status)) }
        for (id, status) in records.sorted(by: { $0.key < $1.key }) where status.isBlocked {
            out.append((id, status))
        }
        return out
    }
}

extension CoreCalling {
    /// Answers a waiting agent, after checking it still shows the dialog the person saw.
    ///
    /// Why the checks: a phone can show a prompt that's seconds old, and Enter
    /// goes to whatever dialog is up now. So this reads the terminal first and
    /// refuses unless the turn, the status change time, the record, the kind and
    /// the message all still match; it refuses an answer meant for another kind
    /// of dialog; and it answers each dialog at most once (a double tap or a
    /// retry can't send a second Enter into the next dialog).
    ///
    /// What remains: herdr-core holds keys until ~3 s of quiet, and holds a
    /// reply while someone is typing at the desk (up to 60 s). The dialog can
    /// change in that time. Closing that needs a conditional `terminal.keys` in
    /// herdr-core.
    @discardableResult
    public func answer(_ answer: Answer, to asked: Asked) async throws -> KeysResult {
        if let kind = answer.kind, asked.kind != kind {
            throw AnswerError.wrongKind(expected: kind, dialog: asked.kind)
        }
        guard claim(asked) else { throw AnswerError.alreadyAnswered }
        var typed = false
        defer { if !typed { release(asked) } }

        let now = try await callDecoding("terminal.get", ["terminal": .string(asked.terminal)], as: Terminal.self)
        let stillShown = now.state == "live" && now.turn == asked.turn && now.statusMs == asked.statusMs
            && now.blockedRecords.contains { $0.record == asked.record && $0.status.kind == asked.kind && $0.status.msg == asked.msg }
        guard stillShown else { throw AnswerError.stale(now: now.status) }
        switch answer {
        case .choose(let n, let key):
            // Never a bare number into a permission or guard-hook dialog: those are answered
            // with the command in view (Approve/Deny, or the terminal).
            let menu = Choices.parse(try await screen(asked.terminal))
            guard let menu, Choices.sameQuestion(menu.key, key), !menu.permission, !menu.guarded,
                  menu.options.contains(where: { $0.n == n }) else {
                throw AnswerError.stale(now: now.status)
            }
        case .reply:
            if Choices.parse(try await screen(asked.terminal)) != nil { throw AnswerError.menuShown }
        case .approve, .deny:
            break
        }

        // From here a key may reach the program, so this dialog stays claimed.
        typed = true
        switch answer {
        case .approve:
            return try await keys(["enter"], terminal: asked.terminal)
        case .deny:
            return try await keys(["esc"], terminal: asked.terminal)
        case .reply(let text):
            let result = try await call("terminal.send", [
                "terminal": .string(asked.terminal), "text": .string(text), "force": .bool(true),
            ])
            return KeysResult(status: result["status"]?.string, turn: UInt64(result["turn"]?.number ?? Double(now.turn)))
        case .choose(let n, _):
            return try await keys([String(n)], terminal: asked.terminal)
        }
    }

    /// What the terminal shows now, as text (`terminal.read`, the screen only).
    public func screen(_ terminal: String) async throws -> String {
        let result = try await call("terminal.read", ["terminal": .string(terminal)])
        return result["text"]?.string ?? ""
    }

    public func keys(_ keys: [String], terminal: String) async throws -> KeysResult {
        try await callDecoding("terminal.keys", ["terminal": .string(terminal), "keys": .array(keys.map(JSONValue.string))], as: KeysResult.self)
    }
}
