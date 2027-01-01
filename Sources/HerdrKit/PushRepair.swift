import Foundation

/// Missed-push self-repair: when the phone has reason to think its APNs token stopped reaching it,
/// it asks iOS for the token again and sends it to the relay (even when it's the same one), at
/// most once a week.
///
/// Why: APNs can call a token dead (410 Unregistered) and the relay then deletes it (Signal's
/// rule: only when APNs's verdict is newer than the token's last registration). From then on no
/// Mac reaches this phone through the relay until the phone sends a token again, but the phone's
/// own record says the relay already has this token, so nothing would ever resend it. Two kinds
/// of evidence start a repair:
/// - the relay says so: a signed update answers `apns_token_dead` (`PushRelay.Updated`);
/// - alerts went missing: on connecting, an agent has been waiting on the person for a while,
///   since a time the phone was away (so a Mac would have alerted), and no alert at all has
///   reached this phone since (`AlertLog`, written by the notification extension).
///
/// The rules are all here, pure, so they're tested; the app only gathers the evidence and asks iOS.
/// The app records a repair's time only once the relay accepted the re-sent token.
public enum PushRepair {
    /// At most one repair for missed alerts this often: a false alarm (the guess is only a guess)
    /// costs one signed update a week, never a loop.
    public static let minIntervalMs: UInt64 = 7 * 24 * 3600 * 1000
    /// The relay's own word (`apns_token_dead`) is no guess, so it has its own, shorter limit: at
    /// most once a day, so a token APNs keeps refusing can't make the phone loop.
    public static let deadMinIntervalMs: UInt64 = 24 * 3600 * 1000
    /// An agent waiting on the person this long while the phone was away, with no alert reaching
    /// the phone since, counts as a missed alert. Well past any Mac's own delay before it alerts.
    public static let missedAfterMs: UInt64 = 15 * 60 * 1000

    public enum Reason: Equatable, Sendable, CustomStringConvertible {
        /// The relay said APNs refused this phone's token (and it deleted it).
        case relayReportedDead
        /// An agent waited while the phone was away and no alert came.
        case missedAlerts

        public var description: String {
            switch self {
            case .relayReportedDead: "the relay says APNs refused this phone's token"
            case .missedAlerts: "an agent waited on you while no alert reached this phone"
            }
        }
    }

    /// One agent waiting on the person, as a Mac's board shows it.
    public struct Waiting: Equatable, Sendable {
        /// When it started waiting (the terminal's `statusMs`, on that Mac's clock).
        public var sinceMs: UInt64
        /// Whether a Mac would alert this phone about it at all (`alertExpected`).
        public var alertsExpected: Bool

        public init(sinceMs: UInt64, alertsExpected: Bool = true) {
            self.sinceMs = sinceMs
            self.alertsExpected = alertsExpected
        }
    }

    /// What the phone knows when it decides.
    public struct Evidence: Equatable, Sendable {
        /// The relay's last signed-update answer said the alert token is dead.
        public var relaySaysDead = false
        /// Agents waiting on the person now.
        public var waiting: [Waiting] = []
        /// When an alert last reached this phone (`AlertLog`), nil if never.
        public var lastAlertMs: UInt64?
        /// When the phone last went to the background (kept across launches), nil when unknown:
        /// then nothing counts as missed.
        public var awayFromMs: UInt64?
        /// When it came back to the front this visit.
        public var backAtMs: UInt64

        public init(relaySaysDead: Bool = false, waiting: [Waiting] = [], lastAlertMs: UInt64? = nil, awayFromMs: UInt64? = nil, backAtMs: UInt64) {
            self.relaySaysDead = relaySaysDead
            self.waiting = waiting
            self.lastAlertMs = lastAlertMs
            self.awayFromMs = awayFromMs
            self.backAtMs = backAtMs
        }
    }

    /// Whether to repair now, and why; nil to leave it. `lastRepairMs`: the last repair for missed
    /// alerts, `lastDeadRepairMs`: the last for the relay's word (nil: never). Each has its own limit.
    public static func decide(_ evidence: Evidence, lastRepairMs: UInt64?, lastDeadRepairMs: UInt64?, nowMs: UInt64) -> Reason? {
        if evidence.relaySaysDead, due(last: lastDeadRepairMs, every: deadMinIntervalMs, nowMs: nowMs) { return .relayReportedDead }
        if due(last: lastRepairMs, every: minIntervalMs, nowMs: nowMs), missed(evidence) { return .missedAlerts }
        return nil
    }

    /// `every` since the last repair (or none yet). A clock set back counts as "just repaired", as
    /// for the relay check-in (`RelayPlan.needsCheckIn`): a later visit catches up.
    public static func due(last: UInt64?, every: UInt64, nowMs: UInt64) -> Bool {
        guard let last else { return true }
        return nowMs > last && nowMs - last >= every
    }

    /// An alert should have come and none did: some agent a Mac would alert about started waiting
    /// while the phone was away, waited at least `missedAfterMs` of that time, and no alert at all
    /// reached the phone since it started (any alert since proves delivery works, so this errs on
    /// the side of doing nothing). With no baseline (when the phone went away, or any alert ever
    /// logged, unknown: say the first launch after this build arrived) nothing counts.
    public static func missed(_ e: Evidence) -> Bool {
        guard let away = e.awayFromMs, let last = e.lastAlertMs else { return false }
        let candidates = e.waiting.filter { w in
            w.alertsExpected && w.sinceMs >= away && e.backAtMs >= w.sinceMs && e.backAtMs - w.sinceMs >= missedAfterMs
        }
        guard let earliest = candidates.map(\.sinceMs).min() else { return false }
        return last < earliest
    }

    /// Whether a Mac would alert this phone about this row at all: it needs the person, isn't
    /// snoozed, parked or muted, and its Mac (when it said) hasn't turned alerts off, removed this
    /// phone or found no way to reach it.
    public static func alertExpected(_ item: AttentionItem, status: PushStatus.Entry?) -> Bool {
        guard item.attention == .needsYou, !item.isAside, !item.muted else { return false }
        guard let status else { return true }
        return !status.off && !status.removed && status.error != .noRoute
    }

    /// The repair under way, if any: one at a time. Its time is recorded only when the relay
    /// accepted the re-sent token (`sent`); a failed send drops it without a time (`failed`), so the
    /// next evidence can start one again. Nothing here stays stuck after a failure.
    public struct Attempt: Equatable, Sendable {
        public private(set) var pending: Reason?

        public init() {}

        /// Starts a repair; false (and nothing changes) while another is pending.
        public mutating func start(_ reason: Reason) -> Bool {
            guard pending == nil else { return false }
            pending = reason
            return true
        }

        /// The relay accepted the token (an update carrying it, a rotation carrying it, or a new
        /// registration): the reason whose time to record, if a repair was pending.
        public mutating func sent() -> Reason? {
            defer { pending = nil }
            return pending
        }

        /// The send failed: forget the repair without recording a time. The reason it dropped.
        public mutating func failed() -> Reason? {
            defer { pending = nil }
            return pending
        }
    }

    /// When an alert last reached this phone: the notification service extension writes it for
    /// every alert it's handed (before decrypting, so even one it can't open counts: APNs
    /// delivered it). Shared through the app group's defaults; a time, nothing else.
    public struct AlertLog: @unchecked Sendable {
        static let key = "push.lastAlertMs"
        let defaults: UserDefaults?

        public init(suiteName: String = GlanceStore.appGroup) {
            defaults = UserDefaults(suiteName: suiteName)
        }

        public init(defaults: UserDefaults?) {
            self.defaults = defaults
        }

        public var lastMs: UInt64? {
            guard let n = defaults?.object(forKey: Self.key) as? NSNumber else { return nil }
            return n.uint64Value
        }

        public func record(nowMs: UInt64) {
            // Never backwards (a clock set back keeps the later time).
            if let last = lastMs, last >= nowMs { return }
            defaults?.set(NSNumber(value: nowMs), forKey: Self.key)
        }
    }
}
