import Foundation
import Testing
@testable import HerdrKit

@Suite struct GlanceTests {
    let now = Date(timeIntervalSince1970: 1_797_000_000)

    func agent(_ key: String, _ state: String, title: String? = nil, msg: String? = nil, statusMs: UInt64? = nil,
               labels: [String: String] = [:], records: [String: AgentStatus] = [:], live: Bool = true) -> Glance.Agent {
        var t = Terminal(address: String(key.split(separator: "/").last!), state: live ? "live" : "finished",
                         status: AgentStatus(state: state, msg: msg), statusMs: statusMs, records: records, labels: labels)
        t.title = title
        return Glance.Agent(key: key, item: AttentionBoard().item(for: t))
    }

    @Test func countsEachAgentOnce() {
        let s = Glance.snapshot([
            agent("studio/t1", "blocked", title: "fix-auth", msg: "Allow Bash(rm -rf build)?", statusMs: 5),
            agent("studio/t2", "working"),
            agent("box/t9", "working"),
            agent("studio/t3", "done"),
            agent("studio/t4", "idle"),
            agent("studio/t5", "error"),
            agent("studio/t6", "working", live: false),
        ], now: now).state
        #expect(s.needsYou == 1 && s.working == 2 && s.done == 1)
        #expect(s.top == "fix-auth: Allow Bash(rm -rf build)?")
        #expect(s.updatedMs == 1_797_000_000_000)
    }

    /// The Mac's `done_counts_only_turns_nobody_has_seen` (herdr-app push.rs), case by case: the
    /// phone and the Mac's pushes must count the same.
    @Test func doneCountsOnlyTurnsNobodyHasSeen() {
        func done(_ status: String?, turn: UInt64, seen: String?) -> Int {
            let t = Terminal(address: "t1", status: status.map { AgentStatus(state: $0) }, turn: turn,
                             labels: seen.map { ["herdr.seen": $0] } ?? [:])
            return Glance.snapshot([Glance.Agent(key: "a/t1", item: AttentionBoard().item(for: t))], now: now).state.done
        }
        #expect(done("done", turn: 4, seen: "4") == 0, "looked at since it finished: idle")
        #expect(done("done", turn: 4, seen: "3") == 1, "finished after the last look")
        #expect(done("idle", turn: 4, seen: "3") == 1, "the turn decides, not the core's word")
        #expect(done("idle", turn: 4, seen: "4") == 0)
        #expect(done("done", turn: 4, seen: nil) == 1, "no client shares herdr.seen: the core's word")
        #expect(done("idle", turn: 4, seen: nil) == 0)
        #expect(done("done", turn: 4, seen: "junk") == 1, "an unreadable label is no label")
        #expect(done("working", turn: 9, seen: "1") == 0, "working is working")
        #expect(done("error", turn: 9, seen: "1") == 0)
        #expect(done(nil, turn: 9, seen: "1") == 0, "not an agent")
    }

    @Test func aSharedSeenTurnDecidesFinishedOrIdleInTheList() {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: [Terminal(address: "t1", status: AgentStatus(state: "done"), turn: 2)]))
        // This phone first saw it at turn 2: idle by its own rule. Another client says it last looked at 1.
        let t = Terminal(address: "t1", status: AgentStatus(state: "done"), turn: 2, labels: ["herdr.seen": "1"])
        #expect(board.item(for: t).attention == .doneUnseen)
        #expect(board.item(for: Terminal(address: "t1", status: AgentStatus(state: "done"), turn: 2, labels: ["herdr.seen": "2"])).attention == .idle)
    }

    @Test func aBlockedSubAgentMakesItsTerminalWait() {
        let s = Glance.snapshot([agent("studio/t1", "working", records: ["sub": AgentStatus(state: "blocked", msg: "Which db?")])], now: now)
        #expect(s.state.needsYou == 1 && s.state.working == 0)
        #expect(s.topKey == "studio/t1")
    }

    @Test func mutedAgentsDontNeedYouAndSnoozeNeverHidesABlockedOne() {
        let future = String(UInt64(now.timeIntervalSince1970 * 1000) + 60_000)
        let s = Glance.snapshot([
            agent("a/t1", "blocked", labels: ["herdr.mute": "1"]),
            agent("a/t2", "blocked", labels: ["fleet.snooze": future]),
            agent("a/t3", "working", labels: ["fleet.snooze": future]),
        ], now: now).state
        #expect(s.needsYou == 1)
        #expect(s.working == 1)
        #expect(Glance.isSnoozed(agent("a/t3", "working", labels: ["fleet.snooze": future]).item.terminal, now: now))
        #expect(!Glance.isSnoozed(agent("a/t3", "working", labels: ["fleet.snooze": "1000"]).item.terminal, now: now))
        #expect(!Glance.isSnoozed(agent("a/t2", "blocked", labels: ["fleet.snooze": future]).item.terminal, now: now))
    }

    @Test func topIsTheOneWaitingLongestAndIsClipped() {
        let s = Glance.snapshot([
            agent("a/t1", "blocked", title: "newer", msg: "b", statusMs: 20),
            agent("a/t2", "blocked", title: "older", msg: String(repeating: "x ", count: 50), statusMs: 10),
        ], now: now)
        #expect(s.topKey == "a/t2")
        #expect(s.top?.count == GlanceState.topLimit)
        #expect(s.top?.hasSuffix("…") == true)
        #expect(Glance.clip("a\n  b") == "a b")
    }

    @Test func contentStateJSONMatchesTheContract() throws {
        let json = #"{"needsYou": 2, "working": 5, "done": 1, "top": "fix-auth: Allow Bash(rm -rf build)?", "updatedMs": 1797000000000}"#
        let s = try JSONDecoder().decode(GlanceState.self, from: Data(json.utf8))
        #expect(s == GlanceState(needsYou: 2, working: 5, done: 1, top: "fix-auth: Allow Bash(rm -rf build)?", updatedMs: 1_797_000_000_000))
        // The sender sends top as null.
        let fromMac = try JSONDecoder().decode(GlanceState.self, from: Data(#"{"needsYou":0,"working":1,"done":0,"top":null,"updatedMs":1}"#.utf8))
        #expect(fromMac.top == nil)
        let keys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]).keys
        #expect(Set(keys) == ["needsYou", "working", "done", "top", "updatedMs"])
    }

    @Test func publishingWaitsExceptForSomeoneNewWaiting() {
        let a = GlanceState(needsYou: 1, working: 2, updatedMs: 1)
        #expect(Glance.delay(from: nil, to: a) == .zero)
        #expect(Glance.delay(from: a, to: GlanceState(needsYou: 1, working: 2, updatedMs: 99)) == nil)
        #expect(Glance.delay(from: a, to: GlanceState(needsYou: 2, working: 2)) == .zero)
        #expect(Glance.delay(from: a, to: GlanceState(needsYou: 0, working: 3)) == .seconds(2))
        #expect(Glance.delay(from: a, to: GlanceState(needsYou: 1, working: 2, top: "x")) == .seconds(2))
    }

    @Test func liveActivityStartsInFrontAndEndsWhenIdle() {
        let busy = GlanceState(working: 1)
        let waiting = GlanceState(needsYou: 1)
        let idle = GlanceState(done: 3)
        #expect(LiveActivityPlan.step(enabled: true, state: busy, running: false, canStart: true) == .start)
        #expect(LiveActivityPlan.step(enabled: true, state: waiting, running: false, canStart: false) == .none)
        #expect(LiveActivityPlan.step(enabled: true, state: waiting, running: true, canStart: false) == .update)
        #expect(LiveActivityPlan.step(enabled: true, state: idle, running: true, canStart: true) == .end)
        #expect(LiveActivityPlan.step(enabled: true, state: idle, running: false, canStart: true) == .none)
        #expect(LiveActivityPlan.step(enabled: false, state: busy, running: true, canStart: true) == .end)
        #expect(LiveActivityPlan.step(enabled: false, state: busy, running: false, canStart: true) == .none)
    }

    @Test func stalenessFollowsUpdatedMs() {
        let s = GlanceState(working: 1, updatedMs: UInt64(now.timeIntervalSince1970 * 1000))
        #expect(!s.isStale(now: now.addingTimeInterval(60)))
        #expect(s.isStale(now: now.addingTimeInterval(GlanceState.staleAfter)))
        #expect(GlanceState().isStale(now: now))
    }

    @Test func aPushMovesOnlyItsAgent() {
        var s = Glance.snapshot([agent("studio/t2", "working"), agent("studio/t3", "working")], now: now)
        let blocked = PushMessage(core: "studio", terminal: "t2", title: "fix-auth", state: "blocked", kind: "permission",
                                  turn: 1, msg: "Allow it?")
        s.apply(blocked, nowMs: 5)
        #expect(s.state.needsYou == 1 && s.state.working == 1)
        #expect(s.top == "fix-auth: Allow it?" && s.topKey == "studio/t2")
        #expect(s.updatedMs == 5)
        // The same push again (a retry) doesn't count twice.
        s.apply(blocked, nowMs: 6)
        #expect(s.state.needsYou == 1)
        // Another waiting agent doesn't take the top slot.
        s.apply(PushMessage(core: "box", terminal: "t1", title: "other", state: "blocked", turn: 1), nowMs: 7)
        #expect(s.state.needsYou == 2 && s.topKey == "studio/t2")
        s.apply(PushMessage(core: "studio", terminal: "t2", title: "fix-auth", state: "done", turn: 2), nowMs: 8)
        #expect(s.state.needsYou == 1 && s.state.done == 1 && s.top == nil)
        s.apply(PushMessage(core: "box", terminal: "t1", title: "other", state: "error", turn: 2), nowMs: 9)
        #expect(s.state.needsYou == 0)
        s.apply(PushMessage(core: "box", terminal: "t1", title: "other", state: "something-new", turn: 3), nowMs: 10)
        #expect(s.updatedMs == 9)
    }

    @Test func linksRoundTrip() {
        #expect(GlanceLink(GlanceLink.inbox.url) == .inbox)
        let link = GlanceLink.agent(key: "studio/t7")
        #expect(link == .agent(core: "studio", terminal: "t7"))
        #expect(GlanceLink(link.url) == link)
        #expect(GlanceLink(URL(string: "herdr://agent?key=nokey")!) == nil)
        #expect(GlanceLink(URL(string: "https://inbox")!) == nil)
        #expect(GlanceLink.agent(key: "t7") == .inbox)
    }

    @Test func storeRoundTrips() {
        let suite = "glance-tests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = GlanceStore(suiteName: suite)
        #expect(store.load() == nil)
        let s = GlanceSnapshot(agents: ["a/t1": .needsYou, "a/t2": .done], top: "x", topKey: "a/t1", updatedMs: 3)
        store.save(s)
        #expect(store.load() == s)
    }

    @Test func tokensAreLowercaseHex() {
        #expect(TokenHex.encode([0x00, 0xab, 0x0f, 0xff]) == "00ab0fff")
        #expect(TokenHex.encode(Data()) == "")
    }

    @Test func deviceRecordCarriesActivityTokensOnlyWhenSet() throws {
        let plain = DeviceRecord(token: "ab", environment: "sandbox", notifyKey: "k", topic: "com.kfiducia.kelpie", name: "p", updatedMs: 1)
        let plainJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(plainJSON["activity_token"] == nil && plainJSON["activity_start_token"] == nil)

        var full = plain
        full.activityToken = "0011"
        full.activityStartToken = "2233"
        let data = try JSONEncoder().encode(full)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["activity_token"] as? String == "0011")
        #expect(json["activity_start_token"] as? String == "2233")
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: data) == full)

        // A record an older phone wrote still reads.
        let old = #"{"token":"ab","environment":"sandbox","notify_key":"k","topic":"com.kfiducia.kelpie","name":"p","updated_ms":1}"#
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: Data(old.utf8)) == plain)
    }
}
