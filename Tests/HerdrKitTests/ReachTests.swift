import Foundation
import Testing
@testable import HerdrKit

@Suite struct ReachTests {
    struct Seen: Equatable {
        var via: String
        var address: String
        var live = true
        var key: String { Reach.key(address: address, onCore: via) }
        var direct: Bool { !address.contains("/") }
    }

    func dedupe(_ items: [Seen]) -> [Seen] {
        Reach.dedupe(items, key: \.key, live: \.live, direct: \.direct)
    }

    @Test func anAgentSeenFromEveryMachineShowsOnceFromItsOwn() {
        let list = dedupe([
            Seen(via: "sixteen", address: "studio/t5x"),
            Seen(via: "studio", address: "t5x"),
            Seen(via: "m2air", address: "studio/t5x"),
            Seen(via: "sixteen", address: "t2"),
        ])
        #expect(list == [Seen(via: "studio", address: "t5x"), Seen(via: "sixteen", address: "t2")])
    }

    @Test func aSleepingMachinesOwnSnapshotGivesWayToALiveRoute() {
        // twenty7 is asleep: its last snapshot is stale, but studio still reaches it.
        let list = dedupe([
            Seen(via: "twenty7", address: "t9", live: false),
            Seen(via: "studio", address: "twenty7/t9"),
        ])
        #expect(list == [Seen(via: "studio", address: "twenty7/t9")])
        // Nothing live reaches it: the stale one stays rather than vanishing.
        #expect(dedupe([Seen(via: "twenty7", address: "t9", live: false)]).count == 1)
    }

    @Test func machinesWhoseLineIsDownAreAway() throws {
        let list = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"machines": [
          {"name": "sixteen", "state": "unreachable", "since_ms": 1797248704739, "why": "no answer"},
          {"name": "fourteen", "state": "connected"},
          {"name": "m2air", "state": "needs_login", "since_ms": 1000},
          {"name": "twenty7", "state": "connecting"},
          {"name": "old", "state": "needs_update"}
        ]}
        """.utf8))
        let away = Reach.away(machineList: list)
        #expect(Set(away.keys) == ["sixteen", "m2air", "old"])
        #expect(away["sixteen"] == Date(timeIntervalSince1970: 1_797_248_704.739))
        #expect(away["old"] == .distantPast)
        #expect(Reach.away(machineList: nil).isEmpty)
    }

    @Test func aMirroredTerminalGoesByItsFirstHop() {
        #expect(Reach.firstHop("sixteen/t5") == "sixteen")
        #expect(Reach.firstHop("sixteen/twenty7/t5") == "sixteen")
        #expect(Reach.firstHop("t5") == nil)
    }

    @Test func keysMatchHowPushesNameAnAgent() {
        #expect(Reach.key(address: "t5x", onCore: "studio") == "studio/t5x")
        #expect(Reach.key(address: "studio/t5x", onCore: "sixteen") == "studio/t5x")
    }

    /// Only method-not-found or a refusal means no `machine.list` from this core; anything else
    /// is asked again.
    @Test func onlyMethodNotFoundOrDeniedMeansNoMachineList() {
        #expect(Reach.machineListUnsupported(RPCError.server(code: -32601, message: "method not found")))
        #expect(Reach.machineListUnsupported(RPCError.server(code: -32000, message: "no", kind: "denied")))
        #expect(!Reach.machineListUnsupported(RPCError.server(code: -32000, message: "busy", kind: "unavailable")))
        #expect(!Reach.machineListUnsupported(RPCError.server(code: -32000, message: "oops")))
        #expect(!Reach.machineListUnsupported(CancellationError()))
    }
}
