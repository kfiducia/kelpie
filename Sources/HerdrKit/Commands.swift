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
        if Choices.parse(try await screen(terminal)) != nil { throw CommandError.menuShown }
        _ = try await call("terminal.send", ["terminal": .string(terminal), "text": .string(text)])
    }
}
