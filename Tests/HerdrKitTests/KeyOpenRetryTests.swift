import Foundation
import LocalAuthentication
import Testing

@testable import HerdrKit

/// The retry sequence around opening the key, with the opening itself stubbed: how many prompts a
/// failing pass spends, and what it reports. None of these can lose or delete a key; they pin what
/// the person is told.
@Suite struct KeyOpenRetryTests {
    private struct Probe {
        var opens = 0
        var seenFirst: [KeyOpenFailure?] = []
    }

    private let refusal = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
    private func faceID(_ code: LAError.Code) -> NSError {
        NSError(domain: "com.apple.LocalAuthentication", code: code.rawValue)
    }

    @MainActor private func run(
        front: Bool = true, _ answers: [Result<Int, Error>]
    ) async -> (result: Result<Int, Error>, probe: Probe) {
        var probe = Probe()
        var queue = answers
        do {
            let value = try await KeyOpenRetry.run(
                open: { first in
                    probe.opens += 1
                    probe.seenFirst.append(first)
                    return try queue.removeFirst().get()
                },
                frontmost: { front })
            return (.success(value), probe)
        } catch {
            return (.failure(error), probe)
        }
    }

    @Test @MainActor func successAsksOnce() async {
        let r = await run([.success(1)])
        #expect(try! r.result.get() == 1)
        #expect(r.probe.opens == 1)
    }

    @Test @MainActor func aPassingRefusalIsRetriedOnceWithTheFirstAnswer() async {
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        let r = await run([.failure(first), .success(2)])
        #expect(try! r.result.get() == 2)
        #expect(r.probe.opens == 2)
        #expect(r.probe.seenFirst == [nil, first])
    }

    @Test @MainActor func aLostKeyIsNeverRetried() async {
        let gone = KeyOpenFailure(lost: true, detail: "missing")
        let r = await run([.failure(gone), .success(3)])
        #expect(r.probe.opens == 1)
        #expect(r.result.failureValue as? KeyOpenFailure == gone)
    }

    /// A Keychain read that failed (the phone locked, -25308) says nothing a second Face ID could
    /// change: report it, don't spend a prompt.
    @Test @MainActor func aKeychainErrorIsNotRetried() async {
        let keychain = KeyOpenFailure(lost: false, detail: "Keychain -25308")
        let r = await run([.failure(keychain), .success(7)])
        #expect(r.probe.opens == 1)
        #expect(r.result.failureValue as? KeyOpenFailure == keychain)
        #expect(!keychain.retryable)
    }

    @Test func onlyAnEnclaveRefusalIsRetryable() {
        let refusal = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        #expect(first.enclave && first.retryable)
        // A failure already called lost is never retried, enclave or not.
        #expect(!KeyOpenFailure(lost: true, detail: "x", enclave: true).retryable)
        #expect(!KeyOpenFailure(lost: true, detail: "missing").retryable)
    }

    @Test @MainActor func notFrontmostReportsTheFirstWithoutAsking() async {
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        let r = await run(front: false, [.failure(first), .success(4)])
        #expect(r.probe.opens == 1)
        #expect(r.result.failureValue as? KeyOpenFailure == first)
    }

    @Test @MainActor func twoRefusalsAreAtMostTwoPrompts() async {
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        let second = KeyOpenFailure.enclaveRefused(refusal, after: first)
        let r = await run([.failure(first), .failure(second), .success(5)])
        #expect(r.probe.opens == 2)
        #expect(r.result.failureValue as? KeyOpenFailure == second)
    }

    @Test @MainActor func aRetryIOSRefusedReportsTheFirst() async {
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        let r = await run([.failure(first), .failure(faceID(.notInteractive))])
        #expect(r.result.failureValue as? KeyOpenFailure == first)
    }

    @Test @MainActor func aLockoutOnTheRetryStands() async {
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        let r = await run([.failure(first), .failure(faceID(.biometryLockout))])
        #expect((r.result.failureValue as NSError?)?.code == LAError.Code.biometryLockout.rawValue)
    }

    @Test @MainActor func aFirstPromptCancelIsNotRetried() async {
        let r = await run([.failure(faceID(.userCancel)), .success(6)])
        #expect(r.probe.opens == 1)
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
