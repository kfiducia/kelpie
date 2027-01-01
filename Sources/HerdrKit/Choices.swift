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

    /// What is asked, without the options: a permission prompt's command is in here.
    public var prompt: String {
        let lines = key.components(separatedBy: "\n")
        let end = lines.lastIndex(where: { $0.contains(Self.firstOption) }) ?? lines.count
        return lines[..<end].joined(separator: "\n")
    }

    /// Anything that could be a permission dialog: a "Do you want to", or a tool's title. Wider
    /// than `permission`, which decides what Approve may answer: these get no number buttons.
    public var looksLikePermission: Bool
    /// Rows of the dialog above what the screen shows, as Claude Code counts them.
    public var hidden: Int?

    /// What a permission row shows: the prompt, and how much of it is out of view.
    public var detail: String {
        guard let hidden else { return prompt }
        return "\(hidden) \(hidden == 1 ? "line" : "lines") not shown\n" + prompt
    }

    /// Whether the screen says what is asked, beyond the bare "Do you want to proceed?".
    public var identifies: Bool {
        prompt.replacing(#/\s+/#, with: " ").replacing("Do you want to proceed?", with: "")
            .contains { $0.isLetter || $0.isNumber }
    }

    /// Whether Claude Code says it cut rows off the dialog ("↑ 40 more lines").
    public static func clipped(_ screen: String) -> Bool {
        screen.components(separatedBy: "\n").contains { $0.contains(moreRows) }
    }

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
    ///
    /// Options and the cursor come only from the menu itself: the run of option lines that starts
    /// at the last `1.` line (above the "Esc to cancel" / "Enter to select" hint when there is
    /// one). Numbered lines higher up, in a command, a heredoc or a diff, are part of the
    /// question, never options, so a command can't draw a `❯ 1. Yes` of its own. The run's
    /// numbers must go 1, 2, 3… with each once.
    public static func parse(_ screen: String) -> Choices? {
        guard let (q, run) = question(screen), !q.contains(where: { $0.contains(multi) }) else { return nil }
        let opts: [(n: Int, label: String, at: Bool)] = run.compactMap { line in
            guard let m = line.wholeMatch(of: option), let n = Int(m.2) else { return nil }
            return (n, String(m.3), m.1 != nil)
        }
        guard !opts.isEmpty, opts.map(\.n) == Array(1...opts.count) else { return nil }
        // A menu has its cursor on one option; numbered prose with none is not one. On a text box, a digit would be typed.
        guard opts.filter(\.at).count == 1, let at = opts.first(where: \.at), !at.label.contains(needsTyping) else { return nil }
        let all = q.joined(separator: " ").replacing(#/\s+/#, with: " ")
        let options = opts.filter { !$0.label.contains(needsTyping) }.map { o in
            Option(n: o.n, label: o.label.replacing(recommendedSuffix, with: ""), recommended: o.label.contains(recommendedSuffix))
        }
        guard !options.isEmpty else { return nil }
        let key = q.map { $0.replacing(#/^\s*❯\s*/#, with: "").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let hidden = screen.components(separatedBy: "\n").compactMap { line in
            line.firstMatch(of: moreRows).flatMap { _ in line.firstMatch(of: #/\d+/#).flatMap { Int($0.0) } }
        }.last
        // Claude Code's permission shape, not just the words: "Do you want to merge?" is a question.
        let titled = q.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: toolTitle) != nil } ?? false
        let permission = all.contains(proceedWords) || (titled && all.contains(permissionWords))
        let loose = all.contains(permissionWords)
            || q.contains { $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: toolTitle) != nil }
        return Choices(options: options, cursor: at.n, guarded: all.contains(guardedHook),
                       permission: permission, key: key, looksLikePermission: loose, hidden: hidden)
    }

    /// Whether a menu looks to be on screen: the guard before typing text (a reply, a command),
    /// where a miss would type into a menu. Deliberately looser than `parse`, which decides which
    /// key answers a menu: the last `1.` line anywhere, options from anywhere in the question
    /// block, any cursor. So blank lines between options, a hint missing (with an older one
    /// higher up) or skipped numbers still count as a menu here.
    public static func menuShown(_ screen: String) -> Bool {
        // Never stricter than the anchored reading, and a cursorless list printed below a real
        // dialog's hint mustn't hide that dialog: also read the screen up to its last hint.
        if parse(screen) != nil || looseMenu(screen) { return true }
        let lines = screen.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let h = lines.lastIndex(where: { $0.contains(hint) }), h + 1 < lines.count else { return false }
        return looseMenu(lines[...h].joined(separator: "\n"))
    }

    private static func looseMenu(_ screen: String) -> Bool {
        guard let (q, _) = question(screen, anchored: false), !q.contains(where: { $0.contains(multi) }) else { return false }
        let opts: [(label: String, at: Bool)] = q.compactMap { line in
            guard let m = line.wholeMatch(of: option) else { return nil }
            return (String(m.3), m.1 != nil)
        }
        // On a text box ("Type something." under the cursor) typing is the answer.
        guard let at = opts.first(where: \.at), !at.label.contains(needsTyping) else { return false }
        return opts.contains { !$0.label.contains(needsTyping) }
    }

    /// Whether the screen shows signs of a second menu above the one `parse` reads, so that a
    /// number might go to either: a cursor on a numbered line, another dialog's key hints or text
    /// box option, or a `1.` / `2.` run in an older dialog (below a rule, above this one's rule).
    /// Numbered text in the transcript (above every rule, no cursor) and in the dialog's own
    /// command (under its rule) is not another menu. An unfocused menu drawn under the same rule
    /// with none of those signs can't be told from command text.
    public static func anotherMenuAbove(_ screen: String) -> Bool {
        let lines = screen.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { $0.replacing(#/^\s*│ ?/#, with: "").trimmingTrailingWhitespace() }
        let below = lines.lastIndex(where: { $0.contains(hint) }) ?? lines.count
        guard let ask = lines[..<below].lastIndex(where: { $0.contains(firstOption) }) else { return false }
        let above = lines[..<ask]
        if above.contains(where: { $0.contains(cursorOption) || $0.contains(hint) || $0.contains(textBoxOption) }) { return true }
        let rules = above.indices.filter { above[$0].wholeMatch(of: rule) != nil }
        guard let first = rules.first, let top = rules.last else { return false }
        var one = false
        for line in above[first..<top] {
            if line.contains(firstOption) { one = true } else if one, line.contains(secondOption) { return true }
        }
        return false
    }

    /// A list with a cursor and no numbers on it (the "trust this folder" check): a menu, but not
    /// one `parse` can answer with a key.
    public static func unnumberedList(_ screen: String) -> Bool {
        let lines = screen.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let rows = lines.filter { $0.wholeMatch(of: #/^\s*❯\s+\S.*/#) != nil }
        return !rows.isEmpty && !rows.contains { $0.contains(option) }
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
    /// The key hints, at the start of a line or after a "·" (a footer wrapped on a narrow screen).
    nonisolated(unsafe) private static let hint = #/(^\s*|·\s*)(?i:esc to cancel|enter to select)|^\s*(?i:tab to amend)/#
    nonisolated(unsafe) private static let noise = #/(^\s*|·\s*)(?i:esc to cancel|enter to select)|^\s*((?i:tab to amend)|settings\.json to update hooks|\(ctrl\+[a-z] to|⎿\s+Tip:|↑\s*\d+ more lines?)/#
    nonisolated(unsafe) private static let moreRows = #/^\s*(│\s*)?↑\s*\d+ more lines?/#
    nonisolated(unsafe) private static let titledRule = #/─ .+ ─$/#
    nonisolated(unsafe) private static let firstOption = #/^\s*(❯\s*)?1\.\s/#
    nonisolated(unsafe) private static let secondOption = #/^\s*(❯\s*)?2\.\s/#
    nonisolated(unsafe) private static let cursorOption = #/^\s*❯\s*\d+\.\s/#
    nonisolated(unsafe) private static let textBoxOption = #/^\s*\d\.\s+(?i:Type something|Chat about this)\b/#
    nonisolated(unsafe) private static let option = #/^\s*(❯\s*)?(\d)\.\s+(.+?)\s*/#
    /// Options that open a text box rather than answer: a key alone can't finish them.
    nonisolated(unsafe) private static let needsTyping = #/^(?i:Type something|Chat about this)\b/#
    /// A form one key can't answer: several questions behind a Submit tab, or checkboxes.
    nonisolated(unsafe) private static let multi = #/(←|→).*Submit|Submit.*(←|→)|✔ Submit|^\s*(❯\s*)?\d\.\s*\[[ x✔✓]\]/#
    nonisolated(unsafe) private static let guardedHook = #/\bHook \S+ requires confirmation\b/#
    nonisolated(unsafe) private static let permissionWords = #/\bDo you want to /#
    nonisolated(unsafe) private static let proceedWords = #/\bDo you want to (proceed\?|make this edit)/#
    nonisolated(unsafe) private static let toolTitle = #/(Bash command|Edit file|Create file|Write file|Read file|Edit notebook|Fetch|Web Search|Tool use)/#
    nonisolated(unsafe) private static let recommendedSuffix = #/\s*\((?i:Recommended)\)\s*$/#

    /// The choice Claude is waiting on: from the rule above it down to its options, without the
    /// hints; and the menu's own lines (`run`): from its `1.` line down to the first blank line or
    /// the end of the block. Lines in the run that aren't options are their descriptions.
    /// `anchored`: the menu is the last `1.` line above the last hint (`parse`); else the last
    /// `1.` line anywhere (`menuShown`).
    static func question(_ screen: String, anchored: Bool = true) -> (block: [String], run: [String])? {
        let lines = screen.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingTrailingWhitespace() }
        // The menu sits right above its hint; numbered text further down (a task list) isn't it.
        var below = lines.count
        if anchored, let h = lines.lastIndex(where: { $0.contains(hint) }) {
            // A `1.` line under the last hint: that hint may be an older dialog's, still on
            // screen above a menu drawn without one. Which menu is current can't be told.
            if lines[(h + 1)...].contains(where: { $0.contains(firstOption) }) { return nil }
            below = h
        }
        guard let ask = lines[..<below].lastIndex(where: { $0.contains(firstOption) }) else { return nil }
        let top = lines[..<ask].lastIndex(where: { $0.wholeMatch(of: rule) != nil && !$0.contains(#/[A-Za-z]/#) }) ?? -1
        let end = lines.indices.first(where: { i in
            i > ask && (lines[i].contains(noise) || lines[i].wholeMatch(of: rule) != nil || lines[i].contains(titledRule))
        }) ?? lines.count
        let block = lines[(top + 1)..<end]
            .filter { !$0.contains(dashed) && !$0.contains(noise) }
            .map { $0.replacing(#/^\s*│ ?/#, with: "").trimmingTrailingWhitespace() }
        guard let first = block.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let unboxed = lines[ask..<end].filter { !$0.contains(dashed) }.map { $0.replacing(#/^\s*│ ?/#, with: "") }
        let run = unboxed.prefix { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return (Array(block[first...]), Array(run))
    }
}

private extension String {
    func trimmingTrailingWhitespace() -> String {
        var s = Substring(self)
        while let last = s.last, last.isWhitespace { s.removeLast() }
        return String(s)
    }
}
