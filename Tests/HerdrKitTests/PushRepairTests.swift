import Foundation
import Testing
@testable import HerdrKit

@Suite struct PushRepairTests {
    let minute: UInt64 = 60_000
    let day: UInt64 = 24 * 3600 * 1000
    let now: UInt64 = 1_800_000_000_000

    /// An alert two days ago: the baseline most evidence has (the extension logged one once).
    private var old: UInt64 { now - 2 * day }

    private func evidence(waiting: [PushRepair.Waiting] = [], lastAlert: UInt64?? = .none, awayFrom: UInt64? = nil,
                          backAt: UInt64? = nil, dead: Bool = false) -> PushRepair.Evidence {
        .init(relaySaysDead: dead, waiting: waiting, lastAlertMs: lastAlert ?? old, awayFromMs: awayFrom, backAtMs: backAt ?? now)
    }

    private func decide(_ e: PushRepair.Evidence, last: UInt64? = nil, lastDead: UInt64? = nil) -> PushRepair.Reason? {
        PushRepair.decide(e, lastRepairMs: last, lastDeadRepairMs: lastDead, nowMs: now)
    }

    // MARK: The relay says so

    @Test func theRelaySayingTheTokenIsDeadRepairs() {
        #expect(decide(evidence(dead: true)) == .relayReportedDead)
    }

    @Test func theRelaysWordHasItsOwnDailyLimitNotTheWeeklyOne() {
        let e = evidence(dead: true)
        // A missed-alert repair yesterday doesn't hold back the relay's word.
        #expect(decide(e, last: now - day / 2) == .relayReportedDead)
        #expect(decide(e, lastDead: now - day / 2) == nil)
        #expect(decide(e, lastDead: now - day) == .relayReportedDead)
        // A clock set back counts as "just repaired": no loop, a later visit catches up.
        #expect(decide(e, lastDead: now + day) == nil)
    }

    @Test func missedAlertsAtMostOnceAWeek() {
        let e = evidence(waiting: [.init(sinceMs: now - 20 * minute)], awayFrom: now - 60 * minute)
        #expect(decide(e, last: now - 6 * day) == nil)
        #expect(decide(e, last: now - 7 * day) == .missedAlerts)
        #expect(decide(e, last: now) == nil)
        // The relay's limit doesn't hold it back either.
        #expect(decide(e, lastDead: now) == .missedAlerts)
    }

    // MARK: Missed alerts

    @Test func anAgentWaitingWhileAwayWithNoAlertSinceRepairs() {
        let e = evidence(waiting: [.init(sinceMs: now - 20 * minute)], awayFrom: now - 60 * minute)
        #expect(decide(e) == .missedAlerts)
    }

    @Test func noBaselineCountsNothing() {
        // The first launch after this build: no alert logged yet, or no "went away" time yet.
        let waiting = [PushRepair.Waiting(sinceMs: now - 60 * minute)]
        #expect(!PushRepair.missed(evidence(waiting: waiting, lastAlert: .some(nil), awayFrom: now - 2 * 60 * minute)))
        #expect(!PushRepair.missed(evidence(waiting: waiting, awayFrom: nil)))
        #expect(!PushRepair.missed(evidence(waiting: waiting, lastAlert: .some(nil), awayFrom: nil)))
        #expect(decide(evidence(waiting: waiting, lastAlert: .some(nil), awayFrom: nil)) == nil)
    }

    @Test func anyAlertSinceItStartedWaitingMeansDeliveryWorks() {
        let since = now - 20 * minute
        #expect(!PushRepair.missed(evidence(waiting: [.init(sinceMs: since)], lastAlert: since + minute, awayFrom: now - 60 * minute)))
        #expect(!PushRepair.missed(evidence(waiting: [.init(sinceMs: since)], lastAlert: since, awayFrom: now - 60 * minute)))
        // With two waiting, an alert after the earlier one started is enough.
        let two = [PushRepair.Waiting(sinceMs: now - 40 * minute), .init(sinceMs: now - 20 * minute)]
        #expect(!PushRepair.missed(evidence(waiting: two, lastAlert: now - 30 * minute, awayFrom: now - 60 * minute)))
    }

    @Test func notLongEnoughIsNotMissed() {
        #expect(!PushRepair.missed(evidence(waiting: [.init(sinceMs: now - 14 * minute)], awayFrom: now - 60 * minute)))
        #expect(PushRepair.missed(evidence(waiting: [.init(sinceMs: now - 15 * minute)], awayFrom: now - 60 * minute)))
    }

    @Test func waitingThatStartedWhileThePhoneWasInFrontDoesNotCount() {
        // The Macs don't alert a phone that's in use; it went away only 10 minutes ago.
        #expect(!PushRepair.missed(evidence(waiting: [.init(sinceMs: now - 60 * minute)], awayFrom: now - 10 * minute)))
    }

    @Test func onlyTheTimeAwayCounts() {
        // Waiting since 20 minutes ago, but the phone came back 10 minutes after that: 10 minutes away.
        let e = evidence(waiting: [.init(sinceMs: now - 20 * minute)], awayFrom: now - 60 * minute, backAt: now - 10 * minute)
        #expect(!PushRepair.missed(e))
        // A wait that started after it came back says nothing about alerts.
        #expect(!PushRepair.missed(evidence(waiting: [.init(sinceMs: now - minute)], awayFrom: now - 60 * minute, backAt: now - 30 * minute)))
    }

    @Test func agentsNoMacWouldAlertAboutDontCount() {
        let e = evidence(waiting: [.init(sinceMs: now - 30 * minute, alertsExpected: false)], awayFrom: now - 60 * minute)
        #expect(!PushRepair.missed(e))
        #expect(decide(e) == nil)
    }

    @Test func nothingWaitingIsNothingMissed() {
        #expect(decide(evidence(awayFrom: now - day)) == nil)
    }

    // MARK: Which rows a Mac alerts about

    private func item(_ attention: Attention, muted: Bool = false, snoozed: Bool = false, parked: Bool = false) -> AttentionItem {
        AttentionItem(terminal: Terminal(address: "t1", cwd: "/"), attention: attention, status: nil, blocked: nil, unread: false,
                      snoozedUntil: snoozed ? Date() : nil, muted: muted, parkedAt: parked ? Date() : nil)
    }

    @Test func onlyRowsNeedingYouThatAMacWouldAlertAbout() {
        #expect(PushRepair.alertExpected(item(.needsYou), status: nil))
        #expect(PushRepair.alertExpected(item(.needsYou), status: .init(okMs: 1)))
        #expect(PushRepair.alertExpected(item(.needsYou), status: .init(error: .refused)))
        #expect(!PushRepair.alertExpected(item(.working), status: nil))
        #expect(!PushRepair.alertExpected(item(.doneUnseen), status: nil))
        #expect(!PushRepair.alertExpected(item(.needsYou, muted: true), status: nil))
        #expect(!PushRepair.alertExpected(item(.needsYou, snoozed: true), status: nil))
        #expect(!PushRepair.alertExpected(item(.needsYou, parked: true), status: nil))
        let off = PushRepair.alertExpected(item(.needsYou), status: PushStatus.Entry(off: true))
        let removed = PushRepair.alertExpected(item(.needsYou), status: PushStatus.Entry(removed: true))
        let noRoute = PushRepair.alertExpected(item(.needsYou), status: PushStatus.Entry(error: .noRoute))
        #expect(!off)
        #expect(!removed)
        #expect(!noRoute)
    }

    // MARK: The extension's alert log

    @Test func theAlertLogKeepsTheLatestTime() throws {
        let suite = "PushRepairTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = PushRepair.AlertLog(defaults: defaults)
        #expect(log.lastMs == nil)
        log.record(nowMs: now)
        #expect(log.lastMs == now)
        log.record(nowMs: now - minute) // a clock set back never moves it backwards
        #expect(log.lastMs == now)
        log.record(nowMs: now + minute)
        #expect(PushRepair.AlertLog(defaults: defaults).lastMs == now + minute)
    }

    // MARK: The wire and the plan

    @Test func theRelaysDeadFlagIsRead() throws {
        let response = HTTPURLResponse(url: URL(string: "https://relay.test")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        let dead = try PushRelay.parseUpdated(Data(#"{"apns_token_dead":true}"#.utf8), response)
        #expect(dead.apnsTokenDead == true)
        let fine = try PushRelay.parseUpdated(Data("{}".utf8), response)
        #expect(fine.apnsTokenDead == nil)
        let renewed = try PushRelay.parseUpdated(Data(#"{"renewed":{"a":true},"expires_ms":{"a":5},"apns_token_dead":true}"#.utf8), response)
        #expect(renewed.renewed == ["a": true] && renewed.apnsTokenDead == true)
    }

    @Test func aRepairResendsTheSameAPNsToken() {
        let url = URL(string: "https://relay.test")!
        let stored = RelayState(url: url.absoluteString, deviceID: "d", sendToken: "s", keyID: "k", environment: "sandbox",
                                apnsToken: "aa", lastSyncMs: now)
        #expect(RelayPlan.step(stored: stored, url: url, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now) == .none)
        #expect(RelayPlan.step(stored: stored, url: url, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now,
                               resendAPNs: true) == .update(apnsToken: "aa", activityToken: .unchanged))
        // Not registered: registering sends the token anyway.
        #expect(RelayPlan.step(stored: nil, url: url, environment: "sandbox", apnsToken: "aa", activityToken: nil, nowMs: now,
                               resendAPNs: true) == .register)
    }
}

@Suite struct PushRepairAttemptTests {
    // (Mutating calls can't go inside #expect: each result is taken first.)
    @Test func oneAtATimeThenRecordedWhenSent() {
        var attempt = PushRepair.Attempt()
        let first = attempt.start(.missedAlerts)
        // Another while it's pending is skipped (the app logs it).
        let second = attempt.start(.relayReportedDead)
        #expect(first && !second)
        #expect(attempt.pending == .missedAlerts)
        let sent = attempt.sent()
        #expect(sent == .missedAlerts)
        #expect(attempt.pending == nil)
        // Nothing pending: a later successful send records nothing.
        let again = attempt.sent()
        #expect(again == nil)
    }

    @Test func aFailedSendNeverLeavesItStuck() {
        var attempt = PushRepair.Attempt()
        _ = attempt.start(.relayReportedDead)
        let dropped = attempt.failed()
        #expect(dropped == .relayReportedDead)
        // The relay's next apns_token_dead can start a repair again, and it records when sent.
        let restarted = attempt.start(.relayReportedDead)
        let sent = attempt.sent()
        let nothing = attempt.failed()
        #expect(restarted && sent == .relayReportedDead && nothing == nil)
    }
}
