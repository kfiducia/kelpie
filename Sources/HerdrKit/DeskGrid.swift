import Foundation

/// Showing a terminal at the desk's size instead of the phone's (`terminal.keepDeskSize`).
///
/// A normal viewer that types takes the terminal's size, so a phone that types into a pane open
/// on the Mac squeezes it to phone width (herdr-core issue 266). The core drops what an observer
/// types, and `terminal.keys` only knows named keys, so the phone opens two streams instead:
///
/// - an observer, shown on screen, that keeps the desk's grid and hears when it changes;
/// - a typing viewer, never drawn, that always says the desk's size. When it types it becomes
///   the one whose size counts, but that size is the one the terminal already has.
///
/// This keeps the size the typing viewer last told the core, so a keystroke after the desk
/// resized first catches it up (`resizeBeforeTyping`).
public struct DeskGrid: Sendable, Equatable {
    public private(set) var cols: Int
    public private(set) var rows: Int
    /// The size the typing viewer last told the core.
    private var told: Size

    struct Size: Equatable, Sendable {
        var cols: Int
        var rows: Int
    }

    /// The grid the observer attached to; the typing viewer attaches at the same size.
    public init(cols: Int, rows: Int) {
        self.cols = max(cols, 1)
        self.rows = max(rows, 1)
        told = Size(cols: self.cols, rows: self.rows)
    }

    /// The core said the grid changed. True when it really did (the screen needs resizing).
    @discardableResult
    public mutating func follow(cols: Int, rows: Int) -> Bool {
        guard cols > 0, rows > 0, cols != self.cols || rows != self.rows else { return false }
        self.cols = cols
        self.rows = rows
        return true
    }

    /// A keystroke is about to go: the size the typing viewer must say first, if the desk
    /// resized since it last did. Sent only before typing, never in answer to a resize: a
    /// resize the phone's own late keystroke caused would otherwise bounce back and forth.
    public mutating func resizeBeforeTyping() -> (cols: Int, rows: Int)? {
        let now = Size(cols: cols, rows: rows)
        guard told != now else { return nil }
        told = now
        return (cols, rows)
    }

    // MARK: - Which cores can

    /// Whether this core can keep the desk's size: it must tell observers when the grid changes
    /// (the `resize_notifications` feature) and take `resumed` on attach. `resumed` has no feature
    /// flag; both came in herdr-core 0.1.17, so a core that names its version must be at least that.
    /// Otherwise the phone shows the terminal at its own size, as before.
    public static func coreSupports(_ hello: Hello?) -> Bool {
        guard let hello, hello.features.contains("attach"), hello.features.contains("resize_notifications"),
              hello.methods.contains("terminal.attach") else { return false }
        guard let version = hello.version.flatMap(versionNumbers) else { return true }
        return version.lexicographicallyPrecedes([0, 1, 17]) == false
    }

    /// "0.1.23" -> [0, 1, 23]; a suffix ("0.1.23-dev") is ignored. Nil when it isn't a version.
    static func versionNumbers(_ text: String) -> [Int]? {
        let core = text.split(whereSeparator: { $0 == "-" || $0 == "+" || $0 == " " }).first.map(String.init) ?? ""
        let parts = core.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    // MARK: - Layout

    /// The view's size for this grid: SwiftTerm makes its rows and columns from its frame, so the
    /// frame is the grid. Half a cell more each way, so rounding never loses a column or a row.
    public func frame(cellWidth: Double, cellHeight: Double) -> (width: Double, height: Double) {
        ((Double(cols) + 0.5) * cellWidth, (Double(rows) + 0.5) * cellHeight)
    }

    /// The text size to start at: the largest whole size up to `preferred` at which every row fits
    /// in `height`, so the prompt at the bottom shows without scrolling; the columns pan sideways.
    /// Never below `minimum`: tiny text isn't a fit.
    public static func fittedFontSize(rows: Int, height: Double, preferred: Double, minimum: Double,
                                      lineHeight: (Double) -> Double) -> Double {
        var size = preferred.rounded(.down)
        while size > minimum, Double(rows) * lineHeight(size) > height {
            size -= 1
        }
        return max(size, minimum)
    }

    /// Where to scroll so the cursor shows: the offset that keeps `cursor` (a cell's start and
    /// end, in points) inside `visible`, moving as little as possible, within `0...content - visible`.
    public static func reveal(cursor: ClosedRange<Double>, offset: Double, visible: Double, content: Double) -> Double {
        let maxOffset = max(0, content - visible)
        var target = offset
        if cursor.upperBound > offset + visible { target = cursor.upperBound - visible }
        if cursor.lowerBound < target { target = cursor.lowerBound }
        return min(max(target, 0), maxOffset)
    }
}
