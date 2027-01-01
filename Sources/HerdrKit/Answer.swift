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
    /// Approve, but the dialog on screen isn't a permission (or guard-hook) prompt with a plain
    /// "Yes" option (a plan approval, say). Nothing was typed.
    case notPlainYesNo
    /// Approve or Deny on a permission status, but no menu can be read off the screen: the
    /// dialog may be gone, or drawn in a way the phone can't read. Nothing was typed.
    case unreadable
    /// Approve or Deny, but the screen shows a list with a cursor and no numbers (Claude Code's
    /// "trust this folder" check): no single key picks an option, so the phone doesn't guess.
    /// Nothing was typed.
    case unnumbered
    /// The key was sent, but when herdr-core wrote it the agent was no longer on the dialog that
    /// was answered (`now`: what `terminal.keys` saw just before writing). The key may have gone
    /// to something else: check the terminal.
    case landedElsewhere(now: KeysResult)
    /// More than one dialog may be waiting (two blocked status records, or another menu on the
    /// screen), so which one a key would answer can't be told. Nothing was typed.
    case ambiguous
    /// The key was sent, and the dialog it was meant for is still up. No second key is sent.
    case didNotTake
    /// The key was sent, but the dialog couldn't be confirmed gone in time.
    case unconfirmed
    /// Approve, but the prompt doesn't fit the screen and what it asks isn't on it. Nothing was typed.
    case clipped
}

extension AnswerError {
    /// Whether a screen caught mid-redraw could have caused it.
    var worthAnotherRead: Bool {
        switch self {
        case .unreadable, .unnumbered, .notPlainYesNo, .clipped: true
        default: false
        }
    }
}

/// In words, for any place that shows one as it is (not "AnswerError error 2").
extension AnswerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .stale: "That prompt changed before your answer went through. Nothing was typed."
        case .wrongKind: "That answer doesn't fit this prompt. Nothing was typed."
        case .alreadyAnswered: "An answer to this prompt already went from this phone, and may not have arrived. Nothing more was typed: open the terminal to check."
        case .menuShown: "It's showing a menu now: pick an option, or open the terminal to answer. Nothing was typed."
        case .notPlainYesNo: "That prompt isn't a plain Yes/No the phone can approve: open the terminal to answer it. Nothing was typed."
        case .unreadable: "Can't read the prompt: open the terminal. Nothing was typed."
        case .unnumbered: "This prompt is a plain list, not numbered options, so the phone can't answer it: open the terminal. Nothing was typed."
        case .landedElsewhere: "The dialog changed while your answer was being sent. Check the terminal."
        case .ambiguous: "More than one prompt may be waiting: open the terminal to answer. Nothing was typed."
        case .didNotTake: "Didn't take: still waiting, open the terminal."
        case .unconfirmed: "Couldn't confirm your answer went through: check the terminal."
        case .clipped: "The prompt is taller than the terminal: open it to answer."
        }
    }
}

/// An answer that went through: the dialog is gone.
public struct Answered: Equatable, Sendable {
    /// What was seen as the key was written.
    public var keys: KeysResult
    /// What the agent asks now, when it is still waiting.
    public var next: NextPrompt?

    /// What the answered dialog's row says. Nothing, so its buttons stay, when the next prompt
    /// keeps the row's key, or is a permission prompt on the screen right now.
    public var rowState: AnswerState? {
        guard let next else { return .answered }
        return next.sameStatus || next.menu?.permission == true || next.menu?.guarded == true ? nil : .answered
    }
}

/// The dialog up after the one answered.
public struct NextPrompt: Equatable, Sendable {
    public var kind: String?
    public var msg: String?
    /// The menu on screen, when one can be read.
    public var menu: Choices?
    /// Its status reads exactly as the answered one did (same turn, time and message), so only
    /// the screen says it is another: the row's key doesn't change.
    public var sameStatus: Bool

    /// What it asks, in words: the status message, and the command in view if it differs.
    public var summary: String {
        let words = [msg, menu.map(\.prompt)].compactMap { $0 }.filter { !$0.isEmpty }
        return words.isEmpty ? (kind.map { "A \($0) prompt." } ?? "Another prompt.") : words.joined(separator: "\n")
    }
}

/// How long, and how often, an answer looks for its dialog to go after the key is sent.
public struct Confirmation: Sendable {
    public var limit: Duration
    public var interval: Duration
    /// How long before an Approve that would be refused reads the screen once more.
    public var retry: Duration

    public init(limit: Duration = .seconds(5), interval: Duration = .milliseconds(300),
                retry: Duration = .milliseconds(300)) {
        self.limit = limit
        self.interval = interval
        self.retry = retry
    }
}

/// What a row says about the answer sent to its dialog, in place of its buttons.
public enum AnswerState: Equatable, Sendable {
    case checking, answered, didNotTake, unconfirmed

    /// The state a failed answer leaves behind; nil when nothing was typed (or nothing is
    /// known to have been), so the buttons come back.
    public init?(failure: Error) {
        switch failure {
        case AnswerError.didNotTake: self = .didNotTake
        case AnswerError.unconfirmed, AnswerError.landedElsewhere: self = .unconfirmed
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .checking: "Checking…"
        case .answered: "Answered"
        case .didNotTake: "Didn't take: still waiting, open the terminal"
        case .unconfirmed: "Check the terminal"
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
    /// The dialog on screen as the person was shown it (`Choices.key`), when it was. Two dialogs
    /// can share every status field above; only the screen tells them apart.
    public var menu: String?

    public init(terminal: String, turn: UInt64, statusMs: UInt64?, record: String? = nil, kind: String?, msg: String?,
                menu: String? = nil) {
        self.terminal = terminal
        self.turn = turn
        self.statusMs = statusMs
        self.record = record
        self.kind = kind
        self.msg = msg
        self.menu = menu
    }

    /// Whether an answer to `other` could be an answer to this: the same status, and no screen
    /// seen by one of them to tell two dialogs apart.
    func overlaps(_ other: Asked) -> Bool {
        var a = self, b = other
        a.menu = nil
        b.menu = nil
        guard a == b else { return false }
        guard let menu, let theirs = other.menu else { return true }
        return Choices.sameQuestion(menu, theirs)
    }

    /// The dialog a needs-you row shows; nil for a row that isn't waiting, or one waiting on
    /// an ask: that one is answered with a normal message, so there's no dialog to check.
    public init?(_ item: AttentionItem) {
        guard item.attention == .needsYou, let blocked = item.blocked else { return nil }
        self.init(terminal: item.terminal.address, turn: item.terminal.turn, statusMs: item.terminal.statusMs,
                  record: blocked.record, kind: blocked.status.kind, msg: blocked.status.msg)
    }
}

extension Terminal {
    /// Whether this terminal's status is still the dialog the person saw.
    func shows(_ asked: Asked) -> Bool {
        state == "live" && turn == asked.turn && statusMs == asked.statusMs
            && blockedRecords.contains { $0.record == asked.record && $0.status.kind == asked.kind && $0.status.msg == asked.msg }
    }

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
    /// Approve and Deny also read the screen just before sending, and a menu must be on it
    /// (`Choices.parse`, which only takes options from the menu itself), else `unreadable`:
    /// Esc never goes to a screen with no dialog. Deny is Esc into any such menu. Approve needs a
    /// permission or guard-hook prompt (`Choices.permission` / `.guarded`) with an option that
    /// reads exactly "Yes", and presses that option's number, not Enter: Enter picks whatever
    /// is under the cursor, and someone at the desk moving it to "Yes, and don't ask again"
    /// during herdr-core's hold would widen what the agent may do.
    ///
    /// After a key is sent, the answer checks what `terminal.keys` reports. herdr-core returns
    /// the status word and turn it saw at the moment it wrote the keys (taken under its lock
    /// right before the write, after the quiet wait), not after. A normal answer therefore comes
    /// back as `blocked` in the same turn. Anything else (the turn moved on, or the agent was no
    /// longer blocked, or no status at all) means the key reached something other than the dialog that was answered:
    /// `AnswerError.landedElsewhere`.
    ///
    /// Nothing is sent when the target is ambiguous: more than one blocked status record, or
    /// another menu on the screen above the one read (`Choices.anotherMenuAbove`). Claude Code
    /// can hold a sub-agent's permission prompt and the session's own question at once, and a
    /// number then goes to whichever has the focus.
    ///
    /// Returning means confirmed: after the key, the terminal and screen are read again (`confirm`)
    /// until the status has moved off the dialog answered and its menu is gone. Else
    /// `didNotTake` (still up) or `unconfirmed`; the dialog stays claimed, so no second key.
    ///
    /// What remains (herdr-core#607): herdr-core holds keys until ~3 s of quiet, and holds them
    /// while someone is typing at the desk (up to 60 s). The dialog can change in that time.
    /// The check after sending only catches a change of turn or status word: one dialog
    /// replaced by another in the same turn while still blocked is not seen (Approve's number
    /// then picks that dialog's option 1). And it reports after the fact; it can't stop the key. Closing that needs a conditional `terminal.keys`
    /// in herdr-core (herdr-core#607).
    ///
    /// A screen caught mid-redraw mustn't refuse an Approve: one that would be refused is read
    /// once more, and goes only if the second read allows it and asks what the first did. A
    /// refusal that stands is handed to `onRefusal` with what was read.
    @discardableResult
    public func answer(_ answer: Answer, to asked: Asked, confirm: Confirmation = Confirmation(),
                       onRefusal: @Sendable (ApproveRefusal) -> Void = { _ in }) async throws -> Answered {
        if let kind = answer.kind, asked.kind != kind {
            throw AnswerError.wrongKind(expected: kind, dialog: asked.kind)
        }
        guard claim(asked) else { throw AnswerError.alreadyAnswered }
        var claimed = asked
        var typed = false
        defer { if !typed { release(claimed) } }

        let now = try await callDecoding("terminal.get", ["terminal": .string(asked.terminal)], as: Terminal.self)
        guard now.shows(asked) else { throw AnswerError.stale(now: now.status) }
        guard now.blockedRecords.count <= 1 else { throw AnswerError.ambiguous }
        var approveKey = ""
        // The menu answered, to tell afterwards whether it's still up. None for a typed reply.
        var menuKey: String?
        switch answer {
        case .choose(let n, let key):
            // Never a bare number into a permission or guard-hook dialog: those are answered
            // with the command in view (Approve/Deny, or the terminal).
            let shown = try await screen(asked.terminal)
            if Choices.anotherMenuAbove(shown) { throw AnswerError.ambiguous }
            let menu = Choices.parse(shown)
            guard let menu, Choices.sameQuestion(menu.key, key), !menu.looksLikePermission, !menu.guarded,
                  menu.options.contains(where: { $0.n == n }) else {
                throw AnswerError.stale(now: now.status)
            }
            menuKey = menu.key
        case .reply:
            // The loose check: a menu `parse` can't pin down still mustn't get a typed Enter.
            if Choices.menuShown(try await screen(asked.terminal)) { throw AnswerError.menuShown }
        case .approve, .deny:
            // The status said "permission"; the screen must still show a menu, so a key can't
            // land in a prompt box or a shell.
            let approving = answer == .approve
            var read = DialogRead(try await screen(asked.terminal), approving: approving, seen: asked.menu, now: now.status)
            if approving, let refusal = read.refusal {
                var reads = [read]
                // Only what a redraw can cause is looked at again: a second menu seen once, or
                // another dialog than the one shown, is final.
                if refusal.worthAnotherRead {
                    try await Task.sleep(for: confirm.retry)
                    let again = try await callDecoding("terminal.get", ["terminal": .string(asked.terminal)], as: Terminal.self)
                    guard again.shows(asked) else { throw AnswerError.stale(now: again.status) }
                    guard again.blockedRecords.count <= 1 else { throw AnswerError.ambiguous }
                    let first = read
                    read = DialogRead(try await screen(asked.terminal), approving: true, seen: asked.menu, now: again.status)
                    if read.refusal == nil, let before = first.menu, let after = read.menu,
                       !Choices.sameQuestion(before.key, after.key) {
                        read.refusal = .stale(now: again.status)
                    }
                    reads.append(read)
                }
                if let stands = read.refusal { onRefusal(ApproveRefusal(error: stands, reads: reads)) }
            }
            if let refusal = read.refusal { throw refusal }
            guard let menu = read.menu else { throw AnswerError.unreadable }
            menuKey = menu.key
            if approving, let yes = menu.options.first(where: { $0.label == "Yes" }) { approveKey = String(yes.n) }
        }

        // Claimed with the menu read, so the next dialog under the same status can still be
        // answered by someone who has seen it. No suspension between the two.
        if claimed.menu == nil, let menuKey {
            release(claimed)
            claimed.menu = menuKey
            _ = claim(claimed)
        }
        // From here a key may reach the program, so this dialog stays claimed.
        typed = true
        let sent: KeysResult
        switch answer {
        case .approve:
            // The "Yes" option's number: Claude Code's menus pick an option by its number, as
            // `.choose` relies on, wherever the cursor is.
            sent = try landed(try await keys([approveKey], terminal: asked.terminal), on: asked)
        case .deny:
            sent = try landed(try await keys(["esc"], terminal: asked.terminal), on: asked)
        case .reply(let text):
            let result = try await call("terminal.send", [
                "terminal": .string(asked.terminal), "text": .string(text), "force": .bool(true),
            ])
            sent = KeysResult(status: result["status"]?.string, turn: UInt64(result["turn"]?.number ?? Double(now.turn)))
        case .choose(let n, _):
            sent = try landed(try await keys([String(n)], terminal: asked.terminal), on: asked)
        }
        return Answered(keys: sent, next: try await confirmGone(asked, menuKey: menuKey, confirm))
    }

    /// Waits for the dialog answered to go: its menu off the screen, and either the status off
    /// it or another menu in its place (a second prompt can leave the status as it was).
    /// Two reads in a row must say so, as one can catch a redraw. A menu that shows but can't be
    /// read, or a permission menu under a status that no longer waits, isn't gone yet.
    /// Returns what is asked next, if anything. A read that fails or hangs says nothing; the
    /// last one that worked decides the error.
    private func confirmGone(_ asked: Asked, menuKey: String?, _ confirm: Confirmation) async throws -> NextPrompt? {
        let clock = ContinuousClock()
        let end = clock.now + confirm.limit
        var stillUp = false
        var first = true
        var gone = 0
        while clock.now < end, !Task.isCancelled {
            if !first { try? await Task.sleep(for: confirm.interval) }
            first = false
            let look = try? await Deadline.run(max(end - clock.now, confirm.interval)) {
                let terminal = try await self.callDecoding("terminal.get", ["terminal": .string(asked.terminal)], as: Terminal.self)
                return (terminal, try await self.screen(asked.terminal))
            }
            guard let (terminal, shown) = look else {
                gone = 0
                continue
            }
            let statusThere = terminal.shows(asked)
            let menu = Choices.parse(shown)
            // A typed reply has no menu to look for: its status alone says.
            let same = menuKey.map { key in menu.map { Choices.sameQuestion($0.key, key) } ?? false }
            let replaced = same == false && menu != nil
            let blocked = terminal.state == "live" ? terminal.blockedRecords.first : nil
            let unread = menu == nil && Choices.menuShown(shown)
            let lagging = blocked == nil && (menu?.permission == true || menu?.guarded == true)
            if same != true && (!statusThere || replaced) && !unread && !lagging {
                gone += 1
                if gone >= 2 {
                    return blocked.map {
                        NextPrompt(kind: $0.status.kind, msg: $0.status.msg,
                                   menu: menuKey == nil ? nil : menu, sameStatus: statusThere)
                    }
                }
                // Gone once isn't "still up": if time runs out here, it is only unconfirmed.
                stillUp = false
                continue
            }
            gone = 0
            stillUp = same ?? statusThere
        }
        throw stillUp ? AnswerError.didNotTake : AnswerError.unconfirmed
    }

    /// What `terminal.keys` saw as it wrote the key, checked against the dialog answered.
    /// herdr-core takes that status word and turn just before writing. A turn ends (and the
    /// count goes up) whenever the agent stops working, so a dialog that came after more work
    /// has a higher turn. A sub-agent's dialog (`record`) sits under a root that may be
    /// working, so only the turn is checked there.
    private func landed(_ result: KeysResult, on asked: Asked) throws -> KeysResult {
        let sameTurn = result.turn == asked.turn
        // Every herdr-core sends `status` in this answer (null when the terminal has no status
        // then), so a null here means the root wasn't blocked when the key went: not this dialog.
        let stillBlocked = asked.record != nil || result.status == "blocked"
        guard sameTurn && stillBlocked else { throw AnswerError.landedElsewhere(now: result) }
        return result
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
