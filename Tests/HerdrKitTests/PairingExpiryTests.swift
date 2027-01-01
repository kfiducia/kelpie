import Foundation
import Testing
@testable import HerdrKit

@Suite struct PairingExpiryTests {
    let day = PairingExpiry.dayMs
    let now: UInt64 = 1_800_000_000_000

    private func token(_ label: String, renewed: UInt64? = nil, expires: UInt64? = nil) -> RelayState.MachineToken {
        .init(label: label, sendToken: "t-\(label)", renewedMs: renewed, expiresMs: expires)
    }

    private func state(_ tokens: [String: RelayState.MachineToken]) -> RelayState {
        var s = RelayState(url: "https://relay.test", deviceID: "d", sendToken: "s", keyID: "k", environment: "sandbox", apnsToken: "a")
        s.machineTokens = tokens
        return s
    }

    // MARK: Wire

    @Test func renewTokensGoesInTheSignedUpdate() throws {
        let body = try PushRelay.updateBody(.init(challenge: "c", renewTokens: ["l1", "l2"]))
        #expect(String(decoding: body, as: UTF8.self) == #"{"challenge":"c","renew_tokens":["l1","l2"]}"#)
        // Nothing renewed unless asked.
        #expect(String(decoding: try PushRelay.updateBody(.init(challenge: "c")), as: UTF8.self) == #"{"challenge":"c"}"#)
    }

    @Test func theRenewAnswerIsRead() throws {
        let response = HTTPURLResponse(url: URL(string: "https://relay.test")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let data = Data(#"{"renewed":{"a":true,"b":false},"expires_ms":{"a":1807776000000}}"#.utf8)
        let answer = try PushRelay.parseUpdated(data, response)
        #expect(answer.renewed == ["a": true, "b": false])
        #expect(answer.expiresMs == ["a": 1_807_776_000_000])
    }

    @Test func machineTokensStoredBeforeExpiryStillDecode() throws {
        let old = Data(#"{"label":"l","send_token":"t"}"#.utf8)
        let decoded = try JSONDecoder().decode(RelayState.MachineToken.self, from: old)
        #expect(decoded == .init(label: "l", sendToken: "t"))
        #expect(decoded.renewedMs == nil && decoded.expiresMs == nil)
        let round = try JSONDecoder().decode(RelayState.MachineToken.self, from: JSONEncoder().encode(token("l", renewed: 5, expires: 9)))
        #expect(round == token("l", renewed: 5, expires: 9))
    }

    // MARK: Renewal rate

    @Test func renewsAReachedMacAtMostOnceADayByTheRelaysExpiry() {
        let hour: UInt64 = 3600 * 1000
        let life = PairingExpiry.lifetimeMs
        let tokens = ["a": token("la", expires: now + life - 21 * hour), "b": token("lb", expires: now + life - 19 * hour),
                      "c": token("lc", expires: now + 10 * day), "d": token("ld", expires: now - 1)]
        #expect(PairingExpiry.toRenew(reached: ["a", "b", "c", "d"], tokens: tokens, nowMs: now) == ["a", "c", "d"])
        // Just renewed: nothing again the same day.
        #expect(PairingExpiry.toRenew(reached: ["a"], tokens: ["a": token("la", expires: now + life)], nowMs: now).isEmpty)
    }

    @Test func clockSkewNeverStopsRenewal() {
        let hour: UInt64 = 3600 * 1000
        let life = PairingExpiry.lifetimeMs
        // The phone's clock now runs a day ahead of the relay's: it renews a little early (the
        // relay keeps its own time for a renewal under 20 hours), never late.
        #expect(PairingExpiry.renewDue(token("l", expires: now + life - 2 * hour), nowMs: now + day))
        // A day behind: the relay's expiry still decides, so it waits about a day more at most.
        #expect(!PairingExpiry.renewDue(token("l", expires: now + life - 2 * hour), nowMs: now - day))
        #expect(PairingExpiry.renewDue(token("l", expires: now + life - 2 * hour), nowMs: now + 19 * hour))
        // Without the relay's expiry: a renewal time in the future (the clock was ahead, then
        // corrected) is due at once, not a reason to wait.
        #expect(PairingExpiry.renewDue(token("l", renewed: now + 30 * day), nowMs: now))
        #expect(PairingExpiry.renewDue(token("l", renewed: now - 21 * hour), nowMs: now))
        #expect(!PairingExpiry.renewDue(token("l", renewed: now - 19 * hour), nowMs: now))
    }

    @Test func onlyReachedMacsWithTheirOwnTokenNotBeingRevoked() {
        let tokens = ["a": token("la", renewed: now - 2 * day), "b": token("lb", renewed: now - 2 * day)]
        // c has no token of its own (it's issued one instead); b isn't reached; a is being revoked.
        #expect(PairingExpiry.toRenew(reached: ["a", "c"], tokens: tokens, excluding: ["a"], nowMs: now).isEmpty)
        #expect(PairingExpiry.toRenew(reached: ["a", "c"], tokens: tokens, nowMs: now) == ["a"])
    }

    @Test func aTokenFromBeforeExpiryRenewsAtOnce() {
        #expect(PairingExpiry.toRenew(reached: ["a"], tokens: ["a": token("la")], nowMs: now) == ["a"])
    }

    // MARK: Applying the answer

    @Test func aLiveTokenTakesTheRelaysExpiry() {
        let s = state(["a": token("la", renewed: now - 40 * day, expires: now + 50 * day)])
        let answer = PushRelay.Updated(renewed: ["la": true], expiresMs: ["la": now + 90 * day - 7])
        let (next, reissue) = PairingExpiry.applyRenewal(s, labels: ["a": "la"], answer: answer, nowMs: now)
        #expect(reissue.isEmpty)
        // Both times from the relay's answer (its clock), never this phone's: they can't drift apart.
        #expect(next.machineTokens?["a"] == token("la", renewed: now - 7, expires: now + 90 * day - 7))
        // The relay kept an older renewal (under 20 hours): that's what's stored.
        let kept = PairingExpiry.applyRenewal(s, labels: ["a": "la"], answer: .init(renewed: ["la": true], expiresMs: ["la": now + 89 * day]),
                                              nowMs: now).state
        #expect(kept.machineTokens?["a"] == token("la", renewed: now - day, expires: now + 89 * day))
        // An answer without expires_ms: 90 days from now.
        let bare = PairingExpiry.applyRenewal(s, labels: ["a": "la"], answer: .init(renewed: ["la": true]), nowMs: now).state
        #expect(bare.machineTokens?["a"] == token("la", renewed: now, expires: now + PairingExpiry.lifetimeMs))
    }

    @Test func anExpiredOrUnknownTokenIsDroppedAndReissued() {
        let s = state(["a": token("la", renewed: now - 100 * day), "b": token("lb", renewed: now - 2 * day)])
        let answer = PushRelay.Updated(renewed: ["la": false, "lb": true], expiresMs: ["lb": now + 90 * day])
        let (next, reissue) = PairingExpiry.applyRenewal(s, labels: ["a": "la", "b": "lb"], answer: answer, nowMs: now)
        #expect(reissue == ["a"])
        #expect(next.machineTokens?["a"] == nil)
        #expect(next.machineTokens?["b"]?.renewedMs == now && next.machineTokens?["b"]?.expiresMs == now + 90 * day)
    }

    @Test func aTokenReplacedMeanwhileOrMissingFromTheAnswerIsLeftAlone() {
        // a's token was re-issued under a new label while the renewal was in flight.
        let s = state(["a": token("new", renewed: now), "b": token("lb", renewed: now - 2 * day)])
        let answer = PushRelay.Updated(renewed: ["old": false])
        let (next, reissue) = PairingExpiry.applyRenewal(s, labels: ["a": "old", "b": "lb"], answer: answer, nowMs: now)
        #expect(reissue.isEmpty)
        #expect(next == s)
    }

    // MARK: Warning and paused

    @Test func standingWarnsAWeekAheadThenPauses() {
        #expect(PairingExpiry.standing(expiresMs: now + 8 * day, nowMs: now) == .fine)
        #expect(PairingExpiry.standing(expiresMs: now + 7 * day, nowMs: now) == .expiring(daysLeft: 7))
        #expect(PairingExpiry.standing(expiresMs: now + 5 * day + 1, nowMs: now) == .expiring(daysLeft: 6))
        #expect(PairingExpiry.standing(expiresMs: now + 1, nowMs: now) == .expiring(daysLeft: 1))
        #expect(PairingExpiry.standing(expiresMs: now, nowMs: now) == .expired)
        #expect(PairingExpiry.standing(expiresMs: now - day, nowMs: now) == .expired)
    }

    @Test func expiryPrefersTheRelaysWord() {
        #expect(PairingExpiry.expiry(of: token("l", renewed: now, expires: now + 3)) == now + 3)
        #expect(PairingExpiry.expiry(of: token("l", renewed: now)) == now + PairingExpiry.lifetimeMs)
        #expect(PairingExpiry.expiry(of: token("l")) == nil)
    }

    @Test func menuLinesNameTheMacAndSayWhatHappens() {
        #expect(PairingExpiry.line(name: "studio", .expiring(daysLeft: 6)) == "Alerts from studio stop in 6 days unless this phone connects to it")
        #expect(PairingExpiry.line(name: "studio", .expiring(daysLeft: 1)) == "Alerts from studio stop in 1 day unless this phone connects to it")
        #expect(PairingExpiry.line(name: "studio", .expired) == "Alerts from studio are paused: they resume once this phone connects to it again")
        #expect(PairingExpiry.line(name: "studio", .fine) == nil)
        let lines = PairingExpiry.lines(expiry: ["id-s": now + 3 * day, "id-f": now + 60 * day, "id-a": now - 1, "id-r": now - 1],
                                        excluding: ["id-r"], nowMs: now) { ["id-s": "studio", "id-f": "fourteen", "id-a": "air"][$0] ?? $0 }
        #expect(lines == ["Alerts from air are paused: they resume once this phone connects to it again",
                          "Alerts from studio stop in 3 days unless this phone connects to it"])
    }
}
