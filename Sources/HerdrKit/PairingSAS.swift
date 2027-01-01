import CryptoKit
import Foundation

/// The six-digit confirmation code: the phone shows it, the person types it on the machine, and
/// only then are the offered keys enrolled. Both ends compute it from what they hold:
///
///     SAS = uint32(SHA-256(lp("kelpie-pair-sas-v1") || lp(id) || lp(hostKeyBlob) || lp(offerKeys) || lp(nonce))[0..<4]) mod 10^6
///
/// where `lp(x)` is `x`'s length as 4 bytes big-endian, then `x`; `id` is the code's 22-character
/// id as ASCII; `hostKeyBlob` is the decoded base64 of the code's `hk`; `offerKeys` is
/// `PairingOffer.offerKeys`; and `nonce` is the 16 bytes from `KELPIE-PAIR-HELD`. The nonce is sent
/// only after the offer arrives, so no one can grind keys for a chosen code.
public enum PairingSAS {
    static let label = Data("kelpie-pair-sas-v1".utf8)

    public static func code(id: String, hostKeyBlob: Data, offerKeys: Data, nonce: Data) -> UInt32 {
        var input = Data()
        for field in [label, Data(id.utf8), hostKeyBlob, offerKeys, nonce] {
            let length = UInt32(field.count)
            input.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            input.append(field)
        }
        let digest = Array(SHA256.hash(data: input))
        let first = UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])
        return first % 1_000_000
    }

    public static func code(_ pairing: PairingCode, offer: PairingOffer, nonce: Data) -> UInt32 {
        code(id: pairing.id, hostKeyBlob: pairing.hostKeyBlob, offerKeys: offer.offerKeys, nonce: nonce)
    }

    /// "482 913": six digits, leading zeros kept, split in two.
    public static func display(_ code: UInt32) -> String {
        let digits = String(format: "%06u", code % 1_000_000)
        return digits.prefix(3) + " " + digits.suffix(3)
    }

    /// What the person typed, spaces ignored: exactly six ASCII digits, else nil.
    public static func typed(_ text: String) -> UInt32? {
        let digits = text.filter { $0 != " " }
        guard digits.count == 6, digits.allSatisfy(\.isASCIIDigit) else { return nil }
        return UInt32(digits)
    }
}
