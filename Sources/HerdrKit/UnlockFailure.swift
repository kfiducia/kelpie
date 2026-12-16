import Foundation
import LocalAuthentication

/// Why unlocking the phone's key didn't work, and so what to say. A cancelled Face ID (the
/// person, or iOS when the app moves away) says nothing about the key: only a key that won't open
/// after Face ID said yes means the enrolment changed and the key is gone for good.
public enum UnlockFailure: Equatable, Sendable {
    /// Cancelled or dismissed: nothing wrong. Stay locked until asked again.
    case canceled
    /// Too many failed tries: the phone wants its passcode first.
    case lockedOut
    /// Face ID isn't set up or available on this phone.
    case unavailable
    /// Face ID said yes but the key wouldn't open: the enrolment changed since it was made.
    case keyLost
    /// Anything else, with its words.
    case other(String)

    /// From an error thrown while unlocking. Face ID's own errors are `LAError`s; anything after
    /// Face ID said yes comes wrapped in `KeyOpenFailure`, saying whether the key is really gone.
    /// An unknown error is never called a lost key: following that advice deletes a good one.
    public static func of(_ error: Error) -> UnlockFailure {
        if let opening = error as? KeyOpenFailure {
            return opening.lost ? .keyLost : .other("The key couldn't be read just now (\(opening.detail)).")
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

    /// What to show; nil for a cancel (the badge offers to unlock instead of an alert).
    public var message: String? {
        switch self {
        case .canceled: nil
        case .lockedOut: "Face ID is locked after too many tries. Unlock the phone with its passcode, then tap Locked to connect."
        case .unavailable: "Face ID isn't set up on this phone, and Kelpie's key needs it. Set it up in Settings, then tap Locked to connect."
        case .keyLost: "This phone's key can't be opened any more (Face ID changed since it was made). Make a new one under Add a machine → This phone's key, and authorize it again on your machines."
        case .other(let words): "\(words) Tap Locked to try again."
        }
    }
}

/// Opening the key after Face ID said yes failed. `lost`: the Secure Enclave key or the sealed key
/// is gone or won't open with this face (the enrolment changed); otherwise something passing (the
/// Keychain busy, a write that failed), worth another try.
public struct KeyOpenFailure: Error, Equatable, Sendable {
    public var lost: Bool
    public var detail: String
    public init(lost: Bool, detail: String) {
        self.lost = lost
        self.detail = detail
    }
}
