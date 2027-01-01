import Foundation

/// What New session offers to run: the agents the program table can start (`Programs.startable`),
/// a shell, and a typed command, last. Which agents show, and in what order, is the person's
/// choice (`chosen`); until they choose, the agents the machine says it has (`installed`) are
/// added to today's set. The machine's answer never takes an agent away.
public enum NewSessionMenu {
    /// One thing New session can start.
    public enum Choice: Hashable, Sendable, Identifiable {
        /// An agent from the program table, by key.
        case agent(String)
        case shell
        /// Whatever the person types.
        case command

        /// How it's kept in settings: the agent's key, `shell` or `command`.
        public var id: String {
            switch self {
            case .agent(let key): key
            case .shell: Self.shellID
            case .command: Self.commandID
            }
        }

        static let shellID = "shell"
        static let commandID = "command"

        /// The choice kept as `id`; nil for an agent the table no longer has.
        public init?(id: String) {
            switch id {
            case Self.shellID: self = .shell
            case Self.commandID: self = .command
            default:
                guard Programs.entry(id)?.startable == true else { return nil }
                self = .agent(id)
            }
        }

        /// How it shows: the agent's entry, or the table's Shell and Program entries.
        public var entry: Programs.Entry {
            switch self {
            case .agent(let key):
                return Programs.entry(key) ?? Programs.Entry(key: key, name: key, icon: nil, tint: true, tile: "#1c1d21", color: "#ffffff")
            case .shell:
                return Programs.entry("shell") ?? Programs.Entry(key: "shell", name: "Shell", icon: nil, tint: true, tile: "#16241a", color: "#4ec95f")
            case .command:
                var e = Programs.entry("program") ?? Programs.Entry(key: "program", name: "", icon: nil, tint: true, tile: "#1c1d21", color: "#d6d8db")
                e.name = "Command"
                return e
            }
        }

        public var name: String { entry.name }

        /// What starting it runs (`text`: the typed command). An agent runs its table `run`
        /// words as `Launch.Program.run`: quoted for sh in the Unix line, and each quoted for
        /// PowerShell (`& 'codex' '--no-daemon'`) on Windows.
        public func program(command text: String = "") -> Launch.Program {
            switch self {
            case .agent(let key): .run(Programs.entry(key)?.run ?? [key])
            case .shell: .shell
            case .command: .command(text.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    /// Today's set, for a person who hasn't chosen and a machine that hasn't said what it has.
    public static let defaultChosen = ["claude", "codex", Choice.shellID]

    /// Everything the settings can list, in the table's order: every startable agent, then Shell.
    /// (Command is always offered, last.)
    public static var all: [Choice] {
        Programs.startable.map { .agent($0.key) } + [.shell]
    }

    /// What New session offers. `chosen`: the person's list, in their order (nil: they haven't
    /// chosen). `installed`: the agents the machine has, by key (nil: not known).
    /// The machine's answer only ever adds: without a choice it's today's set plus any other
    /// agent the machine has, in the table's order, then Shell. Nothing is taken away, since the
    /// check can miss what a start would find; an agent it didn't find stays, marked (`missing`).
    /// The person's own list is theirs as it is. Command is always last.
    public static func offered(chosen: [String]?, installed: Set<String>?) -> [Choice] {
        let list: [Choice]
        if let chosen {
            list = unique(chosen.compactMap(Choice.init(id:)).filter { $0 != .command })
        } else {
            let agents = Set(defaultChosen).union(installed ?? [])
            list = Programs.startable.filter { agents.contains($0.key) }.map { .agent($0.key) } + [.shell]
        }
        return list + [.command]
    }

    /// How long a machine's answer is trusted before the sheet asks again, and how long after a
    /// check that failed (or couldn't run) before it's tried again.
    public static let answerLifetime: TimeInterval = 10 * 60

    /// Whether opening the sheet should ask the machine again: its last answer (`answered`) is
    /// missing or older than `answerLifetime`, and no failed try (`failed`) is that recent.
    public static func shouldAsk(now: Date, answered: Date?, failed: Date?) -> Bool {
        if let answered, now.timeIntervalSince(answered) < answerLifetime { return false }
        if let failed, now.timeIntervalSince(failed) < answerLifetime { return false }
        return true
    }

    /// An agent the machine's check didn't find (shown dimmed, still startable).
    public static func missing(_ choice: Choice, installed: Set<String>?) -> Bool {
        guard case .agent(let key) = choice, let installed else { return false }
        return !installed.contains(key)
    }

    /// The one picked when the sheet opens: the person's default if it's offered, else the first.
    public static func initial(_ offered: [Choice], preferred: String?) -> Choice {
        offered.first { $0.id == preferred } ?? offered.first ?? .shell
    }

    /// The pick after the offered list changed (the machine's answer came, another machine was
    /// chosen, the settings changed). Until the person taps a chip (`userPicked`) it follows the
    /// default, so a list that grows to include it picks it; after, their pick stays while it's
    /// offered, and only a pick that's gone falls back to the default.
    public static func reselect(_ current: Choice, in offered: [Choice], preferred: String?, userPicked: Bool) -> Choice {
        if userPicked, offered.contains(current) { return current }
        return initial(offered, preferred: preferred)
    }

    /// The "Start with" setting kept only while it names something still shown (or Command);
    /// "" (the first in the list) otherwise, so a hidden default never comes back on its own.
    public static func validPreferred(_ preferred: String, shown: [String]) -> String {
        preferred.isEmpty || preferred == Choice.commandID || shown.contains(preferred) ? preferred : ""
    }

    /// The settings' list: the person's choice first (in their order, shown), then the rest
    /// (hidden), in the order they last left them (`order`, every row's id) and then the table's.
    public static func arranged(chosen: [String]?, order: [String]? = nil) -> [(choice: Choice, shown: Bool)] {
        let shown = unique((chosen ?? defaultChosen).compactMap(Choice.init(id:)).filter { $0 != .command })
        let rest = unique((order ?? []).compactMap(Choice.init(id:)) + all).filter { $0 != .command && !shown.contains($0) }
        return shown.map { ($0, true) } + rest.map { ($0, false) }
    }

    /// Whether a change in the settings' rows makes the list the person's own: only when what's
    /// shown, or its order, changed. Moving hidden rows about only changes their order.
    public static func customises(from old: [(id: String, shown: Bool)], to new: [(id: String, shown: Bool)]) -> Bool {
        old.filter(\.shown).map(\.id) != new.filter(\.shown).map(\.id)
    }

    private static func unique(_ list: [Choice]) -> [Choice] {
        var seen = Set<Choice>()
        return list.filter { seen.insert($0).inserted }
    }

    // MARK: - Which agents a machine has

    /// The commands the check looks for: each startable agent's program (`run`'s first word).
    public static var agentCommands: [String] {
        var seen = Set<String>()
        return Programs.startable.compactMap(\.run.first).filter { seen.insert($0).inserted }
    }

    /// A `machine.exec` line (run by `sh -c`) that asks the person's login, interactive shell,
    /// where the phone starts agents (`Launch.line`: `"$s" -lic '<command>; …'`), which of
    /// `commands` it can run. In that shell the rc files' aliases expand too (Claude's local
    /// installer adds `alias claude=…`), so aliases and functions count: `command -v` reports
    /// them there. Each found one is a marked line, and a last line says the check ran to the
    /// end, since an interactive shell may print its own things (a greeting, a prompt's escapes).
    public static func installedCheckLine(_ commands: [String]) -> String {
        let checks = commands.map { c in
            let word = Launch.shellQuote(c)
            return "command -v \(word) >/dev/null 2>&1 && printf 'herdr-has:%s\\n' \(word);"
        }.joined(separator: " ") + " printf '\\nherdr-check-complete\\n'"
        return "s=\"${SHELL:-/bin/sh}\"; exec \"$s\" -lic " + Launch.shellQuote(checks)
    }

    /// The commands the check found, from its exit code and output. nil means it can't say:
    /// the check didn't run to the end, or it found none at all (a PATH an rc file sets only
    /// for a terminal, say), which a start might still find.
    public static func installed(_ commands: [String], code: Int?, output: String) -> [String]? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard code == 0, lines.contains("herdr-check-complete") else { return nil }
        // As herdr-app reads it: the word after each marker, wherever a prompt's escapes put it.
        let found = Set(output.components(separatedBy: "herdr-has:").dropFirst().compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first.map(String.init)
        })
        let list = commands.filter(found.contains)
        return list.isEmpty ? nil : list
    }

    /// The agents (by key) whose program is among `found` commands.
    public static func agents(withCommands found: [String]) -> Set<String> {
        let found = Set(found)
        return Set(Programs.startable.filter { $0.run.first.map(found.contains) == true }.map(\.key))
    }
}
