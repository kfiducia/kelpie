import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

/// Cancelling (or a signal) after the right code was typed, while its keys are being written:
/// "Nothing was added" must be true, so they come off again.
@Suite(.serialized) struct CancelWhileEnrollingTests {
    /// A session with a phone waiting for its code.
    struct Waiting {
        let home: TempHome
        let front: StubFront
        let live: LivePairing
        let running: Task<Int32, Never>
        let phone: AcceptRun
        let code: UInt32
        var keys: AuthorizedKeys { AuthorizedKeys(paths: home.paths) }
        var pairedShown: Bool { front.calls.contains { if case .paired = $0 { true } else { false } } }
    }

    final class Warnings: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        var all: [String] { lock.withLock { list } }
        func add(_ text: String) { lock.withLock { list.append(text) } }
    }

    static let kept = "ssh-ed25519 KEEP someone@else"

    func phoneWaiting() throws -> Waiting {
        let home = try TempHome()
        try home.write(Self.kept + "\n")
        let front = StubFront()
        let live = LivePairing()
        let settings = PairSession.Settings(pairing: .test(home), name: "studio", addresses: ["192.0.2.10"], port: 22)
        let session = PairSession(settings: settings, front: front, selfTest: PassingSelfTest(), live: live)
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        let screen = try #require(front.lastScreen)
        let text = "KELPIE-PAIR-OFFER 1\nname Phone\nkey \(TestKeys.p384Line())\nend\n"
        let phone = AcceptRun(id: screen.code.id, home: home)
        phone.send(text)
        guard case .held(let nonce)? = try PairingReply.parse(line: try #require(phone.line())) else {
            throw PairRefusal("expected HELD")
        }
        let code = PairingSAS.code(screen.code, offer: try PairingOffer.parse(Data(text.utf8)), nonce: nonce)
        #expect(front.waitFor { $0 == .ask(attempt: 1) })
        return Waiting(home: home, front: front, live: live, running: running, phone: phone, code: code)
    }

    @Test(arguments: [FrontCommand.cancel, .done])
    func cancellingWhileTheKeysAreWrittenTakesThemOff(_ stop: FrontCommand) async throws {
        let w = try phoneWaiting()
        // Someone else holds the key file's lock, so the append waits.
        try w.keys.lock.acquire()
        w.front.command(.confirm(PairingSAS.display(w.code)))
        try await Task.sleep(for: .milliseconds(300))
        w.front.command(stop)
        try await Task.sleep(for: .milliseconds(300))
        w.keys.lock.release()

        #expect(await w.running.value == 1)
        #expect(w.home.lines() == [Self.kept], "neither the phone's key nor the one-time key is left")
        #expect(w.phone.line() == "KELPIE-PAIR-ERR declined", "the phone isn't told it paired")
        #expect(!w.front.calls.contains { if case .paired = $0 { true } else { false } })
        #expect(w.front.calls.contains(.ended(.cancelled, canRetry: false)))
    }

    @Test func aSignalWhileTheKeysAreWrittenTakesThemOff() async throws {
        let w = try phoneWaiting()
        try w.keys.lock.acquire()
        w.front.command(.confirm(PairingSAS.display(w.code)))
        try await Task.sleep(for: .milliseconds(300))
        let live = w.live
        let cleaned = Task { await Posix.blocking { live.cleanup() } }
        try await Task.sleep(for: .milliseconds(300))
        w.keys.lock.release()
        await cleaned.value
        #expect(w.home.lines() == [Self.kept], "gone by the time the process would exit")
        _ = await w.running.value
        #expect(w.home.lines() == [Self.kept])
    }

    /// The keys are in the file, but "Device paired" hasn't been sent: still a cancel. The gap is
    /// the session's cleanup, up to 200 ms; a later cancel may find the pairing announced.
    @Test(arguments: [0, 20, 60, 120])
    func cancellingBeforeThePairingIsAnnouncedTakesTheKeysOff(_ delay: Int) async throws {
        let w = try phoneWaiting()
        w.front.command(.confirm(PairingSAS.display(w.code)))
        #expect(eventually { w.home.read().contains("nistp384") })
        try await Task.sleep(for: .milliseconds(delay))
        let announced = w.pairedShown
        w.front.command(.cancel)
        let status = await w.running.value
        if !announced {
            #expect(status == 1)
            #expect(w.home.lines() == [Self.kept])
            #expect(!w.pairedShown)
        } else {
            #expect(status == 0)
            #expect(w.home.lines().count == 2)
        }
    }

    /// A signal in the same gap: whatever is announced is what's in the file.
    @Test(arguments: [0, 20, 60, 120, 200])
    func aSignalNeverLeavesAFalseDevicePaired(_ delay: Int) async throws {
        let w = try phoneWaiting()
        w.front.command(.confirm(PairingSAS.display(w.code)))
        #expect(eventually { w.home.read().contains("nistp384") })
        try await Task.sleep(for: .milliseconds(delay))
        let live = w.live
        await Posix.blocking { live.cleanup() }
        w.front.command(.done)
        _ = await w.running.value
        #expect(w.home.lines().count == (w.pairedShown ? 2 : 1))
    }

    @Test func confirmThenCancelAtOnceAddsNothing() async throws {
        for _ in 0..<10 {
            let w = try phoneWaiting()
            w.front.command(.confirm(PairingSAS.display(w.code)))
            w.front.command(.cancel)
            #expect(await w.running.value == 1)
            #expect(!w.pairedShown)
            #expect(w.home.lines() == [Self.kept])
        }
    }

    @Test func cancellingRightAfterAWrongCodeEndsPromptly() async throws {
        let w = try phoneWaiting()
        let started = ContinuousClock.now
        w.front.command(.confirm(PairingSAS.display((w.code + 1) % 1_000_000)))
        w.front.command(.cancel)
        #expect(w.phone.line() == "KELPIE-PAIR-ERR declined")
        #expect(await w.running.value == 1)
        #expect(ContinuousClock.now - started < .seconds(5), "not the 90 s window")
        #expect(w.home.lines() == [Self.kept])
    }

    /// Once "Device paired" is on screen the pairing is over: a signal then keeps the keys.
    @Test func aSignalAfterPairedKeepsTheKeys() async throws {
        let w = try phoneWaiting()
        w.front.command(.confirm(PairingSAS.display(w.code)))
        #expect(w.front.waitFor { if case .paired = $0 { true } else { false } })
        w.live.cleanup()
        #expect(w.home.lines().count == 2)
        w.front.command(.done)
        #expect(await w.running.value == 0)
    }

    /// Keys that can't be taken off again are reported, never passed over as "nothing added".
    @Test func aFailedRemovalIsReported() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        pairing.markShown()
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let text = "KELPIE-PAIR-OFFER 1\nname Phone\nkey \(TestKeys.p384Line())\nend\n"
        let offer = try PairingOffer.parse(Data(text.utf8))
        let phone = AcceptRun(id: pairing.bootstrap.id, home: home)
        phone.send(text)
        guard case .held(let nonce)? = try PairingReply.parse(line: try #require(phone.line())) else {
            throw PairRefusal("expected HELD")
        }
        confirmer.phoneShows(PairingSAS.code(id: pairing.bootstrap.id, hostKeyBlob: pairing.hostKeyBlob,
                                             offerKeys: offer.offerKeys, nonce: nonce))
        guard case .enrolled = await serving.value else { throw PairRefusal("expected the keys to be added") }

        // Not a directory: the lock can't be taken, so neither can the keys be removed.
        let lock = AuthorizedKeys(paths: home.paths).lock.path
        #expect(FileManager.default.createFile(atPath: lock, contents: nil))
        guard case .keysRemain = pairing.withdraw() else {
            Issue.record("the failed removal wasn't reported")
            return
        }
        // A signal says so itself: the front end is silent by then.
        let warnings = Warnings()
        let live = LivePairing(warn: { warnings.add($0) })
        live.set(pairing)
        live.cleanup()
        #expect(warnings.all.count == 1 && warnings.all[0].contains("couldn't be removed"))
        #expect(home.lines() == offer.enrolledLines)
        // Asked again once it can work, it does.
        try FileManager.default.removeItem(atPath: lock)
        #expect(pairing.withdraw() == .removed)
        #expect(home.lines().isEmpty)
        pairing.cleanup()
    }
}
