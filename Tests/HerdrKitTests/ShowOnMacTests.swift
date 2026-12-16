import Testing
@testable import HerdrKit

@Suite struct ShowOnMacTests {
    @Test func theAddressIsAsTheTargetMacNamesIt() {
        #expect(ShowOnMac.address(agent: "studio/t5x", onCore: "studio") == "t5x")
        #expect(ShowOnMac.address(agent: "studio/t5x", onCore: "sixteen") == "studio/t5x")
        // A name that merely starts the same isn't that machine.
        #expect(ShowOnMac.address(agent: "studio2/t1", onCore: "studio") == "studio2/t1")
    }

    @Test func onlyPlainAddressesReachTheShell() {
        #expect(ShowOnMac.line(address: "m2air/t2g") == "[ \"$(uname)\" = Darwin ] || exit 127; open 'herdr://terminal/m2air/t2g'")
        #expect(ShowOnMac.line(address: "build.box/t1") != nil)
        #expect(ShowOnMac.line(address: "t1'; rm -rf ~") == nil)
        for bad in ["a/../t1", "./t1", "a//t1", "t1/", "t1%2F", "t1?x", "t1#x", "t1\nid", "a/-t1", "t 1"] {
            #expect(ShowOnMac.line(address: bad) == nil, "\(bad)")
        }
        #expect(ShowOnMac.line(address: "$(id)") == nil)
        #expect(ShowOnMac.line(address: "") == nil)
        #expect(ShowOnMac.line(address: "-t1") == nil)
        #expect(ShowOnMac.line(address: "té") == nil)
    }

    @Test func theMacUsedMostRecentlyWinsElseTheAgentsOwn() {
        let now: UInt64 = 10_000_000
        let macs: [(host: String, lastInputMs: UInt64?)] = [
            ("studio", now - 60_000), ("m2air", now - 5_000), ("sixteen", nil),
        ]
        #expect(ShowOnMac.pick(macs, nowMs: now, fallback: "studio") == "m2air")
        // Nobody at any Mac in the last 10 minutes: the agent's own (a Herdr Mac: it has a reading).
        let idle: [(host: String, lastInputMs: UInt64?)] = [
            ("m2air", now - ShowOnMac.presentMs - 1), ("studio", now - ShowOnMac.presentMs - 60_000),
        ]
        #expect(ShowOnMac.pick(idle, nowMs: now, fallback: "studio") == "studio")
        #expect(ShowOnMac.pick([], nowMs: now, fallback: nil) == nil)
        // Nobody recent and the agent's own machine isn't a Herdr Mac (no reading): the Mac used last.
        let linuxAgent: [(host: String, lastInputMs: UInt64?)] = [("box", nil), ("studio", now - 3_600_000)]
        #expect(ShowOnMac.pick(linuxAgent, nowMs: now, fallback: "box") == "studio")
        // A clock far ahead doesn't win.
        let skewed: [(host: String, lastInputMs: UInt64?)] = [("fast", now + 3_600_000), ("m2air", now - 5_000)]
        #expect(ShowOnMac.pick(skewed, nowMs: now, fallback: nil) == "m2air")
    }
}
