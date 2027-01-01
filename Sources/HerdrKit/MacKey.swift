import Foundation

/// The key the phone keeps a Mac's push and removal state under (its relay send token, whether
/// it's removed, a pending unlink, cleanup through hubs).
///
/// A Mac's core name (its `hello` `core.name`, the short hostname) isn't unique: two Macs can
/// share one. Its core id (`hello` `core.id`) is permanent and unique, so where the phone knows it
/// the key is `id:<core id>`; only a Mac with no known id (an older herdr-core, or a hub entry that
/// doesn't say) is kept under its name, as every Mac was before this build.
public enum MacKey {
    public static let idPrefix = "id:"

    /// A real core id: not empty, and not a Herdr network member's `net:<key>` placeholder.
    public static func realID(_ id: String?) -> String? {
        guard let id, !id.isEmpty, !id.hasPrefix("net:") else { return nil }
        return id
    }

    /// `id:<id>` when the id is known, else the name.
    public static func of(name: String, id: String?) -> String {
        realID(id).map { idPrefix + $0 } ?? name
    }

    public static func isIDKey(_ key: String) -> Bool { key.hasPrefix(idPrefix) }

    /// Name keys written before this build that can move onto an id key: `name → id:<id>` for each
    /// name whose every known source (a Mac on the phone, a hub's entry, a removed Mac) agrees on
    /// one id. A name with a source that has no id (it still keys by name) or with two different
    /// ids (two Macs share it: which one an old name-keyed entry belonged to can't be told) stays.
    public static func migration(_ sources: [(name: String, id: String?)]) -> [String: String] {
        var ids: [String: Set<String>] = [:]
        var nameOnly: Set<String> = []
        for (name, id) in sources where !name.isEmpty && !isIDKey(name) {
            if let id = realID(id) { ids[name, default: []].insert(id) } else { nameOnly.insert(name) }
        }
        var out: [String: String] = [:]
        for (name, set) in ids where set.count == 1 && !nameOnly.contains(name) {
            out[name] = idPrefix + set.first!
        }
        return out
    }

    /// `migration`, but only once every hub on the phone has a known list (this launch, or the
    /// last one saved): until then a Mac only a hub lists may share a name, so nothing moves.
    public static func migration(_ sources: [(name: String, id: String?)], listsKnown: Bool) -> [String: String] {
        listsKnown ? migration(sources) : [:]
    }

    /// Key moves asked for while the relay registration's sync is running: that sync saves the
    /// state it loaded before its awaits, so a move applied meanwhile would be written over. They're
    /// held here and applied between syncs, on a fresh load.
    public struct Moves: Equatable, Sendable {
        public private(set) var held: [String: String] = [:]
        public init() {}
        /// The moves to apply now (none while busy: they're held).
        public mutating func request(_ mapping: [String: String], busy: Bool) -> [String: String] {
            guard busy else { return mapping }
            held.merge(mapping) { _, new in new }
            return [:]
        }
        /// The held moves, to apply before the next sync loads the state.
        public mutating func take() -> [String: String] {
            defer { held = [:] }
            return held
        }
    }

    /// Moves each entry under an old name onto its id key, when nothing is under the id key yet.
    /// When both are there the name entry stays as it is (it may be another Mac's).
    public static func rekey<V>(_ dict: [String: V], _ mapping: [String: String]) -> [String: V] {
        var out = dict
        for (from, to) in mapping {
            guard let value = out[from], out[to] == nil else { continue }
            out[to] = value
            out[from] = nil
        }
        return out
    }

    public static func rekey(_ set: Set<String>, _ mapping: [String: String]) -> Set<String> {
        Set(set.map { mapping[$0] ?? $0 })
    }

    /// The same for an ordered list: each name replaced by its id key, duplicates dropped (first
    /// kept), order kept.
    public static func rekey(_ list: [String], _ mapping: [String: String]) -> [String] {
        var seen: Set<String> = []
        return list.map { mapping[$0] ?? $0 }.filter { seen.insert($0).inserted }
    }

    /// The relay registration's per-Mac tokens and labels moved onto id keys: a name's token (or
    /// label being issued) moves when its id key has neither. `moved`: the names that moved (or
    /// had nothing to move), so lists naming them can follow. `leftOver`: names kept because the
    /// id key already had a token: that name's token is no Mac's any more.
    public static func adopt(tokens: [String: RelayState.MachineToken], pending: [String: String],
                             _ mapping: [String: String]) -> (tokens: [String: RelayState.MachineToken], pending: [String: String],
                                                              moved: [String: String], leftOver: [String]) {
        var tokens = tokens
        var pending = pending
        var moved: [String: String] = [:]
        var leftOver: [String] = []
        for (from, to) in mapping.sorted(by: { $0.key < $1.key }) {
            if tokens[to] != nil || pending[to] != nil {
                if tokens[from] != nil || pending[from] != nil { leftOver.append(from) }
                continue
            }
            if let t = tokens.removeValue(forKey: from) { tokens[to] = t }
            if let p = pending.removeValue(forKey: from) { pending[to] = p }
            moved[from] = to
        }
        return (tokens, pending, moved, leftOver)
    }
}
