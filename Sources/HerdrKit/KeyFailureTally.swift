import Foundation

/// Counts visits in a row where the key wouldn't open for a passing reason, so a key that keeps
/// failing with differing or "not now" answers isn't left at "couldn't be read just now" for ever.
/// Persisting `count` is the app's job (a plain integer in the defaults); nothing in it is secret.
///
/// Escalating only changes the words: the person is sent to the `keyMaybeLost` alert, which says
/// restart first and a new key only if that doesn't help. It never marks a key `lost` and never
/// touches one.
public struct KeyFailureTally: Equatable, Sendable {
    /// Visits in a row that ended with the key not opening for a passing reason.
    public private(set) var count: Int
    /// The visit last counted, in this launch only: several failing passes in one visit (tapping
    /// Locked again) are one failure, not several.
    private var countedVisit: Int?

    /// Failing visits before the alert escalates.
    public static let threshold = 3

    public init(count: Int = 0) { self.count = max(0, count) }

    /// A pass ended with `failure` (not lost) in `visit`. Returns the failure to report: the same,
    /// or, once enough visits in a row have failed, one that says so (`repeated`).
    public mutating func failed(_ failure: KeyOpenFailure, visit: Int) -> KeyOpenFailure {
        if countedVisit != visit {
            countedVisit = visit
            count += 1
        }
        guard !failure.lost, !failure.repeated, count >= Self.threshold else { return failure }
        var escalated = failure
        escalated.repeated = true
        escalated.detail = "failed on \(count) visits in a row; last: \(failure.detail)"
        return escalated
    }

    /// The key opened: the streak is over.
    public mutating func opened() {
        count = 0
        countedVisit = nil
    }
}
