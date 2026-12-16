import Foundation

/// Where a new session starts: a machine the phone is connected to (`host`), or a machine that
/// one's core reaches (`machine`, sent as `on`), so a Mac seen only through another can be used.
public struct StartTarget: Hashable, Identifiable, Sendable {
    public var host: String
    public var machine: String?

    public init(host: String, machine: String?) {
        self.host = host
        self.machine = machine
    }

    /// Stable for a picker's selection: `host`, or `host|machine`.
    public var id: String { machine.map { host + "|" + $0 } ?? host }

    /// What the picker shows: "studio", or "sixteen (via studio)".
    public var title: String {
        let via = host.split(separator: ".").first.map(String.init) ?? host
        return machine.map { "\($0) (via \(via))" } ?? via
    }

    /// The machine's own name, for "Space on …".
    public var name: String { machine ?? host.split(separator: ".").first.map(String.init) ?? host }
}
