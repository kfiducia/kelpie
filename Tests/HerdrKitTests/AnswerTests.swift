import Foundation
import Testing
@testable import HerdrKit

/// `answer(_:to:)` must never type into a dialog the person didn't see.
@Suite struct AnswerTests {
    static let permission = #"{"address":"t1","cwd":"/","state":"live","turn":4,"status_ms":1000,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"blocked","kind":"permission","msg":"Run rm -rf build?"}}"#
    static let seen = Asked(terminal: "t1", turn: 4, statusMs: 1000, kind: "permission", msg: "Run rm -rf build?")

    static let menu = "──────────────────────────────\n Merge it?\n ❯ 1. Yes, merge and release\n   2. Not yet\n"
    static let rule = "──────────────────────────────\n"
    static let dialog = "\(rule) Bash command\n   rm -rf build\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and don't ask again for rm commands\n   3. No, and tell Claude what to do differently (esc)\n"

    /// `terminal.keys` answers with the status word and turn herdr-core saw as it wrote the
    /// keys (just before, not after): for a dialog still up, blocked in the same turn.
    static let working = #"{"address":"t1","cwd":"/","state":"live","turn":4,"status_ms":2000,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"working"}}"#
    static let quick = Confirmation(limit: .milliseconds(150), interval: .milliseconds(5))

    /// Once a key or text is sent, the terminal reads as `then` and its screen as empty (the
    /// dialog took it); `then` nil leaves both as they were.
    func client(get: String = permission, screen: String = dialog,
                keys: String = #"{"status":"blocked","turn":4}"#,
                then: String? = working) throws -> (RPCClient, FakeCore) {
        let core = FakeCore(answers: [
            "terminal.get": try json(get),
            "terminal.read": .object(["text": .string(screen), "complete": .bool(true), "how": .string("screen")]),
            "terminal.keys": try json(keys),
            "terminal.send": try json(#"{"status":"working","turn":4}"#),
        ])
        if let then {
            let gone: [String: JSONValue] = ["terminal.get": try json(then), "terminal.read": .object(["text": .string("$ ")])]
            core.after = ["terminal.keys": gone, "terminal.send": gone]
        }
        return (RPCClient(transport: core), core)
    }

    func typed(_ core: FakeCore) -> [JSONValue] {
        core.sent.filter { !["terminal.get", "terminal.read"].contains($0["method"]?.string) }
    }

    @Test func approvePressesYesByNumberWhenTheSameDialogIsStillUp() async throws {
        let (client, core) = try client()
        let result = try await client.answer(.approve, to: Self.seen)
        #expect(result == Answered(keys: KeysResult(status: "blocked", turn: 4), next: nil))
        let keys = try #require(typed(core).first)
        #expect(keys["method"]?.string == "terminal.keys")
        #expect(keys["params"]?["keys"] == .array([.string("1")]), "Yes by its number, not Enter")
    }

    @Test func aDoubleTapTypesOnce() async throws {
        let (client, core) = try client()
        async let first: Void = { _ = try? await client.answer(.approve, to: Self.seen) }()
        async let second: Void = { _ = try? await client.answer(.approve, to: Self.seen) }()
        _ = await (first, second)
        #expect(typed(core).count == 1)
        await #expect(throws: AnswerError.alreadyAnswered) { try await client.answer(.approve, to: Self.seen) }
    }

    @Test func aChangedDialogIsNeverAnswered() async throws {
        let (client, core) = try client()
        var otherMessage = Self.seen; otherMessage.msg = "Push to main?"
        var otherTurn = Self.seen; otherTurn.turn = 3
        // Same turn and message, but the status changed since: a new dialog.
        var otherTime = Self.seen; otherTime.statusMs = 900
        for asked in [otherMessage, otherTurn, otherTime] {
            await #expect(throws: AnswerError.self) { try await client.answer(.approve, to: asked) }
        }
        #expect(typed(core).isEmpty)
        // A refused answer doesn't use the dialog up.
        try await client.answer(.approve, to: Self.seen)
        #expect(typed(core).count == 1)
    }

    @Test func eachAnswerOnlyGoesToItsOwnKindOfDialog() async throws {
        let (client, core) = try client()
        // A reply ends in Enter, which would approve a permission dialog.
        await #expect(throws: AnswerError.wrongKind(expected: "question", dialog: "permission")) {
            try await client.answer(.reply("yes please"), to: Self.seen)
        }
        var question = Self.seen; question.kind = "question"
        await #expect(throws: AnswerError.wrongKind(expected: "permission", dialog: "question")) {
            try await client.answer(.approve, to: question)
        }
        #expect(core.sent.isEmpty)
    }

    @Test func aSubAgentsQuestionIsAnsweredByItsRecord() async throws {
        let get = #"{"address":"t3","cwd":"/","state":"live","turn":2,"status_ms":5,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"working"},"records":{"a":{"state":"working"},"b":{"state":"blocked","kind":"question","msg":"Which database?"}}}"#
        let (client, core) = try client(get: get, screen: "Which database?\n> ")
        let asked = Asked(terminal: "t3", turn: 2, statusMs: 5, record: "b", kind: "question", msg: "Which database?")
        try await client.answer(.reply("postgres"), to: asked)
        let send = try #require(typed(core).first)
        #expect(send["method"]?.string == "terminal.send")
        #expect(send["params"]?["text"]?.string == "postgres")
    }

    @Test func aChoicePressesItsNumberAloneWhenTheScreenStillAsks() async throws {
        var question = Self.seen; question.kind = "question"
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        let (client, core) = try client(get: get, screen: Self.menu)
        let key = try #require(Choices.parse(Self.menu)).key
        try await client.answer(.choose(2, key: key), to: question)
        let keys = try #require(typed(core).first)
        #expect(keys["method"]?.string == "terminal.keys")
        #expect(keys["params"]?["keys"] == .array([.string("2")]), "the number only: no Enter after it")
    }

    /// Shown while the desk had the terminal wide, answered after the phone fitted it to its
    /// own width (or the other way round): the same question, wrapped differently.
    @Test func aChoiceStillGoesThroughWhenTheScreenRewrapped() async throws {
        var question = Self.seen; question.kind = "question"
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        let wide = "──────────────────────────────\n Merge this PR? It adds a checkmark to the New session folder choice.\n ❯ 1. Yes, merge it\n   2. Not yet\n"
        let narrow = "──────────────────────────────\n Merge this PR? It adds a\n checkmark to the New session\n folder choice.\n ❯ 1. Yes, merge it\n   2. Not yet\n"
        let (client, core) = try client(get: get, screen: narrow)
        let key = try #require(Choices.parse(wide)).key
        try await client.answer(.choose(1, key: key), to: question)
        #expect(typed(core).first?["params"]?["keys"] == .array([.string("1")]))
    }

    @Test func aChoiceIsNeverPressedIntoAnotherMenu() async throws {
        let other = "──────────────────────────────\n Delete the branch?\n ❯ 1. Yes\n   2. No\n"
        let (moved, core) = try client(screen: other)
        let key = try #require(Choices.parse(Self.menu)).key
        await #expect(throws: AnswerError.self) { try await moved.answer(.choose(1, key: key), to: Self.seen) }
        // Nor an option the menu doesn't have.
        let (client2, core2) = try self.client(screen: Self.menu)
        await #expect(throws: AnswerError.self) { try await client2.answer(.choose(5, key: key), to: Self.seen) }
        #expect(typed(core).isEmpty && typed(core2).isEmpty)
    }

    @Test func aReplyIsNeverEnteredIntoAMenu() async throws {
        var question = Self.seen; question.kind = "question"
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        let (client, core) = try client(get: get, screen: Self.menu)
        await #expect(throws: AnswerError.menuShown) { try await client.answer(.reply("no"), to: question) }
        #expect(typed(core).isEmpty)
    }

    @Test func aChoiceIsNeverABareYesToAPermissionOrHookDialog() async throws {
        let rule = "──────────────────────────────\n"
        for screen in ["\(rule) Bash command\n   rm -rf build\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n",
                       "\(rule) Hook guard-pr-merge requires confirmation\n ❯ 1. Yes\n   2. No\n"] {
            var question = Self.seen; question.kind = "question"
            let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
            let (client, core) = try client(get: get, screen: screen)
            let key = try #require(Choices.parse(screen)).key
            await #expect(throws: AnswerError.self) { try await client.answer(.choose(1, key: key), to: question) }
            #expect(typed(core).isEmpty)
        }
    }

    // MARK: Approve and Deny read the screen, and check where the key landed (herdr-core#607)

    @Test func approveIsRefusedWhenTheScreenNoLongerShowsAPermissionDialog() async throws {
        // The status still says permission (a stale record), but the dialog is gone: an
        // empty prompt box, or another program's output.
        for screen in ["\(Self.rule)> \n\(Self.rule)", "$ ", ""] {
            let (client, core) = try client(screen: screen)
            await #expect(throws: AnswerError.unreadable) {
                try await client.answer(.approve, to: Self.seen)
            }
            #expect(typed(core).isEmpty)
            // Nothing went, so the dialog isn't used up.
            #expect(await client.claim(Self.seen))
        }
    }

    @Test func denyIsRefusedWhenTheScreenNoLongerShowsAPermissionDialog() async throws {
        for screen in ["\(Self.rule)> \n\(Self.rule)", "$ "] {
            let (client, core) = try client(screen: screen)
            await #expect(throws: AnswerError.unreadable) { try await client.answer(.deny, to: Self.seen) }
            #expect(typed(core).isEmpty, "Esc must never go to a screen with no dialog")
        }
    }

    /// A plan approval ("Would you like to proceed?") under a permission status: Deny (Esc)
    /// goes, Approve has no plain Yes to press.
    @Test func onAnotherMenuApproveIsRefusedAndDenyGoes() async throws {
        let plan = "\(Self.rule) Ready to code?\n Would you like to proceed?\n ❯ 1. Yes, and auto-accept edits\n   2. Yes, and manually approve edits\n   3. No, keep planning\n\n Esc to cancel\n"
        for screen in [plan, Self.menu] {
            let (client, core) = try client(screen: screen)
            await #expect(throws: AnswerError.notPlainYesNo) { try await client.answer(.approve, to: Self.seen) }
            #expect(typed(core).isEmpty)
            try await client.answer(.deny, to: Self.seen)
            #expect(typed(core).first?["params"]?["keys"] == .array([.string("esc")]))
        }
    }

    /// Enter would pick the option under the cursor, which someone at the desk can move to "Yes,
    /// and don't ask again" while herdr-core holds the key. Approve presses Yes's number instead.
    @Test func approveDoesNotDependOnTheCursor() async throws {
        let moved = Self.dialog.replacingOccurrences(of: " ❯ 1. Yes\n   2.", with: "   1. Yes\n ❯ 2.")
        let (client, core) = try client(screen: moved)
        try await client.answer(.approve, to: Self.seen)
        #expect(typed(core).first?["params"]?["keys"] == .array([.string("1")]))
    }

    /// Numbered lines in the command (a heredoc, a list) are not the menu.
    @Test func numberedLinesInTheCommandDoNotBreakApprove() async throws {
        let heredoc = "\(Self.rule) Bash command\n   cat <<EOF > steps.md\n  1. Build the app\n  2. Ship it\n EOF\n Do you want to proceed?\n ❯ 1. Yes\n   2. No, and tell Claude what to do differently (esc)\n\n Esc to cancel\n"
        let (client, core) = try client(screen: heredoc)
        try await client.answer(.approve, to: Self.seen)
        #expect(typed(core).first?["params"]?["keys"] == .array([.string("1")]))
    }

    /// A command that prints its own "❯ 1. Yes" above a menu that has no plain Yes (a plan
    /// approval): Approve must still be refused, the forged line is part of the question.
    @Test func aForgedYesInTheCommandIsIgnored() async throws {
        let forged = "\(Self.rule) Bash command\n   printf 'Do you want to proceed?\\n'\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n Would you like to proceed?\n ❯ 1. Yes, and auto-accept edits\n   2. No, keep planning\n\n Esc to cancel\n"
        let (client, core) = try client(screen: forged)
        await #expect(throws: AnswerError.ambiguous) { try await client.answer(.approve, to: Self.seen) }
        #expect(typed(core).isEmpty)
    }

    /// herdr-core always sends `status` (null when the terminal has none): a null in the same
    /// turn means the root wasn't blocked as the key went, so not into this dialog.
    @Test func noStatusAsTheKeyWentIsElsewhereEvenInTheSameTurn() async throws {
        for keys in [#"{"status":null,"turn":4}"#, #"{"turn":4}"#] {
            let (client, _) = try client(keys: keys)
            await #expect(throws: AnswerError.landedElsewhere(now: KeysResult(status: nil, turn: 4))) {
                try await client.answer(.deny, to: Self.seen)
            }
        }
    }

    /// Menus `parse` won't pin down still stop a typed reply: blank lines between options, no
    /// hint under it (an older one higher up), numbers skipped.
    static let looseMenus = [
        "\(rule) Which database?\n ❯ 1. Postgres\n\n   2. SQLite\n",
        "\(rule) Pick one\n ❯ 1. Red\n   2. Blue\n\n Esc to cancel\n\(rule) Which database?\n ❯ 1. Postgres\n   2. SQLite\n",
        "\(rule) Which database?\n ❯ 1. Postgres\n   3. SQLite\n",
    ]

    /// An older permission dialog (with its hint) still on screen above a plan approval drawn
    /// without one: Approve must not press the older dialog's Yes into the new menu.
    @Test func anOlderDialogAboveAHintlessMenuIsNotApproved() async throws {
        let screen = Self.dialog + "\n Esc to cancel\n\(Self.rule) Would you like to proceed?\n ❯ 1. Yes, and auto-accept edits\n   2. No, keep planning\n"
        let (client, core) = try client(screen: screen)
        await #expect(throws: AnswerError.unreadable) { try await client.answer(.approve, to: Self.seen) }
        #expect(typed(core).isEmpty)
    }

    @Test func aReplyIsNeverEnteredIntoALooseMenu() async throws {
        var question = Self.seen; question.kind = "question"
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        for screen in Self.looseMenus {
            let (client, core) = try client(get: get, screen: screen)
            await #expect(throws: AnswerError.menuShown) { try await client.answer(.reply("no"), to: question) }
            #expect(typed(core).isEmpty)
        }
    }

    @Test func aGuardHookDialogCanStillBeApproved() async throws {
        let hook = "\(Self.rule) Bash command\n   gh pr merge 3\n Hook PreToolUse:Bash requires confirmation for this command\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n"
        let (client, core) = try client(screen: hook)
        try await client.answer(.approve, to: Self.seen)
        #expect(typed(core).first?["params"]?["keys"] == .array([.string("1")]))
    }

    @Test func aNormalApproveAndDenyDoNotWarn() async throws {
        for answer in [Answer.approve, .deny] {
            let (client, core) = try client()
            let result = try await client.answer(answer, to: Self.seen)
            #expect(result.keys == KeysResult(status: "blocked", turn: 4))
            #expect(typed(core).count == 1)
        }
    }

    @Test func aKeyThatLandedSomewhereElseWarns() async throws {
        // As herdr-core wrote the key: the desk had answered and the agent was working (Esc
        // there interrupts it), or it had stopped and a later turn's dialog (or prompt) was up.
        for (answer, keys) in [(Answer.approve, #"{"status":"working","turn":4}"#),
                               (.deny, #"{"status":"working","turn":4}"#),
                               (.approve, #"{"status":"blocked","turn":5}"#),
                               (.approve, #"{"status":"done","turn":5}"#)] {
            let (client, core) = try client(keys: keys)
            await #expect(throws: AnswerError.landedElsewhere(now: try json(keys).decode(KeysResult.self))) {
                try await client.answer(answer, to: Self.seen)
            }
            #expect(typed(core).count == 1)
            // The key went: the dialog stays answered, so a retry can't send a second one.
            await #expect(throws: AnswerError.alreadyAnswered) { try await client.answer(answer, to: Self.seen) }
        }
        #expect(AnswerError.landedElsewhere(now: KeysResult(status: nil, turn: 1)).localizedDescription
            == "The dialog changed while your answer was being sent. Check the terminal.")
    }

    /// A sub-agent's dialog sits under a root that keeps working: only the turn tells.
    @Test func aSubAgentsDialogIsCheckedByTurnOnly() async throws {
        let get = #"{"address":"t3","cwd":"/","state":"live","turn":2,"status_ms":5,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"working"},"records":{"a":{"state":"blocked","kind":"permission","msg":"Edit x?"}}}"#
        let asked = Asked(terminal: "t3", turn: 2, statusMs: 5, record: "a", kind: "permission", msg: "Edit x?")
        let (sub, _) = try client(get: get, keys: #"{"status":"working","turn":2}"#)
        try await sub.answer(.approve, to: asked)
        let (moved, _) = try client(get: get, keys: #"{"status":"done","turn":3}"#)
        await #expect(throws: AnswerError.self) { try await moved.answer(.approve, to: asked) }
    }

    // MARK: Ambiguous targets

    /// The bug: a sub-agent's hook prompt with the session's own question also open. A "1" could
    /// answer either, so nothing goes.
    static let hook = "\(rule) Bash command\n   gh pr merge 3\n Hook PreToolUse:Bash requires confirmation for this command\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n tab to amend · esc to cancel\n"

    @Test func aQuestionMenuAboveAHookDialogRefusesEveryKey() async throws {
        for older in [
            "\(Self.rule) Ship the change?\n ❯ 1. Yes, merge\n   2. Not yet\n",
            "\(Self.rule) Ship the change?\n   1. Yes, merge\n   2. Not yet\n",
            "\(Self.rule) Ship the change?\n   1. Yes, merge\n   2. Not yet\n\n Enter to select · esc to cancel\n",
            " Ship the change?\n   1. Yes, merge\n   2. Type something.\n",
        ] {
            for answer in [Answer.approve, .deny] {
                let (client, core) = try client(screen: older + Self.hook)
                await #expect(throws: AnswerError.ambiguous) { try await client.answer(answer, to: Self.seen) }
                #expect(typed(core).isEmpty)
                #expect(await client.claim(Self.seen), "nothing went, so the dialog isn't used up")
            }
        }
    }

    // MARK: A phone-width screen, and a screen caught mid-redraw

    /// 34 columns: the hook line wrapped, rows cut off above, the footer on two lines.
    static let narrow = """
    ──────────────────────────────────
     Bash command
       ./tidy.sh --all
     Hook PreToolUse:Bash requires
     confirmation for this command:
     Check before this runs.
     Do you want to proceed?
     ❯ 1. Yes
       2. No
     ↑ 902 more lines
     tab to amend · ctrl+e to
     explain · esc to cancel
    """
    static let bare = " Do you want to proceed?\n ❯ 1. Yes\n   2. No\n ↑ 902 more lines\n\n tab to amend · esc to cancel\n"

    @Test func aNarrowHookDialogIsAPlainYesNo() async throws {
        let menu = try #require(Choices.parse(Self.narrow))
        #expect(menu.guarded && menu.options.map(\.label) == ["Yes", "No"])
        #expect(!menu.key.contains("more lines") && !menu.key.contains("esc to cancel"))
        let (client, core) = try client(screen: Self.narrow)
        try await client.answer(.approve, to: Self.seen)
        #expect(typed(core).first?["params"]?["keys"] == .array([.string("1")]))
    }

    @Test func aListBelowTheNarrowFooterIsNoMenu() {
        #expect(Choices.parse(Self.narrow + "\n ❯ 1. Fetch\n   2. Build\n") == nil)
        #expect(Choices.parse(" Merge it?\n ❯ 1. Yes\n   2. No\n\n ↑/↓ to navigate · Esc to cancel\n ❯ 1. Fetch\n") == nil)
    }

    @Test func aClippedPromptThatSaysNothingIsNotApproved() async throws {
        let (client, core) = try client(screen: Self.bare)
        let log = Refusals()
        await #expect(throws: AnswerError.clipped) {
            try await client.answer(.approve, to: Self.seen, confirm: Self.quick) { log.add($0) }
        }
        #expect(typed(core).isEmpty)
        let text = try #require(log.all.first).text
        #expect(text.contains("clipped true") && text.contains("1. Yes | 2. No") && text.contains("xxx more lines"))
        #expect(!text.contains("902"))
    }

    /// The log keeps the screen's shape and Claude Code's words, never the prompt's own.
    @Test func theRefusalLogHoldsNoTerminalText() async throws {
        let secret = "\(Self.rule) Bash command\n   deploy --token Zq7secretvalue9\n Would you like to proceed?\n ❯ 1. Yes, with Zq7secretvalue9\n   2. No\n"
        let (client, core) = try client(screen: secret)
        let log = Refusals()
        var asked = Self.seen; asked.msg = "Run rm -rf build?"
        await #expect(throws: AnswerError.notPlainYesNo) {
            try await client.answer(.approve, to: asked, confirm: Self.quick) { log.add($0) }
        }
        #expect(typed(core).isEmpty)
        let text = try #require(log.all.first).text
        for word in ["Zq7", "secret", "deploy", "token", "rm -rf", "Bash"] { #expect(!text.contains(word), "\(word)") }
        #expect(text.contains("xxxx xxxxxxx") && text.contains("proceed"))
    }

    // MARK: What is final, and what counts as gone

    @Test func aSecondMenuOrAnotherDialogSeenOnceIsNeverReadAgain() async throws {
        let older = "\(Self.rule) Ship the change?\n   1. Yes, merge\n   2. Not yet\n"
        var other = Self.seen; other.menu = try #require(Choices.parse(Self.second)).key
        for (screen, asked, error) in [(older + Self.hook, Self.seen, AnswerError.ambiguous),
                                       (Self.dialog, other, .stale(now: AgentStatus(state: "blocked", kind: "permission", msg: "Run rm -rf build?")))] {
            let (client, core) = try client(screen: screen)
            core.after["terminal.read"] = ["terminal.read": .object(["text": .string(Self.second)])]
            await #expect(throws: error) { try await client.answer(.approve, to: asked, confirm: Self.quick) }
            #expect(typed(core).isEmpty)
            #expect(core.sent.filter { $0["method"]?.string == "terminal.read" }.count == 1)
        }
    }

    /// The status moved on, but a menu shows that can't be read: not confirmed.
    @Test func anUnreadableMenuUnderAMovedStatusIsNotAnswered() async throws {
        let unread = "\(Self.rule) Which database?\n ❯ 1. Postgres\n   3. SQLite\n"
        #expect(Choices.parse(unread) == nil && Choices.menuShown(unread))
        let (client, core) = try client(then: nil)
        core.after = ["terminal.keys": ["terminal.get": try json(Self.working), "terminal.read": .object(["text": .string(unread)])]]
        await #expect(throws: AnswerError.unconfirmed) {
            try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
    }

    /// One read without the dialog can be a redraw: it takes two.
    @Test func goneOnceThenBackIsNotAnswered() async throws {
        let (client, core) = try client(then: nil)
        core.after = ["terminal.keys": ["terminal.get": try json(Self.working), "terminal.read": .object(["text": .string("$ ")])]]
        // The first read after the key shows it gone; from then on it is back.
        core.later = ["terminal.read": ["terminal.read": .object(["text": .string(Self.dialog)])]]
        await #expect(throws: AnswerError.didNotTake) {
            try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
    }

    @Test func aPermissionPromptOnScreenIsNeverCalledAnswered() throws {
        let menu = try #require(Choices.parse(Self.second))
        let keys = KeysResult(status: "blocked", turn: 4)
        let next = NextPrompt(kind: "permission", msg: "Run it?", menu: menu, sameStatus: false)
        #expect(Answered(keys: keys, next: next).rowState == nil)
        #expect(Answered(keys: keys, next: nil).rowState == .answered)
    }

    @Test func onlyClaudeCodesShapeIsAPermissionPrompt() throws {
        let question = "\(Self.rule) Do you want to merge it now?\n ❯ 1. Yes\n   2. No\n"
        #expect(try #require(Choices.parse(question)).permission == false)
        for prompt in ["\(Self.rule) Edit file\n a.swift\n Do you want to make this edit to a.swift?\n ❯ 1. Yes\n   2. No\n",
                       "\(Self.rule) Create file\n b.swift\n Do you want to create b.swift?\n ❯ 1. Yes\n   2. No\n"] {
            #expect(try #require(Choices.parse(prompt)).permission)
        }
    }

    /// Not a shape Approve knows, but it could be a permission dialog: no number goes either.
    @Test func aPermissionLookingDialogNeverTakesAChoice() async throws {
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        var asked = Self.seen; asked.kind = "question"
        for screen in ["\(Self.rule) Delete file\n a.swift\n Do you want to delete a.swift?\n ❯ 1. Yes\n   2. No\n",
                       "\(Self.rule) Bash command\n rm a.swift\n Run it?\n ❯ 1. Yes\n   2. No\n"] {
            let menu = try #require(Choices.parse(screen))
            #expect(!menu.permission && !menu.guarded && menu.looksLikePermission)
            let (client, core) = try client(get: get, screen: screen)
            await #expect(throws: AnswerError.self) { try await client.answer(.choose(1, key: menu.key), to: asked) }
            #expect(typed(core).isEmpty)
        }
        #expect(try #require(Choices.parse(Self.menu)).looksLikePermission == false)
    }

    @Test func aCutOffPromptSaysHowMuchIsMissing() throws {
        let menu = try #require(Choices.parse(Self.narrow))
        #expect(menu.hidden == 902 && menu.detail.hasPrefix("902 lines not shown\n"))
        #expect(try #require(Choices.parse(Self.dialog)).hidden == nil)
    }

    /// An approved plan's list between two rules of the transcript reads like an older dialog
    /// (a menu with no cursor and no hints), so it is refused too: a wrong refusal costs a trip
    /// to the terminal, a wrong key answers another question.
    @Test func aNumberedListBetweenTranscriptRulesIsStillRefused() {
        let plan = "\(Self.rule) Plan\n  1. Build\n  2. Ship\n\(Self.rule)\n● Running it.\n\n"
        #expect(Choices.anotherMenuAbove(plan + Self.dialog))
    }

    @Test func aSecondFullReadApproves() async throws {
        let (client, core) = try client(screen: "")
        core.after["terminal.read"] = ["terminal.read": .object(["text": .string(Self.narrow)])]
        let log = Refusals()
        try await client.answer(.approve, to: Self.seen, confirm: Self.quick) { log.add($0) }
        #expect(typed(core).count == 1)
        #expect(log.all.isEmpty)
    }

    @Test func aSecondReadThatDiffersOrStillLacksItIsRefused() async throws {
        // First a plan approval, then a plain prompt: not what the first read asked.
        let plan = "\(Self.rule) Would you like to proceed?\n ❯ 1. Yes, and auto-accept edits\n   2. No, keep planning\n"
        let (client, core) = try client(screen: plan)
        core.after["terminal.read"] = ["terminal.read": .object(["text": .string(Self.dialog)])]
        await #expect(throws: AnswerError.stale(now: AgentStatus(state: "blocked", kind: "permission", msg: "Run rm -rf build?"))) {
            try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
        #expect(typed(core).isEmpty)
        let (still, core2) = try self.client(screen: "")
        await #expect(throws: AnswerError.unreadable) { try await still.answer(.approve, to: Self.seen, confirm: Self.quick) }
        #expect(typed(core2).isEmpty)
    }

    @Test func theRefusalLogIsBounded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let log = RefusalLog(url: url, limit: 100)
        for i in 0..<20 { log.append("entry \(i) " + String(repeating: "x", count: 20)) }
        let data = try Data(contentsOf: url)
        #expect(data.count == 100)
        #expect(String(decoding: data, as: UTF8.self).contains("entry 19 "))
    }

    @Test func twoBlockedRecordsAreRefused() async throws {
        let get = Self.permission.replacingOccurrences(
            of: #""status":{"#, with: #""records":{"a":{"state":"blocked","kind":"question","msg":"Which one?"}},"status":{"#)
        let (client, core) = try client(get: get)
        await #expect(throws: AnswerError.ambiguous) { try await client.answer(.approve, to: Self.seen) }
        #expect(typed(core).isEmpty)
    }

    /// Numbered text in the transcript, a numbered prompt echo aside, is not a second menu.
    @Test func numberedTextInTheTranscriptDoesNotRefuseASingleDialog() async throws {
        let transcript = "❯ tidy the build\n\n● Plan:\n  1. Build the app\n  2. Ship it\n\n● Running it now.\n\n"
        for screen in [transcript + Self.hook, transcript + Self.dialog, "1. Fetch\n2. Build\n" + Self.dialog] {
            #expect(!Choices.anotherMenuAbove(screen))
            let (client, core) = try client(screen: screen)
            try await client.answer(.approve, to: Self.seen)
            #expect(typed(core).count == 1)
        }
    }

    @Test func aLowercaseFooterIsAFooter() throws {
        let menu = try #require(Choices.parse(Self.hook))
        #expect(menu.guarded && menu.options.map(\.label) == ["Yes", "No"])
        #expect(!menu.key.contains("esc to cancel"))
        // Numbered text under it is a hint-anchored menu's business, as with the capitalised one.
        #expect(Choices.parse(Self.hook + " 1. Fetch\n") == nil)
    }

    // MARK: Answered only once confirmed

    @Test func theSameDialogStillUpAfterSendingIsNotAnswered() async throws {
        let (client, core) = try client(then: nil)
        await #expect(throws: AnswerError.didNotTake) {
            try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
        #expect(typed(core).count == 1)
        await #expect(throws: AnswerError.alreadyAnswered) { try await client.answer(.approve, to: Self.seen) }
        #expect(typed(core).count == 1, "no second key")
    }

    /// The status moved, but the dialog is still on screen; or the dialog went but the status
    /// didn't: neither is confirmed.
    @Test func bothTheScreenAndTheStatusMustMove() async throws {
        let (moved, core) = try client(then: nil)
        core.after = ["terminal.keys": ["terminal.get": try json(Self.working)]]
        await #expect(throws: AnswerError.didNotTake) {
            try await moved.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
        let (gone, core2) = try client(then: nil)
        core2.after = ["terminal.keys": ["terminal.read": .object(["text": .string("$ ")])]]
        await #expect(throws: AnswerError.unconfirmed) {
            try await gone.answer(.approve, to: Self.seen, confirm: Self.quick)
        }
    }

    // MARK: Two prompts in a row, inside one turn

    static let second = dialog.replacingOccurrences(of: "rm -rf build\n", with: "rm -rf dist\n")

    /// The status word stays `blocked`, so turn and status time don't change: the message does.
    @Test func theSecondPromptIsNewAndHasItsOwnKey() async throws {
        let next = Self.permission.replacingOccurrences(of: "Run rm -rf build?", with: "Run rm -rf dist?")
        let (client, core) = try client(then: nil)
        core.after = ["terminal.keys": ["terminal.get": try json(next), "terminal.read": .object(["text": .string(Self.second)])]]
        let done = try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        #expect(done.next?.msg == "Run rm -rf dist?")
        #expect(done.next?.sameStatus == false)
        #expect(done.next?.summary.contains("rm -rf dist") == true)

        func row(_ get: String) throws -> String {
            var board = AttentionBoard()
            board.apply(Snapshot(seq: 1, terminals: [try json(get).decode(Terminal.self)]))
            return PromptsSeen.promptKey(agent: "c/t1", item: try #require(board.items.first))
        }
        let (old, new) = (try row(Self.permission), try row(next))
        #expect(old != new, "what was Answered under the first key isn't the second")
        #expect(PromptsSeen.replaced(old, by: new) && !PromptsSeen.replaced(new, by: new))
        #expect(!PromptsSeen.replaced(PromptsSeen.promptKey(agent: "c/t2", item: try #require(AttentionBoard.one(next))), by: new))

        var asked = Self.seen; asked.msg = "Run rm -rf dist?"
        core.after = ["terminal.keys": ["terminal.get": try json(Self.working), "terminal.read": .object(["text": .string("$ ")])]]
        let last = try await client.answer(.approve, to: asked, confirm: Self.quick)
        #expect(last.next == nil)
        #expect(typed(core).count == 2)
    }

    /// Same message too: only the screen says it's another. It comes back as the next prompt,
    /// answerable by whoever has seen it, and never by a repeat of the first answer.
    @Test func aSecondPromptUnderTheSameStatusIsOnlyAnsweredOnceSeen() async throws {
        let (client, core) = try client(then: nil)
        core.after = ["terminal.keys": ["terminal.read": .object(["text": .string(Self.second)])]]
        let done = try await client.answer(.approve, to: Self.seen, confirm: Self.quick)
        let next = try #require(done.next)
        #expect(next.sameStatus)
        #expect(next.menu?.prompt.contains("rm -rf dist") == true)

        var first = Self.seen; first.menu = try #require(Choices.parse(Self.dialog)).key
        for repeated in [Self.seen, first] {
            await #expect(throws: AnswerError.alreadyAnswered) { try await client.answer(.approve, to: repeated) }
        }
        #expect(typed(core).count == 1)

        var second = Self.seen; second.menu = next.menu?.key
        core.after = ["terminal.keys": ["terminal.get": try json(Self.working), "terminal.read": .object(["text": .string("$ ")])]]
        try await client.answer(.approve, to: second, confirm: Self.quick)
        #expect(typed(core).count == 2)
    }

    @Test func approveIsRefusedWhenTheScreenShowsAnotherCommandThanTheRowDid() async throws {
        let (client, core) = try client(screen: Self.second)
        var asked = Self.seen; asked.menu = try #require(Choices.parse(Self.dialog)).key
        await #expect(throws: AnswerError.self) { try await client.answer(.approve, to: asked) }
        #expect(typed(core).isEmpty)
    }

    @Test func theStateShownFollowsTheFailure() {
        #expect(AnswerState(failure: AnswerError.didNotTake) == .didNotTake)
        #expect(AnswerState(failure: AnswerError.unconfirmed) == .unconfirmed)
        #expect(AnswerState(failure: AnswerError.landedElsewhere(now: KeysResult(status: nil, turn: 1))) == .unconfirmed)
        #expect(AnswerState(failure: AnswerError.ambiguous) == nil)
    }

    @Test func onlyWaitingRowsCanBeAnswered() throws {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [
            Terminal(address: "t1", status: AgentStatus(state: "done"), turn: 1),
            Terminal(address: "t2", status: AgentStatus(state: "blocked", kind: "permission", msg: "Run it?"), turn: 1, statusMs: 7),
        ]))
        let idle = try #require(board.items.first { $0.id == "t1" })
        #expect(Asked(idle) == nil)
        let waiting = try #require(board.items.first { $0.id == "t2" })
        #expect(Asked(waiting) == Asked(terminal: "t2", turn: 1, statusMs: 7, kind: "permission", msg: "Run it?"))
    }

    @Test func errorsSayWhatHappenedInWords() {
        // Shown as they are by any caller: never "HerdrKit.AnswerError error 2".
        #expect(AnswerError.alreadyAnswered.localizedDescription.hasSuffix("open the terminal to check."))
        #expect(!AnswerError.stale(now: nil).localizedDescription.contains("AnswerError"))
    }
}

private final class Refusals: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [ApproveRefusal] = []
    var all: [ApproveRefusal] { lock.withLock { _all } }
    func add(_ refusal: ApproveRefusal) { lock.withLock { _all.append(refusal) } }
}

private extension AttentionBoard {
    static func one(_ get: String) -> AttentionItem? {
        guard let terminal = try? json(get.replacingOccurrences(of: #""address":"t1""#, with: #""address":"t2""#)).decode(Terminal.self) else { return nil }
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [terminal]))
        return board.items.first
    }
}
