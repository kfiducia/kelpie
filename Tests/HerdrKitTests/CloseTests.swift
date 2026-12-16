import Foundation
import Testing
@testable import HerdrKit

@Suite struct CloseTests {
    @Test func closingKillsThatTerminalOnly() async throws {
        // What herdr-core 0.1.x answers to `terminal.kill`: the terminal, now finished.
        let core = FakeCore(answers: [
            "terminal.kill": try json(#"{"address":"studio/t5y","cwd":"/Users/k","state":"finished","status":null,"turn":3}"#),
        ])
        let client = RPCClient(transport: core)
        let result = try await client.kill("studio/t5y")
        #expect(result.address == "studio/t5y")
        #expect(Close.ended(result))
        #expect(core.sent.count == 1)
        #expect(core.sent[0]["method"]?.string == "terminal.kill")
        #expect(core.sent[0]["params"] == .object(["terminal": .string("studio/t5y")]))
    }

    @Test func aProgramStillRunningIsNotEnded() {
        #expect(!Close.ended(Terminal(address: "t1", state: "live")))
        #expect(Close.ended(Terminal(address: "t1", state: "finished")))
    }

    /// herdr-core's answer when the kill ended a terminal started with `rm` (seen live), or
    /// when it was already gone: both `not_found`, both what closing wanted.
    @Test func aRemovedTerminalCountsAsClosed() async throws {
        let core = FakeCore()
        core.errors["terminal.kill"] = (-32000, "t62 was removed")
        core.errorKinds["terminal.kill"] = "not_found"
        let client = RPCClient(transport: core)
        do {
            _ = try await client.kill("t62")
            Issue.record("expected an error")
        } catch {
            #expect(error as? RPCError == .server(code: -32000, message: "t62 was removed", kind: "not_found"))
            #expect(Close.isGone(error))
        }
    }

    @Test func onlyNotFoundMeansGone() {
        #expect(!Close.isGone(RPCError.server(code: -32000, message: "unavailable", kind: "unavailable")))
        // The words alone never count: only the core's kind.
        #expect(!Close.isGone(RPCError.server(code: -32000, message: "t62 was removed")))
        #expect(!Close.isGone(RPCError.timeout))
        #expect(!Close.isGone(RPCError.closed))
    }

    @Test func forgettingDropsTheTerminal() {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [Terminal(address: "t1", status: AgentStatus(state: "idle"))]))
        board.forget("t1")
        #expect(board.items.isEmpty)
        #expect(board.terminals["t1"] == nil)
    }

    @Test func aClosedTerminalLeavesTheList() throws {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [
            Terminal(address: "t1", state: "live", status: AgentStatus(state: "idle")),
        ]))
        #expect(board.items.count == 1)
        board.upsert(Terminal(address: "t1", state: "finished"))
        #expect(board.items.isEmpty)
    }
}
