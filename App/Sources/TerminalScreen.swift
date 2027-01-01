import HerdrKit
import PhotosUI
import SwiftTerm
import SwiftUI
import UIKit

/// A live terminal, full screen: fits the phone, readable text, pinch to zoom, and a strip of
/// keys (↑ ↓ Enter Esc ⇧↵) for answering prompts without opening the keyboard.
struct TerminalScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let row: Row
    @AppStorage("terminalFontSize") private var fontSize: Double = 14
    /// For agents only (`TerminalTyping.traits`). Off by default: a terminal usually wants
    /// exactly what was typed.
    @AppStorage("terminalAutocorrect") private var autocorrect = false
    /// Show the Mac's grid (pan and pinch) instead of shrinking its pane to the phone.
    /// Off by default: the terminal fits the phone's width; turn it on in ⋯ to keep the desk's.
    @AppStorage("terminal.keepDeskSize") private var keepDeskSize = false
    @State private var session: TerminalSession?
    @State private var status: String?
    @State private var photo: PhotosPickerItem?
    @State private var pickingPhoto = false
    @State private var sending = false
    @State private var keyboardShown = false
    /// The close dialog is up for this session.
    @State private var closing: Row?
    /// The command sheet (AgentActions.swift).
    @State private var acting = AgentActing()
    /// Still the screen on show: a close that finishes after the person went back (and maybe
    /// opened another session) must not pop that one.
    @State private var onScreen = false
    /// This screen, for presence (`AppModel.viewing`).
    @State private var presenceToken = UUID()
    /// Waiting for the machine to connect before the first attach; cancelled when the screen goes.
    @State private var waiting: Task<Void, Never>?
    /// The machine connection a session here lost, until a newer one attaches: later refreshes
    /// wait past it too, never back onto the model's copy of the dead one.
    @State private var deadEpoch: Int?

    var body: some View {
        // Pushed onto the list's navigation stack: the system back button and the edge swipe
        // both go back (and close the session in onDisappear).
        Group {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    Color(red: 0.11, green: 0.12, blue: 0.14).ignoresSafeArea()
                    if let session {
                        // A new session (the size mode flipped) gets a fresh host.
                        if session.keepsDeskSize {
                            DeskGridHost(session: session).id(ObjectIdentifier(session))
                        } else {
                            TerminalHost(session: session, fontSize: $fontSize).id(ObjectIdentifier(session))
                        }
                    }
                    if let status {
                        Text(status)
                            .font(.footnote)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.thinMaterial, in: Capsule())
                            .padding(.top, 6)
                    }
                    // Another agent waiting on you slides in over the top.
                    WaitingBanner(current: row.agentKey)
                }
                // With the keyboard up, the bar above it has these keys (KeyboardBar.swift).
                if !keyboardShown, let session {
                    QuickKeyBar(session: session, showKeyboard: { _ = session.view.becomeFirstResponder() })
                }
            }
            .background(Color(red: 0.11, green: 0.12, blue: 0.14).ignoresSafeArea())
            .navigationTitle(row.item.terminal.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        // A PhotosPicker inside a Menu never presents: open it from here instead.
                        Button {
                            pickingPhoto = true
                        } label: {
                            Label("Photo library", systemImage: "photo")
                        }
                        Button {
                            pasteClipboardImage()
                        } label: {
                            Label("Paste image from clipboard", systemImage: "doc.on.clipboard")
                        }
                        .disabled(!UIPasteboard.general.hasImages)
                    } label: {
                        Image(systemName: sending ? "hourglass" : "photo.badge.plus")
                    }
                    .accessibilityIdentifier("attach-image")
                    Menu {
                        Button("Clear the line", systemImage: "delete.left") { session?.clearLine() }
                        // Not for passwords: with it on, the keyboard reads and suggests what's typed.
                        Toggle(isOn: $autocorrect) {
                            Label("Autocorrect for agents (not for passwords)", systemImage: "textformat.abc.dottedunderline")
                            Text("Always off in a shell. Can clash with Tab completion")
                        }
                        // Off: while the phone shows it, the Mac's pane shrinks to the phone's size.
                        Toggle(isOn: $keepDeskSize) {
                            Label("Keep the desk's size", systemImage: "desktopcomputer")
                        }
                        Divider()
                        Button("Larger text", systemImage: "textformat.size.larger") { changeTextSize(by: 1) }
                        Button("Smaller text", systemImage: "textformat.size.smaller") { changeTextSize(by: -1) }
                        Divider()
                        ShowOnMacMenu(row: row)
                        Divider()
                        Button("Close session", systemImage: "xmark.circle", role: .destructive) { closing = row }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("more")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            Diagnostics.burst("keyboard", "terminal screen: keyboard shows")
            keyboardShown = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            Diagnostics.burst("keyboard", "terminal screen: keyboard hides")
            keyboardShown = false
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photo, matching: .images)
        // Closed: nothing left to show, back to the list.
        .closeSessionDialog($closing) { if onScreen { dismiss() } }
        .agentActionSheets($acting, closing: $closing)
        // Its own toolbar group: `/close`, `/snooze 1h`, or Claude Code's `/compact`…
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { acting.commanding = row } label: { Image(systemName: "slash.circle") }
                    .accessibilityLabel("Command")
                    .accessibilityIdentifier("command")
            }
        }
        .onAppear {
            Diagnostics.note("terminal screen: shown (\(row.machine))")
            onScreen = true
            open()
            model.viewing(row, open: true, screen: presenceToken)
        }
        .onDisappear {
            Diagnostics.note("terminal screen: gone (\(row.machine))")
            onScreen = false
            model.viewing(row, open: false, screen: presenceToken)
            waiting?.cancel()
            waiting = nil
            session?.close()
        }
        // At the desk's size the text starts fitted to the grid; the saved size is the phone view's.
        .onChange(of: fontSize) { _, size in if session?.keepsDeskSize == false { session?.fontSize = CGFloat(size) } }
        .onChange(of: keepDeskSize) { _, _ in reopen() }
        .onChange(of: autocorrect) { _, on in session?.autocorrect = on }
        // An agent starting or exiting here switches the keyboard while it's up.
        .onChange(of: liveTerminal) { _, terminal in session?.terminal = terminal }
        // The list's alert is under this pushed screen: show answer errors (from the banner) here.
        .alert("Kelpie", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } }),
               presenting: model.lastError) { _ in
            Button("OK") { model.lastError = nil }
        } message: { Text($0) }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await sendPhoto(item) }
        }
        // A turn that ends while this is on screen has been seen too (`herdr.seen`, once a turn).
        .onChange(of: model.current(row).item.terminal.turn) { if session != nil, scenePhase == .active { model.opened(row) } }
        // Back from a lock or the background: refresh the session (see `refresh`).
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, onScreen else { return }
            refresh()
        }
    }

    /// This terminal as its machine has it now (`TerminalTyping.terminal`).
    private var liveTerminal: HerdrKit.Terminal? {
        let address = row.item.terminal.address
        return TerminalTyping.terminal(address, on: model.boards[row.machine],
                                       offline: model.offlineSince(host: row.machine, address: address) != nil)
    }

    /// Attaches to the machine's connection. `newerThan`: one that replaced that connection,
    /// waited for even while the model still holds the old one (it may not know yet it died).
    private func open(newerThan dead: Int? = nil) {
        guard session == nil, waiting == nil else { return }
        model.markSeen(row)
        let host = row.machine
        if dead == nil, let client = model.client(for: host) {
            start(client, epoch: model.epoch(for: host))
            return
        }
        // Opened during a reconnect: wait for the machine instead of giving up.
        status = "Reconnecting…"
        waiting = Task {
            let found = await model.awaitClient(for: host, newerThan: dead ?? -1)
            // The screen closed meanwhile (onDisappear cancelled this): start nothing.
            guard !Task.isCancelled else { return }
            waiting = nil
            guard let (client, epoch) = found else {
                status = model.locked ? "Locked: go back and tap Locked to unlock with Face ID."
                    : "Not connected to this machine. Go back and pull down to reconnect."
                return
            }
            if session == nil {
                deadEpoch = nil
                start(client, epoch: epoch)
            }
        }
    }

    /// The screen came back from a lock (or a background visit): a session whose machine's
    /// stream died while iOS suspended the app used to sit at "Couldn't reconnect" until the
    /// person backed out and opened it again. Attach again in place, like a mid-session drop
    /// does; nothing changes when the session is still live, or its program ended.
    private func refresh() {
        guard let session else {
            if status != nil, waiting == nil, scenePhase == .active { open(newerThan: deadEpoch) }
            return
        }
        guard session.needsReattach else {
            Diagnostics.note("terminal screen: back in front, session still attached")
            return
        }
        Diagnostics.note("terminal screen: back in front, attaching again past connection \(session.epoch)")
        // Its connection is the one that died: wait for the machine's next, not the model's
        // copy of the dead one, or the attach fails at once and nothing tries again.
        deadEpoch = session.epoch
        session.close()
        self.session = nil
        status = nil
        open(newerThan: deadEpoch)
    }

    /// The size mode flipped: let go (a phone-sized session puts the desk's size back) and attach again.
    private func reopen() {
        guard session != nil else { return }
        session?.close()
        session = nil
        status = nil
        open()
    }

    private func changeTextSize(by step: Double) {
        if let session, session.keepsDeskSize {
            session.fontSize = min(max(session.fontSize + step, 6), 28)
            // The person's size now: refitting for the keyboard goes no larger.
            session.deskPreferredFontSize = session.fontSize
        } else {
            fontSize = min(max(fontSize + step, 9), 28)
        }
    }

    private func start(_ client: FramedClient, epoch: Int) {
        // Only a core that tells observers when the grid changes can keep the desk's size.
        waiting = Task {
            let hello = await client.hello
            let desk = keepDeskSize && DeskGrid.coreSupports(hello)
            guard !Task.isCancelled else { return }
            waiting = nil
            guard session == nil else { return }
            begin(client, epoch: epoch, keepsDeskSize: desk)
        }
    }

    private func begin(_ client: FramedClient, epoch: Int, keepsDeskSize desk: Bool) {
        let host = row.machine
        let s = TerminalSession(address: row.item.terminal.address, client: client, epoch: epoch,
                                fontSize: CGFloat(fontSize), keepsDeskSize: desk) { [model] epoch in
            await model.awaitClient(for: host, newerThan: epoch)
        }
        s.onStatus = { status = $0 }
        // On screen now: not unread any more (once connected, so a reconnect doesn't lose it).
        model.opened(row)
        s.autocorrect = autocorrect
        s.terminal = liveTerminal
        if keepDeskSize, !desk { s.noticeWhenLive = "This Mac's herdr can't keep its size: its pane takes the phone's size while you're connected." }
        Diagnostics.note("terminal screen: new session on connection \(epoch)\(desk ? ", desk size" : "")")
        session = s
    }

    private func sendPhoto(_ item: PhotosPickerItem) async {
        defer { photo = nil }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            show("Couldn't read that photo.")
            return
        }
        await send(image: data)
    }

    private func pasteClipboardImage() {
        guard let image = UIPasteboard.general.image, let data = image.pngData() else { return }
        Task { await send(image: data, ext: "png") }
    }

    /// Sends as JPEG (photos are often HEIC, which most programs can't read), under 8 MB.
    private func send(image data: Data, ext: String? = nil) async {
        guard let session else { return }
        sending = true
        defer { sending = false }
        var payload = data
        var name = "image-\(Int(Date().timeIntervalSince1970)).\(ext ?? "jpg")"
        if ext == nil, let image = UIImage(data: data) {
            payload = image.jpegData(compressionQuality: 0.85) ?? data
        }
        if payload.count > 8_000_000, let image = UIImage(data: data) {
            payload = image.jpegData(compressionQuality: 0.5) ?? payload
            name = "image-\(Int(Date().timeIntervalSince1970)).jpg"
        }
        if let error = await session.pasteImage(payload, name: name) {
            session.report(error)
        } else if session.isLive {
            // Sent: clear an earlier photo error, but never a status like "Reconnecting…".
            session.report(nil)
        }
    }

    /// The screen's own message, through the session once there is one, so its copy notice
    /// (OSC 52) neither covers the message nor clears it.
    private func show(_ message: String) {
        if let session { session.report(message) } else { status = message }
    }
}

/// Hosts SwiftTerm's view, with pinch to change the text size.
private struct TerminalHost: UIViewRepresentable {
    let session: TerminalSession
    @Binding var fontSize: Double

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        session.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(session.view)
        NSLayoutConstraint.activate([
            session.view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            session.view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            session.view.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            // The container's own bottom: SwiftUI already shrinks it for the keyboard, and with the
            // keyboard down it ends above the key strip (the keyboard guide would reach under it).
            session.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinched(_:)))
        container.addGestureRecognizer(pinch)
        context.coordinator.dragDismiss = KeyboardDragDismiss(on: session.view)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.fontSize = $fontSize
    }

    func makeCoordinator() -> Coordinator { Coordinator(fontSize: $fontSize) }

    final class Coordinator: NSObject {
        var fontSize: Binding<Double>
        private var startSize: Double = 14
        /// Drag down into the keyboard to put it away (kept alive with the view).
        var dragDismiss: KeyboardDragDismiss?

        init(fontSize: Binding<Double>) { self.fontSize = fontSize }

        @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began: startSize = fontSize.wrappedValue
            case .changed:
                // Whole points only: every step reflows the terminal.
                let size = (startSize * Double(pinch.scale)).rounded()
                fontSize.wrappedValue = min(max(size, 9), 28)
            default: break
            }
        }
    }
}

/// Keys for answering prompts without the keyboard: move through the choices, Enter to pick.
/// One row of equal-height key caps, like the keyboard's own bar; Enter is wider and tinted.
///
/// It never runs off the screen. With four arrow keys the full row (Enter with its word, 40 pt
/// keys) only fits an iPad; a phone gets the compact row (Enter keeps just its ↩ icon, 32 pt
/// keys), and a 375 pt iPhone the tight one (28 pt keys). Narrower still (a 320 pt screen, or
/// larger accessibility margins) the four arrows fold into the one drag pad and every key shares
/// what's left.
private struct QuickKeyBar: View {
    let session: TerminalSession
    let showKeyboard: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            keys(.full)
            keys(.compact)
            keys(.tight)
            keys(.squeezed)
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private func keys(_ fit: KeyRowFit) -> some View {
        let minWidth = fit.minWidth
        return HStack(spacing: fit.spacing) {
            KeyCap(id: "key-esc", label: "Escape", minWidth: minWidth, action: { session.press(.escape) }) {
                Text("esc").font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            ArrowKeys(idPrefix: "key", fit: fit, press: { session.press($0) })
            KeyCap(id: "key-enter", label: "Enter", prominent: true, minWidth: minWidth, action: { session.press(.enter) }) {
                HStack(spacing: 4) {
                    Image(systemName: "return")
                    if fit == .full {
                        Text("enter").font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }
                }
                .padding(.horizontal, fit == .full || fit == .compact ? 8 : 0)
            }
            // Shift+Enter: a new line without sending what's typed so far.
            NewLineKeyCap(id: "key-newline", minWidth: minWidth) { session.press(.newline) }
            // A full-screen program scrolls itself: a page at a time, or straight to the newest.
            KeyCap(id: "key-pagedown", label: "Page down", minWidth: minWidth, action: { session.press(.pageDown) }) {
                Image(systemName: "chevron.down.2")
            }
            KeyCap(id: "key-bottom", label: "Scroll to bottom", minWidth: minWidth, action: { session.press(.bottom) }) {
                Image(systemName: "arrow.down.to.line")
            }
            KeyCap(id: "key-keyboard", label: "Show keyboard", minWidth: minWidth, action: showKeyboard) {
                Image(systemName: "keyboard")
            }
        }
    }
}

/// A key: fixed height, rounded, flat like a keyboard key. With no `minWidth` it may shrink
/// below its content's width (the content is clipped) so a squeezed row still fits.
struct KeyCap<Content: View>: View {
    let id: String
    var label: String? = nil
    var prominent = false
    var minWidth: CGFloat? = 40
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: action) {
            content().modifier(KeyFace(minWidth: minWidth, prominent: prominent))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label ?? id)
    }
}

/// How every key looks: 30 pt tall, rounded, flat. `minWidth` nil lets it shrink (clipping its
/// content) up to 40 pt; `highlighted` is a key being held down.
struct KeyFace: ViewModifier {
    var minWidth: CGFloat?
    var prominent = false
    var highlighted = false

    func body(content: Content) -> some View {
        content
            .frame(minWidth: minWidth ?? 0, maxWidth: minWidth == nil ? 40 : nil)
            .frame(height: 30)
            .clipped()
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(prominent ? Color.accentColor
                          : highlighted ? Color.accentColor.opacity(0.35) : Color(.tertiarySystemFill))
            )
            .contentShape(Rectangle())
    }
}

/// How tightly a row of keys is packed, widest first; a bar offers them to `ViewThatFits` in
/// this order. Only the last folds the four arrow keys into the one `ArrowPad`.
enum KeyRowFit {
    /// 40 pt keys; Enter also says "enter".
    case full
    /// 32 pt keys; Enter is just ↩.
    case compact
    /// 28 pt keys: the smallest four separate arrows get before folding into the pad.
    case tight
    /// No minimum: every key shrinks to share the row, and the arrows are one drag pad.
    case squeezed

    var minWidth: CGFloat? {
        switch self {
        case .full: 40
        case .compact: 32
        case .tight: 28
        case .squeezed: nil
        }
    }

    var spacing: CGFloat {
        switch self {
        case .full: 5
        case .compact: 4
        case .tight, .squeezed: 3
        }
    }
}

/// The arrows: four keys ← ↑ ↓ → that send one arrow per tap and repeat while held, or, in a
/// squeezed row, the one drag pad (`ArrowPad`), which needs a quarter of the room.
struct ArrowKeys: View {
    /// "key" gives key-left, key-up, key-down, key-right (and key-arrows for the pad).
    let idPrefix: String
    let fit: KeyRowFit
    let press: (TerminalSession.QuickKey) -> Void

    var body: some View {
        if fit == .squeezed {
            ArrowPad(idPrefix: idPrefix, squeezed: true, press: press)
        } else {
            HStack(spacing: fit.spacing) {
                RepeatingKeyCap(id: "\(idPrefix)-left", label: "Left arrow", symbol: "arrow.left",
                                minWidth: fit.minWidth) { press(.left) }
                RepeatingKeyCap(id: "\(idPrefix)-up", label: "Up arrow", symbol: "arrow.up",
                                minWidth: fit.minWidth) { press(.up) }
                RepeatingKeyCap(id: "\(idPrefix)-down", label: "Down arrow", symbol: "arrow.down",
                                minWidth: fit.minWidth) { press(.down) }
                RepeatingKeyCap(id: "\(idPrefix)-right", label: "Right arrow", symbol: "arrow.right",
                                minWidth: fit.minWidth) { press(.right) }
            }
        }
    }
}

/// One key for all four arrows: press and drag toward a direction to send that arrow;
/// keep dragging to send more (one per step). Lifting ends it. Only for a row too narrow for
/// the four arrow keys (`ArrowKeys`): an earlier bar had just ↑ and ↓ keys, and this pad was
/// how ← and → fit in.
struct ArrowPad: View {
    /// Accessibility identifier is "<prefix>-arrows".
    var idPrefix = "key"
    /// In a squeezed row the pad shrinks with the other keys (up to its usual 48 pt).
    var squeezed = false
    let press: (TerminalSession.QuickKey) -> Void
    /// How far a finger travels for each arrow sent.
    private let step: CGFloat = 22
    @State private var sent = 0
    @State private var axis: Axis?
    @State private var active: TerminalSession.QuickKey?

    var body: some View {
        Image(systemName: icon)
            .frame(minWidth: squeezed ? 0 : 48, maxWidth: 48)
            .frame(height: 30)
            .clipped()
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active == nil ? Color(.tertiarySystemFill) : Color.accentColor.opacity(0.35))
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { drag($0.translation) }
                    .onEnded { _ in
                        sent = 0
                        axis = nil
                        active = nil
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Arrows: drag to move")
            .accessibilityIdentifier("\(idPrefix)-arrows")
            .accessibilityAdjustableAction { direction in
                press(direction == .increment ? .up : .down)
            }
    }

    private var icon: String {
        switch active {
        case .up: "arrow.up"
        case .down: "arrow.down"
        case .left: "arrow.left"
        case .right: "arrow.right"
        default: "arrow.up.and.down.and.arrow.left.and.right"
        }
    }

    private func drag(_ t: CGSize) {
        // The first clear direction decides the axis for this whole drag, so a slightly
        // diagonal swipe down a menu doesn't wander left and right.
        if axis == nil {
            guard max(abs(t.width), abs(t.height)) >= step * 0.6 else { return }
            axis = abs(t.height) >= abs(t.width) ? .vertical : .horizontal
        }
        let distance = axis == .vertical ? t.height : t.width
        let key: TerminalSession.QuickKey = axis == .vertical ? (distance < 0 ? .up : .down) : (distance < 0 ? .left : .right)
        let due = Int((abs(distance) - step * 0.6) / step) + 1
        // Reversing direction mid-drag starts counting again from there.
        if key != active { sent = 0 }
        active = key
        while sent < due {
            press(key)
            sent += 1
        }
    }
}
