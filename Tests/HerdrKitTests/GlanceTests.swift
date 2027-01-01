import Foundation
import Testing
@testable import HerdrKit

@Suite struct GlanceTests {
    let now = Date(timeIntervalSince1970: 1_797_000_000)

    func agent(_ key: String, _ state: String, title: String? = nil, msg: String? = nil, statusMs: UInt64? = nil,
               labels: [String: String] = [:], records: [String: AgentStatus] = [:], live: Bool = true, turn: UInt64 = 0) -> Glance.Agent {
        var t = Terminal(address: String(key.split(separator: "/").last!), state: live ? "live" : "finished",
                         status: AgentStatus(state: state, msg: msg), turn: turn, statusMs: statusMs, records: records, labels: labels)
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

    @Test func twoReportsOfOneAgentCountTheMostUrgent() {
        let blocked = agent("studio/t1", "blocked", title: "build", msg: "Go?", statusMs: 5)
        let working = agent("studio/t1", "working")
        let done = agent("studio/t1", "done")
        for reports in [[blocked, working, done], [done, working, blocked], [working, blocked, done]] {
            let s = Glance.snapshot(reports, now: now).state
            #expect(s.needsYou == 1 && s.working == 0 && s.done == 0)
            #expect(s.top == "build: Go?")
        }
        for reports in [[working, done], [done, working]] {
            let s = Glance.snapshot(reports, now: now).state
            #expect(s.working == 1 && s.done == 0)
        }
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

    @Test func aRelayedStateSaysWhoSentItAndWhen() throws {
        let json = #"{"needsYou":0,"working":1,"done":0,"top":null,"updatedMs":1,"src":"sum","sentMs":1797000000000}"#
        let s = try JSONDecoder().decode(GlanceState.self, from: Data(json.utf8))
        #expect(s.src == "sum")
        #expect(s.sentMs == 1_797_000_000_000)
        #expect(s.sameContent(as: GlanceState(working: 1, updatedMs: 99)))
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

    /// A done push for an agent standing by a herdr-ask (the Mac sends `ask`) keeps it as needing
    /// you, as the app and the Live Activity count it; the next done without one is done.
    @Test func aDonePushWithAStandingAskNeedsYou() throws {
        var s = Glance.snapshot([agent("studio/t2", "working")], now: now)
        let json = #"{"core":"studio","terminal":"t2","title":"job","state":"done","turn":3,"body":"Asked.","ask":"Where does it run?"}"#
        let asked = try JSONDecoder().decode(PushMessage.self, from: Data(json.utf8))
        #expect(asked.ask == "Where does it run?")
        s.apply(PushMessage(core: "studio", terminal: "t2", title: "job", state: "blocked", kind: "permission",
                            turn: 2, msg: "Run rm -rf build?"), nowMs: 4)
        #expect(s.top == "job: Run rm -rf build?")
        s.apply(asked, nowMs: 5)
        #expect(s.state.needsYou == 1 && s.state.done == 0)
        // The top agent's new question replaces its old one.
        #expect(s.top == "job: Where does it run?" && s.topKey == "studio/t2")
        s.apply(PushMessage(core: "studio", terminal: "t2", title: "job", state: "done", turn: 5), nowMs: 6)
        #expect(s.state.needsYou == 0 && s.state.done == 1 && s.top == nil)
        // An older Mac leaves `ask` out: a plain done, as before.
        let old = try JSONDecoder().decode(PushMessage.self, from: Data(#"{"core":"box","terminal":"t1","title":"x","state":"done","turn":1}"#.utf8))
        #expect(old.ask == nil)
        // An ask of another shape is dropped; the push still reads.
        let odd = try JSONDecoder().decode(PushMessage.self, from: Data(#"{"core":"box","terminal":"t1","title":"x","state":"done","turn":1,"ask":{"text":"?"}}"#.utf8))
        #expect(odd.ask == nil && odd.turn == 1)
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

    @Test func onlyMachinesThatAnsweredSpeakForTheActivity() {
        let machines = ["a", "b"]
        let busy = GlanceState(working: 1)
        let waiting = GlanceState(needsYou: 1)
        let quiet = GlanceState()
        func decide(_ state: GlanceState, _ answered: Set<String>, shown: Int?) -> GlancePublish.Decision {
            GlancePublish.decide(state: state, machines: machines, answered: answered,
                                 shown: shown.map { .init(needsYou: $0, source: .app, ageMs: 0) })
        }
        #expect(decide(waiting, [], shown: 1) == .keep)
        #expect(decide(quiet, ["a", "b"], shown: 1) == .publish(mayEnd: true))
        #expect(decide(busy, ["a"], shown: 1) == .publish(mayEnd: false))
        #expect(decide(waiting, ["a"], shown: nil) == .publish(mayEnd: false))
        #expect(decide(quiet, ["a"], shown: 1) == .publish(mayEnd: false))
        #expect(decide(quiet, ["a"], shown: 0) == .keep)
        #expect(decide(quiet, ["a"], shown: nil) == .keep)
        #expect(GlancePublish.decide(state: quiet, machines: [], answered: [], shown: nil) == .publish(mayEnd: true))
    }

    @Test func aFreshPushsNeedsYouIsNotLoweredWhileAMachineIsSilent() {
        let fresh = GlancePublish.pushFreshMs
        func decide(needsYou: Int, answered: Set<String> = ["a"], shown: Int = 1,
                    source: ActivityLog.Source = .relaySum, age: UInt64 = 0) -> GlancePublish.Decision {
            GlancePublish.decide(state: GlanceState(needsYou: needsYou, working: 1), machines: ["a", "b"], answered: answered,
                                 shown: .init(needsYou: shown, source: source, ageMs: age))
        }
        // Lower, or the same: kept, whoever pushed it.
        for source: ActivityLog.Source in [.relaySum, .relayMac, .push] {
            #expect(decide(needsYou: 0, source: source) == .keep)
        }
        #expect(decide(needsYou: 1) == .keep)
        #expect(decide(needsYou: 0, age: fresh) == .keep)
        // More than the push said: published.
        #expect(decide(needsYou: 2) == .publish(mayEnd: false))
        // A push with no "needs you" has nothing to protect.
        #expect(decide(needsYou: 0, shown: 0) == .publish(mayEnd: false))
        // Old, the app's own, or every machine answered: cleared.
        #expect(decide(needsYou: 0, age: fresh + 1) == .publish(mayEnd: false))
        #expect(decide(needsYou: 0, source: .app) == .publish(mayEnd: false))
        #expect(decide(needsYou: 0, answered: ["a", "b"]) == .publish(mayEnd: true))
    }

    @Test func aSilentMachineIsUnreachableNotProof() {
        let some = GlancePublish.look(machines: ["a", "b"], answered: ["a"])
        #expect(some.settled)
        #expect(some.unreachable == 1)
        #expect(!GlancePublish.look(machines: ["a"], answered: []).settled)
        #expect(GlancePublish.look(machines: [], answered: []).settled)
    }

    @Test func aPartialViewNeverEndsTheActivity() {
        let quiet = GlanceState()
        #expect(LiveActivityPlan.step(enabled: true, state: quiet, running: true, canStart: true, mayEnd: false) == .update)
        #expect(LiveActivityPlan.step(enabled: true, state: quiet, running: false, canStart: true, mayEnd: false) == .none)
        #expect(LiveActivityPlan.step(enabled: false, state: quiet, running: true, canStart: true, mayEnd: false) == .end)
    }

    @Test func aLiveActivityTapIsStillTheInbox() {
        #expect(GlanceLink(GlanceLink.activityURL) == .inbox)
        #expect(GlanceLink.isActivityTap(GlanceLink.activityURL))
        #expect(!GlanceLink.isActivityTap(GlanceLink.inbox.url))
        #expect(!GlanceLink.isActivityTap(URL(string: "herdr://agent?key=a/t1&from=activity")!))
        #expect(!GlanceLink.isActivityTap(URL(string: "https://inbox?from=activity")!))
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
    /// An ask the agent still stands by (herdr-ask) counts as needing you, as the Mac's sender
    /// does (`status_item::asking`); the phone used to show 0 while the Live Activity counted it.
    @Test func aStandingAskCountsAsNeedingYou() {
        let ask = ["fleet.ask": "3|1797560419176|decide|Where does the job run?"]
        let s = Glance.snapshot([agent("studio/t1", "done", title: "job", labels: ask, turn: 3)], now: now).state
        #expect(s.needsYou == 1 && s.working == 0 && s.done == 0)
        #expect(s.top == "job: Where does the job run?")
    }

    @Test func anAskOnlyCountsWhileTheAgentStandsByIt() {
        func needsYou(turn: UInt64, ask: String, state: String) -> Int {
            Glance.snapshot([agent("studio/t1", state, labels: ["fleet.ask": ask], turn: turn)], now: now).state.needsYou
        }
        #expect(needsYou(turn: 3, ask: "3|1|decide|hi", state: "done") == 1, "still on the ask's turn")
        #expect(needsYou(turn: 4, ask: "3|1|decide|hi", state: "done") == 0, "the turn moved on: answered or worked again")
        #expect(needsYou(turn: 3, ask: "3|1|decide|hi", state: "working") == 0, "at work again: not waiting")
        #expect(needsYou(turn: 3, ask: "junk", state: "done") == 0, "an unreadable ask is no ask")
        #expect(needsYou(turn: 3, ask: "3|1|decide", state: "done") == 0, "a cut-off ask is no ask")
    }

    /// The text is the rest of the label, pipes and all, as the Mac (`splitn(4, '|')`) and fleet
    /// (`parts.slice(3).join("|")`) read it: a question about `a | b` still counts.
    @Test func anAsksTextMayHoldPipes() {
        let ask = AgentLabels.standingAsk(["fleet.ask": "3|1797560419176|decide|Run it on A | B?||"], turn: 3, working: false)
        #expect(ask?.text == "Run it on A | B?||")
        #expect(ask?.askedAt == 1_797_560_419_176)
        let s = Glance.snapshot([agent("studio/t1", "done", title: "job", labels: ["fleet.ask": "3|1|action|a|b"], turn: 3)], now: now).state
        #expect(s.needsYou == 1 && s.top == "job: a|b")
    }

    @Test func aMutedAskNeverCountsAndASnoozedOneStillDoes() {
        let ask = ["fleet.ask": "3|1|decide|hi"]
        let future = String(UInt64(now.timeIntervalSince1970 * 1000) + 60_000)
        #expect(Glance.snapshot([agent("a/t1", "done", labels: ask.merging(["herdr.mute": "1"]) { a, _ in a }, turn: 3)], now: now).state.needsYou == 0)
        #expect(Glance.snapshot([agent("a/t2", "done", labels: ask.merging(["fleet.snooze": future]) { a, _ in a }, turn: 3)], now: now).state.needsYou == 1,
                "the Mac's sender counts a snoozed ask; so does the phone")
    }

    @Test func theListShowsAStandingAskAsWaiting() {
        var board = AttentionBoard()
        board.upsert(Terminal(address: "t1", status: AgentStatus(state: "done"), turn: 3,
                              labels: ["fleet.ask": "3|1797560419176|action|Land it?"]))
        let item = board.item(for: board.terminals["t1"]!)
        #expect(item.attention == .needsYou)
        #expect(item.ask?.text == "Land it?" && item.blocked == nil)
        #expect(board.needsYouCount == 1)
    }

}