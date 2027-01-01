import CryptoKit
import Foundation
import NIOCore

/// Opens the bootstrap login for pairing: one address, pinned to the code's host key, with only
/// the bootstrap key. Injectable, so `PairingClient` is tested without an SSH server.
public protocol PairingConnector: Sendable {
    /// Connects to `address` (its `hostKey` set: the pin) with `key` as the only key, runs the
    /// session's exec (the forced command replaces it) and returns its byte pipe.
    ///
    /// Throws `PairingConnectFailure.unreachable` when the address never answered (no route,
    /// refused, timed out before the server spoke), `SSHError.hostKeyChanged` on a different host
    /// key, `SSHError.notAuthorized` when sshd refused the key, anything else otherwise.
    func connect(to address: MachineAddress, key: NIOSSHPrivateKey, timeouts: PairingClient.Timeouts) async throws -> any ByteTransport
}

public enum PairingConnectFailure: Error, Equatable, Sendable {
    /// The address didn't answer: the only failure that moves on to the next address.
    case unreachable(String)
}

/// The real connector: `SSHTransport` with a short TCP timeout, and a whole-handshake limit.
public struct SSHPairingConnector: PairingConnector {
    public init() {}

    public func connect(to address: MachineAddress, key: NIOSSHPrivateKey, timeouts: PairingClient.Timeouts) async throws -> any ByteTransport {
        let reached = Flag()
        do {
            return try await Deadline.run(timeouts.handshake, abandoned: { transport in await transport.close() }) {
                try await SSHTransport.connect(to: address, keys: [key],
                                               connectTimeout: .nanoseconds(Int64(timeouts.connect.nanoseconds)),
                                               reachedServer: { reached.set() })
            }
        } catch let error as SSHError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch is Deadline.Exceeded {
            // A server that took the connection and never finished the handshake answers no better
            // than one that never took it: try the next address (the pin still guards that one).
            throw PairingConnectFailure.unreachable("no answer within \(timeouts.handshake.components.seconds) seconds")
        } catch {
            if !reached.isSet { throw PairingConnectFailure.unreachable(String(describing: error)) }
            throw error
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}

extension Duration {
    var nanoseconds: Double { Double(components.seconds) * 1e9 + Double(components.attoseconds) / 1e9 }
}

/// The phone's side of a pairing, from a decoded code to `OK` (no UI: the app and the end-to-end
/// test drive it the same way).
///
/// 1. Tries the code's addresses in order. Only an address that doesn't answer moves on to the
///    next; a different host key stops at once (no next address, never trust on first use), and
///    so does sshd refusing the bootstrap key.
/// 2. Logs in with the bootstrap key alone (derived from the seed), never the phone's own keys,
///    and only to a server that proved it holds the code's `hk`.
/// 3. Sends the offer (the phone's public lines), waits for `HELD`, then shows the confirmation
///    code (`progress(.confirm)`) and waits up to 100 s for `OK` or `ERR`.
///
/// Cancelling the task running `run` closes the channel (the machine takes that as declined).
/// The seed is wiped when `run` returns or throws, whatever happened: a code is used once.
public final class PairingClient: Sendable {
    public struct Timeouts: Sendable {
        /// The TCP connection to one address.
        public var connect: Duration
        /// The whole connection to one address, SSH handshake and exec included.
        public var handshake: Duration
        /// From sending the offer to `HELD`.
        public var held: Duration
        /// From `HELD` to `OK` or `ERR`: the machine's 90 s confirmation window, and a margin.
        public var outcome: Duration

        public init(connect: Duration, handshake: Duration, held: Duration, outcome: Duration) {
            self.connect = connect
            self.handshake = handshake
            self.held = held
            self.outcome = outcome
        }

        public static let standard = Timeouts(connect: .seconds(3), handshake: .seconds(15), held: .seconds(20), outcome: .seconds(100))
    }

    public enum Progress: Equatable, Sendable {
        case connecting(address: String)
        /// Logged in and the offer sent; waiting for the machine to hold it.
        case offered(address: String)
        /// Show this code large: the person types it on the machine.
        case confirm(sas: UInt32, address: String)
    }

    public struct Paired: Equatable, Sendable {
        /// The address that answered, spelled as in the code: the one to store.
        public let address: String
        /// How many of the phone's lines the machine appended (0 when they were already there).
        public let added: Int
    }

    private let code: PairingCode
    private let offer: PairingOffer
    private let connector: any PairingConnector
    private let timeouts: Timeouts
    private let now: @Sendable () -> Int

    /// - Parameters:
    ///   - publicLines: the phone's public key lines, as `KeyStore` keeps them.
    ///   - phoneName: the phone's name, display only (sanitized for the offer).
    ///   - deviceName: folded into the key comment (`PairingComment.fold`).
    public init(code: PairingCode, publicLines: String, phoneName: String, deviceName: String,
                connector: any PairingConnector = SSHPairingConnector(), timeouts: Timeouts = .standard,
                now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }) throws {
        self.code = code
        do {
            offer = try PairingOffer.build(name: phoneName, publicLines: publicLines, comment: PairingComment.fold(deviceName: deviceName))
        } catch {
            code.seed.wipe()
            throw PairingFailure.keyNotReady
        }
        self.connector = connector
        self.timeouts = timeouts
        self.now = now
    }

    /// Runs the pairing. Throws `PairingFailure` (or `CancellationError` when cancelled).
    public func run(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> Paired {
        defer { code.seed.wipe() }
        guard !code.isExpired(now: now()) else { throw PairingFailure.expired }
        let key: NIOSSHPrivateKey
        do {
            key = NIOSSHPrivateKey(ed25519Key: try code.bootstrapKey())
        } catch {
            // A 32-byte seed always makes a key; this is only for completeness.
            throw PairingFailure.connection(address: code.addresses[0], "the code's key couldn't be read")
        }
        var unreachable: [String] = []
        for address in code.addresses {
            try Task.checkCancellation()
            progress(.connecting(address: address))
            let target = MachineAddress(host: address, port: code.port, user: code.user, hostKey: code.hostKey)
            let transport: any ByteTransport
            do {
                transport = try await connector.connect(to: target, key: key, timeouts: timeouts)
            } catch PairingConnectFailure.unreachable(let why) {
                unreachable.append(address + ": " + why)
                continue
            } catch SSHError.hostKeyChanged(let expected, let got) {
                throw PairingFailure.hostKeyMismatch(address: address, expected: expected, got: got)
            } catch SSHError.notAuthorized {
                // Past `exp` (by the phone's clock, still inside the skew), sshd's own
                // `expiry-time` is the likeliest reason: say it expired, not `--no-from`.
                if now() > code.expires { throw PairingFailure.expired }
                throw PairingFailure.refused(address: address)
            } catch SSHError.noCommonAlgorithm {
                throw PairingFailure.noCommonAlgorithm(address: address)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PairingFailure.connection(address: address, String(describing: error))
            }
            return try await exchange(on: transport, address: address, progress: progress)
        }
        throw PairingFailure.unreachable(unreachable)
    }

    private func exchange(on transport: any ByteTransport, address: String,
                          progress: @escaping @Sendable (Progress) -> Void) async throws -> Paired {
        let inbox = ReplyInbox()
        let user = code.user
        let pump = Task {
            var reader = PairingReplyReader(user: user)
            do {
                for try await chunk in transport.chunks {
                    for reply in try reader.feed(chunk) { inbox.push(.success(reply)) }
                    if reader.isFinished { break }
                }
                try reader.finish()
                inbox.push(.failure(PairingReply.Failure.closedEarly))
            } catch {
                inbox.push(.failure(error))
            }
        }
        defer { pump.cancel() }
        do {
            let result = try await converse(transport: transport, inbox: inbox, address: address, progress: progress)
            await transport.close()
            return result
        } catch {
            // Cancel, timeout or failure: close the channel (the machine treats it as declined).
            await transport.close()
            throw error
        }
    }

    private func converse(transport: any ByteTransport, inbox: ReplyInbox, address: String,
                          progress: @escaping @Sendable (Progress) -> Void) async throws -> Paired {
        do {
            try await transport.write(Data(offer.text.utf8))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PairingFailure.connection(address: address, String(describing: error))
        }
        progress(.offered(address: address))
        let first = try await next(inbox, within: timeouts.held, waiting: .held)
        guard case .held(let nonce) = first else { return try outcome(first, address: address) }
        progress(.confirm(sas: PairingSAS.code(code, offer: offer, nonce: nonce), address: address))
        return try outcome(try await next(inbox, within: timeouts.outcome, waiting: .outcome), address: address)
    }

    private func outcome(_ reply: PairingReply, address: String) throws -> Paired {
        switch reply {
        case .ok(_, let added, _): return Paired(address: address, added: added)
        case .err(let code): throw PairingFailure.machine(code)
        // The reader refuses anything else out of order before it gets here.
        case .held, .ready: throw PairingFailure.protocolError(.outOfOrder)
        }
    }

    private func next(_ inbox: ReplyInbox, within limit: Duration, waiting: PairingFailure.Stage) async throws -> PairingReply {
        do {
            return try await Deadline.run(limit) { try await inbox.next() }
        } catch is Deadline.Exceeded {
            throw PairingFailure.noAnswer(waiting)
        } catch let failure as PairingReply.Failure {
            throw PairingFailure.protocolError(failure)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PairingFailure.protocolError(.closedEarly)
        }
    }
}

/// Replies as the pump reads them, taken one at a time by the exchange.
private final class ReplyInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<PairingReply, Error>] = []
    private var waiter: CheckedContinuation<PairingReply, Error>?
    private var ended = false

    func push(_ result: Result<PairingReply, Error>) {
        let resume: (CheckedContinuation<PairingReply, Error>, Result<PairingReply, Error>)? = lock.withLock {
            guard !ended else { return nil }
            if case .failure = result { ended = true }
            if let waiter {
                self.waiter = nil
                return (waiter, result)
            }
            queue.append(result)
            return nil
        }
        if let (waiter, result) = resume { waiter.resume(with: result) }
    }

    func next() async throws -> PairingReply {
        try await withCheckedThrowingContinuation { cont in
            let ready: Result<PairingReply, Error>? = lock.withLock {
                if !queue.isEmpty { return queue.removeFirst() }
                waiter = cont
                return nil
            }
            if let ready { cont.resume(with: ready) }
        }
    }
}

/// Why a pairing didn't finish. Never carries the seed or the code.
public enum PairingFailure: Error, Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        /// Waiting for `HELD` after the offer.
        case held
        /// Waiting for `OK` or `ERR` while the code is shown.
        case outcome
    }

    /// The phone's public lines aren't there (or aren't its own two types).
    case keyNotReady
    /// The code ran out before it was used (by the phone's clock, with skew allowed).
    case expired
    /// An address answered with another host key. Nothing was sent; no other address is tried.
    case hostKeyMismatch(address: String, expected: String, got: String)
    /// sshd refused the bootstrap key (most likely `from=`).
    case refused(address: String)
    /// No address answered; each with why.
    case unreachable([String])
    /// The server has no post-quantum key exchange.
    case noCommonAlgorithm(address: String)
    /// The connection failed after the server answered, for another reason.
    case connection(address: String, String)
    /// The machine's `ERR`.
    case machine(PairingReply.Code)
    /// The machine broke the reply rules (including `OK` naming another login).
    case protocolError(PairingReply.Failure)
    /// No `HELD` or no outcome in time.
    case noAnswer(Stage)

    /// The machine's code was used by someone else first (`used` or `unknown_pairing`).
    public var usedByAnother: Bool {
        self == .machine(.used) || self == .machine(.unknownPairing)
    }

    /// What the phone says, `name` being the machine's name from the code. Every failure is
    /// said precisely: never a generic "it didn't work".
    public func message(name: String) -> String {
        switch self {
        case .keyNotReady:
            "This phone's key isn't ready yet. Wait a moment and scan the code again."
        case .expired:
            "This code has expired. Show a new one on the machine (press n in kelpie-pair), then scan it."
        case .hostKeyMismatch(let address, _, _):
            "\(address) answered with a different host key than the code on the machine shows. Nothing was sent or added. "
                + "Someone may be between you and the machine, or the address points to another machine. "
                + "Run kelpie-pair --address <name> to choose an address."
        // sshd refuses the same way when `from=` doesn't match and when the code's line is
        // already gone (someone else logged in with it first, or this code was used before: the
        // line goes on the first connection), so the phone can't tell these apart: it names each.
        // A code past its `exp` is `.expired` instead.
        case .refused:
            "\(name) refused the pairing code. Nothing was added. If the machine is asking for a code, someone else used this one first: decline there. "
                + "If this code was already used or has run out, press n on the machine for a new one. "
                + "Otherwise, if you reach it through a subnet router or another network, run kelpie-pair --no-from."
        case .unreachable:
            "Couldn't reach \(name) at any address in the code. Check that this phone is on the same network or tailnet, then try again."
        case .noCommonAlgorithm:
            "\(name)'s SSH server doesn't offer the post-quantum key exchange Kelpie needs (OpenSSH 9.9 or later). Nothing was added."
        case .connection(_, let why):
            "The connection to \(name) failed (\(why)). Nothing was added."
        case .machine(.used), .machine(.unknownPairing):
            "Someone else used this code first. Nothing was added. Decline on the machine, then run kelpie-pair again."
        case .machine(.declined):
            "\(name) declined the pairing. Nothing was added."
        case .machine(.expired):
            "The code expired on \(name). Nothing was added. Show a new one there, then scan it."
        case .machine(.timeout):
            "\(name) waited too long for the code to be typed. Nothing was added. Run kelpie-pair again."
        case .machine(.invalidKey):
            "\(name) refused this phone's key lines. Nothing was added."
        case .protocolError(.userMismatch):
            "\(name) answered for a different user than the code names, so the pairing was stopped. Run kelpie-pair again."
        case .protocolError:
            "\(name) answered in a way Kelpie doesn't understand, so the pairing was stopped. Run kelpie-pair again."
        case .noAnswer(.held):
            "\(name) didn't take the pairing request in time. Nothing was added. Run kelpie-pair again."
        case .noAnswer(.outcome):
            "The code wasn't typed on \(name) in time. Nothing was added. Run kelpie-pair again."
        }
    }
}
