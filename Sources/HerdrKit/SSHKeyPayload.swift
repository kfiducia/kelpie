import CryptoKit
import Foundation

/// The plaintext the app seals to its Secure Enclave key (see the app's KeyStore):
/// P-384 raw private key (48 bytes) || ML-DSA-44+Ed25519 seed (64 bytes).
/// Keys made before the ML-DSA key existed hold only the 48 P-384 bytes.
///
/// Both directions work in `SecretBytes`, so the plaintext keys sit in buffers that are zeroed
/// when freed rather than in `Data` values that linger in freed memory.
public enum SSHKeyPayload {
    public static let p384Length = 48
    public static let fullLength = p384Length + MLDSA44Ed25519Key.seedLength

    public enum PayloadError: Error, Equatable { case badLength }

    /// Packs the two keys into one buffer, byte for byte what `p384.rawRepresentation + seed` was.
    public static func pack(p384: P384.Signing.PrivateKey, mldsa: MLDSA44Ed25519Key) throws -> SecretBytes {
        // CryptoKit hands the P-384 scalar out as a fresh Data: zero it once it's copied.
        var raw = p384.rawRepresentation
        defer { raw.zeroize() }
        guard raw.count == p384Length else { throw PayloadError.badLength }
        let out = SecretBytes(count: fullLength)
        out.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { UnsafeMutableRawBufferPointer(rebasing: dst[0..<p384Length]).copyMemory(from: $0) }
            mldsa.withSeed { UnsafeMutableRawBufferPointer(rebasing: dst[p384Length...]).copyMemory(from: $0) }
        }
        return out
    }

    /// Unpacks a payload. `mldsa` is nil for a 48-byte payload from before the ML-DSA key.
    public static func unpack(_ payload: SecretBytes) throws -> (p384: P384.Signing.PrivateKey, mldsa: MLDSA44Ed25519Key?) {
        guard payload.count == p384Length || payload.count == fullLength else { throw PayloadError.badLength }
        let p384 = try payload.withUnsafeBytes(in: 0..<p384Length) { try P384.Signing.PrivateKey(rawRepresentation: $0) }
        guard payload.count == fullLength else { return (p384, nil) }
        let mldsa = try payload.withUnsafeBytes(in: p384Length..<fullLength) { try MLDSA44Ed25519Key(seed: $0) }
        return (p384, mldsa)
    }
}
