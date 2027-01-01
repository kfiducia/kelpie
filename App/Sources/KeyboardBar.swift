import SwiftTerm
import SwiftUI
import UIKit

/// The bar above the keyboard while typing in a terminal, in place of SwiftTerm's own. Only the
/// keys a phone keyboard lacks or buries: Esc, Ctrl, Tab, / (behind 123 on the keyboard, and where
/// skills start), the arrows, a new line that doesn't send (Shift+Enter), and putting the keyboard
/// away. SwiftTerm's bar also had F1–F10, ~ | - (already on the keyboard), a mouse-reporting toggle
/// and its own key panel.
@MainActor @Observable
final class KeyboardBarState {
    /// Weak: the session owns the view, the view this bar, and the bar this state.
    weak var session: TerminalSession?
    /// Ctrl is held for the next key typed; SwiftTerm lets go of it after that key.
    private(set) var ctrl = false
    @ObservationIgnored private var released: NSObjectProtocol?

    init(session: TerminalSession) {
        self.session = session
        released = NotificationCenter.default.addObserver(
            forName: .terminalViewControlModifierReset, object: session.view, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ctrl = false }
        }
    }

    func toggleCtrl() {
        guard let view = session?.view else { return }
        view.controlModifier.toggle()
        ctrl = view.controlModifier
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// A key from the bar. The session lets go of a held Ctrl, which doesn't apply to these.
    func press(_ key: TerminalSession.QuickKey) {
        session?.press(key)
    }

    /// The view lets go of a held Ctrl as the keyboard goes (`HerdrTerminalView`).
    func hideKeyboard() {
        _ = session?.view.resignFirstResponder()
    }
}

/// Hosts `KeyboardBar` as the terminal's input accessory, styled like the keyboard's own bars.
final class KeyboardBarHost: UIInputView {
    private let host: UIHostingController<KeyboardBar>

    init(state: KeyboardBarState) {
        host = UIHostingController(rootView: KeyboardBar(state: state))
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 40), inputViewStyle: .keyboard)
        autoresizingMask = .flexibleWidth
        allowsSelfSizing = false
        // Above the keyboard there's no safe area to keep clear: without this the home indicator's
        // inset can push the keys up while the keyboard animates.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 40) }
}

struct KeyboardBar: View {
    let state: KeyboardBarState

    var body: some View {
        ViewThatFits(in: .horizontal) {
            keys(.full)
            keys(.compact)
            keys(.tight)
            keys(.squeezed)
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, 8)
    }

    private func keys(_ fit: KeyRowFit) -> some View {
        let minWidth = fit.minWidth
        return HStack(spacing: fit.spacing) {
            KeyCap(id: "bar-esc", label: "Escape", minWidth: minWidth, action: { state.press(.escape) }) {
                Text("esc").font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            KeyCap(id: "bar-ctrl", label: state.ctrl ? "Control, on" : "Control", prominent: state.ctrl,
                   minWidth: minWidth, action: state.toggleCtrl) {
                Text("ctrl").font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            KeyCap(id: "bar-tab", label: "Tab", minWidth: minWidth, action: { state.press(.tab) }) {
                Text("tab").font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            KeyCap(id: "bar-slash", label: "Slash", minWidth: minWidth, action: { state.press(.slash) }) {
                Text("/").font(.system(size: 15, weight: .medium, design: .monospaced))
            }
            ArrowKeys(idPrefix: "bar", fit: fit, press: { state.press($0) })
            NewLineKeyCap(id: "bar-newline", minWidth: minWidth) { state.press(.newline) }
            KeyCap(id: "bar-hide-keyboard", label: "Hide keyboard", minWidth: minWidth, action: state.hideKeyboard) {
                Image(systemName: "keyboard.chevron.compact.down")
            }
        }
    }
}

/// Shift+Enter, drawn as ⇧↵: a new line in Claude Code's prompt without sending it. Sends
/// Ctrl+J, which Claude Code reads as a new line in any terminal.
struct NewLineKeyCap: View {
    let id: String
    var minWidth: CGFloat? = 40
    let action: () -> Void

    var body: some View {
        KeyCap(id: id, label: "New line (Shift+Enter)", minWidth: minWidth, action: action) {
            HStack(spacing: 1) {
                Image(systemName: "shift")
                Image(systemName: "return")
            }
            .padding(.horizontal, minWidth == nil ? 0 : 6)
        }
    }
}
