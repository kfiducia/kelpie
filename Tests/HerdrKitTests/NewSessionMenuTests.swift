import Foundation
import Testing
@testable import HerdrKit

@Suite struct NewSessionMenuTests {
    private func ids(_ list: [NewSessionMenu.Choice]) -> [String] { list.map(\.id) }

    @Test func aFreshInstallOffersTodaysSet() {
        #expect(ids(NewSessionMenu.offered(chosen: nil, installed: nil)) == ["claude", "codex", "shell", "command"])
    }

    @Test func theMachinesAnswerOnlyAddsAgents() {
        let offered = NewSessionMenu.offered(chosen: nil, installed: ["pi", "claude", "gemini"])
        #expect(ids(offered) == ["claude", "codex", "pi", "gemini", "shell", "command"],
                "today's set plus the machine's agents, in the table's order")
        #expect(NewSessionMenu.missing(.agent("codex"), installed: ["pi", "claude", "gemini"]), "not found: kept, marked")
        #expect(ids(NewSessionMenu.offered(chosen: nil, installed: [])) == ["claude", "codex", "shell", "command"],
                "a check that missed Claude never takes it away")
    }

    @Test func theMachineIsAskedAgainOnceItsAnswerIsOld() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(NewSessionMenu.shouldAsk(now: now, answered: nil, failed: nil), "never asked")
        #expect(!NewSessionMenu.shouldAsk(now: now, answered: now - 60, failed: nil), "fresh")
        #expect(NewSessionMenu.shouldAsk(now: now, answered: now - 11 * 60, failed: nil), "older than ten minutes")
        #expect(!NewSessionMenu.shouldAsk(now: now, answered: now - 11 * 60, failed: now - 60), "just failed: back off")
        #expect(NewSessionMenu.shouldAsk(now: now, answered: nil, failed: now - 11 * 60), "the backoff is over")
    }

    @Test func thePersonsChoiceKeepsItsOrderAndCommandStaysLast() {
        let chosen = ["pi", "shell", "claude", "command", "pi", "nonsense", "vim"]
        #expect(ids(NewSessionMenu.offered(chosen: chosen, installed: nil)) == ["pi", "shell", "claude", "command"],
                "duplicates, unknown keys and programs that can't be started drop out")
        #expect(ids(NewSessionMenu.offered(chosen: chosen, installed: ["claude"])) == ["pi", "shell", "claude", "command"],
                "the person's own choice is never narrowed by the check")
        #expect(NewSessionMenu.missing(.agent("pi"), installed: ["claude"]), "kept, but marked")
        #expect(!NewSessionMenu.missing(.agent("claude"), installed: ["claude"]))
        #expect(!NewSessionMenu.missing(.shell, installed: ["claude"]))
        #expect(!NewSessionMenu.missing(.agent("pi"), installed: nil), "unknown: nothing is marked")
        #expect(ids(NewSessionMenu.offered(chosen: [], installed: nil)) == ["command"])
    }

    @Test func theDefaultIsPickedWhenOffered() {
        let offered = NewSessionMenu.offered(chosen: ["pi", "shell"], installed: nil)
        #expect(NewSessionMenu.initial(offered, preferred: "shell") == .shell)
        #expect(NewSessionMenu.initial(offered, preferred: "codex") == .agent("pi"), "not offered: the first")
        #expect(NewSessionMenu.initial(offered, preferred: nil) == .agent("pi"))
    }

    @Test func thePickFollowsTheDefaultUntilThePersonTaps() {
        // The sheet opens before the machine has said: pi isn't offered yet.
        let before = NewSessionMenu.offered(chosen: nil, installed: nil)
        let first = NewSessionMenu.initial(before, preferred: "pi")
        #expect(first == .agent("claude"))
        // The answer comes and the list grows to include the default: it's picked.
        let after = NewSessionMenu.offered(chosen: nil, installed: ["claude", "pi"])
        #expect(NewSessionMenu.reselect(first, in: after, preferred: "pi", userPicked: false) == .agent("pi"))
        // A tapped pick stays while it's offered, even when the default arrives.
        #expect(NewSessionMenu.reselect(.shell, in: after, preferred: "pi", userPicked: true) == .shell)
        // A tapped pick that's gone (unchecked in Edit) falls back to the default.
        let edited = NewSessionMenu.offered(chosen: ["pi", "shell"], installed: ["claude", "pi"])
        #expect(NewSessionMenu.reselect(.agent("codex"), in: edited, preferred: "pi", userPicked: true) == .agent("pi"))
    }

    @Test func aHiddenDefaultIsForgotten() {
        #expect(NewSessionMenu.validPreferred("pi", shown: ["claude", "pi"]) == "pi")
        #expect(NewSessionMenu.validPreferred("pi", shown: ["claude"]) == "", "unchecked: back to the first in the list")
        #expect(NewSessionMenu.validPreferred("command", shown: []) == "command", "Command is always offered")
        #expect(NewSessionMenu.validPreferred("", shown: []) == "")
    }

    @Test func theSettingsListShownFirstThenTheRest() {
        let arranged = NewSessionMenu.arranged(chosen: ["pi", "claude"])
        let firstTwo = arranged.prefix(2).map { $0.choice.id }
        let shownFirst = arranged.prefix(2).allSatisfy { $0.shown }
        let restHidden = arranged.dropFirst(2).allSatisfy { !$0.shown }
        let everything = Set(arranged.map { $0.choice })
        #expect(firstTwo == ["pi", "claude"])
        #expect(shownFirst && restHidden)
        #expect(everything == Set(NewSessionMenu.all) && arranged.count == NewSessionMenu.all.count, "every agent and Shell, once")
        #expect(NewSessionMenu.all.last == .shell)
        let fresh = NewSessionMenu.arranged(chosen: nil).filter { $0.shown }.map { $0.choice.id }
        #expect(fresh == ["claude", "codex", "shell"])
    }

    @Test func movingHiddenRowsKeepsTheirOrderWithoutCustomising() {
        let order = ["claude", "codex", "shell", "grok", "pi"]
        let arranged = NewSessionMenu.arranged(chosen: nil, order: order)
        let hidden = arranged.filter { !$0.shown }.map { $0.choice.id }
        #expect(Array(hidden.prefix(2)) == ["grok", "pi"], "the hidden rows as they were left, then the table's")
        #expect(Set(arranged.map { $0.choice }) == Set(NewSessionMenu.all) && arranged.count == NewSessionMenu.all.count)

        let before: [(id: String, shown: Bool)] = [("claude", true), ("codex", true), ("shell", true), ("pi", false), ("grok", false)]
        let hiddenMoved: [(id: String, shown: Bool)] = [("claude", true), ("codex", true), ("shell", true), ("grok", false), ("pi", false)]
        let shownMoved: [(id: String, shown: Bool)] = [("codex", true), ("claude", true), ("shell", true), ("pi", false), ("grok", false)]
        let piShown: [(id: String, shown: Bool)] = [("claude", true), ("codex", true), ("shell", true), ("pi", true), ("grok", false)]
        #expect(!NewSessionMenu.customises(from: before, to: hiddenMoved))
        #expect(NewSessionMenu.customises(from: before, to: shownMoved))
        #expect(NewSessionMenu.customises(from: before, to: piShown))
    }

    @Test func piStartsInTheLoginShellAndInPowerShell() {
        let pi = NewSessionMenu.Choice.agent("pi").program()
        #expect(pi == .run(["pi"]))
        #expect(Launch.line(pi, folder: "/x") == #"s="${SHELL:-/bin/sh}"; exec "$s" -lic 'pi; exec "$0" -li' "$s""#)
        #expect(Launch.powershellArgv(pi, folder: #"D:\x"#) == ["powershell.exe", "-NoLogo", "-NoExit", "-Command", "& 'pi'"])
        // The desktop's own run words: Codex without its daemon, Cursor's CLI is `agent`.
        let codex = NewSessionMenu.Choice.agent("codex").program()
        #expect(Launch.line(codex, folder: "/x") == #"s="${SHELL:-/bin/sh}"; exec "$s" -lic 'codex --no-daemon; exec "$0" -li' "$s""#)
        #expect(Launch.powershellArgv(codex, folder: #"D:\x"#).last == "& 'codex' '--no-daemon'", "each word quoted for PowerShell")
        #expect(NewSessionMenu.Choice.agent("cursor").program() == .run(["agent"]))
        #expect(Launch.line(NewSessionMenu.Choice.agent("claude").program(), folder: "/x") == Launch.line(.claude, folder: "/x"),
                "the same line as the old Claude choice")
        #expect(NewSessionMenu.Choice.shell.program() == .shell)
        #expect(NewSessionMenu.Choice.command.program(command: "  npm run dev ") == .command("npm run dev"))
    }

    @Test func runWordsAreQuotedUnlessPlain() {
        #expect(Launch.shellWords(["a b", "it's", "--x=1", "=cmd", "$HOME"]) == #"'a b' 'it'\''s' --x=1 '=cmd' '$HOME'"#)
        #expect(Launch.shellWords(["-rm"]) == "'-rm'", "the program is never a leading dash")
        #expect(!Launch.isPlain("=ls", first: false) && !Launch.isPlain("-x", first: true) && Launch.isPlain("-x", first: false))
        // Every built-in run word needs no quoting: the line reads as the desktop's own.
        for e in Programs.startable {
            for (i, w) in e.run.enumerated() {
                #expect(Launch.isPlain(w, first: i == 0), "\(e.key): \(w)")
            }
        }
    }

    @Test func choicesShowTheirTiles() {
        #expect(NewSessionMenu.Choice.agent("pi").name == "Pi")
        #expect(NewSessionMenu.Choice.shell.entry.icon == "shell")
        #expect(NewSessionMenu.Choice.command.name == "Command")
        #expect(NewSessionMenu.Choice(id: "vim") == nil, "not startable")
        #expect(NewSessionMenu.Choice(id: "command") == .command)
    }

    @Test func theInstalledCheckIsReadOnlyWhenItRanToTheEnd() {
        let commands = ["claude", "pi", "codex"]
        let out = "Welcome!\r\nherdr-has:claude\r\n\u{1b}]0;title\u{07}herdr-has:pi\nherdr-has:codex-ish\n\nherdr-check-complete\n"
        #expect(NewSessionMenu.installed(commands, code: 0, output: out) == ["claude", "pi"],
                "a marker after a prompt's escapes still counts; a near name doesn't")
        #expect(NewSessionMenu.installed(commands, code: 0, output: "herdr-has:claude\n") == nil, "cut short")
        #expect(NewSessionMenu.installed(commands, code: 1, output: "herdr-check-complete\n") == nil)
        #expect(NewSessionMenu.installed(commands, code: 0, output: "\nherdr-check-complete\n") == nil,
                "found none: can't say (a PATH set only for a terminal), not 'none installed'")
        #expect(NewSessionMenu.agents(withCommands: ["agent", "pi", "zsh"]) == ["cursor", "pi"])
        #expect(NewSessionMenu.agentCommands.contains("agent") && NewSessionMenu.agentCommands.contains("claude"))
    }

    /// The check really runs in a login, interactive shell: it finds what's on PATH, and the
    /// rc file's aliases and functions (a start runs there too), not what's missing, and
    /// survives odd names.
    @Test func theInstalledCheckRunsInTheShell() throws {
        #if os(macOS)
        let rc = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-rc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: rc) }
        try "alias herdr_alias_agent=true\nherdr_function_agent() { :; }\n".write(to: rc, atomically: true, encoding: .utf8)
        let commands = ["sh", "herdr_alias_agent", "herdr_function_agent", "herdr-missing-agent-29", "it's; false"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", NewSessionMenu.installedCheckLine(commands)]
        // An interactive sh reads $ENV, as zsh reads .zshrc.
        p.environment = ["HOME": NSTemporaryDirectory(), "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "ENV": rc.path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        p.standardInput = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let found = NewSessionMenu.installed(commands, code: Int(p.terminationStatus), output: String(decoding: data, as: UTF8.self))
        #expect(found == ["sh", "herdr_alias_agent", "herdr_function_agent"])
        #endif
    }
}
