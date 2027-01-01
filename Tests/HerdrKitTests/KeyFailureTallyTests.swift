import Foundation
import Testing

@testable import HerdrKit

@Suite struct KeyFailureTallyTests {
    private let passing = KeyOpenFailure(lost: false, detail: "Keychain -25308")

    @Test func belowTheThresholdNothingChanges() {
        var tally = KeyFailureTally()
        for visit in 1..<KeyFailureTally.threshold {
            #expect(tally.failed(passing, visit: visit) == passing)
        }
    }

    @Test func aStreakOfVisitsEscalatesToMaybeLost() {
        var tally = KeyFailureTally()
        var last = passing
        for visit in 1...KeyFailureTally.threshold { last = tally.failed(passing, visit: visit) }
        #expect(last.repeated && !last.lost)
        guard case .keyMaybeLost(let why) = UnlockFailure.of(last) else {
            Issue.record("expected the restart-first alert"); return
        }
        #expect(why.contains("Keychain -25308"))
    }

    @Test func manyPassesInOneVisitAreOneFailure() {
        var tally = KeyFailureTally()
        for _ in 0..<10 { #expect(tally.failed(passing, visit: 1) == passing) }
        #expect(tally.count == 1)
    }

    @Test func anOpenKeyEndsTheStreak() {
        var tally = KeyFailureTally(count: KeyFailureTally.threshold - 1)
        tally.opened()
        #expect(tally.failed(passing, visit: 1) == passing)
        #expect(tally.count == 1)
    }

    @Test func aStreakCarriesAcrossLaunches() {
        var tally = KeyFailureTally(count: KeyFailureTally.threshold - 1)
        #expect(tally.failed(passing, visit: 1).repeated)
    }

    @Test func escalationNeverCallsAKeyLost() {
        var tally = KeyFailureTally(count: 50)
        #expect(!tally.failed(passing, visit: 1).lost)
        // A failure already lost or repeated is left as it was.
        let gone = KeyOpenFailure(lost: true, detail: "missing")
        #expect(tally.failed(gone, visit: 2) == gone)
    }

    @Test func aNegativeSavedCountIsZero() {
        #expect(KeyFailureTally(count: -4).count == 0)
    }
}
