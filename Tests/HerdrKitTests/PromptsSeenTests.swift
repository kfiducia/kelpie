import Testing
@testable import HerdrKit

@Suite struct PromptsSeenTests {
    func item(turn: UInt64 = 3, statusMs: UInt64? = 100, kind: String? = "question", msg: String? = "Which one?",
              records: [String: AgentStatus] = [:], labels: [String: String] = [:]) -> AttentionItem {
        let status = AgentStatus(state: "blocked", kind: kind, msg: msg)
        var board = AttentionBoard()
        board.upsert(Terminal(address: "t1", status: records.isEmpty ? status : AgentStatus(state: "working"),
                              turn: turn, statusMs: statusMs, records: records, labels: labels))
        return board.item(for: board.terminals["t1"]!)
    }

    func key(_ item: AttentionItem) -> String { PromptsSeen.key(agent: "studio/t1", item: item) }

    func waiting(_ key: String, _ agent: String = "studio/t1", waiting: Bool = true, answered: Bool = false) -> PromptsSeen.Waiting {
        .init(key: key, agent: agent, waiting: waiting, answered: answered)
    }

    @Test func aRepublishedStatusIsTheSamePrompt() {
        // The bug: the key held `status_ms`, so the same old ask came back after every republish.
        #expect(key(item(statusMs: 100)) == key(item(statusMs: 9_999)))
        #expect(key(item(statusMs: 100)) == key(item(statusMs: nil)))
    }

    @Test func aNewTurnRecordOrDialogIsANewPrompt() {
        let base = key(item())
        #expect(key(item(turn: 4)) != base)
        #expect(key(item(kind: "permission")) != base)
        #expect(key(item(msg: "Something else?")) != base)
        let sub = item(records: ["agent-2": AgentStatus(state: "blocked", kind: "question", msg: "Which one?")])
        #expect(sub.blocked?.record == "agent-2")
        #expect(key(sub) != base)
        #expect(PromptsSeen.key(agent: "m2air/t1", item: item()) != base, "another agent")
    }

    @Test func aWaitingRowWithNoBlockedRecordKeysOnItsTurn() {
        // A standing herdr-ask has no blocked record: the agent and turn name it.
        var plain = item()
        plain.blocked = nil
        #expect(key(plain) == "studio/t1\u{1F}3|ask")
        var later = plain
        later.terminal.statusMs = 5_000
        later.terminal.status = AgentStatus(state: "done", msg: "republished")
        #expect(key(later) == key(plain))
        later.terminal.turn = 4
        #expect(key(later) != key(plain))
    }

    @Test func theMessageIsKeptShortAndStable() {
        let long = String(repeating: "Approve this command? ", count: 200)
        let k = key(item(msg: long))
        #expect(k.count < 80)
        #expect(k == key(item(msg: long)))
        #expect(PromptsSeen.fingerprint("") == "cbf29ce484222325", "FNV-1a's empty-input value")
    }

    let now: UInt64 = 1_797_000_000_000
    let day: UInt64 = 24 * 60 * 60 * 1000

    func copy(_ agent: String = "studio/t1", waiting: String? = nil, current: Bool = true) -> PromptsSeen.Copy {
        .init(agent: agent, waiting: waiting, current: current)
    }

    @Test func aPromptAlreadyWaitingWhenTheListLoadedNeverBanners() {
        var seen = PromptsSeen()
        seen.insert(["a"], at: now) // the first list's prompts, whenever it arrives
        #expect(seen.banner([waiting("a")], open: "studio/t9", showing: nil) == nil)
    }

    @Test func aNewPromptBannersOnceAndThenStaysPutUntilPutAside() {
        var seen = PromptsSeen()
        let prompts = [waiting("a")]
        let first = seen.banner(prompts, open: "studio/t9", showing: nil)
        #expect(first == .init(key: "a", isNew: true, more: 0))
        seen.insert(["a"], at: now)
        // Still on this banner: shown, no second announcement.
        #expect(seen.banner(prompts, open: "studio/t9", showing: "a") == .init(key: "a", isNew: false, more: 0))
        // Put aside, or another terminal's banner: not again.
        #expect(seen.banner(prompts, open: "studio/t9", showing: nil) == nil)
        #expect(seen.banner(prompts, open: "studio/t8", showing: nil) == nil)
    }

    @Test func theOpenAgentAndPromptsNotWaitingNeverBanner() {
        let seen = PromptsSeen()
        #expect(seen.banner([waiting("a", "studio/t1")], open: "studio/t1", showing: nil) == nil)
        #expect(seen.banner([waiting("a", waiting: false)], open: "studio/t9", showing: nil) == nil)
        // The one showing stops waiting (answered, offline): the banner goes.
        #expect(seen.banner([waiting("a", waiting: false)], open: "studio/t9", showing: "a") == nil)
    }

    @Test func theNextUnseenOneFollowsAndMoreCountsOnlyUnseen() {
        var seen = PromptsSeen(["b"], at: now)
        let prompts = [waiting("a", "x/t1"), waiting("b", "x/t2"), waiting("c", "x/t3")]
        #expect(seen.banner(prompts, open: "x/t9", showing: nil) == .init(key: "a", isNew: true, more: 1))
        seen.insert(["a"], at: now)
        #expect(seen.banner(prompts, open: "x/t9", showing: "a") == .init(key: "a", isNew: false, more: 1))
        // "a" put aside or answered: "c" is new.
        #expect(seen.banner(prompts, open: "x/t9", showing: nil) == .init(key: "c", isNew: true, more: 0))
        #expect(seen.banner(Array(prompts.dropFirst()), open: "x/t9", showing: "a") == .init(key: "c", isNew: true, more: 0))
    }

    @Test func insertSaysWhenItChangedAndKeepsTheFirstTime() {
        var seen = PromptsSeen(["a"], at: now)
        #expect(seen.insert(["a"], at: now + day) == false)
        #expect(seen.times["a"] == now)
        #expect(seen.insert(["c"], at: now) == true)
    }

    @Test func theSameDialogAskedAgainInTheSameTurnBannersAgain() {
        // A Bash permission answered on the Mac, then the same permission for the next command:
        // one key for both. It must leave the set while nothing waits, or the second never shows.
        let k = key(item(kind: "permission", msg: "Run this command?"))
        var seen = PromptsSeen([k], at: now)
        #expect(seen.banner([waiting(k)], open: "studio/t9", showing: nil) == nil)
        // Answered: the agent is working again, its machine's list live, nothing waiting.
        #expect(seen.prune([copy()], liveCores: ["studio"], nowMs: now) == true)
        #expect(!seen.contains(k))
        // Asked again: news.
        #expect(seen.banner([waiting(k)], open: "studio/t9", showing: nil)?.isNew == true)
    }

    @Test func aPromptStaysSeenWhileACurrentListHasItWaiting() {
        let k = key(item())
        var seen = PromptsSeen([k], at: now)
        #expect(seen.prune([copy(waiting: k)], liveCores: ["studio"], nowMs: now + 60_000) == false, "fresh: nothing to write")
        #expect(seen.keys == [k])
    }

    @Test func aPromptWaitingForDaysSurvivesItsMachineBlipping() {
        // Waiting 8 days and still shown waiting: its age counts from the last time a current
        // list showed it, so a blip of its machine doesn't drop it and announce it again.
        let k = key(item())
        var seen = PromptsSeen([k], at: now)
        #expect(seen.prune([copy(waiting: k)], liveCores: ["studio"], nowMs: now + 8 * day) == true, "time moved up")
        #expect(seen.times[k] == now + 8 * day)
        // studio drops: nothing current can judge it, and it isn't a week since it was seen waiting.
        #expect(seen.prune([copy(waiting: k, current: false)], liveCores: [], nowMs: now + 8 * day + 60_000) == false)
        #expect(seen.contains(k))
    }

    @Test func anOfflineMachinesFrozenCopyDoesntKeepAPromptSeen() {
        // Mac A relays core B's agent, then goes offline while its last list shows it waiting.
        // On B the permission is answered: A's frozen copy mustn't keep the key seen, or the
        // same permission asked again never banners.
        let k = key(item(kind: "permission", msg: "Run this command?"))
        var seen = PromptsSeen([k], at: now)
        #expect(seen.prune([copy(waiting: k, current: false), copy()], liveCores: ["studio"], nowMs: now) == true)
        #expect(seen.banner([waiting(k)], open: "studio/t9", showing: nil)?.isNew == true)
    }

    @Test func aPromptIsJudgedByItsOwnMachinesList() {
        // studio's list is live and loaded: a studio agent no longer waiting (or gone) goes,
        // even while another machine (m2air) is asleep. m2air's own prompt can't be judged yet.
        let gone = key(item())
        let asleep = PromptsSeen.key(agent: "m2air/t4", item: item())
        var seen = PromptsSeen([gone, asleep], at: now)
        let frozen = copy("m2air/t4", waiting: nil, current: false)
        #expect(seen.prune([frozen], liveCores: ["studio"], nowMs: now) == true)
        #expect(seen.keys == [asleep])
    }

    @Test func aCurrentRelayedCopyCoversItsMachine() {
        // m2air isn't connected directly, but studio relays it with the line up.
        let k = PromptsSeen.key(agent: "m2air/t4", item: item())
        var seen = PromptsSeen([k], at: now)
        #expect(seen.prune([copy("m2air/t2")], liveCores: ["studio"], nowMs: now) == true)
    }

    @Test func aPromptNoCurrentListCanJudgeGoesAfterAWeek() {
        // Its machine asleep (or removed) for good: kept, but not forever.
        let k = PromptsSeen.key(agent: "m2air/t4", item: item())
        var seen = PromptsSeen([k], at: now)
        #expect(seen.prune([], liveCores: ["studio"], nowMs: now + 6 * day) == false)
        #expect(seen.prune([], liveCores: ["studio"], nowMs: now + 7 * day) == true)
        #expect(seen.keys.isEmpty)
        // A clock that went back doesn't drop anything.
        var back = PromptsSeen([k], at: now)
        #expect(back.prune([], liveCores: [], nowMs: now - day) == false)
    }

    @Test func aShownCardOffOfferForAMomentIsHeldAndComesBackWithoutANewAnnouncement() {
        // A link blip, a lock (the list reloads), the Mac in focus: the card hides, then returns.
        let seen = PromptsSeen(["a"], at: now)
        let held = seen.banner([waiting("a", waiting: false)], open: "studio/t9", showing: "a")
        #expect(held == .init(key: "a", isNew: false, more: 0, hidden: true))
        // Not even on the list for now (its machine's list reloading): still held.
        #expect(seen.banner([], open: "studio/t9", showing: "a")?.hidden == true)
        #expect(seen.banner([waiting("a")], open: "studio/t9", showing: "a") == .init(key: "a", isNew: false, more: 0))
    }

    @Test func aShownCardEndsWhenAnsweredOpenedOrNoLongerWaiting() {
        let seen = PromptsSeen(["a"], at: now)
        #expect(seen.banner([waiting("a", answered: true)], open: "studio/t9", showing: "a") == nil, "answered here")
        #expect(seen.banner([waiting("a")], open: "studio/t1", showing: "a") == nil, "its agent opened")
        // Pruned from the seen set: it stopped waiting.
        #expect(PromptsSeen().banner([waiting("a", waiting: false)], open: "studio/t9", showing: "a") == nil)
    }

    @Test func aCardOnShowDroppedByALaggingListKeepsTheCard() {
        // "a" is on show but a list a moment behind dropped it from the seen set; it's still
        // waiting, and "b" is new. The card stays "a", not announced again, and "b" waits.
        let seen = PromptsSeen()
        let prompts = [waiting("b", "x/t2"), waiting("a", "x/t1")]
        #expect(seen.banner(prompts, open: "x/t9", showing: "a") == .init(key: "a", isNew: false, more: 1))
        // No longer waiting (or answered): it ends, and "b" is news.
        #expect(seen.banner([waiting("b", "x/t2"), waiting("a", "x/t1", answered: true)], open: "x/t9", showing: "a")
                == .init(key: "b", isNew: true, more: 0))
    }

    @Test func aNewPromptTakesTheCardFromAHiddenOne() {
        let seen = PromptsSeen(["a"], at: now)
        let prompts = [waiting("a", "x/t1", waiting: false), waiting("b", "x/t2")]
        #expect(seen.banner(prompts, open: "x/t9", showing: "a") == .init(key: "b", isNew: true, more: 0))
    }

    @Test func aDirectlyConnectedMachineIsJudgedByItsOwnListNotARelay() {
        // studio is connected directly and still shows the prompt waiting; m2air relays a copy
        // a moment behind (already not waiting). The direct list decides: still seen.
        let k = key(item())
        var seen = PromptsSeen([k], at: now)
        let direct = copy(waiting: k)
        let relay = PromptsSeen.Copy(agent: "studio/t1", waiting: nil, current: true, direct: false)
        #expect(seen.prune([direct, relay], liveCores: ["studio"], nowMs: now) == false)
        #expect(seen.contains(k))
        // The other way round: answered on studio, a lagging relay still says waiting. Gone.
        let lagging = PromptsSeen.Copy(agent: "studio/t1", waiting: k, current: true, direct: false)
        #expect(seen.prune([copy(), lagging], liveCores: ["studio"], nowMs: now) == true)
        // studio not connected directly: the relay speaks for it.
        var relayed = PromptsSeen([k], at: now)
        #expect(relayed.prune([lagging], liveCores: ["m2air"], nowMs: now) == false)
        #expect(relayed.prune([relay], liveCores: ["m2air"], nowMs: now) == true)
    }

    @Test func aMachineReachedDirectlyThisVisitIsntJudgedByARelayWhileItsLinkIsDown() {
        // studio was listed directly this visit; its link drops for a moment. m2air's relayed
        // copy (maybe behind) says the prompt isn't waiting: studio's prompts are kept anyway.
        let k = key(item())
        var seen = PromptsSeen([k], at: now)
        let frozen = copy(waiting: k, current: false)
        let relay = PromptsSeen.Copy(agent: "studio/t1", waiting: nil, current: true, direct: false)
        #expect(seen.prune([frozen, relay], liveCores: ["m2air"], reachedDirectly: ["studio", "m2air"], nowMs: now) == false)
        #expect(seen.contains(k))
        // Never reached directly this visit: the relay speaks for it.
        #expect(seen.prune([frozen, relay], liveCores: ["m2air"], reachedDirectly: ["m2air"], nowMs: now) == true)
    }

    @Test func theBannerOffersOnlyLiveListsLoadedThisVisit() {
        func offers(live: Bool = true, loaded: Bool = true, offline: Bool = false, answered: Bool = false, focused: Bool = false) -> Bool {
            PromptsSeen.offers(live: live, loadedThisVisit: loaded, offline: offline, answered: answered, focusedOnMac: focused)
        }
        #expect(offers())
        // Back from the background: last visit's snapshot, link not live yet or list not reloaded.
        #expect(!offers(live: false))
        #expect(!offers(loaded: false))
        #expect(!offers(offline: true))
        #expect(!offers(answered: true))
        #expect(!offers(focused: true))
    }

    @Test func theCoreIsTheAgentsMachine() {
        #expect(PromptsSeen.core(of: "studio/t1") == "studio")
        #expect(PromptsSeen.core(of: "a/b/t3") == "a/b")
        #expect(PromptsSeen.core(of: "studio.lan|t3") == "studio.lan|t3")
    }

    @Test func theAgentIsTheKeysFirstPartEvenWithABarInIt() {
        #expect(PromptsSeen.agent(of: key(item())) == "studio/t1")
        // A row with no list agent goes by `host|t1`.
        #expect(PromptsSeen.agent(of: PromptsSeen.key(agent: "studio.lan|t3", item: item())) == "studio.lan|t3")
    }
}
