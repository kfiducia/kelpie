import Foundation

/// One made-up agent in the demo: what the core says about it, what its screen shows, and the
/// conversation Claude Code would have written for it.
struct DemoAgent {
    var terminal: Terminal
    /// The screen as plain lines (what `terminal.read` returns).
    var screen: [String]
    /// The session file's lines (JSONL), for the chat view and a finished agent's last answer.
    var transcript: [String] = []
    /// What happens once a waiting prompt is answered.
    var after: After?

    struct After {
        /// The tool call that was waiting, and what it printed once it ran.
        var toolID: String?
        var toolResult: String?
        /// Screen lines added when the answer lands, and the words for it.
        var working: [String]
        var workingTitle: String
        /// Added when the turn ends.
        var epilogue: String
        var epilogueScreen: [String]
    }

    var address: String { terminal.address }
    var isBlocked: Bool { terminal.status?.isBlocked == true }
}

/// The canned desk. Names are invented; nothing here is from a real machine.
enum DemoContent {
    static let home = "/Users/demo"

    /// The core's own name for each demo machine, and the machine it reaches that is asleep.
    static let asleepMachine = "cabin"

    /// The terminals one core lists. `now` is in milliseconds; ages are relative to it, so the
    /// list reads the same whenever the demo starts.
    static func agents(core: String, now: UInt64) -> [DemoAgent] {
        switch core {
        case "studio": studio(now: now)
        case "laptop": laptop(now: now)
        default: []
        }
    }

    private static func ago(_ now: UInt64, minutes: Double) -> UInt64 {
        now - UInt64(minutes * 60_000)
    }

    private static func claude(_ address: String, title: String, folder: String, state: AgentStatus,
                               turn: UInt64, since: UInt64, space: String, pid: Int,
                               labels: [String: String] = [:]) -> Terminal {
        var status = state
        status.app = "claude-code"
        var marks = labels
        marks[SpaceGroups.spaceLabel] = space
        return Terminal(address: address, name: nil, cwd: "\(home)/projects/\(folder)",
                        status: status, turn: turn, statusMs: since, labels: marks, argv: ["claude"],
                        foreground: Foreground(pid: pid, name: "claude", argv: ["claude"], cwd: "\(home)/projects/\(folder)"))
            .titled(title)
    }

    private static func codex(_ address: String, title: String, folder: String, state: AgentStatus,
                              turn: UInt64, since: UInt64, space: String, pid: Int,
                              labels: [String: String] = [:]) -> Terminal {
        var status = state
        status.app = "codex"
        var marks = labels
        marks[SpaceGroups.spaceLabel] = space
        return Terminal(address: address, name: nil, cwd: "\(home)/projects/\(folder)",
                        status: status, turn: turn, statusMs: since, labels: marks, argv: ["codex"],
                        foreground: Foreground(pid: pid, name: "codex", argv: ["codex"], cwd: "\(home)/projects/\(folder)"))
            .titled(title)
    }

    // MARK: - studio

    private static func studio(now: UInt64) -> [DemoAgent] {
        var out: [DemoAgent] = []

        // Waiting on a permission.
        do {
            var chat = DemoChat(session: "studio-t1", cwd: "\(home)/projects/orchard-api")
            chat.user("Clean up the build scripts and drop the old output.")
            chat.say("I'll check what the build leaves behind before removing anything.")
            chat.tool("Bash", ["command": "ls -a build dist", "description": "List the build output"],
                      result: "build:\ncache  manifest.json\n\ndist:\napi.js  api.js.map")
            chat.say("Both folders are generated and checked into nothing. I'll remove them and the cache.")
            let rm = chat.tool("Bash", ["command": "rm -rf dist build/cache", "description": "Remove old build output"], result: nil)
            let command = "rm -rf dist build/cache"
            out.append(DemoAgent(
                terminal: claude("t1", title: "Tidy build scripts", folder: "orchard-api",
                                 state: AgentStatus(state: "blocked", kind: "permission", msg: "Run: \(command)"),
                                 turn: 2, since: ago(now, minutes: 3), space: "s1", pid: 41001),
                screen: Screens.conversation(folder: "orchard-api", prompt: "Clean up the build scripts and drop the old output.", body: [
                    "● I'll check what the build leaves behind before removing anything.",
                    "",
                    "● Bash(ls -a build dist)",
                    "  ⎿  build:",
                    "     cache  manifest.json",
                    "     dist:",
                    "     api.js  api.js.map",
                    "",
                    "● Both folders are generated and checked into nothing. I'll remove them",
                    "  and the cache.",
                ], dialog: [
                    "────────────────────────────────────────────────────────────",
                    " Bash command",
                    "",
                    "   \(command)",
                    "   Remove old build output",
                    "",
                    " Do you want to proceed?",
                    " ❯ 1. Yes",
                    "   2. Yes, and don't ask again for rm commands in orchard-api",
                    "   3. No, and tell Claude what to do differently (esc)",
                    "",
                    " Esc to cancel",
                ]),
                transcript: chat.lines,
                after: DemoAgent.After(
                    toolID: rm, toolResult: "",
                    working: ["  ⎿  Done", "", "● Removing the two folders and re-running the build to confirm it still passes."],
                    workingTitle: "Tidy build scripts",
                    epilogue: "Cleaned up. `dist/` and `build/cache/` are gone and the build still passes: it recreates only what it needs.",
                    epilogueScreen: ["", "● Cleaned up. dist/ and build/cache/ are gone and the build still passes."])))
        }

        // Waiting on a question with a menu.
        do {
            var chat = DemoChat(session: "studio-t2", cwd: "\(home)/projects/orchard-api")
            chat.user("Plan the migration for the orders table.")
            chat.say("The orders table is read-heavy and has two writers. Before I draft the migration I need to know the target.")
            let ask = chat.tool("AskUserQuestion", ["question": "Which database should the migration target?"], result: nil)
            out.append(DemoAgent(
                terminal: claude("t2", title: "Orders migration", folder: "orchard-api",
                                 state: AgentStatus(state: "blocked", kind: "question",
                                                    msg: "Which database should the migration target? (Postgres · SQLite · Keep both)"),
                                 turn: 1, since: ago(now, minutes: 9), space: "s1", pid: 41002),
                screen: Screens.conversation(folder: "orchard-api", prompt: "Plan the migration for the orders table.", body: [
                    "● The orders table is read-heavy and has two writers. Before I draft the",
                    "  migration I need to know the target.",
                ], dialog: [
                    "────────────────────────────────────────────────────────────",
                    " Which database should the migration target?",
                    "",
                    " ❯ 1. Postgres (Recommended)",
                    "   2. SQLite",
                    "   3. Keep both",
                    "",
                    " Esc to cancel",
                ]),
                transcript: chat.lines,
                after: DemoAgent.After(
                    toolID: ask, toolResult: "Answered.",
                    working: ["  ⎿  Answered", "", "● Drafting the migration."],
                    workingTitle: "Orders migration",
                    epilogue: "The migration plan is in `docs/orders-migration.md`: three steps, each reversible.",
                    epilogueScreen: ["", "● The migration plan is in docs/orders-migration.md: three steps."])))
        }

        // Working.
        do {
            var chat = DemoChat(session: "studio-t3", cwd: "\(home)/projects/recipe-app")
            chat.user("Add pagination to the recipes list.")
            chat.say("I'll start with the query, then the list screen.")
            _ = chat.tool("Read", ["file_path": "\(home)/projects/recipe-app/src/recipes.ts"], result: "export async function listRecipes() { /* ... */ }")
            _ = chat.tool("Edit", ["file_path": "\(home)/projects/recipe-app/src/recipes.ts", "old_string": "listRecipes()", "new_string": "listRecipes(page)"], result: "Edited.")
            out.append(DemoAgent(
                terminal: codex("t3", title: "Recipe pagination", folder: "recipe-app",
                                state: AgentStatus(state: "working", msg: "Editing src/recipes.ts"),
                                turn: 4, since: ago(now, minutes: 2), space: "s1", pid: 41003),
                screen: Screens.conversation(folder: "recipe-app", prompt: "Add pagination to the recipes list.", body: [
                    "● I'll start with the query, then the list screen.",
                    "",
                    "● Read(src/recipes.ts)",
                    "● Update(src/recipes.ts)",
                    "  ⎿  Added a page parameter to listRecipes",
                    "",
                    "✻ Working… (esc to interrupt)",
                ], dialog: []),
                transcript: chat.lines))
        }

        // Finished, not looked at yet.
        do {
            var chat = DemoChat(session: "studio-t4", cwd: "\(home)/projects/orchard-api")
            chat.user("Write the release notes for 0.4.")
            chat.say("I read the merged changes since 0.3 and grouped them.")
            chat.say("""
            Release notes for 0.4 are in `CHANGELOG.md`.

            - **Faster search:** results now stream in as you type.
            - **Orders export:** a CSV download from the orders screen.
            - **Fixes:** the login redirect loop and a crash on empty carts.
            """)
            out.append(DemoAgent(
                terminal: claude("t4", title: "Release notes", folder: "orchard-api",
                                 state: AgentStatus(state: "done"), turn: 3, since: ago(now, minutes: 12), space: "s2", pid: 41004,
                                 labels: [AgentLabels.seen: "2"]),
                screen: Screens.conversation(folder: "orchard-api", prompt: "Write the release notes for 0.4.", body: [
                    "● Release notes for 0.4 are in CHANGELOG.md.",
                    "",
                    "  - Faster search: results now stream in as you type.",
                    "  - Orders export: a CSV download from the orders screen.",
                    "  - Fixes: the login redirect loop and a crash on empty carts.",
                ], dialog: []),
                transcript: chat.lines))
        }

        // Idle (finished and looked at).
        do {
            var chat = DemoChat(session: "studio-t5", cwd: "\(home)/projects/garden-site")
            chat.user("Rename the config keys to snake_case.")
            chat.say("""
            All config keys are snake_case now, and the loader accepts the old names for one release.
            """)
            out.append(DemoAgent(
                terminal: claude("t5", title: "Rename config keys", folder: "garden-site",
                                 state: AgentStatus(state: "idle"), turn: 5, since: ago(now, minutes: 55), space: "s2", pid: 41005,
                                 labels: [AgentLabels.seen: "5"]),
                screen: Screens.conversation(folder: "garden-site", prompt: "Rename the config keys to snake_case.", body: [
                    "● All config keys are snake_case now, and the loader accepts the old",
                    "  names for one release.",
                ], dialog: []),
                transcript: chat.lines))
        }

        // On a machine that is asleep: the core reaches it and lists its last snapshot.
        do {
            out.append(DemoAgent(
                terminal: claude("\(asleepMachine)/t1", title: "Rotate logs", folder: "tide-tables",
                                 state: AgentStatus(state: "working", msg: "Rotating logs"),
                                 turn: 2, since: ago(now, minutes: 25), space: "s3", pid: 41006),
                screen: Screens.conversation(folder: "tide-tables", prompt: "Rotate the log files.", body: [
                    "✻ Working… (esc to interrupt)",
                ], dialog: [])))
        }
        return out
    }

    // MARK: - laptop

    private static func laptop(now: UInt64) -> [DemoAgent] {
        var out: [DemoAgent] = []

        do {
            var chat = DemoChat(session: "laptop-t1", cwd: "\(home)/projects/garden-site")
            chat.user("Draft the changelog for this week.")
            chat.say("Reading the merged pull requests.")
            _ = chat.tool("Bash", ["command": "git log --oneline --since=1.week", "description": "Recent commits"],
                          result: "a1b2c3d Fix the watering schedule\ne4f5a6b Add a frost warning banner")
            out.append(DemoAgent(
                terminal: claude("t1", title: "Draft changelog", folder: "garden-site",
                                 state: AgentStatus(state: "working", msg: "Reading the merged changes"),
                                 turn: 1, since: ago(now, minutes: 1), space: "s1", pid: 52001),
                screen: Screens.conversation(folder: "garden-site", prompt: "Draft the changelog for this week.", body: [
                    "● Reading the merged pull requests.",
                    "",
                    "● Bash(git log --oneline --since=1.week)",
                    "  ⎿  a1b2c3d Fix the watering schedule",
                    "     e4f5a6b Add a frost warning banner",
                    "",
                    "✻ Working… (esc to interrupt)",
                ], dialog: []),
                transcript: chat.lines))
        }

        out.append(DemoAgent(
            terminal: codex("t2", title: "Flaky tide test", folder: "tide-tables",
                            state: AgentStatus(state: "error", msg: "Tests failed to start: port 4000 is in use"),
                            turn: 3, since: ago(now, minutes: 18), space: "s2", pid: 52002),
            screen: Screens.conversation(folder: "tide-tables", prompt: "Fix the flaky tide test.", body: [
                "● Running the test suite.",
                "",
                "✗ Tests failed to start: port 4000 is in use",
            ], dialog: [])))

        // Snoozed for a while: folds into its own section.
        do {
            var chat = DemoChat(session: "laptop-t3", cwd: "\(home)/projects/tide-tables")
            chat.user("Look into the slow chart on the tides page.")
            chat.say("The chart redraws on every tick. Memoising the series brings it from 900 ms to 40 ms.")
            let snooze = String(now + 2 * 3_600_000)
            out.append(DemoAgent(
                terminal: claude("t3", title: "Tides chart speed-up", folder: "tide-tables",
                                 state: AgentStatus(state: "done"), turn: 2, since: ago(now, minutes: 70), space: "s2", pid: 52003,
                                 labels: [AgentLabels.seen: "2", AgentLabels.snooze: snooze]),
                screen: Screens.conversation(folder: "tide-tables", prompt: "Look into the slow chart on the tides page.", body: [
                    "● The chart redraws on every tick. Memoising the series brings it from",
                    "  900 ms to 40 ms.",
                ], dialog: []),
                transcript: chat.lines))
        }
        return out
    }

    // MARK: - Documents

    /// The desktop layout document (`herdr-app`): the spaces the list can group by.
    static func layout(core: String) -> JSONValue {
        func space(_ id: String, _ name: String, _ folder: String, tabs: Int) -> JSONValue {
            .object(["id": .string(id), "name": .string(name), "folder": .string("\(home)/projects/\(folder)"),
                     "tabs": .array((0..<tabs).map { .object(["id": .string("\(id)-tab\($0)")]) })])
        }
        let spaces: [JSONValue] = core == "studio"
            ? [space("s1", "Orchard API", "orchard-api", tabs: 3), space("s2", "Release 0.4", "garden-site", tabs: 2),
               space("s3", "Tides", "tide-tables", tabs: 1)]
            : [space("s1", "Garden site", "garden-site", tabs: 1), space("s2", "Tides", "tide-tables", tabs: 2)]
        return .object(["spaces": .array(spaces)])
    }

    /// The Claude plan usage file the phone reads from each machine.
    static func planLimits(now: Date) -> String {
        let at = now.timeIntervalSince1970
        let json: JSONValue = .object([
            "v": .number(1),
            "accounts": .object(["demo": .object([
                "label": .string("demo@example.com"),
                "at": .number((at - 30) * 1000),
                "five_hour": .object(["used_percentage": .number(34), "resets_at": .number(at + 2 * 3600)]),
                "seven_day": .object(["used_percentage": .number(19), "resets_at": .number(at + 3 * 86400)]),
            ])]),
        ])
        return String(decoding: (try? JSONEncoder().encode(json)) ?? Data(), as: UTF8.self)
    }
}

extension Terminal {
    fileprivate func titled(_ title: String) -> Terminal {
        var copy = self
        copy.title = title
        return copy
    }
}

/// Screens as plain lines, in the shape of the programs the demo stands in for.
enum Screens {
    /// A session's screen: a header, the person's prompt, the agent's words, then any dialog.
    static func conversation(folder: String, prompt: String, body: [String], dialog: [String]) -> [String] {
        var lines = [
            " Claude Code",
            " ~/projects/\(folder)",
            "",
            "> \(prompt)",
            "",
        ]
        lines += body
        if !dialog.isEmpty { lines += [""] + dialog }
        return lines
    }

    /// The lines as the bytes a terminal stream carries: clear, home, then the text with a few
    /// colours so a screenshot reads like the real thing.
    static func paint(_ lines: [String]) -> Data {
        var out = "\u{1B}[2J\u{1B}[H"
        for (i, line) in lines.enumerated() {
            if i > 0 { out += "\r\n" }
            out += colored(line)
        }
        return Data(out.utf8)
    }

    private static func colored(_ line: String) -> String {
        let reset = "\u{1B}[0m"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("●") { return "\u{1B}[1;37m●\(reset)" + line.dropFirst() }
        if line.hasPrefix(">") { return "\u{1B}[36m\(line)\(reset)" }
        if line.hasPrefix("✻") { return "\u{1B}[33m\(line)\(reset)" }
        if line.hasPrefix("✗") { return "\u{1B}[31m\(line)\(reset)" }
        if trimmed.hasPrefix("❯") { return "\u{1B}[1;36m\(line)\(reset)" }
        if trimmed.hasPrefix("Esc to cancel") || line.hasPrefix("───") || line.hasPrefix("  ⎿") {
            return "\u{1B}[2m\(line)\(reset)"
        }
        return line
    }
}

/// A Claude Code session file being built line by line.
struct DemoChat {
    private(set) var lines: [String] = []
    private let session: String
    private let cwd: String
    private var count = 0

    init(session: String, cwd: String) {
        self.session = session
        self.cwd = cwd
    }

    private mutating func next(_ kind: String) -> String {
        count += 1
        return "demo-\(session)-\(kind)-\(count)"
    }

    private mutating func append(_ object: [String: Any]) {
        var line = object
        line["cwd"] = cwd
        line["sessionId"] = session
        line["isSidechain"] = false
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        lines.append(String(decoding: data, as: UTF8.self))
    }

    mutating func user(_ text: String) {
        append(["type": "user", "uuid": next("u"), "message": ["role": "user", "content": text]])
    }

    mutating func say(_ text: String) {
        append(["type": "assistant", "uuid": next("a"), "message": [
            "id": "demo-msg-\(count)", "role": "assistant", "content": [["type": "text", "text": text]],
        ]])
    }

    /// A tool call; with `result` nil it is still running (or waiting on a permission).
    /// Returns the call's id, to attach the result later.
    @discardableResult
    mutating func tool(_ name: String, _ input: [String: Any], result: String?) -> String {
        let id = next("tool")
        append(["type": "assistant", "uuid": next("a"), "message": [
            "id": "demo-msg-\(count)", "role": "assistant",
            "content": [["type": "tool_use", "id": id, "name": name, "input": input]],
        ]])
        if let result { self.result(id, result) }
        return id
    }

    mutating func result(_ id: String, _ text: String) {
        append(["type": "user", "uuid": next("r"), "message": [
            "role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": text]],
        ]])
    }
}
