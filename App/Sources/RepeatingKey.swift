import SwiftUI
import UIKit

/// A key that behaves like a hardware one, except that a swipe never sends anything:
/// - Nothing happens as the finger lands.
/// - A tap (lifted having moved less than `RepeatKeyControl.slop`) sends one, on lift.
/// - Held still for `delay`, it sends one then and one every `interval` until the lift, which
///   adds nothing.
/// - A touch that moves `slop` or more is a swipe (a drag toward another key, a swipe down): it
///   sends nothing more, stops any repeat, and lifting sends nothing.
/// - A cancelled touch, or the key leaving the screen, stops everything.
///
/// SwiftUI draws the key; the touches go to a small UIKit control laid over it, which sees each
/// touch's begin, move, end and cancel directly. A SwiftUI gesture can't tell a cancelled touch
/// from a lifted one, and patching around that kept leaving races between touches.
struct RepeatingKeyCap: View {
    let id: String
    let label: String
    let symbol: String
    var minWidth: CGFloat? = 40
    let action: () -> Void

    @State private var pressed = false

    var body: some View {
        Image(systemName: symbol)
            .modifier(KeyFace(minWidth: minWidth, highlighted: pressed))
            .accessibilityHidden(true)
            .overlay {
                RepeatKeyTouches(id: id, label: label, action: action, pressed: $pressed)
            }
    }
}

/// The touch half of `RepeatingKeyCap`, and its accessibility element.
private struct RepeatKeyTouches: UIViewRepresentable {
    let id: String
    let label: String
    let action: () -> Void
    @Binding var pressed: Bool

    func makeUIView(context: Context) -> RepeatKeyControl {
        let control = RepeatKeyControl()
        control.backgroundColor = .clear
        control.isAccessibilityElement = true
        control.accessibilityTraits = .button
        return control
    }

    func updateUIView(_ control: RepeatKeyControl, context: Context) {
        control.accessibilityLabel = label
        control.accessibilityIdentifier = id
        control.onPress = action
        let pressed = $pressed
        control.onPressedChange = { pressed.wrappedValue = $0 }
    }

    static func dismantleUIView(_ control: RepeatKeyControl, coordinator: ()) {
        control.reset(notify: false)
    }
}

/// One touch at a time, one set of state for it, all of it cleared when that touch ends however
/// it ends. Timers run on the main run loop in common modes, so they fire mid-touch.
final class RepeatKeyControl: UIControl {
    /// How far a finger may move before the touch counts as a swipe, not a key press.
    static let slop: CGFloat = 8
    static let delay: TimeInterval = 0.4
    static let interval: TimeInterval = 0.08

    var onPress: () -> Void = {}
    var onPressedChange: (Bool) -> Void = { _ in }

    /// The touch being followed and where it landed; nil between touches.
    private var touch: UITouch?
    private var start: CGPoint = .zero
    /// This touch moved `slop` or more: a swipe, which sends nothing more.
    private var swiped = false
    /// This touch was held past `delay` and has been sending; the lift adds nothing.
    private var repeated = false
    private var timer: Timer?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let first = touches.first else { return }
        touch = first
        start = first.location(in: self)
        swiped = false
        repeated = false
        setPressed(true)
        schedule(after: Self.delay) { [weak self] in self?.held() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch), !swiped, moved(touch) else { return }
        swiped = true
        stopTimer()
        setPressed(false)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        let tap = !swiped && !repeated && !moved(touch)
        reset()
        if tap { onPress() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        reset()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil, touch != nil else { return }
        reset(notify: false)
        // The key may come back (the keyboard bar does): don't leave it drawn pressed. Only the
        // drawing waits for the next turn, so it isn't changed mid-update; the touch is gone now.
        let unpress = onPressedChange
        DispatchQueue.main.async { unpress(false) }
    }

    /// VoiceOver's double tap: one arrow, no repeat.
    override func accessibilityActivate() -> Bool {
        onPress()
        return true
    }

    /// Forget the current touch, if any, and stop sending. `notify` false while SwiftUI is
    /// taking the key away: its state is going too, and changing it mid-update is an error.
    func reset(notify: Bool = true) {
        stopTimer()
        if touch != nil {
            isHighlighted = false
            if notify { onPressedChange(false) }
        }
        touch = nil
        swiped = false
        repeated = false
    }

    private func held() {
        guard touch != nil, !swiped else { return }
        repeated = true
        onPress()
        schedule(after: Self.interval, repeats: true) { [weak self] in
            guard let self, self.touch != nil, !self.swiped else { return }
            self.onPress()
        }
    }

    private func moved(_ touch: UITouch) -> Bool {
        let now = touch.location(in: self)
        return hypot(now.x - start.x, now.y - start.y) >= Self.slop
    }

    private func setPressed(_ pressed: Bool) {
        isHighlighted = pressed
        onPressedChange(pressed)
    }

    private func schedule(after seconds: TimeInterval, repeats: Bool = false, _ fire: @escaping @MainActor () -> Void) {
        stopTimer()
        let timer = Timer(timeInterval: seconds, repeats: repeats) { _ in
            MainActor.assumeIsolated { fire() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
