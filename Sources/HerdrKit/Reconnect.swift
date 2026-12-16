import Foundation

/// One machine's connection, as the list shows it.
public enum LinkState: Equatable, Sendable {
    case offline
    case connecting
    case live
    case failed(String)
}

/// How current the list is, for the badge: live, catching up, or showing old news.
public enum Freshness: Equatable, Sendable {
    /// Connected to the machines that are online. One that's away (asleep, unreachable) or
    /// needs fixing doesn't change this: the machines menu shows each one's state.
    case live
    case reconnecting
    /// Nothing heard; `since` is when the last word arrived (nil: never).
    case offline(since: Date?)
}

/// The decisions behind staying connected: when to try again, when a feed is dead, how
/// current the list is, and how long a terminal waits for its machine. Pure, so they can be
/// tested; the app does the connecting.
public enum ReconnectPolicy {
    /// A feed silent this long is dead, even if the socket hasn't noticed (a network switch).
    /// The core sends a heartbeat about every 15 s.
    public static let silentLimit: TimeInterval = 40
    /// A connection that stayed up this long earns a fresh backoff; one that drops sooner
    /// keeps backing off.
    public static let stableAfter: TimeInterval = 20
    /// The most one machine's whole connect (SSH, hello, subscribe) may take before it counts
    /// as failed, so one stuck machine can't hold up the others.
    public static let connectLimit: Duration = .seconds(20)
    /// How long a terminal waits for its machine to come back.
    public static let clientWait: Duration = .seconds(60)

    /// The wait before try number `attempt` (0-based): 1, 2, 4, 8, 16, then 30 seconds.
    public static func backoff(attempt: Int) -> Duration {
        .seconds(min(30, 1 << min(max(attempt, 0), 5)))
    }

    /// Whether a live connection has stayed up long enough to reset its backoff.
    public static func earnsFreshBackoff(connectedAt: Date?, now: Date) -> Bool {
        guard let connectedAt else { return false }
        return now.timeIntervalSince(connectedAt) > stableAfter
    }

    /// Whether a live feed has been quiet so long it must be dead.
    public static func isSilent(lastHeard: Date?, now: Date) -> Bool {
        guard let lastHeard else { return false }
        return now.timeIntervalSince(lastHeard) > silentLimit
    }

    /// Whether a terminal waiting for its machine should give up.
    ///
    /// Only time when the app is in front and its key is unlocked counts: the wait runs from
    /// whichever is later, when it started or `countingFrom` (the app coming to the front, then
    /// again when Face ID finishes). While the app is in the background or Face ID is still up,
    /// it never gives up. (The clock keeps going while iOS suspends the app, so a deadline fixed
    /// before the app left is already past the moment it wakes.)
    public static func clientWaitExpired(started: ContinuousClock.Instant, countingFrom: ContinuousClock.Instant,
                                         now: ContinuousClock.Instant, active: Bool, unlocking: Bool,
                                         timeout: Duration = clientWait) -> Bool {
        guard active, !unlocking else { return false }
        return now - max(started, countingFrom) > timeout
    }

    /// How current the list is, across all machines (`hosts` in the order they were added):
    /// whether the person is connected to what's online, nothing about any one machine. Live
    /// while anything is connected, even as another (re)connects.
    /// `failures` are machines whose last connect failed (asleep, unreachable, or needing a fix);
    /// their retries don't count as reconnecting, or the badge would flicker every 30 s.
    public static func freshness(hosts: [String], links: [String: LinkState], failures: [String: String],
                                 lastHeard: [String: Date]) -> Freshness {
        if hosts.contains(where: { links[$0] == .live }) { return .live }
        let rest = hosts.filter { failures[$0] == nil }.map { links[$0] ?? .offline }
        if rest.contains(.connecting) { return .reconnecting }
        return .offline(since: lastHeard.values.max())
    }
}

/// Runs work with a time limit that holds even when the work ignores cancellation (an SSH
/// handshake waiting on a black-holed route).
public enum Deadline {
    /// The work took longer than its limit.
    public struct Exceeded: Error, LocalizedError, Equatable {
        public var limit: Duration
        public init(limit: Duration) { self.limit = limit }
        public var errorDescription: String? {
            "No answer within \(limit.components.seconds) seconds: the machine may be asleep or unreachable."
        }
    }

    /// Returns `work`'s result, or throws `Exceeded` once `limit` passes. On timeout the work is
    /// cancelled and left to finish on its own; if it still produces a value, that value goes to
    /// `abandoned` (close it there), so nothing it opened is leaked. Cancelling the caller
    /// cancels the work the same way and throws `CancellationError`.
    public static func run<T: Sendable>(
        _ limit: Duration,
        abandoned: @escaping @Sendable (T) async -> Void = { _ in },
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                race.wait(cont)
                race.start(
                    work: Task {
                        do {
                            let value = try await work()
                            if !race.finish(.success(value)) { await abandoned(value) }
                        } catch {
                            race.finish(.failure(error))
                        }
                    },
                    timer: Task {
                        try? await Task.sleep(for: limit)
                        guard !Task.isCancelled else { return }
                        race.finish(.failure(Exceeded(limit: limit)))
                    }
                )
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// The first result wins; the losers are cancelled.
    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var work: Task<Void, Never>?
        private var timer: Task<Void, Never>?

        func wait(_ cont: CheckedContinuation<T, Error>) {
            let early: Result<T, Error>? = lock.withLock {
                if let result { return result }
                self.cont = cont
                return nil
            }
            // Cancelled before it began.
            if let early { cont.resume(with: early) }
        }

        func start(work: Task<Void, Never>, timer: Task<Void, Never>) {
            let done = lock.withLock {
                self.work = work
                self.timer = timer
                return result != nil
            }
            if done { work.cancel(); timer.cancel() }
        }

        /// Settles the race; false when another result already did.
        @discardableResult
        func finish(_ outcome: Result<T, Error>) -> Bool {
            let (won, cont, work, timer) = lock.withLock { () -> (Bool, CheckedContinuation<T, Error>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard result == nil else { return (false, nil, nil, nil) }
                result = outcome
                defer { self.cont = nil }
                return (true, self.cont, self.work, self.timer)
            }
            guard won else { return false }
            timer?.cancel()
            if case .failure = outcome { work?.cancel() }
            cont?.resume(with: outcome)
            return true
        }
    }
}
