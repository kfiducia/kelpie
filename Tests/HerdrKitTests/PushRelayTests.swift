import CryptoKit
import Foundation
import Testing
@testable import HerdrKit

@Suite struct PushRelayTests {
    let base = URL(string: "https://kelpie-push.example.workers.dev")!

    private func json(_ request: URLRequest) throws -> [String: Any] {
        let body = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func response(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: base, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    // MARK: URL

    @Test func theDeployedRelayIsTheDefaultAndAPlaceholderIsNot() {
        #expect(PushRelay.configuredURL(override: nil)?.absoluteString == "https://kelpie-push.kfiducia.workers.dev")
        #expect(PushRelay.configuredURL(override: "")?.absoluteString == "https://kelpie-push.kfiducia.workers.dev")
        #expect(PushRelay.configuredURL(override: "https://kelpie-push.REPLACE.workers.dev") == nil)
    }

    @Test func anOverrideIsUsedWhenItIsHTTPS() {
        #expect(PushRelay.configuredURL(override: "https://kelpie-push.kyle.workers.dev/")?.absoluteString == "https://kelpie-push.kyle.workers.dev")
        #expect(PushRelay.configuredURL(override: " https://relay.test ")?.absoluteString == "https://relay.test")
        // The send token comes back in the answer: never over plain http.
        #expect(PushRelay.configuredURL(override: "http://kelpie-push.kyle.workers.dev") == nil)
        #expect(PushRelay.configuredURL(override: "not a url") == nil)
        #expect(PushRelay.configuredURL(override: "https://relay.test/?x=1") == nil)
    }

    @Test func theOverrideComesFromUserDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "PushRelayTests-\(UUID())"))
        #expect(PushRelay.configuredURL(defaults: defaults)?.absoluteString == "https://kelpie-push.kfiducia.workers.dev")
        defaults.set("https://relay.test", forKey: PushRelay.overrideKey)
        #expect(PushRelay.configuredURL(defaults: defaults)?.absoluteString == "https://relay.test")
    }

    // MARK: Hashes

    @Test func theAttestationHashIsSHA256OfTheChallengeText() {
        let challenge = "q83vEjRWeJA"
        #expect(PushRelay.clientDataHash(challenge: challenge) == Data(SHA256.hash(data: Data(challenge.utf8))))
        // A known vector: SHA-256("abc").
        #expect(PushRelay.clientDataHash(challenge: "abc").map { String(format: "%02x", $0) }.joined()
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func theAssertionHashIsSHA256OfTheBodyBytes() throws {
        let body = try PushRelay.updateBody(.init(challenge: "c", apnsToken: "ab"))
        #expect(PushRelay.clientDataHash(body: body) == Data(SHA256.hash(data: body)))
        #expect(PushRelay.clientDataHash(body: Data()).map { String(format: "%02x", $0) }.joined()
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: Requests

    @Test func aChallengeIsAPostToV1Challenge() throws {
        let request = PushRelay.challengeRequest(base: base)
        #expect(request.url?.absoluteString == "https://kelpie-push.example.workers.dev/v1/challenge")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(try json(request).isEmpty)
    }

    @Test func aRegistrationHasExactlyTheContractsFields() throws {
        let attestation = Data([0xa1, 0x02, 0xff])
        let request = try PushRelay.registerRequest(base: base, .init(keyID: "a2V5+/==", attestation: attestation, challenge: "ch-1",
                                                                         apnsToken: "00ff", environment: "sandbox", name: "Kyle's iPhone"))
        #expect(request.url?.absoluteString == "https://kelpie-push.example.workers.dev/v1/devices")
        #expect(request.httpMethod == "POST")
        let body = try json(request)
        #expect(Set(body.keys) == ["key_id", "attestation", "challenge", "apns_token", "environment", "name"])
        #expect(body["key_id"] as? String == "a2V5+/==")
        #expect(body["attestation"] as? String == attestation.base64EncodedString())
        #expect(body["challenge"] as? String == "ch-1")
        #expect(body["apns_token"] as? String == "00ff")
        #expect(body["environment"] as? String == "sandbox")
        #expect(body["name"] as? String == "Kyle's iPhone")
    }

    @Test func anUpdateSendsOnlyWhatChanged() throws {
        let plain = try JSONSerialization.jsonObject(with: PushRelay.updateBody(.init(challenge: "c"))) as? [String: Any]
        #expect(plain.map { Set($0.keys) } == ["challenge"])

        let full = try #require(JSONSerialization.jsonObject(with: PushRelay.updateBody(
            .init(challenge: "c", apnsToken: "ab", activityToken: .set("cd"), rotate: true, revoke: true))) as? [String: Any])
        #expect(full["apns_token"] as? String == "ab")
        #expect(full["activity_token"] as? String == "cd")
        #expect(full["rotate"] as? Bool == true)
        #expect(full["revoke"] as? Bool == true)
    }

    @Test func clearingTheActivityTokenSendsNull() throws {
        let body = try PushRelay.updateBody(.init(challenge: "c", activityToken: .clear))
        #expect(String(decoding: body, as: UTF8.self) == #"{"activity_token":null,"challenge":"c"}"#)
    }

    @Test func theSameUpdateMakesTheSameBytes() throws {
        let update = PushRelay.Update(challenge: "c", apnsToken: "ab", activityToken: .set("cd"), rotate: true)
        #expect(try PushRelay.updateBody(update) == PushRelay.updateBody(update))
        #expect(String(decoding: try PushRelay.updateBody(update), as: UTF8.self)
                == #"{"activity_token":"cd","apns_token":"ab","challenge":"c","rotate":true}"#)
    }

    @Test func aSignedUpdateCarriesTheBodyAndItsAssertion() throws {
        let body = try PushRelay.updateBody(.init(challenge: "c", apnsToken: "ab"))
        let assertion = Data([1, 2, 3, 250])
        let request = try PushRelay.updateRequest(base: base, deviceID: "dev_1-x", body: body, assertion: assertion)
        #expect(request.url?.absoluteString == "https://kelpie-push.example.workers.dev/v1/devices/dev_1-x")
        #expect(request.httpMethod == "POST")
        #expect(request.httpBody == body) // exactly the signed bytes
        #expect(request.value(forHTTPHeaderField: "X-Herdr-Assertion") == assertion.base64EncodedString())
    }

    @Test func aDeviceIDStaysOnePathSegment() throws {
        #expect(throws: PushRelay.RelayError.self) { try PushRelay.updateRequest(base: base, deviceID: "", body: Data(), assertion: Data()) }
        let request = try PushRelay.updateRequest(base: base, deviceID: "../a/b?c", body: Data(), assertion: Data())
        #expect(request.url?.absoluteString == "https://kelpie-push.example.workers.dev/v1/devices/..%2Fa%2Fb%3Fc")
    }

    // MARK: Answers

    @Test func answersParse() throws {
        let challenge = try PushRelay.parseChallenge(Data(#"{"challenge":"abc_-","expires_ms":1700000000000}"#.utf8), response(200))
        #expect(challenge == .init(challenge: "abc_-", expiresMs: 1_700_000_000_000))
        let registered = try PushRelay.parseRegistered(Data(#"{"device_id":"d1","send_token":"s1"}"#.utf8), response(201))
        #expect(registered == .init(deviceID: "d1", sendToken: "s1"))
        #expect(try PushRelay.parseUpdated(Data("{}".utf8), response(200)).sendToken == nil)
        #expect(try PushRelay.parseUpdated(Data(#"{"send_token":"s2"}"#.utf8), response(200)).sendToken == "s2")
    }

    @Test func errorsKeepTheirStatusAndKind() {
        #expect(throws: PushRelay.RelayError(status: 401, kind: "bad_assertion")) {
            try PushRelay.parseUpdated(Data(#"{"error":"bad_assertion","message":"no"}"#.utf8), response(401))
        }
        #expect(throws: PushRelay.RelayError(status: 429, kind: "rate_limited", retryAfter: 60)) {
            try PushRelay.parseChallenge(Data(#"{"error":"rate_limited"}"#.utf8), response(429, headers: ["Retry-After": "60"]))
        }
        // A 200 where 201 is due, or a body that isn't the answer, is not a registration.
        #expect(throws: PushRelay.RelayError(status: 200)) {
            try PushRelay.parseRegistered(Data(#"{"device_id":"d1","send_token":"s1"}"#.utf8), response(200))
        }
        #expect(throws: PushRelay.RelayError(status: 0)) { try PushRelay.parseRegistered(Data("nope".utf8), response(201)) }
        #expect(throws: PushRelay.RelayError(status: 0)) { try PushRelay.parseRegistered(Data(#"{"device_id":"","send_token":"s"}"#.utf8), response(201)) }
        #expect(throws: PushRelay.RelayError(status: 0)) { try PushRelay.parseChallenge(Data("{}".utf8), URLResponse()) }
    }

    @Test func errorDescriptionsCarryNoSecrets() {
        #expect(PushRelay.RelayError(status: 401, kind: "bad_assertion").description == "HTTP 401 bad_assertion")
        #expect(PushRelay.RelayError(status: 429, retryAfter: 30).description == "rate limited (retry in 30 s)")
        #expect(PushRelay.RelayError(status: 401).deviceRejected)
        #expect(PushRelay.RelayError(status: 404).deviceRejected)
        #expect(!PushRelay.RelayError(status: 500).deviceRejected)
    }

    // MARK: Plan

    let state = RelayState(url: "https://kelpie-push.example.workers.dev", deviceID: "d", sendToken: "s", keyID: "k",
                           environment: "sandbox", apnsToken: "aa", activityToken: nil, lastSyncMs: 1_000_000_000_000)
    // A day after the last sync.
    let now: UInt64 = 1_000_000_000_000 + 24 * 3600 * 1000

    @Test func nothingStoredMeansRegister() {
        #expect(RelayPlan.step(stored: nil, url: base, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now) == .register)
    }

    @Test func anotherRelayOrEnvironmentMeansRegisterAgain() {
        #expect(RelayPlan.step(stored: state, url: URL(string: "https://other.test")!, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now) == .register)
        #expect(RelayPlan.step(stored: state, url: base, environment: "production", apnsToken: "aa", activityToken: nil, nowMs: now) == .register)
    }

    @Test func onlyChangesAreSent() {
        #expect(RelayPlan.step(stored: state, url: base, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now) == RelayPlan.none)
        #expect(RelayPlan.step(stored: state, url: base, environment: "sandbox", apnsToken: "bb", activityToken: nil, nowMs: now)
                == .update(apnsToken: "bb", activityToken: .unchanged))
        #expect(RelayPlan.step(stored: state, url: base, environment: "sandbox", apnsToken: "aa", activityToken: "cc", nowMs: now)
                == .update(apnsToken: nil, activityToken: .set("cc")))
        var withActivity = state
        withActivity.activityToken = "cc"
        #expect(RelayPlan.step(stored: withActivity, url: base, environment: "sandbox", apnsToken: "aa", activityToken: "cc", nowMs: now) == RelayPlan.none)
        #expect(RelayPlan.step(stored: withActivity, url: base, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now)
                == .update(apnsToken: nil, activityToken: .clear))
    }

    // MARK: Weekly check-in (the relay expires a device after 60 days without a signed update)

    private func step(_ stored: RelayState, at nowMs: UInt64) -> RelayPlan {
        RelayPlan.step(stored: stored, url: base, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: nowMs)
    }

    @Test func aWeekWithoutAnUpdateMeansAnEmptySignedUpdate() {
        let last = state.lastSyncMs!
        let week = RelayPlan.checkInAfterMs
        #expect(week == 604_800_000)
        #expect(step(state, at: last + week) == RelayPlan.none) // exactly a week: not yet
        #expect(step(state, at: last + week + 1) == .update(apnsToken: nil, activityToken: .unchanged))
        #expect(step(state, at: last + 59 * 24 * 3600 * 1000) == .update(apnsToken: nil, activityToken: .unchanged))
    }

    @Test func stateFromBeforeCheckInsChecksInAtOnce() {
        var old = state
        old.lastSyncMs = nil
        #expect(step(old, at: now) == .update(apnsToken: nil, activityToken: .unchanged))
        // A record stored before the field existed still reads, without it.
        let json = #"{"url":"https://r.test","device_id":"d","send_token":"s","key_id":"k","environment":"sandbox","apns_token":"aa"}"#
        #expect(try! JSONDecoder().decode(RelayState.self, from: Data(json.utf8)).lastSyncMs == nil)
    }

    @Test func aClockSetBackDoesNotCheckIn() {
        #expect(step(state, at: state.lastSyncMs! - 30 * 24 * 3600 * 1000) == RelayPlan.none)
    }

    @Test func aRealChangeWinsOverTheCheckIn() {
        let late = state.lastSyncMs! + RelayPlan.checkInAfterMs * 2
        #expect(RelayPlan.step(stored: state, url: base, environment: "sandbox", apnsToken: "bb", activityToken: nil, nowMs: late)
                == .update(apnsToken: "bb", activityToken: .unchanged))
    }

    @Test func aCheckInBodyIsJustTheChallenge() throws {
        // The relay's challenges are 75 characters now (rand, expiry, HMAC; base64url): opaque here.
        let challenge = String(repeating: "Ab-_9", count: 15)
        #expect(challenge.count == 75)
        let body = try PushRelay.updateBody(.init(challenge: challenge))
        #expect(String(decoding: body, as: UTF8.self) == #"{"challenge":""# + challenge + #""}"#)
        #expect(PushRelay.clientDataHash(challenge: challenge) == Data(SHA256.hash(data: Data(challenge.utf8))))
        let parsed = try PushRelay.parseChallenge(Data(#"{"challenge":""# .utf8) + Data(challenge.utf8) + Data(#"","expires_ms":1}"#.utf8), response(200))
        #expect(parsed.challenge == challenge)
    }

    @Test func storedStateRoundTrips() throws {
        var s = state
        s.activityToken = "cc"
        #expect(try JSONDecoder().decode(RelayState.self, from: JSONEncoder().encode(s)) == s)
        #expect(s.entry == DeviceRecord.Relay(url: s.url, sendToken: "s"))
    }

    // MARK: Device record

    @Test func deviceRecordCarriesTheRelayOnlyWhenSet() throws {
        let plain = DeviceRecord(token: "ab", environment: "sandbox", notifyKey: "k", topic: "com.kfiducia.kelpie", name: "p", updatedMs: 1)
        let plainJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(plainJSON["relay"] == nil)
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: JSONEncoder().encode(plain)) == plain)

        var withRelay = plain
        withRelay.relay = .init(url: "https://kelpie-push.example.workers.dev", sendToken: "tok")
        let data = try JSONEncoder().encode(withRelay)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let relay = try #require(json["relay"] as? [String: Any])
        #expect(Set(relay.keys) == ["url", "send_token"])
        #expect(relay["url"] as? String == "https://kelpie-push.example.workers.dev")
        #expect(relay["send_token"] as? String == "tok")
        // Today's fields stay alongside, for Macs that push directly.
        #expect(json["token"] as? String == "ab")
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: data) == withRelay)

        // A record from an older phone (no relay) still reads; one from a newer phone reads here.
        let old = #"{"token":"ab","environment":"sandbox","notify_key":"k","topic":"com.kfiducia.kelpie","name":"p","updated_ms":1}"#
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: Data(old.utf8)) == plain)
        let new = #"{"token":"ab","environment":"sandbox","notify_key":"k","topic":"com.kfiducia.kelpie","name":"p","updated_ms":1,"relay":{"url":"https://r.test","send_token":"t"}}"#
        #expect(try JSONDecoder().decode(DeviceRecord.self, from: Data(new.utf8)).relay == .init(url: "https://r.test", sendToken: "t"))
    }
}
