import CryptoKit
import Foundation

/// The push relay (`relay/`, a Cloudflare Worker): it holds the APNs keys, so a Mac can push to
/// this phone without any. The phone registers with App Attest and gets a send token that reaches
/// only this phone; it puts that token in its device record (`DeviceRecord.relay`), and the Macs
/// push through the relay with it.
///
/// Only the wire format lives here: the URL, the request bodies, the hashes App Attest signs and
/// the answers. The App Attest calls and the Keychain are the app's (`RelayRegistration`).
public enum PushRelay {
    /// The relay's address: the `kelpie-push` Worker on the kfiducia Cloudflare account
    /// (workers.dev only, no custom domain). A `REPLACE` placeholder (an override, or a fork
    /// that hasn't deployed its own) still counts as not configured.
    public static let baseURL = "https://kelpie-push.kfiducia.workers.dev"
    /// A different relay for testing (UserDefaults, a full https base URL).
    public static let overrideKey = "pushRelay.url"

    /// The relay to use, or nil when there's none yet (the placeholder, or a malformed override).
    public static func configuredURL(defaults: UserDefaults = .standard) -> URL? {
        configuredURL(override: defaults.string(forKey: overrideKey))
    }

    public static func configuredURL(override: String?) -> URL? {
        var text = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty { text = baseURL }
        while text.hasSuffix("/") { text.removeLast() }
        // The send token travels in the answers: https only, and never the placeholder.
        guard !text.contains("REPLACE"), let url = URL(string: text), url.scheme == "https",
              let host = url.host, !host.isEmpty, url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    // MARK: - Hashes App Attest signs

    /// For `attestKey`: SHA-256 of the challenge string's UTF-8, as the relay recomputes it.
    public static func clientDataHash(challenge: String) -> Data {
        Data(SHA256.hash(data: Data(challenge.utf8)))
    }

    /// For `generateAssertion`: SHA-256 of the exact request body bytes sent.
    public static func clientDataHash(body: Data) -> Data {
        Data(SHA256.hash(data: body))
    }

    // MARK: - Requests

    /// `POST /v1/challenge`: a single-use challenge, valid for 5 minutes.
    public static func challengeRequest(base: URL) -> URLRequest {
        request(base.appending(path: "v1/challenge"), body: Data("{}".utf8))
    }

    /// `POST /v1/devices` body: a new registration with its attestation.
    public struct Registration: Encodable, Equatable, Sendable {
        /// The App Attest key id, as `generateKey` returns it (already base64).
        public var keyID: String
        public var attestation: Data
        public var challenge: String
        public var apnsToken: String
        public var environment: String
        public var name: String

        public init(keyID: String, attestation: Data, challenge: String, apnsToken: String, environment: String, name: String) {
            self.keyID = keyID
            self.attestation = attestation
            self.challenge = challenge
            self.apnsToken = apnsToken
            self.environment = environment
            self.name = name
        }

        enum CodingKeys: String, CodingKey {
            case keyID = "key_id"
            case attestation, challenge, environment, name
            case apnsToken = "apns_token"
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(keyID, forKey: .keyID)
            try c.encode(attestation.base64EncodedString(), forKey: .attestation)
            try c.encode(challenge, forKey: .challenge)
            try c.encode(apnsToken, forKey: .apnsToken)
            try c.encode(environment, forKey: .environment)
            try c.encode(name, forKey: .name)
        }
    }

    public static func registerRequest(base: URL, _ registration: Registration) throws -> URLRequest {
        request(base.appending(path: "v1/devices"), body: try encoder.encode(registration))
    }

    /// What an update does to the Live Activity token: leave it, set it, or clear it (`null`).
    public enum ActivityTokenChange: Equatable, Sendable {
        case unchanged
        case set(String)
        case clear
    }

    /// `POST /v1/devices/{id}` body. Every field but the challenge is optional.
    public struct Update: Encodable, Equatable, Sendable {
        public var challenge: String
        public var apnsToken: String?
        public var activityToken: ActivityTokenChange
        public var rotate: Bool
        public var revoke: Bool
        /// Issue (or re-issue) the send token for each label: one per Mac.
        public var issueTokens: [String]?
        /// Revoke the send token for each label (`PushRelay.legacyLabel`: the original one).
        public var revokeTokens: [String]?
        /// Restart each label's 90 days (`PairingExpiry`): the phone reached that Mac.
        public var renewTokens: [String]?

        public init(challenge: String, apnsToken: String? = nil, activityToken: ActivityTokenChange = .unchanged,
                    rotate: Bool = false, revoke: Bool = false, issueTokens: [String]? = nil, revokeTokens: [String]? = nil,
                    renewTokens: [String]? = nil) {
            self.challenge = challenge
            self.apnsToken = apnsToken
            self.activityToken = activityToken
            self.rotate = rotate
            self.revoke = revoke
            self.issueTokens = issueTokens
            self.revokeTokens = revokeTokens
            self.renewTokens = renewTokens
        }

        enum CodingKeys: String, CodingKey {
            case challenge, rotate, revoke
            case apnsToken = "apns_token"
            case activityToken = "activity_token"
            case issueTokens = "issue_tokens"
            case revokeTokens = "revoke_tokens"
            case renewTokens = "renew_tokens"
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(challenge, forKey: .challenge)
            try c.encodeIfPresent(apnsToken, forKey: .apnsToken)
            switch activityToken {
            case .unchanged: break
            case .set(let token): try c.encode(token, forKey: .activityToken)
            case .clear: try c.encodeNil(forKey: .activityToken)
            }
            if rotate { try c.encode(true, forKey: .rotate) }
            if revoke { try c.encode(true, forKey: .revoke) }
            try c.encodeIfPresent(issueTokens, forKey: .issueTokens)
            try c.encodeIfPresent(revokeTokens, forKey: .revokeTokens)
            try c.encodeIfPresent(renewTokens, forKey: .renewTokens)
        }
    }

    /// The device's original send token (from registration or rotation), as a label to revoke.
    public static let legacyLabel = "legacy"
    /// The relay takes at most this many labels in one issue_tokens, revoke_tokens or renew_tokens.
    public static let maxLabelsPerUpdate = 16

    /// A fresh label for one Mac's send token: random, so the relay never learns a Mac's name.
    public static func newLabel() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// The exact bytes to sign and send: the assertion covers these, so build them once.
    public static func updateBody(_ update: Update) throws -> Data {
        try encoder.encode(update)
    }

    /// The signed update: `assertion` is `generateAssertion` over `clientDataHash(body:)` of `body`.
    public static func updateRequest(base: URL, deviceID: String, body: Data, assertion: Data) throws -> URLRequest {
        // The id is the relay's (random); keep it one path segment whatever it holds.
        // (URL.appending(path:) would re-encode the escapes, so the path is put together as text.)
        let id = deviceID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) ?? ""
        guard !id.isEmpty, let url = URL(string: base.absoluteString + "/v1/devices/" + id) else { throw RelayError(status: 0) }
        var request = request(url, body: body)
        request.setValue(assertion.base64EncodedString(), forHTTPHeaderField: "X-Herdr-Assertion")
        return request
    }

    private static func request(_ url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    // Sorted keys: the same update always makes the same bytes (tests compare them).
    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    // MARK: - Answers

    /// What the relay said no with: `{"error": kind, "message": words}` and its status.
    public struct RelayError: Error, Equatable, Sendable, CustomStringConvertible {
        public var status: Int
        /// The relay's error kind (`gone`, `rate_limited`…), when it sent one.
        public var kind: String?
        /// Seconds, from `Retry-After` on a 429.
        public var retryAfter: Int?

        public init(status: Int, kind: String? = nil, retryAfter: Int? = nil) {
            self.status = status
            self.kind = kind
            self.retryAfter = retryAfter
        }

        /// The relay doesn't know this device or didn't accept its signature: registering again
        /// (or rotating first) is the way back.
        public var deviceRejected: Bool { [401, 403, 404].contains(status) }
        public var rateLimited: Bool { status == 429 }

        /// Short and secret-free, for Diagnostics and the status line.
        public var description: String {
            if status == 0 { return "unreadable answer" }
            if rateLimited { return "rate limited" + (retryAfter.map { " (retry in \($0) s)" } ?? "") }
            return "HTTP \(status)" + (kind.map { " \($0)" } ?? "")
        }
    }

    public struct Challenge: Decodable, Equatable, Sendable {
        public var challenge: String
        public var expiresMs: UInt64?
        enum CodingKeys: String, CodingKey {
            case challenge
            case expiresMs = "expires_ms"
        }
    }

    public struct Registered: Decodable, Equatable, Sendable {
        public var deviceID: String
        public var sendToken: String
        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case sendToken = "send_token"
        }
    }

    /// The answer to an update: a new send token when it asked to rotate; one per label for
    /// `issue_tokens`; for `revoke_tokens`, whether each label existed; for `renew_tokens`, whether
    /// each was live (and is renewed). `expiresMs`: when each issued or renewed token expires, on
    /// the relay's clock (an older relay sends none).
    public struct Updated: Decodable, Equatable, Sendable {
        public var sendToken: String?
        public var sendTokens: [String: String]?
        public var revoked: [String: Bool]?
        public var renewed: [String: Bool]?
        public var expiresMs: [String: UInt64]?
        /// APNs called this phone's alert token dead and the relay deleted it: send a token again
        /// (`PushRepair`). Absent (nil) when it's fine, and from an older relay.
        public var apnsTokenDead: Bool?

        public init(sendToken: String? = nil, sendTokens: [String: String]? = nil, revoked: [String: Bool]? = nil,
                    renewed: [String: Bool]? = nil, expiresMs: [String: UInt64]? = nil, apnsTokenDead: Bool? = nil) {
            self.sendToken = sendToken
            self.sendTokens = sendTokens
            self.revoked = revoked
            self.renewed = renewed
            self.expiresMs = expiresMs
            self.apnsTokenDead = apnsTokenDead
        }

        enum CodingKeys: String, CodingKey {
            case sendToken = "send_token"
            case sendTokens = "send_tokens"
            case revoked, renewed
            case expiresMs = "expires_ms"
            case apnsTokenDead = "apns_token_dead"
        }
    }

    public static func parseChallenge(_ data: Data, _ response: URLResponse) throws -> Challenge {
        let challenge: Challenge = try parse(data, response, expecting: 200)
        guard !challenge.challenge.isEmpty else { throw RelayError(status: 0) }
        return challenge
    }

    public static func parseRegistered(_ data: Data, _ response: URLResponse) throws -> Registered {
        let registered: Registered = try parse(data, response, expecting: 201)
        guard !registered.deviceID.isEmpty, !registered.sendToken.isEmpty else { throw RelayError(status: 0) }
        return registered
    }

    public static func parseUpdated(_ data: Data, _ response: URLResponse) throws -> Updated {
        let updated: Updated = try parse(data, response, expecting: 200)
        if let token = updated.sendToken, token.isEmpty { throw RelayError(status: 0) }
        return updated
    }

    private struct ErrorBody: Decodable { var error: String? }

    private static func parse<T: Decodable>(_ data: Data, _ response: URLResponse, expecting: Int) throws -> T {
        guard let http = response as? HTTPURLResponse else { throw RelayError(status: 0) }
        guard http.statusCode == expecting else {
            let kind = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            throw RelayError(status: http.statusCode, kind: kind, retryAfter: retry)
        }
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw RelayError(status: 0) }
    }
}

/// What the phone remembers about its relay registration (the app keeps it in the Keychain,
/// this device only: the send token and the App Attest key id are in it).
public struct RelayState: Codable, Equatable, Sendable {
    /// The relay it registered with: another relay means registering again.
    public var url: String
    public var deviceID: String
    public var sendToken: String
    /// The App Attest key id (base64) whose public key the relay holds.
    public var keyID: String
    public var environment: String
    /// What the relay was last told, so only changes are sent.
    public var apnsToken: String
    public var activityToken: String?
    /// When the relay last accepted a registration or signed update from this phone (ms). The
    /// relay drops a device after 60 days without one (pushes don't count), so the phone checks in
    /// weekly. Not secret. Absent in state stored before it existed: that checks in at once.
    public var lastSyncMs: UInt64?
    /// One send token per Mac, by its `MacKey` (its core id where known, else its name; stored
    /// by name before ids and moved onto ids as they're learned): each Mac's device record carries
    /// only its own, so removing a Mac revokes just that one. Absent in state stored before it existed.
    public var machineTokens: [String: MachineToken]?
    /// The original send token (`sendToken`, label `legacy`) has been revoked at the relay. Set
    /// only when the relay confirms that revoke (never at registration): until then a Mac without
    /// its own token keeps the original one in its record.
    public var legacyRevoked: Bool?
    /// Labels chosen for Macs whose token is being issued (saved before asking the relay, so a
    /// retry re-issues the same label instead of leaving an orphan at the relay).
    public var pendingLabels: [String: String]?

    /// The original token for a Mac without its own, until it's revoked.
    public var legacyEntry: DeviceRecord.Relay? { legacyRevoked == true ? nil : entry }

    public struct MachineToken: Codable, Equatable, Sendable {
        public var label: String
        public var sendToken: String
        /// When the relay last issued or renewed this token (ms; derived from `expiresMs`, so on the
        /// relay's clock): renewals go at most about once a day (`PairingExpiry`). Absent in state
        /// stored before expiry.
        public var renewedMs: UInt64?
        /// When the relay will stop it unless it's renewed first (the relay's clock, ms).
        public var expiresMs: UInt64?
        public init(label: String, sendToken: String, renewedMs: UInt64? = nil, expiresMs: UInt64? = nil) {
            self.label = label
            self.sendToken = sendToken
            self.renewedMs = renewedMs
            self.expiresMs = expiresMs
        }
        enum CodingKeys: String, CodingKey {
            case label
            case sendToken = "send_token"
            case renewedMs = "renewed_ms"
            case expiresMs = "expires_ms"
        }
    }

    public init(url: String, deviceID: String, sendToken: String, keyID: String, environment: String,
                apnsToken: String, activityToken: String? = nil, lastSyncMs: UInt64? = nil) {
        self.url = url
        self.deviceID = deviceID
        self.sendToken = sendToken
        self.keyID = keyID
        self.environment = environment
        self.apnsToken = apnsToken
        self.activityToken = activityToken
        self.lastSyncMs = lastSyncMs
    }

    enum CodingKeys: String, CodingKey {
        case url, environment
        case lastSyncMs = "last_sync_ms"
        case machineTokens = "machine_tokens"
        case legacyRevoked = "legacy_revoked"
        case pendingLabels = "pending_labels"
        case deviceID = "device_id"
        case sendToken = "send_token"
        case keyID = "key_id"
        case apnsToken = "apns_token"
        case activityToken = "activity_token"
    }

    /// The original token as a record entry (older builds only; kept for tests and migration).
    public var entry: DeviceRecord.Relay { .init(url: url, sendToken: sendToken) }

    /// What goes in each Mac's device record: its own token, by `MacKey`.
    public var machineEntries: [String: DeviceRecord.Relay] {
        (machineTokens ?? [:]).mapValues { .init(url: url, sendToken: $0.sendToken) }
    }

    /// Whether there may be a token of this Mac's own at the relay to revoke: one it holds, or a
    /// label being issued (the answer may have been lost after the relay issued it).
    public func holdsToken(for key: String) -> Bool {
        machineTokens?[key] != nil || pendingLabels?[key] != nil
    }

    /// The relay refused to issue these Macs a token (an older relay's 400, or the 32-token cap's
    /// 409, which issue nothing): the labels created for this attempt are dropped, so removing one
    /// of them doesn't queue a revoke of a label the relay never held (they keep the shared token).
    /// `carriedOver`: Macs whose label came from an earlier attempt whose answer may have been
    /// lost. The relay may hold that token though the phone never got it, so the label stays in
    /// `pendingLabels` (`holdsToken`) and removing the Mac still queues its revoke.
    public mutating func issueDeferred(_ keys: [String], carriedOver: Set<String> = []) {
        for key in keys where !carriedOver.contains(key) { pendingLabels?[key] = nil }
    }
}

/// What to tell the relay next, given what it was last told and what the phone has now.
public enum RelayPlan: Equatable, Sendable {
    case none
    /// No registration with this relay (or for this environment): attest and register.
    case register
    /// A signed update; with nothing changed (both fields empty) it's the weekly check-in that
    /// keeps the relay from expiring the device.
    case update(apnsToken: String?, activityToken: PushRelay.ActivityTokenChange)

    /// The relay expires a device after 60 days without a signed update; check in well before.
    public static let checkInAfterMs: UInt64 = 7 * 24 * 3600 * 1000

    /// `resendAPNs`: send the APNs token even when the relay was already told it (`PushRepair`: the
    /// relay may have deleted it after APNs called it dead).
    public static func step(stored: RelayState?, url: URL, environment: String, apnsToken: String, activityToken: String?,
                            nowMs: UInt64, resendAPNs: Bool = false) -> RelayPlan {
        guard let stored, stored.url == url.absoluteString, stored.environment == environment else { return .register }
        let apns = stored.apnsToken == apnsToken && !resendAPNs ? nil : apnsToken
        let activity: PushRelay.ActivityTokenChange = switch (stored.activityToken, activityToken) {
        case let (old, new) where old == new: .unchanged
        case (_, let new?): .set(new)
        case (_, nil): .clear
        }
        if apns != nil || activity != .unchanged { return .update(apnsToken: apns, activityToken: activity) }
        return needsCheckIn(stored, nowMs: nowMs) ? .update(apnsToken: nil, activityToken: .unchanged) : .none
    }

    /// More than a week since the relay last heard from this phone (or never recorded). A clock
    /// set back counts as "just now": the next real change or a later launch catches up.
    public static func needsCheckIn(_ stored: RelayState, nowMs: UInt64) -> Bool {
        guard let last = stored.lastSyncMs else { return true }
        return nowMs > last && nowMs - last > checkInAfterMs
    }
}
