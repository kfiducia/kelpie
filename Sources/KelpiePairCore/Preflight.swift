import Darwin
import Foundation
import HerdrKit

/// Runs a program with a time limit and returns its stdout.
public enum Shell {
    /// stdout when the program exits 0 within `timeout`, else nil. stderr is discarded.
    public static func output(_ program: String, _ arguments: [String]) -> String? {
        run(program, arguments, environment: nil, timeout: 10)
    }

    public static func run(_ program: String, _ arguments: [String], environment: [String: String]?,
                           timeout: TimeInterval) -> String? {
        if case .output(let text) = runDetailed(program, arguments, environment: environment, timeout: timeout) { return text }
        return nil
    }

    /// How a run ended, for a caller that must say why it got nothing.
    public enum Result: Equatable, Sendable {
        case output(String)
        /// It couldn't start, or exited non-zero.
        case failed
        /// It ran past `timeout` and was killed.
        case timedOut
        /// It exited, but something it started kept its stdout open past the 2 s read cap.
        case stdoutHeldOpen
    }

    public static func runDetailed(_ program: String, _ arguments: [String], environment: [String: String]?,
                                   timeout: TimeInterval) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = arguments
        if let environment { p.environment = environment }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return .failed }
        // Read while it runs, so a full pipe can't stall it.
        let reader = DispatchQueue(label: "kelpie-pair.shell")
        nonisolated(unsafe) var data = Data()
        let read = DispatchSemaphore(value: 0)
        reader.async {
            data = out.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            // SIGTERM, then SIGKILL: a child that ignores SIGTERM (an ignored signal is inherited
            // across exec) must not hold the helper. Every wait is bounded.
            p.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 2)
            }
            return .timedOut
        }
        // Something the profile started in the background may keep stdout open after the shell
        // exits: don't wait for it.
        guard read.wait(timeout: .now() + 2) == .success else { return .stdoutHeldOpen }
        guard p.terminationStatus == 0 else { return .failed }
        return .output(String(decoding: data, as: UTF8.self))
    }
}

/// What the helper checks before it writes anything, each refusal with a plain reason.
public struct Preflight: Sendable {
    public struct Report: Sendable {
        public var user: String
        /// The login shell sshd runs commands with.
        public var shell: String
        /// Where that shell finds `hc`.
        public var hcPath: String
        /// The host key the code pins, `type base64`.
        public var hostKey: String
        public var addresses: [String]
        /// Tailnet addresses where Tailscale SSH answered, left out of the code.
        public var droppedForTailscaleSSH: [String]
        public var port: Int
    }

    public var paths: PairPaths
    public var port = 22
    /// `--address`: replaces the collected addresses.
    public var addressOverride: [String]?
    public var environment: [String: String] = ProcessInfo.processInfo.environment
    public var etcSSH = "/etc/ssh"
    public var uid: uid_t = getuid()
    public var shell: String?
    /// The environment the `hc` check runs with; nil: `loginEnvironment`, what sshd gives a session.
    public var hcEnvironment: [String: String]?
    public var interfaces: @Sendable () -> [NetInterface] = { NetInterface.current() }
    public var magicDNSName: @Sendable () -> String? = { AddressList.magicDNSName() }
    public var banner: @Sendable (String, Int) -> String? = { TailscaleSSHCheck.readBanner(host: $0, port: $1) }

    public init(paths: PairPaths) { self.paths = paths }

    public func run() throws -> Report {
        guard (1...65535).contains(port) else { throw PairRefusal("--port must be between 1 and 65535") }
        guard let user = Posix.login(uid), PairingCode.isUser(user) else {
            throw PairRefusal("Your login name isn't one the phone can use (letters, digits, _ . - only)")
        }
        try AuthorizedKeys(paths: paths, uid: uid).check()
        let shell = self.shell ?? Self.testLoginShell(environment) ?? Self.loginShell(uid)
        let hc = try Self.findHC(shell: shell, environment: hcEnvironment ?? Self.loginEnvironment(uid, shell: shell))
        let hostKey = try Self.hostKey(environment: environment, etcSSH: etcSSH)
        let candidates: [String]
        if let addressOverride {
            candidates = try AddressList.override(addressOverride)
        } else {
            candidates = AddressList.collect(magicDNSName: magicDNSName(), interfaces: interfaces())
        }
        let (kept, dropped) = TailscaleSSHCheck.filter(candidates, port: port, banner: banner)
        guard !kept.isEmpty else {
            if !dropped.isEmpty {
                throw PairRefusal("Tailscale SSH answers on every address (\(dropped.joined(separator: ", "))), so the phone would meet Tailscale's host key, not this machine's. Turn Tailscale SSH off, or give a LAN address with --address")
            }
            throw PairRefusal("This machine has no address to put in the code; give one with --address")
        }
        return Report(user: user, shell: shell, hcPath: hc, hostKey: hostKey, addresses: kept,
                      droppedForTailscaleSSH: dropped, port: port)
    }

    public static let loginShellOverride = "KELPIE_PAIR_LOGIN_SHELL"

    /// `KELPIE_PAIR_LOGIN_SHELL`, for tests only and only with `KELPIE_PAIR_TEST=1` (as
    /// `KELPIE_PAIR_HOME`): the local-sshd harness's stub login shell, which finds its stub `hc`,
    /// so the end-to-end test can run the real helper without the person's own login profile.
    static func testLoginShell(_ environment: [String: String]) -> String? {
        guard environment[PairPaths.testFlag] == "1", let shell = environment[loginShellOverride], shell.hasPrefix("/") else {
            return nil
        }
        return shell
    }

    /// The shell sshd runs commands with: the password database's, not the terminal's `$SHELL`.
    public static func loginShell(_ uid: uid_t = getuid()) -> String {
        guard let pw = getpwuid(uid), let shell = pw.pointee.pw_shell, shell.pointee != 0 else { return "/bin/sh" }
        return String(cString: shell)
    }

    /// The environment sshd starts a session with: not the terminal's, whose PATH may hold
    /// directories only an interactive shell's `~/.zshrc` adds (sshd's `zsh -lc` never reads it).
    public static func loginEnvironment(_ uid: uid_t = getuid(), shell: String? = nil) -> [String: String] {
        let user = Posix.login(uid) ?? ""
        let home = getpwuid(uid).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return ["HOME": home, "USER": user, "LOGNAME": user, "SHELL": shell ?? loginShell(uid),
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    }

    /// `<shell> -lc 'command -v hc'`, in `environment` (sshd's, by default): every connection
    /// from the phone runs `hc connect` that way.
    public static func findHC(shell: String, environment: [String: String] = loginEnvironment()) throws -> String {
        let result = Shell.runDetailed(shell, ["-lc", "command -v hc"], environment: environment, timeout: 15)
        switch result {
        case .timedOut:
            throw PairRefusal("\(shell) -lc 'command -v hc' didn't finish within 15 s; something in your login profile is waiting. The phone's every connection runs hc connect through that shell, so fix the profile first")
        case .stdoutHeldOpen:
            throw PairRefusal("\(shell) -lc 'command -v hc' finished, but something your login profile starts in the background kept its output open. The phone's every connection runs hc connect through that shell; stop the profile from leaving a background process attached to it")
        case .output, .failed: break
        }
        var out: String?
        if case .output(let text) = result {
            out = text.split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces)
        }
        guard let out, !out.isEmpty else {
            throw PairRefusal("\(shell) -lc 'command -v hc' finds no hc. The phone's every connection runs hc connect through your login shell, so pairing would seem to work and then fail. Install herdr, or put hc on the PATH your login shell sets")
        }
        return out
    }

    /// The host key the code pins: the first type in `SSHTransport.hostKeyAlgorithms` order
    /// (ed25519, then P-521, then P-384) among `/etc/ssh/ssh_host_{ed25519,ecdsa}_key.pub`, or the
    /// one in `HERDR_HOST_KEY_FILE` when that is set (as `authorizeScript` does).
    public static func hostKey(environment: [String: String], etcSSH: String = "/etc/ssh") throws -> String {
        let files = environment["HERDR_HOST_KEY_FILE"].map { [$0] }
            ?? ["ssh_host_ed25519_key.pub", "ssh_host_ecdsa_key.pub"].map { etcSSH + "/" + $0 }
        var found: [String] = []
        for file in files {
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: " ")
                guard fields.count >= 2 else { continue }
                let key = String(fields[0]) + " " + String(fields[1])
                if PairingCode.isPinnableHostKey(key) { found.append(key) }
            }
        }
        let order = SSHTransport.hostKeyAlgorithms
        guard let best = found.min(by: { a, b in
            order.firstIndex(of: String(a.split(separator: " ")[0]))! < order.firstIndex(of: String(b.split(separator: " ")[0]))!
        }) else {
            throw PairRefusal("No host key the phone can pin (ed25519, P-521 or P-384) in \(files.joined(separator: ", "))")
        }
        return best
    }
}
