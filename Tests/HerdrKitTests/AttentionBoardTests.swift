import Foundation
import Testing
@testable import HerdrKit

/// The feed fixture: a subscribe answer, then notifications, shaped like
/// herdr-core 0.1.23's real output (recorded on studio, names changed).
func feed() throws -> (Snapshot, [CoreNotification]) {
    let url = try #require(Bundle.module.url(forResource: "feed", withExtension: "jsonl", subdirectory: "Fixtures"))
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    let messages = try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    let snapshot = try #require(messages.first?["result"]).decode(Snapshot.self)
    let notes = messages.dropFirst().map { CoreNotification(method: $0["method"]!.string!, params: $0["params"]!) }
    return (snapshot, notes)
}

@Suite struct AttentionBoardTests {
    @Test func snapshotDecodesAndListsOnlyAgents() throws {
        let (snapshot, _) = try feed()
        #expect(snapshot.seq == 100)
        #expect(snapshot.terminals.count == 4)
        var board = AttentionBoard()
        board.apply(snapshot)
        // box/t9 is a plain shell that never reported a status: not an agent.
        #expect(board.items.map(\.id).sorted() == ["t1", "t2", "t3"])
        #expect(board.terminals["box/t9"]?.machine == "box")
        #expect(board.terminals["t1"]?.machine == nil)
    }

    @Test func turnsFinishedBeforeWeLookedAreNotNews() throws {
        let (snapshot, _) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        #expect(board.items.first { $0.id == "t2" }?.attention == .idle)
    }

    @Test func blockedAgentsComeFirstWithTheirQuestion() throws {
        let (snapshot, notes) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        notes.forEach { board.apply($0) }

        let items = board.items
        #expect(items.map(\.attention) == [.needsYou, .needsYou, .doneUnseen])
        let t1 = try #require(items.first { $0.id == "t1" })
        #expect(t1.status?.kind == "permission")
        #expect(t1.status?.msg == "Run rm -rf build?")
        // A blocked sub-agent makes its whole terminal wait on you.
        let t3 = try #require(items.first { $0.id == "t3" })
        #expect(t3.attention == .needsYou)
        #expect(t3.status?.msg == "Which database?")
        #expect(board.needsYouCount == 2)
    }

    @Test func oldEventsAreIgnoredAndUnknownTerminalsAreFlagged() throws {
        let (snapshot, notes) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        notes.forEach { board.apply($0) }
        // seq 90 came from before the snapshot: t2 must not turn into an error.
        #expect(board.terminals["t2"]?.status?.state == "done")
        #expect(board.unknown == ["t4"])
    }

    @Test func lookingAtADoneAgentClearsIt() throws {
        let (snapshot, notes) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        notes.forEach { board.apply($0) }
        #expect(board.items.first { $0.id == "t2" }?.attention == .doneUnseen)
        board.markSeen("t2")
        #expect(board.items.first { $0.id == "t2" }?.attention == .idle)
    }

    @Test func anUnreadableStatusKeepsTheWaitingAgentAndAsksForAFetch() throws {
        let (snapshot, notes) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        notes.forEach { board.apply($0) }
        #expect(board.items.first { $0.id == "t1" }?.attention == .needsYou)
        board.apply(CoreEvent(seq: 200, type: "status", terminal: "t1", data: .object(["status": .string("garbled")])))
        #expect(board.items.first { $0.id == "t1" }?.attention == .needsYou)
        #expect(board.unknown.contains("t1"))
    }

    @Test func statusEventsCarryTheirChangeTime() throws {
        let (snapshot, _) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        board.apply(CoreEvent(seq: 101, type: "status", terminal: "t1",
                              data: .object(["status": .object(["state": .string("blocked")]), "status_ms": .number(4242)])))
        #expect(board.terminals["t1"]?.statusMs == 4242)
    }

    @Test func aLostKeptTerminalIsFetchedAgainNotDropped() throws {
        let (snapshot, _) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        board.apply(CoreEvent(seq: 101, type: "lost", terminal: "t1", data: nil))
        board.apply(CoreEvent(seq: 102, type: "restarted", terminal: "t3", data: nil))
        #expect(board.unknown == ["t1", "t3"])
        #expect(board.items.map(\.id).contains("t1"))
    }

    @Test func anUnreadableMissedSnapshotAsksToSubscribeAgain() throws {
        var board = AttentionBoard()
        board.apply(CoreNotification(method: "missed", params: .object(["nonsense": .bool(true)])))
        #expect(board.needsResubscribe)
    }

    @Test func rowsAreNamedLikeTheDesktopTab() {
        var t = Terminal(address: "t1", cwd: "/Users/k/github/herdr-mobile", status: AgentStatus(state: "working", title: "Run tests"))
        #expect(t.displayName == "Run tests")
        t.title = "✳ Herdr mobile app"
        #expect(t.displayName == "Herdr mobile app")
        t.labels["fleet.shown"] = "Herdr phone app"
        #expect(t.displayName == "Herdr phone app")
        #expect(Terminal(address: "t2", cwd: "/w/api").displayName == "api")
    }

    @Test func titleEventsRename() throws {
        let (snapshot, _) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        board.apply(CoreEvent(seq: 101, type: "title", terminal: "t1", data: .object(["title": .string("⠂ Herdr mobile app")])))
        #expect(board.terminals["t1"]?.displayName == "Herdr mobile app")
    }

    @Test func removedAndFinishedTerminalsLeaveTheList() throws {
        let (snapshot, _) = try feed()
        var board = AttentionBoard()
        board.apply(snapshot)
        board.apply(CoreEvent(seq: 101, type: "finished", terminal: "t1", data: nil))
        board.apply(CoreEvent(seq: 102, type: "removed", terminal: "t2", data: nil))
        #expect(board.items.map(\.id) == ["t3"])
        #expect(board.terminals["t2"] == nil)
    }
}
