import Foundation

/// "Show on Mac": bring an agent's pane forward in Herdr on a Mac, from the phone.
///
/// The phone runs `open 'herdr://terminal/<address>'` on that Mac through its core
/// (`machine.exec`); Herdr on the desktop (kfiducia/herdr-app, `system_notify::link_action`)
/// focuses the pane. The address is as that Mac's own core names it: `t7` for its own agents,
/// `studio/t7` for one on a machine it reaches.
public enum ShowOnMac {
    /// Someone used a Mac this recently (its `herdr-app-presence` doc's `last_input_ms`): that's the
    /// Mac they're at. The push sender uses the same 10 minutes.
    public static let presentMs: UInt64 = 10 * 60 * 1000
    /// The doc each Mac writes its last input time to (herdr-app's push sender).
    public static let presenceDocument = "herdr-app-presence"

    /// The address on `targetCore` of an agent known as `agent` (`core/tN`, `Reach.key`).
    public static func address(agent: String, onCore targetCore: String) -> String {
        let prefix = targetCore + "/"
        return agent.hasPrefix(prefix) ? String(agent.dropFirst(prefix.count)) : agent
    }

    /// The `machine.exec` line that opens it, or nil for an address that isn't plainly one: only
    /// ASCII letters, digits, `.`, `_`, `-` in `/`-separated parts, none empty, `.` or `..`, and
    /// none starting with `-` (so nothing else ever reaches a shell). Exit 127: not macOS (on some
    /// Linux boxes `open` is another program entirely).
    public static func line(address: String) -> String? {
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let parts = address.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && !part.hasPrefix("-")
                && part.unicodeScalars.allSatisfy { ok.contains($0) && $0.isASCII }
        }) else { return nil }
        return "[ \"$(uname)\" = Darwin ] || exit 127; open 'herdr://terminal/\(address)'"
    }

    /// A Mac's clock this far ahead of the phone's: its reading isn't trusted.
    public static let skewMs: UInt64 = 5 * 60 * 1000

    /// Which Mac to show it on: the one used most recently, if anyone used one in the last
    /// `presentMs`. Else `fallback` (the agent's own machine) when it's known to run Herdr (it has
    /// a presence reading at all, which only a Mac with Herdr writes), else the Herdr Mac used last,
    /// else `fallback` as it is. A reading from the future beyond `skewMs` counts as none.
    public static func pick(_ macs: [(host: String, lastInputMs: UInt64?)], nowMs: UInt64, fallback: String?) -> String? {
        let readings = macs.compactMap { mac in mac.lastInputMs.map { (host: mac.host, at: $0) } }
            .filter { $0.at <= nowMs + skewMs }
        if let recent = readings.filter({ nowMs < $0.at || nowMs - $0.at < presentMs }).max(by: { $0.at < $1.at }) {
            return recent.host
        }
        if let fallback, readings.contains(where: { $0.host == fallback }) { return fallback }
        return readings.max(by: { $0.at < $1.at })?.host ?? fallback
    }
}
