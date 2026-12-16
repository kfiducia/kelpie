import Foundation

/// Dragging down through the terminal and on into the keyboard puts the keyboard away, as
/// Messages does, instead of reaching for the small button on its bar.
///
/// A full-screen program that tracks the mouse (Claude Code) gets a one-finger drag as wheel
/// presses, so the terminal itself never scrolls and UIKit's interactive dismissal never sees it.
/// The phone watches the same drag and decides here.
public enum KeyboardDrag {
    /// How close above the keyboard's top edge (its bar included) the finger counts as on it.
    public static let reach: Double = 12

    /// Whether this moment of a drag should put the keyboard away: it's up, the drag began above
    /// it (a nudge at the prompt line just above the keyboard is scrolling, not dismissing), the
    /// finger is going down, and it has reached the keyboard. All in screen coordinates.
    public static func dismisses(startY: Double, fingerY: Double, keyboardTop: Double?, movingDown: Bool) -> Bool {
        guard let keyboardTop, movingDown, startY < keyboardTop - reach else { return false }
        return fingerY >= keyboardTop - reach
    }

    /// Shorter than this is just a bar over a hardware keyboard (iPad): nothing to drag into.
    public static let minimumHeight: Double = 120

    /// The keyboard's top edge when it's a real on-screen keyboard docked at the bottom across the
    /// whole width; nil for none, a hardware keyboard's bar, or a floating iPad keyboard (whose
    /// top is mid-screen and says nothing about where a downward drag ends).
    public static func dockedTop(frame: (minY: Double, maxY: Double, width: Double, height: Double),
                                 screen: (maxY: Double, width: Double)) -> Double? {
        guard frame.height >= minimumHeight, frame.width >= screen.width - 1, frame.maxY >= screen.maxY - 1,
              frame.minY < screen.maxY else { return nil }
        return frame.minY
    }
}
