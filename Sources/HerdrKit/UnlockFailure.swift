import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Why unlocking the phone's key didn't work, and so what to say. A cancelled Face ID (the
/// person, or iOS when the app moves away) says nothing about the key, and neither does a key
/// that won't open at the first try: `KeyStore` asks for Face ID again before it believes a key
/// is gone, because the enclave refuses a session `LAContext` was happy with. Only a key that
/// still won't open right after a Face ID of its own is gone for good.
public enum UnlockFailure: Equatable, Sendable {
    /// Cancelled or dismissed: nothing wrong. Stay locked until asked again.
    case canceled
    /// Too many failed tries: the phone wants its passcode first.
    case lockedOut
    /// Face ID isn't set up or available on this phone.
    case unavailable
    /// Face ID said yes and the key still wouldn't open, twice for a session refusal and once for
    /// a stored key that no longer matches its wrapper. `why` says which step said no, and the
    /// domain and code behind it: the person can't be told to delete their only good key without
    /// the sentence naming what was actually measured.
    case keyLost(String)
    /// The same refusal twice with a code not measured to mean a lost key: maybe stuck, maybe
    /// gone. Restart first, and a new key only if it keeps happening.
    case keyMaybeLost(String)
    /// Anything else, with its words.
    case other(String)

    /// From an error thrown while unlocking. Face ID's own errors are `LAError`s; anything after
    /// Face ID said yes comes wrapped in `KeyOpenFailure`, saying whether the key is really gone.
    /// An unknown error is never called a lost key: following that advice deletes a good one.
    public static func of(_ error: Error) -> UnlockFailure {
        if let opening = error as? KeyOpenFailure {
            if opening.lost { return .keyLost(opening.detail) }
            if opening.repeated { return .keyMaybeLost(opening.detail) }
            return .other("The key couldn't be read just now (\(opening.detail)).")
        }
        if let la = error as? LAError {
            switch la.code {
            case .userCancel, .systemCancel, .appCancel, .userFallback, .notInteractive: return .canceled
            case .biometryLockout: return .lockedOut
            case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet: return .unavailable
            case .authenticationFailed: return .other("Face ID didn't recognise you.")
            default: return .other("Face ID: \(la.localizedDescription)")
            }
        }
        return .other(error.localizedDescription)
    }

    /// iOS, not the person, stopped the prompt: another sheet came over the app (the first-launch
    /// notification alert, a call) or the app was moving away. Worth asking again once the app is
    /// in front; the person's own cancel never is, or a dismissed prompt would come straight back.
    public static func interruptedByIOS(_ error: Error) -> Bool {
        guard let la = error as? LAError else { return false }
        return [.notInteractive, .systemCancel, .appCancel].contains(la.code)
    }

    /// What to show; nil for a cancel (the badge offers to unlock instead of an alert).
    public var message: String? {
        switch self {
        case .canceled: nil
        case .lockedOut: "Face ID is locked after too many tries. Unlock the phone with its passcode, then tap Locked to connect."
        case .unavailable: "Face ID isn't set up on this phone, and Kelpie's key needs it. Set it up in Settings, then tap Locked to connect."
        case .keyLost(let why):
            "This phone's key won't open any more, even right after Face ID (\(why)). Make a new "
            + "one under Add a machine → This phone's key, and authorize it again on your machines."
        case .keyMaybeLost(let why):
            "The key wouldn't open on repeated tries, even right after Face ID (\(why)). Restart the phone, "
            + "then tap Locked. If it keeps happening, Face ID may have changed: a new key under Add a machine "
            + "→ This phone's key fixes that, then authorize it again on your machines."
        case .other(let words): "\(words) Tap Locked to try again."
        }
    }
}

/// Opening the key after Face ID said yes failed. `lost`: the key can never be opened again, so
/// only a new one will do (this face was refused twice, or the stored key no longer matches its
/// wrapper). Otherwise something passing (a session Face ID was happy with that the enclave
/// wasn't, the Keychain busy, a write that failed), worth another try.
public struct KeyOpenFailure: Error, Equatable, Sendable {
    public var lost: Bool
    public var detail: String
    /// The enclave refused a key after Face ID said yes (set only by `enclaveRefused`). The one
    /// failure a second Face ID prompt can change: a Keychain read that failed (the phone locked,
    /// `-25308`) or a write that didn't is not about the session, so asking again would only spend
    /// a prompt.
    public var enclave: Bool
    /// Worth a second Face ID prompt before reporting: an enclave refusal not already called lost.
    public var retryable: Bool { enclave && !lost }
    /// The enclave's domain/code, for comparing a retry's refusal with the first one.
    public var cause: String?
    /// The enclave gave the same refusal twice, with a code not known to mean a lost key: possibly
    /// a dead key, possibly a stuck enclave. Said as such, never as "make a new key" outright.
    public var repeated: Bool
    /// This refusal, at any level of what it wraps, says "not now" (the phone locked, the Keychain
    /// unavailable): it can't be one half of a repeat, whatever the other try said.
    public var notNow: Bool
    public init(lost: Bool, detail: String, cause: String? = nil, repeated: Bool = false, notNow: Bool = false,
                enclave: Bool = false) {
        self.enclave = enclave
        self.lost = lost
        self.detail = detail
        self.cause = cause
        self.repeated = repeated
        self.notNow = notNow
    }

    /// The codes measured on a device to mean a key orphaned by a change to Face ID. Only these,
    /// repeated on the second try, earn the alert that tells the person to delete their only login
    /// key. Empty until device check 3 in `docs/notes/phone-key-unlock.md` records one: the likely
    /// candidate, `errSecAuthFailed` (-25293), is also what the passing refusals that caused the
    /// false alerts most likely carried, so it isn't added on a guess. Until then every repeated
    /// refusal gets the `repeated` alert, which says restart first and then mentions a new key.
    static let measuredLost: Set<String> = []

    /// The enclave wouldn't open the key although Face ID had just said yes. `first` is the
    /// refusal from the first try (nil on the first try itself).
    ///
    /// - `lost`: the second try, right after a fresh prompt of its own, gave the same refusal as
    ///   the first, and it's a code measured to mean an orphaned key (`measuredLost`).
    /// - `repeated`: the same refusal twice with any other code that isn't a "not now". It might be
    ///   a dead key that answers with a code nobody has measured, or an enclave stuck on something
    ///   passing, so the person is told both, and to restart before remaking the key. That way an
    ///   unmeasured code can't hide a dead key for good, and can't tell anyone to delete a good one.
    /// - Otherwise passing: the first try, two different answers, or a "not now" code (the phone
    ///   locking between prompts, the Keychain unavailable, a LocalAuthentication answer).
    public static func enclaveRefused(_ error: Error, after first: KeyOpenFailure?) -> KeyOpenFailure {
        enclaveRefused(error, after: first, measuredLost: measuredLost)
    }

    /// `measuredLost` passed in, so the lost branch can be tested before any code is measured.
    static func enclaveRefused(_ error: Error, after first: KeyOpenFailure?, measuredLost: Set<String>) -> KeyOpenFailure {
        // Compared on the refusal itself, not the chain under it: a wrapped error can differ
        // between two tries of the same refusal, and must not stop them reading as the same one.
        // But a "not now" anywhere in either try's chain (the phone locked under a token error)
        // rules the pair out: that try measured nothing about the key.
        let cause = refusal(error)
        let passing = notNow(error)
        let same = first?.cause == cause && first?.notNow == false && !passing
        let lost = same && measuredLost.contains(cause)
        let repeated = same && !lost
        return KeyOpenFailure(lost: lost, detail: "the enclave refused this Face ID: \(detail(error))",
                              cause: cause, repeated: repeated, notNow: passing, enclave: true)
    }

    /// The refusal's own domain/code, without what it wraps: CryptoKit's `underlyingCoreCryptoError`
    /// is named by its status (it bridges to a case number alone), anything else by its top level.
    static func refusal(_ error: Error) -> String {
        if let crypto = error as? CryptoKitError, case .underlyingCoreCryptoError(let status) = crypto {
            return "CryptoKitError.underlyingCoreCryptoError/\(status)"
        }
        let bridged = error as NSError
        return bridged.domain.isEmpty ? "\(type(of: error))" : "\(bridged.domain)/\(bridged.code)"
    }

    /// Codes that say "not now" rather than anything about the key, looked for in the error and in
    /// whatever it wraps (`NSUnderlyingErrorKey`, CryptoKit's underlying status).
    static func notNow(_ error: Error) -> Bool {
        let passing = [errSecInteractionNotAllowed, errSecNotAvailable, errSecInteractionRequired].map(Int.init)
        if let crypto = error as? CryptoKitError, case .underlyingCoreCryptoError(let status) = crypto {
            return passing.contains(Int(status))
        }
        let bridged = error as NSError
        if bridged.domain == LAErrorDomain { return true }
        if bridged.domain == NSOSStatusErrorDomain, passing.contains(bridged.code) { return true }
        if let inner = bridged.userInfo[NSUnderlyingErrorKey] as? Error { return notNow(inner) }
        return false
    }

    /// What to report when the retry's own Face ID didn't run to an answer. If iOS refused or
    /// dismissed that prompt (the app still coming forward after the first sheet), the retry
    /// measured nothing, so the first refusal stands: the person sees "couldn't be read just now"
    /// and tapping Locked from the foreground asks both prompts again. Reporting the retry's cancel
    /// instead would turn a truly orphaned key into a silent "Locked" on every visit, never told.
    /// The person cancelling the retry's prompt is the same: it measured nothing about the key, and
    /// passing it through as a silent cancel would mean an orphaned key whose owner always dismisses
    /// the second prompt is never told. The alert it earns is the passing one ("couldn't be read
    /// just now", tap Locked to try again), never a lost-key claim. A miss or a lockout are the
    /// person's answer about Face ID, and pass through.
    public static func afterRetry(first: KeyOpenFailure, retryError: Error) -> Error {
        if UnlockFailure.interruptedByIOS(retryError) { return first }
        if let la = retryError as? LAError, la.code == .userCancel { return first }
        return retryError
    }

    /// Name an error well enough to be worth reading in an alert or a log line. Every CryptoKit
    /// and Secure Enclave failure arrives as a plain `NSError`, so its type alone is the same word
    /// whatever happened; domain and code are what tell the enclave refusing a session
    /// (`NSOSStatusErrorDomain/-25293`) from a stored key that no longer matches its wrapper.
    /// Nothing secret in either half, so it can go in the log (threat model invariant 8).
    /// A wrapping error names what it wraps too (`NSUnderlyingErrorKey`, and the status inside
    /// CryptoKit's `underlyingCoreCryptoError`, which bridges to a case number alone), so two
    /// different failures under one wrapper never read as the same refusal.
    public static func detail(_ error: Error) -> String {
        let own = refusal(error)
        guard let inner = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error else { return own }
        return "\(own) (\(detail(inner)))"
    }
}
