import Foundation

/// What a Claude Code agent said, read from its transcript: a readable conversation instead of
/// the 40-column terminal, and the final answer a finished row shows.
///
/// Claude Code writes each session to `~/.claude/projects/<folder>/<session id>.jsonl` on the
/// machine it runs on, one JSON object per line, appended as it works. The phone reads it over
/// the existing connection (`machine.exec`), only ever a slice: the last part when it opens, then
/// just the bytes added since. Files reach tens of MB, so the whole file is never read.
///
/// Which file, the way the desktop's fleet mod finds it (`platform-transcripts.js`):
/// 1. Claude Code's own record of its process, `~/.claude/sessions/<pid>.json`, names the
///    session; the pid is the terminal's foreground process (`terminal.get` → `foreground.pid`).
/// 2. Else the session id fleet puts in the terminal's `fleet.run` label (`<pid>:<session id>`).
/// 3. Else the newest `.jsonl` in the folder for the program's working directory.
public enum Transcript {
    // MARK: - Finding the file

    /// What the phone knows about a terminal that leads to its transcript.
    public struct Session: Equatable, Sendable {
        /// The foreground process: Claude Code, when it runs there.
        public var pid: Int?
        /// A session id from the terminal's labels.
        public var hint: String?
        /// Claude Code's folder name for the working directory (`projectDir`).
        public var folder: String
        /// The machine to read on (`machine/t7` terminals), nil for the core's own.
        public var on: String?
        /// Whether Claude Code runs there: other programs (codex, a shell) have no transcript here.
        public var claude: Bool

        public init(pid: Int? = nil, hint: String? = nil, folder: String, on: String? = nil, claude: Bool) {
            self.pid = pid
            self.hint = hint
            self.folder = folder
            self.on = on
            self.claude = claude
        }
    }

    /// The `app` Claude Code's status reports carry.
    public static let claudeApp = "claude-code"

    /// Reads a terminal as `terminal.get` returns it (the phone's `Terminal` leaves out
    /// `foreground`, and the feed never updates it, so it's asked fresh).
    public static func session(_ terminal: JSONValue) -> Session {
        let fg = terminal["foreground"]
        let fgName = fg?["name"]?.string ?? ""
        let app = terminal["status"]?["app"]?.string
        let claude = app == claudeApp || (app == nil && fgName == "claude")
        // Claude Code's folder comes from where it started: the process's own directory, when it's
        // the one running there (someone may have cd'd after the terminal opened).
        let cwd = (fgName == "claude" ? fg?["cwd"]?.string : nil) ?? terminal["cwd"]?.string ?? ""
        let address = terminal["address"]?.string ?? ""
        let on = address.lastIndex(of: "/").map { String(address[..<$0]) }
        var labels: [String: String] = [:]
        if case .object(let raw)? = terminal["labels"] {
            for (k, v) in raw { if let s = v.string { labels[k] = s } }
        }
        let pid = fg?["pid"]?.number.flatMap { $0 > 0 && $0 < 1e9 ? Int($0) : nil }
        return Session(pid: pid, hint: sessionHint(labels), folder: projectDir(cwd), on: on, claude: claude)
    }

    /// The session id in fleet's `fleet.run` label (`<pid>:<session id>`), if it looks like one.
    public static func sessionHint(_ labels: [String: String]) -> String? {
        guard let run = labels["fleet.run"], let colon = run.lastIndex(of: ":") else { return nil }
        let id = String(run[run.index(after: colon)...])
        return isSessionID(id) ? id : nil
    }

    /// Letters, digits and dashes only (a UUID): it goes into a file name on the Mac.
    public static func isSessionID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && !s.hasPrefix("-") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// Claude Code's folder name for a working directory: every character but a letter or digit
    /// becomes `-` (`/Users/me/x.y` → `-Users-me-x-y`). Past 200 characters Claude Code adds a hash
    /// of its own, so the read finds that folder by its first 200 characters instead.
    public static func projectDir(_ cwd: String) -> String {
        String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// Finds the file and prints a slice of it. Arguments: pid, session hint, folder, the file
    /// read last time, the byte to read from (-1: the last `budget` bytes), and the budget.
    ///
    /// A pid or hint is tried first; then the file read last time; the newest in the folder only
    /// when a folder is passed (the first read), so a later read never jumps to another session
    /// that happens to share the folder. A different file than last time, or one that shrank,
    /// is read from its end like a first read.
    ///
    /// Prints `how<TAB>size<TAB>start<TAB>path`, a newline, then the bytes from `start`.
    /// Exit 3: nothing found.
    public static let readScript = #"""
    p="$1"; s="$2"; c="$3"; k="$4"; o="$5"; n="$6"; r="$HOME/.claude"; f=""; how=""
    if [ -n "$p" ] && [ -f "$r/sessions/$p.json" ]; then
      i=$(sed -n 's/.*"sessionId" *: *"\([0-9A-Za-z-]*\)".*/\1/p' "$r/sessions/$p.json" | head -n 1)
      if [ -n "$i" ]; then f=$(ls -t "$r"/projects/*/"$i".jsonl 2>/dev/null | head -n 1); [ -n "$f" ] && how=session; fi
    fi
    if [ -z "$f" ] && [ -n "$s" ]; then f=$(ls -t "$r"/projects/*/"$s".jsonl 2>/dev/null | head -n 1); [ -n "$f" ] && how=label; fi
    if [ -z "$f" ] && [ -n "$k" ] && [ -f "$k" ]; then f="$k"; how=known; fi
    if [ -z "$f" ] && [ -n "$c" ]; then
      d="$r/projects/$c"
      if [ ! -d "$d" ] && [ ${#c} -gt 200 ]; then d=$(ls -d "$r/projects/$(printf '%s' "$c" | cut -c1-200)"-* 2>/dev/null | head -n 1); fi
      if [ -n "$d" ] && [ -d "$d" ]; then f=$(ls -t "$d"/*.jsonl 2>/dev/null | head -n 1); [ -n "$f" ] && how=newest; fi
    fi
    [ -n "$f" ] && [ -f "$f" ] || exit 3
    z=$(wc -c < "$f" | tr -d ' ')
    if [ "$f" != "$k" ] || [ "$o" -lt 0 ] || [ "$o" -gt "$z" ]; then o=$((z > n ? z - n : 0)); fi
    printf '%s\t%s\t%s\t%s\n' "$how" "$z" "$o" "$f"
    if [ "$o" -lt "$z" ]; then tail -c "+$((o + 1))" "$f" | head -c "$n"; fi
    exit 0
    """#

    /// `machine.exec`'s params for one read. `known`/`from`: the file and byte offset the last
    /// read reached (nil on the first). The folder is only sent on the first read.
    public static func execParams(_ session: Session, known: String?, from: Int?, budget: Int) -> [String: JSONValue] {
        let argv = ["sh", "-c", readScript, "sh",
                    session.pid.map(String.init) ?? "", session.hint.flatMap { isSessionID($0) ? $0 : nil } ?? "",
                    known == nil ? session.folder : "", known ?? "", String(from ?? -1), String(max(1, budget))]
        var params: [String: JSONValue] = ["argv": .array(argv.map { .string($0) }), "timeout": .number(10)]
        if let on = session.on { params["on"] = .string(on) }
        return params
    }

    /// One slice of the file.
    public struct Read: Equatable, Sendable {
        /// How it was found: session, label, known or newest.
        public var how: String
        public var path: String
        public var size: Int
        /// Where `bytes` start in the file.
        public var start: Int
        public var bytes: Data

        public init(how: String, path: String, size: Int, start: Int, bytes: Data) {
            self.how = how
            self.path = path
            self.size = size
            self.start = start
            self.bytes = bytes
        }
    }

    /// The read script ran but didn't work (no `sh` on Windows, a timeout): not the same as
    /// "no transcript", so it's worth trying again.
    public enum ReadError: Error, Equatable, Sendable {
        case failed(code: Int?, timedOut: Bool)
    }

    /// The script's output (`machine.exec`'s stdout, decoded from base64). Nil if malformed.
    public static func read(_ stdout: Data) -> Read? {
        guard let nl = stdout.firstIndex(of: 10) else { return nil }
        let header = String(decoding: stdout[stdout.startIndex..<nl], as: UTF8.self)
        let parts = header.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let size = Int(parts[1]), let start = Int(parts[2]), !parts[3].isEmpty else { return nil }
        return Read(how: parts[0], path: parts[3], size: size, start: start, bytes: Data(stdout[stdout.index(after: nl)...]))
    }

    /// Where reading the file has got to, and which whole lines each read adds.
    public struct Cursor: Equatable, Sendable {
        public private(set) var path: String?
        /// The next byte to read: always the start of a line.
        public private(set) var offset: Int?
        /// The read started part-way into the file: earlier messages aren't shown.
        public private(set) var cutHead = false
        /// The bytes at `offset` continue a line too long for one read: skip to its end.
        private var skipping = false
        /// How many bytes a read asks for (unless `take` is told otherwise).
        public let budget: Int
        /// The last read filled its budget and moved on: more is waiting, read again soon. (A file
        /// that ends in a half-written line doesn't count: that's read again at the usual pace.)
        public private(set) var more = false

        public init(budget: Int) { self.budget = budget }

        /// The lines a read adds. `reset` is true when it starts over (another file, or the
        /// file shrank): whatever was shown from before must go. `asked`: the read's budget, when
        /// it wasn't `budget`.
        public mutating func take(_ read: Read, asked: Int? = nil) -> (lines: [Substring], reset: Bool) {
            let asked = asked ?? budget
            let before = read.start == offset && read.path == path ? offset : nil
            defer { more = read.bytes.count >= asked && offset != before }
            let reset = read.path != path || read.start != offset
            if reset {
                path = read.path
                cutHead = read.start > 0
                // A read from the end starts mid-line.
                skipping = read.start > 0
            }
            var data = read.bytes[...]
            var at = read.start
            if skipping {
                guard let nl = data.firstIndex(of: 10) else {
                    offset = at + data.count
                    return ([], reset)
                }
                at += data.distance(from: data.startIndex, to: nl) + 1
                data = data[data.index(after: nl)...]
                skipping = false
            }
            guard let last = data.lastIndex(of: 10) else {
                // No line end: a line still being written (read it again next time), unless the
                // whole budget was one line, which is skipped rather than read forever. (After a
                // skipped head it may just be the line being written: read on from its start.)
                if read.bytes.count >= asked && at == read.start {
                    offset = at + data.count
                    skipping = true
                } else {
                    offset = at
                }
                return ([], reset)
            }
            let whole = data[data.startIndex..<last]
            offset = at + data.distance(from: data.startIndex, to: last) + 1
            let text = String(decoding: whole, as: UTF8.self)
            return (text.split(separator: "\n", omittingEmptySubsequences: true), reset)
        }
    }

    // MARK: - The conversation

    /// What the chat shows: the person's prompts, the agent's answers, its tool calls (one line
    /// each) and sub-agent runs, in order. Built line by line as the file grows.
    public struct Conversation: Equatable, Sendable {
        public struct Entry: Equatable, Sendable, Identifiable {
            public var id: String
            public var kind: Kind
        }

        public enum Kind: Equatable, Sendable {
            case user(String)
            /// Markdown.
            case assistant(String)
            case tool(Tool)
            case agent(Agent)
            /// A line between messages: compacted, interrupted.
            case note(String)
        }

        public struct Tool: Equatable, Sendable {
            public var name: String
            /// "Ran: npm test", "Edited src/x.ts".
            public var summary: String
            /// The call's input, as text.
            public var detail: String
            /// What it returned (cut short); nil while it runs.
            public var result: String?
            public var failed = false
        }

        public struct Agent: Equatable, Sendable {
            public enum State: String, Equatable, Sendable { case running, done, failed }
            public var description: String
            /// The sub-agent type (`general-purpose`, `Explore`).
            public var type: String
            public var prompt: String
            public var state: State
            /// Its final report (markdown, cut short).
            public var result: String?
        }

        public private(set) var entries: [Entry] = []
        /// Where each tool call is, by its id, for its result.
        private var calls: [String: Int] = [:]
        private var seen: Set<String> = []
        /// The last prompt the person sent.
        private var lastPrompt: Int?
        /// The assistant message the last entry belongs to, so its text blocks join up.
        private var lastMessage: String?
        /// The session's working directory, for shorter paths.
        public private(set) var cwd = ""
        private var notes = 0

        /// Results and inputs are kept this long at most.
        static let keep = 4000

        public init() {}

        public init(lines: some Sequence<some StringProtocol>) {
            add(lines)
        }

        public mutating func add(_ lines: some Sequence<some StringProtocol>) {
            for line in lines { add(line: line) }
        }

        /// The agent's last text since the person's last prompt (nil if it hasn't said anything
        /// since, or the prompt is all there is).
        public var finalAnswer: String? {
            for entry in entries[((lastPrompt ?? -1) + 1)...].reversed() {
                if case .assistant(let text) = entry.kind { return text }
            }
            return nil
        }

        public mutating func add(line: some StringProtocol) {
            // Most lines are bookkeeping (attachments, request copies, snapshots): only these
            // three kinds are worth parsing.
            guard line.contains(#""type":"user""#) || line.contains(#""type":"assistant""#) || line.contains(#""type":"system""#),
                  let data = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { return }
            // A sub-agent's own lines: its card shows it.
            if obj["isSidechain"] as? Bool == true { return }
            if let uuid = obj["uuid"] as? String {
                guard seen.insert(uuid).inserted else { return }
            }
            if cwd.isEmpty, let c = obj["cwd"] as? String { cwd = c }
            let uuid = obj["uuid"] as? String ?? "line-\(entries.count)"
            let message = obj["message"] as? [String: Any]
            switch type {
            case "user": user(obj, message, uuid)
            case "assistant": assistant(message, uuid)
            case "system":
                if obj["subtype"] as? String == "compact_boundary" { note("Conversation compacted") }
            default: break
            }
        }

        private mutating func user(_ obj: [String: Any], _ message: [String: Any]?, _ uuid: String) {
            if obj["isMeta"] as? Bool == true { return }
            if obj["isCompactSummary"] as? Bool == true {
                note("Earlier conversation compacted")
                return
            }
            var texts: [String] = []
            if let s = message?["content"] as? String {
                texts = [s]
            } else if let blocks = message?["content"] as? [[String: Any]] {
                let results = blocks.filter { $0["type"] as? String == "tool_result" }
                for block in results {
                    finish(block, use: results.count == 1 ? obj["toolUseResult"] as? [String: Any] : nil)
                }
                // Text beside a tool result is context Claude Code added, not the person.
                if results.isEmpty {
                    texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                }
            }
            let text = texts.joined(separator: "\n")
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>") {
                notified(text)
                return
            }
            guard !text.isEmpty, let shown = Self.said(text) else { return }
            if shown.hasPrefix("[Request interrupted") {
                note("Interrupted")
                return
            }
            lastMessage = nil
            entries.append(Entry(id: uuid, kind: .user(String(shown.prefix(20000)))))
            lastPrompt = entries.count - 1
        }

        /// What the person typed, from a user line's text: slash commands and `!` lines as typed,
        /// Claude Code's own wrappers (command output, reminders, background-task notices) dropped.
        static func said(_ raw: String) -> String? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("<task-notification>") { return nil }
            if let name = tag("command-name", in: text) {
                let args = tag("command-args", in: text) ?? ""
                return args.isEmpty ? name : name + " " + args
            }
            if let input = tag("bash-input", in: text) { return "! " + input }
            for wrapper in ["<local-command-stdout>", "<local-command-stderr>", "<local-command-caveat>",
                            "<bash-stdout>", "<bash-stderr>", "<command-message>"] where text.hasPrefix(wrapper) {
                return nil
            }
            let cleaned = removing("system-reminder", from: text).trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }

        private mutating func assistant(_ message: [String: Any]?, _ uuid: String) {
            guard let blocks = message?["content"] as? [[String: Any]] else { return }
            let messageID = message?["id"] as? String
            for (i, block) in blocks.enumerated() {
                switch block["type"] as? String {
                case "text":
                    guard let text = block["text"] as? String,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    // One reply comes as several lines (one block each): its texts join up.
                    if let messageID, messageID == lastMessage, case .assistant(let before)? = entries.last?.kind {
                        entries[entries.count - 1].kind = .assistant(before + "\n\n" + text)
                    } else {
                        entries.append(Entry(id: i == 0 ? uuid : "\(uuid)-\(i)", kind: .assistant(text)))
                    }
                    lastMessage = messageID
                case "tool_use":
                    guard let id = block["id"] as? String, calls[id] == nil else { continue }
                    let name = block["name"] as? String ?? "tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    calls[id] = entries.count
                    if name == "Agent" || name == "Task" {
                        entries.append(Entry(id: id, kind: .agent(Agent(
                            description: input["description"] as? String ?? "Sub-agent",
                            type: input["subagent_type"] as? String ?? "agent",
                            prompt: Self.cut(input["prompt"] as? String ?? ""), state: .running, result: nil))))
                    } else {
                        entries.append(Entry(id: id, kind: .tool(Tool(
                            name: name, summary: Transcript.summary(name, input, cwd: cwd),
                            detail: Self.cut(Transcript.detail(name, input)), result: nil))))
                    }
                    lastMessage = messageID
                default:
                    break // thinking, and anything newer
                }
            }
        }

        /// A tool result: its call gets the result (an agent run that was only launched keeps running).
        private mutating func finish(_ block: [String: Any], use: [String: Any]?) {
            guard let id = block["tool_use_id"] as? String, let at = calls[id], at < entries.count else { return }
            let text = Self.cut(Self.text(block["content"]))
            let failed = block["is_error"] as? Bool == true
            switch entries[at].kind {
            case .tool(var tool):
                tool.result = text
                tool.failed = failed
                entries[at].kind = .tool(tool)
            case .agent(var agent):
                // Two results in one line leave `use` unknown: the launch notice's own words say it.
                let launched = use?["status"] as? String == "async_launched" || use?["isAsync"] as? Bool == true
                    || (use == nil && text.hasPrefix("Async agent launched"))
                if failed {
                    agent.state = .failed
                    agent.result = text
                } else if !launched {
                    agent.state = .done
                    agent.result = text
                }
                entries[at].kind = .agent(agent)
            default:
                break
            }
        }

        /// A background run finished (`<task-notification>`): its card gets the report.
        private mutating func notified(_ text: String) {
            guard let id = Self.tag("tool-use-id", in: text), let at = calls[id], at < entries.count,
                  case .agent(var agent) = entries[at].kind else { return }
            let status = Self.tag("status", in: text) ?? "completed"
            agent.state = status == "completed" ? .done : ["failed", "killed", "stopped"].contains(status) ? .failed : agent.state
            if let report = Self.tag("result", in: text) ?? Self.tag("summary", in: text) { agent.result = Self.cut(report) }
            entries[at].kind = .agent(agent)
        }

        private mutating func note(_ words: String) {
            notes += 1
            lastMessage = nil
            entries.append(Entry(id: "note-\(notes)", kind: .note(words)))
        }

        static func cut(_ s: String) -> String {
            s.count > keep ? String(s.prefix(keep)) + "\n…" : s
        }

        /// A tool result's text: a string, or text blocks.
        static func text(_ content: Any?) -> String {
            if let s = content as? String { return s }
            if let blocks = content as? [[String: Any]] {
                return blocks.compactMap { b -> String? in
                    switch b["type"] as? String {
                    case "text": b["text"] as? String
                    case "image": "[image]"
                    default: nil
                    }
                }.joined(separator: "\n")
            }
            return ""
        }

        /// The text inside `<name>…</name>` (the first one).
        static func tag(_ name: String, in text: String) -> String? {
            guard let open = text.range(of: "<\(name)>"),
                  let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
            return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        static func removing(_ name: String, from text: String) -> String {
            var text = text
            while let open = text.range(of: "<\(name)>") {
                guard let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else {
                    text.removeSubrange(open.lowerBound...)
                    break
                }
                text.removeSubrange(open.lowerBound..<close.upperBound)
            }
            return text
        }
    }

    // MARK: - Tool calls in a line

    /// One line for a tool call: "Ran: npm test", "Edited src/x.ts".
    public static func summary(_ name: String, _ input: [String: Any], cwd: String = "") -> String {
        func s(_ key: String) -> String { firstLine(input[key] as? String ?? "") }
        func path(_ key: String) -> String { short(s(key), cwd: cwd) }
        let words: String = switch name {
        case "Bash", "PowerShell": "Ran: " + s("command")
        case "Edit", "MultiEdit", "NotebookEdit": "Edited " + path(input["file_path"] != nil ? "file_path" : "notebook_path")
        case "Write": "Wrote " + path("file_path")
        case "Read": "Read " + path("file_path")
        case "Grep": "Searched for " + s("pattern")
        case "Glob": "Listed " + s("pattern")
        case "WebFetch": "Fetched " + s("url")
        case "WebSearch": "Searched the web: " + s("query")
        case "TodoWrite": "Updated the to-do list"
        case "AskUserQuestion":
            "Asked: " + firstLine(((input["questions"] as? [[String: Any]])?.first?["question"] as? String) ?? "")
        case "ToolSearch": "Loaded tools"
        case "Skill": "Used skill " + s("skill")
        case "SendMessage": "Messaged " + s("to")
        default:
            if name.hasPrefix("mcp__"), case let parts = name.components(separatedBy: "__"), parts.count >= 3 {
                parts[1] + ": " + parts[2...].joined(separator: "__")
            } else {
                name + ((input.values.first(where: { $0 is String }) as? String).map { " " + firstLine($0) } ?? "")
            }
        }
        return String(words.prefix(160))
    }

    /// A tool call's input as text, for when its line is opened.
    public static func detail(_ name: String, _ input: [String: Any]) -> String {
        switch name {
        case "Bash", "PowerShell": return input["command"] as? String ?? ""
        case "Edit":
            let old = input["old_string"] as? String ?? "", new = input["new_string"] as? String ?? ""
            return (input["file_path"] as? String ?? "") + "\n- " + old.replacingOccurrences(of: "\n", with: "\n- ")
                + "\n+ " + new.replacingOccurrences(of: "\n", with: "\n+ ")
        case "Write": return (input["file_path"] as? String ?? "") + "\n" + (input["content"] as? String ?? "")
        default:
            guard JSONSerialization.isValidJSONObject(input),
                  let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func firstLine(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = t.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? t
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }

    /// A path inside the session's folder without the folder; others by their last two parts.
    static func short(_ path: String, cwd: String) -> String {
        if !cwd.isEmpty, cwd != "/", path.hasPrefix(cwd + "/") { return String(path.dropFirst(cwd.count + 1)) }
        let parts = path.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : path
    }

    // MARK: - Final answer

    /// A final answer as one short paragraph: whitespace collapsed, at most `limit` characters,
    /// "…" if cut (the push sender's rule for a `done` push's body).
    public static func short(_ text: String, limit: Int = 400) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: - Markdown, block by block

    /// The parts of an answer that look different on screen. Inline styling (bold, code, links)
    /// is left in the text for `AttributedString(markdown:)`.
    public enum Block: Equatable, Sendable {
        case text(String)
        case heading(Int, String)
        case code(language: String, text: String)
        /// A table, shown as written (monospaced).
        case table(String)
        case quote(String)
        case rule
    }

    public static func blocks(_ markdown: String) -> [Block] {
        var out: [Block] = []
        var para: [String] = []
        var table: [String] = []
        var quote: [String] = []
        var fence: (marker: String, language: String, lines: [String])?

        func flush() {
            if !para.isEmpty { out.append(.text(para.joined(separator: "\n"))); para = [] }
            if !table.isEmpty { out.append(.table(table.joined(separator: "\n"))); table = [] }
            if !quote.isEmpty { out.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }

        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if trimmed.hasPrefix(open.marker) && trimmed.trimmingCharacters(in: CharacterSet(charactersIn: open.marker)).isEmpty {
                    out.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    fence = nil
                } else {
                    fence?.lines.append(line)
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = String(trimmed.prefix(3))
                fence = (marker, trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces), [])
                continue
            }
            if trimmed.isEmpty {
                flush()
                continue
            }
            if trimmed.hasPrefix("|") {
                if table.isEmpty { flush() }
                table.append(trimmed)
                continue
            } else if !table.isEmpty {
                flush()
            }
            if trimmed.hasPrefix(">") {
                if quote.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            } else if !quote.isEmpty {
                flush()
            }
            let hashes = trimmed.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
                flush()
                out.append(.heading(hashes, trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if trimmed.count >= 3, Set(trimmed.filter { $0 != " " }).count == 1, let c = trimmed.first, "-*_".contains(c) {
                flush()
                out.append(.rule)
                continue
            }
            // List items keep their own line, with a bullet in place of the marker.
            let indent = line.prefix(while: { $0 == " " })
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                para.append(indent + "• " + trimmed.dropFirst(2))
            } else {
                para.append(line)
            }
        }
        if let open = fence { out.append(.code(language: open.language, text: open.lines.joined(separator: "\n"))) }
        flush()
        return out
    }
}

// MARK: - Reading over a connection

extension CoreCalling {
    /// Reads a slice of a terminal's Claude Code transcript (`Transcript.readScript`): the
    /// terminal is asked for its foreground process first, so a restarted Claude Code is followed
    /// to its new session. Nil when there's no transcript (not Claude Code, or none found).
    /// Throws when it couldn't tell (no connection, an older core, the read failed or timed out).
    public func transcript(_ address: String, known: String?, from: Int?, budget: Int) async throws -> Transcript.Read? {
        let terminal = try await call("terminal.get", ["terminal": .string(address)])
        let session = Transcript.session(terminal)
        guard session.claude else { return nil }
        let result = try await call("machine.exec", Transcript.execParams(session, known: known, from: from, budget: budget))
        let code = result["code"]?.number
        if code == 3 { return nil }
        guard code == 0, let out = result["stdout"]?.string.flatMap({ Data(base64Encoded: $0) }),
              let read = Transcript.read(out) else {
            throw Transcript.ReadError.failed(code: code.map { Int($0) }, timedOut: result["timed_out"] == .bool(true))
        }
        return read
    }

    /// Sends a prompt to an agent that isn't waiting on a dialog (`terminal.send` without
    /// `force`: the core refuses it if the program is blocked, so it can't answer a dialog by
    /// accident). Dialogs are answered with `answer(_:to:)`.
    public func prompt(_ text: String, terminal: String) async throws {
        _ = try await call("terminal.send", ["terminal": .string(terminal), "text": .string(text)])
    }
}
