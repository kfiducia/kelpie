import Foundation

/// Notices when the main thread stops answering, so a freeze leaves a time in the diagnostics log
/// (iOS's own report of a force quit says only where the main thread was at the very end).
///
/// A watch timer off the main thread calls `tick` every fraction of a second; when it says so, the
/// app posts a beat to the main thread, which calls `beat` when it runs. A beat still waiting after
/// `threshold` seconds is a stall. Times are seconds on a clock that doesn't jump (uptime).
///
/// A tick that comes late means the whole app was suspended (the timer didn't run either), not that
/// the main thread was stuck: the watch starts over rather than reporting the time away.
public struct StallDetector: Sendable {
    public enum Event: Equatable, Sendable {
        /// The main thread hasn't run a beat for this many seconds.
        case stalled(seconds: Double)
        /// Still stuck, this many seconds since the beat was posted.
        case stillStalled(seconds: Double)
        /// It ran again after being stuck this many seconds.
        case recovered(seconds: Double)
    }

    public let threshold: Double
    /// While stuck, how often to say so again.
    public let repeatEvery: Double
    private var lastTick: Double?
    /// The beat posted and not yet run: its number and when it was posted.
    private var pending: (number: Int, since: Double)?
    private var nextNumber = 0
    /// The last stall reported, for `stillStalled`.
    private var lastReport: Double?
    private var stalled = false

    public init(threshold: Double = 2, repeatEvery: Double = 10) {
        self.threshold = threshold
        self.repeatEvery = repeatEvery
    }

    /// The watch's timer fired at `now`. `postBeat`: post a beat with this number to the main
    /// thread now, which hands it back to `beat`.
    public mutating func tick(now: Double) -> (postBeat: Int?, event: Event?) {
        defer { lastTick = now }
        if let lastTick, now - lastTick > threshold {
            // Suspended: nothing ran, the main thread included. Start over; the beat posted
            // before is ignored when it runs (its number is stale).
            pending = nil
            lastReport = nil
            stalled = false
        }
        guard let since = pending?.since else {
            nextNumber += 1
            pending = (nextNumber, now)
            return (nextNumber, nil)
        }
        let waited = now - since
        guard waited >= threshold else { return (nil, nil) }
        if !stalled {
            stalled = true
            lastReport = now
            return (nil, .stalled(seconds: waited))
        }
        if let last = lastReport, now - last >= repeatEvery {
            lastReport = now
            return (nil, .stillStalled(seconds: waited))
        }
        return (nil, nil)
    }

    /// The main thread ran beat `number` at `now`.
    public mutating func beat(_ number: Int, now: Double) -> Event? {
        guard let p = pending, p.number == number else { return nil }
        defer {
            pending = nil
            lastReport = nil
            stalled = false
        }
        return stalled ? .recovered(seconds: now - p.since) : nil
    }
}

/// Lets a burst of notes through, then holds the rest, so a loop (a view resizing itself over and
/// over) shows in the log without filling it. `allow` says whether to write a note at `now`,
/// whether this is the first one held back in its window (`startsHolding`, so the log says so even
/// if the burst ends there), and, at the first note of a later window, how many were held back.
public struct NoteBurst: Equatable, Sendable {
    public let limit: Int
    public let window: Double
    private var windowStart: Double?
    private var count = 0
    private var held = 0

    public init(limit: Int = 10, window: Double = 5) {
        self.limit = limit
        self.window = window
    }

    public mutating func allow(now: Double) -> (write: Bool, startsHolding: Bool, heldBack: Int) {
        var heldBack = 0
        if let start = windowStart, now - start < window {
            count += 1
        } else {
            heldBack = held
            held = 0
            windowStart = now
            count = 1
        }
        guard count <= limit else {
            held += 1
            return (false, count == limit + 1, 0)
        }
        return (true, false, heldBack)
    }
}
