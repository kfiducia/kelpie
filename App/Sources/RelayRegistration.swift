import DeviceCheck
import Foundation
import HerdrKit
import Security

/// This phone's registration with the push relay (HerdrKit's `PushRelay`): App Attest proves to
/// the relay that it's talking to this app on a real iPhone, and the relay answers with a send
/// token that reaches this phone only. The token goes into the device record on every Mac
/// (`DeviceRecord.relay`), so they can push without an APNs key of their own.
///
/// - Registering: `generateKey`, a challenge, `attestKey` over SHA-256 of the challenge, then
///   `POST /v1/devices`.
/// - A new APNs or Live Activity token: an update signed with `generateAssertion` over SHA-256 of
///   the exact body sent, with a fresh challenge.
/// - The device id, the send token and the App Attest key id stay in the Keychain, on this device
///   only. Never in UserDefaults, never in Diagnostics.
/// Nothing here blocks connecting: a failure is a line in Diagnostics and in the machines menu,
/// and the Macs keep pushing directly where they can.
actor RelayRegistration {
    enum Status: Equatable, Sendable {
        /// The relay's address is still the placeholder (or the override is malformed).
        case notConfigured
        /// No App Attest here (the simulator, an old device).
        case unsupported
        /// No APNs token yet.
        case waiting
        case working
        case registered
        case failed(String)

        /// The machines menu's line. Never a token.
        var line: String {
            switch self {
            case .notConfigured: "Push relay: not configured"
            case .unsupported: "Push relay: not available on this device"
            case .waiting: "Push relay: waiting for notifications"
            case .working: "Push relay: registering…"
            case .registered: "Push relay: registered"
            case .failed(let why): "Push relay: error (\(why))"
            }
        }
    }

    /// What the device record should carry now, and the status line.
    struct Report: Equatable, Sendable {
        var entry: DeviceRecord.Relay?
        var status: Status
    }

    nonisolated let reports: AsyncStream<Report>
    private let continuation: AsyncStream<Report>.Continuation
    private let session = URLSession(configuration: .ephemeral)
    private let environment: String

    private var apnsToken: String?
    private var activityToken: String?
    private var name = "iPhone"
    /// What was last reported, to report only changes.
    private var reported: Report?
    private var running = false
    private var again = false
    /// Retries after a transient failure (the relay down or busy, App Attest's server unavailable).
    private var retries = 0
    private var retry: Task<Void, Never>?
    static let maxRetries = 3

    init(environment: String) {
        self.environment = environment
        (reports, continuation) = AsyncStream.makeStream(of: Report.self, bufferingPolicy: .bufferingNewest(8))
    }

    /// At launch: the registration already in the Keychain goes into the device record straight
    /// away, before the APNs token comes back.
    func start() {
        // A sync that already reported knows better (start's Task may reach the actor late).
        guard reported == nil else { return }
        guard let base = PushRelay.configuredURL() else { return report(nil, .notConfigured) }
        guard Self.attestSupported else { return report(nil, .unsupported) }
        if case .found(let state) = RelayKeychain.load(), state.url == base.absoluteString, state.environment == environment {
            report(state.entry, .waiting)
        } else {
            report(nil, .waiting)
        }
    }

    /// The app came to the front: check in if a week has passed (`RelayPlan.step` decides).
    func checkIn() {
        guard apnsToken != nil else { return }
        kick()
    }

    func apnsTokenArrived(_ token: String, name: String) {
        apnsToken = token
        self.name = name
        kick()
    }

    /// The Live Activity's push-to-update token (nil once it has ended).
    func activityTokenChanged(_ token: String?) {
        guard token != activityToken else { return }
        activityToken = token
        kick()
    }

    // One sync at a time: App Attest's counter and the relay's single-use challenges need the
    // requests in order. Anything that arrives meanwhile runs once the current one is done.
    private func kick() {
        guard !running else { again = true; return }
        running = true
        Task { await drain() }
    }

    private func drain() async {
        repeat {
            again = false
            await syncOnce()
        } while again
        running = false
    }

    private func syncOnce() async {
        guard let base = PushRelay.configuredURL() else { return report(nil, .notConfigured) }
        guard Self.attestSupported else { return report(nil, .unsupported) }
        guard let apns = apnsToken else { return }
        var current: RelayState?
        switch RelayKeychain.load() {
        case .found(let state): current = state
        case .none: current = nil
        case .unavailable(let status):
            // Locked, or a Keychain error: never register again over a registration we can't read.
            Diagnostics.note("push relay: keychain unavailable (\(status))")
            return report(reported?.entry, .failed("keychain unavailable"))
        }
        let valid = { (state: RelayState?) in state.flatMap { $0.url == base.absoluteString && $0.environment == self.environment ? $0.entry : nil } }
        do {
            // Registering is followed by an update when a Live Activity token is waiting; a
            // rejected update by registering again. A handful of steps always settles it.
            for _ in 0..<4 {
                switch RelayPlan.step(stored: current, url: base, environment: environment, apnsToken: apns, activityToken: activityToken,
                                       nowMs: Self.nowMs) {
                case .none:
                    retries = 0
                    return report(valid(current), .registered)
                case .register:
                    report(valid(current), .working)
                    current = try await register(base, apnsToken: apns)
                    Diagnostics.note("push relay: registered (\(environment))")
                    report(valid(current), .working)
                case .update(let newAPNs, let activity):
                    guard let state = current else { continue }
                    do {
                        current = try await update(base, state, apnsToken: newAPNs, activityToken: activity)
                        Diagnostics.note("push relay: updated")
                    } catch let error as PushRelay.RelayError where error.deviceRejected {
                        current = try await recover(base, state, after: error, apnsToken: newAPNs, activityToken: activity)
                    } catch let error where Self.keyIsGone(error) {
                        // A restored or reinstalled app: its App Attest key didn't come along.
                        Diagnostics.note("push relay: App Attest key gone; registering again")
                        current = forget()
                    }
                    report(valid(current), .working)
                }
            }
            report(valid(current), .failed("didn't settle"))
        } catch {
            let why = Self.describe(error)
            Diagnostics.note("push relay: \(why)")
            // A Keychain write that failed after the relay acted: what the relay holds now isn't
            // what's stored (a rotation may have killed the stored token), so offer the Macs nothing.
            report(error is RelayKeychain.KeychainError ? nil : valid(current), .failed(why))
            scheduleRetry(after: error)
        }
    }

    /// A bounded retry for failures that pass on their own; anything else waits for the next
    /// launch or token change.
    private func scheduleRetry(after error: Error) {
        guard retries < Self.maxRetries, retry == nil, let delay = Self.retryDelay(error, attempt: retries) else { return }
        retries += 1
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.retryNow()
        }
    }

    private func retryNow() {
        retry = nil
        kick()
    }

    nonisolated private static func retryDelay(_ error: Error, attempt: Int) -> Int? {
        let backoff = 30 << attempt // 30 s, 1 min, 2 min
        let relay = (error as? PushRelay.RelayError) ?? (error as? ChallengeError)?.relay
        if let relay {
            if relay.rateLimited { return max(relay.retryAfter ?? backoff, backoff) }
            return relay.status >= 500 ? backoff : nil
        }
        if error is URLError { return backoff }
        if (error as? DCError)?.code == .serverUnavailable { return backoff }
        return nil
    }

    /// The relay refused a signed update. 401: try the rotation helper once (a fresh send token,
    /// carrying the same change); if that's refused too, or the relay doesn't know the device at
    /// all, start over with a new registration.
    private func recover(_ base: URL, _ state: RelayState, after error: PushRelay.RelayError,
                         apnsToken: String?, activityToken: PushRelay.ActivityTokenChange) async throws -> RelayState? {
        if error.status == 401 {
            do {
                let rotated = try await rotate(base, state, apnsToken: apnsToken, activityToken: activityToken)
                Diagnostics.note("push relay: update refused (\(error)); rotated the send token")
                return rotated
            } catch let again as PushRelay.RelayError where again.deviceRejected {
                Diagnostics.note("push relay: rotation refused (\(again)); registering again")
            }
        } else {
            Diagnostics.note("push relay: update refused (\(error)); registering again")
        }
        return forget()
    }

    // MARK: - Requests

    private func register(_ base: URL, apnsToken: String) async throws -> RelayState {
        let keyID = try await Self.generateKey()
        let challenge = try await fetchChallenge(base)
        let attestation = try await Self.attest(keyID, clientDataHash: PushRelay.clientDataHash(challenge: challenge))
        let request = try PushRelay.registerRequest(base: base, .init(keyID: keyID, attestation: attestation, challenge: challenge,
                                                                     apnsToken: apnsToken, environment: environment, name: name))
        let (data, response) = try await session.data(for: request)
        let registered = try PushRelay.parseRegistered(data, response)
        let state = RelayState(url: base.absoluteString, deviceID: registered.deviceID, sendToken: registered.sendToken,
                               keyID: keyID, environment: environment, apnsToken: apnsToken, activityToken: nil,
                               lastSyncMs: Self.nowMs)
        try RelayKeychain.save(state)
        return state
    }

    private func update(_ base: URL, _ state: RelayState, apnsToken: String?,
                        activityToken: PushRelay.ActivityTokenChange) async throws -> RelayState {
        try await signed(base, state, .init(challenge: "", apnsToken: apnsToken, activityToken: activityToken))
    }

    /// The rotation helper: a new send token; the old one stops working at once. The change it
    /// carries (if any) goes in the same signed request.
    func rotate(_ base: URL, _ state: RelayState, apnsToken: String? = nil,
                activityToken: PushRelay.ActivityTokenChange = .unchanged) async throws -> RelayState {
        try await signed(base, state, .init(challenge: "", apnsToken: apnsToken, activityToken: activityToken, rotate: true))
    }

    private func signed(_ base: URL, _ state: RelayState, _ change: PushRelay.Update) async throws -> RelayState {
        var change = change
        change.challenge = try await fetchChallenge(base)
        // Sign exactly the bytes that are sent.
        let body = try PushRelay.updateBody(change)
        let assertion = try await Self.assertion(state.keyID, clientDataHash: PushRelay.clientDataHash(body: body))
        let request = try PushRelay.updateRequest(base: base, deviceID: state.deviceID, body: body, assertion: assertion)
        let (data, response) = try await session.data(for: request)
        let updated = try PushRelay.parseUpdated(data, response)
        var next = state
        next.lastSyncMs = Self.nowMs
        if let token = change.apnsToken { next.apnsToken = token }
        switch change.activityToken {
        case .unchanged: break
        case .set(let token): next.activityToken = token
        case .clear: next.activityToken = nil
        }
        if change.rotate {
            guard let token = updated.sendToken else { throw PushRelay.RelayError(status: 0) }
            next.sendToken = token
        }
        try RelayKeychain.save(next)
        return next
    }

    /// A challenge the relay wouldn't give out. Kept apart from RelayError on purpose: a 403 or
    /// 404 here (a proxy page, a Worker mid-deploy) says nothing about this device, so it must
    /// never lead to rotating or forgetting a good registration.
    struct ChallengeError: Error { var relay: PushRelay.RelayError }

    private func fetchChallenge(_ base: URL) async throws -> String {
        let (data, response) = try await session.data(for: PushRelay.challengeRequest(base: base))
        do { return try PushRelay.parseChallenge(data, response).challenge }
        catch let error as PushRelay.RelayError { throw ChallengeError(relay: error) }
    }

    private func forget() -> RelayState? {
        RelayKeychain.delete()
        return nil
    }

    private func report(_ entry: DeviceRecord.Relay?, _ status: Status) {
        let next = Report(entry: entry, status: status)
        guard next != reported else { return }
        reported = next
        continuation.yield(next)
    }

    nonisolated private static var nowMs: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    // MARK: - App Attest

    // A fresh `shared` each call: the service object never crosses into the actor.
    nonisolated private static var attestSupported: Bool { DCAppAttestService.shared.isSupported }

    nonisolated private static func generateKey() async throws -> String {
        try await DCAppAttestService.shared.generateKey()
    }

    nonisolated private static func attest(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
    }

    nonisolated private static func assertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash)
    }

    nonisolated private static func keyIsGone(_ error: Error) -> Bool {
        (error as? DCError)?.code == .invalidKey
    }

    /// Short and secret-free: no URLs (they hold the device id), no bodies.
    nonisolated private static func describe(_ error: Error) -> String {
        switch error {
        case let error as PushRelay.RelayError: error.description
        case let error as ChallengeError: "challenge: \(error.relay)"
        case let error as DCError: "App Attest error \(error.code.rawValue)"
        case let error as URLError: "network error \(error.code.rawValue)"
        case let error as RelayKeychain.KeychainError: "keychain error \(error.status)"
        default: "error \(type(of: error))"
        }
    }
}

/// The relay registration in the Keychain: one item, this device only, readable after the first
/// unlock since boot. It's in this app's own access group (its application identifier), not the
/// group shared with the notification extension, which has no use for the send token.
enum RelayKeychain {
    private static let service = "com.kfiducia.kelpie.relay"
    private static let account = "device-v1"
    private static let group = "98HL9432XR.com.kfiducia.kelpie"

    struct KeychainError: Error { var status: OSStatus }

    enum Loaded {
        case found(RelayState)
        case none
        /// Locked, or another Keychain error: not the same as "none".
        case unavailable(OSStatus)
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: group,
        ]
    }

    static func load() -> Loaded {
        var query = query
        query[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return .none }
        guard status == errSecSuccess, let data = out as? Data else { return .unavailable(status) }
        // Unreadable (an older format): as good as none; registering again replaces it.
        guard let state = try? JSONDecoder().decode(RelayState.self, from: data) else { return .none }
        return .found(state)
    }

    static func save(_ state: RelayState) throws {
        let data = try JSONEncoder().encode(state)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
