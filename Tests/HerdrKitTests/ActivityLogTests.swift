import Foundation
import Testing
@testable import HerdrKit

@Suite struct ActivityLogTests {
    typealias Counts = ActivityLog.Counts

    @Test func tellsWhoWroteTheContent() {
        let mine: Set<UInt64> = [100]
        func source(_ updatedMs: UInt64, src: String? = nil, sentMs: UInt64? = nil) -> ActivityLog.Source {
            ActivityLog.source(of: GlanceState(updatedMs: updatedMs, src: src, sentMs: sentMs), publishedUpdatedMs: mine)
        }
        #expect(source(100) == .app)
        #expect(source(200) == .push)
        #expect(source(100, src: "sum", sentMs: 1) == .relaySum)
        #expect(source(100, src: "mac", sentMs: 1) == .relayMac)
        #expect(source(100, src: "new", sentMs: 1) == .push)
    }

    @Test func everyVerdict() {
        let one = Counts(needsYou: 1, working: 2)
        let none = Counts(working: 3)
        #expect(ActivityLog.verdict(shown: one, truth: one, settled: true) == .agree)
        #expect(ActivityLog.verdict(shown: one, truth: none, settled: true) == .falseAlarm)
        #expect(ActivityLog.verdict(shown: none, truth: one, settled: true) == .missed)
        #expect(ActivityLog.verdict(shown: one, truth: Counts(needsYou: 2, working: 2), settled: true) == .countsDiffer)
        #expect(ActivityLog.verdict(shown: none, truth: Counts(working: 1), settled: true) == .countsDiffer)
        #expect(ActivityLog.verdict(shown: one, truth: none, settled: false) == .unsettled)
        #expect(ActivityLog.verdict(shown: one, truth: none, settled: true, unreachable: 1) == .partial)
        #expect(ActivityLog.verdict(shown: none, truth: one, settled: true, unreachable: 1) == .missed)
        #expect(ActivityLog.verdict(shown: one, truth: one, settled: true, unreachable: 1) == .agree)
    }

    @Test func ageCountsFromWhenAPushWasSent() {
        func shown(_ sentMs: UInt64?) -> ActivityLog.Shown {
            .init(state: GlanceState(updatedMs: 100, sentMs: sentMs), stale: false, activityState: "active", source: .push, trigger: .launch)
        }
        #expect(shown(nil).ageMs(nowMs: 1000) == 900)
        #expect(shown(700).ageMs(nowMs: 1000) == 300)
        #expect(shown(2000).ageMs(nowMs: 1000) == 0)
    }

    @Test func keepsTheNewestUpToTheCap() {
        var log = ActivityLog()
        for i in 0..<(ActivityLog.cap + 5) {
            log.append(.published(step: "start", counts: Counts(), updatedMs: UInt64(i)), atMs: UInt64(i))
        }
        #expect(log.entries.count == ActivityLog.cap)
        #expect(log.entries.first?.atMs == 5)
        #expect(ActivityLog(entries: log.entries + log.entries).entries.count == ActivityLog.cap)
    }

    @Test func aRunOfTheSameUpdateIsOneLine() {
        var log = ActivityLog()
        for ms: UInt64 in [1, 2, 3] {
            log.append(.published(step: "update", counts: Counts(working: 1), updatedMs: ms), atMs: ms)
        }
        log.append(.published(step: "update", counts: Counts(working: 2), updatedMs: 4), atMs: 4)
        #expect(log.entries.map(\.atMs) == [3, 4])
        // Folded away in the list, still known as the app's own.
        #expect(log.publishedUpdatedMs == [1, 2, 3, 4])
        log.removeEntries()
        #expect(log.entries.isEmpty)
        #expect(log.publishedUpdatedMs == [1, 2, 3, 4])
    }

    @Test func storeRoundTrips() throws {
        let suite = "activity-log-tests-" + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = ActivityLogStore(suiteName: suite)
        #expect(store.load() == ActivityLog())
        let shown = ActivityLog.Shown(state: GlanceState(needsYou: 1, updatedMs: 5, src: "sum", sentMs: 6),
                                      stale: true, activityState: "stale", source: .relaySum, trigger: .island)
        store.append(.shown(shown), atMs: 7)
        store.append(.truth(.init(counts: Counts(working: 1), machines: 2, unreachable: 1, settled: true, waitedMs: 900)), atMs: 8)
        store.append(.verdict(.init(result: .falseAlarm, shownAgeMs: 2, source: .relaySum)), atMs: 9)
        #expect(store.load().entries.map(\.atMs) == [7, 8, 9])
        #expect(store.load().entries.first?.event == .shown(shown))
        #expect(store.load().entries.last?.isFalseAlarm == true)
        store.clear()
        #expect(store.load().entries.isEmpty)
    }

    @Test func theActivitiesFoundRoundTrip() throws {
        let seen = [ActivityLog.Seen(activityID: "1111-AAAA-7F3C", state: "ended", ageMs: 5_280_000),
                    ActivityLog.Seen(activityID: "2222-BBBB-90D1", state: "active", ageMs: nil)]
        var log = ActivityLog()
        log.append(.activities(seen), atMs: 0)
        log.append(.activities([]), atMs: 1_000)
        let back = try JSONDecoder().decode(ActivityLog.self, from: JSONEncoder().encode(log))
        #expect(back == log)
        #expect(back.text(timeZone: TimeZone(identifier: "UTC")!).split(separator: "\n") == [
            "01-01 00:00:01  activities: 0",
            "01-01 00:00:00  activities: 2 (7F3C ended, 88m old; 90D1 active, age unknown)",
        ])
    }

    @Test func holdsCountsNeverTheQuestion() throws {
        let state = GlanceState(needsYou: 1, top: "secret-agent: Allow Bash?", updatedMs: 5)
        var log = ActivityLog()
        log.append(.shown(.init(state: state, stale: false, activityState: "active", source: .app, trigger: .launch)), atMs: 6)
        log.append(.published(step: "update", counts: Counts(state), updatedMs: 5), atMs: 7)
        #expect(!log.text().contains("secret-agent"))
        #expect(!String(decoding: try JSONEncoder().encode(log), as: UTF8.self).contains("secret-agent"))
    }

    @Test func textIsNewestFirstAndMarksFalseAlarms() {
        var log = ActivityLog()
        log.append(.published(step: "start", counts: Counts(needsYou: 1), updatedMs: 0), atMs: 0)
        log.append(.verdict(.init(result: .falseAlarm, shownAgeMs: 240_000, source: .relaySum)), atMs: 61_000)
        let lines = log.text(timeZone: TimeZone(identifier: "UTC")!).split(separator: "\n")
        #expect(lines == ["01-01 00:01:01  verdict: FALSE ALARM (relaySum, shown data 240s old)",
                          "01-01 00:00:00  published start: needs 1, working 0, done 0"])
    }

    @Test func aTapThatArrivesLateMarksTheShownEntry() {
        let state = GlanceState(needsYou: 1, updatedMs: 5)
        var log = ActivityLog()
        let early = log.tagIslandTap(nowMs: 10)
        #expect(!early)
        log.append(.shown(.init(state: state, stale: false, activityState: "active", source: .push, trigger: .foreground)), atMs: 1000)
        #expect(log.alreadyShown(state))
        #expect(!log.alreadyShown(GlanceState(needsYou: 1, updatedMs: 6)))
        let late = log.tagIslandTap(nowMs: 60_000)
        #expect(!late)
        let soon = log.tagIslandTap(nowMs: 1500)
        #expect(soon)
        guard case .shown(let shown) = log.entries[0].event else { Issue.record("not shown"); return }
        #expect(shown.trigger == .island)
    }
}
