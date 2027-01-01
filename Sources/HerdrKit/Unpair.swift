import Foundation

/// The decisions behind removing a machine from the phone, kept free of app types so they can be
/// tested on their own (the app's `AppModel.remove` and `RelayRegistration` act on them).
public enum Unpair {
    /// What to do about a removed machine's core name.
    public enum CoreDecision: Equatable, Sendable {
        /// Remember it as removed: its send token is revoked, and registering through other
        /// machines takes this phone's record out there instead of writing to it.
        case remove(String)
        /// The same core is still on the phone under another address (LAN and Tailscale): keep its
        /// record and its token. `sure`: the core ids agree; otherwise one of them isn't known, and
        /// it may be another Mac with the same name (which can't be told apart without an id).
        case stillListed(String, sure: Bool = true)
        /// Never heard its core name (never connected): nothing to go on. Guessing could revoke or
        /// skip the wrong machine, so don't.
        case unknown
    }

    /// `knownCores`: each machine's core name as its own `hello` last said it (host to name).
    /// `remaining`: the hosts still on the phone after the removal. `knownIDs`: each machine's core
    /// id, where known (host to id). Another address with the same id is the same Mac (even under
    /// a new name); with the same name and a different known id, it's another Mac, and removing
    /// this one leaves it alone. With an id unknown on either side, the same name counts as the
    /// same Mac, as before ids.
    public static func coreDecision(removing host: String, knownCores: [String: String], knownIDs: [String: String] = [:],
                                    remaining: [String]) -> CoreDecision {
        guard let core = knownCores[host], !core.isEmpty else { return .unknown }
        let id = MacKey.realID(knownIDs[host])
        var unsure = false
        for other in remaining where other != host {
            let otherID = MacKey.realID(knownIDs[other])
            if let id, let otherID {
                if id == otherID { return .stillListed(knownCores[other] ?? core) }
            } else if knownCores[other] == core {
                unsure = true
            }
        }
        return unsure ? .stillListed(core, sure: false) : .remove(core)
    }

    /// The plain line for removing a Mac that another one on the phone shares a name with, when
    /// one of their core ids isn't known: it can't be told apart, so it's treated as the same Mac.
    public static func unsureLine(_ core: String) -> String {
        "Removed this \(core) from the phone, but another Mac on it is also named \(core) and Kelpie doesn't know " +
            "both their core ids, so it can't tell them apart: it kept the alert token and push record they may share. " +
            "Update herdr-core on both, or remove the other one too."
    }

    /// Splits the machines a core reaches (`machine.list` names) into those to register on and
    /// removed ones to take this phone's record out of.
    public static func split(reached: [String], removed: Set<String>) -> (register: [String], unregister: [String]) {
        (reached.filter { !removed.contains($0) }, reached.filter { removed.contains($0) })
    }

    /// The signed token calls a sync makes besides plain updates.
    public enum TokenCall: Sendable {
        case revoke, renew, issue
    }

    /// What a failed `revoke_tokens`, `renew_tokens` or `issue_tokens` means.
    public enum TokenFailure: Equatable, Sendable {
        /// 404: the relay deleted this phone's registration (the operator's revoke, or 60 days
        /// without a check-in). Every token it held is dead already, so a queued revoke is done;
        /// the stored registration is forgotten and the next pass registers again, as a plain
        /// update's 404 does.
        case registrationGone
        /// A renew or issue whose signature the relay refused (401/403), or whose App Attest key is
        /// gone: the plain update's way back (`deviceRejected`): rotate once on 401, else register again.
        case recover
        /// A revoke the relay refused the signature of (401/403), or whose App Attest key is gone:
        /// this phone can't revoke it; it lives until the relay expires the device (60 days idle).
        case notRevocable
        /// The relay doesn't take this request: an older relay without per-Mac tokens (400
        /// `bad_request`), or for an issue the 32-token cap (409). Not again before the next launch.
        case notNow
        /// Anything else (network, 5xx, rate limit, a used challenge): try again.
        case retry
    }

    public static func tokenFailure(_ call: TokenCall, status: Int?, kind: String? = nil, keyGone: Bool) -> TokenFailure {
        if keyGone { return call == .revoke ? .notRevocable : .recover }
        switch status {
        case 404: return .registrationGone
        case 401, 403: return call == .revoke ? .notRevocable : .recover
        case 400 where olderRelay(status: status, kind: kind): return .notNow
        case 409 where call == .issue: return .notNow
        default: return .retry // 400 bad_challenge / bad_assertion included: a fresh request may pass
        }
    }

    /// The removed Macs' revokes, as kept across launches (by `MacKey`, never a token or label),
    /// and what happens to them when the relay answers or the registration goes.
    public struct RevokeLists: Equatable, Sendable {
        /// Queued, not answered yet.
        public var pending: [String]
        /// The relay confirmed the Mac's own token is revoked (or deleted the whole registration).
        public var confirmed: [String]
        /// Couldn't be revoked: the token stays live until the relay expires the registration.
        public var failed: [String]
        /// The original (`legacy`) token is to be revoked.
        public var legacyWanted: Bool
        /// Revoking the original token failed the same way.
        public var legacyFailed: Bool

        public init(pending: [String] = [], confirmed: [String] = [], failed: [String] = [], legacyWanted: Bool = false,
                    legacyFailed: Bool = false) {
            self.pending = pending
            self.confirmed = confirmed
            self.failed = failed
            self.legacyWanted = legacyWanted
            self.legacyFailed = legacyFailed
        }

        /// The relay answered a batch of `revoke_tokens` (`machine` nil: the original token). A Mac
        /// is confirmed only where the relay says its label existed and is revoked now
        /// (`revoked[label] == true`). A label the relay never held (its issue was refused, so the
        /// Mac kept the shared token) leaves every list: the menu then says it never had its own
        /// (`RevokeState.sharedOnly`), not that the relay blocks it.
        public mutating func answered(_ batch: [(machine: String?, label: String)], revoked: [String: Bool]?) {
            for item in batch {
                guard let machine = item.machine else {
                    // The relay always revokes the original token.
                    legacyWanted = false
                    legacyFailed = false
                    continue
                }
                pending.removeAll { $0 == machine }
                failed.removeAll { $0 == machine }
                if revoked?[item.label] == true {
                    if !confirmed.contains(machine) { confirmed.append(machine) }
                } else {
                    confirmed.removeAll { $0 == machine }
                }
            }
        }

        /// The relay refused to let this phone revoke them (`notRevocable`): never shown as confirmed.
        public mutating func refused(_ batch: [(machine: String?, label: String)]) {
            for item in batch {
                guard let machine = item.machine else {
                    legacyWanted = false
                    legacyFailed = true
                    continue
                }
                pending.removeAll { $0 == machine }
                if !failed.contains(machine) { failed.append(machine) }
                confirmed.removeAll { $0 == machine }
            }
        }

        /// The relay deleted the registration (404): every token it held is dead, so every queued
        /// revoke is done.
        public mutating func registrationDeleted() {
            for machine in pending where !confirmed.contains(machine) { confirmed.append(machine) }
            failed.removeAll { pending.contains($0) }
            pending = []
            legacyWanted = false
            legacyFailed = false
        }

        /// The registration the queued revokes were for can't be signed for any more (replaced,
        /// forgotten, or stored for another relay or environment): they can't be sent, and the
        /// tokens stay live until the relay expires it, so they're failed, never silently dropped.
        /// Returns what was queued, for the note.
        @discardableResult
        public mutating func registrationLost() -> [String] {
            let queued = pending + (legacyWanted ? ["the shared token"] : [])
            for machine in pending where !failed.contains(machine) { failed.append(machine) }
            pending = []
            legacyWanted = false
            legacyFailed = false // a new registration has a new shared token
            return queued
        }
    }

    /// A 400 `bad_request` is the relay not knowing a field (an older relay without per-Mac
    /// tokens). Its other 400s (`bad_challenge`, `bad_assertion`: a used challenge, a stale
    /// counter) are about this one request, and a fresh one may pass.
    public static func olderRelay(status: Int?, kind: String?) -> Bool {
        status == 400 && kind == "bad_request"
    }

    /// What removing a machine does. `revoke` (the relay tokens to revoke, by `MacKey`) depends
    /// only on what the phone knows, never on whether that Mac or any other can be reached: the
    /// revoke talks to the relay alone. `deleteRecord` is the best-effort extra that needs a Mac.
    public struct RemovalPlan: Equatable, Sendable {
        public var revoke: [String]
        public var deleteRecord: Bool
        /// No Mac is left on the phone: the shared (original) token has nobody left to serve, so
        /// it's revoked now (the every-Mac-has-its-own check can't pass with no Macs).
        public var revokeLegacy: Bool = false
        /// Macs remain: re-run the check that retires the shared token (the removed Mac may have
        /// been the last one without a token of its own).
        public var recheckLegacy: Bool = false
        /// The removed Mac's id key and the name its token may still be kept under from before its
        /// id was known (`id:<id> → name`): the token is revoked under whichever holds it (moved
        /// onto the id first where it can be). Empty when another Mac shares the name
        /// (`sharedName`): that token may be in its record too, so it's left alone.
        public var aliases: [String: String] = [:]
        /// Another Mac on the phone or a hub shares the removed Mac's name, so a token kept under
        /// that name isn't moved or revoked here: the orphan check retires it once nothing uses it.
        public var sharedName: String?
        public init(revoke: [String], deleteRecord: Bool, revokeLegacy: Bool = false, recheckLegacy: Bool = false,
                    aliases: [String: String] = [:], sharedName: String? = nil) {
            self.revoke = revoke
            self.deleteRecord = deleteRecord
            self.revokeLegacy = revokeLegacy
            self.recheckLegacy = recheckLegacy
            self.aliases = aliases
            self.sharedName = sharedName
        }
    }

    /// Whether a Mac other than the removed one (`who`) goes by its name: one left on the phone
    /// (`remaining`: each one's name and id), or a hub's entry whose name or host is that name and
    /// that isn't confirmed to be `who` (`Unlink.corroborated`: its id, or the address the phone
    /// used). An entry with nothing to tell it by counts, as in `MacKey.migration`.
    /// `hubs`: each hub's entries (one list per hub). The entries record cleanup takes for the
    /// removed Mac there (`Unlink.recordPlan`) are its own, not another Mac's.
    public static func nameShared(by who: Unlink.Identity, remaining: [(name: String, id: String?)], hubs: [[Unlink.Entry]]) -> Bool {
        let mine = MacKey.realID(who.id)
        if remaining.contains(where: { $0.name == who.core && (mine == nil || MacKey.realID($0.id) != mine) }) { return true }
        return hubs.contains { hub in
            let own = Set(Unlink.recordPlan(hub, who).names)
            return hub.contains { e in
                guard e.name == who.core || e.host == who.core, !own.contains(e.name) else { return false }
                if let mine, let theirs = MacKey.realID(e.id) { return theirs != mine }
                return !Unlink.corroborated(e, who)
            }
        }
    }

    /// The keys a hub's entries reach for the orphan check: only entries registration would write
    /// to (`Unlink.registerable`), so a removed Mac's own entry never keeps a token under its name
    /// alive.
    public static func reachedKeys(_ entries: [Unlink.Entry], removed: [Unlink.Identity]) -> Set<String> {
        let names = Set(Unlink.registerable(entries, removed: removed))
        return Set(entries.filter { names.contains($0.name) }.map(Unlink.key))
    }

    /// Which keys to queue a revoke under. `holds`: whether the registration holds a token (or a
    /// label being issued) under a key; nil when it can't be read (the Keychain locked), and then
    /// everything is queued (the sync drops what has nothing). A key with nothing whose alias name
    /// holds one is revoked under the name, never dropped. `never`: keys with nothing under them
    /// or their alias.
    public static func revokeQueue(_ keys: [String], aliases: [String: String], holds: ((String) -> Bool)?) -> (queue: [String], never: [String]) {
        var queue: [String] = []
        var never: [String] = []
        func add(_ k: String) { if !queue.contains(k) { queue.append(k) } }
        for key in keys {
            let alias = aliases[key]
            guard let holds else {
                add(key)
                if let alias { add(alias) }
                continue
            }
            var any = false
            if holds(key) { add(key); any = true }
            if let alias, holds(alias) { add(alias); any = true }
            if !any { never.append(key) }
        }
        return (queue, never)
    }

    /// `sharedName`: whether another Mac goes by the removed one's name (`nameShared`).
    public static func removalPlan(removing host: String, knownCores: [String: String], knownIDs: [String: String] = [:],
                                   remaining: [String], connected: Bool, sharedName: Bool = false) -> RemovalPlan {
        let decision = coreDecision(removing: host, knownCores: knownCores, knownIDs: knownIDs, remaining: remaining)
        var plan = switch decision {
        case .remove(let core):
            RemovalPlan(revoke: [MacKey.of(name: core, id: knownIDs[host])], deleteRecord: connected)
        case .stillListed: RemovalPlan(revoke: [], deleteRecord: false)
        // Its core name was never learned, but a live connection reaches its own devices
        // document without one (no `on`).
        case .unknown: RemovalPlan(revoke: [], deleteRecord: connected)
        }
        if case .remove(let core) = decision, let key = plan.revoke.first, MacKey.isIDKey(key) {
            if sharedName { plan.sharedName = core } else { plan.aliases = [key: core] }
        }
        if remaining.isEmpty {
            plan.revokeLegacy = true
        } else if case .stillListed = decision {
            // The same Mac is still on the phone: nothing changes for the shared token.
        } else {
            plan.recheckLegacy = true
        }
        return plan
    }

    /// Which relay token a Mac's device record carries: its own when it has one, else the
    /// registration's original (`legacy`) token while that isn't revoked, so a Mac is never left
    /// without one because issuing its own failed (an older relay's 400, the 32 cap, network).
    public enum RelayChoice: Equatable, Sendable {
        case own(DeviceRecord.Relay)
        /// The token kept under the Mac's name (`name`) before its id was known, not moved yet:
        /// already in its record, but not its own by id (so it doesn't count toward retiring the
        /// shared token, and keeps that name reached for the orphan check).
        case named(String, DeviceRecord.Relay)
        case legacy(DeviceRecord.Relay)
        case none

        public var relay: DeviceRecord.Relay? {
            switch self {
            case .own(let r), .named(_, let r), .legacy(let r): r
            case .none: nil
            }
        }
    }

    /// `name`: the key the Mac's token was kept under before its id was known, while it hasn't
    /// moved yet (the migration waits for every hub's list): that token was already in its record.
    public static func relayChoice(for core: String?, name: String? = nil, own: [String: DeviceRecord.Relay],
                                   legacy: DeviceRecord.Relay?) -> RelayChoice {
        if let core, let mine = own[core] { return .own(mine) }
        if let core, MacKey.isIDKey(core), let name, name != core, let mine = own[name] { return .named(name, mine) }
        if let legacy { return .legacy(legacy) }
        return .none
    }

    /// Whether the original token can go: every machine on the phone has a known core name whose
    /// record now carries its own token (`given`); every machine any of them lists (`listed`, nil
    /// when some machine on the phone hasn't answered `machine.list` on its current connection) got
    /// its own too, so a sleeping Mac an older build wrote the original token to holds it back; and
    /// no Mac that was ever written a record carrying the original token (`holders`, persisted
    /// across launches) still has it.
    /// `seeded`: the holders were seeded from a full pass (every hub answered) on an earlier launch
    /// than this one, so on the first launch of this build the shared token is never revoked: an
    /// older build may have written it anywhere.
    public static func legacyCanGo(cores: [String?], given: Set<String>, listed: Set<String>?, holders: Set<String>,
                                   seeded: Bool = true) -> Bool {
        guard seeded, let listed, listed.isSubset(of: given) else { return false }
        return holders.isEmpty && everyMachineHasItsOwnToken(cores: cores, given: given)
    }

    /// Where a removed Mac's relay token stands, as the relay last answered.
    public enum RevokeState: Equatable, Sendable {
        /// The relay confirmed its own token is revoked (or the relay no longer knows the device).
        case confirmed
        /// Its own token's revoke is queued and being retried.
        case pending
        /// The relay refused the revoke and this phone can't sign it (401/403, App Attest key gone):
        /// the token stays live until the relay expires the registration.
        case failed
        /// It never had a token of its own: only the shared one, if any.
        case sharedOnly
    }

    public static func revokeState(of core: String, confirmed: Set<String>, pending: Set<String>, failed: Set<String>) -> RevokeState {
        if failed.contains(core) { return .failed }
        if pending.contains(core) { return .pending }
        if confirmed.contains(core) { return .confirmed }
        return .sharedOnly
    }

    /// What the machines menu says about a removed Mac the phone couldn't reach to delete its
    /// record. Never more reassuring than the relay's last answer: only a confirmed revoke of its
    /// own token says its relay alerts are blocked.
    /// `sharedName`: a token it may hold was left unrevoked because another Mac goes by that name
    /// (`Identity.sharedToken`); `stillUsed`: a Mac on the phone or a hub still uses that token's
    /// key, so the orphan check won't retire it.
    public static func removedLine(_ core: String, _ state: RevokeState, sharedTokenLive: Bool, sharedName: String? = nil,
                                   stillUsed: Bool = false) -> String {
        let start = "Couldn't reach \(core) to delete its record. "
        let apns = " If it has its own APNs key, it can still push that way until one of your Macs reaches it."
        if let name = sharedName {
            let retire = stillUsed
                ? " Another Mac named \(name) still uses it, so it isn't retired while that Mac is on this phone or on one of your Macs' lists."
                : " This phone retires it once no Mac uses it (after about a week)."
            return start + "It may still push through the relay with a token it shares with another Mac named \(name) until that token is retired." +
                retire + apns
        }
        switch state {
        case .confirmed:
            return start + "The relay confirmed its token is revoked, so it can't push through the relay." + apns
        case .pending:
            return start + "It can still push through the relay until the relay confirms its token is revoked (retrying)." + apns
        case .failed:
            return start + "Its relay token couldn't be revoked, so it can still push through the relay until the relay " +
                "expires this phone's registration (about 60 days without a check-in)." + apns
        case .sharedOnly:
            return start + (sharedTokenLive
                ? "It never had a relay token of its own, so it can still push with the shared token until that's retired (once every remaining Mac has its own)."
                : "It only ever had the shared relay token, which is retired, so it can't push through the relay.") + apns
        }
    }

    /// The first full pass of this build (every machine on the phone answered `machine.list`):
    /// every Mac listed or on the phone may hold a record an older build wrote with the shared
    /// token, unless its own token was already written this launch.
    public static func seedHolders(_ holders: Set<String>, listed: Set<String>, cores: Set<String>, ownWritten: Set<String>) -> Set<String> {
        holders.union(listed.union(cores).subtracting(ownWritten))
    }

    /// A core whose token no machine on the phone reached, with when it was first missed and on
    /// how many launches.
    public struct Absence: Codable, Equatable, Sendable {
        public var sinceMs: UInt64
        public var launches: Int
        public init(sinceMs: UInt64, launches: Int) {
            self.sinceMs = sinceMs
            self.launches = launches
        }
    }

    public static let orphanLaunches = 3
    public static let orphanAgeMs: UInt64 = 7 * 24 * 3600 * 1000

    /// One launch's check for tokens no machine on the phone reaches any more. Call at most once
    /// per launch, only when every machine on the phone answered `machine.list`. A core is pruned
    /// (its token revoked) only after it was missing on `orphanLaunches` separate launches spread
    /// over at least `orphanAgeMs`, so a hub that briefly lists it differently can't cost a live
    /// Mac its token. Reached cores, and cores no longer holding a token, are forgotten.
    public static func orphanCheck(previous: [String: Absence], held: Set<String>, reached: Set<String>,
                                   alreadyRevoking: Set<String>, nowMs: UInt64) -> (absences: [String: Absence], prune: Set<String>) {
        var next: [String: Absence] = [:]
        var prune: Set<String> = []
        for core in held.subtracting(reached).subtracting(alreadyRevoking) {
            var absence = previous[core] ?? Absence(sinceMs: nowMs, launches: 0)
            absence.launches += 1
            if absence.launches >= orphanLaunches && nowMs >= absence.sinceMs + orphanAgeMs {
                prune.insert(core)
            } else {
                next[core] = absence
            }
        }
        return (next, prune)
    }

    /// Whether every machine on the phone has been given its own send token, so the original
    /// `legacy` token that older builds wrote everywhere can be revoked. `given`: core names that
    /// have one. `cores`: the core names of the machines on the phone (nil: not known yet).
    public static func everyMachineHasItsOwnToken(cores: [String?], given: Set<String>) -> Bool {
        !cores.isEmpty && cores.allSatisfy { $0.map(given.contains) ?? false }
    }
}
