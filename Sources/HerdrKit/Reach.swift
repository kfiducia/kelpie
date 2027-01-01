import Foundation

/// One agent can reach the phone along several machines: its own core, and every other core that
/// reaches that machine (where it shows as `studio/t5x`). The list shows it once.
public enum Reach {
    /// One entry per `key`, keeping the best way to it: a live connection before a stale one
    /// (a sleeping laptop's last snapshot), then the machine's own core before another reaching it,
    /// then the first seen. Order is otherwise kept.
    public static func dedupe<T>(_ items: [T], key: (T) -> String, live: (T) -> Bool, direct: (T) -> Bool) -> [T] {
        func rank(_ item: T) -> Int { (live(item) ? 0 : 2) + (direct(item) ? 0 : 1) }
        var best: [String: (index: Int, rank: Int)] = [:]
        for (i, item) in items.enumerated() {
            let k = key(item), r = rank(item)
            if let was = best[k], was.rank <= r { continue }
            best[k] = (i, r)
        }
        let keep = Set(best.values.map(\.index))
        return items.enumerated().filter { keep.contains($0.offset) }.map(\.element)
    }

    /// The key an agent goes by across machines: `core/tN`, the way a push names it. A terminal
    /// another core reaches already carries its machine (`studio/t5x`); one on the connected core
    /// itself gets that core's name.
    public static func key(address: String, onCore core: String) -> String {
        address.contains("/") ? address : core + "/" + address
    }

    /// The machines a core reaches whose line to them is down, by name, with since when (its
    /// `machine.list`). The core keeps listing such a machine's terminals as it last saw them, all
    /// still "live", so the phone must not take them for running agents.
    public static func away(machineList: JSONValue?) -> [String: Date] {
        guard case .array(let entries)? = machineList?["machines"] else { return [:] }
        var away: [String: Date] = [:]
        for entry in entries {
            guard let name = entry["name"]?.string, let state = entry["state"]?.string, downStates.contains(state)
            else { continue }
            away[name] = entry["since_ms"]?.number.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast
        }
        return away
    }

    /// `machine.list` states with no line up. `connecting` is a line being set up right now, and
    /// the others (`blocked`, `inbound_only`) aren't about this machine's terminals going stale.
    static let downStates: Set<String> = ["unreachable", "needs_login", "needs_update"]

    /// The machine a mirrored terminal's core reaches it through: the first part of
    /// `sixteen/t5` (or of `sixteen/twenty7/t5`). Nil for the core's own terminals.
    /// A failed `machine.list` that won't change by asking again: the core doesn't have it (an
    /// older core, JSON-RPC method-not-found -32601) or refuses this phone it (`denied`), as
    /// `Unlink.discoverFailure` reads `rpc.discover`. Anything else (busy, a timeout, a dropped
    /// line) may pass: ask again later.
    public static func machineListUnsupported(_ error: Error) -> Bool {
        switch error as? RPCError {
        case .server(-32601, _, _), .server(_, _, "denied"): true
        default: false
        }
    }

    public static func firstHop(_ address: String) -> String? {
        guard let slash = address.firstIndex(of: "/") else { return nil }
        return String(address[..<slash])
    }
}
