import Foundation

/// How the list orders agents within a section. The raw value is what's stored on the phone.
public enum InboxSort: String, CaseIterable, Sendable {
    /// The latest status change first: the time each row shows ("done 5m ago").
    case newest
    case oldest
    case name

    public var title: String {
        switch self {
        case .newest: "Newest first"
        case .oldest: "Oldest first"
        case .name: "Name"
        }
    }

    /// Whether `a` goes above `b`. An agent whose time isn't known goes last by either time order.
    /// Equal ones go by address, so rows don't trade places between updates.
    public func precedes(_ a: AttentionItem, _ b: AttentionItem) -> Bool {
        switch self {
        case .newest, .oldest:
            switch (Self.changedMs(a), Self.changedMs(b)) {
            case let (x?, y?) where x != y: return self == .newest ? x > y : x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return a.id < b.id
            }
        case .name:
            let order = a.terminal.displayName.localizedStandardCompare(b.terminal.displayName)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    /// The same, but the more urgent first: for a section that mixes errors, finished, working
    /// and idle agents (a space).
    public func precedesByUrgency(_ a: AttentionItem, _ b: AttentionItem) -> Bool {
        a.attention != b.attention ? a.attention < b.attention : precedes(a, b)
    }

    private static func changedMs(_ item: AttentionItem) -> UInt64? {
        item.terminal.statusMs.flatMap { $0 > 0 ? $0 : nil }
    }
}
