import Foundation
import Testing
@testable import KelpiePairCore

/// Once a signal's cleanup has begun the process is exiting: `--json` promises no `finished`
/// after a signal (JSON.md, Exit status), so the session says nothing more, whichever step it
/// was on. (Phase 1b review, round 2, observations 1 and 2.)
@Suite(.serialized) struct SignalQuietTests {
    func settings(_ home: TempHome) -> PairSession.Settings {
        PairSession.Settings(pairing: .test(home), name: "studio", addresses: ["192.0.2.10"], port: 22)
    }

    /// The signal path runs `live.cleanup()` while the self-test is connected; the self-test then
    /// fails ("Interrupted"). That failure must not reach the front as `error` and `finished`.
    struct InterruptedSelfTest: PairSelfTesting {
        let live: LivePairing
        func run(_ pairing: Pairing) async throws -> SelfTestReport {
            live.cleanup()
            throw PairRefusal("Interrupted")
        }
    }

    @Test func aSignalDuringTheSelfTestEndsWithoutEvents() async throws {
        let home = try TempHome()
        let front = StubFront()
        let live = LivePairing()
        let session = PairSession(settings: settings(home), front: front, selfTest: InterruptedSelfTest(live: live), live: live)
        #expect(await session.run() == 1)
        #expect(front.calls.isEmpty, "no ended, no finished: \(front.calls)")
        #expect(home.lines().isEmpty, "the line went with the cleanup")
    }

    /// `LivePairing.start` refuses once the cleanup has begun: the session ends at once, with no
    /// event and no line written.
    @Test func aRefusedStartEndsWithoutEvents() async throws {
        let home = try TempHome()
        let front = StubFront()
        let live = LivePairing()
        live.cleanup()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest(), live: live)
        #expect(await session.run() == 1)
        #expect(front.calls.isEmpty, "\(front.calls)")
        #expect(home.lines().isEmpty)
    }

    /// A signal while the code is on screen: the cleanup closes the socket, the serve ends
    /// `cancelled`, and that isn't reported either.
    @Test func aSignalWhileTheCodeIsShownEndsWithoutEndEvents() async throws {
        let home = try TempHome()
        let front = StubFront()
        let live = LivePairing()
        let session = PairSession(settings: settings(home), front: front, selfTest: PassingSelfTest(), live: live)
        let running = Task { await session.run() }
        #expect(front.waitFor { if case .code = $0 { true } else { false } })
        live.cleanup()
        #expect(await running.value == 1)
        #expect(!front.calls.contains { if case .ended = $0 { true } else if case .finished = $0 { true } else { false } },
                "\(front.calls)")
        #expect(home.lines().isEmpty)
    }

    /// Without a signal nothing changes: a failed self-test still says so and finishes.
    @Test func aPlainSelfTestFailureStillFinishes() async throws {
        let home = try TempHome()
        let front = StubFront()
        let session = PairSession(settings: settings(home), front: front, selfTest: FailingSelfTest())
        #expect(await session.run() == 1)
        #expect(front.calls.contains(.ended(.selftest, canRetry: false)))
        #expect(front.calls.last.map { if case .finished = $0 { true } else { false } } == true)
    }

    /// The end-to-end harness's stub login shell counts only with the test flag, like the home.
    @Test func theLoginShellOverrideNeedsTheTestFlag() {
        let shell = Preflight.loginShellOverride
        #expect(Preflight.testLoginShell([shell: "/tmp/stub"]) == nil)
        #expect(Preflight.testLoginShell([shell: "/tmp/stub", PairPaths.testFlag: "1"]) == "/tmp/stub")
        #expect(Preflight.testLoginShell([shell: "stub", PairPaths.testFlag: "1"]) == nil)
    }
}

/// An offer `accept` refuses itself reaches the helper as "refused", never as the offer, so the
/// helper ends `invalid_offer` (JSON.md), not `phone_left`. (e2e review, round 1, suggestion 2.)
@Suite struct RefusedOfferTests {
    @Test(arguments: [
        "KELPIE-PAIR-OFFER 1\nkey ecdsa-sha2-nistp256 AAAA kelpie-test\nend\n",
        "KELPIE-PAIR-REFUSED-OFFER\nend\n",
    ])
    func anOfferAcceptRefusesEndsInvalidOffer(_ text: String) async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer { pairing.cleanup() }
        pairing.markShown()
        let serving = Task { await pairing.serve(confirmer: ScriptedConfirmer([.never])) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send(text)
        #expect(run.line() == "KELPIE-PAIR-ERR invalid_key")
        #expect(run.line() == nil, "one answer, then the session ends")
        #expect(await serving.value == .invalidOffer)
        #expect(home.lines().isEmpty)
    }

    @Test func theMarkerIsOnlyAFirstLine() {
        #expect(OfferFraming.scan(Data("KELPIE-PAIR-REFUSED-OFFER\n".utf8)) == .refused)
        let offer = "KELPIE-PAIR-OFFER 1\nKELPIE-PAIR-REFUSED-OFFER\nend\n"
        #expect(OfferFraming.scan(Data(offer.utf8)) == .offer(Data(offer.utf8)))
    }
}
