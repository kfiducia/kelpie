import Foundation

/// What the Live Activity said, and what was true when the app looked: so "it called me and
/// nothing needed me" can be traced to who sent which number, and how old it was.
///
/// Counts only. No agent's question, key, machine name or token is ever put in it.
public struct ActivityLog: Codable, Equatable, Sendable {
    public static let cap = 300

    public struct Counts: Codable, Equatable, Sendable {
        public var needsYou: Int
        public var working: Int
        public var done: Int

        public init(needsYou: Int = 0, working: Int = 0, done: Int = 0) {
            self.needsYou = needsYou
            self.working = working
            self.done = done
        }

        public init(_ state: GlanceState) {
            self.init(needsYou: state.needsYou, working: state.working, done: state.done)
        }

        var text: String { "needs \(needsYou), working \(working), done \(done)" }
    }

    /// Who wrote what the activity shows. `push`: a push that didn't say (straight to APNs, or an
    /// older relay).
    public enum Source: String, Codable, Sendable { case app, relaySum, relayMac, push }

    /// Why the app was looking.
    public enum Trigger: String, Codable, Sendable { case launch, foreground, island, whileRunning }

    /// `partial`: fewer need you than was shown, but not every machine could be asked.
    public enum Result: String, Codable, Sendable { case agree, falseAlarm, missed, countsDiffer, partial, unsettled }

    public struct Shown: Codable, Equatable, Sendable {
        public var counts: Counts
        public var updatedMs: UInt64
        public var sentMs: UInt64?
        public var stale: Bool
        public var activityState: String
        public var source: Source
        public var trigger: Trigger

        /// How old the shown counts are: since the push was sent, else since they were taken.
        public func ageMs(nowMs: UInt64) -> UInt64 {
            let since = sentMs ?? updatedMs
            return nowMs > since ? nowMs - since : 0
        }

        public init(state: GlanceState, stale: Bool, activityState: String, source: Source, trigger: Trigger) {
            counts = Counts(state)
            updatedMs = state.updatedMs
            sentMs = state.sentMs
            self.stale = stale
            self.activityState = activityState
            self.source = source
            self.trigger = trigger
        }
    }

    public struct Truth: Codable, Equatable, Sendable {
        public var counts: Counts
        /// Machines whose list arrived; `unreachable` ones failed to connect.
        public var machines: Int
        public var unreachable: Int
        /// Every machine answered or failed in time.
        public var settled: Bool
        public var waitedMs: UInt64

        public init(counts: Counts, machines: Int, unreachable: Int, settled: Bool, waitedMs: UInt64) {
            self.counts = counts
            self.machines = machines
            self.unreachable = unreachable
            self.settled = settled
            self.waitedMs = waitedMs
        }
    }

    public struct Verdict: Codable, Equatable, Sendable {
        public var result: Result
        /// How old what was shown was when looked at (`Shown.ageMs`).
        public var shownAgeMs: UInt64
        public var source: Source

        public init(result: Result, shownAgeMs: UInt64, source: Source) {
            self.result = result
            self.shownAgeMs = shownAgeMs
            self.source = source
        }
    }

    /// One of the system's activities as found on a look, ended ones included.
    public struct Seen: Codable, Equatable, Sendable {
        /// The last characters of its id, to tell one from another.
        public var id: String
        public var state: String
        /// Since the app started it; nil if that wasn't recorded.
        public var ageMs: UInt64?

        public init(activityID: String, state: String, ageMs: UInt64?) {
            id = String(activityID.suffix(4))
            self.state = state
            self.ageMs = ageMs
        }
    }

    public enum Event: Codable, Equatable, Sendable {
        /// Every activity there was, before the app touched any.
        case activities([Seen])
        /// The app itself started, updated or ended the activity.
        case published(step: String, counts: Counts, updatedMs: UInt64)
        case shown(Shown)
        case truth(Truth)
        case verdict(Verdict)
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var atMs: UInt64
        public var event: Event

        public init(atMs: UInt64, event: Event) {
            self.atMs = atMs
            self.event = event
        }

        public var isFalseAlarm: Bool {
            if case .verdict(let v) = event { return v.result == .falseAlarm }
            return false
        }

        public func line(timeZone: TimeZone = .current) -> String {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = timeZone
            format.dateFormat = "MM-dd HH:mm:ss"
            func time(_ ms: UInt64) -> String { format.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000)) }
            let what: String
            switch event {
            case .activities(let seen):
                let each = seen.map { "\($0.id) \($0.state), " + ($0.ageMs.map { "\($0 / 60_000)m old" } ?? "age unknown") }
                what = "activities: \(seen.count)" + (each.isEmpty ? "" : " (\(each.joined(separator: "; ")))")
            case let .published(step, counts, _):
                what = "published \(step): \(counts.text)"
            case .shown(let s):
                var notes = [s.source.rawValue, s.trigger.rawValue, s.activityState, "as of " + time(s.updatedMs)]
                if let sent = s.sentMs { notes.append("sent " + time(sent)) }
                if s.stale { notes.append("stale") }
                what = "shown: \(s.counts.text) (\(notes.joined(separator: ", ")))"
            case .truth(let t):
                var notes = ["\(t.machines) machines", "after \(t.waitedMs / 1000)s"]
                if t.unreachable > 0 { notes.append("\(t.unreachable) unreachable") }
                if !t.settled { notes.append("not settled") }
                what = "truth: \(t.counts.text) (\(notes.joined(separator: ", ")))"
            case .verdict(let v):
                let name = v.result == .falseAlarm ? "FALSE ALARM" : v.result.rawValue
                what = "verdict: \(name) (\(v.source.rawValue), shown data \(v.shownAgeMs / 1000)s old)"
            }
            return time(atMs) + "  " + what
        }
    }

    /// Oldest first.
    public private(set) var entries: [Entry]
    /// The `updatedMs` of what the app published lately, kept apart from the entries (which fold
    /// repeats together and can be cleared): how its own content is told from a push's.
    private var published: [UInt64]

    static let publishedCap = 50

    public init(entries: [Entry] = []) {
        self.entries = Array(entries.suffix(Self.cap))
        published = []
    }

    /// Clear: the entries go, what the app published is still its own.
    public mutating func removeEntries() { entries = [] }

    public mutating func append(_ event: Event, atMs: UInt64) {
        if case .published(_, _, let ms) = event { published = Array((published + [ms]).suffix(Self.publishedCap)) }
        // The app re-publishes the same counts often (the list moved, or it's leaving): one line for
        // a run of them, so they don't push the verdicts out. The activity shows the latest.
        if case .published("update", let counts, _) = event, case .published("update", counts, _)? = entries.last?.event {
            entries.removeLast()
        }
        entries.append(Entry(atMs: atMs, event: event))
        if entries.count > Self.cap { entries.removeFirst(entries.count - Self.cap) }
    }

    public var publishedUpdatedMs: Set<UInt64> { Set(published) }

    private var lastShownIndex: Int? {
        entries.lastIndex { if case .shown = $0.event { return true } else { return false } }
    }

    /// Whether this very content was already logged as shown (the system can hand it over twice).
    public func alreadyShown(_ state: GlanceState) -> Bool {
        guard let i = lastShownIndex, case .shown(let s) = entries[i].event else { return false }
        return s.updatedMs == state.updatedMs && s.sentMs == state.sentMs && s.counts == Counts(state)
    }

    /// The tap's link can arrive just after the app has already logged what was shown: marks that
    /// entry. False when there's none that recent (the tap came first).
    public mutating func tagIslandTap(nowMs: UInt64, within: UInt64 = 5000) -> Bool {
        guard let i = lastShownIndex, nowMs <= entries[i].atMs + within, case .shown(var s) = entries[i].event,
              s.trigger != .whileRunning else { return false }
        s.trigger = .island
        entries[i].event = .shown(s)
        return true
    }

    public static func source(of state: GlanceState, publishedUpdatedMs: Set<UInt64>) -> Source {
        switch state.src {
        case "sum": return .relaySum
        case "mac": return .relayMac
        // No stamp: the app's own if it published that time, else a push that didn't say.
        default: return state.sentMs == nil && publishedUpdatedMs.contains(state.updatedMs) ? .app : .push
        }
    }

    public static func verdict(shown: Counts, truth: Counts, settled: Bool, unreachable: Int = 0) -> Result {
        guard settled else { return .unsettled }
        // The one waiting may be on the machine that didn't answer.
        if unreachable > 0, truth.needsYou < shown.needsYou { return .partial }
        if shown.needsYou > 0, truth.needsYou == 0 { return .falseAlarm }
        if shown.needsYou == 0, truth.needsYou > 0 { return .missed }
        return shown == truth ? .agree : .countsDiffer
    }

    /// Newest first, one line each.
    public func text(timeZone: TimeZone = .current) -> String {
        entries.reversed().map { $0.line(timeZone: timeZone) }.joined(separator: "\n")
    }
}

/// The log in the App Group's defaults, as `GlanceStore` keeps the snapshot. Only the app writes.
public struct ActivityLogStore: @unchecked Sendable {
    static let key = "activityLog.v1"
    let defaults: UserDefaults?

    public init(suiteName: String = GlanceStore.appGroup) {
        defaults = UserDefaults(suiteName: suiteName)
    }

    public func load() -> ActivityLog {
        guard let data = defaults?.data(forKey: Self.key),
              let log = try? JSONDecoder().decode(ActivityLog.self, from: data) else { return ActivityLog() }
        return log
    }

    public func save(_ log: ActivityLog) {
        guard let data = try? JSONEncoder().encode(log) else { return }
        defaults?.set(data, forKey: Self.key)
    }

    public func append(_ event: ActivityLog.Event, atMs: UInt64) {
        var log = load()
        log.append(event, atMs: atMs)
        save(log)
    }

    public func clear() {
        var log = load()
        log.removeEntries()
        save(log)
    }
}
