import Darwin
import Dispatch
import Foundation
import HerdrKit

/// The confirmation prompt (design section 3 step 7). The name is the phone's own claim,
/// already through `PairingName`'s filter, so it can't carry escape sequences.
public enum ConfirmPrompt {
    /// The phone's name in quotes. Quote marks inside it become apostrophes, so a name can't
    /// close its own quotes and make the rest of the line read as the helper's words.
    public static func quoted(_ name: String) -> String {
        let quotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}", "\u{FF02}"]
        return "\"" + String(name.map { quotes.contains($0) ? "'" : $0 }) + "\""
    }

    /// "a phone calling itself "<name>"", or "a phone that gave no name".
    public static func claim(_ name: String?) -> String {
        name.map { "a phone calling itself " + quoted($0) } ?? "a phone that gave no name"
    }

    public static func offer(_ offer: PairingOffer) -> String {
        let claim = Self.claim(offer.name)
        let who = claim.prefix(1).uppercased() + claim.dropFirst()
        let count = offer.keys.count
        return "\(who) offers \(count) key\(count == 1 ? "" : "s") (\(offer.keyDescriptions.joined(separator: ", ")))."
    }

    public static let typeIt = "Type the code shown on your phone (Enter alone declines):"

    /// Under the prompt after a wrong code.
    public static func wrong(attempt: Int, tries: Int) -> String? {
        guard attempt > 1 else { return nil }
        let left = tries - attempt + 1
        return "That isn't the code. \(left) \(left == 1 ? "try" : "tries") left."
    }

    /// What a typed line may hold: digits and spaces, at most 12 characters (six digits, spaced).
    public static func accepts(_ byte: UInt8, after typed: String) -> Bool {
        typed.count < 12 && (("0"..."9").contains(Character(UnicodeScalar(byte))) || byte == 0x20)
    }
}

/// The terminal: raw mode (no echo, no line buffering; Ctrl-C still raises SIGINT) and the
/// alternate screen, so the code never stays in scrollback. `restore` puts both back; it is safe
/// to call more than once and from the signal path. After it nothing more is drawn (a countdown
/// tick or a resize in flight would land on the normal screen, QR and all): only
/// `writeAfterRestore`, for the one summary line, still writes.
public final class RawTerminal: @unchecked Sendable {
    let input: Int32
    let output: Int32
    private let lock = NSLock()
    private var saved: termios?
    private var onAlternate = false
    private var closed = false

    public init(input: Int32 = 0, output: Int32 = 1) {
        self.input = input
        self.output = output
    }

    public static func isTerminal(_ fd: Int32) -> Bool { isatty(fd) == 1 }

    public func enter() throws {
        try lock.withLock {
            guard saved == nil else { return }
            var original = termios()
            guard tcgetattr(input, &original) == 0 else { throw PairRefusal(Posix.message("Can't read the terminal's settings")) }
            var raw = original
            raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN)
            raw.c_iflag &= ~tcflag_t(IXON)
            withUnsafeMutableBytes(of: &raw.c_cc) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
                // Ctrl-Z and Ctrl-\ would stop or kill the helper without its cleanup.
                cc[Int(VSUSP)] = 0xFF
                cc[Int(VDSUSP)] = 0xFF
                cc[Int(VQUIT)] = 0xFF
            }
            guard tcsetattr(input, TCSAFLUSH, &raw) == 0 else { throw PairRefusal(Posix.message("Can't set the terminal to raw mode")) }
            saved = original
            onAlternate = true
            writeLocked("\u{1B}[?1049h\u{1B}[?25l\u{1B}[H\u{1B}[2J")
        }
    }

    public func restore() {
        lock.withLock {
            if onAlternate {
                writeLocked("\u{1B}[0m\u{1B}[H\u{1B}[2J\u{1B}[?25h\u{1B}[?1049l")
                onAlternate = false
            }
            if var original = saved {
                tcsetattr(input, TCSAFLUSH, &original)
                saved = nil
            }
            closed = true
        }
    }

    /// Draws, unless the terminal has been restored.
    public func write(_ text: String) {
        lock.withLock {
            guard !closed else { return }
            writeLocked(text)
        }
    }

    /// The summary on the normal screen, after `restore`. Never pass the code.
    public func writeAfterRestore(_ text: String) { lock.withLock { writeLocked(text) } }

    public var isRestored: Bool { lock.withLock { closed } }

    private func writeLocked(_ text: String) { _ = try? Posix.write(output, Data(text.utf8)) }

    /// Columns and rows; 80x24 when it can't tell.
    public func size() -> (columns: Int, rows: Int) {
        var w = winsize()
        guard ioctl(output, TIOCGWINSZ, &w) == 0, w.ws_col > 0, w.ws_row > 0 else { return (80, 24) }
        return (Int(w.ws_col), Int(w.ws_row))
    }
}

/// The terminal front end: the QR (or with `--text` the code string), a countdown, the machine
/// name and addresses; then the typed-code prompt; then "Device paired" with `r` to revoke.
public final class TerminalFront: PairFront, @unchecked Sendable {
    enum Mode { case starting, code, confirm, paired, ended }

    let terminal: RawTerminal
    let textMode: Bool
    /// Run inside a herdr terminal: anything connected to herdr can read the pane.
    let inHerdr: Bool
    private let lock = NSLock()
    private var mode = Mode.starting
    private var screen: CodeScreen?
    private var matrix: [[Bool]]?
    private var secondsLeft = 0
    private var prompt: (offer: PairingOffer, attempt: Int, tries: Int)?
    private var typed = ""
    private var status: String?
    private var pairedScreen: PairedScreen?
    private var endMessage: String?
    private var canRetry = false
    private var resize: DispatchSourceSignal?
    private var pairedAt = Date.distantPast
    /// Keys within this long of "Device paired" appearing are ignored: a second Enter after the
    /// code must not dismiss the screen before the fingerprints and `r` were seen.
    var pairedGrace: TimeInterval = 0.6

    public init(terminal: RawTerminal = RawTerminal(), textMode: Bool, inHerdr: Bool) {
        self.terminal = terminal
        self.textMode = textMode
        self.inHerdr = inHerdr
    }

    public static let herdrWarning = "This is a herdr terminal: anything connected to herdr can read this screen. Prefer kelpie-pair --text in a plain terminal, or the desktop app's Pair a phone window."

    public func start(_ send: @escaping @Sendable (FrontCommand) -> Void) {
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: DispatchQueue(label: "kelpie-pair.resize"))
        source.setEventHandler { [weak self] in self?.redraw() }
        source.resume()
        lock.withLock { resize = source }

        let input = terminal.input
        let thread = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 64)
            while true {
                let n = read(input, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0, let self else { break }
                let bytes = Array(buffer[0..<n])
                // An escape sequence (an arrow key) arrives whole: ignore it, but a lone Esc counts.
                if bytes.count > 1 && bytes[0] == 0x1B { continue }
                for byte in bytes {
                    if let command = self.key(byte) { send(command) }
                }
            }
            send(.cancel)
        }
        thread.start()
        redraw()
    }

    /// What one key means in the current mode.
    func key(_ byte: UInt8) -> FrontCommand? {
        let (command, redraw): (FrontCommand?, Bool) = lock.withLock {
            switch mode {
            case .starting:
                return (byte == UInt8(ascii: "q") || byte == 0x1B ? .cancel : nil, false)
            case .code:
                switch byte {
                case UInt8(ascii: "n"), UInt8(ascii: "N"): return (.fresh, false)
                case UInt8(ascii: "q"), UInt8(ascii: "Q"), 0x1B: return (.cancel, false)
                default: return (nil, false)
                }
            case .confirm:
                switch byte {
                case 0x0D, 0x0A:
                    let text = typed
                    typed = ""
                    // Until the next attempt (or the outcome) arrives, nothing more is typed.
                    mode = .starting
                    status = "Checking the code..."
                    return (.confirm(text), true)
                case 0x7F, 0x08:
                    if !typed.isEmpty { typed.removeLast() }
                    return (nil, true)
                case 0x15:
                    typed = ""
                    return (nil, true)
                default:
                    guard ConfirmPrompt.accepts(byte, after: typed) else { return (nil, false) }
                    typed.append(Character(UnicodeScalar(byte)))
                    return (nil, true)
                }
            case .paired:
                guard Date().timeIntervalSince(pairedAt) >= pairedGrace else { return (nil, false) }
                return (byte == UInt8(ascii: "r") || byte == UInt8(ascii: "R") ? .revoke : .done, false)
            case .ended:
                if canRetry && (byte == UInt8(ascii: "n") || byte == UInt8(ascii: "N")) { return (.fresh, false) }
                return (.done, false)
            }
        }
        if redraw { self.redraw() }
        return command
    }

    public func selfTested(_ report: SelfTestReport) {}

    public func showCode(_ screen: CodeScreen) {
        let matrix = textMode ? nil : try? QRMatrix.make(screen.encoded)
        lock.withLock {
            self.screen = screen
            self.matrix = matrix
            secondsLeft = screen.secondsLeft
            mode = .code
            status = nil
            prompt = nil
        }
        redraw()
    }

    public func tick(secondsLeft: Int) {
        lock.withLock { self.secondsLeft = secondsLeft }
        redraw()
    }

    public func ask(_ offer: PairingOffer, attempt: Int, tries: Int) {
        lock.withLock {
            prompt = (offer, attempt, tries)
            typed = ""
            status = nil
            mode = .confirm
        }
        redraw()
    }

    public func busy(_ message: String) {
        lock.withLock { status = message }
        redraw()
    }

    public func paired(_ screen: PairedScreen) {
        // Drop anything typed ahead (a second Enter), then ignore keys for a moment.
        tcflush(terminal.input, TCIFLUSH)
        lock.withLock {
            pairedScreen = screen
            pairedAt = Date()
            mode = .paired
        }
        redraw()
    }

    public func rejected(_ message: String) {}

    public func revoked(fingerprints: [String], problem: String?) {}

    public func ended(_ reason: EndReason, message: String, canRetry: Bool) {
        lock.withLock {
            endMessage = message
            self.canRetry = canRetry
            mode = .ended
        }
        redraw()
    }

    public func finish(summary: String?) {
        lock.withLock {
            resize?.cancel()
            resize = nil
        }
        terminal.restore()
        if let summary { terminal.writeAfterRestore(summary + "\n") }
    }

    // MARK: Drawing

    func redraw() {
        let columns = terminal.size().columns, rows = terminal.size().rows
        let lines = lock.withLock { render(columns: columns, rows: rows) }
        var out = "\u{1B}[H"
        for line in lines { out += line + "\u{1B}[K\r\n" }
        out += "\u{1B}[J"
        terminal.write(out)
    }

    /// The screen's lines for the current state (the caller holds the lock).
    func render(columns: Int, rows: Int) -> [String] {
        var lines: [String] = []
        func wrap(_ text: String) {
            lines.append(contentsOf: Self.wrap(text, width: max(20, columns - 2)).map { " " + $0 })
        }
        switch mode {
        case .starting:
            lines.append("")
            wrap(status ?? "Self-test: logging in to this Mac's sshd the way the phone will...")
        case .code:
            guard let screen else { break }
            lines.append("")
            wrap("Pair a phone with \(screen.code.name)")
            lines.append("")
            if textMode {
                wrap("In Kelpie, choose Add a machine, then Paste code, and paste this. It works once, for 2 minutes. Copying it puts it on the clipboard, which Universal Clipboard shares with your other Apple devices.")
                lines.append("")
                lines.append(screen.encoded)
            } else if let matrix {
                let fixed = 9 + screen.notes.count * 2 + (inHerdr ? 3 : 0)
                if let quiet = (1...4).reversed().first(where: {
                    HalfBlock.width(matrix, quiet: $0) <= columns && HalfBlock.height(matrix, quiet: $0) + fixed <= rows
                }) {
                    lines.append(contentsOf: HalfBlock.render(matrix, quiet: quiet))
                } else {
                    wrap("The window is too small for the QR code: it needs \(HalfBlock.width(matrix, quiet: 1)) columns and \(HalfBlock.height(matrix, quiet: 1) + fixed) rows. Make it larger, or run kelpie-pair --text.")
                }
            } else {
                wrap("Couldn't draw the QR code; run kelpie-pair --text instead.")
            }
            lines.append("")
            if !textMode { wrap("In Kelpie, choose Add a machine and scan this code.") }
            let code = screen.code
            let others = code.addresses.dropFirst()
            wrap("\(code.user)@\(code.addresses[0])" + (others.isEmpty ? "" : " (also \(others.joined(separator: ", ")))")
                 + (code.port == 22 ? "" : " port \(code.port)"))
            wrap("Expires in \(PairingScreen.countdown(secondsLeft)).   n  new code   q  quit")
            for note in screen.notes { wrap(note) }
            if inHerdr {
                lines.append("")
                wrap(Self.herdrWarning)
            }
            if let status {
                lines.append("")
                wrap(status)
            }
        case .confirm:
            guard let prompt else { break }
            lines.append("")
            wrap(ConfirmPrompt.offer(prompt.offer))
            wrap(ConfirmPrompt.typeIt)
            lines.append(" > " + typed + "\u{1B}[7m \u{1B}[0m")
            if let wrong = ConfirmPrompt.wrong(attempt: prompt.attempt, tries: prompt.tries) {
                lines.append("")
                wrap(wrong)
            }
            if let status {
                lines.append("")
                wrap(status)
            }
        case .paired:
            guard let paired = pairedScreen else { break }
            lines.append("")
            wrap("Device paired: " + ConfirmPrompt.claim(paired.phone) + ".")
            lines.append("")
            if paired.fingerprints.isEmpty {
                wrap("Its keys were already in ~/.ssh/authorized_keys; nothing was added.")
                lines.append("")
                wrap("Press any key to finish.")
            } else {
                wrap("Added to ~/.ssh/authorized_keys:")
                for (index, fingerprint) in paired.fingerprints.enumerated() {
                    let type = index < paired.keyTypes.count ? " (\(paired.keyTypes[index]))" : ""
                    lines.append("   " + fingerprint + type)
                }
                if paired.alreadyPresent > 0 {
                    wrap("\(paired.alreadyPresent) more offered key\(paired.alreadyPresent == 1 ? " was" : "s were") already there.")
                }
                lines.append("")
                wrap("r  revoke these keys now      any other key  finish")
            }
        case .ended:
            lines.append("")
            wrap(endMessage ?? "")
            lines.append("")
            wrap(canRetry ? "n  new code      any other key  quit" : "Press any key.")
        }
        return lines
    }

    static func wrap(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            if !line.isEmpty && line.count + 1 + word.count > width {
                lines.append(line)
                line = String(word)
            } else {
                line += (line.isEmpty ? "" : " ") + word
            }
        }
        lines.append(line)
        return lines
    }
}
