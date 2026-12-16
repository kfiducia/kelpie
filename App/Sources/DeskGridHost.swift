import HerdrKit
import SwiftUI
import UIKit

/// Keep desk size: hosts SwiftTerm's view at the desk's grid, wider (and maybe taller) than the
/// phone. Drag to pan along the lines, pinch to change the text size. The text is sized so every
/// row fits (refitted when the keyboard comes or goes), the cursor stays in sight while the
/// person types, and SwiftTerm keeps its own scrollback.
struct DeskGridHost: UIViewRepresentable {
    let session: TerminalSession

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = DeskScrollView()
        scroll.backgroundColor = .clear
        // Panned by our own gesture below, never by the scroll view's: SwiftTerm's view takes
        // one-finger drags for itself while a program tracks the mouse.
        scroll.isScrollEnabled = false
        scroll.clipsToBounds = true
        scroll.addSubview(session.view)
        let coordinator = context.coordinator
        coordinator.scroll = scroll
        scroll.onResize = { [weak coordinator] in coordinator?.boundsChanged() }
        session.onGrid = { [weak coordinator] in coordinator?.gridChanged() }
        // The person typed: show the cursor even if they panned away just now.
        session.onReveal = { [weak coordinator] in coordinator?.revealCursor(force: true) }

        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.panned(_:)))
        pan.delegate = coordinator
        pan.maximumNumberOfTouches = 1
        scroll.addGestureRecognizer(pan)
        coordinator.pan = pan
        // SwiftTerm's scrollback waits for ours to decline: a drag that pans the grid doesn't
        // also scroll the lines inside it.
        session.view.panGestureRecognizer.require(toFail: pan)
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.pinched(_:)))
        scroll.addGestureRecognizer(pinch)
        // Drag down into the keyboard to put it away. It works in screen points, so panning the grid
        // doesn't move where the keyboard's top is; it runs alongside the pans above.
        // Kept on the session, so a host made again doesn't add a second one.
        let dismiss = session.keyboardDragDismiss ?? KeyboardDragDismiss(on: session.view)
        session.keyboardDragDismiss = dismiss
        dismiss.allowed = { [weak coordinator] in !(coordinator?.panningSideways ?? false) }
        // The attach may have sized the view already.
        coordinator.gridChanged()
        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    static func dismantleUIView(_ uiView: UIScrollView, coordinator: Coordinator) {
        coordinator.session.onGrid = nil
        coordinator.session.onReveal = nil
        coordinator.coast?.stopAnimation(true)
        coordinator.refitting?.cancel()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let session: TerminalSession
        weak var scroll: UIScrollView?
        weak var pan: UIPanGestureRecognizer?
        /// The height the text was last fitted to.
        private var fittedHeight: CGFloat = 0
        private var startSize: CGFloat = 14
        private var startOffset: CGPoint = .zero
        /// Which way the current drag pans, decided when it starts.
        private var axis: NSLayoutConstraint.Axis = .horizontal
        /// The person panned by hand just now: don't snap back to the cursor yet.
        private var pannedAt: ContinuousClock.Instant?
        fileprivate var coast: UIViewPropertyAnimator?
        /// A refit waiting for the height to settle.
        fileprivate var refitting: Task<Void, Never>?

        /// A sideways pan is under way (the keyboard isn't dragged away meanwhile).
        var panningSideways: Bool {
            guard let pan, axis == .horizontal else { return false }
            return pan.state == .began || pan.state == .changed
        }

        init(session: TerminalSession) { self.session = session }

        func gridChanged() {
            guard let scroll, session.grid != nil else { return }
            scroll.contentSize = session.view.frame.size
            if fittedHeight == 0, refit() { return }
            clampOffset()
            // A pan under way carries on from where the grid is now, not from before the refit.
            if let pan, pan.state == .changed {
                let t = pan.translation(in: scroll)
                startOffset = CGPoint(x: scroll.contentOffset.x + t.x, y: scroll.contentOffset.y + t.y)
            }
            revealCursor()
        }

        /// The keyboard came or went, or the phone turned: fit the rows to the new height, once
        /// it has stopped changing (an interactive keyboard dismissal changes it every frame).
        func boundsChanged() {
            guard let scroll, session.grid != nil else { return }
            clampOffset()
            revealCursor(force: true)
            refitting?.cancel()
            guard abs(scroll.bounds.height - fittedHeight) > 1 else { return }
            refitting = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                refitting = nil
                if !refit() { revealCursor(force: true) }
            }
        }

        /// Every row on screen if it can be, so the prompt at the bottom shows; the columns pan
        /// sideways. No larger than the person's size, no smaller than 9 pt: below that the
        /// rows pan up and down instead. True when the text size changed (it lays out again).
        @discardableResult
        private func refit() -> Bool {
            guard let scroll, let grid = session.grid, scroll.bounds.height > 0 else { return false }
            fittedHeight = scroll.bounds.height
            let want = session.deskPreferredFontSize ?? session.fontSize
            session.deskPreferredFontSize = want
            let fit = DeskGrid.fittedFontSize(
                rows: grid.rows, height: scroll.bounds.height, preferred: want, minimum: 9,
                lineHeight: { EchoOverlay.cellSize(for: TerminalFont.uiFont(size: $0)).height }
            )
            guard fit != session.fontSize else { return false }
            // Lays out again and comes back through gridChanged.
            session.fontSize = fit
            return true
        }

        private func maxOffset() -> CGPoint {
            guard let scroll else { return .zero }
            return CGPoint(x: max(0, scroll.contentSize.width - scroll.bounds.width),
                           y: max(0, scroll.contentSize.height - scroll.bounds.height))
        }

        private func clampOffset() {
            guard let scroll else { return }
            let most = maxOffset()
            scroll.contentOffset = CGPoint(x: min(max(scroll.contentOffset.x, 0), most.x),
                                           y: min(max(scroll.contentOffset.y, 0), most.y))
        }

        /// Scrolls just enough to show the cursor, both ways. Not for a moment after the person
        /// panned by hand (unless `force`): they're reading somewhere else.
        func revealCursor(force: Bool = false) {
            guard let scroll, session.grid != nil else { return }
            if !force, let pannedAt, ContinuousClock.now - pannedAt < .milliseconds(1500) { return }
            coast?.stopAnimation(true)
            let cursor = session.cursorRect
            let content = scroll.contentSize
            let x = DeskGrid.reveal(cursor: Double(cursor.minX)...Double(cursor.maxX), offset: scroll.contentOffset.x,
                                    visible: scroll.bounds.width, content: content.width)
            let y = DeskGrid.reveal(cursor: Double(cursor.minY)...Double(cursor.maxY), offset: scroll.contentOffset.y,
                                    visible: scroll.bounds.height, content: content.height)
            scroll.contentOffset = CGPoint(x: x, y: y)
        }

        /// Pans the grid along the axis the drag started on.
        @objc func panned(_ pan: UIPanGestureRecognizer) {
            guard let scroll else { return }
            let most = maxOffset()
            switch pan.state {
            case .began:
                coast?.stopAnimation(true)
                startOffset = scroll.contentOffset
                pannedAt = .now
            case .changed:
                let t = pan.translation(in: scroll)
                if axis == .horizontal {
                    scroll.contentOffset.x = min(max(startOffset.x - t.x, 0), most.x)
                } else {
                    scroll.contentOffset.y = min(max(startOffset.y - t.y, 0), most.y)
                }
                pannedAt = .now
            case .ended:
                pannedAt = .now
                // A flick carries on a little, easing out, as a scroll view's would.
                let v = pan.velocity(in: scroll)
                let horizontal = axis == .horizontal
                let target = horizontal
                    ? min(max(scroll.contentOffset.x - v.x * 0.25, 0), most.x)
                    : min(max(scroll.contentOffset.y - v.y * 0.25, 0), most.y)
                let animator = UIViewPropertyAnimator(duration: 0.45, curve: .easeOut) {
                    if horizontal { scroll.contentOffset.x = target } else { scroll.contentOffset.y = target }
                }
                animator.startAnimation()
                coast = animator
            case .cancelled, .failed:
                pannedAt = .now
            default: break
            }
        }

        @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began: startSize = session.fontSize
            case .changed:
                // Whole points only. Smaller than the phone-sized view allows: at 6 pt a wide
                // grid fits enough to see where things are.
                let size = (startSize * pinch.scale).rounded()
                let clamped = min(max(size, 6), 28)
                if clamped != session.fontSize { session.fontSize = clamped }
            case .ended:
                // The person's own size now: refitting for the keyboard goes no larger.
                session.deskPreferredFontSize = session.fontSize
                revealCursor(force: true)
            default: break
            }
        }

        /// A sideways drag pans when the grid is wider than the screen. An up-and-down one pans
        /// when it's taller and there's more to see that way; otherwise it's SwiftTerm's
        /// scrollback. A drag with no speed yet goes by how far it moved.
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer, pan === self.pan, let scroll else { return true }
            let v = pan.velocity(in: scroll)
            let d = v == .zero ? pan.translation(in: scroll) : v
            guard d != .zero else { return false }
            let most = maxOffset()
            if abs(d.x) > abs(d.y) * 1.2 {
                axis = .horizontal
                return most.x > 1
            }
            guard abs(d.y) > abs(d.x) else { return false }
            axis = .vertical
            // Dragging down shows what's above, up shows what's below.
            return d.y > 0 ? scroll.contentOffset.y > 1 : scroll.contentOffset.y < most.y - 1
        }

        /// Sideways, it runs alongside SwiftTerm's gestures (a program tracking the mouse claims
        /// one-finger drags). Up and down, it doesn't share the drag with SwiftTerm's own pans.
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard gesture === pan, axis == .vertical else { return true }
            return !(other is UIPanGestureRecognizer && other.view === session.view)
        }
    }
}

/// Says when its size changes (the keyboard came or went, the phone turned).
private final class DeskScrollView: UIScrollView {
    var onResize: (() -> Void)?
    private var lastSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastSize else { return }
        lastSize = bounds.size
        onResize?()
    }
}
