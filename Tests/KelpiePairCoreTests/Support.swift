import CryptoKit
import Darwin
import Foundation
import HerdrKit
import NIOSSH
@testable import KelpiePairCore

/// A temporary home under /tmp (short: a Unix socket path allows 103 bytes), removed on deinit.
/// Nothing here ever touches the real ~/.ssh.
final class TempHome: @unchecked Sendable {
    let path: String
    var paths: PairPaths { PairPaths(home: path) }
    var environment: [String: String] { [PairPaths.homeOverride: path, PairPaths.testFlag: "1"] }

    init() throws {
        var template = Array("/tmp/kp-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw PairRefusal("mkdtemp failed") }
        var real = [CChar](repeating: 0, count: Int(PATH_MAX))
        path = String(cString: realpath(made, &real))
        try FileManager.default.createDirectory(atPath: path + "/.ssh", withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    var authorizedKeys: String { paths.authorizedKeys }

    func write(_ text: String, mode: Int = 0o600) throws {
        try text.write(toFile: authorizedKeys, atomically: false, encoding: .utf8)
        chmod(authorizedKeys, mode_t(mode))
    }

    func read() -> String { (try? String(contentsOfFile: authorizedKeys, encoding: .utf8)) ?? "" }
    func lines() -> [String] { read().split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty } }
}

enum TestKeys {
    static func hostKey() -> String {
        BootstrapLine.ed25519PublicKey(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
    }

    /// A P-384 public line as the phone sends it.
    static func p384Line(comment: String = "kelpie-test-phone") -> String {
        String(openSSHPublicKey: NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey()).publicKey) + " " + comment
    }

    static func hybridLine(comment: String = "kelpie-test-phone") throws -> String {
        String(openSSHPublicKey: NIOSSHPrivateKey(custom: try MLDSA44Ed25519Key()).publicKey) + " " + comment
    }
}

/// A clock tests can move.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ value: Int = Int(Date().timeIntervalSince1970)) { self.value = value }
    var now: Int { lock.withLock { value } }
    func advance(_ seconds: Int) { lock.withLock { value += seconds } }
}

/// Plays the person at the machine: answers each attempt from `answers`; `.phone` types whatever
/// the phone shows (set once the test has read `HELD`).
final class ScriptedConfirmer: PairConfirmer, @unchecked Sendable {
    enum Answer { case text(String?), phone, never }
    private let lock = NSLock()
    private var answers: [Answer]
    private var phoneCode: String?
    private(set) var attempts: [Int] = []

    init(_ answers: [Answer]) { self.answers = answers }

    func phoneShows(_ code: UInt32) { lock.withLock { phoneCode = PairingSAS.display(code) } }
    var asked: [Int] { lock.withLock { attempts } }

    func typedCode(for offer: PairingOffer, attempt: Int) async -> String? {
        let answer: Answer = lock.withLock {
            attempts.append(attempt)
            return answers.isEmpty ? .text(nil) : answers.removeFirst()
        }
        switch answer {
        case .text(let text): return text
        case .phone:
            while !Task.isCancelled {
                if let code = lock.withLock({ phoneCode }) { return code }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        case .never:
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            return nil
        }
    }
}

/// `kelpie-pair accept` run in-process, with pipes for its stdin and stdout: what sshd would
/// hand it for the phone's session.
final class AcceptRun: @unchecked Sendable {
    let stdinWrite: Int32
    let stdoutRead: Int32
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var status: Int32?
    private var buffer = Data()

    init(id: String, home: TempHome, arguments: [String]? = nil) {
        var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
        pipe(&input)
        pipe(&output)
        stdinWrite = input[1]
        stdoutRead = output[0]
        let (inRead, outWrite) = (input[0], output[1])
        let args = arguments ?? ["--id", id]
        let env = home.environment
        let thread = Thread { [self] in
            let code = Accept.run(arguments: args, environment: env, input: inRead, output: outWrite, readTimeout: 3)
            close(inRead)
            close(outWrite)
            lock.withLock { status = code }
            done.signal()
        }
        thread.start()
    }

    private var hungUp = false

    deinit {
        hangUp()
        close(stdoutRead)
    }

    func send(_ text: String) { _ = text.withCString { Darwin.write(stdinWrite, $0, strlen($0)) } }
    func hangUp() {
        let first = lock.withLock { defer { hungUp = true }; return !hungUp }
        if first { close(stdinWrite) }
    }

    /// The next line it writes, without the newline; nil on end of file or after `timeout`.
    func line(timeout: TimeInterval = 5) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0, Posix.waitReadable(stdoutRead, milliseconds: Int32(left * 1000)),
                  let chunk = Posix.read(stdoutRead), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
    }

    func exitStatus(timeout: TimeInterval = 5) -> Int32? {
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        return lock.withLock { status }
    }
}

extension Pairing.Options {
    static func test(_ home: TempHome, hostKey: String = TestKeys.hostKey(), clock: TestClock? = nil) -> Pairing.Options {
        var o = Pairing.Options(paths: home.paths, helperPath: "/usr/local/bin/kelpie-pair", user: Posix.login()!,
                                hostKey: hostKey, from: ["192.0.2.0/24", "127.0.0.1", "::1"])
        if let clock { o.now = { clock.now } }
        return o
    }
}

/// Polls `condition` for up to `timeout`.
func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}
