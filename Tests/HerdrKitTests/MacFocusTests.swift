import Testing
@testable import HerdrKit

@Suite struct MacFocusTests {
    let now: UInt64 = 1_797_000_000_000

    func doc(_ focused: String?, active: Bool = true, agoMs: UInt64 = 1_000) -> JSONValue {
        var o: [String: JSONValue] = ["last_input_ms": .number(Double(now - agoMs)), "active": .bool(active),
                                      "updated_ms": .number(Double(now - agoMs))]
        o["focused"] = focused.map { .string($0) } ?? .null
        return .object(o)
    }

    @Test func anAgentFocusedOnAMacInUseIsOnScreen() {
        let got = MacFocus.focused([("studio", doc("t7")), ("m2air", doc("studio/t9"))], nowMs: now)
        #expect(got == ["studio/t7", "studio/t9"])
    }

    @Test func onlyThatMachinesAgentAndNoFutureClocks() {
        let got = MacFocus.focused([("studio", doc("t7"))], nowMs: now)
        #expect(got.contains("studio/t7") && !got.contains("m2air/t7"))
        let ahead: JSONValue = .object(["active": .bool(true), "focused": .string("t7"),
                                        "updated_ms": .number(Double(now + ShowOnMac.skewMs + 60_000)),
                                        "last_input_ms": .number(Double(now + ShowOnMac.skewMs + 60_000))])
        #expect(MacFocus.focused([("studio", ahead)], nowMs: now).isEmpty)
    }

    @Test func aMacStillSayingActiveLongAfterItsLastInputCountsForNothing() {
        let stuck: JSONValue = .object(["active": .bool(true), "focused": .string("t7"),
                                        "updated_ms": .number(Double(now - 1_000)),
                                        "last_input_ms": .number(Double(now - MacFocus.inputMs - 60_000))])
        #expect(MacFocus.focused([("studio", stuck)], nowMs: now).isEmpty)
    }

    @Test func idleStaleOrOldDocsSayNothing() {
        #expect(MacFocus.focused([("studio", doc("t7", active: false))], nowMs: now).isEmpty)
        #expect(MacFocus.focused([("studio", doc("t7", agoMs: MacFocus.freshMs + 1))], nowMs: now).isEmpty)
        #expect(MacFocus.focused([("studio", doc(nil))], nowMs: now).isEmpty)
        // Today's docs carry only last_input_ms: nothing focused, nothing hidden.
        #expect(MacFocus.focused([("studio", .object(["last_input_ms": .number(Double(now))]))], nowMs: now).isEmpty)
        #expect(MacFocus.focused([("studio", nil)], nowMs: now).isEmpty)
    }
}
