import Foundation
import HerdrKit
import SwiftTerm
import UIKit

/// SwiftTerm's view, telling apart what the person types from what the terminal
/// engine answers by itself (device attributes, cursor reports, colours).
final class HerdrTerminalView: TerminalView {
    /// Called on the main thread with an engine reply.
    var onAutomaticReply: ((ArraySlice<UInt8>) -> Void)?

    // Keyboard traits SwiftTerm doesn't declare, so UIKit would use its defaults (on). It finds
    // them by selector, hence `@objc`. `apply(_:)` sets the first two from `TerminalTyping.traits`;
    // Writing Tools is always off.
    @objc var inlinePredictionType: UITextInlinePredictionType = .no
    @objc var mathExpressionCompletionType: UITextMathExpressionCompletionType = .no
    /// Writing Tools would rewrite text the program on the other end already has.
    @objc var writingToolsBehavior: UIWritingToolsBehavior = .none

    /// Traits changed while the keyboard was composing: it's refreshed once that's over.
    private(set) var needsKeyboardRefresh = false

    /// Takes the traits; the keyboard reads them when it appears, so one that's up is refreshed.
    func apply(_ traits: TerminalTyping.Traits) {
        autocorrectionType = traits.autocorrect ? .yes : .no
        spellCheckingType = traits.spellCheck ? .yes : .no
        inlinePredictionType = traits.inlinePrediction ? .yes : .no
        mathExpressionCompletionType = traits.mathCompletion ? .yes : .no
        needsKeyboardRefresh = true
        refreshKeyboardIfNeeded()
    }

    /// Makes the keyboard forget what was typed to the program before (a correction must not
    /// send backspaces into the one there now) and read the traits again. It stays up. Not
    /// while composing: that would drop the marked text.
    func refreshKeyboardIfNeeded() {
        guard needsKeyboardRefresh else { return }
        guard markedTextRange == nil else { return waitForComposition() }
        needsKeyboardRefresh = false
        resetInputBuffer()
        if isFirstResponder { reloadInputViews() }
    }

    private var compositionWait: Task<Void, Never>?

    /// A cancelled composition sends nothing and SwiftTerm doesn't say it ended: look again
    /// until it has.
    private func waitForComposition() {
        guard compositionWait == nil else { return }
        compositionWait = Task { [weak self] in
            while self?.markedTextRange != nil {
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.compositionWait = nil
            self?.refreshKeyboardIfNeeded()
        }
    }

    // Engine replies arrive here; typing goes through `send(data:)` to the delegate.
    nonisolated override func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        Task { @MainActor [weak self] in self?.onAutomaticReply?(bytes[...]) }
    }

    /// The keyboard went away (the bar's key, a drag down, another screen): let go of a held
    /// Ctrl, or it would apply to a tap (a Ctrl+click) or the first key once it's back.
    override func resignFirstResponder() -> Bool {
        controlModifier = false
        return super.resignFirstResponder()
    }

    /// Shift+Return on a hardware keyboard: a new line, as the ⇧↵ key sends.
    var onShiftReturn: (() -> Void)?

    /// An iPad or Bluetooth keyboard's Shift+Return types a new line instead of sending (the
    /// on-screen keyboard never says Shift is down, hence the ⇧↵ key). Taken out before SwiftTerm
    /// sees it; its release then sends nothing, as the press was never reported. Not while a
    /// keyboard is composing (marked text): Return there belongs to the input method.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let onShiftReturn, markedTextRange == nil else { return super.pressesBegan(presses, with: event) }
        let shiftReturn = presses.filter { press in
            guard let key = press.key else { return false }
            let mods = key.modifierFlags.intersection([.shift, .control, .alternate, .command])
            return mods == .shift && (key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keypadEnter)
        }
        guard !shiftReturn.isEmpty else { return super.pressesBegan(presses, with: event) }
        onShiftReturn()
        let rest = presses.subtracting(shiftReturn)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
}

/// One open terminal: SwiftTerm's view, attached live over the machine's framed
/// connection, sized to the phone, with local echo for slow links.
///
/// Or, keeping the desk's size (`terminal.keepDeskSize`): watched as an observer at the
/// Mac's grid, typed into through a second viewer that says that same size (see `DeskGrid`),
/// so the pane on the Mac never shrinks to the phone.
@MainActor
final class TerminalSession: NSObject {
    let address: String
    let view: HerdrTerminalView
    /// Shows the desk's grid instead of resizing the terminal to the phone.
    let keepsDeskSize: Bool
    /// Keep desk size: the desk's grid, and what the typing viewer last told the core.
    private(set) var grid: DeskGrid?
    /// The machine's connection dropped and waiting for the next one gave up ("Couldn't
    /// reconnect"): a refresh must attach anew. Never set when the program ended or the attach
    /// itself was refused: those keep their message on screen.
    var needsReattach: Bool { phase == .ended && lostConnection }
    private var lostConnection = false

    /// Whether an attach failed because the connection closed, not because the core said no or
    /// was slow (a timeout on a live link): only then is waiting for the next connection right.
    private static func lostConnection(_ error: Error) -> Bool {
        if case RPCError.closed = error { return true }
        return false
    }
    /// Keep desk size: the observer's channel, the one drawn. `target` is the typing viewer.
    private var watching: UInt32?
    /// Keep desk size: the view was sized for a new grid or text size; the host lays out again.
    var onGrid: (() -> Void)?
    /// Keep desk size: the person typed and the screen answered; the host shows the cursor.
    var onReveal: (() -> Void)?
    private var lastTyped: ContinuousClock.Instant?
    /// Keep desk size: the text size the person chose (saved size, pinch, Larger/Smaller text).
    /// Fitting the rows to the screen goes no larger, so the keyboard coming and going keeps it.
    var deskPreferredFontSize: CGFloat?
    /// Drag down into the keyboard to put it away; one per session, however often the host is made.
    var keyboardDragDismiss: KeyboardDragDismiss?
    /// The bar above the keyboard (`view.inputAccessoryView`); it holds the session weakly.
    private var keyboardBar: KeyboardBarState!
    /// Each terminal's session still letting go (putting the size back, then detaching). The next
    /// session on it attaches after that, or a restore landing late (a quick switch to the chat and
    /// back) could leave the Mac's pane at the wrong size.
    private static var lettingGo: [String: Task<Void, Never>] = [:]
    /// Keep desk size: the rows and columns SwiftTerm last made from the frame.
    private var viewGrid: (cols: Int, rows: Int)?
    /// Keep desk size: the frame is in between sizes on purpose (text size changing, or being nudged).
    private var reframing = false
    /// Shown for a few seconds once the terminal is live (e.g. why it isn't at the desk's size).
    var noticeWhenLive: String?
    private var client: FramedClient
    /// Which of the machine's connections `client` is; a newer one means re-attach.
    private(set) var epoch: Int
    /// Waits for the machine's next connection after this one dropped (nil: gave up).
    private let reconnect: (Int) async -> (FramedClient, Int)?
    /// Where typing goes right now; nil while (re)attaching, so keys aren't sent into the void.
    private var target: (client: FramedClient, channel: UInt32)?
    /// Shows predicted keys over the terminal (local echo).
    let echoLayer = EchoOverlay()

    private enum Phase { case waitingForSize, attaching, live, reattaching, ended, closed }
    private var phase = Phase.waitingForSize
    private var attachment: TerminalAttachment?
    /// The terminal's size before the phone attached: put back on close so the desktop pane reflows home.
    private var originalSize: (cols: Int, rows: Int)?
    /// The size the view wants now, even while attaching.
    private var wantedSize: (cols: Int, rows: Int)?
    private var sentSize: (cols: Int, rows: Int)?
    private var pumping: Task<Void, Never>?
    private var resizeDebounce: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    /// Everything the screen sends goes through this one queue, in order: typing,
    /// engine replies, resizes, and finally the close.
    private enum Outgoing { case typed(Data), automatic(Data), resize(Int, Int), detach }
    private let outgoing: AsyncStream<Outgoing>.Continuation
    private let outgoingStream: AsyncStream<Outgoing>
    private var sender: Task<Void, Never>?

    /// A copy of the screen the phone can read (SwiftTerm keeps its own private):
    /// fed the same bytes, so local echo knows the cursor and what's in each cell.
    private let mirrorDelegate = MirrorDelegate()
    private lazy var mirror = SwiftTerm.Terminal(delegate: mirrorDelegate, options: TerminalOptions(cols: 80, rows: 24))
    private var echo = LocalEcho()
    private var scrolledBack = false

    /// Status for the screen: nil while live.
    var onStatus: ((String?) -> Void)?
    /// The last real status sent (not a passing notice), the screen's own messages included.
    private var status: String?
    /// The notice the capsule shows now, if any.
    private var notice: String?
    /// Clears a passing notice ("Copied to clipboard") from the status capsule.
    private var noticeExpiry: Task<Void, Never>?
    var fontSize: CGFloat { didSet { applyFont() } }

    /// The person's Autocorrect choice. It only counts while `terminal` has an agent in front.
    /// A corrected word is replaced in the terminal by backspaces and the new text (SwiftTerm's
    /// `replace(_:withText:)`).
    var autocorrect = false {
        didSet { applyTraits() }
    }
    /// The terminal as the list has it now (nil: unknown), for what runs in front.
    var terminal: HerdrKit.Terminal? {
        didSet { applyTraits() }
    }
    private var traits = TerminalTyping.traits(autocorrect: false, terminal: nil)

    /// Only a change reaches the keyboard: `terminal` changes with every status.
    private func applyTraits() {
        let now = TerminalTyping.traits(autocorrect: autocorrect, terminal: terminal)
        guard now != traits else { return }
        traits = now
        view.apply(now)
    }

    init(address: String, client: FramedClient, epoch: Int, fontSize: CGFloat, keepsDeskSize: Bool = false,
         reconnect: @escaping (Int) async -> (FramedClient, Int)?) {
        self.address = address
        self.keepsDeskSize = keepsDeskSize
        self.client = client
        self.epoch = epoch
        self.reconnect = reconnect
        self.fontSize = fontSize
        self.view = HerdrTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        (outgoingStream, outgoing) = AsyncStream<Outgoing>.makeStream(bufferingPolicy: .unbounded)
        super.init()
        startSender()
        view.terminalDelegate = self
        view.onAutomaticReply = { [weak self] bytes in self?.outgoing.yield(.automatic(Data(bytes))) }
        view.nativeBackgroundColor = UIColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        view.optionAsMetaKey = true
        // With the keyboard down, a tap brings it back even while the program tracks the mouse
        // (otherwise SwiftTerm sends that tap as a click). With it up, taps click as usual.
        view.tapFocusesBeforeMouseReporting = true
        // Our bar above the keyboard, not SwiftTerm's (KeyboardBar.swift).
        keyboardBar = KeyboardBarState(session: self)
        view.inputAccessoryView = KeyboardBarHost(state: keyboardBar)
        view.onShiftReturn = { [weak self] in self?.press(.newline) }
        applyFont()
        echoLayer.isUserInteractionEnabled = false
        view.addSubview(echoLayer)
        // At the desk's size the phone's own size doesn't matter: attach straight away (the
        // observer's size is ignored), and the grid sizes the view. Next turn, once the screen
        // is listening for status.
        if keepsDeskSize { Task { [weak self] in self?.attach(cols: 80, rows: 24) } }
    }

    private func applyFont() {
        let font = TerminalFont.uiFont(size: fontSize)
        if keepsDeskSize, let grid {
            // The frame is the grid, so it changes with the text. Larger text grows the frame first,
            // smaller text shrinks it after: either way it holds more cells for a moment, never
            // fewer, which would cut lines short.
            let cell = EchoOverlay.cellSize(for: font)
            let frame = grid.frame(cellWidth: cell.width, cellHeight: cell.height)
            reframing = true
            if frame.width > view.frame.width { setFrame(frame) }
            view.font = font
            reframing = false
            setFrame(frame)
        } else {
            view.font = font
        }
        echoLayer.font = font
        echo.reset()
        redrawEcho()
    }

    // MARK: - Status

    /// Whether the terminal is attached and live.
    var isLive: Bool { phase == .live }

    /// A real status (or nil, live): it replaces any passing notice. The screen sends its own
    /// messages ("Couldn't read that photo.") through here too, so a notice never covers them
    /// and its timer never clears them.
    func report(_ text: String?) {
        noticeExpiry?.cancel()
        noticeExpiry = nil
        notice = nil
        status = text
        onStatus?(text)
    }

    /// A short notice in the status capsule, gone after two seconds. Never covers a real status
    /// like "Reconnecting…", and never clears one that arrives meanwhile.
    private func flash(_ text: String, for duration: Duration = .seconds(2)) {
        guard status == nil else { return }
        noticeExpiry?.cancel()
        notice = text
        onStatus?(text)
        noticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: duration)
            // Clear only the notice itself: anything shown since stays.
            guard let self, !Task.isCancelled, status == nil, notice == text else { return }
            noticeExpiry = nil
            notice = nil
            onStatus?(nil)
        }
    }

    // MARK: - Attaching

    /// Live: clear "Connecting…", then show the notice waiting for this, if any.
    private func wentLive() {
        report(nil)
        if let text = noticeWhenLive {
            noticeWhenLive = nil
            flash(text, for: .seconds(5))
        }
    }

    /// Attaches at the size the view has now; later size changes resize the terminal.
    private func attach(cols: Int, rows: Int) {
        guard phase == .waitingForSize else { return }
        phase = .attaching
        report("Connecting…")
        pumping = Task { [weak self] in
            await self?.stream(cols: cols, rows: rows, while: .attaching)
        }
    }

    /// The connection dropped: wait for the machine's next one and attach again, in place.
    private func reattach() {
        guard phase == .live else { return }
        phase = .reattaching
        target = nil
        attachment = nil
        watching = nil
        echo.reset()
        redrawEcho()
        report("Reconnecting…")
        pumping = Task { [weak self] in
            guard let self else { return }
            guard let (client, epoch) = await reconnect(epoch) else {
                if phase == .reattaching {
                    phase = .ended
                    lostConnection = true
                    report("Couldn't reconnect. Close and pull down on the list to try again.")
                }
                return
            }
            guard phase == .reattaching else { return }
            self.client = client
            self.epoch = epoch
            let size = wantedSize ?? sentSize ?? (80, 24)
            await stream(cols: size.cols, rows: size.rows, while: .reattaching)
        }
    }

    /// Opens the stream and pumps it until it ends. `expected` is the phase that asked for it.
    private func stream(cols: Int, rows: Int, while expected: Phase) async {
        if let previous = Self.lettingGo[address] {
            await previous.value
            if Self.lettingGo[address] == previous { Self.lettingGo[address] = nil }
            guard phase == expected else { return }
        }
        if keepsDeskSize {
            await streamAtDeskSize(cols: cols, rows: rows, while: expected)
            return
        }
        do {
            let attached = try await client.attach(terminal: address, cols: cols, rows: rows)
            // Done was pressed meanwhile: let go at once, putting the size back.
            guard phase == expected else {
                await client.resize(attached.channel, cols: originalSize?.cols ?? attached.terminal.cols,
                                    rows: originalSize?.rows ?? attached.terminal.rows)
                await client.detach(attached.channel)
                return
            }
            if expected == .reattaching {
                // The core repaints from its own copy of the screen: start from a clean one.
                view.resetToInitialState()
                mirror.resetToInitialState()
            } else {
                originalSize = (attached.terminal.cols, attached.terminal.rows)
            }
            attachment = attached
            target = (client, attached.channel)
            sentSize = (cols, rows)
            phase = .live
            mirror.resize(cols: cols, rows: rows)
            // The view may have changed size while the attach was on its way.
            if let wanted = wantedSize, wanted != (cols, rows) { scheduleResize(wanted) }
            wentLive()
            // The keyboard stays down: most answers are a key or two from the quick-key strip.
            await pump(attached)
        } catch {
            if phase == expected {
                phase = .ended
                // The connection went (not the core refusing): coming back may attach again.
                lostConnection = Self.lostConnection(error)
                report(Close.isGone(error) ? "This terminal was closed on its machine. Go back and pick another."
                                           : "Couldn't open this terminal: \(error.localizedDescription)")
            }
        }
    }

    /// Keep desk size: an observer to draw, which keeps the desk's grid and hears when it changes,
    /// and a viewer to type through at that same size. The phone's size is never sent.
    private func streamAtDeskSize(cols: Int, rows: Int, while expected: Phase) async {
        do {
            let watch = try await client.attach(terminal: address, cols: cols, rows: rows, observe: true,
                                                resizeNotifications: true)
            let desk = DeskGrid(cols: watch.terminal.cols, rows: watch.terminal.rows)
            // `resumed`: if the desk resized in between, this one waits to take the size until
            // the next key, which says the new size first.
            let typing: TerminalAttachment
            do {
                typing = try await client.attach(terminal: address, cols: desk.cols, rows: desk.rows, history: 0,
                                                 resumed: true)
            } catch {
                await client.detach(watch.channel)
                throw error
            }
            // Done was pressed meanwhile: let go of both. There's no size to put back.
            guard phase == expected else {
                await client.detach(typing.channel)
                await client.detach(watch.channel)
                return
            }
            // The typing viewer's copy of the screen is never drawn, so never credited: the core
            // stops sending it once its window is full. Read only so its stream ends.
            Task { for await _ in typing.events {} }
            if expected == .reattaching {
                view.resetToInitialState()
                mirror.resetToInitialState()
            }
            grid = desk
            mirror.resize(cols: desk.cols, rows: desk.rows)
            layoutGrid()
            attachment = watch
            watching = watch.channel
            target = (client, typing.channel)
            phase = .live
            wentLive()
            await pump(watch)
        } catch {
            if phase == expected {
                phase = .ended
                // The connection went (not the core refusing): coming back may attach again.
                lostConnection = Self.lostConnection(error)
                report(Close.isGone(error) ? "This terminal was closed on its machine. Go back and pick another."
                                           : "Couldn't open this terminal: \(error.localizedDescription)")
            }
        }
    }

    /// Keep desk size: sizes the view to hold exactly the desk's grid at this text size, at once,
    /// so the repaint that follows a resize lands on a screen of the right size.
    private func layoutGrid() {
        guard let grid else { return }
        let cell = cellSize
        setFrame(grid.frame(cellWidth: cell.width, cellHeight: cell.height))
    }

    /// The cell SwiftTerm draws for the current text size.
    var cellSize: CGSize { EchoOverlay.cellSize(for: view.font) }

    private func setFrame(_ size: (width: Double, height: Double)) {
        view.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        view.layoutIfNeeded()
        checkGrid()
        onGrid?()
    }

    /// Keep desk size: SwiftTerm makes its rows and columns from the frame, and our cell size is
    /// worked out separately. If they disagree the screen is the wrong size for what the core
    /// sends: move the frame by the cells missing (or extra), once, and note it if that didn't do it.
    private func checkGrid() {
        guard keepsDeskSize, !reframing, let grid, let seen = viewGrid,
              seen.cols != grid.cols || seen.rows != grid.rows else { return }
        let cell = cellSize
        reframing = true
        view.frame.size.width += CGFloat(grid.cols - seen.cols) * cell.width
        view.frame.size.height += CGFloat(grid.rows - seen.rows) * cell.height
        view.layoutIfNeeded()
        reframing = false
        if let now = viewGrid, now.cols != grid.cols || now.rows != grid.rows {
            Diagnostics.note("desk grid: view is \(now.cols)x\(now.rows), core \(grid.cols)x\(grid.rows), font \(fontSize)")
        }
    }

    /// Keep desk size: the cursor's cell, in the view's points (for scrolling it into sight).
    var cursorRect: CGRect {
        let cell = cellSize
        let buffer = mirror.buffer
        return CGRect(x: CGFloat(buffer.x) * cell.width, y: CGFloat(buffer.y) * cell.height,
                      width: cell.width, height: cell.height)
    }

    /// Sends the queued keys, replies and resizes one after another, to wherever the terminal
    /// is attached now. While re-attaching there's nowhere to send them, so they're dropped.
    private func startSender() {
        let stream = outgoingStream
        // Holds the session until the stream finishes (close/end finish it), so the size
        // restore and the detach queued by close() always go out.
        sender = Task { [self] in
            for await item in stream {
                guard let target = self.target else { continue }
                switch item {
                case .typed(let bytes):
                    self.lastTyped = .now
                    await self.catchUp(target)
                    await target.client.input(target.channel, bytes)
                case .automatic(let bytes):
                    await self.catchUp(target)
                    await target.client.automaticInput(target.channel, bytes)
                case .resize(let cols, let rows): await target.client.resize(target.channel, cols: cols, rows: rows)
                case .detach:
                    await target.client.detach(target.channel)
                    if let watching = self.watching { await target.client.detach(watching) }
                    self.target = nil
                    return
                }
            }
        }
    }

    /// Keep desk size: the desk resized since the typing viewer last said a size. Say the new one
    /// before anything goes through it, or this key (or engine reply) could put the old one back.
    private func catchUp(_ target: (client: FramedClient, channel: UInt32)) async {
        guard var desk = grid, let size = desk.resizeBeforeTyping() else { return }
        grid = desk
        await target.client.resize(target.channel, cols: size.cols, rows: size.rows)
    }

    private func pump(_ attached: TerminalAttachment) async {
        for await event in attached.events {
            switch event {
            case .data(let bytes):
                let slice = ArraySlice([UInt8](bytes))
                view.feed(byteArray: slice)
                mirror.feed(buffer: slice)
                redrawEcho()
                await client.credit(attached.channel, bytes.count)
                if keepsDeskSize, let lastTyped, ContinuousClock.now - lastTyped < .seconds(1) { onReveal?() }
            case .resized(let cols, let rows):
                // Keep desk size: the Mac's pane changed size. The repaint that follows is drawn
                // at the new size, so the screen changes first.
                guard var desk = grid, desk.follow(cols: cols, rows: rows) else { continue }
                grid = desk
                echo.reset()
                mirror.resize(cols: cols, rows: rows)
                layoutGrid()
            case .closed(let why):
                let reason = why["reason"]?.string ?? why["message"]?.string
                end("The program ended" + (reason.map { " (\($0))" } ?? "") + ".")
                return
            case .lost:
                reattach()
                return
            }
        }
    }

    /// The stream is over: no more typing, and no re-attaching on the next size change.
    private func end(_ message: String) {
        guard phase == .live else { return }
        phase = .ended
        attachment = nil
        target = nil
        outgoing.finish()
        report(message)
    }

    /// Puts the desktop's size back, then lets go of the terminal.
    func close() {
        let wasLive = phase == .live
        phase = .closed
        resizeDebounce?.cancel()
        expiry?.cancel()
        noticeExpiry?.cancel()
        guard wasLive else {
            outgoing.finish()
            return
        }
        // `target` stays until the sender has sent these: it clears it after the detach.
        if let original = originalSize { outgoing.yield(.resize(original.cols, original.rows)) }
        outgoing.yield(.detach)
        outgoing.finish()
        attachment = nil
        if let sender { Self.lettingGo[address] = sender }
    }

    // MARK: - Typing

    /// Sends text as if typed (used by the paste-image path).
    func type(_ text: String) {
        guard phase == .live else { return }
        echo.input(.other, at: .now)
        outgoing.yield(.typed(Data(text.utf8)))
        forgetTyped()
    }

    /// The line changed without the soft keyboard (a key from the strip, a paste, a cleared
    /// line, or the shell redrawing it after Tab or Enter): make the keyboard forget what it
    /// thinks is there, so an autocorrection never sends backspaces for text that's gone.
    /// After the current input event, since SwiftTerm may still be updating its buffer.
    private func forgetTyped() {
        DispatchQueue.main.async { [weak view] in view?.resetInputBuffer() }
    }

    enum QuickKey { case up, down, left, right, enter, newline, escape, tab, slash, pageDown, bottom }

    /// A key from the strip under the terminal, sent the way the keyboard would: arrows follow
    /// the program's cursor-key mode (some menus switch to application mode, ESC O A).
    func press(_ key: QuickKey) {
        // A held Ctrl (the bar's ctrl key) doesn't apply to these keys: let it go, so it can't
        // land on some later key or tap instead.
        view.controlModifier = false
        guard phase == .live else { return }
        let app = mirror.applicationCursor
        let bytes: String = switch key {
        case .up: app ? "\u{1b}OA" : "\u{1b}[A"
        case .down: app ? "\u{1b}OB" : "\u{1b}[B"
        case .right: app ? "\u{1b}OC" : "\u{1b}[C"
        case .left: app ? "\u{1b}OD" : "\u{1b}[D"
        case .enter: "\r"
        // Ctrl+J (line feed): a new line in Claude Code's prompt without sending it.
        case .newline: "\n"
        case .escape: "\u{1b}"
        case .tab: "\t"
        // On the keyboard only behind 123: the start of a slash command or skill.
        case .slash: "/"
        // Page Down is the Mac's fn+↓; Ctrl+End jumps to the end (Claude Code: scroll to bottom).
        case .pageDown: "\u{1b}[6~"
        case .bottom: "\u{1b}[1;5F"
        }
        for step in TerminalTyping.steps(for: bytes.utf8, composing: view.markedTextRange != nil) {
            switch step {
            // SwiftTerm sends it through the delegate below, at once: ahead of the key.
            case .commitComposition: view.unmarkText()
            // Takes the marked text out of the keyboard's buffer; none of it was ever sent.
            case .discardComposition: view.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
            case .send:
                echo.input(.other, at: .now)
                outgoing.yield(.typed(Data(bytes.utf8)))
            case .forgetTyped: forgetTyped()
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Clears what's typed on the current line: Ctrl+E (to the end), then Ctrl+U (delete back
    /// to the start). Works in zsh, bash and Claude Code's prompt; a multi-line prompt loses
    /// only the cursor's line.
    func clearLine() {
        type("\u{05}\u{15}")
    }

    /// Uploads an image beside the terminal and types its path, as a desktop paste would.
    func pasteImage(_ data: Data, name: String) async -> String? {
        do {
            let result = try await client.call("terminal.put", [
                "terminal": .string(address), "name": .string(name), "data": .string(data.base64EncodedString()),
            ], timeout: .seconds(120))
            guard let path = result["path"]?.string else { return "The machine didn't say where the image landed." }
            type(path + " ")
            return nil
        } catch {
            return "Couldn't send the image: \(error.localizedDescription)"
        }
    }

    // MARK: - Sizing

    private func scheduleResize(_ size: (cols: Int, rows: Int)) {
        // The keyboard and rotation animate through several sizes: send the last one.
        resizeDebounce?.cancel()
        resizeDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, phase == .live else { return }
            if let sent = sentSize, sent == size { return }
            sentSize = size
            outgoing.yield(.resize(size.cols, size.rows))
        }
    }

    // MARK: - Local echo

    private func redrawEcho() {
        guard !scrolledBack else {
            echoLayer.cells = []
            return
        }
        let buffer = mirror.buffer
        let cells = echo.reconcile(
            cursor: (buffer.x, buffer.y), cols: mirror.cols,
            cell: { [mirror] col, row in mirror.getCharacter(col: col, row: row).map(String.init) },
            now: .now
        )
        echoLayer.frame = CGRect(origin: view.contentOffset, size: view.bounds.size)
        echoLayer.cells = cells
        // A prediction that doesn't come true in time must disappear by itself.
        expiry?.cancel()
        if !echo.isEmpty {
            let wait = echo.wrongAfter + .milliseconds(50)
            expiry = Task { [weak self] in
                try? await Task.sleep(for: wait)
                self?.redrawEcho()
            }
        }
    }
}

extension TerminalSession: @preconcurrency TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        Diagnostics.burst("terminal size", "terminal size: \(newCols)x\(newRows) (\(phase))")
        wantedSize = (newCols, newRows)
        echo.reset()
        // At the desk's size the frame is the grid: nothing to tell the core, only a check that
        // SwiftTerm made the same grid.
        if keepsDeskSize {
            viewGrid = (newCols, newRows)
            checkGrid()
            return
        }
        switch phase {
        case .waitingForSize:
            attach(cols: newCols, rows: newRows)
        case .live:
            mirror.resize(cols: newCols, rows: newRows)
            scheduleResize((newCols, newRows))
        case .attaching, .reattaching, .ended, .closed:
            break
        }
    }

    /// What the person typed (engine replies go through `HerdrTerminalView`).
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard phase == .live else { return }
        let bytes = Array(data)
        echo.input(LocalEcho.key(bytes), at: .now)
        redrawEcho()
        outgoing.yield(.typed(Data(bytes)))
        if TerminalTyping.rewritesLine(bytes) { forgetTyped() }
        // A composition that just ended: after SwiftTerm has finished with its buffer.
        if view.needsKeyboardRefresh { DispatchQueue.main.async { [weak view] in view?.refreshKeyboardIfNeeded() } }
    }

    func scrolled(source: TerminalView, position: Double) {
        scrolledBack = position < 0.999
        redrawEcho()
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    /// Only web links: terminal output is untrusted, and other schemes can do things.
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        UIApplication.shared.open(url)
    }

    func bell(source: TerminalView) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    /// A program copied text with OSC 52 (Claude Code's `/copy`): put it on the clipboard and say so.
    /// Oversized or non-UTF-8 copies are ignored (`ClipboardWrite`).
    func clipboardCopy(source: TerminalView, content: Data) {
        guard phase == .live, let text = ClipboardWrite.text(from: content) else { return }
        UIPasteboard.general.string = text
        flash("Copied to clipboard")
    }

    /// OSC 52 reads stay refused: a program on another machine must never read the phone's clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// The mirror terminal answers nothing back: the real view already does.
private final class MirrorDelegate: TerminalDelegate {
    func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {}
}

/// Draws predicted characters in the terminal's cells, dimmed so they read as provisional.
final class EchoOverlay: UIView {
    var font: UIFont = .monospacedSystemFont(ofSize: 14, weight: .regular) { didSet { measure() } }
    var cells: [LocalEcho.Cell] = [] { didSet { if cells != oldValue { setNeedsDisplay() } } }
    private var cellSize = CGSize(width: 8, height: 16)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        measure()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func measure() {
        cellSize = Self.cellSize(for: font)
        setNeedsDisplay()
    }

    /// The same cell metrics SwiftTerm uses: the width of "W", ascent + descent + leading, snapped to pixels.
    static func cellSize(for font: UIFont) -> CGSize {
        let scale = UIScreen.main.scale
        let width = ("W" as NSString).size(withAttributes: [.font: font]).width
        let height = font.ascender - font.descender + font.leading
        return CGSize(width: (width * scale).rounded() / scale, height: ceil(height * scale) / scale)
    }

    override func draw(_ rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: UIColor(white: 0.92, alpha: 0.55),
        ]
        for cell in cells {
            let origin = CGPoint(x: CGFloat(cell.col) * cellSize.width, y: CGFloat(cell.row) * cellSize.height)
            (String(cell.char) as NSString).draw(at: origin, withAttributes: attributes)
        }
    }
}
