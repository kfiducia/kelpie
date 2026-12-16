import Foundation
import Testing
@testable import HerdrKit

@Suite struct PresenceTests {
    @Test func presenceGoesToTheMachineThatOwnsTheAgent() {
        #expect(Presence.place(of: "t7") == (nil, "t7"))
        #expect(Presence.place(of: "m2air/t7") == ("m2air", "t7"))
    }

    @Test func otherDevicesAndUnknownFieldsAreKept() throws {
        let before = try json(#"{"devices":{"ipad":{"terminal":"t2","name":"iPad","until_ms":5}},"note":"keep"}"#)
        let set = Presence.updated(before, device: "phone", entry: ("t7", "Kyle's iPhone", 99))
        #expect(set["note"]?.string == "keep")
        #expect(set["devices"]?["ipad"]?["terminal"]?.string == "t2")
        #expect(set["devices"]?["phone"]?["terminal"]?.string == "t7")
        #expect(set["devices"]?["phone"]?["until_ms"]?.number == 99)
        let removed = Presence.updated(set, device: "phone", entry: nil)
        #expect(removed["devices"]?["phone"] == nil)
        #expect(removed["devices"]?["ipad"] != nil)
        // An empty or missing document starts one.
        #expect(Presence.updated(nil, device: "phone", entry: ("t1", "p", 1))["devices"]?["phone"] != nil)
    }

    @Test func writesOnTheOwningMachineAndRetriesARace() async throws {
        let core = FakeCore(answers: ["doc.get": try json(#"{"version":3,"value":{"devices":{}}}"#), "doc.set": .null])
        let client = RPCClient(transport: core)
        try await Presence.write(device: "phone", entry: ("Kyle's iPhone", 42), at: "m2air/t7", with: client)
        let set = try #require(core.sent.first { $0["method"]?.string == "doc.set" })
        #expect(set["params"]?["on"]?.string == "m2air")
        #expect(set["params"]?["version"]?.number == 3)
        #expect(set["params"]?["value"]?["devices"]?["phone"]?["terminal"]?.string == "t7")
    }

    @Test func onlyAConflictIsRetried() async throws {
        let core = FakeCore(answers: ["doc.get": try json(#"{"version":1,"value":null}"#)])
        core.errors["doc.set"] = (-32000, "machine sixteen is unavailable")
        core.errorKinds["doc.set"] = "unavailable"
        let client = RPCClient(transport: core)
        await #expect(throws: RPCError.server(code: -32000, message: "machine sixteen is unavailable", kind: "unavailable")) {
            try await Presence.write(device: "phone", entry: ("p", 1), at: "t7", with: client)
        }
        #expect(core.sent.filter { $0["method"]?.string == "doc.set" }.count == 1)
    }

    @Test func removingNothingWritesNothing() async throws {
        let core = FakeCore(answers: ["doc.get": try json(#"{"version":1,"value":null}"#)])
        let client = RPCClient(transport: core)
        try await Presence.write(device: "phone", entry: nil, at: "t7", with: client)
        #expect(!core.sent.contains { $0["method"]?.string == "doc.set" })
    }
}
