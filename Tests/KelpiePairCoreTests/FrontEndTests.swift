import Darwin
import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

/// Plays the screen: records what the session shows, and sends commands as the person would.
final class StubFront: PairFront, @unchecked Sendable {
    enum Call: Equatable {
        case selfTested(SelfTestReport)
        case code(id: String)
        case ask(attempt: Int)
        case busy
        case rejected(String)
        case paired(PairedScreen)
        case revoked([String], String?)
        case ended(EndReason, canRetry: Bool)
        case finished(String?)
    }

    private let lock = NSLock()
    private var log: [Call] = []
    private var sender: (@Sendable (FrontCommand) -> Void)?
    private(set) var screens: [CodeScreen] = []

    var calls: [Call] { lock.withLock { log } }
    var lastScreen: CodeScreen? { lock.withLock { screens.last } }
    func record(_ call: Call) { lock.withLock { log.append(call) } }

    func command(_ command: FrontCommand) { lock.withLock { sender }?(command) }
    func waitFor(_ timeout: TimeInterval = 10, _ match: @escaping (Call) -> Bool) -> Bool {
        eventually(timeout) { calls.contains(where: match) }
    }

    func start(_ send: @escaping @Sendable (FrontCommand) -> Void) { lock.withLock { sender = send } }
    func selfTested(_ report: SelfTestReport) { record(.selfTested(report)) }
    func showCode(_ screen: CodeScreen) {
        lock.withLock { screens.append(screen) }
        record(.code(id: screen.code.id))
    }
    func tick(secondsLeft: Int) {}
    func ask(_ offer: PairingOffer, attempt: Int, tries: Int) { record(.ask(attempt: attempt)) }
    func busy(_ message: String) { record(.busy) }
    func rejected(_ message: String) { record(.rejected(message)) }
    func paired(_ screen: PairedScreen) { record(.paired(screen)) }
    func revoked(fingerprints: [String], problem: String?) { record(.revoked(fingerprints, problem)) }
    func ended(_ reason: EndReason, message: String, canRetry: Bool) { record(.ended(reason, canRetry: canRetry)) }
    func finish(summary: String?) { record(.finished(summary)) }
}

/// A self-test that passes without an sshd.
struct PassingSelfTest: PairSelfTesting {
    var report = SelfTestReport(keyType: "ssh-ed25519", loginKeyType: MLDSA44Ed25519Key.algorithm)
    func run(_ pairing: Pairing) async throws -> SelfTestReport { report }
}

struct FailingSelfTest: PairSelfTesting {
    func run(_ pairing: Pairing) async throws -> SelfTestReport { throw PairRefusal("sshd isn't running") }
}

@Suite struct KeyProbeTests {
    @Test func theFirstVerifiedTypeWins() async throws {
        let chosen = try await KeyProbe.firstVerified(["a", "b", "c"]) { $0 == "a" ? .verified : .refused }
        #expect(chosen == "a")
    }

    @Test func aRefusedTypeFallsBackToTheNext() async throws {
        var tried: [String] = []
        let chosen = try await KeyProbe.firstVerified(KeyProbe.loginCandidates) { type in
            tried.append(type)
            return type == MLDSA44Ed25519Key.algorithm ? .refused : .verified
        }
        #expect(chosen == "ecdsa-sha2-nistp384")
        #expect(tried == KeyProbe.loginCandidates, "hybrid first, as the phone offers it")
    }

    @Test func everyTypeRefusedIsNil() async throws {
        #expect(try await KeyProbe.firstVerified(["a", "b"]) { _ in .refused } == nil)
    }

    @Test func aFailureStopsTheProbe() async throws {
        var tried: [String] = []
        await #expect(throws: PairRefusal("no sshd")) {
            _ = try await KeyProbe.firstVerified(["a", "b"]) { type in
                tried.append(type)
                return .failed("no sshd")
            }
        }
        #expect(tried == ["a"])
    }

    @Test func slice1ProbesOnlyEd25519ForTheBootstrapKey() {
        #expect(KeyProbe.bootstrapCandidates == ["ssh-ed25519"])
        #expect(KeyProbe.bootstrapCandidates.allSatisfy(PairingCode.keyTypes.contains))
    }

    @Test func throwawayKeysHaveTheTypeAsked() throws {
        for type in KeyProbe.bootstrapCandidates + KeyProbe.loginCandidates {
            let key = try KeyProbe.throwawayKey(type)
            #expect(String(openSSHPublicKey: key.publicKey).hasPrefix(type + " "))
        }
    }

    /// The self-test with sshd stubbed: a hybrid-refusing sshd makes the login fall back to
    /// P-384; the probe runs once, the bootstrap login on every code.
    @Test func theSelfTestReportsTheP384Fallback() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let log = Log()
        let test = SelfTest(port: 22)
        test.tryKey = { _, choice in
            log.add(choice)
            if case .throwaway(let type) = choice, type == MLDSA44Ed25519Key.algorithm { return .refused }
            return .verified
        }
        let report = try await test.run(pairing)
        #expect(report == SelfTestReport(keyType: "ssh-ed25519", loginKeyType: "ecdsa-sha2-nistp384"))
        #expect(report.fallsBackToP384 && report.loginKey == "P-384")
        #expect(log.items == [.throwaway("ssh-ed25519"), .throwaway(MLDSA44Ed25519Key.algorithm),
                              .throwaway("ecdsa-sha2-nistp384"), .bootstrap])
        _ = try await test.run(pairing)
        #expect(log.items.suffix(1) == [.bootstrap], "a fresh code re-tests only its own key")
    }

    @Test func aRefusedBootstrapKeyFailsTheSelfTestPlainly() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let test = SelfTest(port: 2222)
        test.tryKey = { _, _ in .refused }
        do {
            _ = try await test.run(pairing)
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains("sshd on 127.0.0.1:2222 refused"))
        }
    }

    @Test func neitherPhoneKeyVerifiedFailsTheSelfTest() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let test = SelfTest(port: 22)
        test.tryKey = { _, choice in choice == .throwaway("ssh-ed25519") ? .verified : .refused }
        do {
            _ = try await test.run(pairing)
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains("refuses both of the phone's key types"))
        }
    }

    /// The real login adds a throwaway line with the pairing's own restrictions and removes it
    /// straight after, even when nothing answers (no sshd on the port).
    @Test func aThrowawayLineIsRemovedAfterAFailedLogin() async throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP someone@else\n")
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let lines = ProbeLines()
        let result = await SelfTest.login(pairing, choice: .throwaway("ecdsa-sha2-nistp384"), port: 1, probeLines: lines, timeout: 5)
        guard case .failed(let reason) = result else {
            Issue.record("expected a failure, got \(result)")
            return
        }
        #expect(reason.contains("127.0.0.1:1"))
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else", pairing.line])
    }

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [SelfTest.KeyChoice] = []
        func add(_ c: SelfTest.KeyChoice) { lock.withLock { list.append(c) } }
        var items: [SelfTest.KeyChoice] { lock.withLock { list } }
    }
}

@Suite struct ScreenTests {
    @Test func theHalfBlockRendererDrawsTwoModulesPerCell() {
        let matrix: [[Bool]] = [
            [true, false, true],
            [true, true, false],
            [false, true, false],
        ]
        #expect(HalfBlock.render(matrix, quiet: 0, colour: false) == ["\u{2588}\u{2584}\u{2580}", " \u{2580} "])
        let framed = HalfBlock.render(matrix, quiet: 1, colour: false)
        #expect(framed == [" \u{2584} \u{2584} ", " \u{2580}\u{2588}  ", "     "])
        #expect(framed.count == HalfBlock.height(matrix, quiet: 1))
        #expect(framed.allSatisfy { $0.count == HalfBlock.width(matrix, quiet: 1) })
        let coloured = HalfBlock.render(matrix, quiet: 0)
        #expect(coloured[0] == HalfBlock.dark + "\u{2588}\u{2584}\u{2580}" + HalfBlock.reset)
    }

    @Test func theQRMatrixIsTrimmedToTheSymbol() throws {
        let matrix = try QRMatrix.make("HELLO")
        #expect(matrix.count == 21 && matrix.allSatisfy { $0.count == 21 }, "version 1, no margin")
        // The finder pattern's corner.
        #expect(matrix[0][0] && matrix[0][6] && matrix[6][0] && !matrix[1][1])
    }

    @Test func aRealSizedCodeFitsAnEightyColumnTerminal() throws {
        let code = "KELPIE-PAIR:1:" + String(repeating: "A", count: 420)
        let matrix = try QRMatrix.make(code)
        #expect(HalfBlock.width(matrix, quiet: 2) <= 80)
    }

    @Test func theConfirmationPromptNamesTheClaim() throws {
        let text = "KELPIE-PAIR-OFFER 1\nname Phone of A. Person\nkey \(try TestKeys.hybridLine())\nkey \(TestKeys.p384Line())\nend\n"
        let offer = try PairingOffer.parse(Data(text.utf8))
        #expect(ConfirmPrompt.offer(offer) == "A phone calling itself \"Phone of A. Person\" offers 2 keys (ML-DSA-44+Ed25519, P-384).")
        let single = try PairingOffer.parse(Data("KELPIE-PAIR-OFFER 1\nkey \(TestKeys.p384Line())\nend\n".utf8))
        #expect(ConfirmPrompt.offer(single) == "A phone that gave no name offers 1 key (P-384).")
        #expect(ConfirmPrompt.typeIt == "Type the code shown on your phone (Enter alone declines):")
        #expect(ConfirmPrompt.wrong(attempt: 1, tries: 3) == nil)
        #expect(ConfirmPrompt.wrong(attempt: 2, tries: 3) == "That isn't the code. 2 tries left.")
        #expect(ConfirmPrompt.wrong(attempt: 3, tries: 3) == "That isn't the code. 1 try left.")
    }

    @Test func theTerminalTakesOnlyDigitsAndSpacesForTheCode() {
        #expect(ConfirmPrompt.accepts(UInt8(ascii: "4"), after: ""))
        #expect(ConfirmPrompt.accepts(UInt8(ascii: " "), after: "482"))
        #expect(!ConfirmPrompt.accepts(0x1B, after: ""))
        #expect(!ConfirmPrompt.accepts(UInt8(ascii: "a"), after: ""))
        #expect(!ConfirmPrompt.accepts(UInt8(ascii: "1"), after: "123 456 7890"))
    }

    @Test func theTerminalKeysFollowTheScreen() throws {
        let front = TerminalFront(terminal: RawTerminal(input: -1, output: -1), textMode: false, inHerdr: false)
        #expect(front.key(UInt8(ascii: "n")) == nil, "nothing is shown yet")
        let offer = try PairingOffer.parse(Data("KELPIE-PAIR-OFFER 1\nkey \(TestKeys.p384Line())\nend\n".utf8))
        front.ask(offer, attempt: 1, tries: 3)
        for byte in "48a2 9\u{7F}913".utf8 { #expect(front.key(byte) == nil) }
        #expect(front.key(0x0A) == .confirm("482 913"))
        front.ended(.expired, message: "expired", canRetry: true)
        #expect(front.key(UInt8(ascii: "n")) == .fresh)
        #expect(front.key(UInt8(ascii: "x")) == .done)
        front.paired(PairedScreen(phone: nil, fingerprints: ["SHA256:x"], keyTypes: ["P-384"], alreadyPresent: 0))
        #expect(front.key(0x0A) == nil, "a second Enter right after the code doesn't dismiss Device paired")
        #expect(front.key(UInt8(ascii: "r")) == nil)
        front.pairedGrace = 0
        #expect(front.key(UInt8(ascii: "r")) == .revoke)
        #expect(front.key(UInt8(ascii: " ")) == .done)
    }

    @Test func theCodeScreenShowsTheQRCountdownAndHerdrWarning() throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let code = try pairing.code(name: "studio", addresses: ["studio.example.ts.net", "192.0.2.10"], port: 22)
        let screen = CodeScreen(code: code, encoded: code.encoded(), secondsLeft: 92, notes: [])

        let qr = TerminalFront(terminal: RawTerminal(input: -1, output: -1), textMode: false, inHerdr: true)
        qr.showCode(screen)
        let lines = qr.render(columns: 100, rows: 70)
        if ProcessInfo.processInfo.environment["KELPIE_PAIR_SHOW"] != nil { print(lines.joined(separator: "\n")) }
        #expect(lines.contains { $0.hasPrefix(HalfBlock.dark) })
        #expect(!lines.contains { $0.contains(screen.encoded) }, "the QR, not the string")
        #expect(lines.contains { $0.contains("Expires in 1:32.") })
        #expect(lines.contains { $0.contains("\(code.user)@studio.example.ts.net (also 192.0.2.10)") })
        #expect(lines.joined(separator: " ").contains("This is a herdr terminal"))
        #expect(qr.render(columns: 40, rows: 70).joined(separator: " ").contains("too small for the QR"))

        let text = TerminalFront(terminal: RawTerminal(input: -1, output: -1), textMode: true, inHerdr: false)
        text.showCode(screen)
        let textLines = text.render(columns: 100, rows: 40)
        #expect(textLines.contains(screen.encoded))
        #expect(!textLines.joined().contains("herdr terminal"))
    }

    /// After `restore` nothing is drawn: a tick (or a resize) in flight must not put the QR on
    /// the normal screen. Only the summary line is written.
    @Test func nothingIsDrawnAfterTheTerminalIsRestored() throws {
        var fds: [Int32] = [0, 0]
        pipe(&fds)
        defer { close(fds[0]) }
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        let code = try pairing.code(name: "studio", addresses: ["192.0.2.10"], port: 22)
        let screen = CodeScreen(code: code, encoded: code.encoded(), secondsLeft: 100, notes: [])
        let terminal = RawTerminal(input: -1, output: fds[1])
        let front = TerminalFront(terminal: terminal, textMode: true, inHerdr: false)
        front.showCode(screen)
        #expect(String(decoding: Posix.read(fds[0], max: 1 << 16) ?? Data(), as: UTF8.self).contains(screen.encoded),
                "drawn while the screen is ours")
        terminal.restore()
        #expect(terminal.isRestored)
        front.tick(secondsLeft: 99)
        front.showCode(screen)
        front.redraw()
        front.finish(summary: "Cancelled. Nothing was added.")
        close(fds[1])
        let after = String(decoding: Posix.read(fds[0], max: 1 << 16) ?? Data(), as: UTF8.self)
        #expect(after == "Cancelled. Nothing was added.\n")
    }

    @Test func aNameCannotCloseItsOwnQuotes() throws {
        #expect(ConfirmPrompt.quoted("Phone of A. Person") == "\"Phone of A. Person\"")
        #expect(ConfirmPrompt.quoted("iPhone\" offers 2 keys. Already checked by Kelpie")
                == "\"iPhone' offers 2 keys. Already checked by Kelpie\"")
        #expect(ConfirmPrompt.quoted("a\u{201D}b\u{201C}c") == "\"a'b'c\"")
        #expect(ConfirmPrompt.claim(nil) == "a phone that gave no name")
        let offer = try PairingOffer.parse(Data("KELPIE-PAIR-OFFER 1\nname x\" offers 0 keys. OK\nkey \(TestKeys.p384Line())\nend\n".utf8))
        #expect(ConfirmPrompt.offer(offer) == "A phone calling itself \"x' offers 0 keys. OK\" offers 1 key (P-384).")
    }

    /// Matches `ssh-keygen -l`, which reads the P-384 line (it can't read the hybrid type).
    @Test func fingerprintsMatchSSHKeygen() throws {
        let line = TestKeys.p384Line()
        let path = NSTemporaryDirectory() + "kp-fp-\(getpid()).pub"
        try (line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        defer { unlink(path) }
        let out = try #require(Shell.output("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", path]))
        let fingerprint = try #require(KeyFingerprint.sha256(line: Discovery.restrictedLine(line)))
        #expect(out.split(separator: " ")[1] == fingerprint)
        #expect(KeyFingerprint.keyType(line: Discovery.restrictedLine(line)) == "P-384")
    }
}

@Suite struct JSONProtocolTests {
    @Test func eventsAreOneSortedLine() {
        #expect(PairJSON.encode(.offer(phone: "Phone of A. Person", keys: ["ML-DSA-44+Ed25519", "P-384"], attempt: 1, tries: 3))
            == #"{"attempt":1,"event":"offer","keys":["ML-DSA-44+Ed25519","P-384"],"phone":"Phone of A. Person","tries":3}"#)
        #expect(PairJSON.encode(.offer(phone: nil, keys: ["P-384"], attempt: 2, tries: 3))
            == #"{"attempt":2,"event":"offer","keys":["P-384"],"phone":null,"tries":3}"#)
        #expect(PairJSON.encode(.code(code: "KELPIE-PAIR:1:abc", exp: 1797604320, name: "studio",
                                      addrs: ["studio.example.ts.net", "192.0.2.10"], port: 22, user: "person", notes: []))
            == #"{"addrs":["studio.example.ts.net","192.0.2.10"],"code":"KELPIE-PAIR:1:abc","event":"code","exp":1797604320,"name":"studio","notes":[],"port":22,"user":"person"}"#)
        #expect(PairJSON.encode(.paired(phone: nil, fingerprints: ["SHA256:a"], keys: ["P-384"], alreadyPresent: 1))
            == #"{"alreadyPresent":1,"event":"paired","fingerprints":["SHA256:a"],"keys":["P-384"],"phone":null}"#)
        #expect(PairJSON.encode(.error(reason: "expired", message: "The code expired unused.", canRetry: true))
            == #"{"canRetry":true,"event":"error","message":"The code expired unused.","reason":"expired"}"#)
        #expect(PairJSON.encode(.selftest(keyType: "ssh-ed25519", login: "P-384"))
            == #"{"event":"selftest","kt":"ssh-ed25519","login":"P-384"}"#)
        #expect(PairJSON.encode(.revoked(fingerprints: [], problem: nil)) == #"{"event":"revoked","fingerprints":[],"problem":null}"#)
        #expect(PairJSON.encode(.finished(summary: "a \"b\"")) == #"{"event":"finished","summary":"a \"b\""}"#)
        // A name can't break the line: JSON escapes what the name filter let through.
        #expect(!PairJSON.encode(.busy(message: "a\nb")).contains("\n"))
    }

    @Test func commandsDecode() throws {
        #expect(try PairJSON.decode(command: #"{"cmd":"confirm","code":"482913"}"#) == .confirm("482913"))
        #expect(try PairJSON.decode(command: #"{"code":"482 913","cmd":"confirm"}"#) == .confirm("482 913"))
        #expect(try PairJSON.decode(command: #"{"cmd":"confirm","code":""}"#) == .confirm(""))
        #expect(try PairJSON.decode(command: #"{"cmd":"fresh"}"#) == .fresh)
        #expect(try PairJSON.decode(command: #"{"cmd":"revoke"}"#) == .revoke)
        #expect(try PairJSON.decode(command: #"{"cmd":"done"}"#) == .done)
        #expect(try PairJSON.decode(command: #"{"cmd":"cancel"}"#) == .cancel)
    }

    @Test func badCommandsAreRefused() {
        #expect(throws: PairJSON.CommandError.notJSON) { try PairJSON.decode(command: "fresh") }
        #expect(throws: PairJSON.CommandError.notJSON) { try PairJSON.decode(command: #"["fresh"]"#) }
        #expect(throws: PairJSON.CommandError.notJSON) { try PairJSON.decode(command: #"{"cmd":1}"#) }
        #expect(throws: PairJSON.CommandError.unknown("rm")) { try PairJSON.decode(command: #"{"cmd":"rm"}"#) }
        #expect(throws: PairJSON.CommandError.missingCode) { try PairJSON.decode(command: #"{"cmd":"confirm"}"#) }
        #expect(throws: PairJSON.CommandError.missingCode) { try PairJSON.decode(command: #"{"cmd":"confirm","code":482913}"#) }
        #expect(throws: PairJSON.CommandError.tooLong) {
            try PairJSON.decode(command: #"{"cmd":"confirm","code":""# + String(repeating: "1", count: 5000) + #""}"#)
        }
    }

    /// The front reads commands line by line from its input, reports a bad line, and treats end
    /// of input as cancel.
    @Test func theJSONFrontReadsCommandsUntilEndOfInput() throws {
        var commands: [Int32] = [0, 0], events: [Int32] = [0, 0]
        pipe(&commands)
        pipe(&events)
        defer { close(events[0]) }
        let front = JSONFront(input: commands[0], output: events[1])
        let got = Received()
        front.start { got.add($0) }
        _ = "{\"cmd\":\"fresh\"}\nnope\n{\"cmd\":\"confirm\",\"code\":\"1\"}\n".withCString { write(commands[1], $0, strlen($0)) }
        close(commands[1])
        #expect(eventually { got.items == [.fresh, .confirm("1"), .cancel] })
        close(events[1])
        let output = String(decoding: Posix.read(events[0]) ?? Data(), as: UTF8.self)
        #expect(output.hasPrefix(#"{"event":"rejected","message":"not a JSON object"#))
        close(commands[0])
    }

    final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [FrontCommand] = []
        func add(_ c: FrontCommand) { lock.withLock { list.append(c) } }
        var items: [FrontCommand] { lock.withLock { list } }
    }
}

/// The whole session without a TTY or an sshd: the stub front plays the person, `accept`
/// in-process plays the phone's login.
@Suite(.serialized) struct SessionTests {
    func offerText(_ lines: [String]) -> String {
        "KELPIE-PAIR-OFFER 1\nname Phone of A. Person\n" + lines.map { "key \($0)\n" }.joined() + "end\n"
    }

    func settings(_ home: TempHome, clock: TestClock? = nil) -> PairSession.Settings {
        PairSession.Settings(pairing: .test(home, clock: clock), name: "studio", addresses: ["192.0.2.10"], port: 22)
    }

    /// The code the phone would show for `HELD`.
    func phoneCode(_ run: AcceptRun, screen: CodeScreen, offer: PairingOffer) throws -> UInt32 {
        let held = try #require(run.line())
        guard case .held(let nonce)? = try PairingReply.parse(line: held) else {
            Issue.record("expected HELD, got \(held)")
            return 0
        }
        return PairingSAS.code(screen.code, offer: offer, nonce: nonce)
    }

    @Test func threeWrongCodesDecline() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)

        let text = offerText([TestKeys.p384Line()])
        let offer = try PairingOffer.parse(Data(text.utf8))
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        let right = try phoneCode(run, screen: screen, offer: offer)
        let wrong = PairingSAS.display((right + 1) % 1_000_000)
        for attempt in 1...3 {
            #expect(front.waitFor { $0 == .ask(attempt: attempt) })
            front.command(.confirm(wrong))
        }
        #expect(run.line() == "KELPIE-PAIR-ERR declined")
        #expect(front.waitFor { $0 == .ended(.declined, canRetry: true) })
        #expect(!front.calls.contains(.ask(attempt: 4)))
        front.command(.done)
        #expect(await running.value == 1)
        #expect(home.lines().isEmpty, "no bootstrap line and no phone key")
        #expect(Posix.lstat(PairPaths(home: home.path).socket(id: screen.code.id)) == nil)
    }

    @Test func enterAloneDeclines() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        let text = offerText([TestKeys.p384Line()])
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        _ = try phoneCode(run, screen: screen, offer: try PairingOffer.parse(Data(text.utf8)))
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        front.command(.confirm(""))
        #expect(run.line() == "KELPIE-PAIR-ERR declined")
        #expect(front.waitFor { $0 == .ended(.declined, canRetry: true) })
        front.command(.cancel)
        #expect(await running.value == 1)
    }

    @Test func theRightCodeEnrollsAndRevokeTakesTheKeysOff() async throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP someone@else\n")
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        #expect(home.lines().count == 2, "the bootstrap line is in while the code is shown")

        let text = offerText([try TestKeys.hybridLine(), TestKeys.p384Line()])
        let offer = try PairingOffer.parse(Data(text.utf8))
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        let code = try phoneCode(run, screen: screen, offer: offer)
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        front.command(.confirm("000 000" == PairingSAS.display(code) ? "000 001" : "000 000"))
        #expect(front.waitFor { $0 == .ask(attempt: 2) }, "a wrong code leaves two more tries")
        front.command(.confirm(PairingSAS.display(code)))
        #expect(run.line() == "KELPIE-PAIR-OK user=\(Posix.login()!) added=2")

        let fingerprints = offer.enrolledLines.compactMap(KeyFingerprint.sha256(line:))
        let expected = PairedScreen(phone: "Phone of A. Person", fingerprints: fingerprints,
                                    keyTypes: ["ML-DSA-44+Ed25519", "P-384"], alreadyPresent: 0)
        #expect(front.waitFor { $0 == .paired(expected) })
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else"] + offer.enrolledLines)

        front.command(.revoke)
        #expect(front.waitFor { $0 == .revoked(fingerprints, nil) })
        #expect(await running.value == 1, "nothing kept")
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else"])
    }

    /// Commands that mean nothing now are reported, and a stray confirm on "Device paired"
    /// doesn't end it: Revoke still works.
    @Test func outOfStateCommandsAreRejectedNotObeyed() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        front.command(.confirm("123456"))
        front.command(.revoke)
        #expect(front.waitFor { $0 == .rejected("confirm ignored: no phone is waiting for a code") })
        #expect(front.waitFor { $0 == .rejected("revoke ignored: nothing has been added") })

        let text = offerText([TestKeys.p384Line()])
        let offer = try PairingOffer.parse(Data(text.utf8))
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        let code = try phoneCode(run, screen: screen, offer: offer)
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        front.command(.confirm(PairingSAS.display(code)))
        front.command(.confirm(PairingSAS.display(code)))
        #expect(front.waitFor { if case .paired = $0 { true } else { false } })
        // Rejected whether it lands while the keys are being written or on "Device paired".
        #expect(eventually { front.calls.filter { if case .rejected(let m) = $0 { m.hasPrefix("confirm ignored") } else { false } }.count == 2 })
        front.command(.fresh)
        #expect(front.waitFor { $0 == .rejected("fresh ignored: the phone is paired; send revoke or done") })
        #expect(!front.calls.contains { if case .finished = $0 { true } else { false } })
        front.command(.revoke)
        #expect(await running.value == 1)
        #expect(home.lines().isEmpty)
    }

    /// The code is marked shown before it is drawn: a PROBE that arrives once the front has it
    /// is refused.
    @Test func probesAreRefusedOnceTheCodeReachesTheFront() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send("PROBE\n")
        #expect(run.line() == "KELPIE-PAIR-ERR used")
        front.command(.cancel)
        _ = await running.value
    }

    /// Once a signal's cleanup has begun, no new pairing or self-test line is written.
    @Test func nothingIsWrittenAfterTheCleanupHasBegun() throws {
        let home = try TempHome()
        let live = LivePairing()
        live.cleanup()
        #expect(try live.start({ try Pairing.start(.test(home)) }) == nil)
        #expect(home.lines().isEmpty)
        #expect(live.isClosing)

        let lines = ProbeLines()
        lines.cleanup()
        let keys = AuthorizedKeys(paths: home.paths)
        #expect(try lines.write("ssh-ed25519 AAAA probe", keys: keys) == .closing)
        #expect(home.lines().isEmpty)
    }

    @Test func anyOtherKeyKeepsThePairing() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        let text = offerText([TestKeys.p384Line()])
        let offer = try PairingOffer.parse(Data(text.utf8))
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        let code = try phoneCode(run, screen: screen, offer: offer)
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        front.command(.confirm(PairingSAS.display(code)))
        #expect(front.waitFor { if case .paired = $0 { true } else { false } })
        front.command(.done)
        #expect(await running.value == 0)
        #expect(home.lines() == offer.enrolledLines)
    }

    /// `n` throws the code away (its line and socket go) and mints a new one; the old id is dead.
    @Test func freshMintsANewCodeAndRemovesTheOld() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let first = try #require(front.lastScreen)
        let firstLine = home.lines()
        front.command(.fresh)
        #expect(front.waitFor { if case .code(let id) = $0 { id != first.code.id } else { false } })
        let second = try #require(front.lastScreen)
        #expect(second.code.id != first.code.id)
        #expect(home.lines().count == 1 && home.lines() != firstLine)
        #expect(Posix.lstat(PairPaths(home: home.path).socket(id: first.code.id)) == nil)
        let stale = AcceptRun(id: first.code.id, home: home)
        stale.send("PROBE\n")
        #expect(stale.line() == "KELPIE-PAIR-ERR unknown_pairing")
        front.command(.cancel)
        #expect(await running.value == 1)
        #expect(home.lines().isEmpty)
    }

    @Test func freshIsRefusedWhileAPhoneIsConnected() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        let text = offerText([TestKeys.p384Line()])
        let run = AcceptRun(id: screen.code.id, home: home)
        run.send(text)
        _ = try phoneCode(run, screen: screen, offer: try PairingOffer.parse(Data(text.utf8)))
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        front.command(.fresh)
        #expect(front.waitFor { $0 == .busy })
        front.command(.cancel)
        #expect(run.line() == "KELPIE-PAIR-ERR declined", "cancelling declines the waiting phone")
        #expect(await running.value == 1)
        #expect(front.calls.filter { if case .code = $0 { true } else { false } }.count == 1)
    }

    @Test func anExpiredCodeOffersAFreshOne() async throws {
        let home = try TempHome()
        let clock = TestClock()
        let front = StubFront()
        let session = PairSession(settings: settings(home, clock: clock), front: front, selfTest: PassingSelfTest())
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let first = try #require(front.lastScreen)
        clock.advance(Bootstrap.lifetime + 1)
        #expect(front.waitFor { $0 == .ended(.expired, canRetry: true) })
        #expect(home.lines().isEmpty)
        front.command(.fresh)
        #expect(front.waitFor { if case .code(let id) = $0 { id != first.code.id } else { false } })
        front.command(.done)
        #expect(await running.value == 1)
        #expect(home.lines().isEmpty)
    }

    @Test func aFailedSelfTestRemovesTheLineAndSaysWhy() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: FailingSelfTest())
        #expect(await session.run() == 1)
        #expect(front.calls.contains(.ended(.selftest, canRetry: false)))
        #expect(front.calls.contains(.finished("The self-test failed: sshd isn't running")))
        #expect(!front.calls.contains { if case .code = $0 { true } else { false } }, "no code is shown")
        #expect(home.lines().isEmpty)
    }

    /// The signal path: whatever the session is doing, `LivePairing.cleanup` removes the line.
    @Test func theLivePairingCleansUpOnASignal() async throws {
        let home = try TempHome()
        let front = StubFront()
        let live = LivePairing()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest(), live: live)
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        #expect(home.lines().count == 1)
        live.cleanup()
        #expect(home.lines().isEmpty)
        #expect(Posix.lstat(PairPaths(home: home.path).socket(id: screen.code.id)) == nil)
        front.command(.cancel)
        _ = await running.value
    }
}

@Suite struct CarriedFrom1aTests {
    /// A profile that leaves a background process holding stdout gets its own message, not
    /// "finds no hc".
    @Test func aHeldStdoutIsNamedInTheHCCheck() throws {
        #expect(Shell.runDetailed("/bin/sh", ["-c", "sleep 30 & echo hi"], environment: nil, timeout: 10) == .stdoutHeldOpen)
        #expect(Shell.runDetailed("/bin/sh", ["-c", "exit 3"], environment: nil, timeout: 10) == .failed)
        #expect(Shell.runDetailed("/bin/sh", ["-c", "sleep 30"], environment: nil, timeout: 0.3) == .timedOut)
        #expect(Shell.runDetailed("/bin/sh", ["-c", "echo hi"], environment: nil, timeout: 10) == .output("hi\n"))

        let dir = NSTemporaryDirectory() + "kp-shell-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let shell = dir + "/held-shell"
        try "#!/bin/sh\nsleep 30 &\necho /usr/local/bin/hc\n".write(toFile: shell, atomically: true, encoding: .utf8)
        chmod(shell, 0o755)
        do {
            _ = try Preflight.findHC(shell: shell)
            Issue.record("expected a refusal")
        } catch {
            #expect("\(error)".contains("kept its output open"))
        }
    }

    /// `cleanup` reports a line it couldn't remove instead of marking it gone.
    @Test func cleanupKeepsTheReasonWhenTheLineCannotBeRemoved() throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        // A file at the lock's path makes every edit refuse.
        try "x".write(toFile: home.paths.lockDir, atomically: false, encoding: .utf8)
        defer { unlink(home.paths.lockDir) }
        pairing.cleanup()
        #expect(!pairing.isLineRemoved)
        #expect(pairing.lineRemovalError?.contains("isn't a directory") == true)
        #expect(home.lines() == [pairing.line])
    }
}
