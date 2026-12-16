import CryptoKit
import Foundation
import Testing
@testable import HerdrKit

/// Pins seed → public key, so a change to how the key is held can't change which key a seed
/// makes (that would lock every phone out of the machines that authorized it). The expected
/// digest was computed by this same test against the code from before SecretBytes (origin/main
/// at 057e877).
@Suite struct KeyDerivationGoldenTests {
    static let seed = Data((0..<64).map { UInt8($0) })
    static let publicKeySHA256 = "f4c55c8eac23bd5ac7f2f2a13f5266a1ee5cda6cce8bc9a31c1bdd575644559d"

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    @Test func aFixedSeedGivesTheSamePublicKeyAsBefore() throws {
        let key = try MLDSA44Ed25519Key(seed: Self.seed)
        #expect(Self.hex(SHA256.hash(data: key.rawPublicKey)) == Self.publicKeySHA256)
    }

    @Test func everySeedEntryPointMakesTheSameKey() throws {
        let fromData = try MLDSA44Ed25519Key(seed: Self.seed)
        let fromSecret = try MLDSA44Ed25519Key(seed: SecretBytes(copying: Self.seed))
        let fromPointer = try Self.seed.withUnsafeBytes { try MLDSA44Ed25519Key(seed: $0) }
        #expect(fromSecret.rawPublicKey == fromData.rawPublicKey)
        #expect(fromPointer.rawPublicKey == fromData.rawPublicKey)
    }

    @Test func signaturesFromThePinnedKeyVerify() throws {
        let key = try MLDSA44Ed25519Key(seed: Self.seed)
        let message = Array("pinned".utf8)
        let sig = try key.rawSignature(for: message)
        #expect(sig.count == 2420 + 64)
        #expect(MLDSA44Ed25519Key.verify(rawSignature: sig, for: message, rawPublicKey: key.rawPublicKey))
    }

    @Test func aKeyKeepsWorkingAfterTheCallersSeedIsWiped() throws {
        let seed = SecretBytes(copying: Self.seed)
        let key = try MLDSA44Ed25519Key(seed: seed)
        seed.wipe()
        #expect(Self.hex(SHA256.hash(data: key.rawPublicKey)) == Self.publicKeySHA256)
        key.withSeed { #expect(Data($0) == Self.seed) }
        let message = Array("after wipe".utf8)
        #expect(MLDSA44Ed25519Key.verify(rawSignature: try key.rawSignature(for: message), for: message, rawPublicKey: key.rawPublicKey))
    }

    @Test func aWrongLengthSeedIsRefused() {
        #expect(throws: MLDSA44Ed25519Key.KeyError.self) { try MLDSA44Ed25519Key(seed: Data(count: 63)) }
        #expect(throws: MLDSA44Ed25519Key.KeyError.self) { try MLDSA44Ed25519Key(seed: SecretBytes(count: 65)) }
    }
}
