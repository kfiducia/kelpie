import HerdrKit
import PhotosUI
import SwiftTerm
import SwiftUI
import UIKit

/// A live terminal, full screen: fits the phone, readable text, pinch to zoom, and a strip of
/// keys (↑ ↓ Enter Esc) for answering prompts without opening the keyboard.
struct TerminalScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let row: Row
    @AppStorage("terminalFontSize") private var fontSize: Double = 14
    /// Off by default: a terminal usually wants exactly what was typed.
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
                // With the keyboard up, its own bar has these keys.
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
                            Label("Autocorrect (not for passwords)", systemImage: "textformat.abc.dottedunderline")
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
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardShown = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardShown = false }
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
            onScreen = true
            open()
            model.viewing(row, open: true, screen: presenceToken)
        }
        .onDisappear {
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
        // The list's alert is under this pushed screen: show answer errors (from the banner) here.
        .alert("Herdr", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } }),
               presenting: model.lastError) { _ in
            Button("OK") { model.lastError = nil }
        } message: { Text($0) }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await sendPhoto(item) }
        }
        // A turn that ends while this is on screen has been seen too (`herdr.seen`, once a turn).
        .onChange(of: model.current(row).item.terminal.turn) { if session != nil, scenePhase == .active { model.opened(row) } }
    }

    private func open() {
        guard session == nil, waiting == nil else { return }
        model.markSeen(row)
        let host = row.machine
        if let client = model.client(for: host) {
            start(client, epoch: model.epoch(for: host))
            return
        }
        // Opened during a reconnect: wait for the machine instead of giving up.
        status = "Reconnecting…"
        waiting = Task {
            let found = await model.awaitClient(for: host, newerThan: -1)
            // The screen closed meanwhile (onDisappear cancelled this): start nothing.
            guard !Task.isCancelled else { return }
            waiting = nil
            guard let (client, epoch) = found else {
                status = model.locked ? "Locked: go back and tap Locked to unlock with Face ID."
                    : "Not connected to this machine. Go back and pull down to reconnect."
                return
            }
            if session == nil { start(client, epoch: epoch) }
        }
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
        if keepDeskSize, !desk { s.noticeWhenLive = "This Mac's herdr can't keep its size: its pane takes the phone's size while you're connected." }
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
/// It never runs off the screen: the full row needs about 311 pt (plus 16 of margin), so on a
/// 375 pt iPhone it fits as is. Narrower (a 320 pt screen, or larger accessibility margins), Enter
/// drops its word and keeps the ↩ icon (273 pt); narrower still, every key shares what's left.
private struct QuickKeyBar: View {
    let session: TerminalSession
    let showKeyboard: () -> Void

    private enum Fit { case full, compact, squeezed }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            keys(.full)
            keys(.compact)
            keys(.squeezed)
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private func keys(_ fit: Fit) -> some View {
        // Squeezed: no minimum width, so the caps (and the arrow pad) shrink to share the row.
        let minWidth: CGFloat? = fit == .squeezed ? nil : 40
        return HStack(spacing: fit == .squeezed ? 3 : 5) {
            KeyCap(id: "key-esc", label: "Escape", minWidth: minWidth, action: { session.press(.escape) }) {
                Text("esc").font(.system(size: 13, weight: .medium, design: .monospaced))
            }
            ArrowPad(squeezed: fit == .squeezed, press: { session.press($0) })
            KeyCap(id: "key-enter", label: "Enter", prominent: true, minWidth: minWidth, action: { session.press(.enter) }) {
                HStack(spacing: 4) {
                    Image(systemName: "return")
                    if fit == .full {
                        Text("enter").font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }
                }
                .padding(.horizontal, fit == .squeezed ? 0 : 8)
            }
            // Claude Code takes Ctrl+J as a new line; Enter would send what's typed so far.
            KeyCap(id: "key-newline", label: "New line", minWidth: minWidth, action: { session.press(.newline) }) {
                Image(systemName: "text.append")
            }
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
private struct KeyCap<Content: View>: View {
    let id: String
    var label: String? = nil
    var prominent = false
    var minWidth: CGFloat? = 40
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: action) {
            content()
                .frame(minWidth: minWidth ?? 0, maxWidth: minWidth == nil ? 40 : nil)
                .frame(height: 30)
                .clipped()
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(prominent ? Color.accentColor : Color(.tertiarySystemFill))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label ?? id)
    }
}

/// One key for all four arrows: press and drag toward a direction to send that arrow;
/// keep dragging to send more (one per step). Lifting ends it.
private struct ArrowPad: View {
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
            .accessibilityIdentifier("key-arrows")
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
