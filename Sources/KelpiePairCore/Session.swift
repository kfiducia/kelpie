import CryptoKit
import Darwin
import Foundation
import HerdrKit

/// What the person (keys in the terminal) or the desktop app (`--json` commands) asks for.
public enum FrontCommand: Equatable, Sendable {
    /// Throw the code away and mint a fresh one (`n`).
    case fresh
    /// The code typed for an offer; blank declines (Enter alone).
    case confirm(String)
    /// On "Device paired": take the keys just added off again (`r`).
    case revoke
    /// Finish (any other key on the last screen).
    case done
    /// Stop now, cleaning up (`q`, Esc, end of input).
    case cancel
}

/// Why a pairing ended without keys, as the screens and `--json` name it.
public enum EndReason: String, Equatable, Sendable {
    case declined, timeout, expired, used, failed, cancelled, selftest, preflight
    case phoneLeft = "phone_left"
    case invalidOffer = "invalid_offer"
}

/// The code screen's contents.
public struct CodeScreen: Sendable {
    public var code: PairingCode
    /// `KELPIE-PAIR:1:...`: secret until it expires; drawn, never logged.
    public var encoded: String
    public var secondsLeft: Int
    /// Things worth saying under the code (an address left out, the P-384 fallback).
    public var notes: [String]
}

/// "Device paired".
public struct PairedScreen: Equatable, Sendable {
    /// The phone's name: its own claim, filtered (`PairingName`).
    public var phone: String?
    /// SHA256 fingerprints of the lines appended now.
    public var fingerprints: [String]
    /// Key types of the lines appended now ("ML-DSA-44+Ed25519", "P-384").
    public var keyTypes: [String]
    /// Offered keys that were already in authorized_keys (not appended, so not revocable here).
    public var alreadyPresent: Int
}

/// A front end: the terminal or `--json`. The session calls these from its own task; commands
/// come back through `start`'s callback from any thread.
public protocol PairFront: AnyObject, Sendable {
    func start(_ send: @escaping @Sendable (FrontCommand) -> Void)
    func selfTested(_ report: SelfTestReport)
    func showCode(_ screen: CodeScreen)
    func tick(secondsLeft: Int)
    /// A phone's offer is waiting for its code; `attempt` above 1 means the last one was wrong.
    func ask(_ offer: PairingOffer, attempt: Int, tries: Int)
    /// `n` while a phone is connected: say why nothing happens.
    func busy(_ message: String)
    /// A command that means nothing now (`confirm` with no offer waiting, `revoke` before
    /// anything was added): it was ignored, and the front says so (`--json`) or stays quiet.
    func rejected(_ message: String)
    func paired(_ screen: PairedScreen)
    func revoked(fingerprints: [String], problem: String?)
    /// The pairing ended without keys. `canRetry`: `n` (or `fresh`) mints a new code.
    func ended(_ reason: EndReason, message: String, canRetry: Bool)
    /// Leaves the screen; `summary` stays on the normal screen (no secret in it).
    func finish(summary: String?)
}

/// The pairing that is live now, for the signal path: Ctrl-C, SIGTERM or SIGHUP must remove
/// its line and socket, keys it was just adding, and any self-test line, whatever the session is doing. A pairing is
/// started under the same lock `cleanup` takes, so a line can't be written after the cleanup
/// looked: once `cleanup` has begun, `start` refuses.
public final class LivePairing: @unchecked Sendable {
    private let lock = NSLock()
    private var pairing: Pairing?
    private var closing = false
    public let probeLines: ProbeLines

    /// Where the signal path says that keys were left behind: the front end is silent by then.
    let warn: @Sendable (String) -> Void

    public init(probeLines: ProbeLines = ProbeLines(),
                warn: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data("kelpie-pair: \($0)\n".utf8)) }) {
        self.probeLines = probeLines
        self.warn = warn
    }

    /// Runs `make` (which writes the bootstrap line) and records its pairing; nil once the
    /// cleanup has begun.
    func start(_ make: () throws -> Pairing) throws -> Pairing? {
        try lock.withLock {
            guard !closing else { return nil }
            let made = try make()
            pairing = made
            return made
        }
    }

    func set(_ pairing: Pairing?) { lock.withLock { self.pairing = pairing } }

    public var isClosing: Bool { lock.withLock { closing } }

    public func cleanup() {
        let current: Pairing? = lock.withLock {
            closing = true
            return pairing
        }
        // Keys not announced yet ("Device paired") come off too.
        let withdrawal = current?.withdraw()
        current?.cleanup()
        probeLines.cleanup()
        // Last: the desktop app shows the last line on stderr when the helper stops early.
        if case .keysRemain(let reason)? = withdrawal { warn(PairSession.keysRemain(reason)) }
    }
}

/// SHA256 fingerprints, as `ssh-keygen -l` prints them, computed here because a 9.9
/// ssh-keygen can't parse the hybrid type.
public enum KeyFingerprint {
    public static func sha256(line: String) -> String? {
        guard let key = AuthorizedKeys.key(of: line), let b64 = key.split(separator: " ").last,
              let blob = Data(base64Encoded: String(b64)) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    public static func keyType(line: String) -> String? {
        AuthorizedKeys.key(of: line).map { KeyProbe.describe(String($0.split(separator: " ")[0])) }
    }
}

/// One run of the helper after pre-flight: mint, self-test, show the code, serve it, confirm,
/// "Device paired" (with revoke), and `n` for a fresh code at any point before a phone connects.
/// The same for the terminal and `--json`; everything goes through one event stream, so the
/// order of events is decided in one place.
public final class PairSession: @unchecked Sendable {
    public struct Settings: Sendable {
        /// Each fresh code starts a new `Pairing` with these.
        public var pairing: Pairing.Options
        public var name: String
        public var addresses: [String]
        public var port: Int
        public var notes: [String] = []

        public init(pairing: Pairing.Options, name: String, addresses: [String], port: Int) {
            self.pairing = pairing
            self.name = name
            self.addresses = addresses
            self.port = port
        }
    }

    enum Event: Sendable {
        case command(FrontCommand)
        case served(round: Int, PairOutcome)
        case ask(round: Int, PairingOffer, attempt: Int, Answer)
        case tick(round: Int)
    }

    /// The person's answer for one attempt; resolved once (by a command, or nil on cancellation
    /// or a stale round).
    final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String??
        private var waiter: CheckedContinuation<String?, Never>?

        func resolve(_ text: String?) {
            let waiter: CheckedContinuation<String?, Never>? = lock.withLock {
                guard value == nil else { return nil }
                value = .some(text)
                defer { self.waiter = nil }
                return self.waiter
            }
            waiter?.resume(returning: text)
        }

        func wait() async -> String? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
                    let ready: String?? = lock.withLock {
                        if let value { return value }
                        waiter = c
                        return nil
                    }
                    if let ready { c.resume(returning: ready) }
                }
            } onCancel: {
                resolve(nil)
            }
        }
    }

    /// The core's confirmation hook: hands each attempt to the session's event stream.
    struct Confirmer: PairConfirmer {
        let round: Int
        let events: AsyncStream<Event>.Continuation
        func typedCode(for offer: PairingOffer, attempt: Int) async -> String? {
            let answer = Answer()
            events.yield(.ask(round: round, offer, attempt: attempt, answer))
            return await answer.wait()
        }
    }

    public let settings: Settings
    public let front: PairFront
    public let selfTest: PairSelfTesting
    public let live: LivePairing
    let events: AsyncStream<Event>
    let sink: AsyncStream<Event>.Continuation
    /// The keys the last pairing appended: `r` removes exactly these.
    public private(set) var appended: [String] = []
    public var tickInterval: Duration = .seconds(1)

    public init(settings: Settings, front: PairFront, selfTest: PairSelfTesting, live: LivePairing = LivePairing()) {
        self.settings = settings
        self.front = front
        self.selfTest = selfTest
        self.live = live
        (events, sink) = AsyncStream<Event>.makeStream()
    }

    /// The exit status: 0 when keys were added and kept, 1 otherwise.
    public func run() async -> Int32 {
        let sink = self.sink
        // Seen here as well as in the stream: a cancel can be queued behind the pairing's result.
        let stopAsked = Flag()
        front.start { command in
            if command == .cancel || command == .done { stopAsked.set() }
            sink.yield(.command(command))
        }
        var iterator = events.makeAsyncIterator()
        var round = 0
        var testedOnce = false
        while true {
            round += 1
            let r = round
            let pairing: Pairing
            do {
                guard let started = try live.start({ try Pairing.start(settings.pairing) }) else {
                    // A signal's cleanup has begun; the process is exiting. No `ended` and no
                    // `finished`, as for every other path once the cleanup has begun (`end`).
                    return 1
                }
                pairing = started
            } catch {
                return end(.failed, "Couldn't start a pairing: \(error)", canRetry: false, iterator: &iterator)
            }
            let confirmer = Confirmer(round: r, events: sink)
            let serving = Task { sink.yield(.served(round: r, await pairing.serve(confirmer: confirmer))) }

            let report: SelfTestReport
            let code: PairingCode
            do {
                report = try await selfTest.run(pairing)
                code = try pairing.code(name: settings.name, addresses: settings.addresses, port: settings.port)
            } catch {
                serving.cancel()
                pairing.cleanup()
                return end(.selftest, "The self-test failed: \(error)", canRetry: false, iterator: &iterator, pairing: pairing)
            }
            if !testedOnce {
                testedOnce = true
                front.selfTested(report)
            }
            var notes = settings.notes
            if report.fallsBackToP384 {
                notes.append("This sshd doesn't verify the phone's ML-DSA-44+Ed25519 key; the phone will log in with its P-384 key.")
            }
            // Before the code is drawn (by the terminal, or later by the desktop app): from now
            // on a PROBE is refused and the next login uses the code.
            pairing.markShown()
            front.showCode(CodeScreen(code: code, encoded: code.encoded(), secondsLeft: secondsLeft(pairing), notes: notes))
            let interval = tickInterval
            let ticker = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    sink.yield(.tick(round: r))
                }
            }
            defer { ticker.cancel() }

            // The round: until the pairing is served, or the person asks for a fresh code or stops.
            var pending: Answer?
            var lastTyped = ""
            var outcome: PairOutcome?
            roundLoop: while let event = await iterator.next() {
                switch event {
                case .tick(let t) where t == r:
                    if !pairing.isUsed { front.tick(secondsLeft: secondsLeft(pairing)) }
                case .tick:
                    break
                case .ask(let a, let offer, let attempt, let answer):
                    guard a == r else { answer.resolve(nil); continue }
                    pending = answer
                    front.ask(offer, attempt: attempt, tries: settings.pairing.tries)
                case .served(let s, let result):
                    guard s == r else { continue }
                    outcome = result
                    break roundLoop
                case .command(.confirm(let text)):
                    guard let answer = pending else {
                        front.rejected("confirm ignored: no phone is waiting for a code")
                        continue
                    }
                    pending = nil
                    lastTyped = text
                    answer.resolve(text)
                case .command(.fresh):
                    if pairing.isUsed || pending != nil {
                        front.busy("A phone is using this code; type its code, or press Enter to decline first.")
                        continue
                    }
                    break roundLoop
                case .command(.cancel), .command(.done):
                    pending?.resolve(nil)
                    pending = nil
                    outcome = .cancelled
                    break roundLoop
                case .command(.revoke):
                    front.rejected("revoke ignored: nothing has been added")
                    continue
                }
            }
            ticker.cancel()

            guard var outcome else {
                // A fresh code: this one goes, line and socket, once its accept loop has
                // stopped (unused and unanswered, it stops at its next 200 ms poll).
                serving.cancel()
                await Self.settle(serving)
                pairing.cleanup()
                live.set(nil)
                continue
            }
            var withdrawal = Pairing.Withdrawal.nothingAdded
            if outcome == .cancelled {
                // The right code may have been typed just before: then its keys are being written,
                // or already are. A phone mid-confirmation gets its decline before the socket goes.
                serving.cancel()
                withdrawal = await Posix.blocking { pairing.withdraw() }
                await Self.settle(serving)
            }
            pairing.cleanup()
            // The keys are in, but nobody has been told. Someone who stopped meanwhile would never
            // see "Device paired" and its Revoke, so that is a cancel; otherwise it is final now.
            if case .enrolled = outcome, stopAsked.isSet || !pairing.commit() {
                outcome = .cancelled
                withdrawal = await Posix.blocking { pairing.withdraw() }
            }
            live.set(nil)

            switch outcome {
            case .enrolled(let name, let offered, let added):
                return await paired(name: name, offered: offered, added: added, pairing: pairing, iterator: &iterator)
            case .cancelled:
                switch withdrawal {
                case .nothingAdded:
                    return end(.cancelled, "Cancelled. Nothing was added.", canRetry: false, iterator: &iterator, pairing: pairing)
                case .removed:
                    return end(.cancelled, "Cancelled. The phone's keys had just been added and were removed again.",
                               canRetry: false, iterator: &iterator, pairing: pairing)
                case .keysRemain(let reason):
                    _ = end(.failed, Self.keysRemain(reason), canRetry: false, iterator: &iterator, pairing: pairing)
                    return 0
                }
            default:
                let (reason, message) = Self.describe(outcome, lastTyped: lastTyped, tries: settings.pairing.tries)
                if await endAndAskRetry(reason, message, pairing: pairing, iterator: &iterator) { continue }
                return 1
            }
        }
    }

    static func keysRemain(_ reason: String) -> String {
        "Cancelled, but the phone's keys had just been added and couldn't be removed (\(reason)). Remove them with kelpie-pair list and kelpie-pair revoke."
    }

    func secondsLeft(_ pairing: Pairing) -> Int { max(0, pairing.bootstrap.expires - settings.pairing.now()) }

    /// Waits for a cancelled `serve` to return, for at most 2 s (a phone mid-confirmation gets
    /// its decline first). `cleanup` waits for the pollers itself; this lets the outcome land.
    static func settle<T: Sendable>(_ serving: Task<T, Never>) async {
        // Not a task group: that would wait for `serving` however long it took.
        await withCheckedContinuation { continuation in
            let once = Once<Void>(continuation)
            let timer = Task {
                try? await Task.sleep(for: .seconds(2))
                once.resume(())
            }
            once.onResume { timer.cancel() }
            Task {
                _ = await serving.value
                once.resume(())
            }
        }
    }

    static func describe(_ outcome: PairOutcome, lastTyped: String, tries: Int) -> (EndReason, String) {
        switch outcome {
        case .declined:
            if lastTyped.trimmingCharacters(in: .whitespaces).isEmpty {
                return (.declined, "Declined. Nothing was added.")
            }
            return (.declined, "\(tries) wrong codes: declined. Nothing was added. If your phone showed no code, someone else may have used this one first.")
        case .timedOut:
            return (.timeout, "No code was typed within 90 seconds: declined. Nothing was added.")
        case .expired:
            return (.expired, "The code expired unused.")
        case .phoneLeft:
            return (.phoneLeft, "The phone hung up before its code was typed. Nothing was added.")
        case .invalidOffer:
            return (.invalidOffer, "The first login with this code didn't send a valid offer. Nothing was added, and the code is used up.")
        case .probeAfterShown:
            return (.used, "The code was used by something that isn't a phone. Nothing was added, and the code is used up.")
        case .failed(let reason):
            return (.failed, "Couldn't finish the pairing: \(reason). Nothing was added.")
        case .cancelled:
            return (.cancelled, "Cancelled. Nothing was added.")
        case .enrolled:
            return (.failed, "")
        }
    }

    /// Says how it ended and waits: true for a fresh code, false to stop.
    func endAndAskRetry(_ reason: EndReason, _ message: String, pairing: Pairing,
                        iterator: inout AsyncStream<Event>.Iterator) async -> Bool {
        if live.isClosing { return false }
        var text = message
        if let problem = pairing.lineRemovalError { text += " " + problem + "." }
        front.ended(reason, message: text, canRetry: true)
        while true {
            guard let command = await nextCommandAsync(&iterator) else { break }
            switch command {
            case .fresh: return true
            case .confirm, .revoke:
                front.rejected("\(Self.name(command)) ignored: the pairing has ended; send fresh for a new code, or done")
                continue
            case .done, .cancel:
                front.finish(summary: text)
                return false
            }
        }
        front.finish(summary: text)
        return false
    }

    func end(_ reason: EndReason, _ message: String, canRetry: Bool, iterator: inout AsyncStream<Event>.Iterator,
             pairing: Pairing? = nil) -> Int32 {
        // A signal's cleanup has begun (it is what made the self-test fail "Interrupted", or the
        // serve end "cancelled"): the process is exiting, and `--json` promises no `finished`
        // after a signal. Say nothing.
        if live.isClosing { return 1 }
        var text = message
        if let problem = pairing?.lineRemovalError { text += " " + problem + "." }
        front.ended(reason, message: text, canRetry: canRetry)
        front.finish(summary: text)
        return 1
    }

    func paired(name: String?, offered: [String], added: [String], pairing: Pairing,
                iterator: inout AsyncStream<Event>.Iterator) async -> Int32 {
        appended = added
        let fingerprints = added.compactMap(KeyFingerprint.sha256(line:))
        let types = added.compactMap(KeyFingerprint.keyType(line:))
        front.paired(PairedScreen(phone: name, fingerprints: fingerprints, keyTypes: types,
                                  alreadyPresent: offered.count - added.count))
        let who = ConfirmPrompt.claim(name)
        var summary = added.isEmpty
            ? "Paired \(who): its keys were already authorized, nothing was added."
            : "Paired \(who): added \(fingerprints.joined(separator: ", "))."
        if let problem = pairing.lineRemovalError { summary += " " + problem + "." }
        while let command = await nextCommandAsync(&iterator) {
            switch command {
            case .revoke:
                guard !added.isEmpty else {
                    front.revoked(fingerprints: [], problem: "Nothing was added by this run, so there is nothing to revoke here.")
                    front.finish(summary: summary)
                    return 0
                }
                let problem = revoke(added, keys: pairing.keys)
                front.revoked(fingerprints: fingerprints, problem: problem)
                front.finish(summary: problem.map { "Revoke failed: \($0)" } ?? "Revoked \(fingerprints.joined(separator: ", ")): the phone can't log in with them.")
                return problem == nil ? 1 : 0
            case .done, .cancel:
                front.finish(summary: summary)
                return 0
            case .fresh, .confirm:
                // A double-submitted confirm must not end the step that offers Revoke.
                front.rejected("\(Self.name(command)) ignored: the phone is paired; send revoke or done")
                continue
            }
        }
        front.finish(summary: summary)
        return 0
    }

    static func name(_ command: FrontCommand) -> String {
        switch command {
        case .fresh: "fresh"
        case .confirm: "confirm"
        case .revoke: "revoke"
        case .done: "done"
        case .cancel: "cancel"
        }
    }

    /// Removes exactly the lines this run appended (byte-equal, in place, under the lock).
    func revoke(_ lines: [String], keys: AuthorizedKeys) -> String? {
        do {
            let removal = try keys.remove(exactly: lines)
            if !removal.stillPresent.isEmpty {
                return "authorized_keys was replaced while it was being rewritten, and \(removal.stillPresent.count) of the keys are back; remove them by hand"
            }
            if removal.removed.count < lines.count {
                return "\(lines.count - removal.removed.count) of the keys were no longer in authorized_keys"
            }
            return nil
        } catch {
            return "\(error); the keys are still in authorized_keys"
        }
    }

    /// The next command, skipping events of finished rounds (a stale attempt is answered nil).
    func nextCommandAsync(_ iterator: inout AsyncStream<Event>.Iterator) async -> FrontCommand? {
        while let event = await iterator.next() {
            switch event {
            case .command(let command): return command
            case .ask(_, _, _, let answer): answer.resolve(nil)
            case .served, .tick: continue
            }
        }
        return nil
    }
}
