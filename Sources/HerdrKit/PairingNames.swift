import Foundation

/// The names pairing shows on a screen: the phone's name in the offer (shown on the machine as a
/// claim, "a phone calling itself ...") and the machine's name in the code (shown on the phone).
/// Neither is ever written to a file. A name is refused rather than cleaned when it arrives, so it
/// can't carry escape sequences that redraw a prompt or bidi tricks that reorder it.
public enum PairingName {
    public static let maxLength = 64

    /// At most 64 characters, not blank, and nothing in `isRefused`.
    public static func isAcceptable(_ name: String) -> Bool {
        !name.isEmpty && name.count <= maxLength && name.unicodeScalars.count <= 4 * maxLength
            && !name.unicodeScalars.contains(where: isRefused)
            && !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// C0 and C1 controls (so no ESC), DEL, bidirectional overrides and isolates
    /// (U+202A-U+202E, U+2066-U+2069) and the Arabic letter mark (U+061C), zero-width characters
    /// (U+200B-U+200F, U+FEFF), the word joiner and invisible operators (U+2060-U+2064), the soft
    /// hyphen (U+00AD) and the Mongolian vowel separator (U+180E), and the line and paragraph
    /// separators (U+2028, U+2029). The invisible ones could make two names look the same.
    public static func isRefused(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x00AD, 0x061C, 0x180E, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x2064,
             0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    /// The phone's own name made acceptable before it is sent: refused characters dropped,
    /// trimmed, cut to 64 characters; "phone" if nothing is left.
    public static func sanitized(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.filter { !isRefused($0) })
        let cleaned = String(String(scalars).trimmingCharacters(in: .whitespaces).prefix(maxLength))
            .trimmingCharacters(in: .whitespaces)
        return isAcceptable(cleaned) ? cleaned : "phone"
    }
}

/// The comment on the phone's key lines, `kelpie-<name>`, limited to the ASCII the machine's line
/// check allows (`kelpie-[A-Za-z0-9._-]{1,64}`). Letters are folded to ASCII where they can be
/// ("Zoë" to "zoe"), anything else is dropped, and `kelpie-phone` is used when nothing is left.
public enum PairingComment {
    public static func fold(deviceName: String) -> String {
        var name = deviceName
        #if canImport(Darwin)
        name = name.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? name
        #endif
        name = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        let kept = String(name.unicodeScalars.filter { $0.isASCIILetter || $0.isASCIIDigit || "._-".unicodeScalars.contains($0) }
            .map(Character.init).prefix(64))
        return "kelpie-" + (kept.isEmpty ? "phone" : kept)
    }
}
