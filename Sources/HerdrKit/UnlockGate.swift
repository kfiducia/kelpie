import Foundation

/// When the phone asks for Face ID again, and when it shows what went wrong: the decisions
/// `AppModel` used to make inline with three loose flags. A value type with no UIKit in it, so the
/// timing edge cases can be tested (`UnlockGateTests`); `AppModel` only reports what happened and
/// does what it is told.
///
/// Nothing here opens or deletes a key. It only chooses between asking Face ID again and staying
/// locked, and between showing an alert now, later or never.
public struct UnlockGate: Equatable, Sendable {
    /// A pass skipped Face ID because the app was covered or still coming forward, or iOS (not the
    /// person) cancelled the prompt while the app wasn't active: the next `.active` asks.
    public private(set) var unlockWhenFront = false
    /// A re-ask has been spent this visit. At most one, so something that keeps cancelling the
    /// prompt (a call banner) can't turn the sheet's own inactive -> active into a loop of prompts.
    public private(set) var reaskedThisVisit = false
    /// An unlock failure that arrived while the app wasn't active: shown when the scene comes back
    /// to `.active` within this visit, dropped if the app went to the background.
    public private(set) var pendingError: String?

    public init() {}

    /// What the scene coming back to `.active` (while already counted as active) should do.
    public enum SceneAction: Equatable, Sendable {
        case nothing
        /// Run the connect pass, which asks Face ID.
        case askNow
        /// Show this failure now.
        case show(String)
    }

    /// The scene became `.active` while the app already was: Face ID's own sheet closing, or an
    /// alert or Control Center going away. `unlocked`: the visit already holds the key.
    public mutating func sceneBecameActive(unlocked: Bool) -> SceneAction {
        if unlockWhenFront, !unlocked {
            // A fresh prompt is about to answer: a held alert would only contradict it.
            unlockWhenFront = false
            pendingError = nil
            reaskedThisVisit = true
            return .askNow
        }
        if let pending = pendingError {
            pendingError = nil
            return .show(pending)
        }
        return .nothing
    }

    /// A pass found the app not in front and skipped Face ID. If the app is only covered, the next
    /// `.active` asks, unless this visit's one re-ask is spent.
    public mutating func skippedNotFrontmost() {
        if !reaskedThisVisit { unlockWhenFront = true }
    }

    /// Face ID is about to be asked. This prompt is the newer answer: a failure held from an earlier
    /// one is stale, and nothing is waiting for the scene any more.
    public mutating func promptStarting() {
        unlockWhenFront = false
        pendingError = nil
    }

    /// What to do about a prompt that failed.
    public struct Outcome: Equatable, Sendable {
        /// Run the pass once more straight away (iOS interrupted the prompt, and the scene's
        /// `.active` had already come and gone).
        public var askAgainNow: Bool
        /// An alert to show now.
        public var show: String?
    }

    /// The prompt failed with `error`. `message` is what `UnlockFailure` would say (nil for a
    /// cancel), `appActive` whether the app is in front right now.
    public mutating func promptFailed(_ error: Error, message: String?, appActive: Bool) -> Outcome {
        var outcome = Outcome(askAgainNow: false, show: nil)
        // iOS stopped the prompt (an alert came over it): ask again, once a visit. Never for the
        // person's own cancel, or a dismissed prompt would come straight back. Not active yet: the
        // next `.active` asks. Already active: that `.active` has been and gone, so ask now.
        if UnlockFailure.interruptedByIOS(error), !reaskedThisVisit {
            if appActive {
                reaskedThisVisit = true
                outcome.askAgainNow = true
            } else {
                unlockWhenFront = true
            }
        }
        guard let message else { return outcome }
        if appActive {
            outcome.show = message
        } else {
            // iOS cancels the prompt as the app resigns, before the background is known: hold the
            // alert for the scene coming back, and drop it if the app went away instead.
            pendingError = message
        }
        return outcome
    }

    /// The app went to the background: the next visit asks afresh, with nothing carried over.
    public mutating func wentToBackground() {
        self = UnlockGate()
    }
}
