import Foundation

/// What's on a Mac's screen, from its `herdr-app-presence` doc (shared contract "Presence (D)"):
/// `{"last_input_ms", "machine", "focused": "t7" | null, "visible": […], "active": true, "updated_ms"}`,
/// written by Herdr on the desktop on its own core, addresses as that core names them.
///
/// The phone uses it to keep quiet about an agent the person is already looking at on a Mac.
public enum MacFocus {
    /// A reading older than this says nothing about now.
    public static let freshMs: UInt64 = 3 * 60 * 1000
    /// The contract's "active" means input this recently; checked here too, so a Mac that stops
    /// updating (or keeps saying active) can't hide an agent for long after its person left.
    public static let inputMs: UInt64 = 2 * 60 * 1000

    /// The agents (`core/tN`, `Reach.key`) focused on a Mac someone is actively at, from each
    /// connected Mac's doc (`core`: that Mac's core name). Stale, inactive or unreadable docs
    /// count for nothing; so does a reading from a clock far ahead (`ShowOnMac.skewMs`).
    public static func focused(_ docs: [(core: String, value: JSONValue?)], nowMs: UInt64) -> Set<String> {
        var out: Set<String> = []
        for doc in docs {
            guard let value = doc.value, value["active"] == .bool(true),
                  let address = value["focused"]?.string, !address.isEmpty,
                  let updated = value["updated_ms"]?.number, updated >= 0 else { continue }
            let at = UInt64(updated)
            guard at <= nowMs + ShowOnMac.skewMs, nowMs < at || nowMs - at < freshMs else { continue }
            // Input recently: its age when the Mac wrote this (same clock, so no skew) plus how old
            // the reading is now.
            guard let input = value["last_input_ms"]?.number, input >= 0 else { continue }
            let idleThen = at > UInt64(input) ? at - UInt64(input) : 0
            let sinceRead = nowMs > at ? nowMs - at : 0
            guard idleThen + sinceRead < inputMs else { continue }
            out.insert(Reach.key(address: address, onCore: doc.core))
        }
        return out
    }
}
