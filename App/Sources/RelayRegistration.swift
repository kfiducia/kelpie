import DeviceCheck
import Foundation
import HerdrKit
import Security

/// This phone's registration with the push relay (HerdrKit's `PushRelay`): App Attest proves to
/// the relay that it's talking to this app on a real iPhone, and the relay answers with a send
/// token that reaches this phone only. Each Mac gets its own labelled send token (`issue_tokens`),
/// which goes into that Mac's device record only (`DeviceRecord.relay`), so it can push without an
/// APNs key of its own; removing a Mac revokes just its token (`revoke_tokens`). A Mac that doesn't
/// have its own yet gets the registration's original token (label `legacy`), which is revoked only
/// once every Mac that ever held it has its own (the app's check).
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

    /// What the device record should carry now, and the status line. Macs are named by `MacKey`
    /// (their core id where known, else their name).
    struct Report: Equatable, Sendable {
        /// Each Mac's own send token, by `MacKey`.
        var tokens: [String: DeviceRecord.Relay] = [:]
        /// When each of those expires unless this phone reaches that Mac first (`PairingExpiry`),
        /// where known.
        var expiry: [String: UInt64] = [:]
        /// The original token, for a Mac that doesn't have its own yet, until it's revoked.
        var legacy: DeviceRecord.Relay?
        /// Removed Macs whose token the relay hasn't confirmed revoked yet (still retrying).
        var revoking: [String] = []
        /// Removed Macs whose own token the relay confirmed revoked.
        var revoked: [String] = []
        /// Removed Macs whose token couldn't be revoked (this phone can't sign for it any more): it
        /// stays live until the relay expires the registration.
        var revokeFailed: [String] = []
        /// Revoking the shared token failed the same way: it stays live.
        var sharedRevokeFailed = false
        /// When the revoke lists above were read (ms). A report that only changes the status keeps
        /// the time its lists were read.
        var atMs: UInt64 = 0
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

    /// Asks iOS for the APNs token again (`registerForRemoteNotifications`); it comes back through
    /// `apnsTokenArrived`.
    private let requestAPNsToken: @MainActor @Sendable () -> Void
    /// Send the APNs token in the next sync even if the relay was told it before (`PushRepair`).
    private var resendAPNs = false

    init(environment: String, requestAPNsToken: @escaping @MainActor @Sendable () -> Void = {}) {
        self.environment = environment
        self.requestAPNsToken = requestAPNsToken
        (reports, continuation) = AsyncStream.makeStream(of: Report.self, bufferingPolicy: .bufferingNewest(8))
    }

    // MARK: - Missed-push self-repair (`PushRepair`)

    /// When a repair last went through (the relay accepted the re-sent token), one per kind of
    /// evidence: each has its own limit (`PushRepair.decide`).
    static let lastRepairKey = "pushRepair.lastMs"
    static let lastDeadRepairKey = "pushRepair.lastDeadMs"
    nonisolated private static func time(_ key: String) -> UInt64? {
        (UserDefaults.standard.object(forKey: key) as? NSNumber)?.uint64Value
    }
    nonisolated private static var lastRepairMs: UInt64? { time(lastRepairKey) }
    nonisolated private static var lastDeadRepairMs: UInt64? { time(lastDeadRepairKey) }
    /// The repair under way (`PushRepair.Attempt`): its time is recorded once the relay has the
    /// token; a failed sync drops it without one, so later evidence can start another.
    private var repair = PushRepair.Attempt()

    /// The relay accepted the APNs token (an update or rotation carrying it, or a registration).
    private func repairSent() {
        guard let reason = repair.sent() else { return }
        let key = reason == .relayReportedDead ? Self.lastDeadRepairKey : Self.lastRepairKey
        UserDefaults.standard.set(NSNumber(value: Self.nowMs), forKey: key)
        Diagnostics.note("push: re-registered this phone's push token with the relay (\(reason))")
    }

    /// The sync failed before the relay had the token: drop the repair without a time, so the next
    /// evidence (or the retry's own) can start one. The token is still re-sent on the next sync.
    private func repairFailed() {
        guard let reason = repair.failed() else { return }
        Diagnostics.note("push: couldn't re-register the push token with the relay (\(reason)); will try again")
    }

    /// On connecting: agents waiting on the person, and when the phone was away. Repairs when
    /// `PushRepair.decide` says alerts went missing (at most once a week). Needs an APNs token
    /// (notifications allowed) and this relay.
    func checkMissedAlerts(waiting: [PushRepair.Waiting], awayFromMs: UInt64?, backAtMs: UInt64) {
        guard apnsToken != nil, PushRelay.configuredURL() != nil, Self.attestSupported else { return }
        let evidence = PushRepair.Evidence(waiting: waiting, lastAlertMs: PushRepair.AlertLog().lastMs, awayFromMs: awayFromMs, backAtMs: backAtMs)
        guard let reason = PushRepair.decide(evidence, lastRepairMs: Self.lastRepairMs, lastDeadRepairMs: Self.lastDeadRepairMs, nowMs: Self.nowMs)
        else { return }
        startRepair(reason)
    }

    /// The relay said APNs refused this phone's token (and deleted it).
    private func relayReportedDead() {
        guard let reason = PushRepair.decide(.init(relaySaysDead: true, backAtMs: Self.nowMs), lastRepairMs: Self.lastRepairMs,
                                             lastDeadRepairMs: Self.lastDeadRepairMs, nowMs: Self.nowMs) else {
            Diagnostics.note("push relay: the relay says APNs refused this phone's token; re-registered it less than a day ago, so not again yet")
            return
        }
        startRepair(reason)
    }

    /// Asks iOS for the token and sends it to the relay again, whatever was sent before. The next
    /// sync sends the token already in hand at once; the one iOS gives back follows if it differs.
    private func startRepair(_ reason: PushRepair.Reason) {
        // One at a time: a repair already waiting to go through covers this one.
        guard repair.start(reason) else {
            Diagnostics.note("push: \(reason); a push token repair is already under way, so not starting another")
            return
        }
        resendAPNs = true
        Diagnostics.note("push: \(reason); asking iOS for the push token again and re-registering it")
        let request = requestAPNsToken
        Task { @MainActor in request() }
        kick()
    }

    /// At launch: the registration already in the Keychain goes into the device record straight
    /// away, before the APNs token comes back.
    func start() {
        // A sync that already reported knows better (start's Task may reach the actor late).
        guard reported == nil else { return }
        guard let base = PushRelay.configuredURL() else { return noRelay(.notConfigured) }
        guard Self.attestSupported else { return noRelay(.unsupported) }
        if case .found(let state) = RelayKeychain.load(), state.url == base.absoluteString, state.environment == environment {
            report(state, .waiting)
        } else {
            report(nil, .waiting)
        }
        // A revoke left over from a removal needs no APNs token: run it now.
        if revokesDue { kick() }
    }

    /// The app came to the front: check in if a week has passed (`RelayPlan.step` decides).
    func checkIn() {
        guard apnsToken != nil || revokesDue else { return }
        kick()
    }

    func apnsTokenArrived(_ token: String, name: String) {
        apnsToken = token
        self.name = name
        kick()
    }

    /// Machines (by core name) that need a send token of their own: issued in the next sync, then
    /// reported, and the app writes each into that machine's record (until then it keeps the
    /// original token, while that isn't revoked).
    private var wanted: Set<String> = []
    /// Machines whose token the relay refused to issue this launch (an older relay: 400; the
    /// 32-token cap: 409): not asked again before the next launch. They keep the original token.
    private var issueDeferred: Set<String> = []
    /// Revokes the relay refused with 400 this launch (an older relay): retried next launch.
    private var revokeDeferred: Set<String> = []
    /// Macs this phone reached (connected and got their `hello`, or wrote their record through a
    /// hub) whose token may be due a renewal (`PairingExpiry.toRenew` decides, in the sync).
    private var reachedMacs: Set<String> = []
    /// The relay refused `renew_tokens` with 400 this launch (an older relay): not asked again
    /// before the next launch.
    private var renewDeferred = false

    /// This phone just reached these Macs (by `MacKey`): renew their tokens, at most about once a
    /// day each, so their alerts don't stop after 90 days. Only a real connection calls this,
    /// never a Mac's own push.
    func reached(_ machines: Set<String>) {
        guard !renewDeferred, !machines.isEmpty else { return }
        reachedMacs.formUnion(machines)
        kick()
    }

    /// `adopting`: tokens kept under a Mac's name before its core id was known move onto its id key
    /// first (`MacKey.migration`), so a Mac keeps the token its record already carries.
    func wantTokens(for machines: Set<String>, adopting: [String: String] = [:]) {
        adopt(adopting)
        let new = machines.subtracting(wanted).subtracting(issueDeferred)
        guard !new.isEmpty else { return }
        wanted.formUnion(new)
        kick()
    }

    /// Machines were removed (or no machine on the phone reaches them any more): revoke their send
    /// tokens at the relay; the other Macs keep theirs. This talks to the relay alone: it never
    /// waits on reaching that Mac or any other. Remembered by core name in UserDefaults (as the
    /// removed-machines list already is; never a token or label) until the relay confirms, so it
    /// survives a relaunch and is retried. The Keychain is only touched inside the sync.
    /// `aliases`: a removed Mac's id key and the name its token may still be kept under
    /// (`RemovalPlan.aliases`). The token is moved onto the id first where it can be; whatever key
    /// still holds it (the name, when that move couldn't happen) is revoked, never dropped.
    /// Returns the keys a revoke was actually queued under.
    @discardableResult
    func revokeTokens(for machines: [String], aliases: [String: String] = [:]) -> [String] {
        adopt(Dictionary(aliases.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first }))
        // Queued only when there is a registration whose token for that Mac could be revoked;
        // otherwise there's nothing at the relay to stop, and a queued revoke would never clear.
        guard let base = PushRelay.configuredURL(), Self.attestSupported else {
            Diagnostics.note("push relay: no relay; no send token to revoke for \(machines.joined(separator: ", "))")
            return []
        }
        let holds: ((String) -> Bool)?
        switch RelayKeychain.load() {
        case .found(let state) where state.url == base.absoluteString && state.environment == environment:
            holds = { state.holdsToken(for: $0) }
        case .unavailable:
            // Locked: can't tell yet, so queue them all (aliases too); the sync sorts it out once
            // it can read.
            holds = nil
        default:
            Diagnostics.note("push relay: no relay registration; no send token to revoke for \(machines.joined(separator: ", "))")
            return []
        }
        let (holding, never) = Unpair.revokeQueue(machines, aliases: aliases, holds: holds)
        for machine in never {
            wanted.remove(machine)
            Diagnostics.note("push relay: \(machine) never got a send token of its own; it can still push with the shared " +
                             "(original) token until that's retired, once every remaining Mac has its own")
        }
        for machine in holding {
            // Never capped: a dropped entry would leave that Mac's token live.
            if !Self.pendingRevokes.contains(machine) { Self.pendingRevokes.append(machine) }
            wanted.remove(machine)
            Diagnostics.note("push relay: revoking \(machine)'s send token")
        }
        kick()
        return holding
    }

    /// Moves per-Mac tokens and labels kept under a name onto the Mac's id key (`MacKey.adopt`),
    /// with the revoke lists naming them. The labels go along unchanged: the relay only ever sees
    /// random labels, and a Mac's record carries only its token, so nothing changes outside the
    /// phone. Returns the names left over (the id key already had a token).
    /// Key moves asked for while a sync is running, applied before the next one (`MacKey.Moves`).
    private var moves = MacKey.Moves()

    private func adopt(_ mapping: [String: String]) {
        guard !mapping.isEmpty else { return }
        let now = moves.request(mapping, busy: running)
        if now.isEmpty {
            // Held: the running sync's saves would undo it. Another pass applies it first.
            again = true
            return
        }
        applyMoves(now)
    }

    private func applyMoves(_ mapping: [String: String]) {
        guard let (moved, state) = Self.adoptStored(mapping, environment: environment) else { return }
        wanted = MacKey.rekey(wanted, moved)
        reachedMacs = MacKey.rekey(reachedMacs, moved)
        issueDeferred = MacKey.rekey(issueDeferred, moved)
        revokeDeferred = MacKey.rekey(revokeDeferred, moved)
        if let state { report(state, reported?.status ?? .waiting) }
    }

    /// At launch, before anything can queue or cancel a revoke: the stored tokens and the
    /// persisted revoke lists move onto id keys together (`adoptStored`), so neither is left under
    /// a key the other no longer uses. With the Keychain locked nothing moves (both stay by name).
    nonisolated static func adoptAtLaunch(_ mapping: [String: String], environment: String) {
        _ = adoptStored(mapping, environment: environment)
    }

    /// The stored half of `adopt`: tokens and labels, then the persisted revoke lists, only by the
    /// names that actually moved. nil when nothing could be read or saved (nothing changed). The
    /// state is returned when its tokens changed.
    nonisolated private static func adoptStored(_ mapping: [String: String], environment: String) -> (moved: [String: String], state: RelayState?)? {
        guard !mapping.isEmpty, let base = PushRelay.configuredURL(), case .found(var state) = RelayKeychain.load(),
              state.url == base.absoluteString, state.environment == environment else { return nil }
        let (tokens, pending, moved, _) = MacKey.adopt(tokens: state.machineTokens ?? [:], pending: state.pendingLabels ?? [:], mapping)
        let changed = tokens != (state.machineTokens ?? [:]) || pending != (state.pendingLabels ?? [:])
        if changed {
            state.machineTokens = tokens
            state.pendingLabels = pending
            do { try RelayKeychain.save(state) } catch {
                Diagnostics.note("push relay: couldn't save the tokens moved onto core ids (\(describe(error)))")
                return nil
            }
            Diagnostics.note("push relay: kept \(moved.count) send token(s) under their Macs' core ids")
        }
        let pendingNow = MacKey.rekey(pendingRevokes, moved)
        if pendingNow != pendingRevokes { pendingRevokes = pendingNow }
        let confirmedNow = MacKey.rekey(revokedConfirmed, moved)
        if confirmedNow != revokedConfirmed { revokedConfirmed = confirmedNow }
        let failedNow = MacKey.rekey(revokeFailed, moved)
        if failedNow != revokeFailed { revokeFailed = failedNow }
        return (moved, changed ? state : nil)
    }

    /// No relay to talk to (not configured, or App Attest unsupported): nothing can be revoked
    /// there, so nothing stays queued, and the menu doesn't say "still revoking" forever.
    private func noRelay(_ status: Status) {
        Self.pendingRevokes = []
        Self.legacyRevokeWanted = false
        report(nil, status)
    }

    private var revokesDue: Bool { !Self.pendingRevokes.isEmpty || Self.legacyRevokeWanted }

    /// A removed machine was added back: stop revoking its token (if the revoke already went
    /// through, it's issued a new one when its record is next written).
    func cancelRevoke(for machine: String) {
        Self.revokedConfirmed.removeAll { $0 == machine }
        Self.revokeFailed.removeAll { $0 == machine }
        guard Self.pendingRevokes.contains(machine) else { return }
        Self.pendingRevokes.removeAll { $0 == machine }
        revokeDeferred.remove(machine)
        Diagnostics.note("push relay: \(machine) was added back; not revoking its send token")
        if let base = PushRelay.configuredURL(), case .found(let state) = RelayKeychain.load(),
           state.url == base.absoluteString, state.environment == environment {
            report(state, reported?.status ?? .waiting)
        }
    }

    /// Every Mac that ever held the original (`legacy`) token now has its own: it can go.
    /// Only the app's check that every Mac has its own token calls this, never a removal: until
    /// then some Mac may still depend on the original token.
    func revokeLegacy() {
        guard !Self.legacyRevokeWanted else { return }
        Self.legacyRevokeWanted = true
        kick()
    }

    static let pendingRevokesKey = "pushRelay.pendingRevokes"
    nonisolated private static var pendingRevokes: [String] {
        get { UserDefaults.standard.stringArray(forKey: pendingRevokesKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: pendingRevokesKey) }
    }

    /// What the relay last answered for each removed Mac's revoke, kept across launches for the
    /// machines menu: confirmed, or refused for good (never shown as confirmed).
    nonisolated private static var revokedConfirmed: [String] {
        get { UserDefaults.standard.stringArray(forKey: "pushRelay.revokedConfirmed") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "pushRelay.revokedConfirmed") }
    }
    nonisolated private static var revokeFailed: [String] {
        get { UserDefaults.standard.stringArray(forKey: "pushRelay.revokeFailed") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "pushRelay.revokeFailed") }
    }
    nonisolated private static var legacyRevokeFailed: Bool {
        get { UserDefaults.standard.bool(forKey: "pushRelay.legacyRevokeFailed") }
        set { UserDefaults.standard.set(newValue, forKey: "pushRelay.legacyRevokeFailed") }
    }

    static let legacyRevokeKey = "pushRelay.revokeLegacy"
    nonisolated private static var legacyRevokeWanted: Bool {
        get { UserDefaults.standard.bool(forKey: legacyRevokeKey) }
        set { UserDefaults.standard.set(newValue, forKey: legacyRevokeKey) }
    }

    /// The revoke lists above, together (`Unpair.RevokeLists`). Only what changed is written back.
    nonisolated private static var revokeLists: Unpair.RevokeLists {
        get {
            .init(pending: pendingRevokes, confirmed: revokedConfirmed, failed: revokeFailed, legacyWanted: legacyRevokeWanted,
                  legacyFailed: legacyRevokeFailed)
        }
        set {
            if newValue.pending != pendingRevokes { pendingRevokes = newValue.pending }
            if newValue.confirmed != revokedConfirmed { revokedConfirmed = newValue.confirmed }
            if newValue.failed != revokeFailed { revokeFailed = newValue.failed }
            if newValue.legacyWanted != legacyRevokeWanted { legacyRevokeWanted = newValue.legacyWanted }
            if newValue.legacyFailed != legacyRevokeFailed { legacyRevokeFailed = newValue.legacyFailed }
        }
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
            // Between syncs nothing holds a loaded state: moves asked for meanwhile go in now.
            let held = moves.take()
            if !held.isEmpty { applyMoves(held) }
            await syncOnce()
        } while again
        running = false
    }

    private func syncOnce() async {
        guard let base = PushRelay.configuredURL() else { return noRelay(.notConfigured) }
        guard Self.attestSupported else { return noRelay(.unsupported) }
        let revoking = revokesDue
        guard apnsToken != nil || revoking else { return }
        var current: RelayState?
        switch RelayKeychain.load() {
        case .found(let state): current = state
        case .none: current = nil
        case .unavailable(let status):
            // Locked, or a Keychain error: never register again over a registration we can't read.
            Diagnostics.note("push relay: keychain unavailable (\(status))")
            return reportStatus(.failed("keychain unavailable"))
        }
        let valid = { (state: RelayState?) -> RelayState? in
            guard let state, state.url == base.absoluteString, state.environment == self.environment else { return nil }
            return state
        }
        do {
            // Revokes first, and without waiting for an APNs token: a removed Mac's token dies now.
            // Failures stay pending and never stop the sync (registration, check-in) below.
            // A 404 there (the relay deleted this registration) forgets it: registered again below.
            if revoking, let state = current {
                current = await revokePending(base, state)
            } else if current == nil {
                // Nothing registered: nothing to revoke.
                Self.pendingRevokes = []
                Self.legacyRevokeWanted = false
            }
            // No APNs token yet: nothing to register or update with. Hand the Macs what there is.
            guard let apns = apnsToken else { return report(valid(current), .waiting) }
            // Registering is followed by an update when a Live Activity token is waiting; a
            // rejected update by registering again. A handful of steps always settles it.
            for _ in 0..<4 {
                switch RelayPlan.step(stored: current, url: base, environment: environment, apnsToken: apns, activityToken: activityToken,
                                       nowMs: Self.nowMs, resendAPNs: resendAPNs) {
                case .none:
                    // Renewals first: a token the relay no longer has (expired) is issued afresh below.
                    // Either may find the registration gone (404) or refused (401): then it's
                    // recovered like a plain update's, and the next step registers again if needed.
                    if let state = current, !reachedMacs.isEmpty {
                        let renewed = try await renewReached(base, state)
                        current = renewed.state
                        if renewed.recovered { report(valid(current), .working); continue }
                    }
                    if let state = current, !wanted.isEmpty {
                        let issued = try await issueWanted(base, state)
                        current = issued.state
                        if issued.recovered { report(valid(current), .working); continue }
                    }
                    retries = 0
                    return report(valid(current), .registered)
                case .register:
                    report(valid(current), .working)
                    current = try await register(base, apnsToken: apns)
                    resendAPNs = false // registering sent it
                    repairSent()
                    Diagnostics.note("push relay: registered (\(environment))")
                    report(valid(current), .working)
                case .update(let newAPNs, let activity):
                    guard let state = current else { continue }
                    do {
                        current = try await update(base, state, apnsToken: newAPNs, activityToken: activity)
                        if newAPNs != nil { resendAPNs = false }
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
            repairFailed()
        } catch {
            let why = Self.describe(error)
            Diagnostics.note("push relay: \(why)")
            repairFailed()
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

    /// Issue and revoke failures retry on their own budget (30 s, 1 min, 2 min, then at the next
    /// launch or return to the front), so they never reset or use up the registration's.
    private var tokenRetries = 0
    private var tokenRetry: Task<Void, Never>?

    private func scheduleTokenRetry() {
        guard tokenRetries < Self.maxRetries, tokenRetry == nil else { return }
        let delay = 30 << tokenRetries
        tokenRetries += 1
        tokenRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.tokenRetryNow()
        }
    }

    private func tokenRetryNow() {
        tokenRetry = nil
        kick()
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

    /// Revokes what removals asked for (in batches the relay accepts), then, once the app says
    /// every Mac has its own token, the original `legacy` one. Never throws: whatever fails stays
    /// pending for the next sync or launch, and the rest of the sync goes on.
    /// - 200: a Mac is confirmed only where the relay says its label existed (`revoked[label]`);
    ///   one it never held (its issue was refused, so it kept the shared token) isn't.
    /// - 404: the relay deleted this registration (the operator's revoke, or 60 days without a
    ///   check-in), so its tokens are dead already; it's forgotten (nil) and registered again.
    /// - 401/403, or the App Attest key is gone: this phone can't revoke it; it lives until the
    ///   relay expires the registration (60 days without a check-in). Said plainly.
    /// - 400: an older relay without per-Mac tokens: kept, retried next launch.
    /// - anything else: kept, retried (with the usual bounded backoff).
    private func revokePending(_ base: URL, _ state: RelayState) async -> RelayState? {
        guard state.url == base.absoluteString, state.environment == environment else {
            // Stored for another relay or environment: this phone can't sign there, so the revokes
            // can't be sent. Said plainly (the menu shows them as failed), never dropped silently.
            dropQueuedRevokes()
            return state
        }
        var state = state
        // Each removed Mac's label: its token's, or the one being issued to it.
        var work: [(machine: String?, label: String)] = []
        for machine in Self.pendingRevokes where !revokeDeferred.contains(machine) {
            if let label = state.machineTokens?[machine]?.label ?? state.pendingLabels?[machine] {
                work.append((machine, label))
            } else {
                Self.pendingRevokes.removeAll { $0 == machine } // it never got one
            }
        }
        if Self.legacyRevokeWanted, !revokeDeferred.contains(PushRelay.legacyLabel) {
            if state.legacyRevoked == true { Self.legacyRevokeWanted = false } else { work.append((nil, PushRelay.legacyLabel)) }
        }
        var start = 0
        while start < work.count {
            let batch = Array(work[start..<min(start + PushRelay.maxLabelsPerUpdate, work.count)])
            start += batch.count
            let names = batch.map { $0.machine ?? "the original token" }.joined(separator: ", ")
            let answer: PushRelay.Updated
            do {
                let sent = try await send(base, state, .init(challenge: "", revokeTokens: batch.map(\.label)))
                state = sent.0
                answer = sent.1
                tokenRetries = 0
            } catch {
                let relay = error as? PushRelay.RelayError
                switch Unpair.tokenFailure(.revoke, status: relay?.status, kind: relay?.kind, keyGone: Self.keyIsGone(error)) {
                case .registrationGone:
                    return relayDeleted("revoking \(names)")
                case .notRevocable, .recover: // (`.recover` is never a revoke's answer)
                    // Not confirmed: nothing is marked revoked, and the tokens stay as they were
                    // (a Mac on the shared token keeps it, since it still works). Not retried.
                    Diagnostics.note("push relay: couldn't revoke the send token of \(names) (\(Self.describe(error))): " +
                                     "it stays live until the relay expires this registration (about 60 days without a check-in)")
                    Self.revokeLists.refused(batch)
                case .notNow:
                    for item in batch { revokeDeferred.insert(item.machine ?? PushRelay.legacyLabel) }
                    Diagnostics.note("push relay: the relay refused to revoke \(names) (\(Self.describe(error)); an older relay?). Trying again next launch")
                case .retry:
                    Diagnostics.note("push relay: couldn't reach the relay to revoke \(names) (\(Self.describe(error))); retrying")
                    scheduleTokenRetry()
                }
                continue
            }
            Self.revokeLists.answered(batch, revoked: answer.revoked)
            for item in batch {
                if let machine = item.machine {
                    // Revoked, or never held by the relay: either way nothing of it is left there.
                    state.machineTokens?[machine] = nil
                    state.pendingLabels?[machine] = nil
                    if answer.revoked?[item.label] != true {
                        Diagnostics.note("push relay: the relay held no send token of \(machine)'s own (it kept the shared one)")
                    }
                } else {
                    state.legacyRevoked = true
                }
            }
            Diagnostics.note("push relay: revoked the send token of \(names)")
            do { try RelayKeychain.save(state) } catch {
                Diagnostics.note("push relay: couldn't save after revoking (\(Self.describe(error)))")
            }
        }
        return state
    }

    /// The relay answered 404 to a signed call: it deleted this registration (the operator's
    /// revoke, or 60 days without a check-in), so every token it held is dead and any queued
    /// revoke is done. Forgets it; the sync registers again. `what`: the call's subject, for the note.
    private func relayDeleted(_ what: String) -> RelayState? {
        Diagnostics.note("push relay: the relay no longer knows this registration (\(what)); its send tokens are dead. Registering again")
        RelayKeychain.delete()
        Self.revokeLists.registrationDeleted()
        revokeDeferred = []
        issueDeferred = []
        renewDeferred = false
        return nil
    }

    /// Renews the tokens of the Macs this phone reached (`PairingExpiry.toRenew`), in batches. A
    /// token the relay no longer has (expired after 90 days, or unknown) is dropped and its Mac
    /// issued a fresh one (`issueWanted`, right after). A failure keeps the Macs for the token
    /// retry; an older relay (400) isn't asked again this launch. The registration gone (404) or
    /// its signature refused (401/403, the App Attest key gone) is recovered as a plain update's
    /// is (`recovered`: nil means forgotten, registered again next); only that recovery throws.
    private func renewReached(_ base: URL, _ state: RelayState) async throws -> (state: RelayState?, recovered: Bool) {
        var state = state
        let skip = Set(Self.pendingRevokes).union(Self.revokeFailed)
        let due = PairingExpiry.toRenew(reached: reachedMacs, tokens: state.machineTokens ?? [:], excluding: skip, nowMs: Self.nowMs)
        reachedMacs = []
        guard !renewDeferred else { return (state, false) }
        var start = 0
        while start < due.count {
            let batch = Array(due[start..<min(start + PushRelay.maxLabelsPerUpdate, due.count)])
            var labels: [String: String] = [:]
            for machine in batch { labels[machine] = state.machineTokens?[machine]?.label }
            do {
                let (next, answer) = try await send(base, state, .init(challenge: "", renewTokens: batch.compactMap { labels[$0] }))
                let (renewed, reissue) = PairingExpiry.applyRenewal(next, labels: labels, answer: answer, nowMs: Self.nowMs)
                state = renewed
                wanted.formUnion(reissue)
                issueDeferred.subtract(reissue)
                try RelayKeychain.save(state)
                tokenRetries = 0
                if !reissue.isEmpty {
                    Diagnostics.note("push relay: the send token of \(reissue.joined(separator: ", ")) had expired; issuing a fresh one")
                }
                Diagnostics.note("push relay: renewed the send token of \(batch.filter { !reissue.contains($0) }.count) Mac(s)")
            } catch {
                let relay = error as? PushRelay.RelayError
                switch Unpair.tokenFailure(.renew, status: relay?.status, kind: relay?.kind, keyGone: Self.keyIsGone(error)) {
                case .registrationGone:
                    return (relayDeleted("renewing send tokens"), true)
                case .recover, .notRevocable:
                    // Renewed after the recovery, on the registration it leaves.
                    reachedMacs.formUnion(due[start...])
                    return (try await recoverFrom(error, base, state, doing: "renewing send tokens"), true)
                case .notNow:
                    renewDeferred = true
                    Diagnostics.note("push relay: the relay refused to renew send tokens (\(Self.describe(error)); an older relay?). Trying again next launch")
                case .retry:
                    reachedMacs.formUnion(due[start...])
                    Diagnostics.note("push relay: couldn't renew send tokens (\(Self.describe(error))); retrying")
                    scheduleTokenRetry()
                }
                break
            }
            start += batch.count
        }
        return (state, false)
    }

    /// A renew or issue the relay refused the signature of (401/403), or whose App Attest key is
    /// gone: the plain update's recovery (`recover`: rotate once on 401, else forget and register
    /// again; a gone key forgets at once).
    private func recoverFrom(_ error: Error, _ base: URL, _ state: RelayState, doing what: String) async throws -> RelayState? {
        guard let relay = error as? PushRelay.RelayError else {
            Diagnostics.note("push relay: App Attest key gone while \(what); registering again")
            return forget()
        }
        Diagnostics.note("push relay: \(what) refused (\(relay))")
        return try await recover(base, state, after: relay, apnsToken: nil, activityToken: .unchanged)
    }

    /// Issues a send token for each Mac that wants one, in batches, under a random label each (so
    /// the relay never learns a Mac's name). The label is saved in the Keychain before asking, and
    /// a retry re-issues the same label, so a lost answer leaves no orphan at the relay. A Mac
    /// that doesn't get one keeps the original token in its record. The registration gone or
    /// refused is recovered as in `renewReached` (only that recovery throws).
    private func issueWanted(_ base: URL, _ state: RelayState) async throws -> (state: RelayState?, recovered: Bool) {
        var state = state
        let machines = wanted.subtracting(issueDeferred).filter { state.machineTokens?[$0] == nil }.sorted()
        var start = 0
        while start < machines.count {
            let batch = Array(machines[start..<min(start + PushRelay.maxLabelsPerUpdate, machines.count)])
            start += batch.count
            var labels: [String: String] = [:]
            let carriedOver = Set(batch.filter { state.pendingLabels?[$0] != nil })
            for machine in batch { labels[machine] = state.pendingLabels?[machine] ?? PushRelay.newLabel() }
            state.pendingLabels = (state.pendingLabels ?? [:]).merging(labels) { $1 }
            do {
                try RelayKeychain.save(state)
                let (next, answer) = try await send(base, state, .init(challenge: "", issueTokens: batch.map { labels[$0]! }))
                state = next
                var tokens = state.machineTokens ?? [:]
                for machine in batch {
                    guard let label = labels[machine], let token = answer.sendTokens?[label] else { continue }
                    let times = PairingExpiry.confirmed(expiresMs: answer.expiresMs?[label], nowMs: Self.nowMs)
                    tokens[machine] = .init(label: label, sendToken: token, renewedMs: times.renewedMs, expiresMs: times.expiresMs)
                    state.pendingLabels?[machine] = nil
                    wanted.remove(machine)
                }
                state.machineTokens = tokens
                try RelayKeychain.save(state)
                tokenRetries = 0
                Diagnostics.note("push relay: issued own send tokens to \(batch.joined(separator: ", "))")
            } catch {
                let relay = error as? PushRelay.RelayError
                switch Unpair.tokenFailure(.issue, status: relay?.status, kind: relay?.kind, keyGone: Self.keyIsGone(error)) {
                case .registrationGone:
                    return (relayDeleted("issuing send tokens"), true)
                case .recover, .notRevocable:
                    // `wanted` keeps these Macs: issued after the recovery.
                    return (try await recoverFrom(error, base, state, doing: "issuing send tokens"), true)
                case .notNow:
                    // An older relay (400 bad_request) or the cap (409), which issue nothing: these
                    // Macs keep the original token, and their labels go, so removing one doesn't
                    // queue a revoke of a label the relay never held.
                    issueDeferred.formUnion(batch)
                    wanted.subtract(batch)
                    state.issueDeferred(batch, carriedOver: carriedOver)
                    do { try RelayKeychain.save(state) } catch {
                        Diagnostics.note("push relay: couldn't save after a refused issue (\(Self.describe(error)))")
                    }
                    Diagnostics.note("push relay: no own send token for \(batch.joined(separator: ", ")) (\(Self.describe(error))); they keep the shared one")
                case .retry:
                    Diagnostics.note("push relay: couldn't issue send tokens (\(Self.describe(error))); retrying. Macs keep the shared token meanwhile")
                    scheduleTokenRetry()
                    return (state, false)
                }
            }
        }
        return (state, false)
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
        var state = RelayState(url: base.absoluteString, deviceID: registered.deviceID, sendToken: registered.sendToken,
                               keyID: keyID, environment: environment, apnsToken: apnsToken, activityToken: nil,
                               lastSyncMs: Self.nowMs)
        // Its original token goes in the record of any Mac that doesn't have its own token yet, and
        // is revoked only once every Mac has its own (the app's check), never here. Revokes queued
        // for the old registration mean nothing to this one (it has no labels yet, and a stale
        // "revoke legacy" would kill this registration's fresh token).
        dropQueuedRevokes()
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
        let (next, _) = try await send(base, state, change)
        try RelayKeychain.save(next)
        return next
    }

    /// One signed update; the state it leaves (not saved: the caller saves it, with whatever the
    /// answer adds) and the answer.
    private func send(_ base: URL, _ state: RelayState, _ change: PushRelay.Update) async throws -> (RelayState, PushRelay.Updated) {
        var change = change
        change.challenge = try await fetchChallenge(base)
        // Sign exactly the bytes that are sent.
        let body = try PushRelay.updateBody(change)
        let assertion = try await Self.assertion(state.keyID, clientDataHash: PushRelay.clientDataHash(body: body))
        let request = try PushRelay.updateRequest(base: base, deviceID: state.deviceID, body: body, assertion: assertion)
        let (data, response) = try await session.data(for: request)
        let updated = try PushRelay.parseUpdated(data, response)
        // Whichever path carried the token (an update, the rotation `recover` tries): it went through.
        if change.apnsToken != nil { repairSent() }
        // Not for an update that just sent the token: the flag is the state from before it.
        if updated.apnsTokenDead == true, change.apnsToken == nil, !resendAPNs { relayReportedDead() }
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
        return (next, updated)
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

    /// The registration they belonged to is gone (replaced or forgotten): this phone can't sign
    /// for it any more, so its revokes can't be sent. Said plainly.
    private func dropQueuedRevokes() {
        let queued = Self.revokeLists.registrationLost()
        if !queued.isEmpty {
            Diagnostics.note("push relay: couldn't revoke the send token of \(queued.joined(separator: ", ")) before the registration was " +
                             "replaced: it stays live until the relay expires the old registration (about 60 days without a check-in)")
        }
        revokeDeferred = []
    }

    private func forget() -> RelayState? {
        RelayKeychain.delete()
        // Nothing left to revoke from (see `register`).
        dropQueuedRevokes()
        issueDeferred = []
        renewDeferred = false
        return nil
    }

    /// Reports what the device records should carry from `state` (nil: nothing).
    private func report(_ state: RelayState?, _ status: Status) {
        var next = Report(status: status)
        if let state {
            let revoking = Set(Self.pendingRevokes).union(Self.revokeFailed)
            next.tokens = state.machineEntries.filter { !revoking.contains($0.key) }
            next.expiry = (state.machineTokens ?? [:]).filter { !revoking.contains($0.key) }.compactMapValues(PairingExpiry.expiry(of:))
            next.legacy = state.legacyEntry
        }
        next.revoking = Self.pendingRevokes
        next.revoked = Self.revokedConfirmed
        next.revokeFailed = Self.revokeFailed
        next.sharedRevokeFailed = Self.legacyRevokeFailed
        next.atMs = Self.nowMs
        publish(next)
    }

    /// The same tokens as last reported, with a new status.
    private func reportStatus(_ status: Status) {
        var next = reported ?? Report(status: status)
        next.status = status
        publish(next)
    }

    private func publish(_ next: Report) {
        // Only a change of content is published (not a newer read of the same lists).
        var a = next
        a.atMs = 0
        var b = reported
        b?.atMs = 0
        guard a != b else { return }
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
