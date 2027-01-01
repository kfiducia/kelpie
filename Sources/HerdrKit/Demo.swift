import Foundation

/// Demo mode: the whole app against canned data, with no network, no SSH and no real machine.
///
/// Three uses: App Review (a reviewer has no Herdr machine), App Store screenshots, and the
/// simulator UI flows. Everything real still runs (the framed client, the attention board, the
/// answer checks, the terminal and chat views); only the byte pipe is replaced, by
/// `DemoTransport`, which answers like herdr-core would for a made-up desk.
///
/// What keeps it apart from the real thing:
/// - Its machines live under `.demo.invalid` (a name that can never resolve), and
///   `DemoTransport` is the only thing that ever connects to them.
/// - The app builds a separate model for it, with its own throwaway settings, no key, no push relay,
///   no Live Activity and no widgets. Nothing it does reaches the person's real machines.
/// - It starts only from the explicit "Try the demo" button (after a confirmation) or a launch switch
///   a person can't pass by accident.
public enum Demo {
    /// The launch argument: `-KelpieDemo`, or `-KelpieDemo YES`.
    public static let launchArgument = "-KelpieDemo"
    /// The same switch as an environment variable (`KELPIE_DEMO=1`), for tools that can't pass arguments.
    public static let environmentKey = "KELPIE_DEMO"
    /// Every demo machine's host ends in this. `.invalid` is reserved (RFC 2606): it never resolves.
    public static let hostSuffix = ".demo.invalid"

    /// Whether this launch asked for the demo. A bare `-KelpieDemo` counts; so does `YES`, `1`
    /// or `true` after it. `NO`, `0` or `false` after it, or after the variable, don't.
    public static func requested(arguments: [String], environment: [String: String]) -> Bool {
        if let at = arguments.firstIndex(of: launchArgument) {
            guard at + 1 < arguments.count, !arguments[at + 1].hasPrefix("-") else { return true }
            return on(arguments[at + 1])
        }
        return environment[environmentKey].map(on) ?? false
    }

    private static func on(_ word: String) -> Bool {
        ["yes", "1", "true"].contains(word.lowercased())
    }

    /// The desk the demo shows: two connected machines (one reaches a third that is asleep).
    public static let machines: [MachineAddress] = [
        MachineAddress(host: "studio" + hostSuffix, user: "demo"),
        MachineAddress(host: "laptop" + hostSuffix, user: "demo"),
    ]

    /// Whether `machine` is one of the demo's, and so is only ever reached through `DemoTransport`.
    public static func owns(_ machine: MachineAddress) -> Bool {
        machine.host.hasSuffix(hostSuffix)
    }

    /// Shown where the phone's own key would be: obviously not a real one.
    public static let publicKeyLine = "demo only: no key is made or used in the demo"

    /// What a tapped notification or lock-screen button may do while the demo might be running: the
    /// real model is never woken for it (no Face ID, no key, no connections).
    public enum NotificationGate: Equatable, Sendable {
        /// No demo is running: handled as usual.
        case proceed
        /// A demo is running and the tap only opens: nothing happens.
        case ignore
        /// A demo is running and a button asked to answer: nothing is answered, and the person is told.
        case tellNotAnswered
    }

    public static func notificationGate(demoRunning: Bool, answers: Bool) -> NotificationGate {
        guard demoRunning else { return .proceed }
        return answers ? .tellNotAnswered : .ignore
    }
}
