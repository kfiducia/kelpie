import Darwin
import Foundation
import HerdrKit

/// How the person at the machine confirms an offer: by typing the code their phone shows. The
/// core asks, checks against the code it computed (`PairingSAS`), allows three tries and owns
/// the 90 s window; 1b plugs in the terminal, tests plug in a stub.
public protocol PairConfirmer: Sendable {
    /// What the person typed for this `attempt` (1, 2 or 3; above 1, the last one was wrong).
    /// nil, or a blank line, declines. When the window ends the task is cancelled: stop waiting.
    /// The offer's name is the phone's own claim: show it as one ("a phone calling itself ...").
    func typedCode(for offer: PairingOffer, attempt: Int) async -> String?
}

/// How a pairing ended.
public enum PairOutcome: Equatable, Sendable {
    /// The person typed the code: `added` are the lines appended (a key already there isn't).
    case enrolled(name: String?, offered: [String], added: [String])
    case declined
    /// 90 s passed without the code.
    case timedOut
    /// Nobody used the code within its 120 s.
    case expired
    /// The first connection after the code was shown sent something that isn't an offer.
    case invalidOffer
    /// The first connection after the code was shown was a `PROBE`: the code is spent.
    case probeAfterShown
    /// The phone's session ended before the outcome.
    case phoneLeft
    /// The offer was confirmed but the keys couldn't be written.
    case failed(String)
    case cancelled
}

/// One pairing on the machine: the bootstrap line in `authorized_keys`, the socket `accept`
/// talks to, and the exchange with whoever connects first.
///
///  - `start` sweeps expired bootstrap lines, mints, opens the socket, then writes the line.
///  - Until `markShown` (1b calls it when the code is on screen), a connection may only `PROBE`
///    (the self-test) and gets `KELPIE-PAIR-READY`; nothing is used up.
///  - After it, the first connection uses the code: the line is removed at once, under the lock,
///    before any offer is read. Any later connection gets `KELPIE-PAIR-ERR used`, and so does a
///    `PROBE` on the first.
///  - The code expires after 120 s only if nobody has used it; once a connection has arrived the
///    90 s confirmation window governs instead. Expiry is decided under the lock.
///  - Every socket peer must be this user (`getpeereid`), on top of the 0700 directory.
///  - `cleanup` (on any exit; see `SignalCleanup`) removes the line and the socket.
public final class Pairing: @unchecked Sendable {
    public struct Options: Sendable {
        public var paths: PairPaths
        /// The helper's resolved absolute path, for `command="<path> accept --id <id>"`.
        public var helperPath: String
        public var user: String
        /// The host key the code pins, `type base64`: the confirmation code hashes its blob.
        public var hostKey: String
        /// nil: no `from=` (`--no-from`).
        public var from: [String]?
        public var lifetime = Bootstrap.lifetime
        public var confirmWindow: TimeInterval = 90
        public var tries = 3
        /// How long the helper waits for the offer after the connection arrives (`accept` itself
        /// waits at most 15 s for it on stdin).
        public var offerTimeout: TimeInterval = 20
        /// Whose files and sockets these must be.
        public var uid: uid_t = getuid()
        /// The only uid allowed at the other end of the socket.
        public var peerUID: uid_t = getuid()
        public var now: @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }

        public init(paths: PairPaths, helperPath: String, user: String, hostKey: String, from: [String]?) {
            self.paths = paths
            self.helperPath = helperPath
            self.user = user
            self.hostKey = hostKey
            self.from = from
        }
    }

    public let options: Options
    public let bootstrap: Bootstrap
    /// The bootstrap line as written.
    public let line: String
    public let socketPath: String
    /// Expired bootstrap lines the start-up sweep removed.
    public let swept: [String]
    let keys: AuthorizedKeys
    let listener: Int32
    private let state = State()
    private let enrollment = Enrollment()

    /// Decides between writing the phone's keys and calling the pairing off, so one of them
    /// always knows about the other.
    final class Enrollment: @unchecked Sendable {
        private let lock = NSCondition()
        private var withdrawn = false
        private var writing = false
        private var committed = false
        private var added: [String] = []
        /// One withdrawal at a time: a second waits for the first's removal.
        let withdrawal = NSLock()

        /// False once the pairing is withdrawn: then nothing may be written.
        func begin() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !withdrawn else { return false }
            writing = true
            return true
        }

        /// The write is over, with the lines it added. False when the pairing was withdrawn
        /// meanwhile: whoever withdrew it takes them off again.
        func finish(_ lines: [String]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            added = lines
            writing = false
            lock.broadcast()
            return !withdrawn
        }

        /// The pairing stands: withdrawing does nothing from now on. False if it was withdrawn.
        func commit() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !withdrawn else { return false }
            committed = true
            return true
        }

        /// No write starts after this; one under way is waited for. The lines added so far
        /// (none once committed).
        func withdraw() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            guard !committed else { return [] }
            withdrawn = true
            while writing { lock.wait() }
            return added
        }

        func removed() { lock.withLock { added = [] } }
    }

    /// Makes the pairing final, just before it is announced. False when it was withdrawn: its
    /// keys are gone (or going), so it must not be announced.
    func commit() -> Bool { enrollment.commit() }

    /// What calling a pairing off found.
    public enum Withdrawal: Equatable, Sendable {
        /// No key had been added.
        case nothingAdded
        /// The phone's keys had just been added, and are gone again.
        case removed
        /// They had been added and couldn't be taken off: why.
        case keysRemain(String)
    }

    /// Calls the pairing off: no key is added from now on, and any this pairing has already
    /// added comes off again; does nothing once `commit` has succeeded. Waits for a write under
    /// way and for the key file's lock (normally milliseconds; 10 s or more when another program
    /// holds it), so call it off the cooperative threads.
    public func withdraw() -> Withdrawal {
        enrollment.withdrawal.withLock {
            let added = enrollment.withdraw()
            guard !added.isEmpty else { return .nothingAdded }
            do {
                let removal = try keys.remove(exactly: added)
                guard removal.stillPresent.isEmpty else {
                    return .keysRemain("authorized_keys was replaced while it was being rewritten, and \(removal.stillPresent.count) of the keys are back")
                }
                enrollment.removed()
                return .removed
            } catch {
                return .keysRemain("\(error)")
            }
        }
    }

    final class State: @unchecked Sendable {
        private let lock = NSCondition()
        var shown = false
        /// A connection arrived after the code was shown, or the code expired: no second use.
        var consumed = false
        var lineRemoved = false
        var lineRemovalError: String?
        var socketClosed = false
        /// Threads inside `accept` on the listener right now.
        private var pollers = 0
        func with<T>(_ body: (State) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(self)
        }

        /// Registers a poller; false once the socket is closing, and then the listener's fd
        /// number must not be touched (it may already name someone else's socket).
        func enterPoll() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !socketClosed else { return false }
            pollers += 1
            return true
        }

        func leavePoll() {
            lock.lock()
            pollers -= 1
            if pollers == 0 { lock.broadcast() }
            lock.unlock()
        }

        /// Waits until no poller is inside `accept` (`socketClosed` is set, so none can enter).
        func waitForPollers() {
            lock.lock()
            while pollers > 0 { lock.wait() }
            lock.unlock()
        }
    }

    /// A test seam: runs on the polling thread after it has registered and before `accept`, to
    /// make a poller late. Set it before serving.
    var beforeAccept: (@Sendable () -> Void)?

    /// One `accept` on the listener, with a timeout; nil once the socket is closing. `cleanup`
    /// closes the listener only after every call in here has returned, so a late poller can
    /// never accept on a reused fd number (a newer pairing's socket).
    func acceptOnListener(milliseconds: Int32) -> Int32? {
        guard state.enterPoll() else { return nil }
        defer { state.leavePoll() }
        beforeAccept?()
        return UnixSocket.accept(listener, milliseconds: milliseconds)
    }

    public static func start(_ options: Options) throws -> Pairing {
        try BootstrapLine.checkHelperPath(options.helperPath)
        guard PairingCode.isPinnableHostKey(options.hostKey) else {
            throw PairRefusal("The host key isn't one the phone can pin (ed25519, P-521 or P-384)")
        }
        let keys = AuthorizedKeys(paths: options.paths, uid: options.uid)
        try keys.check()
        let now = options.now()
        let swept = try keys.remove(where: { BootstrapLine.isExpiredBootstrap($0, now: now) }).removed
        let bootstrap = try Bootstrap.mint(now: now, lifetime: options.lifetime)
        let line = try bootstrap.line(helperPath: options.helperPath, from: options.from)
        try UnixSocket.prepareDirectory(options.paths, uid: options.uid)
        let socketPath = options.paths.socket(id: bootstrap.id)
        let listener = try UnixSocket.listen(at: socketPath)
        do {
            try keys.append([line])
        } catch {
            close(listener)
            unlink(socketPath)
            throw error
        }
        return Pairing(options: options, bootstrap: bootstrap, line: line, socketPath: socketPath, swept: swept,
                       keys: keys, listener: listener)
    }

    init(options: Options, bootstrap: Bootstrap, line: String, socketPath: String, swept: [String],
         keys: AuthorizedKeys, listener: Int32) {
        self.options = options
        self.bootstrap = bootstrap
        self.line = line
        self.socketPath = socketPath
        self.swept = swept
        self.keys = keys
        self.listener = listener
    }

    /// The code for this pairing.
    public func code(name: String, addresses: [String], port: Int) throws -> PairingCode {
        try PairingCode(name: name, addresses: addresses, port: port, user: options.user, hostKey: options.hostKey,
                        id: bootstrap.id, seed: bootstrap.seed, expires: bootstrap.expires)
    }

    /// The code is on screen: from now on a `PROBE` gets `ERR used`, and the next connection
    /// uses the code.
    public func markShown() { state.with { $0.shown = true } }

    public var isShown: Bool { state.with { $0.shown } }
    /// The host key's blob, as the confirmation code hashes it (`start` checked its shape).
    var hostKeyBlob: Data { Data(base64Encoded: String(options.hostKey.split(separator: " ").last ?? "")) ?? Data() }
    public var isLineRemoved: Bool { state.with { $0.lineRemoved } }
    /// Why the bootstrap line couldn't be removed, for the screen to say; nil when it was (or
    /// hasn't been tried yet).
    public var lineRemovalError: String? { state.with { $0.lineRemovalError } }

    // MARK: Serving

    /// Serves the socket until the pairing ends.
    public func serve(confirmer: some PairConfirmer) async -> PairOutcome {
        while true {
            if Task.isCancelled || state.with({ $0.socketClosed }) { return .cancelled }
            if expireIfUnused() { return .expired }
            guard let fd = await Posix.blocking({ [self] in acceptOnListener(milliseconds: 200) }) else { continue }
            guard UnixSocket.peerUID(fd) == options.peerUID else {
                close(fd)
                continue
            }
            if !isShown {
                await Posix.blocking { [self] in answerBeforeShown(fd) }
                continue
            }
            switch consume() {
            case .used:
                reply(fd, .err(.used))
                close(fd)
                continue
            case .expired:
                reply(fd, .err(.expired))
                close(fd)
                return .expired
            case .removalFailed(let reason):
                // The seed would stay valid at sshd until its expiry-time: end the pairing
                // rather than go on to a confirmation with it alive. Nothing was added.
                startTurningAwayLaterConnections()
                reply(fd, .err(.declined))
                close(fd)
                return .failed(reason)
            case .first:
                startTurningAwayLaterConnections()
                let outcome = await session(fd, confirmer: confirmer)
                close(fd)
                return outcome
            }
        }
    }

    /// Before the code is shown only the self-test's `PROBE` is answered, and nothing is used up.
    func answerBeforeShown(_ fd: Int32) {
        defer { close(fd) }
        switch OfferFraming.read(fd, timeout: 5) {
        // The code may have been shown while the message was being read: then no more PROBEs.
        // (Nothing is used up either way; a login after the code is shown is handled by `serve`.)
        case .message(.probe): reply(fd, isShown ? .err(.used) : .ready)
        case .message: reply(fd, .err(.unknownPairing))
        case .timedOut, .closed: break
        }
    }

    enum Use: Equatable { case first, used, expired, removalFailed(String) }

    /// The decision a connection gets, made under the key-file lock so expiry and use can't
    /// cross; the line goes in the same critical section.
    func consume() -> Use {
        var use = Use.used
        let decide = {
            use = self.state.with { s in
                guard !s.consumed else { return .used }
                s.consumed = true
                return self.options.now() > self.bootstrap.expires ? .expired : .first
            }
            if use == .first, let failure = self.removeLineLocked() { use = .removalFailed(failure) }
            if use == .expired { _ = self.removeLineLocked() }
        }
        do {
            try keys.lock.withLock(decide)
        } catch {
            // No lock, so no safe rewrite: the code is used up and the pairing ends.
            let first: Bool = state.with { s in
                defer { s.consumed = true }
                return !s.consumed
            }
            guard first else { return .used }
            let reason = removalFailure("\(error)")
            state.with { $0.lineRemovalError = reason }
            return .removalFailed(reason)
        }
        return use
    }

    /// Ends a code nobody used once its 120 s are up. False if it isn't due or was used.
    func expireIfUnused() -> Bool {
        guard options.now() > bootstrap.expires, !state.with({ $0.consumed }) else { return false }
        var expired = false
        let decide = {
            expired = self.state.with { s in
                guard !s.consumed else { return false }
                s.consumed = true
                return true
            }
            if expired { _ = self.removeLineLocked() }
        }
        do {
            try keys.lock.withLock(decide)
        } catch {
            // No lock, so no rewrite (as `consume`): the code is used up, sshd's expiry-time
            // already refuses the line, and `cleanup` tries the removal again with the lock.
            expired = state.with { s in
                guard !s.consumed else { return false }
                s.consumed = true
                return true
            }
            if expired { state.with { $0.lineRemovalError = removalFailure("\(error)") } }
        }
        return expired
    }

    /// Removes this run's line (the caller holds the lock). Returns why it failed, also kept in
    /// `lineRemovalError`; `expiry-time` still kills the line then, and `cleanup` tries again.
    func removeLineLocked() -> String? {
        guard !state.with({ $0.lineRemoved }) else { return nil }
        let line = self.line
        do {
            let removal = try keys.removeLocked(where: { $0 == line })
            if removal.stillPresent.isEmpty {
                state.with { $0.lineRemoved = true; $0.lineRemovalError = nil }
                return nil
            }
            let reason = removalFailure("authorized_keys was replaced while it was being rewritten, and the line is back")
            state.with { $0.lineRemovalError = reason }
            return reason
        } catch {
            let reason = removalFailure("\(error)")
            state.with { $0.lineRemovalError = reason }
            return reason
        }
    }

    func removalFailure(_ cause: String) -> String {
        "Couldn't remove the one-time key from authorized_keys (\(cause)); sshd stops accepting it at \(BootstrapLine.expiryTime(bootstrap.expires))Z"
    }

    /// After the first connection: every later one gets `ERR used`, until `cleanup`.
    func startTurningAwayLaterConnections() {
        let thread = Thread { [self] in
            while !state.with({ $0.socketClosed }) {
                guard let fd = acceptOnListener(milliseconds: 200) else { continue }
                if UnixSocket.peerUID(fd) == options.peerUID { reply(fd, .err(.used)) }
                close(fd)
            }
        }
        thread.start()
    }

    func reply(_ fd: Int32, _ reply: PairingReply) {
        try? Posix.write(fd, Data(reply.line.utf8))
    }

    func session(_ fd: Int32, confirmer: some PairConfirmer) async -> PairOutcome {
        let timeout = options.offerTimeout
        let read = await Posix.blocking { OfferFraming.read(fd, timeout: timeout) }
        let offer: PairingOffer
        switch read {
        case .message(.probe):
            reply(fd, .err(.used))
            return .probeAfterShown
        case .message(.offer(let data)):
            guard let parsed = try? PairingOffer.parse(data) else {
                reply(fd, .err(.invalidKey))
                return .invalidOffer
            }
            offer = parsed
        case .message(.tooLarge):
            reply(fd, .err(.invalidKey))
            return .invalidOffer
        case .message(.refused):
            // `accept` refused the offer and has answered the phone already.
            return .invalidOffer
        case .message(.incomplete), .timedOut:
            reply(fd, .err(.timeout))
            return .invalidOffer
        case .closed:
            return .phoneLeft
        }

        let nonce = Posix.randomBytes(PairingReply.nonceLength)
        reply(fd, .held(nonce: nonce))
        let hostKeyBlob = hostKeyBlob
        let sas = PairingSAS.code(id: bootstrap.id, hostKeyBlob: hostKeyBlob, offerKeys: offer.offerKeys, nonce: nonce)

        switch await confirm(offer: offer, sas: sas, confirmer: confirmer, peer: fd) {
        case .declined:
            reply(fd, .err(.declined))
            return .declined
        case .timedOut:
            reply(fd, .err(.timeout))
            return .timedOut
        case .peerGone:
            return .phoneLeft
        case .matched:
            guard enrollment.begin() else {
                reply(fd, .err(.declined))
                return .cancelled
            }
            do {
                let added = try keys.append(offer.enrolledLines)
                guard enrollment.finish(added) else {
                    reply(fd, .err(.declined))
                    return .cancelled
                }
                reply(fd, .ok(user: options.user, added: added.count, core: nil))
                return .enrolled(name: offer.name, offered: offer.enrolledLines, added: added)
            } catch {
                _ = enrollment.finish([])
                // The contract has no "failed" reply; nothing was added, as with a decline.
                reply(fd, .err(.declined))
                return .failed("\(error)")
            }
        }
    }

    enum Decision: Sendable { case matched, declined, timedOut, peerGone }

    /// The first of: the person typing the right code (or declining, or three wrong codes), the
    /// window ending, the phone's session closing, or the task being cancelled (a decline).
    func confirm(offer: PairingOffer, sas: UInt32, confirmer: some PairConfirmer, peer fd: Int32) async -> Decision {
        let tries = options.tries
        let window = options.confirmWindow
        let stop = Flag()
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = Once(continuation)
                cancellation.onCancel { once.resume(.declined) }
                let asking = Task {
                    for attempt in 1...tries {
                        guard let typed = await confirmer.typedCode(for: offer, attempt: attempt),
                              !typed.trimmingCharacters(in: .whitespaces).isEmpty else {
                            once.resume(.declined)
                            return
                        }
                        if Task.isCancelled { return }
                        if PairingSAS.typed(typed) == sas {
                            once.resume(.matched)
                            return
                        }
                    }
                    once.resume(.declined)
                }
                let timer = Task {
                    try? await Task.sleep(for: .seconds(window))
                    if !Task.isCancelled { once.resume(.timedOut) }
                }
                let watcher = Thread {
                    if Self.waitForHangup(fd, stop: stop) { once.resume(.peerGone) }
                }
                once.onResume {
                    asking.cancel()
                    timer.cancel()
                    stop.set()
                }
                watcher.start()
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// True when the peer closes; false when `stop` is set first. Discards anything it sends.
    static func waitForHangup(_ fd: Int32, stop: Flag) -> Bool {
        while !stop.isSet {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, 200)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { continue }
            if stop.isSet { return false }
            var byte = [UInt8](repeating: 0, count: 512)
            let r = recv(fd, &byte, byte.count, 0)
            if r == 0 || (r < 0 && errno != EINTR && errno != EAGAIN) { return true }
        }
        return false
    }

    // MARK: Cleanup

    /// Removes the bootstrap line (if it's still there) and the socket. Safe to call more than
    /// once, and from a signal handler's queue.
    public func cleanup() {
        let closeSocket = state.with { s -> Bool in
            defer { s.socketClosed = true }
            return !s.socketClosed
        }
        if closeSocket {
            unlink(socketPath)
            // `serve` and the turn-away thread poll with a 200 ms timeout and can't start a new
            // poll now: the fd goes once the last one is out, never under one.
            state.waitForPollers()
            close(listener)
        }
        if !state.with({ $0.lineRemoved }) {
            // As `removeLineLocked`: a line put back by a rename-replacing writer isn't removed.
            let line = self.line
            do {
                let removal = try keys.remove(where: { $0 == line })
                if removal.stillPresent.isEmpty {
                    state.with { $0.lineRemoved = true; $0.lineRemovalError = nil }
                } else {
                    let reason = removalFailure("authorized_keys was replaced while it was being rewritten, and the line is back")
                    state.with { $0.lineRemovalError = reason }
                }
            } catch {
                let reason = removalFailure("\(error)")
                state.with { $0.lineRemovalError = reason }
            }
        }
    }

    /// A connection has arrived after the code was shown (or the code expired): it can't be
    /// thrown away for a fresh one without cutting off whoever is using it.
    public var isUsed: Bool { state.with { $0.consumed } }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Runs an action when cancelled, whichever of the two comes first.
final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var action: (() -> Void)?

    func onCancel(_ action: @escaping () -> Void) {
        let now: Bool = lock.withLock {
            if !cancelled { self.action = action }
            return cancelled
        }
        if now { action() }
    }

    func cancel() {
        let action: (() -> Void)? = lock.withLock {
            cancelled = true
            defer { self.action = nil }
            return self.action
        }
        action?()
    }
}

/// Resumes a continuation once, with the first result, and then runs the cancellers added.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var cancellers: [() -> Void] = []

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    /// Runs `cancel` when the result is in (at once, if it already is).
    func onResume(_ cancel: @escaping () -> Void) {
        let done: Bool = lock.withLock {
            if continuation == nil { return true }
            cancellers.append(cancel)
            return false
        }
        if done { cancel() }
    }

    func resume(_ value: T) {
        let taken: (CheckedContinuation<T, Never>, [() -> Void])? = lock.withLock {
            guard let c = continuation else { return nil }
            continuation = nil
            defer { cancellers = [] }
            return (c, cancellers)
        }
        guard let (c, cancels) = taken else { return }
        cancels.forEach { $0() }
        c.resume(returning: value)
    }
}
