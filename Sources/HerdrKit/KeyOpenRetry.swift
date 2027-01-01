import Foundation

/// The sequence around opening the phone's key: try once, and if the key won't open although
/// Face ID said yes, try again after a prompt of its own before anything is called lost. The
/// opening itself (Face ID, the Keychain, the enclave) is passed in, so the sequencing can be
/// tested without a device (`KeyOpenRetryTests`).
public enum KeyOpenRetry {
    /// `open` gets the first try's refusal (nil on the first try). `frontmost` is asked before the
    /// second prompt: right after the first sheet closes the app can still be coming forward, and a
    /// prompt iOS refuses then measures nothing.
    ///
    /// If the app isn't in front, or iOS dismisses the second prompt, the first refusal is what's
    /// thrown (passing, so the badge offers to try again) rather than a cancel that hides it. An
    /// outright `lost` failure is thrown at once, never retried.
    public static func run<T>(
        isolation: isolated (any Actor)? = #isolation,
        open: (KeyOpenFailure?) async throws -> T,
        frontmost: @MainActor () async -> Bool,
        note: (String) -> Void = { _ in }
    ) async throws -> T {
        do {
            return try await open(nil)
        } catch let failure as KeyOpenFailure where failure.retryable {
            note("keys: wouldn't open after Face ID (\(failure.detail)); asking again")
            guard await frontmost() else { throw failure }
            do {
                return try await open(failure)
            } catch {
                throw KeyOpenFailure.afterRetry(first: failure, retryError: error)
            }
        }
    }
}
