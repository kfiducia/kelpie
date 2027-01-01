import Foundation

/// One start per target at a time, however many times the New session form is opened: a target
/// (`StartTarget.id`) is blocked while its start runs, and for a short while after one that may
/// have started, so the list has time to show it.
public struct StartGate: Sendable {
    public static let grace: TimeInterval = 30

    /// Why a target can't be started on just now.
    public enum Block: Equatable, Sendable {
        case starting
        case mayHaveStarted(StartFailure)

        public var message: String {
            switch self {
            case .starting: "A session is already starting there. It will show in the list."
            case .mayHaveStarted(let failure): failure.message
            }
        }
    }

    private var running: Set<String> = []
    private var unsure: [String: (failure: StartFailure, until: Date)] = [:]

    public init() {}

    public func block(_ target: String, now: Date = Date()) -> Block? {
        if running.contains(target) { return .starting }
        if let held = unsure[target], now < held.until { return .mayHaveStarted(held.failure) }
        return nil
    }

    /// Takes the target for a start; false if it's blocked.
    public mutating func begin(_ target: String, now: Date = Date()) -> Bool {
        guard block(target, now: now) == nil else { return false }
        unsure[target] = nil
        running.insert(target)
        return true
    }

    /// The start begun on `target` ended; `failure` is nil when it worked.
    public mutating func finish(_ target: String, failure: StartFailure?, now: Date = Date()) {
        running.remove(target)
        if let failure, failure.mayHaveStarted {
            unsure[target] = (failure, now.addingTimeInterval(Self.grace))
        }
    }

    /// Forgets the graces that have run out.
    public mutating func expire(now: Date = Date()) {
        unsure = unsure.filter { now < $0.value.until }
    }
}
