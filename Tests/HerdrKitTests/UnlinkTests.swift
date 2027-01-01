import Foundation
import Testing
@testable import HerdrKit

@Suite struct UnlinkTests {
    @Test func entriesFromMachineList() throws {
        let json = """
        {"machines":[
          {"name":"studio","target":"studio.local","host":"studio","id":"a","version":"1","session":null,"state":"connected"},
          {"name":"mini2","target":"mini.local","host":"mini","id":"b","version":"1","session":null,"state":"unreachable","shadows_network":"mini"},
          {"name":"air","target":"net:abc","host":"air","id":"c","version":"1","session":null,"state":"connected","network":true},
          {"target":"x","host":"nameless"}
        ]}
        """
        let list = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(Unlink.entries(machineList: list) == [
            .init(name: "studio", host: "studio", id: "a", target: "studio.local"),
            .init(name: "mini2", host: "mini", id: "b", target: "mini.local", shadowsNetwork: true),
            .init(name: "air", host: "air", id: "c", target: "net:abc", network: true),
        ])
        #expect(Unlink.entries(machineList: nil).isEmpty)
    }

    @Test func matchesByIdWhenKnown() {
        let list: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "other"), .init(name: "m2", host: "mini", id: "mine")]
        #expect(Unlink.candidates(list, .init(core: "mini", id: "mine")).map(\.name) == ["m2"])
        #expect(Unlink.candidates(list, .init(core: "mini", id: "gone")).isEmpty)
    }

    @Test func hostnameCollisionIsAmbiguousWithoutId() {
        // Two different Macs both calling themselves "mini": never pick one.
        let list: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "1"), .init(name: "mini-2", host: "mini", id: "2")]
        #expect(Unlink.finding(list, .init(core: "mini")) == .several)
        #expect(Unlink.finding(list, .init(core: "mini", id: "2")) == .one("mini-2"))
    }

    @Test func hubNameCountsOnlyWhenHostIsUnknown() {
        let who = Unlink.Identity(core: "mini", address: "mini.local")
        // The hub calls some other Mac "mini": its host says it isn't.
        let other: [Unlink.Entry] = [.init(name: "mini", host: "studio", target: "mini.local")]
        #expect(Unlink.finding(other, who) == .none)
        let hostless: [Unlink.Entry] = [.init(name: "mini", host: "", target: "kyle@mini.local")]
        #expect(Unlink.finding(hostless, who) == .one("mini"))
        let renamed: [Unlink.Entry] = [.init(name: "mac-mini", host: "mini", target: "mini.local:22")]
        #expect(Unlink.finding(renamed, who) == .one("mac-mini"))
    }

    @Test func withoutIdANameMatchNeedsTheAddressToAgree() {
        // A hub that never added the removed Mac, but has another Mac called mini: never acted on.
        let elsewhere: [Unlink.Entry] = [.init(name: "mini", host: "mini", target: "kyle@10.0.0.9")]
        #expect(Unlink.finding(elsewhere, .init(core: "mini", address: "mini.local")) == .unsure)
        #expect(Unlink.finding(elsewhere, .init(core: "mini")) == .unsure)
        #expect(Unlink.decide(elsewhere, .init(core: "mini"), takesSSHOnly: true) == .skip(.unsure))
        // The id settles it either way.
        let withID: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "x", target: "kyle@10.0.0.9")]
        #expect(Unlink.finding(withID, .init(core: "mini", id: "x", address: "mini.local")) == .one("mini"))
        // The id check holds even against a matching address.
        #expect(Unlink.finding(withID, .init(core: "mini", id: "y", address: "10.0.0.9")) == .none)
    }

    @Test func hostPartNormalizes() {
        #expect(Unlink.hostPart("kyle@Mini.Local.:2222") == "mini.local")
        #expect(Unlink.hostPart("[fe80::1]:22") == "fe80::1")
        #expect(Unlink.hostPart("fe80::1") == "fe80::1")
        #expect(Unlink.hostPart("net:abc") == "net")
    }

    @Test func recordPlanDeletesAtConfirmedOrUnambiguous() {
        let who = Unlink.Identity(core: "mini", address: "mini.local")
        // Confirmed by address (the hub named it mac-mini).
        let list: [Unlink.Entry] = [.init(name: "mac-mini", host: "mini", target: "mini.local"), .init(name: "x", host: "studio")]
        #expect(Unlink.recordPlan(list, who) == .init(names: ["mac-mini"], unsure: false))
        // No id to compare, one entry named for it: unambiguous, deleted there (it's our own record).
        let one: [Unlink.Entry] = [.init(name: "mini", host: "mini", target: "10.0.0.9")]
        #expect(Unlink.recordPlan(one, who) == .init(names: ["mini"], unsure: false))
        let byHost: [Unlink.Entry] = [.init(name: "box", host: "mini", target: "10.0.0.9")]
        #expect(Unlink.recordPlan(byHost, who) == .init(names: ["box"], unsure: false))
        // Two such entries: ambiguous, nothing deleted, reported.
        let two: [Unlink.Entry] = [.init(name: "mini", host: "mini", target: "10.0.0.9"), .init(name: "box", host: "mini", target: "10.0.0.8")]
        #expect(Unlink.recordPlan(two, who) == .init(names: [], unsure: true))
        // A known, different id rules an entry out.
        let withIDs: [Unlink.Entry] = [.init(name: "mac-mini", host: "mini", id: "other")]
        #expect(Unlink.recordPlan(withIDs, .init(core: "mini", id: "nope", address: "mini.local")) == .init(names: [], unsure: false))
        // Removed before this build: exactly the old rule (hub name == core name, not host).
        let legacy = Unlink.Identity(core: "mini")
        #expect(Unlink.recordPlan([.init(name: "mini", host: "zzz"), .init(name: "box", host: "mini")], legacy) == .init(names: ["mini"], unsure: false))
    }

    @Test func entryWithoutIdFallsBackToNameAndAddress() {
        // An older hub (or one that hasn't learned the id) lists no id: the phone's known id can't
        // rule it out, so the name + address rule applies.
        let who = Unlink.Identity(core: "mini", id: "mine", address: "mini.local")
        let noID: [Unlink.Entry] = [.init(name: "mac-mini", host: "mini", target: "kyle@mini.local")]
        #expect(Unlink.finding(noID, who) == .one("mac-mini"))
        #expect(Unlink.decide(noID, who, takesSSHOnly: true) == .remove("mac-mini")) // never alreadyGone ("Unlink now anyway")
        let elsewhere: [Unlink.Entry] = [.init(name: "mini", host: "mini", target: "10.0.0.9")]
        #expect(Unlink.finding(elsewhere, who) == .unsure)
        // Record cleanup through such a hub finds it, confirmed.
        #expect(Unlink.recordPlan(noID, who) == .init(names: ["mac-mini"], unsure: false))
        // A non-empty id that differs is never it, even at the same address.
        let differs: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "theirs", target: "mini.local")]
        #expect(Unlink.finding(differs, who) == .none)
        #expect(Unlink.recordPlan(differs, who) == .init(names: [], unsure: false))
    }

    @Test func recordDeletedRule() {
        #expect(Unlink.recordDeleted([("mini", true), ("mini-b", false)]) == (true, []))
        #expect(Unlink.recordDeleted([("mini", false)]) == (false, ["mini"]))
        #expect(Unlink.recordDeleted([]) == (false, []))
    }

    @Test func inboundOnlyNetworkMemberWithUnknownIdIsNetwork() {
        // herdr-core lists an inbound-only member as id "net:<key>", no host.
        let hub: [Unlink.Entry] = [.init(name: "mini", host: "", id: "net:abcd", target: "net:abcd", network: true),
                                   .init(name: "mini-ssh", host: "mini", target: "mini.local")]
        let who = Unlink.Identity(core: "mini", id: "mine", address: "mini.local")
        #expect(Unlink.finding(hub, who) == .network)
        #expect(Unlink.decide(hub, who, takesSSHOnly: true) == .skip(.network))
        #expect(Unlink.line("mini", on: "studio", .network).contains("still reachable on studio as a Herdr network member"))
        // A member whose real core id is another Mac's isn't it.
        let other: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "theirs", network: true)]
        #expect(Unlink.finding(other, who) == .none)
    }

    @Test func registrationSkipsRemovedMacsButNotLookAlikes() {
        let removed = [Unlink.Identity(core: "mini", id: "mine", address: "mini.local")]
        let hub: [Unlink.Entry] = [
            .init(name: "mac-mini", host: "mini", id: "mine", target: "mini.local"),   // the removed Mac, renamed: skipped
            .init(name: "mini-old", host: "mini", target: "kyle@mini.local"),           // no id, confirmed by address: skipped
            .init(name: "mini2", host: "mini", id: "theirs", target: "mini.local"),    // a different Mac (different id): registered
            .init(name: "studio", host: "studio", id: "s", target: "studio.local"),
            .init(name: "mini", host: "", id: "net:k", network: true),                // network member under its name: skipped
        ]
        #expect(Unlink.registerable(hub, removed: removed) == ["mini2", "studio"])
        #expect(Unlink.maybeSkipped(hub, removed: removed).isEmpty)
        // A registration pass never writes where cleanup deletes.
        let plan = Unlink.recordPlan(hub, removed[0])
        #expect(!plan.names.isEmpty && Set(plan.names).isDisjoint(with: Unlink.registerable(hub, removed: removed)))
        // Unconfirmed look-alikes (different address, no id) are still registered on when cleanup
        // leaves them alone (two of them: ambiguous).
        let lookAlikes: [Unlink.Entry] = [.init(name: "box1", host: "mini", target: "10.0.0.9"), .init(name: "box2", host: "mini", target: "10.0.0.8")]
        #expect(Unlink.registerable(lookAlikes, removed: removed) == ["box1", "box2"])
        // One unconfirmed match is where cleanup deletes: skipped, and said so (never silently).
        let single: [Unlink.Entry] = [.init(name: "box", host: "mini", target: "10.0.0.9")]
        #expect(Unlink.registerable(single, removed: removed).isEmpty)
        #expect(Unlink.maybeSkipped(single, removed: removed).map(\.name) == ["box"])
        #expect(Unlink.registrationSkip(single[0], in: single, removed: removed) == .maybeRemoved(core: "mini"))
        // The old rule: the hub's name equal to a removed core is skipped when no id rules it out.
        #expect(Unlink.registerable([.init(name: "mini", host: "x")], removed: removed).isEmpty)
        #expect(Unlink.registerable(hub, removed: []).count == hub.count)
    }

    @Test func inboundOnlyNetMembersCountAsNetworkMembers() {
        // An older core whose only network entry is an inbound-only member (`net:<key>`) still
        // needs the ssh_only check before machine.rm.
        let hub: [Unlink.Entry] = [.init(name: "mini", host: "mini", id: "mine", target: "mini.local"),
                                   .init(name: "phone-x", host: "", id: "net:abcd")]
        #expect(Unlink.hasNetworkMembers(hub))
        #expect(!Unlink.hasNetworkMembers([hub[0]]))
        let who = Unlink.Identity(core: "mini", id: "mine")
        #expect(Unlink.decide(hub, who, takesSSHOnly: false) == .skip(.tooOld))
        #expect(Unlink.decide(hub, who, takesSSHOnly: true) == .remove("mini"))
    }

    @Test func registrationBlocksARemovedMacByIdAndByNameOnlyWithoutOne() {
        let removed = [Unlink.Identity(core: "mini", id: "mine", address: "mini.local")]
        // Another Mac named mini (its own id): registered on as usual.
        #expect(Unlink.registerable([.init(name: "mini", host: "mini", id: "theirs", target: "10.0.0.9")], removed: removed) == ["mini"])
        // No id there to compare: the name rule from before ids blocks it.
        #expect(Unlink.registerable([.init(name: "mini", host: "x")], removed: removed).isEmpty)
        // The removed Mac itself, under any name.
        #expect(Unlink.registerable([.init(name: "mini", host: "mini", id: "mine")], removed: removed).isEmpty)
        #expect(Unlink.registerable([.init(name: "renamed", host: "renamed", id: "mine")], removed: removed).isEmpty)
        // Removed with no id known: the name blocks whatever the id there.
        let byName = [Unlink.Identity(core: "mini", address: "mini.local")]
        #expect(Unlink.registerable([.init(name: "mini", host: "mini", id: "theirs", target: "10.0.0.9")], removed: byName).isEmpty)
    }

    @Test func aShadowingMatchCountsLikeAnyOther() {
        let who = Unlink.Identity(core: "mini", address: "mini.local")
        // One plain match next to a shadowing one: ambiguous, nothing deleted.
        let both: [Unlink.Entry] = [.init(name: "box", host: "mini", target: "10.0.0.9"),
                                    .init(name: "box-net", host: "mini", target: "10.0.0.8", shadowsNetwork: true)]
        #expect(Unlink.recordPlan(both, who) == .init(names: [], unsure: true))
        // Two shadowing ones: ambiguous too.
        let twoShadow: [Unlink.Entry] = [.init(name: "a", host: "mini", shadowsNetwork: true), .init(name: "b", host: "mini", shadowsNetwork: true)]
        #expect(Unlink.recordPlan(twoShadow, who) == .init(names: [], unsure: true))
    }

    @Test func cleanupGoesThroughAShadowingSSHEntry() {
        // An id-less SSH entry that shadows a network member is still an SSH entry: cleanup deletes
        // through it; unlinking still treats the hub as a network case.
        let who = Unlink.Identity(core: "mini", address: "mini.local")
        let hub: [Unlink.Entry] = [.init(name: "box", host: "mini", target: "10.0.0.9", shadowsNetwork: true)]
        #expect(Unlink.recordPlan(hub, who) == .init(names: ["box"], unsure: false))
        #expect(Unlink.finding(hub, who) == .network)
        // A network member or a net: id is never deleted through by the loose rule.
        #expect(Unlink.recordPlan([.init(name: "mini", host: "", id: "net:k")], who) == .init(names: [], unsure: false))
        #expect(Unlink.recordPlan([.init(name: "mini", host: "mini", network: true)], who) == .init(names: [], unsure: false))
    }

    @Test func cancelWhileInFlight() {
        #expect(Unlink.cancelLine("mini", on: "studio", inFlight: true)
            == "Cancel came after unlinking mini on studio was sent; waiting for its answer.")
        #expect(Unlink.cancelLine("mini", on: "studio", inFlight: false) == Unlink.line("mini", on: "studio", .cancelled))
        #expect(Unlink.reportAfterCancel(sent: true))
        #expect(!Unlink.reportAfterCancel(sent: false))
    }

    @Test func discoverFailures() {
        #expect(Unlink.discoverFailure(RPCError.server(code: -32601, message: "method not found")) == .olderCore)
        #expect(Unlink.discoverFailure(RPCError.server(code: -32000, message: "no", kind: "denied")) == .refused)
        #expect(Unlink.discoverFailure(RPCError.server(code: -32000, message: "busy", kind: "unavailable")) == .retry)
        #expect(Unlink.discoverFailure(RPCError.timeout) == .retry)
    }

    @Test func sameMacOnReconnect() {
        let removed = Unlink.Identity(core: "mini", id: "mine")
        #expect(Unlink.sameMac(removed: removed, connectingID: "mine"))
        #expect(!Unlink.sameMac(removed: removed, connectingID: "theirs"))
        // Nothing to compare (removed before this build, or no id said): as before, it's that Mac.
        #expect(Unlink.sameMac(removed: .init(core: "mini"), connectingID: "theirs"))
        #expect(Unlink.sameMac(removed: nil, connectingID: "x"))
        #expect(Unlink.sameMac(removed: removed, connectingID: nil))
    }

    let lists: [String: [Unlink.Entry]] = [
        "studio.local": [.init(name: "mini", host: "mini", target: "mini.local"), .init(name: "sixteen", host: "sixteen")],
        "sixteen.local": [.init(name: "mac-mini", host: "mini", target: "kyle@mini.local")],
        "air.local": [.init(name: "mini", host: "mini", target: "mini.local")],
        "seven.local": [.init(name: "mini", host: "mini", target: "192.168.1.40")],
        "fourteen.local": [.init(name: "mini", host: "mini", shadowsNetwork: true)],
        "eleven.local": [.init(name: "mini", host: "mini", id: "1"), .init(name: "mini2", host: "mini", id: "2")],
    ]
    let labels = ["studio.local": "studio", "sixteen.local": "sixteen", "air.local": "air", "fourteen.local": "fourteen",
                  "eleven.local": "eleven", "nine.local": "nine", "seven.local": "seven"]
    let mini = Unlink.Identity(core: "mini", address: "mini.local")

    @Test func offerSortsEveryRemainingMac() throws {
        let remaining = ["studio.local", "sixteen.local", "air.local", "fourteen.local", "eleven.local", "nine.local", "seven.local"]
        let offer = try #require(Unlink.offer(mini, remaining: remaining, lists: lists, labels: labels,
                                              connected: ["studio.local", "sixteen.local", "fourteen.local", "eleven.local", "seven.local"]))
        #expect(offer.targets == [.init(via: "studio.local", label: "studio"), .init(via: "sixteen.local", label: "sixteen")])
        #expect(offer.away == ["air"])
        #expect(offer.network == ["fourteen"])
        #expect(offer.ambiguous == ["eleven"])
        #expect(offer.unsure == ["seven"])
        #expect(offer.unchecked == ["nine"])
    }

    @Test func noOfferForUnknownCore() {
        #expect(Unlink.offer(nil, remaining: ["studio.local"], lists: lists, labels: labels, connected: ["studio.local"]) == nil)
        #expect(Unlink.offer(.init(core: ""), remaining: ["studio.local"], lists: lists, labels: labels, connected: ["studio.local"]) == nil)
    }

    @Test func noOfferWhenNoConnectedMacCanUnlinkIt() {
        #expect(Unlink.offer(.init(core: "mini"), remaining: ["air.local", "fourteen.local", "eleven.local"], lists: lists,
                             labels: labels, connected: ["fourteen.local", "eleven.local"]) == nil)
        #expect(Unlink.offer(.init(core: "ghost"), remaining: ["studio.local"], lists: lists, labels: labels, connected: ["studio.local"]) == nil)
        #expect(Unlink.offer(.init(core: "mini"), remaining: ["studio.local"], lists: [:], labels: labels, connected: ["studio.local"]) == nil)
    }

    @Test func sameMacUnderAnotherAddressIsNotATarget() {
        let lists: [String: [Unlink.Entry]] = ["10.0.0.5": [.init(name: "mini", host: "mini", target: "mini.local")]]
        #expect(Unlink.offer(mini, remaining: ["10.0.0.5"], lists: lists, labels: ["10.0.0.5": "mini"],
                             connected: ["10.0.0.5"]) == nil)
    }

    @Test func listJoins() {
        #expect(Unlink.list([]) == "")
        #expect(Unlink.list(["a"]) == "a")
        #expect(Unlink.list(["a", "b"]) == "a and b")
        #expect(Unlink.list(["a", "b", "c"]) == "a, b and c")
    }

    @Test func promptSaysWhatItDoesAndDoesNot() {
        let offer = Unlink.Offer(who: .init(core: "mini"), targets: [.init(via: "s", label: "studio"), .init(via: "x", label: "sixteen")])
        let text = Unlink.prompt(offer)
        #expect(text.contains("removes mini from studio and sixteen in Herdr, so those Macs stop connecting to it"))
        // Never over-promises: the removed Mac keeps the machines it added itself.
        #expect(text.contains("If mini has added them in its own Herdr, it can still connect to them"))
        #expect(text.contains("waits until this phone's push record on mini is deleted"))
        #expect(text.contains("You can add it back in Herdr later."))
        #expect(!text.contains("connected now") && !text.contains("Couldn't check"))
        #expect(Unlink.actionTitle(offer) == "Remove and unlink from studio and sixteen")

        let more = Unlink.prompt(.init(who: .init(core: "mini"), targets: [.init(via: "s", label: "studio")], away: ["air"],
                                       network: ["fourteen"], ambiguous: ["eleven"], unchecked: ["nine"]))
        #expect(more.contains("so that Mac stops connecting"))
        #expect(more.contains("air isn't connected now, so mini stays linked there."))
        #expect(more.contains("mini is still reachable on fourteen as a Herdr network member"))
        #expect(more.contains("Found more than one match for mini on eleven; unlink it there in Herdr."))
        #expect(more.contains("Couldn't check nine"))
    }

    @Test func pendingLines() {
        let targets: [Unlink.Target] = [.init(via: "s", label: "studio")]
        #expect(Unlink.pendingLine(.init(who: .init(core: "mini"), targets: targets, waitingForRecord: true))
            .hasPrefix("mini is kept linked on studio until its push record is deleted"))
        #expect(Unlink.pendingLine(.init(who: .init(core: "mini"), targets: targets, waitingForRecord: false))
            == "Still unlinking mini from studio (when this phone next connects to it).")
        #expect(Unlink.pendingLine(.init(who: .init(core: "mini"), targets: targets, waitingForRecord: true), blockedBy: "studio's entry mini2")
            .hasSuffix("Deleting it keeps failing through studio's entry mini2."))
    }

    @Test func pendingSurvivesEncoding() throws {
        let p = Unlink.Pending(who: .init(core: "mini", id: "abc"), targets: [.init(via: "s.local", label: "studio")], waitingForRecord: true)
        let back = try JSONDecoder().decode([String: Unlink.Pending].self, from: JSONEncoder().encode(["mini": p]))
        #expect(back == ["mini": p])
    }

    struct OutcomeCase: Sendable, CustomTestStringConvertible {
        var error: RPCError
        var sentRemove: Bool
        var expected: Unlink.Outcome
        var testDescription: String { "\(error) sentRemove \(sentRemove)" }
    }

    @Test(arguments: [
        OutcomeCase(error: .server(code: -32000, message: "unknown machine \"mini\"", kind: "machine_unknown"), sentRemove: true, expected: .alreadyGone),
        OutcomeCase(error: .server(code: -32000, message: "nope", kind: "denied"), sentRemove: true, expected: .refused("denied: nope")),
        OutcomeCase(error: .server(code: -32601, message: "method not found"), sentRemove: true, expected: .refused("method not found")),
        OutcomeCase(error: .server(code: 0, message: ""), sentRemove: true, expected: .refused("no reason given")),
        // Sent but unanswered: it may have happened.
        OutcomeCase(error: .timeout, sentRemove: true, expected: .unknown),
        OutcomeCase(error: .closed, sentRemove: true, expected: .unknown),
        // Before anything was sent: try again later.
        OutcomeCase(error: .timeout, sentRemove: false, expected: .notReachable),
        OutcomeCase(error: .closed, sentRemove: false, expected: .notReachable),
        // Reading machine.list: only a real refusal ends it; any other error is retried.
        OutcomeCase(error: .server(code: -32000, message: "busy", kind: "unavailable"), sentRemove: false, expected: .notReachable),
        OutcomeCase(error: .server(code: -32000, message: "no", kind: "denied"), sentRemove: false, expected: .refused("denied: no")),
    ])
    func outcomes(_ c: OutcomeCase) {
        #expect(Unlink.outcome(of: c.error, sentRemove: c.sentRemove) == c.expected)
    }

    @Test func onlyNotReachableRetries() {
        #expect(Unlink.Outcome.notReachable.retry)
        #expect(!Unlink.Outcome.unknown.retry)
        #expect(!Unlink.Outcome.unlinked.retry)
    }

    @Test func takesSSHOnlyFromDiscover() throws {
        let new = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"methods":[{"name":"machine.rm","params":[{"name":"machine"},{"name":"ssh_only"}]}]}
        """.utf8))
        let old = try JSONDecoder().decode(JSONValue.self, from: Data("""
        {"methods":[{"name":"machine.rm","params":[{"name":"machine"}]}]}
        """.utf8))
        #expect(Unlink.takesSSHOnly(discover: new))
        #expect(!Unlink.takesSSHOnly(discover: old))
        #expect(!Unlink.takesSSHOnly(discover: nil))
    }

    @Test func decide() {
        let who = Unlink.Identity(core: "mini", id: "m-id")
        let mini = Unlink.Entry(name: "m", host: "mini", target: "mini.local")
        #expect(Unlink.decide([mini], .init(core: "mini", address: "mini.local"), takesSSHOnly: true) == .remove("m"))
        #expect(Unlink.decide([.init(name: "m", id: "m-id")], who, takesSSHOnly: true) == .remove("m"))
        #expect(Unlink.decide([], who, takesSSHOnly: true) == .skip(.alreadyGone))
        #expect(Unlink.decide([.init(name: "a", id: "m-id"), .init(name: "b", id: "m-id")], who, takesSSHOnly: true) == .skip(.ambiguous))
        #expect(Unlink.decide([.init(name: "m", id: "m-id", shadowsNetwork: true)], who, takesSSHOnly: true) == .skip(.network))
        // An old core (ignores ssh_only) is fine with no network members, never with some.
        #expect(Unlink.decide([.init(name: "m", id: "m-id")], who, takesSSHOnly: false) == .remove("m"))
        #expect(Unlink.decide([.init(name: "m", id: "m-id"), .init(name: "x", host: "x", network: true)], who,
                              takesSSHOnly: false) == .skip(.tooOld))
    }

    @Test func linesKeepTheCaveat() {
        #expect(Unlink.line("mini", on: "studio", .unlinked)
            == "studio no longer has mini in Herdr; mini may still reach studio if it added studio itself.")
        #expect(Unlink.line("mini", on: "studio", .unknown) == "Unlinking mini on studio: unknown, no answer came. Check in Herdr.")
        #expect(Unlink.line("mini", on: "studio", .ambiguous) == "Found more than one match for mini on studio; unlink it in Herdr.")
        #expect(Unlink.line("mini", on: "studio", .checkRefused).hasPrefix("studio refused the check"))
        #expect(Unlink.line("mini", on: "studio", .unsure) == "Couldn't be sure which entry is mini on studio; unlink it in Herdr.")
        #expect(Unlink.line("mini", on: "studio", .network).contains("still reachable on studio as a Herdr network member"))
        #expect(Unlink.line("mini", on: "studio", .refused("denied: no"))
            == "studio didn't unlink mini (herdr-core said denied: no), so it's still linked there.")
    }
}
