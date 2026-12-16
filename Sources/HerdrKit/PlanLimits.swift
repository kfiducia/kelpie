import Foundation

/// Claude plan usage: the 5-hour and weekly windows, as Herdr on the desktop shows them
/// (herdr-fleet's `fleet-status` mod, `limitsOf` / `limitsItem`; same rules, so both agree).
///
/// Claude Code's status line writes what it hears with each answer (`rate_limits`) to
/// `~/.cache/claude-limits/now.json` on every computer it runs on. The phone reads that file on
/// each machine it's connected to and keeps the newest reading per account: a plan's limits are
/// the account's, whichever computer last heard them.
public enum PlanLimits {
    /// The `machine.exec` line that prints the file (what the desktop runs on other computers).
    public static let readLine = #"cat "$HOME/.cache/claude-limits/now.json""#
    /// How often to read while the app is in front (seconds).
    public static let interval: TimeInterval = 60
    /// Older than this: still shown, but as old.
    public static let staleAfter: TimeInterval = 60 * 60
    static let warnAt = 75, highAt = 90

    /// One window's use as read. `resets` is nil when unknown. Show `current(_:)`: a reading is
    /// kept for a while, and its window may reset meanwhile.
    public struct Window: Equatable, Sendable {
        public var used: Int
        public var resets: Date?

        /// As it stands at `now`: a window that reset since the reading starts again at nothing.
        public func current(_ now: Date) -> Window {
            if let resets, resets <= now { return Window(used: 0, resets: nil) }
            return self
        }
    }

    /// One account's newest reading.
    public struct Account: Equatable, Sendable, Identifiable {
        public var id: String
        public var label: String
        /// When Claude Code heard it.
        public var at: Date
        /// The machine whose file said it.
        public var from: String
        public var fiveHour: Window?
        public var weekly: Window?

        /// Both windows as they stand at `now`.
        public func current(_ now: Date) -> Account {
            var a = self
            a.fiveHour = fiveHour?.current(now)
            a.weekly = weekly?.current(now)
            return a
        }
    }

    /// A window from the file (`resets_at` in seconds).
    static func window(_ raw: JSONValue?) -> Window? {
        guard let used = raw?["used_percentage"]?.number, used.isFinite else { return nil }
        let at = raw?["resets_at"]?.number.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        // Clamped as a Double first: Int() of a huge value (a damaged file) would crash.
        return Window(used: Int(max(0, min(100, used)).rounded()), resets: at)
    }

    /// The readings in one machine's file (none if it's missing, unreadable or another version).
    public static func readings(_ text: String, from machine: String, now: Date = Date()) -> [Account] {
        guard let file = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              file["v"]?.number == 1, case .object(let accounts)? = file["accounts"] else { return [] }
        return accounts.compactMap { id, entry in
            // `at` is in ms. One from the future (a clock off by more than a minute) is ignored.
            guard let ms = entry["at"]?.number, ms.isFinite else { return nil }
            let at = Date(timeIntervalSince1970: ms / 1000)
            guard at <= now.addingTimeInterval(60) else { return nil }
            let five = window(entry["five_hour"]), week = window(entry["seven_day"])
            guard five != nil || week != nil else { return nil }
            return Account(id: id, label: entry["label"]?.string ?? "", at: at, from: machine, fiveHour: five, weekly: week)
        }
    }

    /// One reading per account, the newest of every machine's, sorted by label.
    public static func merge(_ readings: some Sequence<Account>) -> [Account] {
        var newest: [String: Account] = [:]
        for r in readings where (newest[r.id]?.at ?? .distantPast) < r.at { newest[r.id] = r }
        return newest.values.sorted { ($0.label, $0.id) < ($1.label, $1.id) }
    }

    /// How full it looks: by the fuller window, and nothing to warn about once the reading is old.
    public enum Tone: Equatable, Sendable { case normal, warn, high }

    /// What the list shows: "5h 34% · wk 19%", one per account when there are several.
    public struct Summary: Equatable, Sendable {
        public var words: String
        public var tone: Tone
        public var old: Bool
    }

    public static func summary(_ accounts: [Account], now: Date = Date()) -> Summary? {
        guard !accounts.isEmpty else { return nil }
        let accounts = accounts.map { $0.current(now) }
        let many = accounts.count > 1
        let words = accounts.map { a in
            (many ? shortName(a.label) + " " : "") + "5h \(percent(a.fiveHour)) · wk \(percent(a.weekly))"
        }.joined(separator: "  ")
        let top = accounts.flatMap { [$0.fiveHour?.used ?? 0, $0.weekly?.used ?? 0] }.max() ?? 0
        let old = accounts.allSatisfy { now.timeIntervalSince($0.at) > staleAfter }
        let tone: Tone = old ? .normal : top >= highAt ? .high : top >= warnAt ? .warn : .normal
        return Summary(words: words, tone: tone, old: old)
    }

    public static func percent(_ w: Window?) -> String { w.map { "\($0.used)%" } ?? "–" }

    /// "resets in 40 min", "in 3 h", "in 2 d" (empty when unknown).
    public static func resetWords(_ w: Window?, now: Date = Date()) -> String {
        guard let at = w?.current(now).resets else { return "" }
        let left = at.timeIntervalSince(now)
        if left < 90 * 60 { return "resets in \(max(1, Int((left / 60).rounded()))) min" }
        if left < 24 * 3600 { return "resets in \(Int((left / 3600).rounded())) h" }
        return "resets in \(Int((left / 86400).rounded())) d"
    }

    /// "just now", "4 min ago", "2 h ago".
    public static func ago(_ at: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(at)
        if s < 90 { return "just now" }
        if s < 90 * 60 { return "\(Int((s / 60).rounded())) min ago" }
        return "\(Int((s / 3600).rounded())) h ago"
    }

    /// The part of an account label before the @, as the desktop shortens it.
    public static func shortName(_ label: String) -> String {
        let name = label.split(separator: "@", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return String((name.isEmpty ? "account" : name).prefix(12))
    }
}
