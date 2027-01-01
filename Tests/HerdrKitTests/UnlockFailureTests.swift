import CryptoKit
import Foundation
import LocalAuthentication
import Testing

@testable import HerdrKit

/// What the phone is allowed to claim when its key won't open.
///
/// `docs/notes/phone-key-unlock.md` holds the phone log these came from: three passing refusals
/// (an enclave that wouldn't honour a session `LAContext` had accepted) were each reported as
/// "Face ID changed since it was made", and that sentence tells the person to delete their only
/// login key and re-authorize every machine. So the split between a cancel, a retry and a loss is
/// worth pinning down in tests, including the two errors the log actually contains.
@Suite struct UnlockFailureTests {
    /// iOS's own error, as the log writes it: domain and code are all the phone carries, and the
    /// app's whole classification turns on `as? LAError` bridging exactly that pair.
    private func faceID(_ code: LAError.Code, _ words: String = "") -> NSError {
        NSError(domain: "com.apple.LocalAuthentication", code: code.rawValue,
                userInfo: [NSLocalizedDescriptionKey: words])
    }

    /// iOS's own domain and code for refusing the prompt, copied from the log line
    /// `Code=-1004 "Caller is not running foreground."`. Nothing is wrong with the key, and the
    /// person is in the middle of something: a background pass must stay quiet.
    @Test func refusedPromptSaysNothing() {
        let failure = UnlockFailure.of(faceID(.notInteractive, "User interaction required."))
        #expect(failure == .canceled, "notInteractive is a refusal to prompt, not a problem with the key")
        #expect(failure.message == nil)
    }

    /// The other ways Face ID declines without a word: the person, iOS when the app moves away, or
    /// the fallback being tapped. The badge offers to unlock again instead of an alert.
    @Test func cancelsStayQuiet() {
        for code in [LAError.Code.userCancel, .systemCancel, .appCancel, .userFallback, .notInteractive] {
            #expect(UnlockFailure.of(faceID(code)) == .canceled, "\(code.rawValue)")
        }
        #expect(UnlockFailure.canceled.message == nil)
    }

    /// Too many misses is its own answer, with its own advice: the passcode, then the badge.
    @Test func lockoutAsksForThePasscode() {
        let failure = UnlockFailure.of(faceID(.biometryLockout))
        #expect(failure == .lockedOut)
        #expect(failure.message?.contains("passcode") == true)
    }

    /// A key the store has given up on: the advice is right, but it goes with what was measured,
    /// so a recurring alert can be read on the phone instead of only from the Mac.
    @Test func lostKeyCarriesWhatItMeasured() {
        let failure = UnlockFailure.keyLost("the enclave refused this Face ID: NSOSStatusErrorDomain/-25293")
        let message = failure.message
        #expect(message?.contains("NSOSStatusErrorDomain/-25293") == true)
        #expect(message?.contains("Make a new one") == true)
        // The old sentence named a cause the app had never measured. It still must not.
        #expect(message?.contains("can't be opened any more") == false)
    }

    /// Face ID agreed and the enclave still refused once. `KeyStore` asks again before it calls
    /// that a loss, and this is what the person sees if the second try fails for another reason:
    /// an invitation to try again, never a suggestion to throw the key away.
    @Test func passingRefusalIsOnlyRetried() {
        let failure = UnlockFailure.of(KeyOpenFailure(lost: false, detail: "the enclave refused this Face ID: NSOSStatusErrorDomain/-25293"))
        guard case .other(let words) = failure else { Issue.record("expected .other, got \(failure)"); return }
        #expect(words.contains("just now"))
        #expect(words.contains("Make a new") == false)
        #expect(failure.message?.contains("Tap Locked to try again") == true)
    }

    /// A missing Keychain item is a lost key (there is nothing to retry); the Keychain being busy
    /// is not. Only the first is worth an alert that ends in a new key.
    @Test func onlyAMissingKeyIsGone() {
        #expect(UnlockFailure.of(KeyOpenFailure(lost: true, detail: "missing")) == .keyLost("missing"))
        #expect(UnlockFailure.of(KeyOpenFailure(lost: false, detail: "Keychain -25308")) != .canceled)
    }

    /// Every CryptoKit and Secure Enclave failure arrives as a bare `NSError`, so the type names
    /// nothing: domain and code are what tell the enclave refusing a session from a stored key
    /// that no longer matches its wrapper, and they have to survive into the alert and the log.
    @Test func detailNamesTheDomainAndCode() {
        let enclave = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
        #expect(KeyOpenFailure.detail(enclave) == "NSOSStatusErrorDomain/-25293")
        let face = faceID(.notInteractive)
        #expect(KeyOpenFailure.detail(face) == "com.apple.LocalAuthentication/-1004")
    }

    /// Nothing is measured yet, so nothing earns the delete-your-key alert: `-25293` twice, the
    /// likely candidate, is `repeated` (restart first, then maybe a new key), like any other code.
    @Test func nothingIsLostUntilACodeIsMeasured() {
        #expect(KeyOpenFailure.measuredLost.isEmpty, "add a code only from device check 3")
        let authFailed = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
        let twice = KeyOpenFailure.enclaveRefused(authFailed, after: KeyOpenFailure.enclaveRefused(authFailed, after: nil))
        #expect(twice.lost == false)
        #expect(twice.repeated == true)
        #expect(UnlockFailure.of(twice) == .keyMaybeLost(twice.detail))
    }

    /// The enclave's refusal is never a loss on the first try. On the second it is a loss only
    /// when it repeats the first and the code is one measured to mean an orphaned key; any other
    /// repeated code (not a "not now") is `repeated`: said as possibly a dead key, with a restart
    /// first, never "make a new one" outright. (With a measured code supplied, as check 3 will.)
    @Test func onlyAMeasuredRefusalTwiceIsALoss() {
        let authFailed = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
        let interaction = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        let token = NSError(domain: "CryptoTokenKit", code: -3)
        let la = faceID(.notInteractive)
        let measured: Set = ["NSOSStatusErrorDomain/-25293"]
        func once(_ a: NSError, after first: KeyOpenFailure?) -> KeyOpenFailure {
            KeyOpenFailure.enclaveRefused(a, after: first, measuredLost: measured)
        }
        func twice(_ a: NSError, _ b: NSError) -> KeyOpenFailure { once(b, after: once(a, after: nil)) }
        #expect(once(authFailed, after: nil).lost == false)
        #expect(twice(authFailed, authFailed).lost == true)
        #expect(twice(authFailed, authFailed).repeated == false)
        #expect(twice(token, token).lost == false, "an unmeasured code never earns the destructive advice")
        #expect(twice(token, token).repeated == true, "but repeated, it isn't hidden either")
        let maybe = UnlockFailure.of(twice(token, token)).message ?? ""
        #expect(maybe.contains("Restart the phone"))
        #expect(maybe.contains("CryptoTokenKit/-3"))
        #expect(maybe.contains("Tap Locked to try again") == false)
        #expect(twice(interaction, interaction).lost == false, "the phone locked: not now")
        #expect(twice(interaction, interaction).repeated == false)
        #expect(twice(la, la).lost == false, "a LocalAuthentication answer says nothing about the key")
        #expect(twice(la, la).repeated == false)
        #expect(twice(interaction, authFailed).lost == false, "two different answers don't add up to lost")
        #expect(twice(token, authFailed).repeated == false)
        // The first try failed somewhere other than the enclave: nothing to compare with.
        #expect(once(authFailed, after: KeyOpenFailure(lost: false, detail: "Keychain -25308")).lost == false)
        // The same refusal with different errors wrapped under it is still the same refusal, and
        // a wrapped measured code still matches; the log keeps the whole chain.
        func wrapping(_ code: Int) -> NSError {
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed),
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: "CryptoTokenKit", code: code)])
        }
        let wrappedTwice = twice(wrapping(-3), wrapping(-7))
        #expect(wrappedTwice.lost == true)
        #expect(wrappedTwice.detail.contains("(CryptoTokenKit/-7)"))
        // One wrapper over a "not now" on either try: that try measured nothing, so no repeat.
        let tokenOver = { (inner: Int) in
            NSError(domain: "CryptoTokenKit", code: -3,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: inner)])
        }
        let locked = Int(errSecInteractionNotAllowed), refused = Int(errSecAuthFailed)
        #expect(twice(tokenOver(locked), tokenOver(refused)).repeated == false, "first try was the phone locked")
        #expect(twice(tokenOver(refused), tokenOver(locked)).repeated == false, "second try was the phone locked")
        #expect(twice(tokenOver(refused), tokenOver(refused)).repeated == true)
        let lost = twice(authFailed, authFailed)
        #expect(lost.detail == "the enclave refused this Face ID: NSOSStatusErrorDomain/-25293")
        #expect(UnlockFailure.of(lost) == .keyLost(lost.detail))
        // Twice refused for a passing reason: try again, never "make a new one".
        #expect(UnlockFailure.of(twice(interaction, interaction)).message?.contains("Make a new") == false)
    }

    /// A wrapper names what it wraps: CryptoKit's `underlyingCoreCryptoError` bridges to a case
    /// number alone, so two different statuses under it must not read as the same refusal, and a
    /// "not now" status inside it (or under `NSUnderlyingErrorKey`) is still "not now".
    @Test func wrappedErrorsKeepTheirCause() {
        let one = CryptoKitError.underlyingCoreCryptoError(error: -7)
        let other = CryptoKitError.underlyingCoreCryptoError(error: -9)
        #expect(KeyOpenFailure.detail(one) != KeyOpenFailure.detail(other))
        #expect(KeyOpenFailure.enclaveRefused(other, after: KeyOpenFailure.enclaveRefused(one, after: nil)).repeated == false)
        let lockedInside = CryptoKitError.underlyingCoreCryptoError(error: Int32(errSecInteractionNotAllowed))
        #expect(KeyOpenFailure.notNow(lockedInside))
        let wrapped = NSError(domain: "CryptoTokenKit", code: -3, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)),
        ])
        #expect(KeyOpenFailure.notNow(wrapped))
        #expect(KeyOpenFailure.detail(wrapped) == "CryptoTokenKit/-3 (NSOSStatusErrorDomain/-25308)")
    }

    /// Only iOS stopping the prompt is worth asking again for on the next `.active`: the person's
    /// own cancel must never bring the prompt straight back.
    @Test func onlyIOSInterruptionsAskAgain() {
        for code in [LAError.Code.notInteractive, .systemCancel, .appCancel] {
            #expect(UnlockFailure.interruptedByIOS(faceID(code)), "\(code.rawValue)")
        }
        for code in [LAError.Code.userCancel, .userFallback, .authenticationFailed, .biometryLockout] {
            #expect(!UnlockFailure.interruptedByIOS(faceID(code)), "\(code.rawValue)")
        }
        #expect(!UnlockFailure.interruptedByIOS(KeyOpenFailure(lost: false, detail: "x")))
    }

    /// The retry's prompt refused or dismissed by iOS measured nothing, so the first refusal is
    /// what's reported: an alert that offers to try again, not a silent "Locked" that would hide a
    /// truly orphaned key on every visit. The person's own answers pass through as theirs.
    @Test func aRetryIOSRefusedKeepsTheFirstAnswer() {
        let refusal = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
        let first = KeyOpenFailure.enclaveRefused(refusal, after: nil)
        for code in [LAError.Code.notInteractive, .systemCancel, .appCancel] {
            let reported = KeyOpenFailure.afterRetry(first: first, retryError: faceID(code))
            #expect(reported as? KeyOpenFailure == first, "\(code.rawValue)")
            #expect(UnlockFailure.of(reported).message != nil, "\(code.rawValue) must not be silent")
        }
        // The person dismissing the retry's prompt measured nothing either: still told, never silent.
        let cancelled = KeyOpenFailure.afterRetry(first: first, retryError: faceID(.userCancel))
        #expect(cancelled as? KeyOpenFailure == first)
        #expect(UnlockFailure.of(cancelled).message != nil)
        #expect(UnlockFailure.of(cancelled) != .keyLost("") && UnlockFailure.of(cancelled).message?.contains("won't open any more") == false)
        for code in [LAError.Code.biometryLockout, .authenticationFailed] {
            let reported = KeyOpenFailure.afterRetry(first: first, retryError: faceID(code))
            #expect((reported as NSError).code == code.rawValue, "\(code.rawValue)")
        }
        // A second enclave answer (lost or not) is the retry's own measurement and stands.
        let second = KeyOpenFailure.enclaveRefused(refusal, after: first)
        #expect(KeyOpenFailure.afterRetry(first: first, retryError: second) as? KeyOpenFailure == second)
    }

    /// The detail has to be safe to write down: it goes into `Diagnostics`, which is copied off the
    /// phone and into issues (threat model invariant 8). Codes only, never key material.
    @Test func detailIsShortAndCarriesNothing() {
        let detail = KeyOpenFailure.detail(NSError(domain: NSOSStatusErrorDomain, code: -25293))
        #expect(detail.count < 60)
        #expect(!detail.contains("kelpie"))
    }
}
