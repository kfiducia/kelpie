import Foundation
import Testing
@testable import HerdrKit

/// The same cases as herdr-fleet's tests/status.test.mjs ("Plan limits…"), so the phone and the
/// desktop read the file the same way.
@Suite struct PlanLimitsTests {
    let now = Date(timeIntervalSince1970: 1_797_000_000)

    func file(_ accounts: [String: JSONValue]) -> String {
        let v: JSONValue = .object(["v": .number(1), "at": .number(now.timeIntervalSince1970 * 1000),
                                    "host": .string("sixteen"), "accounts": .object(accounts)])
        return String(decoding: try! JSONEncoder().encode(v), as: UTF8.self)
    }

    func win(_ used: Double, resetsInMin: Double) -> JSONValue {
        .object(["used_percentage": .number(used),
                 "resets_at": .number((now.timeIntervalSince1970 + resetsInMin * 60).rounded())])
    }

    func entry(_ label: String? = nil, agoSec: Double = 0, five: JSONValue? = nil, week: JSONValue? = nil) -> JSONValue {
        var e: [String: JSONValue] = ["at": .number((now.timeIntervalSince1970 - agoSec) * 1000)]
        if let label { e["label"] = .string(label) }
        if let five { e["five_hour"] = five }
        if let week { e["seven_day"] = week }
        return .object(e)
    }

    func accounts(_ text: String, from: String = "") -> [PlanLimits.Account] {
        PlanLimits.merge(PlanLimits.readings(text, from: from, now: now))
    }

    @Test func oneReadingPerAccountTheNewestOfEveryMachine() {
        #expect(PlanLimits.readings("not json", from: "", now: now).isEmpty)
        #expect(PlanLimits.readings(#"{"v":2}"#, from: "", now: now).isEmpty)
        let older = PlanLimits.readings(file(["a": entry("me@x", agoSec: 600, five: win(10, resetsInMin: 100), week: win(5, resetsInMin: 3000))]),
                                        from: "sixteen", now: now)
        let newer = PlanLimits.readings(file(["a": entry("me@x", agoSec: 60, five: win(40, resetsInMin: 90), week: win(19, resetsInMin: 3000))]),
                                        from: "studio", now: now)
        let list = PlanLimits.merge(older + newer)
        #expect(list.count == 1)
        #expect(list[0].from == "studio")
        #expect(list[0].fiveHour?.used == 40)
        #expect(list[0].weekly?.used == 19)
    }

    @Test func aResetWindowStartsAgainAndTheFutureIsIgnored() {
        let reset = accounts(file(["a": entry("me@x", agoSec: 60, five: win(80, resetsInMin: -5), week: win(19, resetsInMin: 3000))]))
        #expect(reset[0].fiveHour?.current(now) == PlanLimits.Window(used: 0, resets: nil))
        #expect(PlanLimits.summary(reset, now: now)?.words == "5h 0% · wk 19%")
        // Judged when shown, not when read: a reading kept past its reset reads 0% then.
        let kept = accounts(file(["a": entry(five: win(85, resetsInMin: 2))]))
        #expect(PlanLimits.summary(kept, now: now)?.tone == .warn)
        let later = now.addingTimeInterval(5 * 60)
        #expect(PlanLimits.summary(kept, now: later) == .init(words: "5h 0% · wk –", tone: .normal, old: false))
        #expect(PlanLimits.resetWords(kept[0].fiveHour, now: later) == "")
        // A damaged file's huge number is clamped, not a crash.
        #expect(accounts(file(["a": entry(five: .object(["used_percentage": .number(1e300)]))]))[0].fiveHour?.used == 100)
        #expect(accounts(file(["a": entry("me@x", agoSec: -3600, five: win(1, resetsInMin: 9))])).isEmpty)
        #expect(accounts(file(["a": entry(five: win(150, resetsInMin: 9))]))[0].fiveHour?.used == 100)
        // The shape seen on a real machine: no 5-hour window yet (null).
        #expect(accounts(file(["a": entry("me@x", five: .null, week: win(21, resetsInMin: 9000))]))[0].fiveHour == nil)
    }

    @Test func wordsToneAndAge() {
        let one = accounts(file(["a": entry("me@x", agoSec: 120, five: win(34, resetsInMin: 100), week: win(19, resetsInMin: 3000))]))
        #expect(PlanLimits.summary(one, now: now) == .init(words: "5h 34% · wk 19%", tone: .normal, old: false))
        #expect(PlanLimits.resetWords(one[0].fiveHour, now: now) == "resets in 2 h")
        #expect(PlanLimits.resetWords(one[0].weekly, now: now) == "resets in 2 d")
        #expect(PlanLimits.ago(one[0].at, now: now) == "2 min ago")
        #expect(PlanLimits.summary([], now: now) == nil)
        #expect(PlanLimits.summary(accounts(file(["a": entry(five: win(80, resetsInMin: 30))])), now: now)?.tone == .warn)
        #expect(PlanLimits.summary(accounts(file(["a": entry(five: win(10, resetsInMin: 30), week: win(95, resetsInMin: 999))])), now: now)?.tone == .high)
        #expect(PlanLimits.summary(accounts(file(["a": entry(week: win(19, resetsInMin: 999))])), now: now)?.words == "5h – · wk 19%")
        let old = PlanLimits.summary(accounts(file(["a": entry(agoSec: PlanLimits.staleAfter + 1, five: win(95, resetsInMin: 300))])), now: now)
        #expect(old?.tone == .normal)
        #expect(old?.old == true)
        let two = accounts(file(["a": entry("kyle@home", five: win(5, resetsInMin: 30), week: win(2, resetsInMin: 999)),
                                 "b": entry("work@co", five: win(50, resetsInMin: 30), week: win(9, resetsInMin: 999))]))
        #expect(PlanLimits.summary(two, now: now)?.words == "kyle 5h 5% · wk 2%  work 5h 50% · wk 9%")
    }
}
