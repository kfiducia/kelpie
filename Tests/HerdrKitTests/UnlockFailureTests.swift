import LocalAuthentication
import Testing
@testable import HerdrKit

@Suite struct UnlockFailureTests {
    @Test func aCancelSaysNothing() {
        for code in [LAError.Code.userCancel, .systemCancel, .appCancel] {
            let failure = UnlockFailure.of(LAError(code))
            #expect(failure == .canceled)
            #expect(failure.message == nil)
        }
    }

    @Test func onlyAKeyThatWontOpenAsksForANewOne() {
        #expect(UnlockFailure.of(LAError(.biometryLockout)) == .lockedOut)
        #expect(UnlockFailure.of(LAError(.biometryNotEnrolled)) == .unavailable)
        let lost = UnlockFailure.of(KeyOpenFailure(lost: true, detail: "enclave key won't open"))
        #expect(lost == .keyLost)
        #expect(lost.message?.contains("Make a new one") == true)
        #expect(UnlockFailure.of(LAError(.biometryLockout)).message?.contains("Make a new one") == false)
        // A passing Keychain problem after Face ID: try again, never "make a new key".
        let busy = UnlockFailure.of(KeyOpenFailure(lost: false, detail: "Keychain -25308"))
        #expect(busy.message?.contains("Make a new one") == false)
        #expect(busy.message?.contains("try again") == true)
        // Something unknown is never called a lost key.
        struct Odd: Error {}
        #expect(UnlockFailure.of(Odd()) != .keyLost)
    }

    @Test func aMissSaysSoOnce() {
        let miss = UnlockFailure.of(LAError(.authenticationFailed)).message ?? ""
        #expect(miss == "Face ID didn't recognise you. Tap Locked to try again.")
        #expect(UnlockFailure.of(LAError(.userFallback)) == .canceled)
    }
}
