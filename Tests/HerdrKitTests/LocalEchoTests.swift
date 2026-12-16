import Foundation
import Testing
@testable import HerdrKit

/// The same cases as herdr-app's src/terminal/predict.rs tests, one for one and in the same
/// order, with the Rust assertion messages kept. All but one port: see the disabled test at the end.
@Suite struct LocalEchoTests {
    typealias Cell = LocalEcho.Cell
    let t = ContinuousClock.now

    /// A one-row screen: `text` from column 0, blanks after.
    func screen(_ text: String) -> (Int, Int) -> String? {
        { col, row in
            guard row == 0 else { return nil }
            let chars = Array(text)
            return col < chars.count ? String(chars[col]) : ""
        }
    }

    func ms(_ n: Int) -> Duration { .milliseconds(n) }

    func cells(_ list: [(Int, Int, Character)]) -> [Cell] { list.map { Cell(col: $0.0, row: $0.1, char: $0.2) } }

    @Test func keysReadAsTyping() {
        #expect(LocalEcho.key(Array("a".utf8)) == .char("a"))
        #expect(LocalEcho.key([0x20]) == .char(" "))
        #expect(LocalEcho.key([0x7f]) == .other, "Backspace")
        #expect(LocalEcho.key([0x0d]) == .other)
        #expect(LocalEcho.key(Array("\u{1b}[A".utf8)) == .other)
        #expect(LocalEcho.key(Array("ab".utf8)) == .other, "a paste or several keys at once ends the run")
        #expect(LocalEcho.key(Array("é".utf8)) == .other)
    }

    @Test func nothingShowsUntilTheScreenConfirmsAKey() {
        var p = LocalEcho()
        p.input(.char("l"), at: t)
        p.input(.char("s"), at: t)
        // No echo yet: a password prompt looks exactly like this, so nothing is drawn.
        #expect(p.reconcile(cursor: (2, 0), cols: 80, cell: screen("$ "), now: t + ms(300)).isEmpty)
        // 'l' echoes after 300 ms: from now on the rest of the run shows.
        #expect(p.reconcile(cursor: (3, 0), cols: 80, cell: screen("$ l"), now: t + ms(300)) == cells([(3, 0, "s")]))
        p.input(.char(" "), at: t + ms(350))
        p.input(.char("-"), at: t + ms(400))
        #expect(p.reconcile(cursor: (3, 0), cols: 80, cell: screen("$ l"), now: t + ms(400)) == cells([(3, 0, "s"), (4, 0, " "), (5, 0, "-")]))
        // Their echoes land: nothing is left to draw.
        #expect(p.reconcile(cursor: (6, 0), cols: 80, cell: screen("$ ls -"), now: t + ms(700)).isEmpty)
        #expect(p.isEmpty)
    }

    @Test func aKeyThatNeverEchoesIsDroppedAndTheRunEnds() {
        var p = LocalEcho()
        p.input(.char("a"), at: t)
        _ = p.reconcile(cursor: (0, 0), cols: 80, cell: screen(""), now: t)
        _ = p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(200))
        // vim: Escape, then 'j' moves instead of echoing.
        p.input(.other, at: t + ms(300))
        p.input(.char("j"), at: t + ms(300))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(400)).isEmpty, "a new run is not trusted yet")
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(1400)).isEmpty)
        #expect(p.isEmpty, "past the wrong-after time the guess is gone")
    }

    /// A run confirmed by typing `first` at column 0 of an empty line (echo after 200 ms).
    func trusted(_ first: Character) -> LocalEcho {
        var p = LocalEcho()
        p.input(.char(first), at: t)
        _ = p.reconcile(cursor: (0, 0), cols: 80, cell: screen(""), now: t)
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen(String(first)), now: t + ms(200)).isEmpty)
        #expect(p.trustedUntil != nil)
        return p
    }

    @Test func outputThatMovesTheCursorEndsTheRunAtOnce() {
        var p = trusted("a")
        p.input(.char("b"), at: t + ms(300))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(310)) == cells([(1, 0, "b")]))
        // The program printed something else where 'b' was expected and moved on.
        #expect(p.reconcile(cursor: (2, 0), cols: 80, cell: screen("aX"), now: t + ms(500)).isEmpty)
        #expect(p.isEmpty)
        // Or a line of output arrived and the cursor went to the next row.
        var q = trusted("a")
        q.input(.char("b"), at: t + ms(300))
        #expect(q.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(310)) == cells([(1, 0, "b")]))
        #expect(q.reconcile(cursor: (0, 1), cols: 80, cell: screen("a"), now: t + ms(400)).isEmpty)
        #expect(q.isEmpty)
    }

    @Test func aKeyAlreadyUnderTheCursorIsNotAConfirmation() {
        var p = LocalEcho()
        // A form field padded with spaces, and a prompt that echoes nothing: space matches
        // the cell under the cursor, but the cursor doesn't move, so it isn't an echo.
        p.input(.char(" "), at: t)
        p.input(.char("s"), at: t)
        #expect(p.reconcile(cursor: (0, 0), cols: 80, cell: screen("    "), now: t + ms(200)).isEmpty)
        #expect(p.isEmpty, "the run ended untrusted")
        #expect(p.trustedUntil == nil)
    }

    @Test func backspaceEndsTheRun() {
        var p = trusted("a")
        p.input(.char("x"), at: t + ms(250))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(260)) == cells([(1, 0, "x")]))
        p.input(LocalEcho.key([0x7f]), at: t + ms(270))
        #expect(p.isEmpty, "the erased key is no longer drawn")
        // 'x' and its erase are still on their way: 'c' is not placed until one echoes.
        p.input(.char("c"), at: t + ms(280))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(290)).isEmpty)
        #expect(p.reconcile(cursor: (2, 0), cols: 80, cell: screen("ax"), now: t + ms(500)).isEmpty, "the late echo of 'x' ends it")
        #expect(p.isEmpty)
    }

    @Test func aPauseInTypingEndsTheTrust() {
        var p = trusted("a")
        // Seconds later a prompt may have opened on its own: wait for an echo again.
        p.input(.char("s"), at: t + ms(4000))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(4010)).isEmpty)
        p.input(.char("e"), at: t + ms(4020))
        #expect(p.reconcile(cursor: (2, 0), cols: 80, cell: screen("as"), now: t + ms(4200)) == cells([(2, 0, "e")]))
    }

    @Test func nothingIsDrawnOverTextRightOfTheCursor() {
        var p = trusted("a")
        p.input(.char("b"), at: t + ms(300))
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a end"), now: t + ms(310)) == cells([(1, 0, "b")]), "a blank cell under it is fine")
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("aend"), now: t + ms(320)).isEmpty, "it would hide 'e'")
        #expect(!p.isEmpty, "still tracked, just not drawn")
    }

    @Test func aFastLinkDrawsNothing() {
        var p = LocalEcho()
        p.input(.char("a"), at: t)
        p.input(.char("b"), at: t)
        _ = p.reconcile(cursor: (0, 0), cols: 80, cell: screen(""), now: t)
        #expect(p.reconcile(cursor: (1, 0), cols: 80, cell: screen("a"), now: t + ms(5)).isEmpty, "echoes in 5 ms beat any drawing")
    }

    @Test func predictionsStopAtTheRightEdge() {
        var p = LocalEcho()
        for c in "abcd" { p.input(.char(c), at: t) }
        _ = p.reconcile(cursor: (0, 0), cols: 3, cell: screen(""), now: t)
        #expect(p.reconcile(cursor: (1, 0), cols: 3, cell: screen("a"), now: t + ms(200)) == cells([(1, 0, "b"), (2, 0, "c")]))
    }

    /// predict.rs `an_agent_prompt_confirms_through_a_real_screen`: feeds Claude Code's real echo
    /// sequence (a synchronized update that hides the cursor, redraws the box's lower lines and
    /// puts the cursor back after the new letter) through herdr-app's VT emulator and reconciles
    /// against the resulting frame. Not ported: HerdrKit has no terminal emulator (SwiftTerm is a
    /// dependency of the app target only), and faking the frame by hand would test nothing the
    /// one-row cases above don't. The app runs the same check live: TerminalSession reconciles
    /// against a SwiftTerm mirror of the screen.
    @Test(.disabled("needs a VT emulator; HerdrKit doesn't depend on SwiftTerm"))
    func anAgentPromptConfirmsThroughARealScreen() {}

    @Test func theWrongAfterTimeFollowsTheEchoTime() {
        var p = LocalEcho()
        #expect(p.wrongAfter == ms(1000))
        p.echo = ms(800)
        #expect(p.wrongAfter == ms(2400))
        p.echo = ms(4000)
        #expect(p.wrongAfter == ms(5000))
    }
}
