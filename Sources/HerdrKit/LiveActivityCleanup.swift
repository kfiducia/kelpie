import Foundation

/// Which of the system's Live Activities to keep and which to take off the screen, so there's
/// never a second card beside the one in use. An activity iOS ended can still sit on the Lock
/// Screen: it must be dismissed, not overlooked.
public struct LiveActivityCleanup: Equatable, Sendable {
    /// ActivityKit's state. `other`: not on screen, or one this build doesn't know.
    public enum Phase: Sendable { case active, stale, ended, dismissed, other }

    public struct Item: Equatable, Sendable {
        public var id: String
        public var phase: Phase
        /// Since the app started it; nil if that wasn't recorded.
        public var ageMs: UInt64?

        public init(id: String, phase: Phase, ageMs: UInt64?) {
            self.id = id
            self.phase = phase
            self.ageMs = ageMs
        }
    }

    /// The one to watch and update; nil when none is running, so one may be started.
    public var keep: String?
    /// To end with immediate dismissal, before any start.
    public var dismiss: [String]

    public init(keep: String? = nil, dismiss: [String] = []) {
        self.keep = keep
        self.dismiss = dismiss
    }

    /// Keeps the watched one if it's running, else the newest running one (an unrecorded age
    /// counts as oldest; a tie goes to the later in the list). Every other running one, and every
    /// ended one, is dismissed.
    public static func plan(_ items: [Item], watched: String?) -> LiveActivityCleanup {
        let running = items.filter { $0.phase == .active || $0.phase == .stale }
        let newest = running.reversed().min { ($0.ageMs ?? .max) < ($1.ageMs ?? .max) }
        let keep = running.first { $0.id == watched }?.id ?? newest?.id
        let dismiss = items.filter { $0.id != keep && ($0.phase == .active || $0.phase == .stale || $0.phase == .ended) }
        return LiveActivityCleanup(keep: keep, dismiss: dismiss.map(\.id))
    }
}

/// When the app started each Live Activity, by id: ActivityKit doesn't say.
public struct LiveActivityStarts: @unchecked Sendable {
    static let key = "liveActivity.startedMs"
    let defaults: UserDefaults?

    public init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
    }

    private var all: [String: Int] { defaults?.dictionary(forKey: Self.key) as? [String: Int] ?? [:] }

    /// Records a start, and forgets every id the system no longer has.
    public func record(_ id: String, atMs: UInt64, existing: [String]) {
        var next = all.filter { existing.contains($0.key) }
        next[id] = Int(atMs)
        defaults?.set(next, forKey: Self.key)
    }

    public func ageMs(_ id: String, nowMs: UInt64) -> UInt64? {
        guard let started = all[id].map({ UInt64($0) }) else { return nil }
        return nowMs > started ? nowMs - started : 0
    }
}
