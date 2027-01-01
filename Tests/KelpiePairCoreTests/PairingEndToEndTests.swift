import CryptoKit
import Darwin
import Foundation
import HerdrKit
import NIOSSH
import Testing
@testable import KelpiePairCore

/// The whole pairing end to end, against the throwaway sshd `scripts/test-pairing-sshd.sh` starts
/// (it sets the same variables as for `PairingSSHDTests`, plus HERDR_PAIR_SSH_BIN, the folder of
/// its stub `hc` and stub login shell).
///
///  - The machine's side is the **built `kelpie-pair` executable**, run as a child process with
///    `--json --port <sshd> --address 127.0.0.1`: its own pre-flight, self-test,
///    `authorized_keys` writes in the temporary home and forced command `kelpie-pair accept`.
///    The test drives it only through the `--json` events and commands (`JSON.md`).
///  - The phone's side is **HerdrKit's `PairingClient` with `SSHPairingConnector`** only, the code
///    the app runs: the code string from the `code` event, decoded with `PairingCode`, and keys
///    generated for the test (hybrid ML-DSA-44+Ed25519, and P-384).
///
/// Three cases can't be set up through the binary's command line (sshd's own `expiry-time`
/// with the helper's cleanup off, and a `from=` that excludes 127.0.0.1): those start the
/// pairing in process (`Pairing.start`, the same code the binary runs) and still use the real
/// sshd and the real `PairingClient`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDR_PAIR_SSH_DIR"] != nil))
struct PairingEndToEndTests {
    let env = ProcessInfo.processInfo.environment
    var home: PairPaths { PairPaths(home: env["HERDR_PAIR_SSH_DIR"]!) }
    var port: Int { Int(env["HERDR_PAIR_SSH_PORT"]!)! }
    var hostKey: String {
        let text = try! String(contentsOfFile: env["HERDR_PAIR_SSH_HOSTKEY"]!, encoding: .utf8)
        return text.split(separator: " ").prefix(2).joined(separator: " ")
    }

    static let phoneName = "Phone of A. Person"
    /// A line that was there before: every test checks it is left byte for byte.
    static let existing = Discovery.restrictedLine(
        String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey) + " kelpie-existing-test-key")
    static var before: String { existing + "\n" }

    // MARK: Fixtures

    /// The phone: its two login keys, as `KeyStore` would hold them.
    struct Phone {
        let hybrid = NIOSSHPrivateKey(custom: try! MLDSA44Ed25519Key())
        let p384 = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        var publicLines: String {
            [String(openSSHPublicKey: hybrid.publicKey), String(openSSHPublicKey: p384.publicKey)].joined(separator: "\n")
        }
        /// What the machine must append: `Discovery.restrictedLines` for these keys, with the
        /// comment the phone folds from its device name.
        var expectedLines: [String] {
            let comment = PairingComment.fold(deviceName: PairingEndToEndTests.phoneName)
            return Discovery.restrictedLines([String(openSSHPublicKey: hybrid.publicKey) + " " + comment,
                                              String(openSSHPublicKey: p384.publicKey) + " " + comment].joined(separator: "\n"))
        }

        func client(_ code: PairingCode, connector: any PairingConnector = SSHPairingConnector(),
                    now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970) }) throws -> PairingClient {
            try PairingClient(code: code, publicLines: publicLines, phoneName: PairingEndToEndTests.phoneName,
                              deviceName: PairingEndToEndTests.phoneName, connector: connector, now: now)
        }
    }

    func reset() throws {
        try Self.before.write(toFile: home.authorizedKeys, atomically: false, encoding: .utf8)
        chmod(home.authorizedKeys, 0o600)
    }

    func file() throws -> String { try String(contentsOfFile: home.authorizedKeys, encoding: .utf8) }

    /// Lines the helper writes for a code (any `kelpie-pair:<id>:exp:<t>` comment).
    func bootstrapLines() throws -> [String] {
        try file().split(separator: "\n").map(String.init).filter { $0.contains(" kelpie-pair:") }
    }

    func sockets() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home.socketDir)) ?? []).filter { $0.hasSuffix(".sock") }
    }

    /// Nothing of a pairing left: no bootstrap line, no socket.
    func expectNothingLeft(_ comment: Comment = "", sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try bootstrapLines().isEmpty, comment, sourceLocation: sourceLocation)
        #expect(sockets().isEmpty, comment, sourceLocation: sourceLocation)
    }

    func address(_ hostKey: String? = nil, command: String = "echo NOT-HC") -> MachineAddress {
        MachineAddress(host: "127.0.0.1", port: port, user: NSUserName(), command: command, hostKey: hostKey ?? self.hostKey)
    }

    func options(from: [String]?) -> Pairing.Options {
        Pairing.Options(paths: home, helperPath: env["KELPIE_PAIR_BIN"]!, user: NSUserName(), hostKey: hostKey, from: from)
    }

    /// The helper as the desktop app runs it.
    func startHelper() throws -> HelperProcess {
        let stub = env["HERDR_PAIR_SSH_BIN"]!
        return try HelperProcess(
            binary: env["KELPIE_PAIR_BIN"]!,
            arguments: ["--json", "--port", String(port), "--address", "127.0.0.1"],
            environment: [
                "PATH": "/usr/bin:/bin",
                PairPaths.testFlag: "1",
                PairPaths.homeOverride: home.home,
                Preflight.loginShellOverride: stub + "/login-shell",
                "HERDR_HOST_KEY_FILE": env["HERDR_PAIR_SSH_HOSTKEY"]!,
            ])
    }

    /// Starts the helper and reads `selftest` then `code`; checks what the code carries.
    func helperWithCode() async throws -> (HelperProcess, String, [String: Any]) {
        let helper = try startHelper()
        let tested = try await helper.expect("selftest")
        #expect(tested["kt"] as? String == "ssh-ed25519")
        let shown = try await helper.expect("code")
        let text = try #require(shown["code"] as? String)
        let code = try PairingCode.decode(text)
        #expect(code.hostKey == hostKey, "the code pins this sshd's host key")
        #expect(code.addresses == ["127.0.0.1"] && code.port == port && code.user == NSUserName())
        #expect(shown["exp"] as? Int == code.expires)
        #expect(try bootstrapLines().count == 1, "the code's own line, and no self-test line")
        #expect(try file().hasPrefix(Self.before), "the existing line is untouched")
        return (helper, text, tested)
    }

    /// The phone's progress, as a stream the test can wait on.
    final class Progress: @unchecked Sendable {
        let stream: AsyncStream<PairingClient.Progress>
        let sink: AsyncStream<PairingClient.Progress>.Continuation
        init() { (stream, sink) = AsyncStream.makeStream() }
        var callback: @Sendable (PairingClient.Progress) -> Void { { [sink] in sink.yield($0) } }

        /// The confirmation code the phone shows (after `HELD`).
        func sas(timeout: Duration = .seconds(30)) async throws -> UInt32 {
            try await Deadline.run(timeout) { [stream] in
                for await step in stream { if case .confirm(let sas, _) = step { return sas } }
                throw PairRefusal("the phone showed no code")
            }
        }
    }

    func failure(_ task: Task<PairingClient.Paired, Error>) async -> PairingFailure? {
        do {
            let paired = try await task.value
            Issue.record("expected a failure, got \(paired)")
            return nil
        } catch {
            guard let failure = error as? PairingFailure else {
                Issue.record("not a PairingFailure: \(error)")
                return nil
            }
            return failure
        }
    }

    /// The first line `session` prints: the stub `hc connect` says `KELPIE-STUB-HC connect`.
    func firstLine(loggingInWith key: NIOSSHPrivateKey) async throws -> String? {
        let session = try await SSHTransport.connect(to: address(), keys: [key])
        defer { Task { await session.close() } }
        return try await Deadline.run(.seconds(10)) {
            for try await line in session.lines { return String(decoding: line, as: UTF8.self) }
            return nil
        }
    }

    // MARK: The whole pairing

    /// Offer, HELD, the confirmation code on the phone, typed back as `confirm`, OK, the lines
    /// byte for byte, the first real login, revoke, and the login refused again.
    @Test func aPairingFromCodeToRevoke() async throws {
        try reset()
        let (helper, text, tested) = try await helperWithCode()
        defer { helper.stop() }
        let login = try #require(tested["login"] as? String)
        #expect(["ML-DSA-44+Ed25519", "P-384"].contains(login))
        print("e2e: this sshd's self-test chose the \(login) login key")

        let phone = Phone()
        let progress = Progress()
        let client = try phone.client(try PairingCode.decode(text))
        let running = Task { try await client.run(progress: progress.callback) }

        // HELD: the phone shows its code; the machine shows the offer.
        let sas = try await progress.sas()
        let offer = try await helper.expect("offer")
        #expect(offer["phone"] as? String == Self.phoneName)
        #expect(offer["keys"] as? [String] == ["ML-DSA-44+Ed25519", "P-384"])
        #expect(offer["attempt"] as? Int == 1 && offer["tries"] as? Int == 3)
        #expect(try bootstrapLines().isEmpty, "the line went on the first connection, before the code was typed")

        helper.send(#"{"cmd":"confirm","code":"\#(PairingSAS.display(sas))"}"#)
        let paired = try await running.value
        #expect(paired.address == "127.0.0.1" && paired.added == 2, "OK user=<login> added=2")

        let event = try await helper.expect("paired")
        let expected = phone.expectedLines
        #expect(event["fingerprints"] as? [String] == expected.compactMap(KeyFingerprint.sha256(line:)))
        #expect(event["keys"] as? [String] == ["ML-DSA-44+Ed25519", "P-384"])
        #expect(event["alreadyPresent"] as? Int == 0)
        #expect(try file() == Self.before + expected.map { $0 + "\n" }.joined(),
                "the enrolled lines are byte for byte Discovery.restrictedLines, after the existing line")
        try expectNothingLeft()
        var st = stat()
        stat(home.authorizedKeys, &st)
        let (inode, mode) = (st.st_ino, st.st_mode)

        // The first real login, pinned to the code's hk: the forced command runs hc connect.
        #expect(try await firstLine(loggingInWith: phone.p384) == "KELPIE-STUB-HC connect")
        if login == "ML-DSA-44+Ed25519" {
            #expect(try await firstLine(loggingInWith: phone.hybrid) == "KELPIE-STUB-HC connect")
            print("e2e: the enrolled ML-DSA-44+Ed25519 key logged in too")
        }

        // Revoke: exactly those lines go, in place.
        helper.send(#"{"cmd":"revoke"}"#)
        let revoked = try await helper.expect("revoked")
        #expect(revoked["fingerprints"] as? [String] == expected.compactMap(KeyFingerprint.sha256(line:)))
        #expect(revoked["problem"] is NSNull)
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 1, "revoked: exit 1")
        #expect(try file() == Self.before, "byte for byte what was there before")
        stat(home.authorizedKeys, &st)
        #expect(st.st_ino == inode && st.st_mode == mode, "same inode and mode")

        await #expect(throws: SSHError.notAuthorized) { _ = try await firstLine(loggingInWith: phone.p384) }
        await #expect(throws: SSHError.notAuthorized) { _ = try await firstLine(loggingInWith: phone.hybrid) }
        try expectNothingLeft()
    }

    // MARK: Negative cases

    /// 1. A code works once: after a pairing, the same code is refused by sshd (its line went on
    /// the first connection), and the phone says so precisely.
    @Test func aCodeIsUsedOnce() async throws {
        try reset()
        let (helper, text, _) = try await helperWithCode()
        defer { helper.stop() }
        let phone = Phone()
        let progress = Progress()
        let client = try phone.client(try PairingCode.decode(text))
        let running = Task { try await client.run(progress: progress.callback) }
        let sas = try await progress.sas()
        _ = try await helper.expect("offer")
        helper.send(#"{"cmd":"confirm","code":"\#(PairingSAS.display(sas))"}"#)
        #expect(try await running.value.added == 2)
        _ = try await helper.expect("paired")
        let enrolled = Self.before + phone.expectedLines.map { $0 + "\n" }.joined()

        // While the helper still runs (its socket is gone with the round, the pairing held on
        // "Device paired"): the line went on the first connection, so sshd refuses the seed.
        let whileAlive = Task { try await Phone().client(try PairingCode.decode(text)).run() }
        let refused = await failure(whileAlive)
        #expect(refused == .refused(address: "127.0.0.1"))
        #expect(refused?.message(name: "studio").contains("If this code was already used or has run out, press n") == true)
        #expect(helper.pendingEvents == 0, "the helper saw nothing of it")
        #expect(try file() == enrolled, "nothing more was added")

        helper.send(#"{"cmd":"done"}"#)
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 0, "kept: exit 0")

        // And after it exited.
        let afterExit = Task { try await Phone().client(try PairingCode.decode(text)).run() }
        #expect(await failure(afterExit) == .refused(address: "127.0.0.1"))
        #expect(try file() == enrolled, "nothing more was added")
        try expectNothingLeft()
    }

    /// 2. An expired code: sshd itself refuses the seed after `expiry-time`, with the helper's
    /// cleanup off (nothing serving, the line still there); and the phone refuses a code whose
    /// `exp` is past by more than the skew without connecting at all.
    @Test func anExpiredCodeIsRefusedBySSHDAndByThePhone() async throws {
        try reset()
        var o = options(from: ["127.0.0.1", "::1"])
        o.lifetime = 3
        let pairing = try Pairing.start(o)
        defer { pairing.cleanup() }
        let code = { try pairing.code(name: "studio", addresses: ["127.0.0.1"], port: port) }

        // Valid before its expiry-time: a PROBE (the code isn't shown) reaches the helper.
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text(nil)])) }
        let probe = try await SSHTransport.connect(to: address(), keys: [NIOSSHPrivateKey(ed25519Key: try code().bootstrapKey())])
        try await probe.send(Data("PROBE".utf8))
        let ready = try await Deadline.run(.seconds(10)) { () async throws -> PairingReply? in
            for try await line in probe.lines { if let reply = try PairingReply.parse(line: String(decoding: line, as: UTF8.self)) { return reply } }
            return nil
        }
        #expect(ready == .ready)
        await probe.close()
        serving.cancel()
        _ = await serving.value

        try await Task.sleep(for: .seconds(5))
        #expect(try file().contains(pairing.line), "the cleanup is off: only sshd stands in the way")
        // The phone's clock past exp but within the skew, so it does try: sshd refuses, and the
        // phone says the code expired (not --no-from).
        let expires = try code().expires
        let lateCode = try code()
        let lateConnector = CountingConnector()
        let late = Task { try await Phone().client(lateCode, connector: lateConnector, now: { expires + 1 }).run() }
        #expect(await failure(late) == .expired)
        #expect(lateConnector.count == 1, "it connected, and sshd refused the seed")

        // Past the skew: the phone refuses before connecting.
        let connector = CountingConnector()
        let staleCode = try code()
        let stale = Task { try await Phone().client(staleCode, connector: connector, now: { expires + PairingCode.allowedSkew + 1 }).run() }
        #expect(await failure(stale) == .expired)
        #expect(connector.count == 0, "no connection")
    }

    /// 3. Three wrong codes typed: `ERR declined` on the phone, `error declined` from the helper,
    /// nothing enrolled.
    @Test func threeWrongCodesDecline() async throws {
        try reset()
        let (helper, text, _) = try await helperWithCode()
        defer { helper.stop() }
        let progress = Progress()
        let client = try Phone().client(try PairingCode.decode(text))
        let running = Task { try await client.run(progress: progress.callback) }
        let sas = try await progress.sas()
        let wrong = PairingSAS.display((sas + 1) % 1_000_000)
        for attempt in 1...3 {
            let offer = try await helper.expect("offer")
            #expect(offer["attempt"] as? Int == attempt)
            helper.send(#"{"cmd":"confirm","code":"\#(wrong)"}"#)
        }
        #expect(await failure(running) == .machine(.declined))
        let ended = try await helper.expect("error")
        #expect(ended["reason"] as? String == "declined")
        #expect(ended["canRetry"] as? Bool == true)
        helper.send(#"{"cmd":"done"}"#)
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 1)
        #expect(try file() == Self.before, "nothing enrolled")
        try expectNothingLeft()
    }

    /// 4. A code whose `hk` is another key: `hostKeyMismatch` before userauth; the helper sees no
    /// connection (no `offer`, and its line is still there: it goes on the first connection).
    @Test func aWrongHostKeyStopsBeforeLogin() async throws {
        try reset()
        let (helper, text, _) = try await helperWithCode()
        defer { helper.stop() }
        let real = try PairingCode.decode(text)
        let other = TestKeys.hostKey()
        let forged = try PairingCode(name: real.name, addresses: real.addresses, port: real.port, user: real.user,
                                     hostKey: other, id: real.id, seed: try PairingCode.decode(text).seed, expires: real.expires)
        let attempt = Task { try await Phone().client(forged).run() }
        let failure = await failure(attempt)
        guard case .hostKeyMismatch(let address, let expected, _)? = failure else {
            Issue.record("expected hostKeyMismatch, got \(String(describing: failure))")
            return
        }
        #expect(address == "127.0.0.1" && expected.contains(String(other.split(separator: " ")[1])))
        try await Task.sleep(for: .seconds(1))
        #expect(helper.pendingEvents == 0, "the helper saw nothing")
        #expect(try bootstrapLines().count == 1, "no login reached the forced command")

        helper.send(#"{"cmd":"cancel"}"#)
        let ended = try await helper.expect("error")
        #expect(ended["reason"] as? String == "cancelled")
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 1)
        #expect(try file() == Self.before)
        try expectNothingLeft()
    }

    /// 5. A downgraded key type: a code edited to another `kt` doesn't decode on the phone; and an
    /// offer of a plain Ed25519, P-256 or RSA key, which the client won't even build, is refused
    /// by the machine (`ERR invalid_key`) when something else sends it. Nothing is enrolled.
    @Test func otherKeyTypesAreRefused() async throws {
        try reset()
        let (helper, text, _) = try await helperWithCode()
        defer { helper.stop() }

        // The code: kt edited, re-encoded canonically.
        let payload = try #require(Base64URL.decode(String(text.dropFirst((PairingCode.prefix + "1:").count))))
        for kt in ["ecdsa-sha2-nistp256", "ssh-rsa", "ssh-mldsa44-ed25519@openssh.com"] {
            let edited = String(decoding: payload, as: UTF8.self).replacingOccurrences(of: #""kt":"ssh-ed25519""#, with: #""kt":"\#(kt)""#)
            let downgraded = PairingCode.prefix + "1:" + Base64URL.encode(Data(edited.utf8))
            #expect(throws: PairingCode.Failure.invalid(.kt)) { try PairingCode.decode(downgraded) }
        }

        let others: [(String, String)] = [
            ("ed25519", String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)),
            ("P-256", String(openSSHPublicKey: NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()).publicKey)),
            ("RSA", Self.rsaLine()),
        ]
        var current = text
        for (index, (label, line)) in others.enumerated() {
            // The phone's client won't build such an offer.
            let code = try PairingCode.decode(current)
            #expect(throws: PairingFailure.keyNotReady, "\(label)") {
                _ = try PairingClient(code: code, publicLines: line, phoneName: Self.phoneName, deviceName: Self.phoneName)
            }
            // Something else sends it with the seed: the machine refuses it.
            let raw = try PairingCode.decode(current)
            let transport = try await SSHTransport.connect(to: address(raw.hostKey, command: "exec $SHELL -lc 'exec hc connect'"),
                                                           keys: [NIOSSHPrivateKey(ed25519Key: try raw.bootstrapKey())])
            try await transport.write(Data((PairingOffer.header + "\nname \(Self.phoneName)\nkey \(line) kelpie-test\nend\n").utf8))
            let user = raw.user
            let replies = try await Deadline.run(.seconds(20)) { () async throws -> [PairingReply] in
                var reader = PairingReplyReader(user: user)
                var replies: [PairingReply] = []
                for try await chunk in transport.chunks {
                    replies += try reader.feed(chunk)
                    if reader.isFinished { break }
                }
                return replies
            }
            await transport.close()
            #expect(replies == [.err(.invalidKey)], "\(label)")
            let ended = try await helper.expect("error")
            // `accept` refuses the offer itself and never forwards it; it tells the helper it
            // refused one, so the reason is `invalid_offer` (JSON.md), not `phone_left`.
            #expect(ended["reason"] as? String == "invalid_offer", "\(label)")
            #expect(ended["canRetry"] as? Bool == true, "\(label)")
            #expect(try file() == Self.before, "\(label): nothing enrolled")
            try expectNothingLeft("\(label)")
            if index < others.count - 1 {
                helper.send(#"{"cmd":"fresh"}"#)
                current = try #require(try await helper.expect("code")["code"] as? String)
            }
        }
        helper.send(#"{"cmd":"done"}"#)
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 1)
    }

    /// 6. A `from=` that excludes where the phone connects from (a documentation subnet): sshd
    /// refuses the bootstrap login, and the phone names `--no-from`, not a generic failure.
    @Test func aFromMismatchIsRefusedAndNamed() async throws {
        try reset()
        let pairing = try Pairing.start(options(from: ["192.0.2.0/24", "2001:db8::/32"]))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        defer { serving.cancel() }
        let code = try pairing.code(name: "studio", addresses: ["127.0.0.1"], port: port)
        let attempt = Task { try await Phone().client(code).run() }
        let failure = await failure(attempt)
        #expect(failure == .refused(address: "127.0.0.1"))
        #expect(failure?.message(name: "studio").contains("run kelpie-pair --no-from") == true)
        #expect(try file().contains(pairing.line), "no login reached the helper")
        #expect(!pairing.isUsed)
    }

    /// 7. A raced pairing (a photographed code): the attacker logs in first and offers its own
    /// keys; the real phone is then refused (the line is gone) and told someone else may have
    /// used the code; the person declines on the machine, and the attacker's keys are not added.
    @Test func aRacedPairingEnrollsNothingWhenDeclined() async throws {
        try reset()
        let (helper, text, _) = try await helperWithCode()
        defer { helper.stop() }
        let attacker = Phone()
        let attackerProgress = Progress()
        let attackerClient = try attacker.client(try PairingCode.decode(text))
        let attacking = Task { try await attackerClient.run(progress: attackerProgress.callback) }
        _ = try await attackerProgress.sas()
        let offer = try await helper.expect("offer")
        #expect(offer["phone"] as? String == Self.phoneName, "the attacker can claim any name")

        let owner = Task { try await Phone().client(try PairingCode.decode(text)).run() }
        let refused = await failure(owner)
        #expect(refused == .refused(address: "127.0.0.1"), "the line went with the attacker's login")
        #expect(refused?.message(name: "studio").contains("someone else used this one first: decline there") == true)

        // The owner's phone shows no code, so there is nothing right to type: decline.
        helper.send(#"{"cmd":"confirm","code":""}"#)
        #expect(await failure(attacking) == .machine(.declined))
        let ended = try await helper.expect("error")
        #expect(ended["reason"] as? String == "declined")
        helper.send(#"{"cmd":"done"}"#)
        _ = try await helper.expect("finished")
        #expect(await helper.exitStatus() == 1)
        #expect(try file() == Self.before, "the attacker's keys are not there")
        await #expect(throws: SSHError.notAuthorized) { _ = try await firstLine(loggingInWith: attacker.p384) }
        try expectNothingLeft()
    }

    /// An `ssh-rsa` public line (a well-formed blob; the key itself is never used).
    static func rsaLine() -> String {
        func string(_ data: Data) -> Data {
            var length = UInt32(data.count).bigEndian
            return Data(bytes: &length, count: 4) + data
        }
        let modulus = Data([0x00, 0xC5] + (0..<255).map { _ in UInt8.random(in: 0...255) })
        let blob = string(Data("ssh-rsa".utf8)) + string(Data([0x01, 0x00, 0x01])) + string(modulus)
        return "ssh-rsa " + blob.base64EncodedString()
    }
}

/// `SSHPairingConnector`, counting the connections it makes.
final class CountingConnector: PairingConnector, @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    var count: Int { lock.withLock { made } }

    func connect(to address: MachineAddress, key: NIOSSHPrivateKey, timeouts: PairingClient.Timeouts) async throws -> any ByteTransport {
        lock.withLock { made += 1 }
        return try await SSHPairingConnector().connect(to: address, key: key, timeouts: timeouts)
    }
}

/// The built `kelpie-pair --json`, as a child process: commands on its stdin, events from its
/// stdout, one JSON object per line.
final class HelperProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []
    private var closed = false

    init(binary: String, arguments: [String], environment: [String: String]) throws {
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.received(data)
        }
        try process.run()
    }

    deinit { stop() }

    private func received(_ data: Data) {
        lock.withLock {
            guard !data.isEmpty else { closed = true; return }
            buffer.append(data)
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
        }
    }

    var pendingEvents: Int { lock.withLock { lines.count } }

    func send(_ line: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The next event, whatever it is; nil at end of output or after `timeout`.
    func next(timeout: TimeInterval = 30) async throws -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let popped: String?? = lock.withLock {
                if !lines.isEmpty { return .some(lines.removeFirst()) }
                return closed ? .some(nil) : nil
            }
            switch popped {
            case .some(let line?):
                return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], "\(line)")
            case .some(nil):
                return nil
            case nil:
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        return nil
    }

    /// The next event, which must be `name` (the order is part of the contract). Records and
    /// throws otherwise; the message names the event (and an error's message), never a code.
    @discardableResult
    func expect(_ name: String, timeout: TimeInterval = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [String: Any] {
        guard let event = try await next(timeout: timeout) else {
            Issue.record("expected \(name), got nothing", sourceLocation: sourceLocation)
            throw PairRefusal("no \(name) event")
        }
        let got = event["event"] as? String ?? "?"
        guard got == name else {
            Issue.record("expected \(name), got \(got) \(event["reason"] ?? "") \(event["message"] ?? "")", sourceLocation: sourceLocation)
            throw PairRefusal("expected \(name), got \(got)")
        }
        return event
    }

    func exitStatus(timeout: TimeInterval = 15) async -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return process.isRunning ? nil : process.terminationStatus
    }

    /// SIGTERM if it is still running (its signal path removes the line and the socket), then
    /// SIGKILL after 5 s. Never `waitUntilExit`: it waits on the run loop for a termination
    /// notification, and on a cooperative thread after the exit was already seen it can wait
    /// forever (it hung this suite). Polling `isRunning` is bounded.
    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        let killDeadline = Date().addingTimeInterval(2)
        while process.isRunning, Date() < killDeadline { usleep(20_000) }
        if process.isRunning { Issue.record("kelpie-pair (pid \(process.processIdentifier)) didn't exit after SIGKILL") }
    }
}
