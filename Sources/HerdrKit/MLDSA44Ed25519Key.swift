import CLibcrux
import CryptoKit
import Foundation
import NIOSSH

/// OpenSSH's post-quantum hybrid user key, `ssh-mldsa44-ed25519@openssh.com`
/// (OpenSSH 10.5, ssh-mldsa-eddsa.c; draft-ietf-lamps-pq-composite-sigs).
///
/// A signature holds both an ML-DSA-44 signature and an Ed25519 signature over
///   M' = "CompositeAlgorithmSignatures2025" || "COMPSIG-MLDSA44-Ed25519-SHA512"
///        || 0x00 (empty context) || SHA-512(message)
/// with the label also passed to ML-DSA as its FIPS 204 context. It is
/// forged only if both ML-DSA-44 and Ed25519 are broken.
///
/// Wire formats: public key = string(algorithm) || string(mldsaPK[1312] || ed25519PK[32]);
/// signature = string(algorithm) || string(mldsaSig[2420] || ed25519Sig[64]).
/// The private key is the two 32-byte seeds, like OpenSSH's.
///
/// The seed and the expanded ML-DSA secret key are held in `SecretBytes` (one owned buffer each,
/// zeroed when the last copy of this key is gone) and are only reachable through `withSeed`.
/// The Ed25519 half lives inside CryptoKit's own key type, which manages its own memory.
/// Not covered: libcrux's internal stack temporaries during keygen and signing aren't wiped
/// (only the outputs the herdr_mldsa44 wrapper copies out are).
public struct MLDSA44Ed25519Key: NIOSSHCustomPrivateKey {
    public static let algorithm = "ssh-mldsa44-ed25519@openssh.com"
    static let prefix = Array("CompositeAlgorithmSignatures2025".utf8)
    static let label = Array("COMPSIG-MLDSA44-Ed25519-SHA512".utf8)
    public static let seedLength = 64

    /// mldsaSeed[32] || ed25519Seed[32].
    private let seed: SecretBytes
    /// The expanded ML-DSA-44 signing key (2560 bytes), written in place by libcrux.
    private let mldsaSecret: SecretBytes
    private let mldsaPublic: [UInt8]
    private let ed25519: Curve25519.Signing.PrivateKey

    public var algorithmName: String { Self.algorithm }

    public enum KeyError: Error { case badSeed, signFailed }

    /// A new key from the system's secure random generator.
    public init() throws {
        guard let seed = try? SecretBytes.random(count: Self.seedLength) else { throw KeyError.badSeed }
        try self.init(owning: seed)
    }

    /// From a 64-byte seed. The key keeps its own copy; the caller still owns (and should wipe)
    /// `seed`.
    public init(seed: some ContiguousBytes) throws {
        try self.init(owning: SecretBytes(copying: seed))
    }

    /// From a 64-byte seed held in `SecretBytes`. The key keeps its own copy.
    public init(seed: SecretBytes) throws {
        try self.init(owning: seed.withUnsafeBytes { SecretBytes(copying: $0) })
    }

    private init(owning seed: SecretBytes) throws {
        guard seed.count == Self.seedLength else { throw KeyError.badSeed }
        self.seed = seed
        var pk = [UInt8](repeating: 0, count: Int(HERDR_MLDSA44_PUBLICKEYBYTES))
        let sk = SecretBytes(count: Int(HERDR_MLDSA44_SECRETKEYBYTES))
        // The C code reads the first 32 seed bytes and writes the secret key straight into `sk`:
        // no Swift array ever holds either.
        seed.withUnsafeBytes(in: 0..<32) { mldsaSeed in
            sk.withUnsafeMutableBytes { skBytes in
                _ = herdr_mldsa44_keypair_seeded(&pk, skBytes.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                                 mldsaSeed.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
        mldsaPublic = pk
        mldsaSecret = sk
        ed25519 = try seed.withUnsafeBytes(in: 32..<Self.seedLength) { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    /// Lends the 64-byte seed (mldsaSeed || ed25519Seed) out for the closure only, e.g. to seal
    /// it for storage. Don't keep the pointer or copy it into a `Data`/`Array` that outlives the call.
    public func withSeed<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try seed.withUnsafeBytes(body)
    }

    /// mldsaPK || ed25519PK, 1344 bytes.
    public var rawPublicKey: [UInt8] { mldsaPublic + Array(ed25519.publicKey.rawRepresentation) }

    public var publicKeyBody: [UInt8] { Self.sshString(rawPublicKey) }

    public func signatureBody(for data: [UInt8]) throws -> [UInt8] {
        Self.sshString(try rawSignature(for: data))
    }

    /// mldsaSig || ed25519Sig, 2484 bytes.
    public func rawSignature(for data: [UInt8]) throws -> [UInt8] {
        let message = Self.messagePrime(data)
        // The hedging randomness. It isn't key material; it's held in SecretBytes and wiped
        // only for hygiene.
        guard let rnd = try? SecretBytes.random(count: Int(HERDR_MLDSA44_SEEDBYTES)) else { throw KeyError.signFailed }
        var mldsaSig = [UInt8](repeating: 0, count: Int(HERDR_MLDSA44_SIGBYTES))
        let ok = mldsaSecret.withUnsafeBytes { sk in
            rnd.withUnsafeBytes { rndBytes in
                herdr_mldsa44_sign(&mldsaSig, message, message.count, Self.label, Self.label.count,
                                   sk.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                   rndBytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
        guard ok == 0 else { throw KeyError.signFailed }
        let edSig = try ed25519.signature(for: message)
        return mldsaSig + Array(edSig)
    }

    /// Checks a raw signature the way OpenSSH does (both halves must verify).
    public static func verify(rawSignature sig: [UInt8], for data: [UInt8], rawPublicKey pk: [UInt8]) -> Bool {
        let mldsaPKLength = Int(HERDR_MLDSA44_PUBLICKEYBYTES)
        let mldsaSigLength = Int(HERDR_MLDSA44_SIGBYTES)
        guard pk.count == mldsaPKLength + 32, sig.count == mldsaSigLength + 64 else { return false }
        let message = messagePrime(data)
        let mldsaOK = herdr_mldsa44_verify(Array(sig.prefix(mldsaSigLength)), message, message.count,
                                           label, label.count, Array(pk.prefix(mldsaPKLength))) == 0
        guard mldsaOK, let edKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pk.suffix(32)) else { return false }
        return edKey.isValidSignature(sig.suffix(64), for: message)
    }

    static func messagePrime(_ data: [UInt8]) -> [UInt8] {
        prefix + label + [0] + Array(SHA512.hash(data: data))
    }

    static func sshString(_ bytes: [UInt8]) -> [UInt8] {
        let n = UInt32(bytes.count)
        return [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] + bytes
    }
}
