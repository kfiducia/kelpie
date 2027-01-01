import Foundation
import Testing
@testable import HerdrKit

struct StartGateTests {
    let t0 = Date(timeIntervalSince1970: 1_000)

    @Test func oneStartPerTargetAtATime() {
        var gate = StartGate()
        let first = gate.begin("mac", now: t0)
        let second = gate.begin("mac", now: t0)
        let other = gate.begin("mac|mini", now: t0)
        #expect(first && !second && other)
        #expect(gate.block("mac", now: t0.addingTimeInterval(3_600)) == .starting)
        gate.finish("mac", failure: nil, now: t0)
        #expect(gate.block("mac", now: t0) == nil)
        #expect(gate.block("mac|mini", now: t0) == .starting)
    }

    @Test func aPossibleSessionBlocksForTheGrace() {
        var gate = StartGate()
        let failure = StartFailure.mayHaveStarted(machine: "mac")
        _ = gate.begin("mac", now: t0)
        gate.finish("mac", failure: failure, now: t0)
        let during = t0.addingTimeInterval(StartGate.grace - 1)
        #expect(gate.block("mac", now: during) == .mayHaveStarted(failure))
        let early = gate.begin("mac", now: during)
        #expect(!early)
        let after = t0.addingTimeInterval(StartGate.grace)
        gate.expire(now: after)
        #expect(gate.block("mac", now: after) == nil)
        let again = gate.begin("mac", now: after)
        #expect(again)
    }

    @Test func aFailureThatStartedNothingDoesNotBlock() {
        var gate = StartGate()
        _ = gate.begin("mac", now: t0)
        gate.finish("mac", failure: .refused("no"), now: t0)
        #expect(gate.block("mac", now: t0) == nil)
    }
}
