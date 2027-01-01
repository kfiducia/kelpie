import Foundation
import Testing
@testable import HerdrKit

/// Unread, snooze and mute marks (shared with the desktop's fleet sidebar as terminal labels),
/// and the command field's parsing.
@Suite struct AgentMarksTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var nowMs: UInt64 { AgentLabels.ms(now) }

    func board(_ terminals: Terminal...) -> AttentionBoard {
        var board = AttentionBoard()
        board.apply(Snapshot(seq: 1, terminals: terminals))
        return board
    }

    static func agent(_ address: String, _ state: String, kind: String? = nil, turn: UInt64 = 1,
                      labels: [String: String] = [:]) -> Terminal {
        Terminal(address: address, status: AgentStatus(state: state, kind: kind), turn: turn, labels: labels)
    }

    @Test func labelsReadLikeFleet() {
        #expect(AgentLabels.isUnread(["fleet.unread": "1"]))
        #expect(!AgentLabels.isUnread(["fleet.unread": "true"]), "fleet only counts \"1\"")
        #expect(AgentLabels.snoozedUntil(["fleet.snooze": "1800000000000"]) == 1_800_000_000_000)
        #expect(AgentLabels.snoozedUntil(["fleet.snooze": "soon"]) == 0, "Number(x) || 0")
        #expect(AgentLabels.snoozedUntil([:]) == 0)
        #expect(AgentLabels.isMuted(["herdr.mute": "1"]))
        #expect(!AgentLabels.isMuted(["herdr.mute": ""]))
    }

    @Test func aSnoozedAgentMovesAsideUntilItWaitsOnYou() {
        let later = String(Self.nowMs + 3_600_000)
        let b = board(Self.agent("t1", "idle", labels: ["fleet.snooze": later]),
                      Self.agent("t2", "blocked", kind: "permission", labels: ["fleet.snooze": later]),
                      Self.agent("t3", "working", labels: ["fleet.snooze": later]))
        let items = Dictionary(uniqueKeysWithValues: b.items(now: Self.now).map { ($0.id, $0) })
        #expect(items["t1"]?.isSnoozed == true)
        #expect(items["t1"]?.snoozedUntil == Self.now.addingTimeInterval(3600))
        #expect(items["t3"]?.isSnoozed == true)
        // fleet's parkedNow: never hidden while blocked, and it counts as needing you.
        #expect(items["t2"]?.isSnoozed == false)
        #expect(items["t2"]?.attention == .needsYou)
        #expect(b.needsYouCount == 1)
    }

    @Test func aSnoozeThatRanOutComesBackAsUnread() {
        let b = board(Self.agent("t1", "idle", labels: ["fleet.snooze": String(Self.nowMs - 1)]))
        let item = b.items(now: Self.now)[0]
        #expect(!item.isSnoozed)
        #expect(item.unread)
        #expect(item.attention == .doneUnseen)
    }

    @Test func unreadSortsWithTheFinishedOnes() {
        let b = board(Self.agent("t1", "idle", labels: ["fleet.unread": "1"]),
                      Self.agent("t2", "working", labels: ["fleet.unread": "1"]),
                      Self.agent("t3", "idle"))
        let items = Dictionary(uniqueKeysWithValues: b.items(now: Self.now).map { ($0.id, $0) })
        // Seen at snapshot time, so only the mark makes t1 news.
        #expect(items["t1"]?.attention == .doneUnseen)
        #expect(items["t1"]?.unread == true)
        #expect(items["t2"]?.attention == .working, "a working agent stays in Working, with its dot")
        #expect(items["t2"]?.unread == true)
        #expect(items["t3"]?.attention == .idle)
    }

    @Test func mutedRowsStayInTheList() {
        let b = board(Self.agent("t1", "blocked", kind: "question", labels: ["herdr.mute": "1"]))
        let item = b.items(now: Self.now)[0]
        #expect(item.muted)
        #expect(item.attention == .needsYou)
        #expect(b.needsYouCount == 1)
    }

    @Test func labelEventsUpdateTheBoard() {
        var b = board(Self.agent("t1", "idle"))
        b.apply(CoreEvent(seq: 2, type: "labels", terminal: "t1",
                          data: .object(["labels": .object(["fleet.unread": .string("1"), "herdr.mute": .string("1")])])))
        var item = b.items(now: Self.now)[0]
        #expect(item.unread && item.muted)
        // Each labels event carries the whole map: a label gone from it is gone.
        b.apply(CoreEvent(seq: 3, type: "labels", terminal: "t1", data: .object(["labels": .object([:])])))
        item = b.items(now: Self.now)[0]
        #expect(!item.unread && !item.muted)
    }

    @Test func settingLabelsLocallyRemovesEmptyOnes() {
        var b = board(Self.agent("t1", "idle", labels: ["fleet.unread": "1", "herdr.space": "s1"]))
        b.setLabels(["fleet.unread": "", "herdr.mute": "1"], on: "t1")
        #expect(b.terminals["t1"]?.labels == ["herdr.space": "s1", "herdr.mute": "1"])
        b.setLabels(["fleet.unread": "1"], on: "nope") // unknown: nothing happens
        #expect(b.terminals["nope"] == nil)
    }

    @Test func marksWriteTheLabelsFleetReads() {
        let until = Self.now.addingTimeInterval(1800)
        #expect(AgentMark.markUnread.changes([:], now: Self.now, turn: 0) == ["fleet.unread": "1"])
        // Read raises herdr.seen (and writes it when missing); unread lowers it to the turn before.
        #expect(AgentMark.markRead.changes(["fleet.unread": "1"], now: Self.now, turn: 0) == ["fleet.unread": "", "herdr.seen": "0"])
        #expect(AgentMark.markRead.changes(["herdr.seen": "7"], now: Self.now, turn: 7) == ["fleet.unread": ""], "never lowered")
        #expect(AgentMark.markUnread.changes(["herdr.seen": "7"], now: Self.now, turn: 7) == ["fleet.unread": "1", "herdr.seen": "6"])
        #expect(AgentMark.snooze(until: until).changes([:], now: Self.now, turn: 0) == ["fleet.snooze": String(Self.nowMs + 1_800_000)])
        #expect(AgentMark.unsnooze.changes([:], now: Self.now, turn: 0) == ["fleet.snooze": ""])
        #expect(AgentMark.mute.changes([:], now: Self.now, turn: 0) == ["herdr.mute": "1"])
        #expect(AgentMark.unmute.changes([:], now: Self.now, turn: 0) == ["herdr.mute": ""])
        // Reading one whose snooze ran out drops that too, as focusing it on the desktop does.
        let woke = ["fleet.snooze": String(Self.nowMs - 5)]
        #expect(AgentMark.markRead.changes(woke, now: Self.now, turn: 0) == ["fleet.unread": "", "fleet.snooze": "", "herdr.seen": "0"])
    }

    /// fleet's `parkedNow` (fleet-board/term-labels.js), case by case, and the shelf cases in
    /// herdr-fleet tests/agents.test.mjs ("5:3" parked at turn 3).
    @Test func parkedNowMatchesFleet() {
        let soon = String(Self.nowMs + 1000)
        func parked(_ labels: [String: String], working: Bool = false, blocked: Bool = false, turn: UInt64 = 3) -> Bool {
            AgentLabels.parkedNow(labels, working: working, blocked: blocked, turn: turn, now: Self.now)
        }
        #expect(parked(["fleet.snooze": soon]), "snoozed")
        #expect(!parked(["fleet.snooze": soon], blocked: true), "one waiting on you wakes at once")
        #expect(parked(["fleet.snooze": soon], working: true), "a snooze holds while it works")
        #expect(parked(["fleet.settled": "5:3"]), "settled")
        #expect(!parked(["fleet.settled": "5:3"], turn: 4), "a turn since brings it back")
        #expect(!parked(["fleet.settled": "5:3"], working: true), "working brings it back")
        #expect(!parked(["fleet.settled": "5:3"], blocked: true), "waiting on you brings it back")
        #expect(parked(["fleet.settled": "5"], turn: 0), "no turn reads as 0")
        #expect(!parked(["fleet.settled": "5"], turn: 1))
        #expect(!parked(["fleet.settled": ""]), "cleared")
        #expect(!parked(["fleet.settled": "0:3"]), "no time, not settled")
        #expect(!parked(["fleet.settled": "x:3"]), "NaN, not settled")
        #expect(!parked(["fleet.snooze": String(Self.nowMs - 1)]), "a snooze that ran out")
        #expect(AgentLabels.settledOf(["fleet.settled": "1797000000000:12"])! == (1_797_000_000_000, 12))
    }

    @Test func parkedAgentsGoAsideUntilTheyAreBack() {
        let b = board(Self.agent("t1", "idle", turn: 3, labels: ["fleet.settled": "5:3"]),
                      Self.agent("t2", "idle", turn: 4, labels: ["fleet.settled": "5:3"]),
                      Self.agent("t3", "working", turn: 3, labels: ["fleet.settled": "5:3"]),
                      Self.agent("t4", "blocked", kind: "question", turn: 3, labels: ["fleet.settled": "5:3"]))
        let items = Dictionary(uniqueKeysWithValues: b.items(now: Self.now).map { ($0.id, $0) })
        #expect(items["t1"]?.isParked == true)
        #expect(items["t1"]?.isAside == true)
        #expect(items["t1"]?.parkedAt == Date(timeIntervalSince1970: 0.005))
        #expect(items["t2"]?.isAside == false)
        #expect(items["t3"]?.isAside == false)
        #expect(items["t4"]?.isAside == false)
        #expect(items["t4"]?.attention == .needsYou)
        #expect(b.needsYouCount == 1)
    }

    @Test func theFoldedSectionPutsSnoozedFirstThenTheLatestParked() {
        let soon = String(Self.nowMs + 10), later = String(Self.nowMs + 9000)
        let b = board(Self.agent("later", "idle", labels: ["fleet.snooze": later]),
                      Self.agent("soon", "idle", labels: ["fleet.snooze": soon]),
                      Self.agent("put", "idle", labels: ["fleet.settled": "9:1"]),
                      Self.agent("putLast", "idle", labels: ["fleet.settled": "20:1"]))
        let order = b.items(now: Self.now).filter(\.isAside).sorted(by: AttentionItem.asideOrder).map(\.id)
        #expect(order == ["soon", "later", "putLast", "put"])
    }

    @Test func parkingWritesWhatTheDeskWrites() {
        // The desk's Park: `fleet.settled=<now>:<turn>`; its unpark clears snooze too.
        let t = Self.agent("t1", "idle", turn: 7)
        #expect(AgentMark.park.changes(for: t, now: Self.now) == ["fleet.settled": "\(Self.nowMs):7"])
        #expect(AgentMark.unpark.changes([:], now: Self.now, turn: 7) == ["fleet.settled": ""])
        #expect(AgentMark.unpark.changes(["fleet.snooze": "9"], now: Self.now, turn: 7) == ["fleet.settled": "", "fleet.snooze": ""])
        let b = board(Self.agent("w", "working"), Self.agent("q", "blocked", kind: "question"), Self.agent("i", "idle"))
        let items = Dictionary(uniqueKeysWithValues: b.items(now: Self.now).map { ($0.id, $0) })
        #expect(AgentMark.parkRefusal(items["w"]!) != nil)
        #expect(AgentMark.parkRefusal(items["q"]!) != nil)
        #expect(AgentMark.parkRefusal(items["i"]!) == nil)
    }

    @Test func openingClearsUnreadAndAnEndedSnoozeOnly() {
        #expect(AgentMark.opened([:], now: Self.now).isEmpty, "nothing to write")
        // Looking raises herdr.seen to the turn on screen: written when missing, never lowered.
        #expect(AgentMark.opened([:], turn: 3, now: Self.now) == ["herdr.seen": "3"])
        #expect(AgentMark.opened(["herdr.seen": "2"], turn: 3, now: Self.now) == ["herdr.seen": "3"])
        #expect(AgentMark.opened(["herdr.seen": "3"], turn: 3, now: Self.now).isEmpty)
        #expect(AgentMark.opened(["herdr.seen": "5"], turn: 3, now: Self.now).isEmpty, "a later look elsewhere stands")
        #expect(AgentMark.opened(["fleet.unread": "1"], now: Self.now) == ["fleet.unread": ""])
        let running = ["fleet.snooze": String(Self.nowMs + 60_000)]
        #expect(AgentMark.opened(running, now: Self.now).isEmpty, "a running snooze stays")
        let ended = ["fleet.snooze": String(Self.nowMs - 60_000), "herdr.mute": "1"]
        #expect(AgentMark.opened(ended, now: Self.now) == ["fleet.snooze": ""], "mute stays")
    }

    @Test func labelParamsCarryOnlyTheChanges() {
        let p = AgentLabels.params("box/t7", ["fleet.unread": ""])
        #expect(p["terminal"] == .string("box/t7"))
        #expect(p["labels"] == .object(["fleet.unread": .string("")]))
    }

    @Test func tomorrowIsNineInTheMorning() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let lateNight = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 23, minute: 50)))
        let until = SnoozeChoice.tomorrow.until(from: lateNight, calendar: cal)
        let parts = cal.dateComponents([.day, .hour, .minute], from: until)
        #expect(parts.day == 13 && parts.hour == 9 && parts.minute == 0)
        // Just after midnight it's still "tomorrow": the next calendar day, not in nine hours.
        let early = try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 0, minute: 10)))
        #expect(cal.component(.day, from: SnoozeChoice.tomorrow.until(from: early, calendar: cal)) == 14)
        #expect(SnoozeChoice.thirtyMinutes.until(from: Self.now) == Self.now.addingTimeInterval(1800))
    }
}

@Suite struct QuickCommandTests {
    let now = AgentMarksTests.now

    @Test func appCommandsAct() throws {
        #expect(try QuickCommand.parse("/close") == .close)
        #expect(try QuickCommand.parse(" /Unread ") == .mark(.markUnread))
        #expect(try QuickCommand.parse("/read") == .mark(.markRead))
        #expect(try QuickCommand.parse("/unsnooze") == .mark(.unsnooze))
        #expect(try QuickCommand.parse("/mute") == .mark(.mute))
        #expect(try QuickCommand.parse("/unmute") == .mark(.unmute))
        #expect(try QuickCommand.parse("/park") == .mark(.park))
        #expect(try QuickCommand.parse("/unpark") == .mark(.unpark))
    }

    @Test func snoozeTakesALength() throws {
        #expect(try QuickCommand.parse("/snooze 30m", now: now) == .mark(.snooze(until: now.addingTimeInterval(1800))))
        #expect(try QuickCommand.parse("/snooze 1h", now: now) == .mark(.snooze(until: now.addingTimeInterval(3600))))
        #expect(try QuickCommand.parse("/snooze  2H", now: now) == .mark(.snooze(until: now.addingTimeInterval(7200))))
        let cal = Calendar.current
        #expect(try QuickCommand.parse("/snooze tomorrow", now: now, calendar: cal)
                == .mark(.snooze(until: SnoozeChoice.tomorrow.until(from: now, calendar: cal))))
        #expect(throws: QuickCommand.ParseError.snoozeLength("")) { try QuickCommand.parse("/snooze") }
        #expect(throws: QuickCommand.ParseError.snoozeLength("5 years")) { try QuickCommand.parse("/snooze 5 years") }
    }

    @Test func otherSlashCommandsGoToTheAgentAsTyped() throws {
        #expect(try QuickCommand.parse("/compact") == .send("/compact"))
        #expect(try QuickCommand.parse("  /model opus ") == .send("/model opus"))
        #expect(try QuickCommand.parse("/Compact keep the plan") == .send("/Compact keep the plan"))
        // An app command with words after it isn't ours.
        #expect(try QuickCommand.parse("/close the PR") == .send("/close the PR"))
    }

    @Test func notACommand() {
        #expect(throws: QuickCommand.ParseError.notACommand) { try QuickCommand.parse("fix the tests") }
        #expect(throws: QuickCommand.ParseError.noName) { try QuickCommand.parse("/") }
        #expect(throws: QuickCommand.ParseError.notACommand) { try QuickCommand.parse("") }
        #expect(throws: QuickCommand.ParseError.controlCharacter) { try QuickCommand.parse("/compact\n/clear") }
    }

    @Test func suggestionsFollowWhatsTyped() {
        #expect(QuickCommand.suggestions(for: "").isEmpty)
        #expect(QuickCommand.suggestions(for: "hello").isEmpty)
        #expect(QuickCommand.suggestions(for: "/").count == QuickCommand.commands.count)
        #expect(QuickCommand.suggestions(for: "/c").map(\.text) == ["/close", "/compact", "/clear", "/cost", "/context"])
        #expect(QuickCommand.suggestions(for: "/un").map(\.text) == ["/unread", "/unsnooze", "/unpark", "/unmute"])
        #expect(QuickCommand.suggestions(for: "/close").isEmpty, "already complete")
        #expect(QuickCommand.suggestions(for: "/sn").map(\.text) == ["/snooze "])
        #expect(QuickCommand.suggestions(for: "/snooze ").map(\.text) == ["/snooze 30m", "/snooze 1h", "/snooze 2h", "/snooze tomorrow"])
        #expect(QuickCommand.suggestions(for: "/snooze").count == 4, "its lengths, not itself")
        #expect(QuickCommand.suggestions(for: "/snooze t").map(\.text) == ["/snooze tomorrow"])
        #expect(QuickCommand.suggestions(for: "/snooze 1h").isEmpty)
        #expect(QuickCommand.suggestions(for: "/compact ").isEmpty)
    }
}

/// The command send path: refuses into a waiting dialog or a menu, else sends without force.
@Suite struct SendCommandTests {
    static func terminal(_ json: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test func sendsToAnAgentThatIsntWaiting() async throws {
        let core = CommandCore(get: Self.terminal(#"{"address":"t1","state":"live","turn":3,"status":{"state":"idle"}}"#),
                            screen: "> \n")
        try await core.sendCommand("/compact", to: "t1")
        let sent = await core.sent
        #expect(sent.count == 1)
        #expect(sent.first?["text"] == .string("/compact"))
        #expect(sent.first?["force"] == nil, "never forced: the core refuses into a dialog too")
    }

    @Test func refusesWhileBlockedEvenOnASubAgent() async {
        let core = CommandCore(get: Self.terminal(#"{"address":"t1","state":"live","turn":3,"status":{"state":"working"},"records":{"a":{"state":"blocked","kind":"permission"}}}"#),
                            screen: "")
        await #expect(throws: CommandError.waiting(kind: "permission")) { try await core.sendCommand("/clear", to: "t1") }
        #expect(await core.sent.isEmpty)
    }

    @Test func refusesWhenAMenuIsOnScreen() async {
        let screen = """
        ────────────────────────────────────────
         Which database?
         ❯ 1. Postgres
           2. SQLite
        """
        let core = CommandCore(get: Self.terminal(#"{"address":"t1","state":"live","turn":3,"status":{"state":"idle"}}"#), screen: screen)
        await #expect(throws: CommandError.menuShown) { try await core.sendCommand("/clear", to: "t1") }
        #expect(await core.sent.isEmpty)
    }

    /// Menus the strict `Choices.parse` won't pin down still count: blank lines between options,
    /// no hint under it (an older one higher up), numbers skipped.
    @Test func refusesWhenALooseMenuIsOnScreen() async {
        for screen in AnswerTests.looseMenus {
            let core = CommandCore(get: Self.terminal(#"{"address":"t1","state":"live","turn":3,"status":{"state":"idle"}}"#), screen: screen)
            await #expect(throws: CommandError.menuShown) { try await core.sendCommand("/clear", to: "t1") }
            #expect(await core.sent.isEmpty)
        }
    }

    @Test func refusesAnEndedSession() async {
        let core = CommandCore(get: Self.terminal(#"{"address":"t1","state":"finished","turn":3}"#), screen: "")
        await #expect(throws: CommandError.notLive) { try await core.sendCommand("/clear", to: "t1") }
    }
}

/// The ask reply path: sent only to the agent still standing by that same ask.
@Suite struct ReplyToAskTests {
    static func core(_ json: String, screen: String = "> \n") -> CommandCore {
        CommandCore(get: SendCommandTests.terminal(json), screen: screen)
    }

    static let standing = #"{"address":"t1","state":"live","turn":3,"status":{"state":"done"},"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"claude"}}"#

    /// An idle agent is sent with `if: idle`, the core's one check as it writes; a `done` one
    /// can't be (the core takes only idle or working), so it goes without.
    @Test func anIdleAgentIsCheckedAsTheCoreWrites() async throws {
        let idle = Self.core(#"{"address":"t1","state":"live","turn":3,"status":{"state":"idle"},"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"claude"}}"#)
        try await idle.replyToAsk("staging", terminal: "t1", askedAt: 100)
        #expect(await idle.sent.first?["if"] == .string("idle"))
        let done = Self.core(Self.standing)
        try await done.replyToAsk("staging", terminal: "t1", askedAt: 100)
        #expect(await done.sent.first?["if"] == nil)
    }

    /// What the core saw as it wrote: the agent gone (status cleared, back at its shell), a new
    /// turn, or at work. The reply was typed: say where it may have gone.
    @Test func aReplyWrittenAfterTheAgentMovedOnSaysSo() async {
        let get = SendCommandTests.terminal(Self.standing)
        let cases: [(JSONValue, String?)] = [
            (.object(["status": .null, "turn": .number(3)]), nil),
            (.object(["status": .string("done"), "turn": .number(4)]), "done"),
            (.object(["status": .string("working"), "turn": .number(3)]), "working"),
        ]
        for (result, status) in cases {
            let core = CommandCore(get: get, screen: "> \n", sendResult: result)
            await #expect(throws: CommandError.landedElsewhere(status: status)) {
                try await core.replyToAsk("staging", terminal: "t1", askedAt: 100)
            }
            #expect(await core.sent.count == 1, "it was typed")
        }
    }

    /// An agent that never reports a status has none to clear: a null one as the core writes is
    /// no sign it left, so the reply that landed isn't called lost.
    @Test func anAgentWithoutAStatusIsJudgedByItsTurn() async throws {
        let silent = #"{"address":"t1","state":"live","turn":3,"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"claude"}}"#
        let core = CommandCore(get: SendCommandTests.terminal(silent), screen: "> \n",
                               sendResult: .object(["status": .null, "turn": .number(3)]))
        try await core.replyToAsk("staging", terminal: "t1", askedAt: 100)
        #expect(await core.sent.count == 1)
    }

    /// An answer without a status field says nothing about the agent leaving (only an explicit
    /// null does); and a shell in front afterwards is no alarm: the reply itself may have ended
    /// the agent ("/exit", "yes, quit") or opened an editor.
    @Test func onlyWhatTheCoreSawAsItWroteCounts() async throws {
        let shell = #"{"address":"t1","state":"live","turn":3,"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"zsh"}}"#
        let core = CommandCore(get: SendCommandTests.terminal(Self.standing), screen: "> \n",
                               sendResult: .object(["turn": .number(3)]), getAfterSend: SendCommandTests.terminal(shell))
        try await core.replyToAsk("/exit", terminal: "t1", askedAt: 100)
        #expect(await core.sent.count == 1)
    }

    /// `if: idle` refused: nothing typed. Still standing by the ask (only its word changed, idle
    /// to done): send again. Gone: said so.
    @Test func anIdleCheckThatFailsIsReadAgain() async {
        let idle = SendCommandTests.terminal(#"{"address":"t1","state":"live","turn":3,"status":{"state":"idle"},"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"claude"}}"#)
        let refusal = RPCError.server(code: 10, message: "t1 is done, not idle", kind: "status_mismatch")
        let changed = FailingSendCore(get: idle, error: refusal, getAfterFailure: SendCommandTests.terminal(Self.standing))
        await #expect(throws: CommandError.changedAsSent) { try await changed.replyToAsk("y", terminal: "t1", askedAt: 100) }
        let left = FailingSendCore(get: idle, error: refusal, getAfterFailure: SendCommandTests.terminal(
            #"{"address":"t1","state":"live","turn":3,"labels":{"fleet.ask":"3|100|decide|Where?"},"foreground":{"name":"zsh"}}"#))
        await #expect(throws: CommandError.askGone) { try await left.replyToAsk("y", terminal: "t1", askedAt: 100) }
    }

    @Test func sendsToTheAgentStillStandingByTheAsk() async throws {
        let core = Self.core(Self.standing)
        try await core.replyToAsk("staging", terminal: "t1", askedAt: 100)
        let sent = await core.sent
        #expect(sent.count == 1)
        #expect(sent.first?["text"] == .string("staging"))
        #expect(sent.first?["force"] == nil)
    }

    @Test func refusesWhenTheAskWasAnsweredOrReplaced() async {
        let moved = #"{"address":"t1","state":"live","turn":4,"status":{"state":"done"},"labels":{"fleet.ask":"3|100|decide|Where?"}}"#
        let working = #"{"address":"t1","state":"live","turn":3,"status":{"state":"working"},"labels":{"fleet.ask":"3|100|decide|Where?"}}"#
        let gone = #"{"address":"t1","state":"live","turn":3,"status":{"state":"done"}}"#
        for json in [moved, working, gone] {
            let core = Self.core(json)
            await #expect(throws: CommandError.askGone) { try await core.replyToAsk("staging", terminal: "t1", askedAt: 100) }
            #expect(await core.sent.isEmpty)
        }
        let other = Self.core(Self.standing)
        await #expect(throws: CommandError.askGone, "a newer ask on the same turn") {
            try await other.replyToAsk("staging", terminal: "t1", askedAt: 99)
        }
    }

    static func asking(foreground: String?, app: String? = nil) -> String {
        let status = app.map { #"{"state":"done","app":"\#($0)"}"# } ?? #"{"state":"done"}"#
        let fg = foreground.map { #","foreground":\#($0)"# } ?? ""
        return #"{"address":"t1","state":"live","turn":3,"status":\#(status),"labels":{"fleet.ask":"3|100|decide|Where?"}\#(fg)}"#
    }

    /// The agent left, or nothing in front is known: the reply might run as a command at a shell.
    @Test func refusesUnlessAnAgentIsInFront() async {
        let refused: [(String?, String?)] = [
            (#"{"name":"zsh","argv":["-zsh"]}"#, nil),
            (#"{"name":"-zsh"}"#, nil),
            (#"{"name":"pwsh.exe"}"#, nil),
            (#"{"name":"/bin/bash","argv":["/bin/bash"]}"#, nil),
            (#"{"name":"zsh"}"#, "claude-code"),
            (#"{"name":"vim","argv":["vim","a.txt"]}"#, nil),
            (nil, "claude-code"),
            ("null", "claude-code"),
            (#"{"pid":7}"#, "claude-code"),
        ]
        for (fg, app) in refused {
            let core = Self.core(Self.asking(foreground: fg, app: app))
            await #expect(throws: CommandError.askGone, "\(fg ?? "no foreground") / \(app ?? "no app")") {
                try await core.replyToAsk("rm -rf build", terminal: "t1", askedAt: 100)
            }
            #expect(await core.sent.isEmpty)
        }
    }

    /// The connection failing on the send itself: it may be typed, so it isn't offered again.
    /// A core refusal is nothing typed, and stays itself.
    @Test func aSendThatMayHaveLandedSaysSo() async {
        let dropped = FailingSendCore(get: SendCommandTests.terminal(Self.standing), error: RPCError.closed)
        await #expect(throws: CommandError.maybeSent) { try await dropped.replyToAsk("y", terminal: "t1", askedAt: 100) }
        let refused = FailingSendCore(get: SendCommandTests.terminal(Self.standing),
                                      error: RPCError.server(code: 1, message: "blocked"))
        await #expect(throws: RPCError.server(code: 1, message: "blocked")) {
            try await refused.replyToAsk("y", terminal: "t1", askedAt: 100)
        }
    }

    /// A line break would send the first line early and the rest as another message.
    @Test func aReplyIsOneLine() async {
        for text in ["staging\nand skip the migration", "a\rb", "a\tb"] {
            let core = Self.core(Self.standing)
            await #expect(throws: CommandError.oneLine) { try await core.replyToAsk(text, terminal: "t1", askedAt: 100) }
            #expect(await core.sent.isEmpty)
        }
    }

    @Test func sendsToAnyAgentInFront() async throws {
        let sent: [(String, String?)] = [
            (#"{"name":"codex","argv":["codex"]}"#, nil),
            (#"{"name":"node","argv":["node","/opt/pi/cli.js"]}"#, "pi"),
            (#"{"name":"claude"}"#, nil),
        ]
        for (fg, app) in sent {
            let core = Self.core(Self.asking(foreground: fg, app: app))
            try await core.replyToAsk("staging", terminal: "t1", askedAt: 100)
            #expect(await core.sent.count == 1, "\(fg)")
        }
    }

    @Test func refusesADialogAMenuOrAnEndedSession() async {
        let blocked = Self.core(#"{"address":"t1","state":"live","turn":3,"status":{"state":"done"},"records":{"a":{"state":"blocked","kind":"permission"}},"labels":{"fleet.ask":"3|100|decide|Where?"}}"#)
        await #expect(throws: CommandError.waiting(kind: "permission")) { try await blocked.replyToAsk("y", terminal: "t1", askedAt: 100) }
        let menu = Self.core(Self.standing, screen: AnswerTests.looseMenus[0])
        await #expect(throws: CommandError.menuShown) { try await menu.replyToAsk("y", terminal: "t1", askedAt: 100) }
        let ended = Self.core(#"{"address":"t1","state":"finished","turn":3,"labels":{"fleet.ask":"3|100|decide|Where?"}}"#)
        await #expect(throws: CommandError.notLive) { try await ended.replyToAsk("y", terminal: "t1", askedAt: 100) }
        #expect(await blocked.sent.isEmpty)
        #expect(await menu.sent.isEmpty)
        #expect(await ended.sent.isEmpty)
    }
}

/// Answers `terminal.get` and `terminal.read`; `terminal.send` fails with `error`.
actor FailingSendCore: CoreCalling {
    let get: JSONValue
    let error: Error
    /// What `terminal.get` shows once the send failed; `get` when nil.
    let getAfterFailure: JSONValue?
    private var failed = false

    init(get: JSONValue, error: Error, getAfterFailure: JSONValue? = nil) {
        self.get = get
        self.error = error
        self.getAfterFailure = getAfterFailure
    }

    func call(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "terminal.get": return failed ? getAfterFailure ?? get : get
        case "terminal.read": return .object(["text": .string("> \n")])
        default:
            failed = true
            throw error
        }
    }

    func claim(_ asked: Asked) -> Bool { true }
    func release(_ asked: Asked) {}
}

/// Answers `terminal.get` and `terminal.read`, and records `terminal.send`.
actor CommandCore: CoreCalling {
    let get: JSONValue
    let screen: String
    /// What `terminal.send` answers; by default what the core saw as it wrote, as it does: the
    /// status word and turn `get` shows.
    let sendResult: JSONValue?
    /// What `terminal.get` shows once something was sent; `get` when nil.
    let getAfterSend: JSONValue?
    private(set) var sent: [JSONValue] = []

    init(get: JSONValue, screen: String, sendResult: JSONValue? = nil, getAfterSend: JSONValue? = nil) {
        self.get = get
        self.screen = screen
        self.sendResult = sendResult
        self.getAfterSend = getAfterSend
    }

    func call(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "terminal.get": return sent.isEmpty ? get : getAfterSend ?? get
        case "terminal.read": return .object(["text": .string(screen)])
        case "terminal.send":
            sent.append(.object(params))
            return sendResult ?? .object(["status": get["status"]?["state"] ?? .null, "turn": get["turn"] ?? .number(0)])
        default: throw RPCError.server(code: -1, message: "unexpected \(method)")
        }
    }

    func claim(_ asked: Asked) -> Bool { true }
    func release(_ asked: Asked) {}
}
