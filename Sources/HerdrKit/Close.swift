import Foundation

/// Closing a session from the phone: what closing its tab does in Herdr on the desktop.
///
/// The desktop closes a tab with `terminal.kill` and nothing else: the core ends the program
/// (hangup, then terminate, then kill) and applies its own rules to the terminal's sub-agents.
/// The finished terminal stays in the core's list (`hc ls --all`) the way a closed desktop tab's
/// does; the phone's list shows only live ones, so it drops off.
public enum Close {
    /// `terminal.kill` parameters for a terminal on this core (`t7`) or one it reaches (`machine/t7`).
    public static func params(_ address: String) -> [String: JSONValue] {
        ["terminal": .string(address)]
    }

    /// A kill waits for the program to go, escalating as it goes, and the machine may be slow:
    /// longer than a lookup.
    public static let timeout: Duration = .seconds(30)

    /// Whether the terminal `terminal.kill` returned has ended. A program that ignores every
    /// signal can still be running.
    public static func ended(_ result: Terminal) -> Bool {
        result.state != "live"
    }

    /// Whether a `terminal.kill` error means the terminal is gone, which is what closing asked
    /// for. The core answers `not_found` both when it never had the terminal any more and when
    /// the kill ended one started to be removed on exit (`rm`): "t62 was removed". Only the
    /// core's own kind counts, never the message; `unavailable` (a machine it can't reach) is not
    /// gone.
    public static func isGone(_ error: Error) -> Bool {
        if case RPCError.server(_, _, let kind) = error { return kind == "not_found" }
        return false
    }
}

extension CoreCalling {
    /// Ends a terminal's program (see `Close`) and returns the terminal as the core saw it after.
    public func kill(_ address: String) async throws -> Terminal {
        try await callDecoding("terminal.kill", Close.params(address), as: Terminal.self)
    }
}
