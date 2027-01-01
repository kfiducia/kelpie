import Foundation
import Testing
@testable import HerdrKit

@Suite struct TerminalTypingTests {
    @Test(arguments: ["\t", "\r", "\n", "\u{1b}", "\u{1b}[A", "\u{1b}OB", "\u{15}", "\u{05}\u{15}"])
    func controlKeysRewriteTheLine(_ text: String) {
        #expect(TerminalTyping.rewritesLine(Array(text.utf8)))
    }

    @Test(arguments: ["a", " ", "git status", "é", "日本", "\u{7f}", ""])
    func typedTextAndDeleteDoNot(_ text: String) {
        #expect(!TerminalTyping.rewritesLine(Array(text.utf8)))
    }

    private func running(_ argv: [String], app: String? = nil) -> Terminal {
        Terminal(address: "t1", status: app.map { AgentStatus(state: "working", app: $0) },
                 foreground: Foreground(name: argv[0], argv: argv))
    }

    @Test(arguments: [false, true])
    func onlyCorrectionFollowsTheChoiceInAnAgent(_ autocorrect: Bool) {
        let traits = TerminalTyping.traits(autocorrect: autocorrect, terminal: running(["claude"]))
        #expect(traits.autocorrect == autocorrect)
        #expect(traits.spellCheck == autocorrect)
        #expect(!traits.inlinePrediction)
        #expect(!traits.mathCompletion)
    }

    /// Typed by hand in a shell counts too, reporting itself or not.
    @Test(arguments: [["codex"], ["/opt/tools/bin/pi"], ["node", "/opt/tools/bin/claude"]])
    func anAgentInFrontTakesTheChoice(_ argv: [String]) {
        #expect(TerminalTyping.traits(autocorrect: true, terminal: running(argv)).autocorrect)
    }

    @Test func anAgentThatOnlyReportsItselfTakesTheChoice() {
        let terminal = running(["marmot"], app: "marmot")
        #expect(TerminalTyping.traits(autocorrect: true, terminal: terminal).autocorrect)
    }

    /// A report left behind by an agent that exited doesn't count at the shell it left.
    @Test(arguments: [(["zsh"], nil), (["-bash"], "claude-code"), (["vim", "notes"], nil), (["marmot"], nil)]
        as [([String], String?)])
    func shellsAndOtherProgramsNeverCorrect(_ argv: [String], _ app: String?) {
        let traits = TerminalTyping.traits(autocorrect: true, terminal: running(argv, app: app))
        #expect(!traits.autocorrect)
        #expect(!traits.spellCheck)
    }

    @Test func unknownNeverCorrects() {
        let silent = Terminal(address: "t1", status: AgentStatus(state: "idle", app: "claude-code"), argv: ["claude"])
        #expect(!TerminalTyping.traits(autocorrect: true, terminal: silent).autocorrect)
        #expect(!TerminalTyping.traits(autocorrect: true, terminal: nil).autocorrect)
    }

    /// Started by hand and never reporting: not in the list, still an agent.
    @Test func anUnlistedTerminalIsFoundOnItsBoard() {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [Terminal(address: "t1", foreground: Foreground(name: "claude", argv: ["claude"]))]))
        #expect(board.items(now: .now).isEmpty)
        func corrects(offline: Bool = false) -> Bool {
            let found = TerminalTyping.terminal("t1", on: board, offline: offline)
            return TerminalTyping.traits(autocorrect: true, terminal: found).autocorrect
        }
        #expect(corrects())
        #expect(!corrects(offline: true))
        board.apply(CoreEvent(seq: 2, type: "foreground", terminal: "t1",
                              data: .object(["name": .string("zsh"), "argv": .array([.string("zsh")])])))
        #expect(!corrects())
        #expect(TerminalTyping.terminal("t1", on: nil, offline: false) == nil)
    }

    @Test func aKeyIsSentThenTheKeyboardForgets() {
        #expect(TerminalTyping.steps(for: Array("\t".utf8), composing: false) == [.send, .forgetTyped])
    }

    @Test(arguments: ["\t", "\r", "\n", "\u{1b}[A", "\u{1b}OD"])
    func compositionGoesBeforeTheKey(_ key: String) {
        #expect(TerminalTyping.steps(for: Array(key.utf8), composing: true)
            == [.commitComposition, .send, .forgetTyped])
    }

    @Test func escapeDropsTheComposition() {
        #expect(TerminalTyping.steps(for: Array("\u{1b}".utf8), composing: true)
            == [.discardComposition, .send, .forgetTyped])
        #expect(TerminalTyping.steps(for: Array("\u{1b}".utf8), composing: false) == [.send, .forgetTyped])
    }

    @Test(arguments: [false, true])
    func plainTextIsOnlySent(_ composing: Bool) {
        #expect(TerminalTyping.steps(for: Array("a".utf8), composing: composing) == [.send])
    }
}
