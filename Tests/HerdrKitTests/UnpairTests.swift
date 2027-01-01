import Foundation
import Testing
@testable import HerdrKit

@Suite struct UnpairTests {
    struct CoreCase: Sendable, CustomTestStringConvertible {
        var host: String
        var known: [String: String]
        var remaining: [String]
        var expected: Unpair.CoreDecision
        var testDescription: String { "\(host) -> \(expected)" }
    }

    @Test(arguments: [
        CoreCase(host: "studio.local", known: ["studio.local": "studio"], remaining: ["sixteen.local"], expected: .remove("studio")),
        // Never connected: no guess from the host name.
        CoreCase(host: "studio.local", known: [:], remaining: [], expected: .unknown),
        CoreCase(host: "10.0.0.5", known: ["sixteen.local": "sixteen"], remaining: ["sixteen.local"], expected: .unknown),
        CoreCase(host: "studio.local", known: ["studio.local": ""], remaining: [], expected: .unknown),
        // The same name under another address with no ids to compare: kept as the same Mac (its
        // record and token stay), but not surely.
        CoreCase(host: "10.0.0.5", known: ["10.0.0.5": "studio", "studio.tail.ts.net": "studio"],
                 remaining: ["studio.tail.ts.net"], expected: .stillListed("studio", sure: false)),
        // A host label that happens to match another core's name doesn't count; only `hello` names do.
        CoreCase(host: "studio.local", known: ["studio.local": "mini", "x": "studio"], remaining: ["x"], expected: .remove("mini")),
    ])
    func coreDecision(_ c: CoreCase) {
        #expect(Unpair.coreDecision(removing: c.host, knownCores: c.known, remaining: c.remaining) == c.expected)
    }

    @Test func splitSkipsRemovedCores() {
        let (register, unregister) = Unpair.split(reached: ["a", "old", "b", "gone"], removed: ["old", "gone", "never-reached"])
        #expect(register == ["a", "b"])
        #expect(unregister == ["old", "gone"])
    }

    struct RevokeCase: Sendable, CustomTestStringConvertible {
        var status: Int?
        var kind: String? = nil
        var keyGone: Bool
        var expected: Unpair.TokenFailure
        var testDescription: String { "status \(status.map(String.init) ?? "-") \(kind ?? "") keyGone \(keyGone)" }
    }

    @Test(arguments: [
        // The relay deleted the registration (the operator's revoke, 60 days idle): its tokens are
        // dead, and the phone must register again rather than keep the dead one.
        RevokeCase(status: 404, keyGone: false, expected: .registrationGone),
        RevokeCase(status: 401, keyGone: false, expected: .notRevocable),
        RevokeCase(status: 403, keyGone: false, expected: .notRevocable),
        RevokeCase(status: 400, kind: "bad_request", keyGone: false, expected: .notNow),
        RevokeCase(status: 400, kind: "bad_challenge", keyGone: false, expected: .retry),
        RevokeCase(status: 400, kind: "bad_assertion", keyGone: false, expected: .retry),
        RevokeCase(status: 400, keyGone: false, expected: .retry),
        RevokeCase(status: 409, keyGone: false, expected: .retry),
        RevokeCase(status: 429, keyGone: false, expected: .retry),
        RevokeCase(status: 503, keyGone: false, expected: .retry),
        RevokeCase(status: nil, keyGone: false, expected: .retry),
        RevokeCase(status: nil, keyGone: true, expected: .notRevocable),
    ])
    func revokeOutcomes(_ c: RevokeCase) {
        #expect(Unpair.tokenFailure(.revoke, status: c.status, kind: c.kind, keyGone: c.keyGone) == c.expected)
    }

    /// Renewing or issuing on a registration the relay deleted (404), or whose signature it refuses
    /// (401/403, or the App Attest key gone), recovers the way a plain update does, so the next pass
    /// registers again instead of keeping a dead registration for up to a week.
    @Test(arguments: [Unpair.TokenCall.renew, .issue])
    func renewAndIssueRecoverAGoneOrRefusedRegistration(_ call: Unpair.TokenCall) {
        #expect(Unpair.tokenFailure(call, status: 404, keyGone: false) == .registrationGone)
        #expect(Unpair.tokenFailure(call, status: 401, keyGone: false) == .recover)
        #expect(Unpair.tokenFailure(call, status: 403, keyGone: false) == .recover)
        #expect(Unpair.tokenFailure(call, status: nil, keyGone: true) == .recover)
        #expect(Unpair.tokenFailure(call, status: 400, kind: "bad_request", keyGone: false) == .notNow)
        #expect(Unpair.tokenFailure(call, status: 400, kind: "bad_challenge", keyGone: false) == .retry)
        #expect(Unpair.tokenFailure(call, status: 503, keyGone: false) == .retry)
        #expect(Unpair.tokenFailure(call, status: nil, keyGone: false) == .retry)
    }

    @Test(arguments: [true, false])
    func removalRevokesAtTheRelayWhetherOrNotAnyMacIsReachable(connected: Bool) {
        let plan = Unpair.removalPlan(removing: "studio.local", knownCores: ["studio.local": "studio", "sixteen.local": "sixteen"],
                                      remaining: ["sixteen.local"], connected: connected)
        #expect(plan.revoke == ["studio"])
        #expect(plan.deleteRecord == connected)
    }

    @Test func issuesWaitForTheNextLaunchOnlyOnAnOlderRelayOrTheCap() {
        let issue = { (status: Int, kind: String?) in Unpair.tokenFailure(.issue, status: status, kind: kind, keyGone: false) }
        #expect(issue(400, "bad_request") == .notNow)
        #expect(issue(409, "too_many_tokens") == .notNow)
        #expect(issue(400, "bad_challenge") == .retry)
        #expect(issue(400, "bad_assertion") == .retry)
        #expect(issue(503, nil) == .retry)
        // The cap is an issue's answer only.
        #expect(Unpair.tokenFailure(.renew, status: 409, keyGone: false) == .retry)
    }

    /// A Mac whose own token the relay refused to issue (the cap's 409, an older relay's 400) keeps
    /// the shared token. Its label goes, so removing it queues no revoke of a label the relay never
    /// held, and the menu says it only ever had the shared token.
    /// A label carried over from an earlier attempt (its answer lost) is kept when a retry is refused:
    /// the relay may hold that token, so removing the Mac must still queue its revoke.
    @Test func aDeferredIssueKeepsACarriedOverLabel() {
        var state = RelayState(url: "https://relay", deviceID: "d", sendToken: "orig", keyID: "k", environment: "production", apnsToken: "a")
        state.pendingLabels = ["studio": "L1", "sixteen": "L2"]
        state.issueDeferred(["studio", "sixteen"], carriedOver: ["studio"])
        #expect(state.holdsToken(for: "studio"))
        #expect(!state.holdsToken(for: "sixteen"))
        let (queue, never) = Unpair.revokeQueue(["studio"], aliases: [:], holds: { state.holdsToken(for: $0) })
        #expect(queue == ["studio"])
        #expect(never.isEmpty)
    }

    @Test func aDeferredIssueLeavesNoLabelToRevoke() {
        var state = RelayState(url: "https://relay", deviceID: "d", sendToken: "orig", keyID: "k", environment: "production", apnsToken: "a")
        state.pendingLabels = ["studio": "L1", "sixteen": "L2"]
        state.machineTokens = ["mini": .init(label: "L3", sendToken: "t")]
        #expect(state.holdsToken(for: "studio"))
        state.issueDeferred(["studio"])
        #expect(!state.holdsToken(for: "studio"))
        #expect(state.holdsToken(for: "sixteen")) // still being issued (a lost answer may have issued it)
        #expect(state.holdsToken(for: "mini"))
        let (queue, never) = Unpair.revokeQueue(["studio"], aliases: [:], holds: { state.holdsToken(for: $0) })
        #expect(queue.isEmpty)
        #expect(never == ["studio"])
    }

    /// A revoke is confirmed only for a label the relay says it held and revoked; one it never held
    /// isn't (the Mac kept the shared token): the menu mustn't say the relay blocks it.
    @Test func onlyALabelTheRelayRevokedIsConfirmed() {
        var lists = Unpair.RevokeLists(pending: ["studio", "sixteen"], failed: ["sixteen"], legacyWanted: true)
        lists.answered([("studio", "L1"), ("sixteen", "L2"), (nil, "legacy")], revoked: ["L1": true, "L2": false, "legacy": true])
        #expect(lists.pending.isEmpty)
        #expect(lists.confirmed == ["studio"])
        #expect(lists.failed.isEmpty)
        #expect(!lists.legacyWanted)
        #expect(Unpair.revokeState(of: "studio", confirmed: Set(lists.confirmed), pending: [], failed: []) == .confirmed)
        #expect(Unpair.revokeState(of: "sixteen", confirmed: Set(lists.confirmed), pending: [], failed: Set(lists.failed)) == .sharedOnly)
        // No answer for a label (or no `revoked` at all) isn't a confirmation either.
        var bare = Unpair.RevokeLists(pending: ["mini"], confirmed: ["mini"])
        bare.answered([("mini", "L9")], revoked: nil)
        #expect(bare.confirmed.isEmpty)
        #expect(bare.pending.isEmpty)
    }

    @Test func aRefusedRevokeIsFailedNeverConfirmed() {
        var lists = Unpair.RevokeLists(pending: ["studio"], confirmed: ["studio"], legacyWanted: true)
        lists.refused([("studio", "L1"), (nil, "legacy")])
        #expect(lists == .init(failed: ["studio"], legacyFailed: true))
    }

    /// The relay deleted the registration (404): every token it held is dead, so every queued
    /// revoke is done (not failed, not left pending).
    @Test func aDeletedRegistrationConfirmsEveryQueuedRevoke() {
        var lists = Unpair.RevokeLists(pending: ["studio", "mini"], confirmed: ["old"], failed: ["gone"], legacyWanted: true, legacyFailed: true)
        lists.registrationDeleted()
        #expect(lists == .init(confirmed: ["old", "studio", "mini"], failed: ["gone"]))
    }

    /// Revokes queued for a registration this phone can't sign for any more (replaced, or stored for
    /// another relay or environment) are reported as failed, never silently dropped.
    @Test func aLostRegistrationReportsQueuedRevokesAsFailed() {
        var lists = Unpair.RevokeLists(pending: ["studio"], failed: ["gone"], legacyWanted: true, legacyFailed: true)
        let queued = lists.registrationLost()
        #expect(queued == ["studio", "the shared token"])
        #expect(lists == .init(failed: ["gone", "studio"]))
        #expect(Unpair.revokeState(of: "studio", confirmed: [], pending: [], failed: Set(lists.failed)) == .failed)
    }

    @Test(arguments: [true, false])
    func removingAMacItCantNameRechecksTheSharedToken(connected: Bool) {
        let plan = Unpair.removalPlan(removing: "x", knownCores: ["y": "sixteen"], remaining: ["y"], connected: connected)
        // Connected, its record goes over that connection, no core name needed.
        #expect(plan == .init(revoke: [], deleteRecord: connected, recheckLegacy: true))
        // The same Mac still on the phone under another address: nothing changes.
        let both = ["a.lan": "studio", "a.ts.net": "studio"]
        #expect(Unpair.removalPlan(removing: "a.lan", knownCores: both, remaining: ["a.ts.net"], connected: true) ==
                .init(revoke: [], deleteRecord: false))
    }

    @Test func removingTheOnlyMacWithAnUnknownCoreRevokesTheSharedToken() {
        // Offline, never connected (its core name unknown): it can only hold the shared token.
        let plan = Unpair.removalPlan(removing: "x", knownCores: [:], remaining: [], connected: false)
        #expect(plan == .init(revoke: [], deleteRecord: false, revokeLegacy: true))
    }

    @Test func removingTheOnlyMacThatHeldOnlyTheSharedTokenRevokesIt() {
        // Its core is known; it never got its own token (an older relay), so only the shared one.
        let plan = Unpair.removalPlan(removing: "studio.local", knownCores: ["studio.local": "studio"], remaining: [], connected: false)
        #expect(plan.revokeLegacy)
        #expect(plan.revoke == ["studio"]) // its own, if it had one (the relay skips it otherwise)
    }

    @Test func onlyAConfirmedRevokeSaysTheRelayBlocksIt() {
        let state = { (c: String) in Unpair.revokeState(of: c, confirmed: ["c", "f"], pending: ["p"], failed: ["f"]) }
        #expect(state("c") == .confirmed)
        #expect(state("p") == .pending)
        #expect(state("f") == .failed) // a failure wins over an older confirmation
        #expect(state("s") == .sharedOnly)
        #expect(Unpair.removedLine("studio", .confirmed, sharedTokenLive: true).contains("can't push through the relay"))
        for line in [Unpair.removedLine("studio", .pending, sharedTokenLive: false),
                     Unpair.removedLine("studio", .failed, sharedTokenLive: false),
                     Unpair.removedLine("studio", .sharedOnly, sharedTokenLive: true)] {
            #expect(line.contains("can still push through the relay") || line.contains("can still push with the shared token"))
            #expect(!line.contains("blocked"))
        }
        #expect(Unpair.removedLine("studio", .sharedOnly, sharedTokenLive: false).contains("retired"))
    }

    @Test func aFreshRegistrationKeepsItsOriginalTokenForMacsWithoutTheirOwn() {
        // Registered just now; issuing per-Mac tokens then failed (an older relay's 400).
        let state = RelayState(url: "https://relay", deviceID: "d", sendToken: "orig", keyID: "k", environment: "production",
                               apnsToken: "a")
        #expect(state.legacyEntry == DeviceRecord.Relay(url: "https://relay", sendToken: "orig"))
        let choice = Unpair.relayChoice(for: "studio", own: state.machineEntries, legacy: state.legacyEntry)
        #expect(choice == .legacy(.init(url: "https://relay", sendToken: "orig")))
        #expect(choice.relay != nil)
        // A record for a machine whose core name isn't known yet still gets one.
        #expect(Unpair.relayChoice(for: nil, own: [:], legacy: state.legacyEntry).relay?.sendToken == "orig")
    }

    @Test func aMacWithItsOwnTokenGetsOnlyThatOne() {
        var state = RelayState(url: "https://relay", deviceID: "d", sendToken: "orig", keyID: "k", environment: "production",
                               apnsToken: "a")
        state.machineTokens = ["studio": .init(label: "L1", sendToken: "mine")]
        #expect(Unpair.relayChoice(for: "studio", own: state.machineEntries, legacy: state.legacyEntry) ==
                .own(.init(url: "https://relay", sendToken: "mine")))
        state.legacyRevoked = true
        #expect(state.legacyEntry == nil)
        #expect(Unpair.relayChoice(for: "sixteen", own: state.machineEntries, legacy: state.legacyEntry) == .none)
    }

    @Test func legacyWaitsForEveryMacThatEverHeldIt() {
        #expect(!Unpair.legacyCanGo(cores: ["a"], given: ["a"], listed: [], holders: ["indirect-mac"]))
        #expect(Unpair.legacyCanGo(cores: ["a"], given: ["a"], listed: [], holders: []))
        #expect(!Unpair.legacyCanGo(cores: ["a", "b"], given: ["a"], listed: [], holders: []))
    }

    @Test func aShortAbsenceKeepsAHolderOfTheSharedToken() {
        // A hub-only Mac missing from every list on one launch (its hub briefly misconfigured):
        // it still holds the shared token back.
        let day: UInt64 = 24 * 3600 * 1000
        let (absences, gone) = Unpair.orphanCheck(previous: [:], held: ["hub-only", "hub"], reached: ["hub"],
                                                  alreadyRevoking: [], nowMs: day)
        #expect(gone.isEmpty)
        #expect(absences["hub-only"] == .init(sinceMs: day, launches: 1))
    }

    @Test func aRenamedMacStopsHoldingBackTheSharedTokenOnlyAfterAWeekOfLaunches() {
        // "old-name" was renamed to "new-name": the new name is listed and must get its own token.
        let day: UInt64 = 24 * 3600 * 1000
        var absences: [String: Unpair.Absence] = [:]
        var gone: Set<String> = []
        for d: UInt64 in [0, 3, 8] {
            (absences, gone) = Unpair.orphanCheck(previous: absences, held: ["old-name", "hub"], reached: ["hub", "new-name"],
                                                  alreadyRevoking: [], nowMs: d * day)
        }
        #expect(gone == ["old-name"])
        #expect(!Unpair.legacyCanGo(cores: ["hub"], given: ["hub"], listed: ["hub", "new-name"], holders: []))
    }

    @Test func theFirstLaunchOfThisBuildNeverRetiresTheSharedToken() {
        // Everything else says yes; the holders weren't seeded on an earlier launch.
        #expect(!Unpair.legacyCanGo(cores: ["hub"], given: ["hub", "asleep"], listed: ["hub", "asleep"], holders: [], seeded: false))
        // The first full pass seeds every listed Mac and every Mac on the phone, except those that
        // already got their own token written.
        let seeded = Unpair.seedHolders([], listed: ["hub", "asleep"], cores: ["hub", "laptop"], ownWritten: ["hub"])
        #expect(seeded == ["asleep", "laptop"])
        // The next launch: "asleep" (written only by an older build) still holds it back.
        #expect(!Unpair.legacyCanGo(cores: ["hub", "laptop"], given: ["hub", "laptop"], listed: ["hub"], holders: seeded, seeded: true))
    }

    @Test func legacyWaitsForEveryListedMacAndEveryHubToAnswer() {
        // A sleeping Mac an older build wrote the original token to: still listed (herdr-core lists
        // offline machines), never written this launch.
        #expect(!Unpair.legacyCanGo(cores: ["hub"], given: ["hub"], listed: ["hub", "asleep"], holders: []))
        #expect(Unpair.legacyCanGo(cores: ["hub"], given: ["hub", "asleep"], listed: ["hub", "asleep"], holders: []))
        // A hub that hasn't listed what it reaches yet.
        #expect(!Unpair.legacyCanGo(cores: ["hub"], given: ["hub"], listed: nil, holders: []))
    }

    @Test func orphansArePrunedOnlyAfterThreeLaunchesAndAWeek() {
        let day: UInt64 = 24 * 3600 * 1000
        var absences: [String: Unpair.Absence] = [:]
        var pruned: Set<String> = []
        // Launches on days 0, 1, 2: three misses, but not a week yet.
        for d: UInt64 in [0, 1, 2] {
            (absences, pruned) = Unpair.orphanCheck(previous: absences, held: ["gone", "here"], reached: ["here"],
                                                    alreadyRevoking: [], nowMs: d * day)
            #expect(pruned.isEmpty)
        }
        #expect(absences["gone"] == .init(sinceMs: 0, launches: 3))
        (absences, pruned) = Unpair.orphanCheck(previous: absences, held: ["gone", "here"], reached: ["here"],
                                                alreadyRevoking: [], nowMs: 8 * day)
        #expect(pruned == ["gone"])
        #expect(absences.isEmpty)
    }

    @Test func aMacSeenAgainStartsOver() {
        let day: UInt64 = 24 * 3600 * 1000
        let previous = ["back": Unpair.Absence(sinceMs: 0, launches: 5)]
        let (absences, pruned) = Unpair.orphanCheck(previous: previous, held: ["back"], reached: ["back"], alreadyRevoking: [], nowMs: 30 * day)
        #expect(pruned.isEmpty && absences.isEmpty)
        // Many launches in one day aren't enough either.
        let (_, early) = Unpair.orphanCheck(previous: ["x": .init(sinceMs: 0, launches: 9)], held: ["x"], reached: [],
                                            alreadyRevoking: [], nowMs: day)
        #expect(early.isEmpty)
    }

    @Test func legacyGoesOnlyOnceEveryMachineHasItsOwnToken() {
        #expect(Unpair.everyMachineHasItsOwnToken(cores: ["a", "b"], given: ["a", "b", "c"]))
        #expect(!Unpair.everyMachineHasItsOwnToken(cores: ["a", "b"], given: ["a"]))
        #expect(!Unpair.everyMachineHasItsOwnToken(cores: ["a", nil], given: ["a"]))
        #expect(!Unpair.everyMachineHasItsOwnToken(cores: [], given: ["a"]))
    }
}

@Suite struct RelayTokenWireTests {
    @Test func issueAndRevokeEncodeTheirLabels() throws {
        let issue = try #require(String(data: PushRelay.updateBody(.init(challenge: "c", issueTokens: ["L1", "L2"])), encoding: .utf8))
        #expect(issue == #"{"challenge":"c","issue_tokens":["L1","L2"]}"#)
        let revoke = try #require(String(data: PushRelay.updateBody(.init(challenge: "c", revokeTokens: ["legacy"])), encoding: .utf8))
        #expect(revoke == #"{"challenge":"c","revoke_tokens":["legacy"]}"#)
    }

    @Test func labelsAreRandomAndRelaySafe() {
        let a = PushRelay.newLabel(), b = PushRelay.newLabel()
        #expect(a != b)
        #expect(a.count == 22)
        #expect(a.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    @Test func answersCarryTheIssuedTokenOrTheRevokeResult() throws {
        let ok = HTTPURLResponse(url: URL(string: "https://r")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let issued = try PushRelay.parseUpdated(Data(#"{"send_tokens":{"L1":"tok"}}"#.utf8), ok)
        #expect(issued.sendTokens == ["L1": "tok"])
        #expect(try PushRelay.parseUpdated(Data(#"{"revoked":{"L1":false}}"#.utf8), ok).revoked == ["L1": false])
    }

    @Test func stateWithoutMachineTokensStillDecodes() throws {
        let old = #"{"url":"https://r","device_id":"d","send_token":"s","key_id":"k","environment":"sandbox","apns_token":"a"}"#
        let state = try JSONDecoder().decode(RelayState.self, from: Data(old.utf8))
        #expect(state.machineTokens == nil)
        #expect(state.machineEntries.isEmpty)
        var next = state
        next.machineTokens = ["studio": .init(label: "L", sendToken: "T")]
        let round = try JSONDecoder().decode(RelayState.self, from: JSONEncoder().encode(next))
        #expect(round.machineEntries == ["studio": .init(url: "https://r", sendToken: "T")])
    }
}
