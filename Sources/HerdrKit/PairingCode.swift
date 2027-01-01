import CryptoKit
import Foundation

/// The code a machine shows for QR pairing, as plain text (never a URL, so no link or other app
/// can start a pairing):
///
///     KELPIE-PAIR:1:<base64url of the canonical JSON, no padding>
///
/// The JSON holds exactly these keys: `v` (1), `n` (the machine's name, display only), `addrs`
/// (1-4 addresses to try in order), `port`, `user`, `hk` (the full host key the phone pins, `type
/// base64`), `id` (the pairing id), `kt` (the bootstrap key type), `seed` (the bootstrap key's
/// 32-byte Ed25519 seed) and `exp` (Unix seconds).
///
/// Decoding is strict: every field is checked, an unknown key is refused (the format is versioned
/// by `v`, so a new field means a new version, never a field an old phone silently skips), and the
/// text must be exactly what `encoded()` makes of the same fields (sorted keys, no spaces, no
/// padding), so one code has one spelling. Surrounding whitespace is trimmed, nothing else.
///
/// A real code is private: it names the machine's addresses (often the tailnet's name), the
/// login and the host key, and its seed logs in. Never log, store or publish one.
public struct PairingCode: Sendable {
    public static let prefix = "KELPIE-PAIR:"
    public static let version = 1
    /// The only bootstrap key type v1 knows. The helper chooses `kt` by what sshd verified; the
    /// phone refuses any type it can't derive from the seed.
    public static let keyTypes = ["ssh-ed25519"]
    public static let seedLength = 32
    /// Longer than any valid code (about 400 characters for a typical one).
    public static let maxLength = 2048
    /// How far past `exp` the phone still tries (the host's clock is the authority).
    public static let allowedSkew = 300
    /// `exp` must be below this (about the year 36812): no real code expires that late, and it
    /// keeps every expiry calculation far from overflow.
    public static let maxExpires = 1 << 40

    public let name: String
    public let addresses: [String]
    public let port: Int
    public let user: String
    public let hostKey: String
    public let id: String
    public let keyType: String
    /// The bootstrap key's seed. Shared by copies of the code (it's a reference), and wiped when
    /// the last one goes.
    public let seed: SecretBytes
    public let expires: Int

    public enum Field: String, CaseIterable, Sendable {
        case v, n, addrs, port, user, hk, id, kt, seed, exp
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Not a pairing code at all (another QR, a URL, empty).
        case notACode
        /// `KELPIE-PAIR:<n>:` with a version this phone doesn't speak, or a `v` that disagrees.
        case unsupportedVersion
        /// Not base64url without padding, or not a JSON object.
        case malformed
        case unknownKey
        case missing(Field)
        case invalid(Field)
        /// An address under `.demo.invalid`: the demo's machines are never real.
        case demoAddress
        /// Valid fields, spelled differently from `encoded()`.
        case notCanonical
    }

    /// Checks every field (so `encoded()` never makes a code the phone would refuse).
    public init(name: String, addresses: [String], port: Int, user: String, hostKey: String, id: String,
                keyType: String = "ssh-ed25519", seed: SecretBytes, expires: Int) throws {
        guard PairingName.isAcceptable(name) else { throw Failure.invalid(.n) }
        try Self.checkAddresses(addresses)
        guard (1...65535).contains(port) else { throw Failure.invalid(.port) }
        guard Self.isUser(user) else { throw Failure.invalid(.user) }
        guard Self.isPinnableHostKey(hostKey) else { throw Failure.invalid(.hk) }
        guard Self.isID(id) else { throw Failure.invalid(.id) }
        guard Self.keyTypes.contains(keyType) else { throw Failure.invalid(.kt) }
        guard seed.count == Self.seedLength else { throw Failure.invalid(.seed) }
        guard expires > 0, expires < Self.maxExpires else { throw Failure.invalid(.exp) }
        self.name = name
        self.addresses = addresses
        self.port = port
        self.user = user
        self.hostKey = hostKey
        self.id = id
        self.keyType = keyType
        self.seed = seed
        self.expires = expires
    }

    // MARK: Decoding

    public static func decode(_ text: String) throws -> PairingCode {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= maxLength, text.hasPrefix(prefix) else { throw Failure.notACode }
        let rest = text.dropFirst(prefix.count)
        guard let colon = rest.firstIndex(of: ":") else { throw Failure.notACode }
        let versionText = rest[..<colon]
        guard !versionText.isEmpty, versionText.allSatisfy(\.isASCIIDigit) else { throw Failure.notACode }
        guard versionText == String(version) else { throw Failure.unsupportedVersion }
        guard var json = Base64URL.decode(String(rest[rest.index(after: colon)...])) else { throw Failure.malformed }
        let parsed = try? JSONSerialization.jsonObject(with: json)
        // The JSON bytes hold the seed: zero them now. Foundation's own copies (the parsed
        // strings, the canonical re-encoding below) are dropped, not wiped.
        json.resetBytes(in: json.indices)
        guard let object = parsed as? [String: Any] else { throw Failure.malformed }
        guard Set(object.keys).isSubset(of: Field.allCases.map(\.rawValue)) else { throw Failure.unknownKey }

        func value(_ field: Field) throws -> Any {
            guard let value = object[field.rawValue] else { throw Failure.missing(field) }
            return value
        }
        func int(_ field: Field) throws -> Int {
            guard let int = try value(field) as? Int else { throw Failure.invalid(field) }
            return int
        }
        func string(_ field: Field) throws -> String {
            guard let string = try value(field) as? String else { throw Failure.invalid(field) }
            return string
        }

        guard try int(.v) == version else { throw Failure.unsupportedVersion }
        let name = try string(.n)
        guard let addresses = try value(.addrs) as? [String] else { throw Failure.invalid(.addrs) }
        let port = try int(.port)
        let user = try string(.user)
        let hostKey = try string(.hk)
        let id = try string(.id)
        let keyType = try string(.kt)
        guard var seedData = Base64URL.decode(try string(.seed)), seedData.count == seedLength else {
            throw Failure.invalid(.seed)
        }
        let seed = SecretBytes(wiping: &seedData)
        let expires = try int(.exp)
        let code = try PairingCode(name: name, addresses: addresses, port: port, user: user, hostKey: hostKey,
                                   id: id, keyType: keyType, seed: seed, expires: expires)
        guard code.encoded() == text else { throw Failure.notCanonical }
        return code
    }

    // MARK: Encoding

    /// The canonical text: what the helper prints and draws, and the only spelling `decode` takes.
    public func encoded() -> String {
        Self.prefix + String(Self.version) + ":" + Base64URL.encode(Data(canonicalJSON().utf8))
    }

    /// Keys in byte order, no whitespace, strings escaped only where JSON requires it.
    func canonicalJSON() -> String {
        let seedText = seed.withUnsafeBytes { Base64URL.encode(Data($0)) }
        let members: [(Field, String)] = [
            (.addrs, "[" + addresses.map(Self.jsonString).joined(separator: ",") + "]"),
            (.exp, String(expires)),
            (.hk, Self.jsonString(hostKey)),
            (.id, Self.jsonString(id)),
            (.kt, Self.jsonString(keyType)),
            (.n, Self.jsonString(name)),
            (.port, String(port)),
            (.seed, Self.jsonString(seedText)),
            (.user, Self.jsonString(user)),
            (.v, String(Self.version)),
        ]
        return "{" + members.map { "\"\($0.0.rawValue)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    static func jsonString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: Using it

    /// The bootstrap login key, derived from the seed. Use it only for the one bootstrap login.
    public func bootstrapKey() throws -> Curve25519.Signing.PrivateKey {
        try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    /// The host key's blob (the decoded base64), as the confirmation code hashes it.
    public var hostKeyBlob: Data {
        Data(base64Encoded: String(hostKey.split(separator: " ")[1]))!
    }

    /// Whether the code is past its expiry by more than the allowed clock skew. The machine is
    /// the authority; this only spares a connection that would be refused.
    public func isExpired(now: Int) -> Bool { now - Self.allowedSkew > expires }

    /// Whole seconds left, never negative: for "The code expires in 1:32".
    public func secondsLeft(now: Int) -> Int { max(0, expires - now) }

    // MARK: Field rules

    static func checkAddresses(_ addresses: [String]) throws {
        guard (1...4).contains(addresses.count) else { throw Failure.invalid(.addrs) }
        for address in addresses {
            // keyscanArgv trims; a code doesn't get to rely on that.
            guard address == address.trimmingCharacters(in: .whitespaces), Discovery.keyscanArgv(address) != nil else {
                throw Failure.invalid(.addrs)
            }
            var host = address.lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            if host.hasSuffix(Demo.hostSuffix) { throw Failure.demoAddress }
        }
    }

    /// `^[A-Za-z_][A-Za-z0-9_.-]{0,31}$` (uppercase allowed: directory-service accounts have it).
    public static func isUser(_ user: String) -> Bool {
        guard let first = user.unicodeScalars.first, (1...32).contains(user.unicodeScalars.count),
              first.isASCIILetter || first == "_" else { return false }
        return user.unicodeScalars.allSatisfy { $0.isASCIILetter || $0.isASCIIDigit || "_.-".unicodeScalars.contains($0) }
    }

    /// 22 base64url characters: 16 random bytes.
    public static func isID(_ id: String) -> Bool {
        id.unicodeScalars.count == 22 && id.unicodeScalars.allSatisfy(Base64URL.isAlphabet)
    }

    /// A full host key (`type base64`) of a type the phone accepts (so never P-256), whose blob
    /// really is a key of that type.
    public static func isPinnableHostKey(_ key: String) -> Bool {
        let parts = key.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, SSHTransport.hostKeyAlgorithms.contains(parts[0]),
              let blob = Base64.decodeCanonical(parts[1]) else { return false }
        var wire = SSHWire(blob)
        guard wire.string() == Array(parts[0].utf8) else { return false }
        switch parts[0] {
        case "ssh-ed25519":
            guard wire.string()?.count == 32 else { return false }
        case "ecdsa-sha2-nistp521", "ecdsa-sha2-nistp384":
            let curve = parts[0] == "ecdsa-sha2-nistp521" ? "nistp521" : "nistp384"
            guard wire.string() == Array(curve.utf8), let point = wire.string(),
                  point.count == (curve == "nistp521" ? 133 : 97), point.first == 0x04 else { return false }
        default:
            return false
        }
        return wire.atEnd
    }
}

/// base64url without padding (RFC 4648 section 5), the only spelling accepted.
public enum Base64URL {
    static func isAlphabet(_ c: Unicode.Scalar) -> Bool { c.isASCIILetter || c.isASCIIDigit || c == "-" || c == "_" }

    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// nil for padding, other characters, an impossible length, or non-zero spare bits.
    public static func decode(_ text: String) -> Data? {
        guard !text.isEmpty, text.unicodeScalars.allSatisfy(isAlphabet), text.utf8.count % 4 != 1 else { return nil }
        var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        standard += String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: standard), encode(data) == text else { return nil }
        return data
    }
}

/// Standard base64 as OpenSSH writes it (with padding), the only spelling accepted.
enum Base64 {
    static func decodeCanonical(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else { return nil }
        return data
    }
}

/// Reads SSH wire-format strings (a 4-byte big-endian length, then the bytes).
struct SSHWire {
    private let bytes: [UInt8]
    private var position = 0

    init(_ data: Data) { bytes = Array(data) }

    var atEnd: Bool { position == bytes.count }

    mutating func string() -> [UInt8]? {
        guard bytes.count - position >= 4 else { return nil }
        let length = bytes[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
        guard bytes.count - position - 4 >= length else { return nil }
        defer { position += 4 + length }
        return Array(bytes[position + 4..<position + 4 + length])
    }
}

extension Unicode.Scalar {
    var isASCIILetter: Bool { ("a"..."z").contains(self) || ("A"..."Z").contains(self) }
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

extension Character {
    /// One ASCII digit scalar: a digit with a combining mark, or any other script's digit, isn't.
    var isASCIIDigit: Bool { unicodeScalars.count == 1 && unicodeScalars.first!.isASCIIDigit }
}
