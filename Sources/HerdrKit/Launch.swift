import Foundation

/// Starting a new session on a machine, the way Herdr on the desktop would.
public enum Launch {
    /// A space in the desktop app's layout (the core's `herdr-app` document).
    public struct Space: Identifiable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var folder: String
        public var tabs: Int

        /// What the desktop shows for it: its name, else its folder's last part.
        public var title: String {
            if !name.isEmpty { return name }
            let last = (folder as NSString).lastPathComponent
            return last.isEmpty ? "Home" : last
        }
    }

    /// The desktop layout document on each core.
    public static let layoutDocument = "herdr-app"

    /// The spaces in a `doc.get` result for the layout document (none when Herdr hasn't run there).
    public static func spaces(_ doc: JSONValue) -> [Space] {
        guard case .array(let list)? = doc["value"]?["spaces"] else { return [] }
        return list.compactMap { s in
            guard let id = s["id"]?.string, !id.isEmpty else { return nil }
            var tabs = 0
            if case .array(let t)? = s["tabs"] { tabs = t.count }
            return Space(id: id, name: s["name"]?.string ?? "", folder: s["folder"]?.string ?? "", tabs: tabs)
        }
    }

    /// What to start.
    public enum Program: Equatable, Sendable {
        case claude, codex, shell
        case command(String)
        /// A program and its arguments, word by word (a program table entry's `run`): quoted
        /// for sh where a word needs it, and each word quoted for PowerShell on Windows.
        case run([String])

        /// The command, run as the desktop runs agents (herdr-app `unix_agent_argv`): in the
        /// person's shell as a login, interactive shell (so .zprofile and .zshrc both set PATH),
        /// then that shell stays when it exits, keeping the tab. nil: just the shell.
        var command: String? {
            switch self {
            case .claude: "claude"
            case .codex: "codex"
            case .shell: nil
            case .command(let c): c
            case .run(let words): Launch.shellWords(words)
            }
        }
    }

    /// Words as one sh command: plain ones as they are, any other quoted. The program (the
    /// first word) is never plain with a leading `-` (an option to whatever reads it) and no word
    /// is with a leading `=` (zsh expands `=cmd` to a path).
    public static func shellWords(_ words: [String]) -> String {
        words.enumerated().map { i, w in isPlain(w, first: i == 0) ? w : shellQuote(w) }.joined(separator: " ")
    }

    /// Letters, digits and `-_./=:@+,` only, without a leading `=` (or `-` for the program).
    public static func isPlain(_ w: String, first: Bool) -> Bool {
        !w.isEmpty && !w.hasPrefix("=") && !(first && w.hasPrefix("-"))
            && w.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./=:@+,".contains($0)) }
    }

    /// The `sh -c` line that starts `program`, first moving to `folder` when it's home-relative
    /// (`~`, `~/code`) or empty (home): the core's own directory is no place to start.
    public static func line(_ program: Program, folder: String) -> String {
        let folder = folder.trimmingCharacters(in: .whitespaces)
        var line = ""
        if folder.isEmpty || folder == "~" {
            line = "cd \"$HOME\" && "
        } else if folder.hasPrefix("~/") {
            line = "cd \"$HOME\"" + shellQuote(String(folder.dropFirst())) + " && "
        }
        line += "s=\"${SHELL:-/bin/sh}\"; "
        if let command = program.command {
            line += "exec \"$s\" -lic " + shellQuote(command + "; exec \"$0\" -li") + " \"$s\""
        } else {
            line += "exec \"$s\" -li"
        }
        return line
    }

    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Windows

    /// What kind of machine a core runs on. herdr-core's `hello` and `machine.list` don't say,
    /// so the phone asks the machine's own shell (`platformProbe`).
    public enum Platform: Equatable, Sendable {
        case unix, windows
    }

    /// A `machine.exec` line that tells the platform apart. The core runs a line with `sh -c`,
    /// or on Windows with `%COMSPEC% /d /s /c` (cmd.exe), which expands `%OS%` to `Windows_NT`;
    /// sh prints it as is.
    public static let platformProbe = "echo %OS%"

    /// The platform from what `platformProbe` printed.
    public static func platform(probeOutput: String) -> Platform {
        probeOutput.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Windows_NT") == .orderedSame
            ? .windows : .unix
    }

    /// A drive-letter path (`C:\Users\k`), which only a Windows machine has.
    public static func isWindowsPath(_ path: String) -> Bool {
        let start = Array(path.trimmingCharacters(in: .whitespaces).prefix(3))
        return start.count == 3 && start[0].isASCII && start[0].isLetter && start[1] == ":" && (start[2] == "\\" || start[2] == "/")
    }

    /// The argv that starts `program` on a Windows machine, the way the desktop starts a remote
    /// agent there (herdr-app `powershell_argv`): Windows PowerShell, which every Windows has,
    /// running the program and then staying (`-NoExit`), so the tab stays when it exits.
    /// `~` and an empty folder mean the user profile (`$HOME` in PowerShell); `~\\code` or
    /// `~/code` a folder in it. An absolute folder goes as `cwd` instead (`runParams`).
    public static func powershellArgv(_ program: Program, folder: String) -> [String] {
        let folder = folder.trimmingCharacters(in: .whitespaces)
        var steps: [String] = []
        if folder.isEmpty || folder == "~" {
            steps.append("Set-Location -LiteralPath $HOME -ErrorAction Stop")
        } else if folder.hasPrefix("~/") || folder.hasPrefix("~\\") {
            let rest = String(folder.dropFirst(2))
            steps.append("Set-Location -LiteralPath (Join-Path $HOME " + powershellQuote(rest) + ") -ErrorAction Stop")
        }
        switch program {
        case .shell: break
        // What the person typed is PowerShell already: run it as written.
        case .command(let c): steps.append(c)
        // herdr-app's `powershell_line`: each word a literal string.
        case .run(let words): steps.append("& " + words.map(powershellQuote).joined(separator: " "))
        // `&` runs a program by name, npm's `.cmd` shims too.
        default: if let c = program.command { steps.append("& " + powershellQuote(c)) }
        }
        var argv = ["powershell.exe", "-NoLogo", "-NoExit"]
        if !steps.isEmpty { argv += ["-Command", steps.joined(separator: "; ")] }
        return argv
    }

    /// A PowerShell literal string: single quotes, each quote (PowerShell also treats the curly
    /// ones as quotes) doubled, as herdr-app's `powershell_quote` does.
    public static func powershellQuote(_ s: String) -> String {
        let quotes: Set<Character> = ["'", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}"]
        var out = "'"
        for ch in s {
            if quotes.contains(ch) { out.append(ch) }
            out.append(ch)
        }
        return out + "'"
    }

    /// The label that marks one start from the phone, so a start whose answer never came back
    /// can still be found (and not started twice). Other clients ignore labels they don't know.
    public static let launchLabel = "herdr.launch"

    /// `terminal.run` parameters. With a space, Herdr on the desktop adopts it as a new tab in
    /// that space (`herdr.space`); it outlives nothing and belongs to no parent. `launch` tags
    /// this start (`launchLabel`) so `started(_:in:)` can find it later.
    /// On Windows (`platform`) it's a PowerShell argv (`powershellArgv`), since the core would
    /// hand a `line` to cmd.exe.
    public static func runParams(_ program: Program, folder: String, space: Space?, launch: String? = nil,
                                 size: (cols: Int, rows: Int)? = nil, platform: Platform = .unix) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["no_parent": .bool(true), "outlive_parent": .bool(true)]
        switch platform {
        case .unix: params["line"] = .string(line(program, folder: folder))
        case .windows: params["argv"] = .array(powershellArgv(program, folder: folder).map { .string($0) })
        }
        // An absolute folder goes as cwd, so the core reports a missing one; ~ and empty are
        // handled by the line (or the PowerShell command) itself.
        let folder = folder.trimmingCharacters(in: .whitespaces)
        if !folder.isEmpty, !folder.hasPrefix("~") { params["cwd"] = .string(folder) }
        var labels: [String: JSONValue] = [:]
        if let space {
            labels["herdr.space"] = .string(space.id)
            labels["herdr.seen"] = .string("0")
        }
        if let launch { labels[launchLabel] = .string(launch) }
        if !labels.isEmpty { params["labels"] = .object(labels) }
        if let size {
            params["size"] = .object(["cols": .number(Double(size.cols)), "rows": .number(Double(size.rows))])
        }
        return params
    }

    /// The terminal a start tagged `launch` made, if it's among `terminals` (a live one first).
    public static func started(_ launch: String, in terminals: some Sequence<Terminal>) -> Terminal? {
        let matches = terminals.filter { $0.labels[launchLabel] == launch }
        return matches.first { $0.state == "live" } ?? matches.first
    }

    /// The terminals in a `terminal.list` result.
    public static func terminals(inList result: JSONValue) -> [Terminal] {
        guard case .array(let list)? = result["terminals"] else { return [] }
        return list.compactMap { try? $0.decode(Terminal.self) }
    }
}
