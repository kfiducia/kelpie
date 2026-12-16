import Foundation
import Testing
@testable import HerdrKit

/// `answer(_:to:)` must never type into a dialog the person didn't see.
@Suite struct AnswerTests {
    static let permission = #"{"address":"t1","cwd":"/","state":"live","turn":4,"status_ms":1000,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"blocked","kind":"permission","msg":"Run rm -rf build?"}}"#
    static let seen = Asked(terminal: "t1", turn: 4, statusMs: 1000, kind: "permission", msg: "Run rm -rf build?")

    static let menu = "──────────────────────────────\n Merge it?\n ❯ 1. Yes, merge and release\n   2. Not yet\n"

    func client(get: String = permission, screen: String = menu) throws -> (RPCClient, FakeCore) {
        let core = FakeCore(answers: [
            "terminal.get": try json(get),
            "terminal.read": .object(["text": .string(screen), "complete": .bool(true), "how": .string("screen")]),
            "terminal.keys": try json(#"{"status":"working","turn":4}"#),
            "terminal.send": try json(#"{"status":"working","turn":4}"#),
        ])
        return (RPCClient(transport: core), core)
    }

    func typed(_ core: FakeCore) -> [JSONValue] {
        core.sent.filter { !["terminal.get", "terminal.read"].contains($0["method"]?.string) }
    }

    @Test func approvePressesEnterWhenTheSameDialogIsStillUp() async throws {
        let (client, core) = try client()
        let result = try await client.answer(.approve, to: Self.seen)
        #expect(result.status == "working")
        let keys = try #require(typed(core).first)
        #expect(keys["method"]?.string == "terminal.keys")
        #expect(keys["params"]?["keys"] == .array([.string("enter")]))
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
        let get = #"{"address":"t3","cwd":"/","state":"live","turn":2,"status_ms":5,"labels":{},"argv":[],"created_ms":1,"screen":"exact","cols":80,"rows":24,"status":{"state":"working"},"records":{"a":{"state":"blocked","kind":"permission","msg":"Edit x?"},"b":{"state":"blocked","kind":"question","msg":"Which database?"}}}"#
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
        let (client, core) = try client(get: get)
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
        let (client2, core2) = try self.client()
        await #expect(throws: AnswerError.self) { try await client2.answer(.choose(5, key: key), to: Self.seen) }
        #expect(typed(core).isEmpty && typed(core2).isEmpty)
    }

    @Test func aReplyIsNeverEnteredIntoAMenu() async throws {
        var question = Self.seen; question.kind = "question"
        let get = Self.permission.replacingOccurrences(of: #""kind":"permission""#, with: #""kind":"question""#)
        let (client, core) = try client(get: get)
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
