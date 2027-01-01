import Foundation
import Testing
@testable import HerdrKit

/// Two Macs that share a core name ("studio") but have different core ids ("A", "B"): removal,
/// tokens, record cleanup and unlinking keep them apart. A Mac with no known id falls back to its
/// name, as every Mac did before ids.
@Suite struct MacKeyTests {
    let knownCores = ["a.local": "studio", "b.local": "studio", "sixteen.local": "sixteen"]
    let knownIDs = ["a.local": "A", "b.local": "B", "sixteen.local": "S"]
    var whoA: Unlink.Identity { .init(core: "studio", id: "A", address: "a.local") }
    var whoB: Unlink.Identity { .init(core: "studio", id: "B", address: "b.local") }

    @Test func keys() {
        #expect(MacKey.of(name: "studio", id: "A") == "id:A")
        #expect(MacKey.of(name: "studio", id: nil) == "studio")
        #expect(MacKey.of(name: "studio", id: "") == "studio")
        // A network member's placeholder isn't a core id.
        #expect(MacKey.of(name: "studio", id: "net:abcd") == "studio")
        #expect(whoA.key != whoB.key)
        #expect(Unlink.Identity(core: "studio").key == "studio")
        #expect(Unlink.key(.init(name: "box", host: "studio", id: "B")) == "id:B")
        #expect(Unlink.key(.init(name: "box", host: "studio")) == "box")
    }

    // MARK: Remove A, B keeps working

    @Test func removingOneOfTwoSameNamedMacsLeavesTheOther() {
        let remaining = ["b.local", "sixteen.local"]
        #expect(Unpair.coreDecision(removing: "a.local", knownCores: knownCores, knownIDs: knownIDs, remaining: remaining) == .remove("studio"))
        // B is on the phone under the same name: a token kept under "studio" may be in B's record.
        let others: [(name: String, id: String?)] = [("studio", "B"), ("sixteen", "S")]
        #expect(Unpair.nameShared(by: whoA, remaining: others, hubs: []))
        let plan = Unpair.removalPlan(removing: "a.local", knownCores: knownCores, knownIDs: knownIDs, remaining: remaining,
                                      connected: false, sharedName: true)
        // Only A's token, by id: B's is never touched, nor the shared name token.
        #expect(plan.revoke == ["id:A"])
        #expect(plan.aliases.isEmpty && plan.sharedName == "studio")
    }

    @Test func aloneUnderItsNameTheNameTokenGoesToo() {
        let plan = Unpair.removalPlan(removing: "a.local", knownCores: knownCores, knownIDs: knownIDs, remaining: ["sixteen.local"],
                                      connected: false, sharedName: false)
        #expect(plan.revoke == ["id:A"])
        #expect(plan.aliases == ["id:A": "studio"])
        #expect(plan.sharedName == nil)
    }

    @Test func theRemovedMacsOwnHubEntriesDontShareItsName() {
        // Its own entries, by id or by the address the phone used: not another Mac.
        let own: [Unlink.Entry] = [.init(name: "studio", host: "studio", id: "A"),
                                   .init(name: "studio", host: "studio", target: "me@a.local:22")]
        #expect(!Unpair.nameShared(by: whoA, remaining: [("sixteen", "S")], hubs: [own]))
        // An entry record cleanup takes for it (here the only plain SSH entry named so on a hub
        // whose list says no id and no address): its own, not another Mac.
        let byName = Unlink.Identity(core: "studio", address: "a.local")
        #expect(Unlink.recordPlan([.init(name: "studio", host: "studio", target: "10.9.9.9")], byName).names == ["studio"])
        #expect(!Unpair.nameShared(by: byName, remaining: [], hubs: [[.init(name: "studio", host: "studio", target: "10.9.9.9")]]))
        // Another id, or nothing to tell it by: shared.
        #expect(Unpair.nameShared(by: whoA, remaining: [], hubs: [[.init(name: "box", host: "studio", id: "B")]]))
        // Two plain entries named so: neither is surely it, so they count.
        #expect(Unpair.nameShared(by: whoA, remaining: [], hubs: [[.init(name: "studio", host: "", target: "10.0.0.9"),
                                                                   .init(name: "x", host: "studio", target: "10.0.0.8")]]))
        // A Mac on the phone named so without an id known.
        #expect(Unpair.nameShared(by: whoA, remaining: [("studio", nil)], hubs: []))
        #expect(!Unpair.nameShared(by: whoA, remaining: [("studio", "A")], hubs: []))
    }

    @Test func orphanCheckIgnoresARemovedMacsOwnEntries() {
        let hub: [Unlink.Entry] = [.init(name: "studio", host: "studio", target: "me@a.local"),
                                   .init(name: "sixteen", host: "sixteen", id: "S"),
                                   .init(name: "studio-b", host: "studio", id: "B")]
        let removed = [Unlink.Identity(core: "studio", address: "a.local")]
        // The removed Mac's entry keeps nothing reached under "studio"; others count by key.
        #expect(Unpair.reachedKeys(hub, removed: removed) == ["id:S", "id:B"])
        #expect(Unpair.reachedKeys(hub, removed: []) == ["studio", "id:S", "id:B"])
    }

    @Test func addingBackCancelsOnlyAliasesNoOtherRemovedMacUses() {
        let a = Unlink.Identity(core: "studio", id: "A", aliases: ["studio"])
        let b = Unlink.Identity(core: "studio", id: "B", aliases: ["studio"])
        // B still lists "studio" unsettled (whatever the relay has reported): bringing A back
        // leaves it.
        #expect(Unlink.cancelKeys(a, removed: [a, b]) == ["id:A"])
        #expect(Unlink.cancelKeys(whoA, removed: [whoA, b]) == ["id:A"])
        #expect(Unlink.cancelKeys(a, removed: [a]) == ["id:A", "studio"])
        // Once B's alias settled it's no longer B's to keep: A's is cancelled.
        let bSettled = Unlink.Identity(core: "studio", id: "B", settled: ["studio"])
        #expect(Unlink.cancelKeys(a, removed: [a, bSettled]) == ["id:A", "studio"])
    }

    @Test func settledAliasesAreNotCancelledButStillRead() {
        let a = Unlink.Identity(core: "studio", id: "A", aliases: ["studio", "old"], queuedAt: ["studio": 100, "old": 100])
        let s = a.settling(["studio"], reportAtMs: 200)
        #expect(s.aliases == ["old"] && s.settled == ["studio"])
        #expect(s.revokeKeys == ["id:A", "old"])
        #expect(s.statusKeys == ["id:A", "old", "studio"])
        #expect(s.settling(["studio"], reportAtMs: 300) == s)
        #expect(a.settling([], reportAtMs: 200) == a)
        let all = s.settling(["old"], reportAtMs: 200)
        #expect(all.aliases == nil && all.settled == ["studio", "old"])
    }

    @Test func anOlderConfirmationNeverSettlesANewRemoval() {
        let a = Unlink.Identity(core: "studio", id: "A", aliases: ["studio"], queuedAt: ["studio": 500])
        // The report was read before this removal's revoke was queued: its confirmation of
        // "studio" is an earlier removal's.
        #expect(a.settling(["studio"], reportAtMs: 400) == a)
        #expect(a.settling(["studio"], reportAtMs: 500) == a)
        #expect(a.settling(["studio"], reportAtMs: 501).aliases == nil)
        // No recorded queue time (not answered yet, or an older build's): never settled here.
        let unanswered = Unlink.Identity(core: "studio", id: "A", aliases: ["studio"])
        #expect(unanswered.settling(["studio"], reportAtMs: .max) == unanswered)
    }

    @Test func aConfirmedUnlinkMatchesByIdAndMergesWhatEitherKnew() {
        let removal = Unlink.Identity(core: "studio", id: "A", address: "a.local", removal: "r1")
        // Renamed while the dialog was open: the same id is enough.
        #expect(removal.confirms(.init(core: "studio-2", id: "A")))
        #expect(!removal.confirms(.init(core: "studio", id: "B")))
        // The dialog knew no id: by name.
        #expect(removal.confirms(.init(core: "studio", address: "a.local")))
        #expect(!removal.confirms(.init(core: "mini")))
        // The removal lost the id (an id-less hello since); the dialog had it: kept.
        let noID = Unlink.Identity(core: "studio", address: "a.local", removal: "r2")
        let merged = noID.merged(with: .init(core: "studio", id: "A", address: "a.ts.net"))
        #expect(merged.id == "A" && merged.address == "a.local" && merged.removal == "r2")
        #expect(removal.merged(with: .init(core: "studio", id: "Z")) == removal)
    }

    @Test func anUnlinkOfferStillMatchesOnceItsIdIsLearned() {
        let offered = Unlink.Identity(core: "studio", address: "a.local")
        // The dialog opened before the id was known; the removal knows it now.
        #expect(offered.sameMac(as: whoA))
        #expect(whoA.sameMac(as: whoA))
        // Another id, or another name: not this Mac.
        #expect(!whoA.sameMac(as: whoB))
        #expect(!offered.sameMac(as: .init(core: "mini", id: "A")))
    }

    @Test func revokeKeysAreWhatRemovalQueued() {
        let who = Unlink.Identity(core: "studio", id: "A", aliases: ["studio"])
        #expect(who.revokeKeys == ["id:A", "studio"])
        #expect(whoA.revokeKeys == ["id:A"])
        // Saved and read back with them.
        let data = try! JSONEncoder().encode(who)
        #expect(try! JSONDecoder().decode(Unlink.Identity.self, from: data) == who)
        // Stored before these fields existed: still reads.
        let old = Data(#"{"core":"studio","id":"A"}"#.utf8)
        #expect(try! JSONDecoder().decode(Unlink.Identity.self, from: old).revokeKeys == ["id:A"])
    }

    @Test func sharedTokenLineNeverSaysItCantPush() {
        let line = Unpair.removedLine("studio", .confirmed, sharedTokenLive: false, sharedName: "studio")
        #expect(line.contains("may still push through the relay with a token it shares with another Mac named studio"))
        #expect(!line.contains("can't push") && !line.contains("never had"))
        #expect(line.contains("retires it once no Mac uses it"))
        let kept = Unpair.removedLine("studio", .sharedOnly, sharedTokenLive: true, sharedName: "studio", stillUsed: true)
        #expect(kept.contains("still uses it, so it isn't retired"))
    }

    @Test func nothingMovesUntilEveryHubsListIsKnown() {
        let sources: [(name: String, id: String?)] = [("studio", "A")]
        #expect(MacKey.migration(sources, listsKnown: false).isEmpty)
        #expect(MacKey.migration(sources, listsKnown: true) == ["studio": "id:A"])
    }

    @Test func aRecordKeepsItsNameTokenUntilItMoves() {
        let own = ["studio": DeviceRecord.Relay(url: "u", sendToken: "t1")]
        // Marked as the name's token: not its own by id (the shared token isn't retired on it,
        // and the name stays reached).
        #expect(Unpair.relayChoice(for: "id:A", name: "studio", own: own, legacy: nil) == .named("studio", own["studio"]!))
        #expect(Unpair.relayChoice(for: "id:A", name: "studio", own: own, legacy: nil).relay?.sendToken == "t1")
        // Its own id token wins once there.
        let both = own.merging(["id:A": .init(url: "u", sendToken: "t2")]) { $1 }
        #expect(Unpair.relayChoice(for: "id:A", name: "studio", own: both, legacy: nil).relay?.sendToken == "t2")
        // A name key never borrows another name's token.
        #expect(Unpair.relayChoice(for: "mini", name: "studio", own: own, legacy: nil) == .none)
    }

    @Test func movesAskedForDuringASyncWaitForTheNext() {
        var moves = MacKey.Moves()
        // Not busy: applied at once.
        #expect(moves.request(["studio": "id:A"], busy: false) == ["studio": "id:A"])
        #expect(moves.held.isEmpty)
        // A sync is suspended holding the state it loaded: held, so its save can't undo them.
        #expect(moves.request(["studio": "id:A"], busy: true).isEmpty)
        #expect(moves.request(["mini": "id:M"], busy: true).isEmpty)
        // Taken before the next sync loads afresh, once.
        #expect(moves.take() == ["studio": "id:A", "mini": "id:M"])
        #expect(moves.take().isEmpty)
        // Applied on the state the next sync will load: what the earlier sync saved over it is
        // moved again, nothing lost.
        let stale = ["studio": RelayState.MachineToken(label: "l1", sendToken: "t1")]
        #expect(MacKey.adopt(tokens: stale, pending: [:], ["studio": "id:A"]).tokens == ["id:A": .init(label: "l1", sendToken: "t1")])
    }

    @Test func revokeGoesUnderWhicheverKeyHoldsTheToken() {
        let aliases = ["id:A": "studio"]
        // Moved onto the id: revoked there.
        #expect(Unpair.revokeQueue(["id:A"], aliases: aliases, holds: { $0 == "id:A" }) == (["id:A"], []))
        // The move was skipped or failed (the token still under the name): revoked under the name,
        // not dropped as "never got one".
        #expect(Unpair.revokeQueue(["id:A"], aliases: aliases, holds: { $0 == "studio" }) == (["studio"], []))
        // Both hold one (a leftover name token): both go.
        #expect(Unpair.revokeQueue(["id:A"], aliases: aliases, holds: { _ in true }) == (["id:A", "studio"], []))
        // The Keychain unreadable: everything queued, the sync drops what has nothing.
        #expect(Unpair.revokeQueue(["id:A"], aliases: aliases, holds: nil) == (["id:A", "studio"], []))
        // Nothing anywhere.
        #expect(Unpair.revokeQueue(["id:A"], aliases: aliases, holds: { _ in false }) == ([], ["id:A"]))
        // No alias (shared name): only the id.
        #expect(Unpair.revokeQueue(["id:A"], aliases: [:], holds: { $0 == "studio" }) == ([], ["id:A"]))
    }

    @Test func registrationThroughHubsStillReachesTheOther() {
        let hub: [Unlink.Entry] = [.init(name: "studio", host: "studio", id: "B", target: "b.local"),
                                   .init(name: "studio-old", host: "studio", id: "A", target: "a.local")]
        #expect(Unlink.registerable(hub, removed: [whoA]) == ["studio"])
        #expect(Unlink.maybeSkipped(hub, removed: [whoA]).isEmpty)
        // Record cleanup deletes only on A's entry.
        #expect(Unlink.recordPlan(hub, whoA) == .init(names: ["studio-old"], unsure: false))
    }

    @Test func aDirectMacIsMatchedByIdNotName() {
        let direct: [(name: String, id: String?)] = [("studio", "A")]
        // B, listed under the same name by a hub, isn't the connected A: it gets its own record there.
        #expect(!Unlink.isDirect(.init(name: "studio", host: "studio", id: "B"), direct))
        #expect(Unlink.isDirect(.init(name: "studio-2", host: "studio", id: "A"), direct))
        // No id on the entry: the name decides, as before ids.
        #expect(Unlink.isDirect(.init(name: "studio", host: "studio"), direct))
        #expect(Unlink.isDirect(.init(name: "studio", host: "studio", id: "B"), [("studio", nil)]))
    }

    @Test func bConnectingDoesNotBringABack() {
        #expect(Unlink.returning([whoA], name: "studio", id: "B").isEmpty)
        #expect(Unlink.returning([whoA], name: "studio", id: "A") == [whoA])
        // A renamed but the same core: it's back.
        #expect(Unlink.returning([whoA], name: "studio-2", id: "A") == [whoA])
        #expect(Unlink.returning([whoA], name: "sixteen", id: "S").isEmpty)
    }

    // MARK: Remove both

    @Test func removingBothKeepsTwoSeparateRemovals() {
        // A removed first; then B with A gone.
        let plan = Unpair.removalPlan(removing: "b.local", knownCores: knownCores, knownIDs: knownIDs, remaining: ["sixteen.local"],
                                      connected: true)
        #expect(plan.revoke == ["id:B"])
        let removed = [whoA, whoB]
        #expect(Set(removed.map(\.key)) == ["id:A", "id:B"])
        let hub: [Unlink.Entry] = [.init(name: "studio", host: "studio", id: "B", target: "b.local"),
                                   .init(name: "studio-old", host: "studio", id: "A", target: "a.local"),
                                   .init(name: "sixteen", host: "sixteen", id: "S")]
        #expect(Unlink.registerable(hub, removed: removed) == ["sixteen"])
        #expect(Unlink.recordPlan(hub, whoA).names == ["studio-old"])
        #expect(Unlink.recordPlan(hub, whoB).names == ["studio"])
    }

    // MARK: Re-add A

    @Test func reAddingAKeepsBRemoved() {
        let back = Unlink.returning([whoA, whoB], name: "studio", id: "A")
        #expect(back == [whoA])
    }

    // MARK: Pending unlink on A while B connects

    @Test func pendingUnlinkOnAIgnoresB() throws {
        // sixteen has both added; A's unlink removes only A's entry there.
        let hub: [Unlink.Entry] = [.init(name: "studio", host: "studio", id: "B", target: "b.local"),
                                   .init(name: "studio-a", host: "studio", id: "A", target: "a.local")]
        #expect(Unlink.decide(hub, whoA, takesSSHOnly: true) == .remove("studio-a"))
        // B connecting doesn't call A's unlink off.
        #expect(Unlink.returning([whoA], name: "studio", id: "B").isEmpty)
        // B, still on the phone, is a Mac to unlink A from even though it shares the name.
        let offer = try #require(Unlink.offer(whoA, remaining: ["b.local"], lists: ["b.local": [.init(name: "studio-a", host: "studio", id: "A",
                                                                                                         target: "a.local")]],
                                              labels: ["b.local": "studio"], connected: ["b.local"], ids: ["b.local": "B"]))
        #expect(offer.targets == [.init(via: "b.local", label: "studio")])
        // But A under another address (the same id) is not.
        #expect(Unlink.offer(whoA, remaining: ["a.ts.net"], lists: ["a.ts.net": [.init(name: "studio", host: "studio", id: "A")]],
                             labels: ["a.ts.net": "studio"], connected: ["a.ts.net"], ids: ["a.ts.net": "A"]) == nil)
    }

    @Test func sameIdUnderAnotherAddressIsStillListed() {
        let known = ["a.local": "studio", "a.ts.net": "studio"]
        #expect(Unpair.coreDecision(removing: "a.local", knownCores: known, knownIDs: ["a.local": "A", "a.ts.net": "A"],
                                    remaining: ["a.ts.net"]) == .stillListed("studio"))
        // Renamed since, same core.
        #expect(Unpair.coreDecision(removing: "a.local", knownCores: ["a.local": "studio", "a.ts.net": "studio-2"],
                                    knownIDs: ["a.local": "A", "a.ts.net": "A"], remaining: ["a.ts.net"]) == .stillListed("studio-2"))
    }

    // MARK: Migration from name-keyed data

    @Test func migratesRemovedMacsWithoutLosingAny() {
        let identities = ["studio": Unlink.Identity(core: "studio", id: "A", address: "a.local")]
        let removed = Unlink.migrateRemoved(cores: ["studio", "mini"], identities: identities)
        // Kept by id, with the name an older build queued its revoke under.
        #expect(removed == [.init(core: "studio", id: "A", address: "a.local", aliases: ["studio"]), .init(core: "mini")])
        #expect(removed[0].revokeKeys == ["id:A", "studio"])
        #expect(removed.map(\.key) == ["id:A", "mini"])
        #expect(Unlink.migrateKeys(["mini", "studio", "gone"], removed: removed) == ["mini", "id:A", "gone"])
    }

    @Test func pendingUnlinksLandingOnOneKeyAreMerged() {
        let t1 = Unlink.Target(via: "sixteen.local", label: "sixteen")
        let t2 = Unlink.Target(via: "air.local", label: "air")
        // The same Mac stored twice (by name, and again after its id was known).
        let old = ["studio": Unlink.Pending(who: whoA, targets: [t1], waitingForRecord: false),
                   "studio-again": Unlink.Pending(who: whoA, targets: [t1, t2], waitingForRecord: true)]
        let migrated = Unlink.migratePending(old)
        #expect(migrated.count == 1)
        #expect(migrated["id:A"]?.targets == [t1, t2])
        #expect(migrated["id:A"]?.waitingForRecord == true)
        // The unlink key move (`attachID`): a name-keyed pending merged into one already by id.
        let byName = Unlink.Pending(who: .init(core: "studio", address: "a.local"), targets: [t2], waitingForRecord: false)
        let merged = Unlink.merge(.init(who: whoA, targets: [t1], waitingForRecord: false), byName)
        #expect(merged.who == whoA && merged.targets == [t1, t2])
    }

    @Test func migratesPendingUnlinksByKey() {
        let targets: [Unlink.Target] = [.init(via: "sixteen.local", label: "sixteen")]
        let old = ["studio": Unlink.Pending(who: whoA, targets: targets, waitingForRecord: true),
                   "mini": Unlink.Pending(who: .init(core: "mini"), targets: targets, waitingForRecord: false)]
        let migrated = Unlink.migratePending(old)
        #expect(migrated.count == 2)
        #expect(migrated["id:A"]?.who == whoA)
        #expect(migrated["id:A"]?.waitingForRecord == true)
        #expect(migrated["mini"]?.who.core == "mini")
    }

    @Test func nameKeysMoveOntoIdsOnlyWhenEveryoneAgrees() {
        let sources: [(name: String, id: String?)] = [("studio", "A"), ("studio", "A"), ("mini", "M"), ("mini", nil),
                                                      ("twin", "T1"), ("twin", "T2"), ("box", "net:abcd"), ("old", nil)]
        #expect(MacKey.migration(sources) == ["studio": "id:A"])
    }

    @Test func rekeyMovesOnlyOntoFreeKeys() {
        #expect(MacKey.rekey(["studio": 1, "mini": 2], ["studio": "id:A"]) == ["id:A": 1, "mini": 2])
        // Already under the id: the name's entry stays (it may be another Mac's).
        #expect(MacKey.rekey(["studio": 1, "id:A": 3], ["studio": "id:A"]) == ["studio": 1, "id:A": 3])
        #expect(MacKey.rekey(Set(["studio", "mini"]), ["studio": "id:A"]) == ["id:A", "mini"])
        #expect(MacKey.rekey(["studio", "id:A", "mini"], ["studio": "id:A"]) == ["id:A", "mini"])
    }

    @Test func relayTokensKeepTheirLabelsWhenAdopted() {
        let tokens = ["studio": RelayState.MachineToken(label: "l1", sendToken: "t1"),
                      "mini": RelayState.MachineToken(label: "l2", sendToken: "t2"),
                      "twin": RelayState.MachineToken(label: "l3", sendToken: "t3"),
                      "id:T": RelayState.MachineToken(label: "l4", sendToken: "t4")]
        let (out, pending, moved, leftOver) = MacKey.adopt(tokens: tokens, pending: ["new": "l5"],
                                                           ["studio": "id:A", "twin": "id:T", "new": "id:N"])
        #expect(out["id:A"] == .init(label: "l1", sendToken: "t1"))
        #expect(out["studio"] == nil)
        #expect(out["mini"] == .init(label: "l2", sendToken: "t2"))
        // id:T already had one: twin's stays, and is reported left over.
        #expect(out["twin"] != nil && out["id:T"]?.sendToken == "t4")
        #expect(leftOver == ["twin"])
        #expect(pending == ["id:N": "l5"])
        #expect(moved == ["studio": "id:A", "new": "id:N"])
    }

    @Test func idLearnedFromAConfirmedHubEntry() {
        let who = Unlink.Identity(core: "studio", address: "a.local")
        let hub: [Unlink.Entry] = [.init(name: "studio", host: "studio", id: "A", target: "me@a.local:22"),
                                   .init(name: "studio-b", host: "studio", id: "B", target: "b.local")]
        #expect(Unlink.learnedID(hub, who) == "A")
        // Nothing confirms it (no address), or it's known already.
        #expect(Unlink.learnedID(hub, .init(core: "studio")) == nil)
        #expect(Unlink.learnedID(hub, whoA) == nil)
    }

    // MARK: No id known: the name fallback

    @Test func noIdFallsBackToTheName() {
        let byName = Unlink.Identity(core: "studio", address: "a.local")
        // Any Mac named studio connecting is taken as it (it can't be told apart).
        #expect(Unlink.returning([byName], name: "studio", id: "B") == [byName])
        #expect(Unlink.returning([byName], name: "studio", id: nil) == [byName])
        // A Mac removed by id, met by a core that doesn't say its id: only at the address the
        // phone used for it; from elsewhere it stays removed, with the can't-tell note.
        #expect(Unlink.returning([whoA], name: "studio", id: nil, host: "a.local") == [whoA])
        #expect(Unlink.returning([whoA], name: "studio", id: nil, host: "b.local").isEmpty)
        #expect(Unlink.returning([whoA], name: "studio", id: nil).isEmpty)
        #expect(Unlink.stillUnsure([whoA], name: "studio", id: nil, host: "b.local") == [whoA])
        #expect(Unlink.stillUnsure([whoA], name: "studio", id: nil, host: "a.local").isEmpty)
        #expect(Unlink.stillUnsure([whoA], name: "studio", id: "B", host: "b.local").isEmpty)
        #expect(Unlink.cantTellLine("studio").contains("stays removed"))
        // A network member's placeholder is no id.
        #expect(!Unlink.Identity(core: "studio", id: "net:abcd").knowsID)
        // Removing a Mac sharing its name with another one, one id unknown: kept as the same Mac,
        // with a plain line about it.
        #expect(Unpair.coreDecision(removing: "a.local", knownCores: knownCores, knownIDs: ["b.local": "B"],
                                    remaining: ["b.local"]) == .stillListed("studio", sure: false))
        #expect(Unpair.unsureLine("studio").contains("can't tell them apart"))
        let plan = Unpair.removalPlan(removing: "a.local", knownCores: knownCores, knownIDs: ["b.local": "B"], remaining: ["b.local"],
                                      connected: false)
        #expect(plan.revoke.isEmpty)
    }
}
