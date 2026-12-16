import Foundation
import Testing
@testable import HerdrKit

/// Fixtures/transcript.jsonl has the line shapes of a real Claude Code 2.1 transcript (seen on a
/// Mac, 2026-12-12), with every prompt, path and answer replaced.
@Suite struct TranscriptTests {
    func fixture() throws -> [Substring] {
        let url = try #require(Bundle.module.url(forResource: "transcript", withExtension: "jsonl", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    }

    @Test func readsTheConversationAsThePersonSawIt() throws {
        let c = Transcript.Conversation(lines: try fixture())
        let kinds = c.entries.map(\.kind)
        #expect(kinds.count == 12)
        #expect(kinds[0] == .user("Make the widget test pass."))
        #expect(kinds[1] == .assistant("I'll run the tests first."))
        guard case .tool(let bash) = kinds[2], case .tool(let edit) = kinds[3], case .agent(let agent) = kinds[4],
              case .tool(let ask) = kinds[11] else {
            Issue.record("unexpected kinds: \(kinds)")
            return
        }
        #expect(bash.summary == "Ran: npm test")
        #expect(bash.detail == "npm test\necho done")
        #expect(bash.failed && bash.result == "1 failing: widget renders")
        #expect(edit.summary == "Edited src/widget.ts")
        #expect(edit.result != nil && !edit.failed)
        // Launched in the background, then its task notification brought the report.
        #expect(agent.description == "Review the fix" && agent.type == "general-purpose")
        #expect(agent.state == .done)
        #expect(agent.result == "## Review\nLooks **right**.")
        // The duplicate line, the sub-agent's own line, the request copy and meta lines are left out.
        #expect(kinds[5] == .assistant("Fixed: `widget` now returns **2**.\n\n```sh\nnpm test\n```"))
        #expect(kinds[6] == .user("/review the diff"))
        #expect(kinds[7] == .note("Interrupted"))
        #expect(kinds[8] == .note("Conversation compacted"))
        #expect(kinds[9] == .note("Earlier conversation compacted"))
        // A reminder appended to a prompt isn't the person's.
        #expect(kinds[10] == .user("And the docs?"))
        #expect(ask.summary == "Asked: Which docs?" && ask.result == nil)
        #expect(Set(c.entries.map(\.id)).count == c.entries.count)
        #expect(c.cwd == "/work/demo")
    }

    @Test func theFinalAnswerIsTheLastTextSinceTheLastPrompt() throws {
        let lines = try fixture()
        // Up to the end of the first turn.
        let firstTurn = Transcript.Conversation(lines: lines.prefix(19))
        #expect(firstTurn.finalAnswer == "Fixed: `widget` now returns **2**.\n\n```sh\nnpm test\n```")
        // A prompt with no answer yet: nothing, not the previous turn's.
        #expect(Transcript.Conversation(lines: lines).finalAnswer == nil)
        #expect(Transcript.short("Fixed:  `widget`\n\nnow returns 2.") == "Fixed: `widget` now returns 2.")
        let long = Transcript.short(String(repeating: "word ", count: 200))
        #expect(long.count == 400 && long.hasSuffix("…"))
    }

    @Test func addingLineByLineIsTheSameAsAllAtOnce() throws {
        let lines = try fixture()
        var c = Transcript.Conversation()
        for line in lines { c.add(line: line) }
        #expect(c == Transcript.Conversation(lines: lines))
    }

    @Test func findingTheSession() {
        #expect(Transcript.projectDir("/Users/me/github/x.y_z") == "-Users-me-github-x-y-z")
        #expect(Transcript.sessionHint(["fleet.run": "4242:0f0e0d0c-0b0a-4908-8706-050403020100"]) == "0f0e0d0c-0b0a-4908-8706-050403020100")
        #expect(Transcript.sessionHint(["fleet.run": "1:../../etc/passwd"]) == nil)
        #expect(Transcript.sessionHint(["fleet.run": "t59-1796998821716"]) == nil)
        let terminal: JSONValue = .object([
            "address": .string("twenty7/t22"), "cwd": .string("/Users/me"),
            "foreground": .object(["pid": .number(2727), "name": .string("claude"), "cwd": .string("/Users/me/proj")]),
            "status": .object(["state": .string("done"), "app": .string("claude-code")]),
            "labels": .object(["fleet.run": .string("2617:00000000-0000-4000-8000-000000000001")]),
        ])
        let s = Transcript.session(terminal)
        #expect(s == Transcript.Session(pid: 2727, hint: "00000000-0000-4000-8000-000000000001", folder: "-Users-me-proj",
                                         on: "twenty7", claude: true))
        let codex: JSONValue = .object(["address": .string("t3"), "cwd": .string("/x"),
                                        "status": .object(["state": .string("working"), "app": .string("codex")])])
        #expect(!Transcript.session(codex).claude)
        #expect(Transcript.session(codex).on == nil)
        // Only the first read names the folder (the newest file there is a guess, made once).
        let first = Transcript.execParams(s, known: nil, from: nil, budget: 100)
        let later = Transcript.execParams(s, known: "/f.jsonl", from: 42, budget: 100)
        guard case .array(let a)? = first["argv"], case .array(let b)? = later["argv"] else {
            Issue.record("no argv")
            return
        }
        #expect(a.suffix(6).compactMap(\.string) == ["2727", "00000000-0000-4000-8000-000000000001", "-Users-me-proj", "", "-1", "100"])
        #expect(b.suffix(6).compactMap(\.string) == ["2727", "00000000-0000-4000-8000-000000000001", "", "/f.jsonl", "42", "100"])
        #expect(first["on"] == .string("twenty7"))
    }

    /// The read script against real files in a scratch home: found by pid, by label, by folder;
    /// a slice from the end, then only what was added.
    @Test func theReadScriptFindsAndSlices() throws {
        #if os(macOS)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let id = "00000000-0000-4000-8000-0000000000aa"
        let folder = home.appendingPathComponent(".claude/projects/-work-demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/sessions"), withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(id).jsonl")
        try "line one\nline two\n".write(to: file, atomically: true, encoding: .utf8)
        try #"{"pid":77,"sessionId":"\#(id)","cwd":"/work/demo"}"#
            .write(to: home.appendingPathComponent(".claude/sessions/77.json"), atomically: true, encoding: .utf8)

        func run(_ s: Transcript.Session, known: String?, from: Int?, budget: Int) throws -> Transcript.Read? {
            guard case .array(let argv)? = Transcript.execParams(s, known: known, from: from, budget: budget)["argv"] else { return nil }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = Array(argv.compactMap(\.string).dropFirst())
            p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? Transcript.read(data) : nil
        }

        let byPid = try #require(try run(.init(pid: 77, folder: "-nowhere", claude: true), known: nil, from: nil, budget: 12))
        #expect(byPid.how == "session" && byPid.path.hasSuffix("\(id).jsonl"))
        #expect(byPid.size == 18 && byPid.start == 6 && byPid.bytes == Data("ne\nline two\n".utf8))
        var cursor = Transcript.Cursor(budget: 12)
        let (first, reset) = cursor.take(byPid)
        // Started mid-line: the partial line is dropped.
        #expect(reset && cursor.cutHead && first == ["line two"])
        #expect(cursor.offset == 18)

        // Read on: nothing new yet, then only what's new.
        let next = try #require(try run(.init(pid: 77, folder: "", claude: true), known: cursor.path, from: cursor.offset, budget: 12))
        #expect(next.how == "session" && next.start == 18 && next.bytes.isEmpty)
        #expect(cursor.take(next) == ([], false))
        let h = try FileHandle(forWritingTo: file)
        h.seekToEndOfFile()
        h.write(Data("three\n".utf8))
        try h.close()
        let more = try #require(try run(.init(pid: 77, folder: "", claude: true), known: cursor.path, from: cursor.offset, budget: 12))
        #expect(more.start == 18 && cursor.take(more) == (["three"], false))

        let byLabel = try run(.init(hint: id, folder: "", claude: true), known: nil, from: nil, budget: 100)
        #expect(byLabel?.how == "label" && byLabel?.start == 0)
        let byFolder = try run(.init(pid: 1, folder: "-work-demo", claude: true), known: nil, from: nil, budget: 100)
        #expect(byFolder?.how == "newest")
        #expect(try run(.init(pid: 1, folder: "-elsewhere", claude: true), known: nil, from: nil, budget: 100) == nil)
        #endif
    }

    @Test func aCursorFollowsWholeLinesOnly() {
        var c = Transcript.Cursor(budget: 10)
        func read(_ s: String, at start: Int, path: String = "/f") -> Transcript.Read {
            Transcript.Read(how: "session", path: path, size: start + s.utf8.count, start: start, bytes: Data(s.utf8))
        }
        // From the start of the file: nothing to skip; a half-written line waits.
        var r = c.take(read("ab\ncd", at: 0))
        #expect(r.lines == ["ab"] && r.reset && !c.cutHead && c.offset == 3)
        r = c.take(read("cdef\n", at: 3))
        #expect(r.lines == ["cdef"] && !r.reset && c.offset == 8)
        // One line longer than a whole read: skipped, not read forever.
        r = c.take(read("0123456789", at: 8))
        #expect(r.lines.isEmpty && c.offset == 18)
        r = c.take(read("xx\nok\n", at: 18))
        #expect(r.lines == ["ok"] && c.offset == 24)
        // Another file (a new session): start over.
        r = c.take(read("zz\nnew\n", at: 40, path: "/g"))
        #expect(r.reset && r.lines == ["new"] && c.cutHead)

        // A full read from the end: the skipped head isn't the line being written, which is
        // read again from its start, not skipped. Only a full read that moved on means "more".
        var d = Transcript.Cursor(budget: 10)
        r = d.take(read("aaaaaaa\nzz", at: 100))
        #expect(r.lines.isEmpty && d.offset == 108)
        r = d.take(read("zz\nabcdef\n", at: 108))
        #expect(r.lines == ["zz", "abcdef"] && d.more)
        r = d.take(read("", at: 118))
        #expect(r.lines.isEmpty && !d.more)
        // A bigger first read than the cursor's budget: told how much was asked.
        var e = Transcript.Cursor(budget: 4)
        r = e.take(read("ab\ncdefgh", at: 0), asked: 20)
        #expect(r.lines == ["ab"] && e.offset == 3 && !e.more)
    }

    @Test func aLaunchNoticeKeepsTheCardRunning() {
        // Two results in one line: which result's facts `toolUseResult` holds is unknown.
        let lines = [
            #"{"type":"assistant","uuid":"a1","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Agent","input":{"description":"d","prompt":"p","subagent_type":"x"}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/f"}}]}}"#,
            #"{"type":"user","uuid":"u1","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"Async agent launched successfully."}]},{"type":"tool_result","tool_use_id":"t2","content":"x"}]},"toolUseResult":{"type":"text"}}"#,
        ]
        let c = Transcript.Conversation(lines: lines)
        guard case .agent(let agent) = c.entries.first?.kind else {
            Issue.record("no card")
            return
        }
        #expect(agent.state == .running && agent.result == nil)
    }

    @Test func markdownBlocks() {
        let md = """
        # Title
        Some **bold** text
        - one
          - two

        ```swift
        let x = 1
        ```
        | a | b |
        |---|---|
        > quoted
        ---
        """
        #expect(Transcript.blocks(md) == [
            .heading(1, "Title"),
            .text("Some **bold** text\n• one\n  • two"),
            .code(language: "swift", text: "let x = 1"),
            .table("| a | b |\n|---|---|"),
            .quote("quoted"),
            .rule,
        ])
        // An unclosed fence still shows its code.
        #expect(Transcript.blocks("```\nhalf") == [.code(language: "", text: "half")])
    }

    @Test func toolSummaries() {
        #expect(Transcript.summary("Read", ["file_path": "/elsewhere/deep/a/b.swift"], cwd: "/work") == "Read …/a/b.swift")
        #expect(Transcript.summary("mcp__tracker__tracker_get_issue", [:]) == "tracker: tracker_get_issue")
        #expect(Transcript.summary("Grep", ["pattern": "foo"]) == "Searched for foo")
        #expect(Transcript.summary("Mystery", ["x": "first\nsecond"]) == "Mystery first")
    }
}
