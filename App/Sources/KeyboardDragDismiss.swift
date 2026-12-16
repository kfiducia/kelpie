import HerdrKit
import UIKit

/// Puts the keyboard away when a drag in the terminal carries on down into it (`KeyboardDrag`).
///
/// It only watches: the pan runs alongside SwiftTerm's own gestures and never cancels their
/// touches, so the same drag still scrolls the scrollback or reaches the program as wheel presses
/// on its way down. In a plain shell the terminal scrolls itself, and UIKit's interactive
/// dismissal (`keyboardDismissMode`) lets the keyboard follow the finger as well.
@MainActor
final class KeyboardDragDismiss: NSObject, UIGestureRecognizerDelegate {
    private weak var view: UIScrollView?
    /// The keyboard's top edge on screen, its bar included; nil while it's down (or not a docked
    /// on-screen keyboard: `KeyboardDrag.dockedTop`).
    private var keyboardTop: Double?
    /// Where the current drag began, on screen.
    private var startY: Double = 0
    /// Whether a drag may put the keyboard away now (the desk view says no while it pans sideways).
    var allowed: (() -> Bool)?

    init(on view: UIScrollView) {
        self.view = view
        super.init()
        view.keyboardDismissMode = .interactive
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        // One finger: a pinch to zoom low on the screen isn't a drag into the keyboard.
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardHidden(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    @objc private func keyboardChanged(_ note: Notification) {
        // Another app's keyboard (iPad side by side) isn't ours to follow.
        if note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool == false { return }
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let screen = view?.window?.windowScene?.screen else {
            keyboardTop = nil
            return
        }
        keyboardTop = KeyboardDrag.dockedTop(
            frame: (Double(frame.minY), Double(frame.maxY), Double(frame.width), Double(frame.height)),
            screen: (Double(screen.bounds.maxY), Double(screen.bounds.width)))
    }

    @objc private func keyboardHidden(_ note: Notification) { keyboardTop = nil }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let view, let window = view.window, let screen = window.windowScene?.screen else { return }
        // The keyboard's frame is in screen coordinates: bring the finger there too (the same on an
        // iPhone; an iPad window in Stage Manager or Split View sits elsewhere on the screen).
        let point = window.convert(pan.location(in: window), to: screen.coordinateSpace)
        if pan.state == .began { startY = Double(point.y) }
        // While the terminal scrolls itself (a plain shell), UIKit's interactive dismissal lets
        // the keyboard follow the finger: leave it to that rather than snapping it away.
        guard pan.state == .changed, view.isFirstResponder, !view.isDragging, allowed?() ?? true else { return }
        let movingDown = pan.velocity(in: window).y > 0
        if KeyboardDrag.dismisses(startY: startY, fingerY: Double(point.y), keyboardTop: keyboardTop, movingDown: movingDown) {
            _ = view.resignFirstResponder()
        }
    }

    // Alongside SwiftTerm's own pans and taps, never instead of them.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
