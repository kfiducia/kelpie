import Foundation

/// The menu a waiting Claude Code session shows (`❯ 1. Yes, merge and release` / `2. Not yet`),
/// read off its screen, as the keys that answer it.
///
/// The status record only says "question" and Claude Code's one-line summary of it; the
/// options themselves are only on the screen. This is the desktop board's reading of them
/// (herdr-fleet `fleet-board/board-model.js` `question()` / `choices()`), so the phone offers
/// the same buttons the desk does. Pressing one is that option's number, one key, no Enter.
public struct Choices: Equatable, Sendable {
    public struct Option: Equatable, Hashable, Sendable {
        /// The number to press.
        public var n: Int
        /// Its words, without " (Recommended)".
        public var label: String
        public var recommended: Bool
    }

    public var options: [Option]
    /// The option the menu's cursor is on.
    public var cursor: Int
    /// A guard hook asked for this on purpose (it only answers to a deliberate tap).
    public var guarded: Bool
    /// A "Do you want to …" permission prompt.
    public var permission: Bool
    /// The question in words: a press checks the screen still asks this (`sameQuestion`).
    public var key: String

    /// Whether two keys are the same question, however the screen wrapped it. The phone fits
    /// the terminal to its own width while it shows it, and the desk may be resized, so the
    /// screen read when a menu was shown and the one read when it's answered can break the
    /// lines in different places (a long path even mid-word). Only the words count.
    public static func sameQuestion(_ a: String, _ b: String) -> Bool {
        a.filter { !$0.isWhitespace } == b.filter { !$0.isWhitespace }
    }

    /// More options than this don't fit as buttons: open the terminal instead.
    public static let maxButtons = 4

    /// The menu on this screen, or nil when no single key answers what's there.
    public static func parse(_ screen: String) -> Choices? {
        guard let q = question(screen), !q.contains(where: { $0.contains(multi) }) else { return nil }
        let opts: [(n: Int, label: String, at: Bool)] = q.compactMap { line in
            guard let m = line.wholeMatch(of: option), let n = Int(m.2) else { return nil }
            return (n, String(m.3), m.1 != nil)
        }
        // A menu has its cursor on one option; numbered prose with none is not one. On a text box, a digit would be typed.
        guard let at = opts.first(where: \.at), !at.label.contains(needsTyping) else { return nil }
        let all = q.joined(separator: " ").replacing(#/\s+/#, with: " ")
        let options = opts.filter { !$0.label.contains(needsTyping) }.map { o in
            Option(n: o.n, label: o.label.replacing(recommendedSuffix, with: ""), recommended: o.label.contains(recommendedSuffix))
        }
        guard !options.isEmpty else { return nil }
        let key = q.map { $0.replacing(#/^\s*❯\s*/#, with: "").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return Choices(options: options, cursor: at.n, guarded: all.contains(guardedHook),
                       permission: all.contains(permissionWords), key: key)
    }

    /// Claude Code's summary ends in its options, "… Merge it? (Yes, merge and release · Not yet)".
    /// Shown above the buttons, that's said twice: drop the trailing list.
    public static func withoutOptionList(_ msg: String) -> String {
        guard msg.hasSuffix(")"), let open = msg.lastIndex(of: "("),
              msg[open...].contains(" · ") else { return msg }
        return String(msg[..<open]).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Reading the screen (as fleet-board does)

    nonisolated(unsafe) private static let rule = #/^[\s─━]{20,}$/#
    nonisolated(unsafe) private static let dashed = #/^\s*[╌┄]{10,}\s*$/#
    nonisolated(unsafe) private static let noise = #/^\s*(Esc to cancel|Enter to select|settings\.json to update hooks|\(ctrl\+[a-z] to|⎿\s+Tip:)/#
    nonisolated(unsafe) private static let titledRule = #/─ .+ ─$/#
    nonisolated(unsafe) private static let firstOption = #/^\s*(❯\s*)?1\.\s/#
    nonisolated(unsafe) private static let option = #/^\s*(❯\s*)?(\d)\.\s+(.+?)\s*/#
    /// Options that open a text box rather than answer: a key alone can't finish them.
    nonisolated(unsafe) private static let needsTyping = #/^(?i:Type something|Chat about this)\b/#
    /// A form one key can't answer: several questions behind a Submit tab, or checkboxes.
    nonisolated(unsafe) private static let multi = #/(←|→).*Submit|Submit.*(←|→)|✔ Submit|^\s*(❯\s*)?\d\.\s*\[[ x✔✓]\]/#
    nonisolated(unsafe) private static let guardedHook = #/\bHook \S+ requires confirmation\b/#
    nonisolated(unsafe) private static let permissionWords = #/\bDo you want to /#
    nonisolated(unsafe) private static let recommendedSuffix = #/\s*\((?i:Recommended)\)\s*$/#

    /// The choice Claude is waiting on: from the rule above it down to its options, without the hints.
    static func question(_ screen: String) -> [String]? {
        let lines = screen.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingTrailingWhitespace() }
        guard let ask = lines.lastIndex(where: { $0.contains(firstOption) }) else { return nil }
        let top = lines[..<ask].lastIndex(where: { $0.wholeMatch(of: rule) != nil && !$0.contains(#/[A-Za-z]/#) }) ?? -1
        let end = lines.indices.first(where: { i in
            i > ask && (lines[i].contains(noise) || lines[i].wholeMatch(of: rule) != nil || lines[i].contains(titledRule))
        }) ?? lines.count
        let block = lines[(top + 1)..<end]
            .filter { !$0.contains(dashed) && !$0.contains(noise) }
            .map { $0.replacing(#/^\s*│ ?/#, with: "").trimmingTrailingWhitespace() }
        guard let first = block.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        return Array(block[first...])
    }
}

private extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = Substring(self)
        while let last = s.last, last.isWhitespace { s.removeLast() }
        return String(s)
    }
}
