import Foundation
import Testing
@testable import HerdrKit

@Suite struct ProgramsTests {
    private func key(_ app: String?, _ argv: [String]) -> String? {
        Programs.resolve(app: app, argv: argv)?.entry.key
    }

    @Test func claudeByItsReportOrItsProcess() throws {
        let reported = Terminal(address: "t1", status: AgentStatus(state: "working", app: "claude-code"),
                                foreground: Foreground(name: "zsh", argv: ["-zsh"]))
        let claude = try #require(Programs.program(for: reported))
        #expect(claude.key == "claude")
        #expect(claude.name == "Claude Code")
        #expect(claude.icon == "claude")
        #expect(!claude.tint, "Claude's mark is a picture, not a glyph")
        let running = Terminal(address: "t2", foreground: Foreground(name: "claude", argv: ["claude", "--resume"]))
        #expect(Programs.program(for: running)?.key == "claude")
    }

    @Test func piThroughNode() throws {
        // pi is a node script: the process is `node`, its argument names the program.
        let pi = Terminal(address: "t1", foreground: Foreground(name: "node", argv: ["node", "/opt/homebrew/bin/pi"]))
        let entry = try #require(Programs.program(for: pi))
        #expect(entry.key == "pi")
        #expect(entry.icon == "pi", "pi's own mark (MIT, earendil-works/pi)")
        #expect(entry.tint, "a one-colour glyph")
        #expect(Programs.entry("kiro")?.icon == nil, "no licence of its own: the tile shows its initial")
        #expect(Programs.entry("kiro")?.initial == "K")
        #expect(Programs.entry("crush")?.icon == nil, "Charm's own mark, no licence recorded")
        #expect(Programs.entry("crush")?.initial == "C")
        #expect(key("pi", []) == "pi")
    }

    @Test func codexInTheDesktopsShellWrapperAndOnWindows() {
        #expect(key(nil, ["/bin/zsh", "-lic", "\"$@\"; exec \"$0\" -li", "/bin/zsh", "codex", "--no-daemon"]) == "codex")
        #expect(key(nil, ["node", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js"]) == "codex")
        #expect(key(nil, [#"C:\Program Files\PowerShell\7\pwsh.exe"#, "-NoExit", "-Command", "& 'codex' 'fix it'"]) == "codex")
        let codex = Terminal(address: "t1", status: AgentStatus(state: "idle", app: "codex"))
        #expect(Programs.program(for: codex)?.name == "Codex")
    }

    @Test func aShellHasNoTile() {
        #expect(Programs.program(for: Terminal(address: "t1", foreground: Foreground(name: "zsh", argv: ["-zsh"]))) == nil)
        #expect(Programs.program(for: Terminal(address: "t2", argv: ["/bin/bash"])) == nil)
        #expect(Programs.program(for: Terminal(address: "t3")) == nil, "nothing known")
        #expect(Programs.resolve(app: nil, argv: [#"C:\Windows\powershell.exe"#])?.shell == true)
        #expect(Programs.program(for: Terminal(address: "t4", foreground: Foreground(name: "fish"))) == nil)
    }

    @Test func aForegroundWithoutItsArgvFallsBackToTheStartArgvAsTheDesktopDoes() {
        // herdr-app `running_argv`: the foreground's argv when it has one, else the terminal's own.
        let wrapped = ["/bin/zsh", "-lic", "\"$@\"; exec \"$0\" -li", "/bin/zsh", "pi"]
        let pi = Terminal(address: "t1", argv: wrapped, foreground: Foreground(name: "node", argv: []))
        #expect(Programs.program(for: pi)?.key == "pi", "not the Node tile from the process name")
        let vim = Terminal(address: "t2", argv: wrapped, foreground: Foreground(name: "nvim", argv: ["nvim", "x"]))
        #expect(Programs.program(for: vim)?.key == "nvim", "a foreground argv wins")
        #expect(Programs.program(for: Terminal(address: "t3", argv: ["node"], foreground: Foreground(name: "node"))) == Programs.entry("node"))
    }

    @Test func aliasesMatchAsTheDesktopDoes() {
        #expect(key("grok-build", []) == "grok")
        #expect(key("GitHub-Copilot", []) == "copilot", "any case")
        #expect(key(nil, ["vi", "x.txt"]) == "vim")
        #expect(key(nil, ["/usr/bin/btop"]) == "htop")
        // Cursor's CLI is `agent`: its alias beats the generic `agent` entry.
        #expect(key(nil, ["agent"]) == "cursor")
        #expect(key("agent", []) == "cursor")
        #expect(key(nil, ["npx", "vitest"]) == "vitest")
        #expect(key(nil, ["uv", "run", "pytest"]) == "pytest")
        #expect(key(nil, ["python3", "-m", "http.server"]) == "python", "a module path isn't a program")
        #expect(key(nil, ["rscript"]) == "R")
    }

    @Test func unknownAgentsAndProgramsStillGetATile() throws {
        let agent = try #require(Programs.resolve(app: "newagent", argv: []))
        #expect(agent.entry.key == "agent")
        #expect(agent.entry.name == "newagent")
        let tool = try #require(Programs.resolve(app: nil, argv: ["/usr/local/bin/mytool"]))
        #expect(tool.entry.key == "program")
        #expect(tool.entry.name == "mytool")
        #expect(tool.entry.tile == Programs.hashColor("mytool"))
        #expect(Programs.hashColor("mytool") == Programs.hashColor("mytool"))
    }

    @Test func startableAgentsMostPickedFirst() {
        let keys = Programs.startable.map(\.key)
        #expect(Array(keys.prefix(9)) == Programs.agentsFirst)
        let rest = Array(keys.dropFirst(9))
        #expect(rest == rest.sorted())
        #expect(!keys.contains("vim") && !keys.contains("shell"))
        #expect(Programs.entry("cursor")?.run == ["agent"])
        #expect(Programs.entry("codex")?.run == ["codex", "--no-daemon"])
    }

    @Test func theTableIsWhole() {
        #expect(Set(Programs.table.map(\.key)).count == Programs.table.count)
        for e in Programs.table {
            #expect(Programs.rgb(e.tile) != nil, "\(e.key) tile")
            #expect(Programs.rgb(e.color) != nil, "\(e.key) color")
        }
        let orange = Programs.rgb("#ff8000")
        #expect(orange?.red == 1 && orange?.green == 128.0 / 255 && orange?.blue == 0)
        #expect(Programs.rgb("red") == nil)
    }

    @Test func theFeedKeepsTheForegroundCurrent() throws {
        let json = #"{"address":"t1","cwd":"/x","state":"live","turn":0,"argv":["zsh"],"foreground":{"pid":42,"name":"node","argv":["node","/bin/pi"],"cwd":"/x"}}"#
        let t = try JSONDecoder().decode(Terminal.self, from: Data(json.utf8))
        #expect(t.argv == ["zsh"])
        #expect(t.foreground == Foreground(pid: 42, name: "node", argv: ["node", "/bin/pi"], cwd: "/x"))
        #expect(Programs.program(for: t)?.key == "pi")

        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [t]))
        let vim: JSONValue = .object(["pid": .number(43), "name": .string("nvim"), "argv": .array([.string("nvim")]), "cwd": .string("/x")])
        let applied = board.apply(CoreEvent(seq: 2, type: "foreground", terminal: "t1", data: vim))
        #expect(applied)
        #expect(board.terminals["t1"].flatMap(Programs.program(for:))?.key == "nvim")
        let cleared = board.apply(CoreEvent(seq: 3, type: "foreground", terminal: "t1", data: .null))
        #expect(cleared)
        #expect(board.terminals["t1"]?.foreground == nil)
        #expect(Programs.program(for: board.terminals["t1"]!) == nil, "back to its argv: a shell")
        // A bad foreground doesn't drop the terminal.
        let bad = #"{"address":"t2","cwd":"/x","state":"live","turn":0,"foreground":{"name":7}}"#
        #expect(try JSONDecoder().decode(Terminal.self, from: Data(bad.utf8)).foreground == nil)
    }
}
