import Foundation

/// What one read of the screen says about Approve or Deny on it.
public struct DialogRead: Equatable, Sendable {
    public var screen: String
    public var menu: Choices?
    /// Signs of a second menu (`Choices.anotherMenuAbove`).
    public var anotherMenu: Bool
    /// Why nothing may be sent on this read; nil when the key may go.
    public var refusal: AnswerError?

    /// `seen`: the dialog the person was shown, when they were; `now`: the status just read.
    init(_ screen: String, approving: Bool, seen: String?, now: AgentStatus?) {
        self.screen = screen
        menu = Choices.parse(screen)
        anotherMenu = Choices.anotherMenuAbove(screen)
        refusal = Self.refusal(screen, menu: menu, anotherMenu: anotherMenu, approving: approving, seen: seen, now: now)
    }

    private static func refusal(_ screen: String, menu: Choices?, anotherMenu: Bool, approving: Bool,
                                seen: String?, now: AgentStatus?) -> AnswerError? {
        if anotherMenu { return .ambiguous }
        guard let menu else { return Choices.unnumberedList(screen) ? .unnumbered : .unreadable }
        if let seen, !Choices.sameQuestion(menu.key, seen) { return .stale(now: now) }
        guard approving else { return nil }
        // Never a Yes to a prompt the screen doesn't say anything about.
        let clipped = Choices.clipped(screen)
        if clipped && !menu.identifies { return .clipped }
        guard menu.permission || menu.guarded, menu.options.contains(where: { $0.label == "Yes" }) else {
            return .notPlainYesNo
        }
        return menu.identifies ? nil : .unreadable
    }
}

/// A refused Approve, with what was read, so its cause can be found afterwards. `text` keeps the
/// shape of the screen and none of its words (`masked`): a prompt can hold a secret.
public struct ApproveRefusal: Equatable, Sendable {
    public var error: AnswerError
    /// The first read, and the one a moment later.
    public var reads: [DialogRead]

    /// How much of the last screen is kept.
    public static let rows = 30

    public var text: String {
        var out = ["approve refused: \(Self.name(error))"]
        for (i, read) in reads.enumerated() {
            out.append("read \(i + 1): menu \(read.menu != nil), another menu \(read.anotherMenu), "
                       + "clipped \(Choices.clipped(read.screen)), permission \(read.menu?.permission ?? false), "
                       + "guarded \(read.menu?.guarded ?? false), refusal \(read.refusal.map(Self.name) ?? "none")")
            out.append("options: \(read.menu?.options.map { "\($0.n). \(Self.masked($0.label))" }.joined(separator: " | ") ?? "-")")
            out.append("key: \(read.menu.map { "\($0.key.count) characters" } ?? "-")")
        }
        let lines = (reads.last?.screen ?? "").components(separatedBy: "\n")
        out.append("screen, last \(Self.rows) rows:")
        out += lines.suffix(Self.rows).map(Self.masked)
        return out.joined(separator: "\n")
    }

    /// The case alone: `stale` carries the status message.
    private static func name(_ error: AnswerError) -> String {
        switch error {
        case .stale: "stale"
        case .wrongKind: "wrongKind"
        case .landedElsewhere: "landedElsewhere"
        default: "\(error)"
        }
    }

    /// Every letter and digit as "x", except Claude Code's own dialog words.
    static func masked(_ line: String) -> String {
        let words = #/\b(?i:Do you want to|proceed|Yes|No|Hook|requires confirmation|esc to cancel|tab to amend|more lines)\b/#
        var out = ""
        var at = line.startIndex
        func hide(_ part: Substring) {
            out += part.map { $0.isLetter || $0.isNumber ? "x" : String($0) }.joined()
        }
        for match in line.matches(of: words) {
            hide(line[at..<match.range.lowerBound])
            out += line[match.range]
            at = match.range.upperBound
        }
        hide(line[at...])
        return out
    }
}

/// A small file of refusals, oldest dropped first, left out of backups. Not safe to append to
/// from two places at once: the caller keeps to one queue.
public struct RefusalLog: Sendable {
    public var url: URL
    public var limit: Int

    public init(url: URL, limit: Int = 64 * 1024) {
        self.url = url
        self.limit = limit
    }

    public func clear() { try? FileManager.default.removeItem(at: url) }

    public func append(_ entry: String) {
        var data = (try? Data(contentsOf: url)) ?? Data()
        data.append(Data((entry + "\n\n").utf8))
        if data.count > limit { data = Data(data.suffix(limit)) }
        // Data protection is the phone's; the Mac that runs the tests refuses the option.
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        guard (try? data.write(to: url, options: options)) != nil else { return }
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}
