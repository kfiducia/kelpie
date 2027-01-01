import CryptoKit
import Foundation
import Security

/// Push notifications, the phone's half. The Mac that runs an agent (herdr-app) sends
/// the push; Apple only ever carries ciphertext.
///
/// Wire format (version 1), under the payload key `h`:
///   `{"v":1, "ct": base64(ML-KEM-1024 ciphertext, 1568 bytes), "box": base64(AES-GCM combined)}`
/// - The sender encapsulates to the phone's ML-KEM-1024 notify key (`ct`, shared secret `ss`).
/// - AES-256 key = HKDF-SHA256(ikm: ss, salt: ct, info: "herdr-push-v1", 32 bytes).
/// - `box` = nonce (12) || ciphertext || tag (16), AES-256-GCM, no associated data, over the
///   JSON of a `PushMessage`.
/// The visible `aps.alert` stays generic ("An agent needs you") in case decryption fails.
public enum PushSeal {
    /// Wire constant shared with herdr-app's Rust sender: never rename it with the app, or
    /// every phone stops decrypting.
    public static let info = Data("herdr-push-v1".utf8)
    public static let ciphertextLength = 1568

    public enum SealError: Error, Equatable { case badPayload, badVersion }

    /// Decrypts a payload's `h` value with whatever holds the notify key (the Secure Enclave on
    /// the phone, a software key in tests).
    public static func open(_ sealed: [String: Any], decapsulate: (Data) throws -> SymmetricKey) throws -> PushMessage {
        guard (sealed["v"] as? Int) == 1 || (sealed["v"] as? NSNumber)?.intValue == 1 else { throw SealError.badVersion }
        guard let ctText = sealed["ct"] as? String, let boxText = sealed["box"] as? String,
              let ct = Data(base64Encoded: ctText), let box = Data(base64Encoded: boxText),
              ct.count == ciphertextLength else { throw SealError.badPayload }
        // `secret` and `key` are CryptoKit SymmetricKeys: CryptoKit keeps them in its own
        // zero-on-free storage, and they never become Data here.
        let secret = try decapsulate(ct)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: ct, info: info, outputByteCount: 32)
        var plain = try AES.GCM.open(.init(combined: box), using: key)
        defer { plain.zeroize() }
        return try JSONDecoder().decode(PushMessage.self, from: plain)
    }

    /// The sender's side, for tests and as the reference for herdr-app's Rust sender.
    public static func seal(_ message: PushMessage, to publicKey: MLKEM1024.PublicKey) throws -> [String: Any] {
        let encapsulation = try publicKey.encapsulate()
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: encapsulation.sharedSecret, salt: encapsulation.encapsulated, info: info, outputByteCount: 32)
        var plain = try JSONEncoder().encode(message)
        defer { plain.zeroize() }
        let box = try AES.GCM.seal(plain, using: key)
        guard let combined = box.combined else { throw SealError.badPayload }
        return ["v": 1, "ct": encapsulation.encapsulated.base64EncodedString(), "box": combined.base64EncodedString()]
    }
}

/// What a push says, once decrypted.
public struct PushMessage: Codable, Equatable, Sendable {
    /// The core that runs the agent (its `hello` name, e.g. "studio").
    public var core: String
    /// The terminal's address on that core (`t7`).
    public var terminal: String
    /// What the desktop tab shows for it.
    public var title: String
    /// What happened, when there is no question (`msg`); the sender leaves it out otherwise.
    public var body: String?
    /// blocked, done or error.
    public var state: String
    /// permission, question or auth (blocked only).
    public var kind: String?
    // The dialog, so Approve/Deny can check it is still the one shown (see Asked).
    public var turn: UInt64
    public var statusMs: UInt64?
    public var record: String?
    public var msg: String?
    /// What the agent asked with herdr-ask, while it stands by it (its word is then "done"):
    /// the Mac sends it so the widgets keep the agent as needing you. Older Macs leave it out.
    public var ask: String?

    public init(core: String, terminal: String, title: String, body: String? = nil, state: String, kind: String? = nil,
                turn: UInt64, statusMs: UInt64? = nil, record: String? = nil, msg: String? = nil, ask: String? = nil) {
        self.core = core
        self.terminal = terminal
        self.title = title
        self.body = body
        self.state = state
        self.kind = kind
        self.turn = turn
        self.statusMs = statusMs
        self.record = record
        self.msg = msg
        self.ask = ask
    }

    enum CodingKeys: String, CodingKey {
        case core, terminal, title, body, state, kind, turn, record, msg, ask
        case statusMs = "status_ms"
    }

    /// A note leaves out the dialog fields (`turn` among them), so for a note they're optional.
    /// For anything else they stay required: an agent push without its `turn` must fail to read
    /// (and so offer no buttons) rather than be answered against turn 0 (see `Asked`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        core = try c.decode(String.self, forKey: .core)
        title = try c.decode(String.self, forKey: .title)
        body = try c.decodeIfPresent(String.self, forKey: .body)
        state = try c.decode(String.self, forKey: .state)
        let note = state == "note"
        terminal = note ? try c.decodeIfPresent(String.self, forKey: .terminal) ?? "" : try c.decode(String.self, forKey: .terminal)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        turn = note ? try c.decodeIfPresent(UInt64.self, forKey: .turn) ?? 0 : try c.decode(UInt64.self, forKey: .turn)
        statusMs = try c.decodeIfPresent(UInt64.self, forKey: .statusMs)
        record = try c.decodeIfPresent(String.self, forKey: .record)
        msg = try c.decodeIfPresent(String.self, forKey: .msg)
        // Only the widgets use it: an unexpected shape drops the ask, never the push.
        ask = (try? c.decodeIfPresent(String.self, forKey: .ask)) ?? nil
    }

    /// A note from a Mac (`herdr-app do notify`, `herdr-ask`), not an agent's state: nothing to
    /// answer; it may name a terminal to open (`terminal` empty: none).
    public var isNote: Bool { state == "note" }

    /// The text the lock screen shows: the dialog's own question when it has one, so what
    /// the person reads is exactly what Approve is checked against.
    public var shownText: String {
        if let msg, !msg.isEmpty { return msg }
        return body ?? (isNote ? "" : "Waiting on you")
    }

    /// While the app is open: leave the system banner out for an agent waiting on you that the app
    /// already shows ("Needs you" at the top of the list, and the slide-in banner on a terminal).
    /// Done and error have no in-app pop-up, so they still show; so do notes (no place in the app)
    /// and agents the app can't show right now.
    public func quietInApp(agentShownInApp: Bool) -> Bool {
        state == "blocked" && agentShownInApp
    }

    /// The notification category: which buttons the lock screen offers. A note without a
    /// terminal has none (a tap opens the app).
    public var category: String {
        if isNote { return terminal.isEmpty ? "" : "HERDR_INFO" }
        guard state == "blocked" else { return "HERDR_INFO" }
        switch kind {
        case "permission": return "HERDR_PERMISSION"
        case "question": return "HERDR_QUESTION"
        default: return "HERDR_INFO"
        }
    }
}

/// This phone, as the Macs need to know it to send pushes: stored in the document
/// `herdr-mobile-devices` on each core, keyed by device id.
public struct DeviceRecord: Codable, Equatable, Sendable {
    /// APNs device token, hex.
    public var token: String
    /// "sandbox" (development builds) or "production" (TestFlight / App Store): a token works
    /// only against its own APNs host.
    public var environment: String
    /// The notify key's public half: ML-KEM-1024 encapsulation key, base64 (1568 bytes).
    public var notifyKey: String
    /// The app's bundle id (the APNs topic).
    public var topic: String
    public var name: String
    public var updatedMs: UInt64
    /// The Herdr Live Activity's push-to-update token, hex; absent while none runs. Optional, so
    /// old phones and old senders that don't know it are unaffected.
    public var activityToken: String?
    /// ActivityKit's push-to-start token, hex.
    public var activityStartToken: String?
    /// The push relay this phone registered with, and its send token: a Mac that finds it pushes
    /// through the relay and needs no APNs key. Absent on phones without one; `token` stays for
    /// Macs that push to APNs directly.
    public var relay: Relay?

    public struct Relay: Codable, Equatable, Sendable {
        /// The relay's base URL (`https://kelpie-push.<account>.workers.dev`).
        public var url: String
        /// Reaches this phone only, through `POST {url}/v1/push`.
        public var sendToken: String

        public init(url: String, sendToken: String) {
            self.url = url
            self.sendToken = sendToken
        }

        enum CodingKeys: String, CodingKey {
            case url
            case sendToken = "send_token"
        }
    }

    public init(token: String, environment: String, notifyKey: String, topic: String, name: String, updatedMs: UInt64,
                activityToken: String? = nil, activityStartToken: String? = nil, relay: Relay? = nil) {
        self.token = token
        self.environment = environment
        self.notifyKey = notifyKey
        self.topic = topic
        self.name = name
        self.updatedMs = updatedMs
        self.activityToken = activityToken
        self.activityStartToken = activityStartToken
        self.relay = relay
    }

    enum CodingKeys: String, CodingKey {
        case token, environment, topic, name, relay
        case notifyKey = "notify_key"
        case updatedMs = "updated_ms"
        case activityToken = "activity_token"
        case activityStartToken = "activity_start_token"
    }
}

public enum PushRegistration {
    public static let document = "herdr-mobile-devices"

    /// Writes this device's record into the devices document on a core (or, with `on`, on a
    /// machine that core reaches). Compare-and-set on the document version; retried on a race.
    /// `replacing`: older keys for this same phone (the old Herdr build's bare vendor ID), removed
    /// in the same write so the Macs don't push every alert to the phone twice.
    public static func register(_ record: DeviceRecord, deviceID: String, replacing: [String] = [], with client: some CoreCalling,
                                on machine: String? = nil) async throws {
        try await register(deviceID: deviceID, replacing: replacing, with: client, on: machine) { record }
    }

    /// The same, with the record built afresh for each attempt (after reading the document), so a
    /// retry after a race writes what's current then, not what was current when it started (a
    /// rotated relay token, say). `record` may throw to give up (the machine was removed meanwhile).
    public static func register(deviceID: String, replacing: [String] = [], with client: some CoreCalling,
                                on machine: String? = nil, record makeRecord: @Sendable () async throws -> DeviceRecord) async throws {
        for _ in 0..<3 {
            var params: [String: JSONValue] = ["name": .string(document)]
            if let machine { params["on"] = .string(machine) }
            let current = try await client.call("doc.get", params)
            let version = current["version"]?.number ?? 0
            var devices: [String: JSONValue] = [:]
            if case .object(let existing)? = current["value"] { devices = existing }
            let mine = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(try await makeRecord()))
            // Unchanged apart from the timestamp: don't rewrite the document on every connect.
            let stale = replacing.filter { $0 != deviceID && devices[$0] != nil }
            for key in stale { devices[key] = nil }
            if stale.isEmpty, let existing = devices[deviceID], case .object(var old) = existing, case .object(var new) = mine {
                old["updated_ms"] = nil
                new["updated_ms"] = nil
                if old == new { return }
            }
            devices[deviceID] = mine
            params["value"] = .object(devices)
            params["version"] = .number(version)
            do {
                _ = try await client.call("doc.set", params)
                return
            } catch RPCError.server(_, _, "conflict") {
                continue // someone else wrote it in between: read again (any other error is thrown)
            }
        }
        throw RPCError.server(code: 0, message: "\(document) kept changing; not registered")
    }

    /// Takes this phone's records (`deviceIDs`: its current key and any older ones) out of the
    /// devices document on a core (or, with `on`, on a machine that core reaches), so that machine
    /// no longer knows where to push. Compare-and-set on the document version, retried on a race,
    /// like `register`. Other phones' records stay. Returns whether anything was removed (nothing
    /// to remove writes nothing).
    @discardableResult
    public static func unregister(deviceIDs: [String], with client: some CoreCalling, on machine: String? = nil) async throws -> Bool {
        for _ in 0..<3 {
            var params: [String: JSONValue] = ["name": .string(document)]
            if let machine { params["on"] = .string(machine) }
            let current = try await client.call("doc.get", params)
            guard case .object(var devices)? = current["value"] else { return false }
            let mine = deviceIDs.filter { devices[$0] != nil }
            guard !mine.isEmpty else { return false }
            for key in mine { devices[key] = nil }
            params["value"] = .object(devices)
            params["version"] = .number(current["version"]?.number ?? 0)
            do {
                _ = try await client.call("doc.set", params)
                return true
            } catch RPCError.server(_, _, "conflict") {
                continue // someone else wrote it in between: read again (any other error is thrown)
            }
        }
        throw RPCError.server(code: 0, message: "\(document) kept changing; not unregistered")
    }
}

/// The phone's notify key: ML-KEM-1024 in the Secure Enclave, usable by the notification
/// extension without Face ID (an extension can't show it), after the first unlock since boot.
/// It only opens notification payloads; it can't reach any machine.
/// Nothing secret passes through Swift memory here: the private key never leaves the enclave,
/// and `dataRepresentation` is an enclave-wrapped blob that only this phone's enclave can use.
public enum NotifyKey {
    static let service = "com.kfiducia.kelpie.notify"
    static let account = "notify-mlkem1024-a"

    /// Makes the key if there is none. Returns its public half (raw encapsulation key).
    public static func ensure(accessGroup: String?) throws -> Data {
        if let blob = read(accessGroup: accessGroup) {
            return try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: blob).publicKey.rawRepresentation
        }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, [.privateKeyUsage], &error) else {
            throw PushSeal.SealError.badPayload
        }
        let key = try SecureEnclave.MLKEM1024.PrivateKey(accessControl: access)
        try write(key.dataRepresentation, accessGroup: accessGroup)
        // Return the key that's actually stored (a racing writer may have stored another), so the
        // Macs never get a public key whose private half isn't on the phone.
        guard let stored = read(accessGroup: accessGroup) else { throw PushSeal.SealError.badPayload }
        return try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: stored).publicKey.rawRepresentation
    }

    /// Decapsulates with the stored key (no Face ID: the key has no biometry flag).
    public static func decapsulate(_ ciphertext: Data, accessGroup: String?) throws -> SymmetricKey {
        guard let blob = read(accessGroup: accessGroup) else { throw PushSeal.SealError.badPayload }
        return try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: blob).decapsulate(ciphertext)
    }

    static func read(accessGroup: String?) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func write(_ data: Data, accessGroup: String?) throws {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        if let accessGroup { item[kSecAttrAccessGroup as String] = accessGroup }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw PushSeal.SealError.badPayload }
    }
}

/// The keychain group the app and its notification extension share (team prefix included).
public enum SharedKeychain {
    public static let group = "98HL9432XR.com.kfiducia.kelpie.shared"
}
