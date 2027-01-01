import Foundation
import Testing

@testable import HerdrKit

@Suite struct StallDetectorTests {
    /// Ticks every half second from `from` to `to`, collecting events.
    private func run(_ d: inout StallDetector, from: Double, to: Double) -> [StallDetector.Event] {
        var events: [StallDetector.Event] = []
        var t = from
        while t <= to {
            if let e = d.tick(now: t).event { events.append(e) }
            t += 0.5
        }
        return events
    }

    @Test func aMainThreadThatAnswersNeverStalls() {
        var d = StallDetector()
        for i in 0..<20 {
            let now = Double(i) * 0.5
            let (number, event) = d.tick(now: now)
            #expect(event == nil)
            guard let number else { Issue.record("expected a beat to post"); return }
            #expect(d.beat(number, now: now + 0.01) == nil)
        }
    }

    @Test func aBeatWaitingPastTheThresholdIsAStall() {
        var d = StallDetector()
        #expect(d.tick(now: 0).postBeat != nil)
        let mid = d.tick(now: 0.5)
        #expect(mid.postBeat == nil && mid.event == nil)
        #expect(d.tick(now: 1.5).event == nil)
        #expect(d.tick(now: 2).event == .stalled(seconds: 2))
        // Said once, not on every tick.
        #expect(d.tick(now: 2.5).event == nil)
    }

    @Test func aLongStallIsRepeatedThenRecovers() {
        var d = StallDetector(threshold: 2, repeatEvery: 10)
        let first = d.tick(now: 0).postBeat
        let events = run(&d, from: 0.5, to: 25)
        #expect(events == [.stalled(seconds: 2), .stillStalled(seconds: 12), .stillStalled(seconds: 22)])
        #expect(d.beat(first!, now: 25.2) == .recovered(seconds: 25.2))
        // Watching again from scratch.
        #expect(d.tick(now: 25.5).postBeat != nil)
    }

    @Test func aBeatBeforeTheThresholdReportsNothing() {
        var d = StallDetector()
        let n = d.tick(now: 0).postBeat!
        _ = d.tick(now: 1)
        #expect(d.beat(n, now: 1.5) == nil)
        #expect(d.tick(now: 2).postBeat != nil)
    }

    @Test func aSuspendedAppIsNotAStall() {
        var d = StallDetector()
        #expect(d.tick(now: 0).postBeat != nil)
        // Nothing ran for a minute (the app was in the background), the timer included.
        let (number, event) = d.tick(now: 60)
        #expect(event == nil)
        #expect(d.beat(number!, now: 60.1) == nil)
    }

    @Test func aBeatFromBeforeASuspensionDoesNotClearTheNewOne() {
        var d = StallDetector()
        let old = d.tick(now: 0).postBeat!
        // Suspended; the first tick back posts a new beat.
        _ = d.tick(now: 100)
        // The old beat runs now: ignored, so the new one is still being timed.
        #expect(d.beat(old, now: 100.1) == nil)
        #expect(d.tick(now: 100.5).postBeat == nil)
        #expect(run(&d, from: 101, to: 102) == [.stalled(seconds: 2)])
    }

    @Test func aSuspensionDuringAStallStartsOver() {
        var d = StallDetector()
        _ = run(&d, from: 0, to: 3)
        let (number, event) = d.tick(now: 100)
        #expect(event == nil)
        #expect(d.beat(number!, now: 100.1) == nil)
    }
}

@Suite struct NoteBurstTests {
    @Test func aBurstIsCappedSaidOnceAndCountedInTheNextWindow() {
        var b = NoteBurst(limit: 3, window: 5)
        let first = (0..<10).map { b.allow(now: Double($0) * 0.1) }
        #expect(first.map(\.write) == [true, true, true] + Array(repeating: false, count: 7))
        #expect(first.map(\.startsHolding) == [false, false, false, true] + Array(repeating: false, count: 6))
        let next = b.allow(now: 6)
        #expect(next.write && !next.startsHolding && next.heldBack == 7)
        #expect(b.allow(now: 6.1).heldBack == 0)
    }

    @Test func occasionalNotesAllPass() {
        var b = NoteBurst(limit: 2, window: 1)
        for i in 0..<10 {
            let r = b.allow(now: Double(i) * 2)
            #expect(r.write && !r.startsHolding && r.heldBack == 0)
        }
    }
}
