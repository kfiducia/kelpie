import Darwin
import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

/// The helper's socket and `accept`, end to end in one process: `accept` runs on a thread with
/// pipes for the session's stdin and stdout, as sshd would run it for the phone.
@Suite struct PairingServerTests {
    func offerText(_ lines: [String], name: String = "Phone of A. Person") -> String {
        "KELPIE-PAIR-OFFER 1\nname \(name)\n" + lines.map { "key \($0)\n" }.joined() + "end\n"
    }

    /// Reads `HELD`, and has `confirmer` type what the phone would show for it.
    func phoneShowsCode(_ run: AcceptRun, pairing: Pairing, offer: PairingOffer, to confirmer: ScriptedConfirmer) throws -> Data {
        let held = try #require(run.line())
        guard case .held(let nonce)? = try PairingReply.parse(line: held) else {
            Issue.record("expected HELD, got \(held)")
            return Data()
        }
        let blob = Data(base64Encoded: String(pairing.options.hostKey.split(separator: " ")[1]))!
        confirmer.phoneShows(PairingSAS.code(id: pairing.bootstrap.id, hostKeyBlob: blob, offerKeys: offer.offerKeys, nonce: nonce))
        return nonce
    }

    @Test func aConfirmedOfferIsEnrolled() async throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP someone@else\n")
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        #expect(home.lines().contains(pairing.line))
        #expect(Posix.lstat(pairing.socketPath).map(Posix.isSocket) == true)
        pairing.markShown()

        let lines = [try TestKeys.hybridLine(), TestKeys.p384Line()]
        let text = offerText(lines)
        let offer = try PairingOffer.parse(Data(text.utf8))
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }

        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(text)
        _ = try phoneShowsCode(run, pairing: pairing, offer: offer, to: confirmer)
        #expect(run.line() == "KELPIE-PAIR-OK user=\(Posix.login()!) added=2")
        #expect(run.exitStatus() == 0)

        let outcome = await serving.value
        #expect(outcome == .enrolled(name: "Phone of A. Person", offered: offer.enrolledLines, added: offer.enrolledLines))
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else"] + offer.enrolledLines,
                "the bootstrap line is gone and the phone's lines are in, byte for byte Discovery's")
        #expect(offer.enrolledLines == Discovery.restrictedLines(lines.joined(separator: "\n")))
    }

    @Test func aKeyAlreadyThereCountsAsNotAdded() async throws {
        let home = try TempHome()
        let line = TestKeys.p384Line()
        try home.write(Discovery.restrictedLine(line) + "\n")
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let text = offerText([line])
        let offer = try PairingOffer.parse(Data(text.utf8))
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(text)
        _ = try phoneShowsCode(run, pairing: pairing, offer: offer, to: confirmer)
        #expect(run.line() == "KELPIE-PAIR-OK user=\(Posix.login()!) added=0")
        #expect(await serving.value == .enrolled(name: "Phone of A. Person", offered: offer.enrolledLines, added: []))
        #expect(home.lines() == [Discovery.restrictedLine(line)])
    }

    @Test func theBootstrapLineGoesOnTheFirstConnectionBeforeAnyOffer() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        // Nothing sent on stdin yet.
        #expect(eventually { !home.lines().contains(pairing.line) })
        #expect(pairing.isLineRemoved)
        run.hangUp()
        #expect(await serving.value == .phoneLeft)
    }

    @Test func aProbeBeforeTheCodeIsShownUsesNothing() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.phone])) }
        for _ in 1...2 {
            let run = AcceptRun(id: pairing.bootstrap.id, home: home)
            run.send("PROBE\n")
            #expect(run.line() == "KELPIE-PAIR-READY")
            #expect(run.exitStatus() == 0)
        }
        #expect(home.lines().contains(pairing.line), "the self-test leaves the line")

        // Once the code is on screen a PROBE is refused, and it used the code up.
        pairing.markShown()
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send("PROBE\n")
        #expect(run.line() == "KELPIE-PAIR-ERR used")
        #expect(await serving.value == .probeAfterShown)
        #expect(!home.lines().contains(pairing.line))
    }

    @Test func twoConcurrentAcceptsOnlyOneReachesTheHelper() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let text = offerText([TestKeys.p384Line()])
        let confirmer = ScriptedConfirmer([.text(nil)])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let a = AcceptRun(id: pairing.bootstrap.id, home: home)
        let b = AcceptRun(id: pairing.bootstrap.id, home: home)
        a.send(text)
        b.send(text)
        let first = [a.line(), b.line()].compactMap { $0 }
        #expect(first.filter { $0.hasPrefix("KELPIE-PAIR-HELD ") }.count == 1)
        #expect(first.filter { $0 == "KELPIE-PAIR-ERR used" }.count == 1)
        #expect(await serving.value == .declined)
        #expect(confirmer.asked == [1], "the person was asked about one offer")
    }

    @Test func aConnectionAfterThePairingEndedIsUnknown() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.text("")])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(offerText([TestKeys.p384Line()]))
        _ = run.line()
        #expect(run.line() == "KELPIE-PAIR-ERR declined")
        #expect(await serving.value == .declined)
        pairing.cleanup()
        #expect(Posix.lstat(pairing.socketPath) == nil)
        let late = AcceptRun(id: pairing.bootstrap.id, home: home)
        #expect(late.line() == "KELPIE-PAIR-ERR unknown_pairing")
        #expect(late.exitStatus() == 1)
    }

    @Test func aSocketPeerWithAnotherUIDIsRefused() async throws {
        let home = try TempHome()
        var options = Pairing.Options.test(home)
        options.peerUID = getuid() + 1
        let pairing = try Pairing.start(options)
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.phone])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(offerText([TestKeys.p384Line()]))
        #expect(run.line() == nil, "closed without a word")
        #expect(home.lines().contains(pairing.line), "and it used nothing up")
        serving.cancel()
        #expect(await serving.value == .cancelled)
    }

    @Test func threeWrongCodesDecline() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.text("000 000"), .text("12345"), .text("abc def"), .phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        let text = offerText([TestKeys.p384Line()])
        run.send(text)
        _ = try phoneShowsCode(run, pairing: pairing, offer: try PairingOffer.parse(Data(text.utf8)), to: confirmer)
        #expect(run.line() == "KELPIE-PAIR-ERR declined")
        #expect(await serving.value == .declined)
        #expect(confirmer.asked == [1, 2, 3])
        #expect(home.lines().isEmpty)
    }

    @Test func aWrongCodeThenTheRightOneEnrolls() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.text("999 999"), .phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        let text = offerText([TestKeys.p384Line()])
        run.send(text)
        _ = try phoneShowsCode(run, pairing: pairing, offer: try PairingOffer.parse(Data(text.utf8)), to: confirmer)
        #expect(run.line()?.hasPrefix("KELPIE-PAIR-OK ") == true)
        if case .enrolled = await serving.value {} else { Issue.record("not enrolled") }
    }

    @Test func confirmationTimesOut() async throws {
        let home = try TempHome()
        var options = Pairing.Options.test(home)
        options.confirmWindow = 0.5
        let pairing = try Pairing.start(options)
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(offerText([TestKeys.p384Line()]))
        #expect(run.line()?.hasPrefix("KELPIE-PAIR-HELD ") == true)
        #expect(run.line() == "KELPIE-PAIR-ERR timeout")
        #expect(await serving.value == .timedOut)
    }

    @Test func thePhoneLeavingEndsTheConfirmation() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(offerText([TestKeys.p384Line()]))
        #expect(run.line()?.hasPrefix("KELPIE-PAIR-HELD ") == true)
        run.hangUp()
        #expect(await serving.value == .phoneLeft)
        #expect(home.lines().isEmpty)
    }

    @Test func anUnusedCodeExpires() async throws {
        let home = try TempHome()
        let clock = TestClock()
        let pairing = try Pairing.start(.test(home, clock: clock))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.phone])) }
        clock.advance(121)
        #expect(await serving.value == .expired)
        #expect(!home.lines().contains(pairing.line), "removed when it expired")
    }

    @Test func aConnectionAfterExpiryIsRefusedUnderTheLock() async throws {
        let home = try TempHome()
        let clock = TestClock()
        let pairing = try Pairing.start(.test(home, clock: clock))
        defer { pairing.cleanup() }
        pairing.markShown()
        // The connection arrives in the same instant the code expires: the lock decides.
        clock.advance(121)
        #expect(pairing.consume() == .expired)
        #expect(pairing.consume() == .used)
        #expect(!home.lines().contains(pairing.line))
    }

    @Test func expiryDoesNotCutOffAConfirmationInProgress() async throws {
        let home = try TempHome()
        let clock = TestClock()
        let pairing = try Pairing.start(.test(home, clock: clock))
        defer { pairing.cleanup() }
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        let text = offerText([TestKeys.p384Line()])
        run.send(text)
        let held = try #require(run.line())
        // The 120 s pass while the person reaches for the keyboard.
        clock.advance(500)
        try await Task.sleep(for: .milliseconds(400))
        guard case .held(let nonce)? = try PairingReply.parse(line: held) else { Issue.record("no HELD"); return }
        let blob = Data(base64Encoded: String(pairing.options.hostKey.split(separator: " ")[1]))!
        confirmer.phoneShows(PairingSAS.code(id: pairing.bootstrap.id, hostKeyBlob: blob,
                                             offerKeys: try PairingOffer.parse(Data(text.utf8)).offerKeys, nonce: nonce))
        #expect(run.line()?.hasPrefix("KELPIE-PAIR-OK ") == true)
        if case .enrolled = await serving.value {} else { Issue.record("not enrolled") }
    }

    @Test func anInvalidOfferIsRefusedByAcceptAndNeverReachesThePerson() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        // P-256 isn't one of the phone's types.
        run.send("KELPIE-PAIR-OFFER 1\nkey ecdsa-sha2-nistp256 AAAA kelpie-x\nend\n")
        #expect(run.line() == "KELPIE-PAIR-ERR invalid_key")
        #expect(run.exitStatus() == 1)
        let outcome = await serving.value
        #expect(outcome == .phoneLeft || outcome == .invalidOffer)
        #expect(confirmer.asked.isEmpty)
        #expect(!home.lines().contains(pairing.line), "the connection still used the code")
    }

    @Test func acceptRefusesABadIDOrAMissingSocket() throws {
        let home = try TempHome()
        for args in [["--id", "short"], ["--id"], [], ["--id", "Qk3xAAAAAAAAAAAAAAAA/A"], ["--id", "Qk3xAAAAAAAAAAAAAAAAAA", "x"]] {
            let run = AcceptRun(id: "", home: home, arguments: args)
            #expect(run.line() == "KELPIE-PAIR-ERR unknown_pairing", "\(args)")
        }
        let run = AcceptRun(id: "Qk3xAAAAAAAAAAAAAAAAAA", home: home)
        #expect(run.line() == "KELPIE-PAIR-ERR unknown_pairing")
        // A plain file where the socket would be.
        try UnixSocket.prepareDirectory(home.paths, uid: getuid())
        try "".write(toFile: home.paths.socket(id: "Qk3xAAAAAAAAAAAAAAAAAA"), atomically: false, encoding: .utf8)
        #expect(AcceptRun(id: "Qk3xAAAAAAAAAAAAAAAAAA", home: home).line() == "KELPIE-PAIR-ERR unknown_pairing")
    }

    @Test func acceptGivesUpOnASilentPhone() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.phone])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)   // readTimeout 3 s in tests
        run.send("KELPIE-PAIR-OFFER 1\n")
        #expect(run.line(timeout: 6) == "KELPIE-PAIR-ERR timeout")
        let outcome = await serving.value
        #expect(outcome == .phoneLeft || outcome == .invalidOffer)
    }

    @Test func acceptNeverOpensAuthorizedKeys() throws {
        // Structural: Accept.swift names no file but the socket. Its source must not mention the
        // key file or the file-editing types.
        let source = try String(contentsOfFile: #filePath.replacingOccurrences(
            of: "Tests/KelpiePairCoreTests/PairingServerTests.swift", with: "Sources/KelpiePairCore/Accept.swift"), encoding: .utf8)
        let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }.joined(separator: "\n")
        for word in ["authorized", "AuthorizedKeys", "KeyFileLock", "open(", "fopen", "FileManager", "contentsOfFile", "write(to"] {
            #expect(!code.contains(word), "\(word)")
        }
    }

    // MARK: Cleanup

    @Test func startSweepsExpiredLinesAndCleanupLeavesNothing() async throws {
        let home = try TempHome()
        let old = try Bootstrap.mint(now: Int(Date().timeIntervalSince1970) - 600)
        let stale = try old.line(helperPath: "/usr/local/bin/kelpie-pair", from: ["127.0.0.1"])
        try home.write("ssh-ed25519 KEEP someone@else\n" + stale + "\n")
        let pairing = try Pairing.start(.test(home))
        #expect(pairing.swept == [stale])
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else", pairing.line])
        pairing.cleanup()
        pairing.cleanup()
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else"])
        #expect(Posix.lstat(pairing.socketPath) == nil)
        let st = try #require(Posix.lstat(home.paths.socketDir))
        #expect(st.st_mode & 0o777 == 0o700)
    }

    @Test(.serialized, arguments: [SIGTERM, SIGINT, SIGHUP])
    func aSignalLeavesNoLineAndNoSocket(_ sig: Int32) async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        let exited = Flag()
        let received = TestClock(0)
        let signals = SignalCleanup(exit: { s in received.advance(Int(s)); exited.set() })
        defer { signals.uninstall() }
        signals.add { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        #expect(home.lines().contains(pairing.line))
        kill(getpid(), sig)
        #expect(eventually { exited.isSet })
        #expect(received.now == Int(sig))
        #expect(!home.lines().contains(pairing.line))
        #expect(Posix.lstat(pairing.socketPath) == nil)
        serving.cancel()
        _ = await serving.value
    }
}
