import CryptoKit
import Darwin
import Foundation
import HerdrKit
import NIOSSH

/// What the self-test found, before any code is shown.
public struct SelfTestReport: Equatable, Sendable {
    /// The bootstrap key type sshd verified: the code's `kt`.
    public var keyType: String
    /// The phone's login key type sshd verified first, in the order the phone offers them.
    public var loginKeyType: String

    public init(keyType: String, loginKeyType: String) {
        self.keyType = keyType
        self.loginKeyType = loginKeyType
    }

    /// "ML-DSA-44+Ed25519" or "P-384", as the confirmation prompt names keys.
    public var loginKey: String { KeyProbe.describe(loginKeyType) }
    /// The phone will fall back to its P-384 key: this sshd doesn't verify the hybrid one.
    public var fallsBackToP384: Bool { loginKeyType != MLDSA44Ed25519Key.algorithm }
}

/// Choosing a key type by what sshd does, never by its version: log in with a throwaway key of
/// each candidate type in order, and take the first one sshd verifies.
public enum KeyProbe {
    /// The bootstrap key types to try, best first. Slice 1 makes only Ed25519 codes; a hybrid
    /// bootstrap goes in front of it later, and the type is still set by what sshd verified.
    public static let bootstrapCandidates = ["ssh-ed25519"]
    /// The phone's login key types, in the order its `KeyAuth` offers them.
    public static let loginCandidates = [MLDSA44Ed25519Key.algorithm, "ecdsa-sha2-nistp384"]

    /// One login's result.
    public enum Login: Equatable, Sendable {
        /// sshd verified the key and the forced command answered `KELPIE-PAIR-READY`.
        case verified
        /// sshd refused the key: try the next type.
        case refused
        /// Anything else (no sshd, a different host key, no common key exchange, no answer):
        /// trying another type wouldn't help, so the self-test stops with this reason.
        case failed(String)
    }

    /// The first candidate `login` verifies; nil when sshd refused every one. Stops at the first
    /// failure.
    public static func firstVerified(_ candidates: [String], login: (String) async -> Login) async throws -> String? {
        for type in candidates {
            switch await login(type) {
            case .verified: return type
            case .refused: continue
            case .failed(let reason): throw PairRefusal(reason)
            }
        }
        return nil
    }

    public static func describe(_ type: String) -> String {
        switch type {
        case MLDSA44Ed25519Key.algorithm: "ML-DSA-44+Ed25519"
        case "ecdsa-sha2-nistp384": "P-384"
        case "ssh-ed25519": "Ed25519"
        default: type
        }
    }

    /// A key made in memory for one probe login; nothing is written but its public line.
    public static func throwawayKey(_ type: String) throws -> NIOSSHPrivateKey {
        switch type {
        case "ssh-ed25519": return NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        case MLDSA44Ed25519Key.algorithm: return NIOSSHPrivateKey(custom: try MLDSA44Ed25519Key())
        case "ecdsa-sha2-nistp384": return NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        default: throw PairRefusal("No throwaway key for \(type)")
        }
    }
}

/// The bootstrap lines the self-test adds for a moment, so an interrupted run removes them too.
/// A line is written and listed under the lock `cleanup` takes, so none can be written after the
/// cleanup looked: once it has begun, `write` refuses.
public final class ProbeLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var keys: AuthorizedKeys?
    private var closing = false

    public init() {}

    enum Written: Equatable { case added, notAdded, closing }

    /// Lists `line` and appends it to `keys`.
    func write(_ line: String, keys: AuthorizedKeys) throws -> Written {
        try lock.withLock {
            guard !closing else { return .closing }
            lines.append(line)
            self.keys = keys
            // If the append throws, the line stays listed: it may be in the file anyway.
            guard try keys.append([line]) == [line] else {
                lines.removeAll { $0 == line }
                return .notAdded
            }
            return .added
        }
    }

    func forget(_ line: String) { lock.withLock { lines.removeAll { $0 == line } } }

    /// Removes any still listed (the signal path), and refuses any later `write`.
    public func cleanup() {
        lock.withLock {
            closing = true
            defer { lines = [] }
            guard !lines.isEmpty, let keys else { return }
            _ = try? keys.remove(exactly: lines)
        }
    }
}

/// What the session asks before showing a code.
public protocol PairSelfTesting: Sendable {
    func run(_ pairing: Pairing) async throws -> SelfTestReport
}

/// The self-test, in process, through HerdrKit's `SSHTransport`: the phone's own client code
/// (its key exchange, `hostKeyAlgorithms(pinned:)`, `KeyAuth`), connecting to 127.0.0.1 with
/// the host key the code will pin, then `PROBE`, which the helper answers `KELPIE-PAIR-READY`
/// while no code is on screen.
///
/// The first run probes: a throwaway line for each bootstrap candidate type (the first sshd
/// verifies is `kt`), then one for each of the phone's login key types (whether its login will
/// use the hybrid key or fall back to P-384). Each throwaway line carries the pairing's own
/// restrictions, `from=`, `expiry-time` and forced command, and is removed straight after its
/// login. Every run then logs in with the pairing's real bootstrap key. Nothing is written to a
/// key file at any point.
public final class SelfTest: PairSelfTesting, @unchecked Sendable {
    public enum KeyChoice: Equatable, Sendable {
        /// The pairing's own bootstrap key, on the line it wrote.
        case bootstrap
        /// A throwaway key of this type, on a line added for the login and removed after it.
        case throwaway(String)
    }

    public let port: Int
    public let probeLines: ProbeLines
    /// One login. The default is the real one; tests stub it.
    public var tryKey: @Sendable (Pairing, KeyChoice) async -> KeyProbe.Login
    private let lock = NSLock()
    private var probed: SelfTestReport?

    public init(port: Int, probeLines: ProbeLines = ProbeLines(), loginTimeout: TimeInterval = 15) {
        self.port = port
        self.probeLines = probeLines
        let lines = probeLines
        tryKey = { pairing, choice in
            await SelfTest.login(pairing, choice: choice, port: port, probeLines: lines, timeout: loginTimeout)
        }
    }

    public func run(_ pairing: Pairing) async throws -> SelfTestReport {
        let report: SelfTestReport
        if let done = lock.withLock({ probed }) {
            report = done
        } else {
            report = try await probe(pairing)
            lock.withLock { probed = report }
        }
        switch await tryKey(pairing, .bootstrap) {
        case .verified: return report
        case .refused: throw PairRefusal(Self.refusedMessage(kind: "the code's one-time key", port: port))
        case .failed(let reason): throw PairRefusal(reason)
        }
    }

    func probe(_ pairing: Pairing) async throws -> SelfTestReport {
        let try_ = tryKey
        guard let keyType = try await KeyProbe.firstVerified(KeyProbe.bootstrapCandidates, login: { await try_(pairing, .throwaway($0)) }) else {
            throw PairRefusal(Self.refusedMessage(kind: "a one-time key (\(KeyProbe.bootstrapCandidates.map(KeyProbe.describe).joined(separator: ", ")))", port: port))
        }
        guard PairingCode.keyTypes.contains(keyType), keyType == Bootstrap.keyType else {
            throw PairRefusal("sshd verified a \(KeyProbe.describe(keyType)) one-time key, but this kelpie-pair makes only \(PairingCode.keyTypes.map(KeyProbe.describe).joined(separator: ", ")) codes")
        }
        guard let login = try await KeyProbe.firstVerified(KeyProbe.loginCandidates, login: { await try_(pairing, .throwaway($0)) }) else {
            throw PairRefusal("sshd on 127.0.0.1:\(port) refuses both of the phone's key types (ML-DSA-44+Ed25519 and P-384), so the phone could never log in after pairing. Check PubkeyAcceptedAlgorithms in sshd_config")
        }
        return SelfTestReport(keyType: keyType, loginKeyType: login)
    }

    static func refusedMessage(kind: String, port: Int) -> String {
        "sshd on 127.0.0.1:\(port) refused \(kind). It may not be reading ~/.ssh/authorized_keys (AuthorizedKeysFile set elsewhere, or StrictModes finding a file or folder others can write), or PubkeyAcceptedAlgorithms leaves the type out. Nothing was paired"
    }

    // MARK: The real login

    static func login(_ pairing: Pairing, choice: KeyChoice, port: Int, probeLines: ProbeLines,
                      timeout: TimeInterval) async -> KeyProbe.Login {
        let key: NIOSSHPrivateKey
        var added: String?
        do {
            switch choice {
            case .bootstrap:
                key = NIOSSHPrivateKey(ed25519Key: try pairing.bootstrap.privateKey())
            case .throwaway(let type):
                key = try KeyProbe.throwawayKey(type)
                let line = BootstrapLine.make(id: pairing.bootstrap.id, publicKey: String(openSSHPublicKey: key.publicKey),
                                              expires: pairing.bootstrap.expires, helperPath: pairing.options.helperPath,
                                              from: pairing.options.from)
                switch try probeLines.write(line, keys: pairing.keys) {
                case .added: added = line
                case .notAdded:
                    return .failed("Couldn't add the self-test's throwaway \(KeyProbe.describe(type)) key to authorized_keys")
                case .closing:
                    return .failed("Interrupted")
                }
            }
        } catch {
            return .failed("The self-test couldn't start: \(error)")
        }

        let result = await attempt(key: key, pairing: pairing, port: port, timeout: timeout)

        guard let line = added else { return result }
        do {
            let removal = try pairing.keys.remove(exactly: [line])
            guard removal.stillPresent.isEmpty else { throw PairRefusal("authorized_keys was replaced meanwhile and the line is back") }
            probeLines.forget(line)
        } catch {
            return .failed("The self-test couldn't remove its throwaway key from authorized_keys (\(error)); sshd stops accepting it at \(BootstrapLine.expiryTime(pairing.bootstrap.expires))Z")
        }
        return result
    }

    /// Connects as the phone would, sends `PROBE`, and waits for `KELPIE-PAIR-READY`.
    static func attempt(key: NIOSSHPrivateKey, pairing: Pairing, port: Int, timeout: TimeInterval) async -> KeyProbe.Login {
        let address = MachineAddress(host: "127.0.0.1", port: port, user: pairing.options.user, hostKey: pairing.options.hostKey)
        let outcome: KeyProbe.Login? = await withTaskGroup(of: KeyProbe.Login?.self) { group in
            group.addTask {
                let transport: SSHTransport
                do {
                    transport = try await SSHTransport.connect(to: address, keys: [key], connectTimeout: .seconds(5))
                } catch {
                    return classify(error, port: port, hostKey: pairing.options.hostKey)
                }
                defer { Task { await transport.close() } }
                do {
                    try await transport.send(Data(OfferFraming.probe.utf8))
                    var stray = 0
                    reading: for try await line in transport.lines {
                        let text = String(decoding: line, as: UTF8.self)
                        switch try PairingReply.parse(line: text) {
                        case .ready?: return .verified
                        case .err(let code)?:
                            return .failed("sshd accepted the self-test's key, but kelpie-pair accept answered \(code.rawValue)")
                        case .some: return .failed("kelpie-pair accept gave an unexpected answer to the self-test")
                        case nil:
                            stray += 1
                            if stray > 50 { break reading }
                        }
                    }
                } catch {}
                return .failed("sshd accepted the self-test's key, but the forced command never answered. Is there a ForceCommand in sshd_config, or does your login shell's profile fail when run without a terminal?")
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return outcome ?? .failed("The self-test login to 127.0.0.1:\(port) didn't finish within \(Int(timeout)) s")
    }

    static func classify(_ error: Error, port: Int, hostKey: String) -> KeyProbe.Login {
        switch error {
        case SSHError.notAuthorized:
            return .refused
        case SSHError.hostKeyChanged(_, let got):
            let type = String(hostKey.split(separator: " ").first ?? "")
            return .failed("sshd on 127.0.0.1:\(port) presented a different \(type) host key (\(got.prefix(40))...) than the one the code would pin. Is HERDR_HOST_KEY_FILE pointing at another machine's key, or another sshd listening on that port?")
        case SSHError.noCommonAlgorithm:
            return .failed("sshd on 127.0.0.1:\(port) doesn't offer the post-quantum key exchange the phone requires (mlkem768x25519-sha256, OpenSSH 9.9 or later)")
        default:
            let text = "\(error)"
            if text.localizedCaseInsensitiveContains("refused") || text.localizedCaseInsensitiveContains("connect timeout") {
                return .failed("Nothing answered on 127.0.0.1:\(port). Turn on Remote Login (System Settings > General > Sharing), or give the port sshd listens on with --port")
            }
            return .failed("The self-test login to 127.0.0.1:\(port) failed: \(text)")
        }
    }
}
