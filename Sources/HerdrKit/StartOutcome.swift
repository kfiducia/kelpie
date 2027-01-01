import Foundation

/// Why a New session Start didn't end with the session open, and what the person is told.
public enum StartFailure: Error, Equatable, Sendable {
    /// No machine to start on (the chosen one left the list).
    case noTarget
    /// No connection to the machine: nothing was sent.
    case notConnected(machine: String)
    /// The core answered and refused: nothing started.
    case refused(String)
    /// The answer never came: the machine may have started it anyway.
    case mayHaveStarted(machine: String)
    /// Asked to start on a machine through another, but it started on that other one.
    case startedElsewhere(asked: String, on: String)
    case unexpected(String)

    /// What an error thrown by a start means. A `StartFailure` stays itself.
    public static func classify(_ error: any Error, machine: String) -> StartFailure {
        if let failure = error as? StartFailure { return failure }
        switch error as? RPCError {
        case .server(_, let message, _): return .refused(message)
        case .closed: return .notConnected(machine: machine)
        case .timeout: return .mayHaveStarted(machine: machine)
        default: return .unexpected(error.localizedDescription)
        }
    }

    /// A session may exist, so Start must not be offered again before looking at the list.
    public var mayHaveStarted: Bool {
        switch self {
        case .mayHaveStarted, .startedElsewhere: true
        case .noTarget, .notConnected, .refused, .unexpected: false
        }
    }

    public var title: String {
        switch self {
        case .mayHaveStarted: "It may have started"
        case .startedElsewhere: "Started on another machine"
        case .noTarget, .notConnected, .refused, .unexpected: "Couldn't start"
        }
    }

    public var message: String {
        switch self {
        case .noTarget:
            "The machine you chose is no longer available. Choose a machine, or go back to the list and reconnect."
        case .notConnected(let machine):
            "Not connected to \(machine). Nothing was started. Try again once it reconnects."
        case .refused(let message):
            message.isEmpty ? "The machine refused to start it, without saying why." : message
        case .mayHaveStarted(let machine):
            "\(machine) didn't answer in time, so the session may still be starting. Check the list before starting it again."
        case .startedElsewhere(let asked, let on):
            "\(on) started it on itself rather than on \(asked) (its Herdr may be too old to start on other machines). It's in the list under \(on)."
        case .unexpected(let message):
            message
        }
    }
}

extension StartFailure: LocalizedError {
    public var errorDescription: String? { message }
}

extension Task where Failure == Never {
    /// The task's value if it arrives within `limit`, else nil. The task keeps running.
    public func value(within limit: Duration) async -> Success? {
        let (stream, sink) = AsyncStream<Success?>.makeStream()
        Task<Void, Never> { sink.yield(await self.value) }
        let timer = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: limit)
            sink.yield(nil)
        }
        defer { timer.cancel() }
        for await first in stream { return first }
        return nil
    }
}
