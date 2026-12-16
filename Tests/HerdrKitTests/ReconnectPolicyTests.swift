import Foundation
import Testing
@testable import HerdrKit

@Suite struct ReconnectPolicyTests {
    @Test func backoffDoublesUpToThirtySeconds() {
        let waits = (0..<9).map { ReconnectPolicy.backoff(attempt: $0) }
        #expect(waits == [1, 2, 4, 8, 16, 30, 30, 30, 30].map { Duration.seconds($0) })
        #expect(ReconnectPolicy.backoff(attempt: -1) == .seconds(1))
        #expect(ReconnectPolicy.backoff(attempt: 1000) == .seconds(30))
    }

    @Test func onlyAConnectionThatStayedUpEarnsAFreshBackoff() {
        let now = Date()
        #expect(!ReconnectPolicy.earnsFreshBackoff(connectedAt: nil, now: now))
        #expect(!ReconnectPolicy.earnsFreshBackoff(connectedAt: now.addingTimeInterval(-5), now: now))
        #expect(!ReconnectPolicy.earnsFreshBackoff(connectedAt: now.addingTimeInterval(-20), now: now))
        #expect(ReconnectPolicy.earnsFreshBackoff(connectedAt: now.addingTimeInterval(-21), now: now))
    }

    @Test func aFeedQuietPastTheLimitIsDead() {
        let now = Date()
        #expect(!ReconnectPolicy.isSilent(lastHeard: nil, now: now))
        #expect(!ReconnectPolicy.isSilent(lastHeard: now.addingTimeInterval(-15), now: now), "one missed heartbeat is fine")
        #expect(!ReconnectPolicy.isSilent(lastHeard: now.addingTimeInterval(-40), now: now))
        #expect(ReconnectPolicy.isSilent(lastHeard: now.addingTimeInterval(-41), now: now))
    }

    // MARK: - Waiting for a machine

    @Test func theWaitGivesUpAfterTheTimeoutInFront() {
        let start = ContinuousClock.now
        let early = start - .seconds(3600)
        func expired(_ after: Duration) -> Bool {
            ReconnectPolicy.clientWaitExpired(started: start, countingFrom: early, now: start + after, active: true, unlocking: false)
        }
        #expect(!expired(.seconds(59)))
        #expect(!expired(.seconds(60)))
        #expect(expired(.seconds(61)))
    }

    @Test func timeInTheBackgroundDoesntCount() {
        let start = ContinuousClock.now
        // Backgrounded: never gives up, however long.
        #expect(!ReconnectPolicy.clientWaitExpired(started: start, countingFrom: start, now: start + .seconds(3600),
                                                   active: false, unlocking: false))
        // Back in front an hour later: the minute counts from coming back.
        let back = start + .seconds(3600)
        #expect(!ReconnectPolicy.clientWaitExpired(started: start, countingFrom: back, now: back + .seconds(30),
                                                   active: true, unlocking: false))
        #expect(ReconnectPolicy.clientWaitExpired(started: start, countingFrom: back, now: back + .seconds(61),
                                                  active: true, unlocking: false))
    }

    /// A slow Face ID used to eat the minute: the wait ran from coming to the front.
    @Test func faceIDDoesntEatTheWindow() {
        let front = ContinuousClock.now
        // Face ID up for 50 s, then more: no giving up while it's showing.
        #expect(!ReconnectPolicy.clientWaitExpired(started: front, countingFrom: front, now: front + .seconds(90),
                                                   active: true, unlocking: true))
        // Unlocked at 50 s (the app moves `countingFrom` there): a full minute from then.
        let unlocked = front + .seconds(50)
        #expect(!ReconnectPolicy.clientWaitExpired(started: front, countingFrom: unlocked, now: unlocked + .seconds(55),
                                                   active: true, unlocking: false))
        #expect(ReconnectPolicy.clientWaitExpired(started: front, countingFrom: unlocked, now: unlocked + .seconds(61),
                                                  active: true, unlocking: false))
    }

    /// A declined Face ID doesn't move `countingFrom` (nothing will connect): the wait ends a
    /// minute after coming to the front, not a minute after the decline.
    @Test func aDeclinedFaceIDDoesntExtendTheWait() {
        let front = ContinuousClock.now
        let declined = front + .seconds(30)
        #expect(!ReconnectPolicy.clientWaitExpired(started: front, countingFrom: front, now: declined,
                                                   active: true, unlocking: true))
        #expect(ReconnectPolicy.clientWaitExpired(started: front, countingFrom: front, now: front + .seconds(61),
                                                  active: true, unlocking: false))
    }

    @Test func aWaitStartedAfterUnlockCountsFromItsOwnStart() {
        let unlocked = ContinuousClock.now
        let started = unlocked + .seconds(120)
        #expect(!ReconnectPolicy.clientWaitExpired(started: started, countingFrom: unlocked, now: started + .seconds(30),
                                                   active: true, unlocking: false))
    }

    // MARK: - Freshness

    @Test func freshnessAcrossMachines() {
        let a = "studio.example.ts.net", b = "sixteen.example.ts.net"
        let heard = Date(timeIntervalSince1970: 1000)
        func fresh(_ links: [String: LinkState], failures: [String: String] = [:]) -> Freshness {
            ReconnectPolicy.freshness(hosts: [a, b], links: links, failures: failures, lastHeard: [a: heard])
        }
        #expect(fresh([a: .live, b: .live]) == .live)
        #expect(fresh([a: .live, b: .connecting]) == .live, "connected to one: Live while another connects")
        #expect(fresh([b: .connecting]) == .reconnecting, "nothing connected yet")
        #expect(fresh([a: .live]) == .live, "one live, one offline: still live")
        #expect(fresh([:]) == .offline(since: heard))
        // A machine that failed (asleep, or needing a fix) leaves the badge Live: the machines
        // menu shows it. Its retries aren't 'Reconnecting…'.
        #expect(fresh([a: .live, b: .failed("no")], failures: [b: "no"]) == .live)
        #expect(fresh([a: .live, b: .connecting], failures: [b: "timeout"]) == .live)
        #expect(fresh([a: .live, b: .live], failures: [b: "old"]) == .live)
        #expect(fresh([a: .connecting, b: .connecting], failures: [b: "timeout"]) == .reconnecting, "the others reconnecting still shows")
        #expect(fresh([a: .failed("t"), b: .failed("t")], failures: [a: "t", b: "t"]) == .offline(since: heard), "none reachable: offline, not red")
        #expect(ReconnectPolicy.freshness(hosts: [], links: [:], failures: [:], lastHeard: [:]) == .offline(since: nil))
    }
}

@Suite struct DeadlineTests {
    @Test func workInTimeReturnsItsValue() async throws {
        let value = try await Deadline.run(.seconds(5)) { 42 }
        #expect(value == 42)
    }

    @Test func workErrorsPassThrough() async {
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await Deadline.run(.seconds(5)) { () async throws -> Int in throw Boom() }
        }
    }

    /// Work that ignores cancellation still can't hold the caller past the limit, and what it
    /// produces late is handed over to be closed.
    @Test func stuckWorkTimesOutAndItsLateResultIsHandedOver() async throws {
        let late = Box()
        let began = ContinuousClock.now
        await #expect(throws: Deadline.Exceeded(limit: .milliseconds(100))) {
            try await Deadline.run(.milliseconds(100), abandoned: { late.set($0) }) {
                // Ignores cancellation, like a future waiting on a socket.
                let until = ContinuousClock.now + .milliseconds(400)
                while ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
                return 7
            }
        }
        #expect(ContinuousClock.now - began < .milliseconds(350), "returned at the limit, not when the work ended")
        for _ in 0..<50 where late.value == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(late.value == 7)
    }

    @Test func theWorkIsCancelledAtTheLimit() async throws {
        let sawCancel = Box()
        _ = try? await Deadline.run(.milliseconds(50)) { () async throws -> Int in
            do { try await Task.sleep(for: .seconds(10)) } catch { sawCancel.set(1) }
            return 0
        }
        for _ in 0..<50 where sawCancel.value == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sawCancel.value == 1)
    }

    @Test func cancellingTheCallerCancelsTheWork() async throws {
        let sawCancel = Box()
        let caller = Task {
            try await Deadline.run(.seconds(10)) { () async throws -> Int in
                do { try await Task.sleep(for: .seconds(10)) } catch { sawCancel.set(1) }
                return 0
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        for _ in 0..<50 where sawCancel.value == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sawCancel.value == 1)
    }

    /// The app tells "called off" (no failure, no backoff) from "timed out" (a failure) by the
    /// error: a cancelled caller gets CancellationError, never Exceeded, however close the limit.
    @Test func cancellingIsDistinctFromTimingOut() async throws {
        let caller = Task {
            try await Deadline.run(.milliseconds(200)) { () async throws -> Int in
                // Ignores cancellation, so only the race decides.
                let until = ContinuousClock.now + .milliseconds(500)
                while ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(20)) }
                return 0
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        do {
            _ = try await caller.value
            Issue.record("expected an error")
        } catch is CancellationError {
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
        await #expect(throws: Deadline.Exceeded(limit: .milliseconds(50))) {
            try await Deadline.run(.milliseconds(50)) { () async throws -> Int in
                try? await Task.sleep(for: .milliseconds(300))
                return 0
            }
        }
    }

    @Test func anAlreadyCancelledCallerReturnsAtOnce() async {
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Deadline.run(.seconds(10)) { () async throws -> Int in
                try await Task.sleep(for: .seconds(10))
                return 0
            }
        }
        await #expect(throws: CancellationError.self) { try await caller.value }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int?
    var value: Int? { lock.withLock { _value } }
    func set(_ v: Int) { lock.withLock { _value = v } }
}
