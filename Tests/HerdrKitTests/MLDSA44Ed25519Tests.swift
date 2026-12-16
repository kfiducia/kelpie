import Foundation
import Testing
@testable import HerdrKit

@Suite struct MLDSA44Ed25519Tests {
    @Test func signsAndVerifiesLikeOpenSSH() throws {
        let key = try MLDSA44Ed25519Key()
        let message = Array("user auth payload".utf8)
        let sig = try key.rawSignature(for: message)
        #expect(key.rawPublicKey.count == 1312 + 32)
        #expect(sig.count == 2420 + 64)
        #expect(MLDSA44Ed25519Key.verify(rawSignature: sig, for: message, rawPublicKey: key.rawPublicKey))
        #expect(!MLDSA44Ed25519Key.verify(rawSignature: sig, for: Array("other".utf8), rawPublicKey: key.rawPublicKey))
    }

    @Test func bothHalvesMustVerify() throws {
        let key = try MLDSA44Ed25519Key()
        let message = Array("hello".utf8)
        var mldsaBroken = try key.rawSignature(for: message)
        mldsaBroken[10] ^= 1
        var edBroken = try key.rawSignature(for: message)
        edBroken[2420 + 10] ^= 1
        #expect(!MLDSA44Ed25519Key.verify(rawSignature: mldsaBroken, for: message, rawPublicKey: key.rawPublicKey))
        #expect(!MLDSA44Ed25519Key.verify(rawSignature: edBroken, for: message, rawPublicKey: key.rawPublicKey))
    }

    @Test func theSameSeedGivesTheSameKey() throws {
        let a = try MLDSA44Ed25519Key()
        let b = try a.withSeed { try MLDSA44Ed25519Key(seed: $0) }
        #expect(a.rawPublicKey == b.rawPublicKey)
    }

    @Test func aPinnedHostOnlyNegotiatesItsKeyType() {
        #expect(SSHTransport.hostKeyAlgorithms(pinned: nil) == SSHTransport.hostKeyAlgorithms)
        #expect(SSHTransport.hostKeyAlgorithms(pinned: "ssh-ed25519 AAAAC3") == ["ssh-ed25519"])
        // A pinned P-256 key (never accepted) doesn't widen or narrow to it.
        #expect(SSHTransport.hostKeyAlgorithms(pinned: "ecdsa-sha2-nistp256 AAAA") == SSHTransport.hostKeyAlgorithms)
    }

    @Test func publicKeyLineUsesOpenSSHsName() throws {
        let key = try MLDSA44Ed25519Key()
        let line = SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(custom: key), comment: "t")
        #expect(line.hasPrefix("ssh-mldsa44-ed25519@openssh.com AAAA"))
    }
}
