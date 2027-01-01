import Foundation

/// What adding a machine from a pairing code would do to the machines already on the phone,
/// decided before the bootstrap login and again after `OK`. `AppModel.add` can't make this call:
/// it matches only by the `host` string and replaces a pin silently when given a host key.
///
/// A stored machine is the same machine when it is stored under one of the code's addresses with
/// the code's port, when its pinned host key is the code's `hk`, or when its core id (from
/// `hello`) is one known for a machine at the code's addresses (or `coreID`, if the caller learned
/// one). Host names compare without case, brackets or a trailing dot; the cases carry the stored
/// spelling, so the caller passes that to `add` rather than creating a second entry.
///
/// `AppModel.add` matches by the exact host string only, ignoring the port, and replaces a pin
/// silently. So an entry under one of the code's hosts on another port also counts when refusing
/// a different key or warning of a duplicate: `.add` never lands on a host string that another
/// pinned entry uses.
public enum PairingPlan: Equatable, Sendable {
    /// Nothing matches, or only an unpinned entry at the same address and port (which `add` then
    /// pins). `host` is what to store: that entry's own spelling, else the address.
    case add(host: String)
    /// The same machine at the same address and port with the same key: nothing changes on the
    /// phone. `host` is the stored spelling.
    case reEnroll(host: String)
    /// A matching machine is pinned to another key. Until a re-pin path is decided, the person
    /// removes it and adds it again.
    case refuseDifferentKey(host: String, pinned: String)
    /// The same machine is stored under other addresses or ports (by IP, say, and now paired by
    /// name): the person chooses to replace those entries or cancel.
    case warnDuplicate(hosts: [String])

    /// - Parameters:
    ///   - existing: the phone's machines.
    ///   - coreIDs: core id by host, as the app knows them.
    ///   - address: the address that answered, once known; nil before connecting, when any of the
    ///     code's addresses counts as the one it will be stored under.
    ///   - coreID: a core id for the machine being paired, if known.
    public init(existing: [MachineAddress], coreIDs: [String: String] = [:], code: PairingCode,
                address: String? = nil, coreID: String? = nil) {
        func norm(_ host: String) -> String {
            var h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if h.hasSuffix(".") { h.removeLast() }
            return h
        }
        let codeHosts = Set(code.addresses.map(norm))
        let inCode = { (m: MachineAddress) in m.port == code.port && codeHosts.contains(norm(m.host)) }
        let sameAddress = { (m: MachineAddress) in
            address.map { m.port == code.port && norm($0) == norm(m.host) } ?? inCode(m)
        }
        let cores = Set(existing.filter(inCode).compactMap { coreIDs[$0.host] } + [coreID].compactMap { $0 })
        // Port-blind: the entries `add` would replace or collide with.
        let sameHost = { (m: MachineAddress) in
            codeHosts.contains(norm(m.host)) || address.map { norm($0) == norm(m.host) } == true
        }
        let matches = existing.filter { m in
            sameHost(m) || inCode(m) || sameAddress(m) || m.hostKey == code.hostKey || coreIDs[m.host].map(cores.contains) == true
        }
        if let other = matches.first(where: { $0.hostKey != nil && $0.hostKey != code.hostKey }) {
            self = .refuseDifferentKey(host: other.host, pinned: other.hostKey!)
            return
        }
        let elsewhere = matches.filter { !sameAddress($0) }.map(\.host)
        if !elsewhere.isEmpty {
            self = .warnDuplicate(hosts: elsewhere.sorted())
        } else if let same = matches.first(where: { sameAddress($0) && $0.hostKey == code.hostKey }) {
            self = .reEnroll(host: same.host)
        } else {
            self = .add(host: matches.first(where: sameAddress)?.host ?? address ?? code.addresses[0])
        }
    }
}
