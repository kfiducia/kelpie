import CryptoKit
import Foundation
import HerdrKit
import NIOSSH
import Testing
@testable import KelpiePairCore

/// Against a real, throwaway sshd: run `scripts/test-pairing-sshd.sh`, which sets
///  - HERDR_PAIR_SSH_DIR: the temporary home (sshd's AuthorizedKeysFile is its file, and sessions
///    get it as KELPIE_PAIR_HOME),
///  - HERDR_PAIR_SSH_PORT, HERDR_PAIR_SSH_HOSTKEY (the sshd's host key, to pin),
///  - KELPIE_PAIR_BIN: the built kelpie-pair, for the forced command.
/// The phone's side is HerdrKit's own `SSHTransport`, the code the phone runs.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDR_PAIR_SSH_DIR"] != nil))
struct PairingSSHDTests {
    let env = ProcessInfo.processInfo.environment
    var home: PairPaths { PairPaths(home: env["HERDR_PAIR_SSH_DIR"]!) }
    var port: Int { Int(env["HERDR_PAIR_SSH_PORT"]!)! }
    var hostKey: String {
        let text = try! String(contentsOfFile: env["HERDR_PAIR_SSH_HOSTKEY"]!, encoding: .utf8)
        return text.split(separator: " ").prefix(2).joined(separator: " ")
    }

    func options(from: [String]?) -> Pairing.Options {
        Pairing.Options(paths: home, helperPath: env["KELPIE_PAIR_BIN"]!, user: NSUserName(), hostKey: hostKey, from: from)
    }

    func address(command: String = "exec $SHELL -lc 'exec hc connect'", hostKey: String? = nil) -> MachineAddress {
        MachineAddress(host: "127.0.0.1", port: port, user: NSUserName(), command: command, hostKey: hostKey ?? self.hostKey)
    }

    func seedKey(_ pairing: Pairing) throws -> NIOSSHPrivateKey {
        NIOSSHPrivateKey(ed25519Key: try pairing.bootstrap.privateKey())
    }

    /// The real `from=` for a code that advertises the tailnet and this machine's LAN addresses.
    var realFrom: [String] {
        let interfaces = NetInterface.current()
        return FromList.build(advertised: AddressList.collect(magicDNSName: "studio.example.ts.net", interfaces: interfaces),
                              interfaces: interfaces)
    }

    func empty() throws {
        try "".write(toFile: home.authorizedKeys, atomically: false, encoding: .utf8)
    }

    /// The first `KELPIE-PAIR` line, and the lines before it.
    func firstReply(_ transport: SSHTransport, timeout: Duration = .seconds(10)) async throws -> (PairingReply?, [String]) {
        try await withThrowingTaskGroup(of: (PairingReply?, [String]).self) { group in
            group.addTask {
                var stray: [String] = []
                for try await line in transport.lines {
                    let text = String(decoding: line, as: UTF8.self)
                    if let reply = try PairingReply.parse(line: text) { return (reply, stray) }
                    stray.append(text)
                }
                return (nil, stray)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return (nil, ["(timed out)"])
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    // MARK: What sshd enforces on the bootstrap line

    /// The line as the helper writes it, with CIDR `from=` and `expiry-time` in UTC, is accepted,
    /// and whatever command the client asks for, sshd runs only `accept`.
    @Test func theBootstrapKeyReachesOnlyAccept() async throws {
        try empty()
        let pairing = try Pairing.start(options(from: realFrom))
        defer { pairing.cleanup() }
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text(nil)])) }
        defer { serving.cancel() }

        let transport = try await SSHTransport.connect(to: address(command: "echo NOT-ACCEPT"), keys: [seedKey(pairing)])
        try await transport.send(Data("PROBE".utf8))
        let (reply, stray) = try await firstReply(transport)
        await transport.close()
        #expect(reply == .ready, "the forced command answered: \(stray)")
        #expect(!stray.contains { $0.contains("NOT-ACCEPT") })
        #expect(try String(contentsOfFile: home.authorizedKeys, encoding: .utf8).contains(pairing.line),
                "the self-test's PROBE leaves the line")
    }

    @Test func aCIDROnlyFromIsHonoured() async throws {
        try empty()
        let pairing = try Pairing.start(options(from: ["127.0.0.0/8", "::1/128"]))
        defer { pairing.cleanup() }
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text(nil)])) }
        defer { serving.cancel() }
        let transport = try await SSHTransport.connect(to: address(), keys: [seedKey(pairing)])
        try await transport.send(Data("PROBE".utf8))
        #expect(try await firstReply(transport).0 == .ready)
        await transport.close()
    }

    @Test func aFromThatDoesNotMatchIsRefusedBySSHD() async throws {
        try empty()
        let pairing = try Pairing.start(options(from: ["192.0.2.0/24", "2001:db8::/32"]))
        defer { pairing.cleanup() }
        await #expect(throws: SSHError.notAuthorized) {
            _ = try await SSHTransport.connect(to: address(), keys: [seedKey(pairing)])
        }
    }

    /// With the helper's own cleanup off, sshd itself refuses the key once `expiry-time` passes.
    @Test func sshdRefusesTheKeyAfterItsExpiryTime() async throws {
        try empty()
        var o = options(from: ["127.0.0.1", "::1"])
        o.lifetime = 3
        let pairing = try Pairing.start(o)
        defer { pairing.cleanup() }
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text(nil)])) }
        let transport = try await SSHTransport.connect(to: address(), keys: [seedKey(pairing)])
        try await transport.send(Data("PROBE".utf8))
        #expect(try await firstReply(transport).0 == .ready, "valid before its expiry-time")
        await transport.close()
        // Stop serving so nothing removes the line: only sshd stands in the way now.
        serving.cancel()
        _ = await serving.value
        try await Task.sleep(for: .seconds(5))
        #expect(try String(contentsOfFile: home.authorizedKeys, encoding: .utf8).contains(pairing.line))
        await #expect(throws: SSHError.notAuthorized) {
            _ = try await SSHTransport.connect(to: address(), keys: [seedKey(pairing)])
        }
    }

    @Test func aWrongPinnedHostKeyIsRefusedBeforeLogin() async throws {
        try empty()
        let pairing = try Pairing.start(options(from: ["127.0.0.1", "::1"]))
        defer { pairing.cleanup() }
        let fake = BootstrapLine.ed25519PublicKey(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        await #expect(throws: SSHError.self) {
            _ = try await SSHTransport.connect(to: address(hostKey: fake), keys: [seedKey(pairing)])
        }
    }

    // MARK: A whole pairing

    /// The phone connects with the seed, offers its keys, the person types the code, the keys
    /// are enrolled; the enrolled key then reaches `hc connect`, and the seed is dead.
    @Test func aFullPairing() async throws {
        try empty()
        let pairing = try Pairing.start(options(from: realFrom))
        defer { pairing.cleanup() }
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let code = try pairing.code(name: "studio", addresses: ["127.0.0.1"], port: port)

        let login = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        let offer = try PairingOffer.build(
            name: "Phone of A. Person",
            publicLines: [try TestKeys.hybridLine(), String(openSSHPublicKey: login.publicKey)].joined(separator: "\n"),
            comment: PairingComment.fold(deviceName: "Phone of A. Person"))

        let transport = try await SSHTransport.connect(to: address(), keys: [NIOSSHPrivateKey(ed25519Key: try code.bootstrapKey())])
        try await transport.write(Data(offer.text.utf8))
        var reader = PairingReplyReader(user: code.user)
        var outcome: PairingReply?
        for try await chunk in transport.chunks {
            for reply in try reader.feed(chunk) {
                if case .held(let nonce) = reply { confirmer.phoneShows(PairingSAS.code(code, offer: offer, nonce: nonce)) }
                if reader.isFinished { outcome = reply }
            }
            if reader.isFinished { break }
        }
        await transport.close()
        #expect(outcome == .ok(user: NSUserName(), added: 2, core: nil))
        let result = await serving.value
        #expect(result == .enrolled(name: "Phone of A. Person", offered: offer.enrolledLines, added: offer.enrolledLines))
        let file = try String(contentsOfFile: home.authorizedKeys, encoding: .utf8)
        #expect(!file.contains(pairing.line))
        #expect(file == offer.enrolledLines.map { $0 + "\n" }.joined())

        // The enrolled P-384 key reaches the forced command, hc connect (a stub here).
        let session = try await SSHTransport.connect(to: address(command: "echo NOT-HC"), keys: [login])
        var first: String?
        for try await line in session.lines {
            first = String(decoding: line, as: UTF8.self)
            break
        }
        await session.close()
        #expect(first == "KELPIE-STUB-HC connect")

        // The seed is dead: the line went on the first connection.
        await #expect(throws: SSHError.notAuthorized) {
            _ = try await SSHTransport.connect(to: address(), keys: [NIOSSHPrivateKey(ed25519Key: try code.bootstrapKey())])
        }
    }

    // MARK: The whole helper, --json, with the real self-test

    /// The session as the desktop app drives it: the real self-test (probe and bootstrap login
    /// through HerdrKit's transport), the code as a `code` event, the phone's login and offer,
    /// the code typed back as a `confirm` command, `paired`, then a login with the enrolled
    /// P-384 key reaching the forced command. No throwaway line is left behind.
    @Test func aFullPairingThroughTheJSONFront() async throws {
        try empty()
        var commands: [Int32] = [0, 0], events: [Int32] = [0, 0]
        pipe(&commands)
        pipe(&events)
        defer { close(events[0]); close(commands[1]) }
        let reader = LineReader(events[0])
        func send(_ line: String) { _ = (line + "\n").withCString { Darwin.write(commands[1], $0, strlen($0)) } }
        func event(_ name: String) throws -> [String: Any] {
            while let line = reader.line(timeout: 30) {
                let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                if object["event"] as? String == name { return object }
                if object["event"] as? String == "error" || object["event"] as? String == "finished" {
                    Issue.record("expected \(name), got \(line)")
                    throw PairRefusal(line)
                }
            }
            throw PairRefusal("no \(name) event")
        }

        let settings = PairSession.Settings(pairing: options(from: realFrom), name: "studio", addresses: ["127.0.0.1"], port: port)
        let front = JSONFront(input: commands[0], output: events[1])
        let session = PairSession(settings: settings, front: front, selfTest: SelfTest(port: port))
        let running = Task { await session.run() }

        let tested = try event("selftest")
        #expect(tested["kt"] as? String == "ssh-ed25519")
        #expect(["ML-DSA-44+Ed25519", "P-384"].contains(tested["login"] as? String ?? ""))
        let shown = try event("code")
        let code = try PairingCode.decode(try #require(shown["code"] as? String))
        #expect(shown["exp"] as? Int == code.expires)
        let afterSelfTest = try String(contentsOfFile: home.authorizedKeys, encoding: .utf8)
        #expect(afterSelfTest.split(separator: "\n").count == 1, "only the code's own line; the probe's are gone")

        let login = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        let offer = try PairingOffer.build(
            name: "Phone of A. Person",
            publicLines: [try TestKeys.hybridLine(), String(openSSHPublicKey: login.publicKey)].joined(separator: "\n"),
            comment: PairingComment.fold(deviceName: "Phone of A. Person"))
        let transport = try await SSHTransport.connect(to: address(), keys: [NIOSSHPrivateKey(ed25519Key: try code.bootstrapKey())])
        try await transport.write(Data(offer.text.utf8))
        var replies = PairingReplyReader(user: code.user)
        var outcome: PairingReply?
        for try await chunk in transport.chunks {
            for reply in try replies.feed(chunk) {
                if case .held(let nonce) = reply {
                    let asked = try event("offer")
                    #expect(asked["phone"] as? String == "Phone of A. Person")
                    #expect(asked["keys"] as? [String] == ["ML-DSA-44+Ed25519", "P-384"])
                    send(#"{"cmd":"confirm","code":"\#(PairingSAS.display(PairingSAS.code(code, offer: offer, nonce: nonce)))"}"#)
                }
                if replies.isFinished { outcome = reply }
            }
            if replies.isFinished { break }
        }
        await transport.close()
        #expect(outcome == .ok(user: NSUserName(), added: 2, core: nil))
        let paired = try event("paired")
        #expect(paired["fingerprints"] as? [String] == offer.enrolledLines.compactMap(KeyFingerprint.sha256(line:)))
        send(#"{"cmd":"done"}"#)
        _ = try event("finished")
        #expect(await running.value == 0)
        #expect(try String(contentsOfFile: home.authorizedKeys, encoding: .utf8) == offer.enrolledLines.map { $0 + "\n" }.joined())

        let session2 = try await SSHTransport.connect(to: address(command: "echo NOT-HC"), keys: [login])
        var first: String?
        for try await line in session2.lines {
            first = String(decoding: line, as: UTF8.self)
            break
        }
        await session2.close()
        #expect(first == "KELPIE-STUB-HC connect")
    }

    /// The self-test fails plainly, and leaves nothing behind, when the host key it would pin
    /// isn't the one sshd presents.
    @Test func theSelfTestCatchesAWrongHostKey() async throws {
        try empty()
        var o = options(from: realFrom)
        o.hostKey = BootstrapLine.ed25519PublicKey(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let pairing = try Pairing.start(o)
        defer { pairing.cleanup() }
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text(nil)])) }
        defer { serving.cancel() }
        do {
            _ = try await SelfTest(port: port).run(pairing)
            Issue.record("expected the self-test to fail")
        } catch {
            #expect("\(error)".contains("different ssh-ed25519 host key"))
        }
        #expect(try String(contentsOfFile: home.authorizedKeys, encoding: .utf8) == pairing.line + "\n",
                "the throwaway line is gone again")
    }
}

/// Lines from a pipe, with a time limit.
final class LineReader: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()
    init(_ fd: Int32) { self.fd = fd }

    func line(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            let left = deadline.timeIntervalSinceNow
            guard left > 0, Posix.waitReadable(fd, milliseconds: Int32(left * 1000)),
                  let chunk = Posix.read(fd), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
    }
}
