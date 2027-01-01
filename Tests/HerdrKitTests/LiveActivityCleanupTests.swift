import Foundation
import Testing
@testable import HerdrKit

@Suite struct LiveActivityCleanupTests {
    typealias Item = LiveActivityCleanup.Item

    @Test func endedBesideActiveIsDismissed() {
        let items = [Item(id: "old", phase: .ended, ageMs: 5_000), Item(id: "new", phase: .active, ageMs: 100)]
        #expect(LiveActivityCleanup.plan(items, watched: nil) == LiveActivityCleanup(keep: "new", dismiss: ["old"]))
        // Even when the ended one is the watched one.
        #expect(LiveActivityCleanup.plan(items, watched: "old") == LiveActivityCleanup(keep: "new", dismiss: ["old"]))
    }

    @Test func twoActiveKeepsTheWatched() {
        let items = [Item(id: "a", phase: .stale, ageMs: 9_000), Item(id: "b", phase: .active, ageMs: 100)]
        #expect(LiveActivityCleanup.plan(items, watched: "a") == LiveActivityCleanup(keep: "a", dismiss: ["b"]))
    }

    @Test func noneWatchedKeepsTheNewest() {
        let items = [Item(id: "a", phase: .active, ageMs: 100), Item(id: "b", phase: .active, ageMs: 9_000),
                     Item(id: "c", phase: .active, ageMs: nil)]
        #expect(LiveActivityCleanup.plan(items, watched: nil) == LiveActivityCleanup(keep: "a", dismiss: ["b", "c"]))
        let unknown = [Item(id: "a", phase: .active, ageMs: nil), Item(id: "b", phase: .active, ageMs: nil)]
        #expect(LiveActivityCleanup.plan(unknown, watched: nil) == LiveActivityCleanup(keep: "b", dismiss: ["a"]))
    }

    @Test func onlyEndedIsDismissedThenOneMayStart() {
        let items = [Item(id: "a", phase: .ended, ageMs: nil), Item(id: "b", phase: .dismissed, ageMs: nil)]
        let plan = LiveActivityCleanup.plan(items, watched: "a")
        #expect(plan == LiveActivityCleanup(keep: nil, dismiss: ["a"]))
        #expect(LiveActivityPlan.step(enabled: true, state: GlanceState(working: 1), running: plan.keep != nil,
                                      canStart: true) == .start)
    }

    @Test func renewsFromSevenAndAHalfHours() {
        let limit: UInt64 = 27_000_000
        #expect(LiveActivityPlan.renewAfterMs == limit)
        func step(_ age: UInt64?, state: GlanceState = GlanceState(working: 1), canStart: Bool = true) -> LiveActivityPlan.Step {
            LiveActivityPlan.step(enabled: true, state: state, running: true, canStart: canStart, ageMs: age)
        }
        #expect(step(limit - 1) == .update)
        #expect(step(limit) == .renew)
        #expect(step(nil) == .update)
        #expect(step(limit, canStart: false) == .update)
        #expect(step(limit, state: GlanceState()) == .end)
    }

    @Test func startTimesByID() {
        let suite = "test.activityStarts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)
        defer { defaults?.removePersistentDomain(forName: suite) }
        let starts = LiveActivityStarts(defaults: defaults)
        #expect(starts.ageMs("a", nowMs: 10) == nil)
        starts.record("a", atMs: 1_000, existing: [])
        #expect(starts.ageMs("a", nowMs: 1_500) == 500)
        #expect(starts.ageMs("a", nowMs: 500) == 0)
        // An id the system no longer has is forgotten at the next start.
        starts.record("b", atMs: 2_000, existing: ["b"])
        #expect(starts.ageMs("a", nowMs: 3_000) == nil)
        #expect(starts.ageMs("b", nowMs: 3_000) == 1_000)
    }
}
