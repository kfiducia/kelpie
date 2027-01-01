import Foundation

/// The decisions behind "also unlink it from my other Macs" when a Mac is removed from the phone,
/// kept free of app types so they can be tested on their own (`AppModel.remove` acts on them).
///
/// herdr-core cores that have added each other trust each other fully (any linked core can read
/// every `doc.*` and run `machine.exec`), so a removed Mac still linked to the phone's other Macs
/// could keep reaching the phone through them. Unlinking calls herdr-core's `machine.rm` on each
/// remaining Mac the phone is connected to. `machine.rm` takes the name that core gave the machine
/// (`machine`, not the removed core's own name) and `ssh_only`, and answers `{"removed": name}`;
/// it runs on the core the call reaches (it has no `on`), so it can only be asked of Macs the phone
/// is connected to. It only makes that core forget the machine: the removed Mac keeps any machines
/// it added itself, and a Herdr network member stays one (removing a member revokes it for the
/// whole network, which is never done from here).
public enum Unlink {
    /// One entry of a core's `machine.list`.
    public struct Entry: Equatable, Sendable {
        /// What that core calls the machine: the name `machine.rm` takes.
        public var name: String
        /// What the machine's core calls itself (its `hello` name), when the hub says.
        public var host: String
        /// How the hub reaches it: an ssh target (`user@host:port`), a command, or `net:<key>`.
        public var target: String = ""
        /// The machine's core's permanent id (its `hello` `core.id`), when the hub says.
        public var id: String
        /// A member of the person's Herdr network rather than an SSH machine this core added.
        public var network: Bool
        /// This SSH entry hides a network member with the same core: removing the entry leaves
        /// the member, so the machine stays reachable there.
        public var shadowsNetwork: Bool
        /// A Herdr network entry of any kind: a member, an SSH entry shadowing one, or an
        /// inbound-only member herdr-core lists as `net:<key>`.
        public var networkish: Bool { network || shadowsNetwork || id.hasPrefix("net:") }
        public init(name: String, host: String = "", id: String = "", target: String = "", network: Bool = false,
                    shadowsNetwork: Bool = false) {
            self.name = name
            self.host = host
            self.target = target
            self.id = id
            self.network = network
            self.shadowsNetwork = shadowsNetwork
        }
    }

    /// The entries of a `machine.list` answer.
    public static func entries(machineList: JSONValue?) -> [Entry] {
        guard case .array(let list)? = machineList?["machines"] else { return [] }
        return list.compactMap { m in
            guard let name = m["name"]?.string, !name.isEmpty else { return nil }
            let shadows = m["shadows_network"]?.string.map { !$0.isEmpty } ?? false
            return Entry(name: name, host: m["host"]?.string ?? "", id: m["id"]?.string ?? "",
                         target: m["target"]?.string ?? "", network: m["network"] == .bool(true), shadowsNetwork: shadows)
        }
    }

    /// The removed Mac, as the phone knew it.
    public struct Identity: Codable, Equatable, Sendable {
        /// Its core name (its `hello` `core.name`).
        public var core: String
        /// Its core's permanent id (its `hello` `core.id`), when the phone recorded it.
        public var id: String?
        /// The address the phone reached it at (`MachineAddress.host`), to corroborate a match by
        /// name when the id isn't known.
        public var address: String?
        /// Keys other than `key` its relay revoke was queued under at removal (the name its token
        /// was kept under before its id was known): adding it back cancels exactly these.
        public var aliases: [String]?
        /// The name of a token it may still hold, left unrevoked at removal because another Mac
        /// goes by the same name and may carry it too (`RemovalPlan.sharedName`).
        public var sharedToken: String?
        /// Aliases whose revoke the relay has settled (confirmed, or refused for good): no longer
        /// cancelled on add-back, but still where the menu reads what the relay said.
        public var settled: [String]?
        /// Which removal this is (a fresh value each time it's removed): a late answer about an
        /// earlier removal never changes a later one.
        public var removal: String?
        /// When the relay registration answered that each alias's revoke was queued (ms): only a
        /// relay report read after that can settle it.
        public var queuedAt: [String: UInt64]?
        public init(core: String, id: String? = nil, address: String? = nil, aliases: [String]? = nil, sharedToken: String? = nil,
                    settled: [String]? = nil, removal: String? = nil, queuedAt: [String: UInt64]? = nil) {
            self.queuedAt = queuedAt
            self.core = core
            self.id = id
            self.address = address
            self.aliases = aliases
            self.sharedToken = sharedToken
            self.settled = settled
            self.removal = removal
        }
        /// Where the menu looks for what the relay said about its revoke.
        public var statusKeys: [String] { revokeKeys + (settled ?? []).filter { !revokeKeys.contains($0) } }

        /// Its aliases whose revoke has settled move to `settled`: the key is in `settledKeys`
        /// (revoked, or refused for good, and not pending) in a report read at `reportAtMs`, after
        /// this removal's revoke under it was queued. An alias with no recorded queue time (not
        /// answered yet, or from an older build) never settles here, nor does an older
        /// confirmation of the same key from an earlier removal.
        public func settling(_ settledKeys: Set<String>, reportAtMs: UInt64) -> Identity {
            let done = (aliases ?? []).filter { a in
                guard settledKeys.contains(a), let at = queuedAt?[a] else { return false }
                return reportAtMs > at
            }
            guard !done.isEmpty else { return self }
            var out = self
            let left = (aliases ?? []).filter { !done.contains($0) }
            out.aliases = left.isEmpty ? nil : left
            out.settled = (settled ?? []) + done.filter { !(settled ?? []).contains($0) }
            return out
        }

        /// The removal's identity, filling in what only `offer` (the unlink dialog's) knew.
        public func merged(with offer: Identity) -> Identity {
            var out = self
            if !knowsID, offer.knowsID { out.id = offer.id }
            if (address ?? "").isEmpty, let a = offer.address, !a.isEmpty { out.address = a }
            return out
        }

        /// Whether an unlink offered as `offer` is for this removal: the same real id when both
        /// are known (even under another name), otherwise `sameMac(as:)`.
        public func confirms(_ offer: Identity) -> Bool {
            if knowsID, offer.knowsID { return id == offer.id }
            return offer.sameMac(as: self)
        }
        /// Every key a revoke for it was queued under.
        public var revokeKeys: [String] { [key] + (aliases ?? []).filter { $0 != key } }
        /// The same Mac as `other` for confirming an unlink offered before its removal: the same
        /// name, and the same id where both are known (an id learned while the dialog was open
        /// doesn't make it another Mac).
        public func sameMac(as other: Identity) -> Bool {
            core == other.core && Unlink.sameMac(removed: self, connectingID: other.id)
        }
        public var knowsID: Bool { MacKey.realID(id) != nil }
        /// Removed before ids were recorded: neither id nor address was.
        var legacy: Bool { !knowsID && (address ?? "").isEmpty }
        /// The key its removal state is kept under (`MacKey`): its id when known, else its name.
        public var key: String { MacKey.of(name: core, id: id) }
    }

    /// The entries that may be the removed Mac. An entry carrying an id matches only by it (when
    /// the phone knows the removed Mac's id); an entry without one (an older herdr-core, or not
    /// learned yet), or any entry when the phone doesn't know the id, matches by the Mac's own name
    /// (`host`, learned by the hub from its `hello`), falling back to the hub's name for it only
    /// when the hub doesn't say the host. Both the push-record cleanup and unlinking start from
    /// these; a name match is only a guess (two Macs can share a hostname) until `corroborated`.
    public static func candidates(_ entries: [Entry], _ who: Identity) -> [Entry] {
        entries.filter { e in
            if who.knowsID, !e.id.isEmpty { return e.id == who.id }
            return e.host.isEmpty ? e.name == who.core : e.host == who.core
        }
    }

    /// Whether a candidate is surely the removed Mac: the same core id, or (no id to compare) the
    /// hub reaches it at the address the phone used.
    public static func corroborated(_ e: Entry, _ who: Identity) -> Bool {
        if who.knowsID, !e.id.isEmpty { return e.id == who.id }
        let address = hostPart(who.address ?? "")
        return !address.isEmpty && hostPart(e.target) == address
    }

    /// Where to delete this phone's push record through one hub (`doc.set` with `on`).
    public struct RecordPlan: Equatable, Sendable {
        /// Confirmed entries (`corroborated`): the record is deleted only there.
        public var names: [String]
        /// Some entry may be it but none is confirmed: nothing is deleted, and the menu says it
        /// couldn't be sure (the person can still "Unlink now anyway").
        public var unsure: Bool
    }

    /// Deleting is low risk (it's this phone's own record), so it's looser than unlinking:
    /// - confirmed candidates (id or address match);
    /// - else, where no id can be compared, an unambiguous match: exactly one SSH entry on that hub
    ///   whose name or host is the removed Mac's core name (and whose id doesn't rule it out);
    /// - a Mac removed before this build (neither id nor address recorded): exactly the rule it
    ///   had then, the hub's name for the entry equal to its core name.
    public static func recordPlan(_ entries: [Entry], _ who: Identity) -> RecordPlan {
        if who.legacy { return RecordPlan(names: entries.filter { $0.name == who.core }.map(\.name), unsure: false) }
        let sure = candidates(entries, who).filter { corroborated($0, who) }
        if !sure.isEmpty { return RecordPlan(names: sure.map(\.name), unsure: false) }
        let loose = looseMatches(entries, who)
        if loose.count == 1 { return RecordPlan(names: [loose[0].name], unsure: false) }
        return RecordPlan(names: [], unsure: !loose.isEmpty)
    }

    /// SSH entries named for the removed Mac (hub name or host) with no id to rule them out.
    /// A network member (or `net:` id) is never deleted through. An SSH entry that merely shadows a
    /// member is still an SSH entry and counts like any other (so a plain one next to it is
    /// ambiguous).
    static func looseMatches(_ entries: [Entry], _ who: Identity) -> [Entry] {
        entries.filter { e in
            guard !e.network, !e.id.hasPrefix("net:"), !(who.knowsID && !e.id.isEmpty) else { return false }
            return e.name == who.core || e.host == who.core
        }
    }

    /// Whether the record counts as deleted through one hub, from each confirmed entry's result:
    /// any success settles it. `blocking`: the confirmed entries that failed, when none succeeded.
    public static func recordDeleted(_ results: [(name: String, ok: Bool)]) -> (deleted: Bool, blocking: [String]) {
        if results.contains(where: \.ok) { return (true, []) }
        return (false, results.map(\.name))
    }

    /// Network entries (members, SSH entries shadowing one, or an inbound-only member listed as
    /// `net:<key>` with no host) whose name or host is the removed Mac's core name: with its core id
    /// unknown there, it may still reach the hub as a network member.
    public static func networkLike(_ entries: [Entry], _ who: Identity) -> [Entry] {
        entries.filter { e in
            guard e.networkish else { return false }
            // A real core id there settles it either way.
            if who.knowsID, !e.id.isEmpty, !e.id.hasPrefix("net:") { return e.id == who.id }
            return e.name == who.core || e.host == who.core
        }
    }

    /// Why registration through a hub doesn't write this phone's record on an entry.
    public enum Skip: Equatable, Sendable {
        /// A removed Mac: a confirmed candidate, a network entry under its name, or (the rule
        /// before this build) the hub's name for it equal to a removed core name.
        case removed
        /// Not confirmed, but where record cleanup deletes (`recordPlan`): writing there would fight
        /// cleanup on every connect. Shown in the machines menu, never skipped silently.
        case maybeRemoved(core: String)
    }

    /// Whether registration skips `e` (one of the hub's `entries`). Unconfirmed look-alikes that
    /// cleanup leaves alone are still registered on, as before this build.
    public static func registrationSkip(_ e: Entry, in entries: [Entry], removed: [Identity]) -> Skip? {
        for who in removed {
            // Both core ids known: they alone decide (another Mac may share the name).
            if who.knowsID, MacKey.realID(e.id) != nil {
                if e.id == who.id { return .removed }
                continue
            }
            // No id to compare, the rule from before ids: the hub's name for it equal to the
            // removed Mac's name is blocked (a live Mac sharing it isn't registered on through hubs).
            if e.name == who.core { return .removed }
            if !networkLike([e], who).isEmpty { return .removed }
            if !candidates([e], who).isEmpty, corroborated(e, who) { return .removed }
        }
        for who in removed where recordPlan(entries, who).names.contains(e.name) { return .maybeRemoved(core: who.core) }
        return nil
    }

    /// The names of a hub's entries that registration may write this phone's record on.
    public static func registerable(_ entries: [Entry], removed: [Identity]) -> [String] {
        entries.filter { registrationSkip($0, in: entries, removed: removed) == nil }.map(\.name)
    }

    /// Entries skipped only because they may be a removed Mac, for the machines menu.
    public static func maybeSkipped(_ entries: [Entry], removed: [Identity]) -> [(name: String, core: String)] {
        entries.compactMap { e in
            if case .maybeRemoved(let core)? = registrationSkip(e, in: entries, removed: removed) { return (e.name, core) }
            return nil
        }
    }

    /// Whether a hub has any Herdr network entry: a member, an SSH entry shadowing one, or an
    /// inbound-only member listed as `net:<key>`. Where it has one, an older core that ignores
    /// `ssh_only` must not be asked to `machine.rm`.
    public static func hasNetworkMembers(_ entries: [Entry]) -> Bool {
        entries.contains(where: \.networkish)
    }

    /// Whether a Mac connecting with `core` name and `id` is the removed one (so its removal, and
    /// any pending unlink, is called off): the ids agree, or one side has no id to compare (a Mac
    /// removed before this build). Two known, different ids are two Macs sharing a name.
    public static func sameMac(removed: Identity?, connectingID: String?) -> Bool {
        guard let rid = removed?.id, !rid.isEmpty, let cid = connectingID, !cid.isEmpty else { return true }
        return rid == cid
    }

    /// The removed Macs a Mac connecting as `name` (id `id`, at address `host`) is, so their
    /// removal is called off:
    /// - both ids known: the same id (even under a new name);
    /// - removed with no id known: the same name (the rule from before ids: it can't be told from
    ///   another Mac with that name);
    /// - removed with an id, connecting without one (an older herdr-core): the same name and the
    ///   address the phone used for it (`stillUnsure` lists the ones that only share the name).
    public static func returning(_ removed: [Identity], name: String, id: String?, host: String? = nil) -> [Identity] {
        removed.filter { who in
            if who.knowsID {
                if MacKey.realID(id) != nil { return who.id == id }
                return who.core == name && sameAddress(who, host)
            }
            return who.core == name
        }
    }

    /// The keys whose revoke to cancel when `who` is added back: its own key, and each alias its
    /// removal queued that no other removed Mac also lists (that revoke is still that Mac's).
    /// An alias another removed Mac still lists unsettled is that Mac's too (whatever the relay
    /// has reported so far), so it's skipped.
    public static func cancelKeys(_ who: Identity, removed: [Identity]) -> [String] {
        let others = Set(removed.filter { $0.key != who.key }.flatMap(\.revokeKeys))
        return who.revokeKeys.enumerated().filter { $0.offset == 0 || !others.contains($0.element) }.map(\.element)
    }

    /// Removed Macs with a known id that a Mac connecting with the same name and no id might be,
    /// but from another address: kept removed, since they can't be told apart.
    public static func stillUnsure(_ removed: [Identity], name: String, id: String?, host: String?) -> [Identity] {
        guard MacKey.realID(id) == nil else { return [] }
        return removed.filter { $0.knowsID && $0.core == name && !sameAddress($0, host) }
    }

    private static func sameAddress(_ who: Identity, _ host: String?) -> Bool {
        let recorded = hostPart(who.address ?? "")
        return !recorded.isEmpty && recorded == hostPart(host ?? "")
    }

    /// The menu's line for a Mac kept removed because a Mac sharing its name connected without a
    /// core id from another address.
    public static func cantTellLine(_ core: String) -> String {
        "A Mac named \(core) connected without saying its core id (an older herdr-core), from another address than the \(core) you removed, so Kelpie can't tell them apart: \(core) stays removed. Update herdr-core on it, or remove and add it again."
    }

    /// Whether a hub's entry is a Mac the phone is connected to itself (`direct`: each one's name
    /// and id), so it gets its own record from that connection: the same id when both are known,
    /// else the hub's name for it equal to that Mac's name.
    public static func isDirect(_ e: Entry, _ direct: [(name: String, id: String?)]) -> Bool {
        direct.contains { d in
            if let mine = MacKey.realID(d.id), let theirs = MacKey.realID(e.id) { return mine == theirs }
            return e.name == d.name
        }
    }

    /// The key a hub's entry's own send token is kept under: its core id when the hub says it,
    /// else the hub's name for it (as before ids).
    public static func key(_ e: Entry) -> String { MacKey.of(name: e.name, id: e.id) }

    // MARK: - Removal state kept before ids

    /// The removed Macs as stored before this build: their core names (`push.removedCores.v1`)
    /// and what was recorded of each (`unlink.removedIdentities.v1`, by core name). Each keeps its
    /// id where one was recorded, else stays keyed by name. Nothing is dropped.
    public static func migrateRemoved(cores: [String], identities: [String: Identity]) -> [Identity] {
        var seen: Set<String> = []
        return cores.compactMap { core in
            var who = identities[core] ?? Identity(core: core)
            if who.core.isEmpty { who.core = core }
            // Kept by id now, but an older build queued its revoke under the name: adding it back
            // cancels that too, and its menu line looks there.
            if MacKey.isIDKey(who.key), !(who.aliases ?? []).contains(who.core) { who.aliases = (who.aliases ?? []) + [who.core] }
            return seen.insert(who.key).inserted ? who : nil
        }
    }

    /// Names stored before this build (each a removed Mac's core name) as keys of `removed`.
    public static func migrateKeys(_ names: [String], removed: [Identity]) -> [String] {
        MacKey.rekey(names, Dictionary(removed.map { ($0.core, $0.key) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Pending unlinks stored by core name, keyed by their removed Mac's key. None is dropped: two
    /// that land on one key (the same Mac) are merged (`merge`).
    public static func migratePending(_ byName: [String: Pending]) -> [String: Pending] {
        var out: [String: Pending] = [:]
        for name in byName.keys.sorted() {
            let p = byName[name]!
            out[p.who.key] = out[p.who.key].map { merge($0, p) } ?? p
        }
        return out
    }

    /// Two pending unlinks of the same Mac as one: every target of both (once each), the identity
    /// that knows more, and still waiting for the record if either was.
    public static func merge(_ a: Pending, _ b: Pending) -> Pending {
        var targets = a.targets
        for t in b.targets where !targets.contains(t) { targets.append(t) }
        let who = a.who.knowsID || !b.who.knowsID ? a.who : b.who
        return Pending(who: who, targets: targets, waitingForRecord: a.waitingForRecord || b.waitingForRecord)
    }

    /// A removed Mac with no recorded id, confirmed on a hub by the address the phone used
    /// (`corroborated`): that entry's real core id, when exactly one such entry says one.
    public static func learnedID(_ entries: [Entry], _ who: Identity) -> String? {
        guard !who.knowsID else { return nil }
        let ids = Set(candidates(entries, who).filter { corroborated($0, who) }.compactMap { MacKey.realID($0.id) })
        return ids.count == 1 ? ids.first : nil
    }

    /// The host part of an ssh target or address: no `user@`, no `:port` or brackets, lowercased,
    /// no trailing dot.
    public static func hostPart(_ s: String) -> String {
        var h = Substring(s)
        if let at = h.lastIndex(of: "@") { h = h[h.index(after: at)...] }
        if h.hasPrefix("["), let close = h.firstIndex(of: "]") {
            h = h[h.index(after: h.startIndex)..<close]
        } else if h.filter({ $0 == ":" }).count == 1, let colon = h.firstIndex(of: ":") {
            h = h[..<colon]
        }
        var out = h.lowercased()
        while out.hasSuffix(".") { out.removeLast() }
        return out
    }

    /// What one Mac's `machine.list` says about the removed one.
    public enum Finding: Equatable, Sendable {
        case none
        /// Exactly one SSH entry: the name to pass `machine.rm`.
        case one(String)
        /// More than one entry matches: not acted on (it could be the wrong one).
        case several
        /// One entry matches by name, but with no core id to go on and an address that doesn't
        /// agree, it may be another Mac with the same name: not acted on.
        case unsure
        /// It's a Herdr network member there (or the SSH entry shadows one): unlinking the SSH
        /// entry wouldn't cut it off.
        case network
    }

    public static func finding(_ entries: [Entry], _ who: Identity) -> Finding {
        let found = candidates(entries, who)
        if found.contains(where: \.networkish) || !networkLike(entries, who).isEmpty { return .network }
        switch found.count {
        case 0: return .none
        case 1: return corroborated(found[0], who) ? .one(found[0].name) : .unsure
        default: return .several
        }
    }

    /// One remaining Mac to unlink the removed one from.
    public struct Target: Codable, Equatable, Sendable {
        /// The phone's address for the remaining Mac (whose connection makes the call).
        public var via: String
        /// What to call the remaining Mac in text (its core name).
        public var label: String
        public init(via: String, label: String) {
            self.via = via
            self.label = label
        }
    }

    /// What can be offered when removing a Mac.
    public struct Offer: Equatable, Sendable {
        public var who: Identity
        /// Connected Macs that have it added as exactly one SSH machine: these are unlinked.
        public var targets: [Target]
        /// Macs on the phone that listed it but aren't connected now: can't be unlinked from here.
        public var away: [String] = []
        /// Macs that reach it as a Herdr network member: removed in Herdr, never from here.
        public var network: [String] = []
        /// Macs where more than one entry matches it: left alone.
        public var ambiguous: [String] = []
        /// Macs where one entry has its name but nothing confirms it's the same Mac: left alone.
        public var unsure: [String] = []
        /// Remaining Macs whose `machine.list` hasn't been read this launch.
        public var unchecked: [String] = []
        public var core: String { who.core }
        public init(who: Identity, targets: [Target], away: [String] = [], network: [String] = [],
                    ambiguous: [String] = [], unsure: [String] = [], unchecked: [String] = []) {
            self.unsure = unsure
            self.who = who
            self.targets = targets
            self.away = away
            self.network = network
            self.ambiguous = ambiguous
            self.unchecked = unchecked
        }
    }

    /// Whether to offer unlinking the removed Mac and from where. nil when there's nothing to
    /// offer: its core name isn't known (never connected), or no connected remaining Mac has it as
    /// exactly one SSH machine. `lists`: each remaining Mac's `machine.list` read this launch (by the
    /// phone's address for it). `labels`: each remaining Mac's core name for text. `connected`:
    /// Macs with a live connection. `ids`: each remaining Mac's core id, where known.
    public static func offer(_ who: Identity?, remaining: [String], lists: [String: [Entry]],
                             labels: [String: String], connected: Set<String>, ids: [String: String] = [:]) -> Offer? {
        guard let who, !who.core.isEmpty else { return nil }
        var offer = Offer(who: who, targets: [])
        for via in remaining {
            let label = labels[via] ?? via
            // The same Mac under another address isn't one to unlink it from: the same id, or
            // (an id unknown on either side) the same name. Another Mac sharing its name is.
            if who.knowsID, let id = MacKey.realID(ids[via]) {
                guard id != who.id else { continue }
            } else {
                guard label != who.core else { continue }
            }
            guard let list = lists[via] else {
                offer.unchecked.append(label)
                continue
            }
            switch finding(list, who) {
            case .none: break
            case .network: offer.network.append(label)
            case .several: offer.ambiguous.append(label)
            case .unsure: offer.unsure.append(label)
            case .one:
                if connected.contains(via) {
                    offer.targets.append(Target(via: via, label: label))
                } else {
                    offer.away.append(label)
                }
            }
        }
        return offer.targets.isEmpty ? nil : offer
    }

    /// `["a"]` → "a", `["a", "b"]` → "a and b", `["a", "b", "c"]` → "a, b and c".
    public static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    /// The button that removes and unlinks.
    public static func actionTitle(_ offer: Offer) -> String {
        "Remove and unlink from \(list(offer.targets.map(\.label)))"
    }

    private static func verb(_ names: [String], _ one: String, _ many: String) -> String {
        names.count == 1 ? one : many
    }

    /// What the choice does, said plainly. Never more than `machine.rm` does: those Macs forget it;
    /// it keeps any of them it added itself.
    public static func prompt(_ offer: Offer) -> String {
        let core = offer.core
        let from = list(offer.targets.map(\.label))
        var text = "Removing \(core) from this phone doesn't change Herdr: \(from) can still connect to it. "
        text += "Unlink also removes \(core) from \(from) in Herdr, so \(offer.targets.count == 1 ? "that Mac stops" : "those Macs stop") connecting to it. "
        text += "If \(core) has added them in its own Herdr, it can still connect to them until you remove them there. "
        text += "Unlinking waits until this phone's push record on \(core) is deleted. You can add it back in Herdr later."
        if !offer.away.isEmpty {
            text += " \(list(offer.away)) \(verb(offer.away, "isn't", "aren't")) connected now, so \(core) stays linked there."
        }
        if !offer.network.isEmpty {
            text += " \(core) is still reachable on \(list(offer.network)) as a Herdr network member; remove it from the network in Herdr."
        }
        if !offer.ambiguous.isEmpty {
            text += " Found more than one match for \(core) on \(list(offer.ambiguous)); unlink it there in Herdr."
        }
        if !offer.unsure.isEmpty {
            text += " Couldn't be sure which entry is \(core) on \(list(offer.unsure)); unlink it there in Herdr."
        }
        if !offer.unchecked.isEmpty {
            text += " Couldn't check \(list(offer.unchecked)) (not connected this launch), so \(core) may still be linked there."
        }
        return text
    }

    /// A confirmed unlink not finished yet, kept across launches so the person's choice is never
    /// lost to a suspended or killed app.
    public struct Pending: Codable, Equatable, Sendable {
        public var who: Identity
        /// Macs not unlinked yet.
        public var targets: [Target]
        /// This phone's push record on the removed Mac isn't deleted yet: once these Macs forget
        /// it, they can't reach it to delete the record, so the unlink waits.
        public var waitingForRecord: Bool
        public init(who: Identity, targets: [Target], waitingForRecord: Bool) {
            self.who = who
            self.targets = targets
            self.waitingForRecord = waitingForRecord
        }
    }

    /// The machines menu's line for an unlink still to do.
    /// `blockedBy`: what's holding up the record's deletion, when known ("studio's entry mini2").
    public static func pendingLine(_ p: Pending, blockedBy: String? = nil) -> String {
        let on = list(p.targets.map(\.label))
        if p.waitingForRecord {
            let line = "\(p.who.core) is kept linked on \(on) until its push record is deleted (when one of your Macs reaches it)."
            return blockedBy.map { line + " Deleting it keeps failing through \($0)." } ?? line
        }
        return "Still unlinking \(p.who.core) from \(on) (when this phone next connects to \(verb(p.targets.map(\.label), "it", "them")))."
    }

    /// What happened on one remaining Mac.
    public enum Outcome: Equatable, Sendable {
        case unlinked
        /// That Mac no longer had it (`machine_unknown`, or no longer listed): nothing to do.
        case alreadyGone
        /// No connection to that Mac, or `machine.list` didn't answer: kept pending, retried.
        case notReachable
        /// `machine.rm` was sent but no answer came (timeout, line dropped): it may or may not
        /// have happened.
        case unknown
        /// More than one entry there matches it: left alone.
        case ambiguous
        /// One entry has its name but nothing confirms it's the same Mac: left alone.
        case unsure
        /// Called off (the Mac was added back, or the person cancelled) before `machine.rm` went.
        case cancelled
        /// It's a Herdr network member there: unlinking the SSH entry wouldn't cut it off.
        case network
        /// That core doesn't take `ssh_only` and has network members: a name could reach one.
        case tooOld
        /// That core refused the check for `ssh_only` (`rpc.discover` answered `denied`).
        case checkRefused
        /// That Mac was removed from the phone before it could be unlinked there.
        case viaRemoved
        /// herdr-core answered with an error.
        case refused(String)

        /// Whether the target stays pending (retried on the next connect).
        public var retry: Bool { self == .notReachable }
    }

    /// The outcome of a failed call: `sentRemove` when it was `machine.rm` itself. Before
    /// `machine.rm` (reading `machine.list`), only a real refusal (`denied`) ends it; anything else
    /// is retried on the next connect.
    public static func outcome(of error: Error, sentRemove: Bool) -> Outcome {
        if !sentRemove {
            if case .server(_, let message, "denied")? = error as? RPCError { return .refused("denied" + (message.isEmpty ? "" : ": " + message)) }
            return .notReachable
        }
        switch error as? RPCError {
        case .server(_, _, "machine_unknown"): return .alreadyGone
        case .server(_, let message, let kind):
            let reason = [kind, message.isEmpty ? nil : message].compactMap { $0 }.joined(separator: ": ")
            return .refused(reason.isEmpty ? "no reason given" : reason)
        default: return .unknown // closed, timeout, the line dropped: it may have happened
        }
    }

    /// Whether a core's `rpc.discover` (OpenRPC) says `machine.rm` takes `ssh_only`. Cores before
    /// it (herdr-core 0.1.23 builds before 2026-12-10, with the same version) ignore it.
    /// What a failed `rpc.discover` means: only method-not-found (-32601) is an older core.
    public enum DiscoverFailure: Equatable, Sendable { case olderCore, refused, retry }

    public static func discoverFailure(_ error: Error) -> DiscoverFailure {
        switch error as? RPCError {
        case .server(-32601, _, _): .olderCore
        case .server(_, _, "denied"): .refused
        default: .retry
        }
    }

    public static func takesSSHOnly(discover: JSONValue?) -> Bool {
        guard case .array(let methods)? = discover?["methods"],
              let rm = methods.first(where: { $0["name"]?.string == "machine.rm" }),
              case .array(let params)? = rm["params"] else { return false }
        return params.contains { $0["name"]?.string == "ssh_only" }
    }

    /// What to do on one Mac, from its `machine.list` read right before: the name to remove, or the
    /// outcome without calling. A core that ignores `ssh_only` is only asked when it has no
    /// network members at all, so the name can't reach one.
    public static func decide(_ entries: [Entry], _ who: Identity, takesSSHOnly: Bool) -> Decision {
        switch finding(entries, who) {
        case .none: return .skip(.alreadyGone)
        case .several: return .skip(.ambiguous)
        case .unsure: return .skip(.unsure)
        case .network: return .skip(.network)
        case .one(let name):
            if !takesSSHOnly, hasNetworkMembers(entries) { return .skip(.tooOld) }
            return .remove(name)
        }
    }

    public enum Decision: Equatable, Sendable {
        case remove(String)
        case skip(Outcome)
    }

    /// What Cancel says for one target: one whose `machine.rm` is already sent isn't claimed to
    /// stay linked (its real outcome is reported when the answer comes).
    public static func cancelLine(_ core: String, on label: String, inFlight: Bool) -> String {
        inFlight ? "Cancel came after unlinking \(core) on \(label) was sent; waiting for its answer."
            : line(core, on: label, .cancelled)
    }

    /// Whether a finished target's outcome is reported even though its unlink is no longer
    /// pending (cancelled, or the Mac added back): only when `machine.rm` was actually sent.
    public static func reportAfterCancel(sent: Bool) -> Bool { sent }

    /// The machines menu's and Diagnostics' line for one Mac's outcome.
    public static func line(_ core: String, on label: String, _ outcome: Outcome) -> String {
        switch outcome {
        case .unlinked: "\(label) no longer has \(core) in Herdr; \(core) may still reach \(label) if it added \(label) itself."
        case .alreadyGone: "\(label) no longer had \(core) in Herdr; \(core) may still reach \(label) if it added \(label) itself."
        case .notReachable: "Couldn't reach \(label) to unlink \(core); will try again when this phone connects to it."
        case .unknown: "Unlinking \(core) on \(label): unknown, no answer came. Check in Herdr."
        case .ambiguous: "Found more than one match for \(core) on \(label); unlink it in Herdr."
        case .unsure: "Couldn't be sure which entry is \(core) on \(label); unlink it in Herdr."
        case .cancelled: "Unlinking \(core) on \(label) was called off; it stays linked there."
        case .network: "\(core) is still reachable on \(label) as a Herdr network member; remove it from the network in Herdr."
        case .checkRefused: "\(label) refused the check (rpc.discover), so \(core) wasn't unlinked there; unlink it in Herdr."
        case .tooOld: "herdr-core on \(label) is too old to unlink \(core) safely (no ssh_only); unlink it in Herdr, or update herdr-core."
        case .viaRemoved: "\(label) was removed from this phone before \(core) was unlinked there; \(core) may still be linked on \(label)."
        case .refused(let why): "\(label) didn't unlink \(core) (herdr-core said \(why)), so it's still linked there."
        }
    }
}
