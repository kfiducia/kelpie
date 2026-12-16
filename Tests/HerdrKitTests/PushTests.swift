import CryptoKit
import Foundation
import Testing
@testable import HerdrKit

@Suite struct PushSealTests {
    let message = PushMessage(core: "studio", terminal: "t7", title: "Herdr mobile app", body: "Run rm -rf build?",
                              state: "blocked", kind: "permission", turn: 4, statusMs: 1000, msg: "Run rm -rf build?")

    @Test func sealedPayloadsOpenWithTheNotifyKey() throws {
        let key = try MLKEM1024.PrivateKey()
        let sealed = try PushSeal.seal(message, to: key.publicKey)
        // Round-trip through JSON as APNs delivers it.
        let wire = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: ["h": sealed])) as! [String: Any]
        let opened = try PushSeal.open(wire["h"] as! [String: Any]) { try key.decapsulate($0) }
        #expect(opened == message)
        #expect(opened.category == "HERDR_PERMISSION")
    }

    @Test func anotherKeyCannotOpenIt() throws {
        let key = try MLKEM1024.PrivateKey()
        let stranger = try MLKEM1024.PrivateKey()
        let sealed = try PushSeal.seal(message, to: key.publicKey)
        #expect(throws: (any Error).self) { try PushSeal.open(sealed) { try stranger.decapsulate($0) } }
    }

    @Test func aTamperedBoxIsRejected() throws {
        let key = try MLKEM1024.PrivateKey()
        var sealed = try PushSeal.seal(message, to: key.publicKey)
        var box = Data(base64Encoded: sealed["box"] as! String)!
        box[box.count - 1] ^= 1
        sealed["box"] = box.base64EncodedString()
        #expect(throws: (any Error).self) { try PushSeal.open(sealed) { try key.decapsulate($0) } }
    }

    @Test func thePayloadFitsInAnAPNsPush() throws {
        let key = try MLKEM1024.PrivateKey()
        var long = message
        long.body = String(repeating: "x", count: 400)
        long.msg = long.body
        let sealed = try PushSeal.seal(long, to: key.publicKey)
        let payload = try JSONSerialization.data(withJSONObject: [
            "aps": ["alert": ["title": "Kelpie", "body": "An agent needs you"], "mutable-content": 1, "category": "HERDR_PERMISSION"],
            "h": sealed,
        ])
        #expect(payload.count < 4096)
    }
}

/// The cross-language check: Fixtures/push-v1-vector.json was sealed by herdr-app's Rust
/// sender code (RustCrypto ml-kem, hkdf, aes-gcm) to a key from a fixed seed.
@Suite struct PushInteropTests {
    @Test func theRustSendersPayloadOpensOnThePhone() throws {
        let url = try #require(Bundle.module.url(forResource: "push-v1-vector", withExtension: "json", subdirectory: "Fixtures"))
        let vector = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let seed = try #require(Data(base64Encoded: vector["seed"] as! String))
        let key = try MLKEM1024.PrivateKey(seedRepresentation: seed, publicKey: nil)
        // Same seed, same key: the two implementations agree on key generation too.
        #expect(key.publicKey.rawRepresentation == Data(base64Encoded: vector["public_key"] as! String))
        let opened = try PushSeal.open(vector["h"] as! [String: Any]) { try key.decapsulate($0) }
        let expected = try JSONDecoder().decode(PushMessage.self, from: Data((vector["message"] as! String).utf8))
        #expect(opened == expected)
        #expect(opened.title == "Vector")
    }
}

@Suite struct PushTextTests {
    @Test func theLockScreenShowsTheQuestionApproveIsCheckedAgainst() {
        let permission = PushMessage(core: "studio", terminal: "t7", title: "Claude needs you · herdr-mobile / 1",
                                     state: "blocked", kind: "permission", turn: 4, msg: "Run rm -rf build?")
        #expect(permission.shownText == "Run rm -rf build?")
        let error = PushMessage(core: "studio", terminal: "t7", title: "Claude", body: "Stopped with an error", state: "error", turn: 4)
        #expect(error.shownText == "Stopped with an error")
    }

    @Test func aPushWithoutABodyDecodes() throws {
        let json = #"{"core":"studio","terminal":"t7","title":"T","state":"blocked","kind":"permission","turn":4,"status_ms":1000,"msg":"Run it?"}"#
        let m = try JSONDecoder().decode(PushMessage.self, from: Data(json.utf8))
        #expect(m.body == nil)
        #expect(m.shownText == "Run it?")
    }
}

@Suite struct PushRegistrationTests {
    @Test func registeringMergesIntoTheDevicesDocument() async throws {
        let core = FakeCore(answers: [
            "doc.get": try json(#"{"version":3,"value":{"other-phone":{"token":"aa"}}}"#),
            "doc.set": try json(#"{"version":4}"#),
        ])
        let client = RPCClient(transport: core)
        let record = DeviceRecord(token: "abcd", environment: "sandbox", notifyKey: "AAAA", topic: "com.kfiducia.kelpie", name: "iphone", updatedMs: 1)
        try await PushRegistration.register(record, deviceID: "me", with: client)
        let set = try #require(core.sent.last)
        #expect(set["method"]?.string == "doc.set")
        #expect(set["params"]?["version"] == .number(3))
        #expect(set["params"]?["value"]?["other-phone"] != nil)
        #expect(set["params"]?["value"]?["me"]?["token"]?.string == "abcd")
        #expect(set["params"]?["value"]?["me"]?["notify_key"]?.string == "AAAA")
    }

    @Test func registeringRemovesTheKeysItReplaces() async throws {
        let core = FakeCore(answers: [
            "doc.get": try json(#"{"version":3,"value":{"other-phone":{"token":"aa"},"OLD-UUID":{"token":"bb"},"me":{"token":"abcd","environment":"sandbox","notify_key":"AAAA","topic":"com.kfiducia.kelpie","name":"iphone","updated_ms":1}}}"#),
            "doc.set": try json(#"{"version":4}"#),
        ])
        let client = RPCClient(transport: core)
        let record = DeviceRecord(token: "abcd", environment: "sandbox", notifyKey: "AAAA", topic: "com.kfiducia.kelpie", name: "iphone", updatedMs: 2)
        // Its own record is unchanged, but the stale key still has to go: it writes anyway.
        try await PushRegistration.register(record, deviceID: "me", replacing: ["OLD-UUID", "me"], with: client)
        let set = try #require(core.sent.last)
        #expect(set["method"]?.string == "doc.set")
        #expect(set["params"]?["value"]?["OLD-UUID"] == nil)
        #expect(set["params"]?["value"]?["other-phone"] != nil)
        #expect(set["params"]?["value"]?["me"]?["token"]?.string == "abcd")
    }
}
