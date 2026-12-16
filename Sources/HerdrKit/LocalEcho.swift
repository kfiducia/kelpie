import Foundation

/// Local echo for a far-away terminal (as in mosh): letters typed on a slow link
/// show at the cursor before the machine echoes them. A port of herdr-app's
/// src/terminal/predict.rs, same rules, same tests.
///
/// Nothing is guessed blind. Keys are held as predictions and drawn only once the
/// screen has confirmed one recently: its echo landed in the cell predicted for it
/// and the program's cursor moved on past it. A password prompt or an editor's
/// normal mode, which echo nothing, never confirms, so never shows one. Enter,
/// arrows, control keys, Backspace, a paste, a cursor that isn't where the
/// predictions put it, a wrong guess, or a pause in typing end the run; the next
/// one waits for a confirmation again. Drawn only when echoes take long enough to
/// notice, and only over blank cells.
public struct LocalEcho: Sendable {
    /// Echo time at which predictions start to show (below it the real echo wins
    /// the race to the screen anyway, and drawing it twice would flicker).
    static let showAbove: Duration = .milliseconds(40)
    /// A prediction not confirmed in this long is wrong: about 3x the echo time, within these.
    static let wrongAfterRange: (Duration, Duration) = (.milliseconds(1000), .milliseconds(5000))
    /// How long a confirmation keeps a run trusted.
    static let trustFor: Duration = .seconds(3)

    public enum Key: Equatable, Sendable {
        /// A printable character as the program would echo it.
        case char(Character)
        /// Anything else: the program may move the cursor, erase, or echo nothing.
        case other
    }

    /// One drawn prediction.
    public struct Cell: Equatable, Sendable {
        public var col: Int
        public var row: Int
        public var char: Character
    }

    public typealias Instant = ContinuousClock.Instant

    /// Keys sent but not yet seen on screen, oldest first.
    private var pending: [(Character, Instant)] = []
    /// The cell the run started at, and how many of its keys the screen confirmed.
    private var anchor: (col: Int, row: Int)?
    private var confirmed = 0
    private(set) var trustedUntil: Instant?
    /// Smoothed time from a key to its echo.
    var echo: Duration?

    public init() {}

    /// What bytes sent to the program mean for prediction.
    public static func key(_ bytes: [UInt8]) -> Key {
        if bytes.count == 1, (0x20...0x7e).contains(bytes[0]) { return .char(Character(UnicodeScalar(bytes[0]))) }
        return .other
    }

    public mutating func input(_ key: Key, at now: Instant) {
        switch key {
        case .char(let c): pending.append((c, now))
        // Backspace too: echoes of erased keys may still be on their way.
        case .other: reset()
        }
    }

    /// Ends the run: the screen changed size or was replaced, or keys went that the
    /// program may not echo in place.
    public mutating func reset() {
        pending.removeAll()
        anchor = nil
        confirmed = 0
        trustedUntil = nil
    }

    public var isEmpty: Bool { pending.isEmpty }

    /// How long an unconfirmed prediction may stay before it counts as wrong.
    public var wrongAfter: Duration {
        let guess = echo.map { $0 * 3 } ?? Self.wrongAfterRange.0
        return min(max(guess, Self.wrongAfterRange.0), Self.wrongAfterRange.1)
    }

    /// Checks predictions against the screen: `cursor` is the program's cursor cell,
    /// `cell(col, row)` the text there now. Returns what to draw.
    public mutating func reconcile(cursor: (col: Int, row: Int)?, cols: Int, cell: (Int, Int) -> String?, now: Instant) -> [Cell] {
        if pending.isEmpty {
            anchor = nil
            confirmed = 0
            return []
        }
        guard let start = anchor ?? cursor else {
            reset()
            return []
        }
        anchor = start
        var took: [Duration] = []
        while let (c, sent) = pending.first {
            let col = start.col + confirmed
            guard col < cols, cell(col, start.row) == String(c) else { break }
            pending.removeFirst()
            confirmed += 1
            took.append(sent.duration(to: now))
        }
        // The program's cursor follows its echoes: right after the last confirmed key.
        // Anywhere else, it moved for its own reasons: stop guessing.
        guard let cursor, cursor.col == start.col + confirmed, cursor.row == start.row else {
            reset()
            return []
        }
        if !took.isEmpty {
            trustedUntil = now.advanced(by: Self.trustFor)
            for t in took { echo = echo.map { ($0 * 7 + t) / 8 } ?? t }
        }
        if let (_, sent) = pending.first, sent.duration(to: now) > wrongAfter {
            reset()
            return []
        }
        if pending.isEmpty {
            anchor = nil
            confirmed = 0
            return []
        }
        guard let trustedUntil, now <= trustedUntil, let echo, echo >= Self.showAbove else { return [] }
        var drawn: [Cell] = []
        for (i, (c, _)) in pending.enumerated() {
            let col = start.col + confirmed + i
            guard col < cols else { break }
            drawn.append(Cell(col: col, row: start.row, char: c))
        }
        // Typing into the middle of a line: the program shifts what's right of the
        // cursor, so drawing there would hide it. Show only over blank cells.
        for drawnCell in drawn where !(cell(drawnCell.col, start.row) ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            return []
        }
        return drawn
    }
}
