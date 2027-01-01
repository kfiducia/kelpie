import Foundation
import LocalAuthentication
import Testing

@testable import HerdrKit

/// The timing decisions around asking Face ID again, which five review rounds of the first
/// version kept finding edge cases in. Each test is one sequence of events the phone can produce.
@Suite struct UnlockGateTests {
    private func faceID(_ code: LAError.Code) -> NSError {
        NSError(domain: "com.apple.LocalAuthentication", code: code.rawValue)
    }

    @Test func skippedWhileCoveredAsksWhenTheSceneComesBack() {
        var gate = UnlockGate()
        gate.skippedNotFrontmost()
        #expect(gate.sceneBecameActive(unlocked: false) == .askNow)
        // Spent: the next .active does not ask again.
        #expect(gate.sceneBecameActive(unlocked: false) == .nothing)
    }

    @Test func nothingToAskOnceUnlocked() {
        var gate = UnlockGate()
        gate.skippedNotFrontmost()
        #expect(gate.sceneBecameActive(unlocked: true) == .nothing)
    }

    @Test func iOSInterruptionBeforeActiveWaitsForActive() {
        var gate = UnlockGate()
        let out = gate.promptFailed(faceID(.systemCancel), message: nil, appActive: false)
        #expect(out == .init(askAgainNow: false, show: nil))
        #expect(gate.unlockWhenFront)
        #expect(gate.sceneBecameActive(unlocked: false) == .askNow)
    }

    @Test func iOSInterruptionAfterActiveAsksAtOnce() {
        var gate = UnlockGate()
        let out = gate.promptFailed(faceID(.appCancel), message: nil, appActive: true)
        #expect(out.askAgainNow)
        #expect(!gate.unlockWhenFront)
        #expect(gate.reaskedThisVisit)
    }

    @Test func thePersonsCancelNeverAsksAgain() {
        for active in [true, false] {
            var gate = UnlockGate()
            let out = gate.promptFailed(faceID(.userCancel), message: nil, appActive: active)
            #expect(!out.askAgainNow)
            #expect(!gate.unlockWhenFront)
            #expect(gate.sceneBecameActive(unlocked: false) == .nothing)
        }
    }

    @Test func oneReaskAVisit() {
        var gate = UnlockGate()
        #expect(gate.promptFailed(faceID(.systemCancel), message: nil, appActive: true).askAgainNow)
        // A banner cancels the second prompt too: no third.
        #expect(!gate.promptFailed(faceID(.systemCancel), message: nil, appActive: true).askAgainNow)
        #expect(!gate.promptFailed(faceID(.systemCancel), message: nil, appActive: false).askAgainNow)
        #expect(!gate.unlockWhenFront)
        // A pass skipped as not frontmost no longer arms a re-ask either.
        gate.skippedNotFrontmost()
        #expect(!gate.unlockWhenFront)
    }

    @Test func aNewVisitGetsItsReaskBack() {
        var gate = UnlockGate()
        _ = gate.promptFailed(faceID(.systemCancel), message: nil, appActive: true)
        gate.wentToBackground()
        #expect(gate.promptFailed(faceID(.systemCancel), message: nil, appActive: true).askAgainNow)
    }

    @Test func anAlertIsShownNowWhenActiveAndHeldWhenNot() {
        var gate = UnlockGate()
        #expect(gate.promptFailed(faceID(.biometryLockout), message: "locked", appActive: true).show == "locked")
        #expect(gate.pendingError == nil)

        let held = gate.promptFailed(faceID(.biometryLockout), message: "locked", appActive: false)
        #expect(held.show == nil)
        #expect(gate.sceneBecameActive(unlocked: false) == .show("locked"))
        #expect(gate.sceneBecameActive(unlocked: false) == .nothing, "shown once")
    }

    @Test func aHeldAlertIsDroppedOnBackground() {
        var gate = UnlockGate()
        _ = gate.promptFailed(faceID(.biometryLockout), message: "locked", appActive: false)
        gate.wentToBackground()
        #expect(gate.sceneBecameActive(unlocked: false) == .nothing)
    }

    @Test func aFreshPromptDropsAHeldAlert() {
        var gate = UnlockGate()
        _ = gate.promptFailed(faceID(.biometryLockout), message: "locked", appActive: false)
        gate.promptStarting()
        #expect(gate.pendingError == nil)
        #expect(gate.sceneBecameActive(unlocked: false) == .nothing)
    }

    @Test func aReaskDropsTheHeldAlertItReplaces() {
        var gate = UnlockGate()
        gate.skippedNotFrontmost()
        _ = gate.promptFailed(faceID(.biometryLockout), message: "locked", appActive: false)
        #expect(gate.sceneBecameActive(unlocked: false) == .askNow)
        #expect(gate.pendingError == nil)
    }

    @Test func aPromptStartingDisarmsTheReask() {
        var gate = UnlockGate()
        gate.skippedNotFrontmost()
        gate.promptStarting()
        #expect(gate.sceneBecameActive(unlocked: false) == .nothing)
    }
}
