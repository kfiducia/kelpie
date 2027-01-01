import Foundation

/// A line typed in the phone's command field. App commands act on the agent's marks or close
/// it; any other `/word` goes to the agent as typed (Claude Code's own `/compact`, `/clear`…).
public enum QuickCommand: Equatable, Sendable {
    /// Close the session (asks first, as the list's Close does).
    case close
    case mark(AgentMark)
    /// Typed into the agent, then Enter.
    case send(String)

    /// A suggestion under the field.
    public struct Suggestion: Equatable, Sendable, Identifiable {
        /// What picking it puts in the field.
        public var text: String
        public var hint: String
        /// Acts on the agent from the phone, rather than being typed into it.
        public var app: Bool
        public var id: String { text }
    }

    /// The app's own commands, then Claude Code's most used ones.
    public static let commands: [Suggestion] = [
        Suggestion(text: "/close", hint: "Close the session", app: true),
        Suggestion(text: "/unread", hint: "Mark unread", app: true),
        Suggestion(text: "/read", hint: "Mark read", app: true),
        Suggestion(text: "/snooze ", hint: "Snooze: 30m, 1h, 2h or tomorrow", app: true),
        Suggestion(text: "/unsnooze", hint: "Wake it now", app: true),
        Suggestion(text: "/park", hint: "Set aside until it works or needs you", app: true),
        Suggestion(text: "/unpark", hint: "Back to the list", app: true),
        Suggestion(text: "/mute", hint: "No notifications from it", app: true),
        Suggestion(text: "/unmute", hint: "Notify again", app: true),
        Suggestion(text: "/compact", hint: "Claude Code: summarize the conversation so far", app: false),
        Suggestion(text: "/clear", hint: "Claude Code: start a fresh conversation", app: false),
        Suggestion(text: "/cost", hint: "Claude Code: what this session has used", app: false),
        Suggestion(text: "/model", hint: "Claude Code: pick the model", app: false),
        Suggestion(text: "/resume", hint: "Claude Code: go back to an earlier conversation", app: false),
        Suggestion(text: "/context", hint: "Claude Code: how full the context is", app: false),
    ]

    static let snoozeWords: [(String, SnoozeChoice)] = [
        ("30m", .thirtyMinutes), ("1h", .oneHour), ("2h", .twoHours), ("tomorrow", .tomorrow),
    ]

    /// What fits what's typed so far: commands starting with it, then `/snooze`'s lengths.
    /// Nothing until a `/`.
    public static func suggestions(for line: String) -> [Suggestion] {
        let typed = line.trimmingCharacters(in: .whitespaces).lowercased()
        guard typed.hasPrefix("/") else { return [] }
        if typed == "/snooze" || typed.hasPrefix("/snooze ") {
            let arg = typed.dropFirst("/snooze".count).trimmingCharacters(in: .whitespaces)
            return snoozeWords.filter { $0.0.hasPrefix(arg) && $0.0 != arg }
                .map { Suggestion(text: "/snooze \($0.0)", hint: $0.1.title, app: true) }
        }
        let word = typed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? typed
        return commands.filter {
            let name = $0.text.trimmingCharacters(in: .whitespaces)
            return name.hasPrefix(word) && name != word
        }
    }

    public enum ParseError: Error, Equatable, Sendable, LocalizedError {
        /// Doesn't start with `/`.
        case notACommand
        /// A `/` and nothing after it.
        case noName
        /// `/snooze` without a length it knows.
        case snoozeLength(String)
        /// A line break, a tab or another control character: its Enter would go in early.
        case controlCharacter

        public var errorDescription: String? {
            switch self {
            case .notACommand: "Commands start with /. To write to the agent, use the terminal."
            case .noName: "Type a command after the /, or pick one below."
            case .snoozeLength(let given):
                given.isEmpty ? "Snooze for how long? 30m, 1h, 2h or tomorrow." : "Can't snooze for \"\(given)\": use 30m, 1h, 2h or tomorrow."
            case .controlCharacter: "A command is one line."
            }
        }
    }

    /// Reads a typed line. App command names are matched whatever the case; anything else
    /// starting with `/` is sent as typed (trimmed).
    public static func parse(_ line: String, now: Date = Date(), calendar: Calendar = .current) throws(ParseError) -> QuickCommand {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("/") else { throw .notACommand }
        guard text.count > 1 else { throw .noName }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw .controlCharacter }
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let name = parts[0].lowercased()
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces).lowercased() : ""
        switch name {
        case "/close" where arg.isEmpty: return .close
        case "/unread" where arg.isEmpty: return .mark(.markUnread)
        case "/read" where arg.isEmpty: return .mark(.markRead)
        case "/unsnooze" where arg.isEmpty: return .mark(.unsnooze)
        case "/park" where arg.isEmpty: return .mark(.park)
        case "/unpark" where arg.isEmpty: return .mark(.unpark)
        case "/mute" where arg.isEmpty: return .mark(.mute)
        case "/unmute" where arg.isEmpty: return .mark(.unmute)
        case "/snooze":
            guard let choice = snoozeChoice(arg) else { throw .snoozeLength(arg) }
            return .mark(.snooze(until: choice.until(from: now, calendar: calendar)))
        default:
            // An app command with something after it isn't one of ours: the agent may know it.
            return .send(text)
        }
    }

    static func snoozeChoice(_ arg: String) -> SnoozeChoice? {
        switch arg {
        case "30m", "30min", "30 min": .thirtyMinutes
        case "1h", "60m", "1 h": .oneHour
        case "2h", "2 h": .twoHours
        case "3h", "3 h": .threeHours
        case "tomorrow": .tomorrow
        default: nil
        }
    }
}

public enum CommandError: Error, Equatable, Sendable, LocalizedError {
    /// The agent is waiting on a dialog: typing would answer it. Nothing was typed.
    case waiting(kind: String?)
    /// A menu is on screen: Enter would pick the option under the cursor. Nothing was typed.
    case menuShown
    /// The session has ended.
    case notLive
    /// The ask was answered or replaced, or the agent that asked has left. Nothing was typed.
    case askGone
    /// The connection failed while the text was on its way: it may have been typed. Sending it
    /// again could type it twice.
    case maybeSent
    /// A line break or other control character: its Enter would go in early, splitting the reply.
    case oneLine
    /// The reply was typed, but when herdr-core wrote it the agent was no longer standing by the
    /// ask (`status`: the word it saw then; nil when the agent had left and the terminal was back
    /// at its shell). It may have run as a command, or gone to the next turn's prompt.
    case landedElsewhere(status: String?)
    /// The agent's status changed as the reply went, so the core refused it, but it still stands
    /// by the ask. Nothing was typed: sending again is safe.
    case changedAsSent

    /// The reply may be typed already (or was, somewhere else): don't offer to send it again.
    public var mayHaveBeenTyped: Bool {
        switch self {
        case .maybeSent, .landedElsewhere: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .waiting(let kind):
            let what = switch kind {
            case "permission": "a permission prompt"
            case "question": "a question"
            case "auth": "a login"
            default: "you"
            }
            return "It's waiting on \(what), so the command wasn't typed (it would answer that instead). Answer it first."
        case .menuShown:
            return "It's showing a menu, so the command wasn't typed (Enter would pick an option). Open the terminal to deal with it first."
        case .notLive:
            return "That session has ended."
        case .askGone:
            return "It isn't waiting on that question any more, so the reply wasn't typed. Open the terminal to see where it is."
        case .maybeSent:
            return "The connection dropped as the reply went, so it may have been typed. Open the terminal to check before sending it again."
        case .oneLine:
            return "A reply is one line here: a line break would send it early. Open the terminal for more."
        case .landedElsewhere(let status):
            return status == nil
                ? "The agent left while your reply waited to be typed, so it may have gone to the shell. Check the terminal."
                : "The agent moved on while your reply waited to be typed, so it went to whatever came next. Check the terminal."
        case .changedAsSent:
            return "Its status changed just as your reply went, so nothing was typed. It's still waiting: send it again."
        }
    }
}

extension CoreCalling {
    /// Types a slash command into an agent and presses Enter, unless it's waiting on a dialog.
    ///
    /// Read first, so a command never lands in a prompt: refused while the agent is blocked
    /// (root or sub-agent) or a menu is on screen. Sent without `force`, so herdr-core refuses
    /// it too if a dialog came up meanwhile, and holds it while someone types at the desk.
    public func sendCommand(_ text: String, to terminal: String) async throws {
        let now = try await callDecoding("terminal.get", ["terminal": .string(terminal)], as: Terminal.self)
        guard now.state == "live" else { throw CommandError.notLive }
        if let blocked = now.blockedRecords.first { throw CommandError.waiting(kind: blocked.status.kind) }
        if Choices.menuShown(try await screen(terminal)) { throw CommandError.menuShown }
        _ = try await call("terminal.send", ["terminal": .string(terminal), "text": .string(text)])
    }

    /// Replies to a standing ask (herdr-ask): the text, then Enter, as typing it at the desk.
    ///
    /// Read fresh first, so the reply only goes to the agent still standing by that same ask:
    /// refused when the session ended, a dialog or menu is up (Enter would answer or pick it),
    /// the ask was answered or replaced (the turn moved, it's working, another ask), or no agent
    /// is known to be in front (it left, or the core can't tell: the text might run as a command
    /// at a shell). The screen is read first and the terminal last, so the deciding read sits
    /// right before the send. Sent without `force`, so the core refuses it too if a dialog came
    /// up meanwhile.
    ///
    /// The core holds a send until ~3 s of quiet, or up to a minute while someone types at the
    /// desk, and an agent can leave in that time. The core notices by polling for its shell back
    /// in front (about every 500 ms, on Unix) and then clears the status. Its only check at write
    /// time is `if` (idle or working), so:
    /// - an agent that reports `idle` is sent with `if: idle`: one the core has seen leave makes it
    ///   refuse, and nothing is typed;
    /// - any other word (`done`, as most asks stand) can't be put to the core, so what it reports
    ///   from the moment it wrote is checked after (a status it cleared, a new turn, working):
    ///   any of those throws `landedElsewhere`, so the person is told to look.
    /// Not caught: an agent that left after the core's last poll before the write (the reply
    /// goes to its shell, or to whatever replaced it). Reading what's in front after the write
    /// can't tell that from the reply itself ending the agent or opening an editor, so it isn't
    /// done. A write-time check for any word is a question for herdr-core's maintainers (HEA32).
    ///
    /// A connection that fails on the send itself throws `maybeSent`: the text may be typed.
    public func replyToAsk(_ text: String, terminal: String, askedAt: UInt64) async throws {
        // One line, as a command is (`QuickCommand`): a line break's Enter would go in early.
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw CommandError.oneLine
        }
        let menu = Choices.menuShown(try await screen(terminal))
        let now = try await standing(terminal, askedAt: askedAt)
        if menu { throw CommandError.menuShown }
        var params: [String: JSONValue] = ["terminal": .string(terminal), "text": .string(text)]
        // The one word the core can check as it writes (`SendParams.only_if`, sent as `if`).
        if now.status?.state == "idle" { params["if"] = .string("idle") }
        let sent: JSONValue
        do {
            sent = try await call("terminal.send", params)
        } catch let refused as RPCError {
            // The core said no: nothing was typed. Anything else (closed, timed out) is unknown.
            if case .server(_, _, let kind) = refused {
                // `if: idle` failed: it left or moved on, or only its word changed (idle to done,
                // same turn) with the ask still standing. A fresh read tells which.
                if kind == "status_mismatch" {
                    _ = try await standing(terminal, askedAt: askedAt)
                    throw CommandError.changedAsSent
                }
                throw refused
            }
            throw CommandError.maybeSent
        } catch {
            throw CommandError.maybeSent
        }
        // What the core saw as it wrote: still this turn, and not working. A status that was
        // there before and reads null now means the agent had left (back at its shell); an agent
        // that never reported one has nothing to clear, so only its turn counts. A field the
        // answer doesn't carry at all says nothing.
        let status = sent["status"]?.string
        let turn = sent["turn"]?.number.map { UInt64(max(0, $0)) }
        let cleared = now.status != nil && sent["status"] == .null
        guard !cleared, status != "working", turn.map({ $0 == now.turn }) ?? true else {
            throw CommandError.landedElsewhere(status: status)
        }
    }

    /// The terminal now, if it still stands by the ask the person answered with an agent in
    /// front; else why not (nothing typed).
    private func standing(_ terminal: String, askedAt: UInt64) async throws -> Terminal {
        let now = try await callDecoding("terminal.get", ["terminal": .string(terminal)], as: Terminal.self)
        guard now.state == "live" else { throw CommandError.notLive }
        if let blocked = now.blockedRecords.first { throw CommandError.waiting(kind: blocked.status.kind) }
        guard let ask = AgentLabels.standingAsk(now.labels, turn: now.turn, working: now.status?.isWorking == true),
              ask.askedAt == askedAt, Programs.agentInFront(now) else { throw CommandError.askGone }
        return now
    }
}
