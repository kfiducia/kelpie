import CryptoKit
import Foundation
import Testing
@testable import HerdrKit

@Suite struct SecretBytesTests {
    @Test func holdsACopyAndIsZeroAfterAnExplicitWipe() {
        var source = Data((1...64).map { UInt8($0) })
        let secret = SecretBytes(copying: source)
        source.zeroize()
        #expect(secret.count == 64)
        secret.withUnsafeBytes { #expect(Array($0) == (1...64).map { UInt8($0) }) }
        #expect(!secret.isZero)
        secret.wipe()
        #expect(secret.isZero)
        #expect(secret.count == 64)
    }

    @Test func wipingInitZeroesTheSourceData() {
        var data = Data(repeating: 0xAB, count: 48)
        let secret = SecretBytes(wiping: &data)
        #expect(data.count == 48)
        #expect(data.allSatisfy { $0 == 0 })
        secret.withUnsafeBytes { #expect($0.allSatisfy { $0 == 0xAB }) }
    }

    @Test func subRangesLendOnlyTheirBytes() {
        let secret = SecretBytes(copying: Array(0..<10) as [UInt8])
        secret.withUnsafeBytes(in: 3..<6) { #expect(Array($0) == [3, 4, 5]) }
    }

    @Test func mutableAccessWritesInPlace() {
        let secret = SecretBytes(count: 4)
        #expect(secret.isZero)
        secret.withUnsafeMutableBytes { $0[2] = 9 }
        secret.withUnsafeBytes { #expect(Array($0) == [0, 0, 9, 0]) }
    }

    @Test func randomBytesAreFilled() throws {
        let a = try SecretBytes.random(count: 32)
        let b = try SecretBytes.random(count: 32)
        #expect(a.count == 32)
        #expect(!a.isZero)
        let same = a.withUnsafeBytes { x in b.withUnsafeBytes { y in Array(x) == Array(y) } }
        #expect(!same)
    }

    @Test func emptyIsFine() throws {
        let empty = SecretBytes(count: 0)
        empty.wipe()
        #expect(empty.isZero)
        #expect(try SecretBytes.random(count: 0).count == 0)
    }

    @Test func arrayAndDataZeroizeInPlace() {
        var bytes: [UInt8] = [1, 2, 3]
        bytes.zeroize()
        #expect(bytes == [0, 0, 0])
        var data = Data([4, 5, 6])
        data.zeroize()
        #expect(data == Data([0, 0, 0]))
    }

    @Test func lendsToCryptoKitWithoutAnIntermediateCopy() throws {
        // AES-GCM over the buffer directly (UnsafeRawBufferPointer is DataProtocol) opens to the same bytes.
        let key = SymmetricKey(size: .bits256)
        let secret = SecretBytes(copying: Data("payload".utf8))
        let box = try secret.withUnsafeBytes { try AES.GCM.seal($0, using: key) }
        #expect(try AES.GCM.open(box, using: key) == Data("payload".utf8))
    }
}

@Suite struct SSHKeyPayloadTests {
    @Test func packIsByteForByteTheOldConcatenation() throws {
        let p384 = P384.Signing.PrivateKey()
        let mldsa = try MLDSA44Ed25519Key(seed: KeyDerivationGoldenTests.seed)
        let packed = try SSHKeyPayload.pack(p384: p384, mldsa: mldsa)
        // What KeyStore sealed before: p384.rawRepresentation + mldsa.seed.
        let old = p384.rawRepresentation + KeyDerivationGoldenTests.seed
        packed.withUnsafeBytes { #expect(Data($0) == old) }
        #expect(packed.count == 112)
    }

    @Test func aFullPayloadUnpacksToTheSameKeys() throws {
        let p384 = P384.Signing.PrivateKey()
        let mldsa = try MLDSA44Ed25519Key()
        let unpacked = try SSHKeyPayload.unpack(SSHKeyPayload.pack(p384: p384, mldsa: mldsa))
        #expect(unpacked.p384.publicKey.rawRepresentation == p384.publicKey.rawRepresentation)
        #expect(unpacked.mldsa?.rawPublicKey == mldsa.rawPublicKey)
    }

    @Test func aLegacy48BytePayloadStillUnpacksWithNoMLDSAKey() throws {
        let p384 = P384.Signing.PrivateKey()
        let unpacked = try SSHKeyPayload.unpack(SecretBytes(copying: p384.rawRepresentation))
        #expect(unpacked.p384.publicKey.rawRepresentation == p384.publicKey.rawRepresentation)
        #expect(unpacked.mldsa == nil)
    }

    @Test func otherLengthsAreRefused() {
        for count in [0, 47, 49, 111, 113] {
            #expect(throws: SSHKeyPayload.PayloadError.badLength) { try SSHKeyPayload.unpack(SecretBytes(count: count)) }
        }
    }
}
