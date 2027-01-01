import CryptoKit
import Darwin
import Foundation
import HerdrKit

/// One pairing's single-use credential: an id, an Ed25519 key made in memory (only its public
/// line is ever written), and an expiry 120 s out.
public struct Bootstrap: Sendable {
    public static let lifetime = 120
    /// The only type this build mints; the self-test's probe must have verified it.
    public static let keyType = "ssh-ed25519"

    /// 16 random bytes, base64url: 22 characters.
    public let id: String
    /// The key's 32-byte seed: it goes in the code, nowhere else.
    public let seed: SecretBytes
    /// Unix seconds.
    public let expires: Int

    public init(id: String, seed: SecretBytes, expires: Int) {
        self.id = id
        self.seed = seed
        self.expires = expires
    }

    public static func mint(now: Int = Int(Date().timeIntervalSince1970), lifetime: Int = Bootstrap.lifetime) throws -> Bootstrap {
        Bootstrap(id: Base64URL.encode(Posix.randomBytes(16)),
                  seed: try SecretBytes.random(count: PairingCode.seedLength),
                  expires: now + lifetime)
    }

    public func privateKey() throws -> Curve25519.Signing.PrivateKey {
        try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    /// `ssh-ed25519 <base64>`, as it goes on the line.
    public func publicKey() throws -> String {
        BootstrapLine.ed25519PublicKey(try privateKey().publicKey.rawRepresentation)
    }

    /// The `authorized_keys` line for this pairing. `from` nil leaves the `from=` option off
    /// (`--no-from`).
    public func line(helperPath: String, from: [String]?) throws -> String {
        BootstrapLine.make(id: id, publicKey: try publicKey(), expires: expires, helperPath: helperPath, from: from)
    }
}

/// The bootstrap line, and the one rule for recognising a leftover one:
///
///     restrict,from="<subnets>,127.0.0.1,::1",expiry-time="YYYYMMDDHHMMSSZ",command="<helper> accept --id <id>" ssh-ed25519 <base64> kelpie-pair:<id>:exp:<unix seconds>
///
/// sshd enforces `expiry-time` (UTC, the `Z`), `from` and `restrict` itself, so the line is dead
/// after 120 s even if the helper is killed before it can remove it.
public enum BootstrapLine {
    public static func make(id: String, publicKey: String, expires: Int, helperPath: String, from: [String]?) -> String {
        var options = "restrict,"
        if let from { options += "from=\"\(from.joined(separator: ","))\"," }
        options += "expiry-time=\"\(expiryTime(expires))Z\",command=\"\(helperPath) accept --id \(id)\""
        return "\(options) \(publicKey) kelpie-pair:\(id):exp:\(expires)"
    }

    /// `YYYYMMDDHHMMSS` in UTC.
    public static func expiryTime(_ unix: Int) -> String {
        var t = time_t(unix)
        var tm = tm()
        gmtime_r(&t, &tm)
        return String(format: "%04d%02d%02d%02d%02d%02d", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
                      tm.tm_hour, tm.tm_min, tm.tm_sec)
    }

    static func ed25519PublicKey(_ raw: Data) -> String {
        var blob = Data()
        for field in [Data("ssh-ed25519".utf8), raw] {
            let n = UInt32(field.count)
            blob.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
            blob.append(field)
        }
        return "ssh-ed25519 " + blob.base64EncodedString()
    }

    /// The path that goes in `command="..."`: absolute, and nothing sshd's option parser or the
    /// login shell running the command would read specially: no whitespace, controls, quotes,
    /// backslash, or shell metacharacters (see `shellSpecial`). So an app
    /// bundle whose path has a space in it (such as `/Applications/Some App.app`) can't be used as
    /// it is: the desktop app must run a copy or link from a path without one.
    public static func checkHelperPath(_ path: String) throws {
        guard path.hasPrefix("/") else { throw PairRefusal("kelpie-pair's own path isn't absolute: \(path)") }
        let bad = path.unicodeScalars.first { s in
            shellSpecial.contains(s) || s.properties.isWhitespace || s.value < 0x20 || (0x7F...0x9F).contains(s.value)
        }
        guard bad == nil else {
            throw PairRefusal("kelpie-pair is running from a path with a space, quote, control or shell character (\(path.debugDescription)); move it somewhere without one, such as /usr/local/bin")
        }
    }

    static let shellSpecial = Set("\"\\$`';&|()<>*?[]{}~!#".unicodeScalars)

    /// The helper's own resolved absolute path.
    public static func ownPath() throws -> String {
        var size = UInt32(0)
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0, let resolved = realpath(buffer, nil) else {
            throw PairRefusal("Can't find kelpie-pair's own path")
        }
        defer { free(resolved) }
        let path = String(cString: resolved)
        try checkHelperPath(path)
        return path
    }

    static let pattern = try! NSRegularExpression(pattern:
        #"^restrict,(?:from="[0-9A-Fa-f:.,/]+",)?expiry-time="([0-9]{14})Z",command="(/[^"]+) accept --id ([A-Za-z0-9_-]{22})" ((?:ssh-ed25519|ecdsa-sha2-nistp384|ssh-mldsa44-ed25519@openssh\.com) [A-Za-z0-9+/]+={0,2}) kelpie-pair:([A-Za-z0-9_-]{22}):exp:([0-9]{1,12})$"#)

    /// Whether the start-up sweep may remove `line`: its whole structure is a bootstrap line's
    /// (options exactly `restrict,[from="...",]expiry-time="<14 digits>Z",command="<path> accept
    /// --id <id>"`, a real `ssh-ed25519` key, or a real hybrid or P-384 key on one of the
    /// self-test's throwaway lines, the comment `kelpie-pair:<same id>:exp:<t>`),
    /// `expiry-time` agrees with `t`, and `t` has passed. Anything else is left alone, however
    /// close it looks.
    public static func isExpiredBootstrap(_ line: String, now: Int) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        guard let m = pattern.firstMatch(in: line, range: range), m.range == range else { return false }
        func group(_ i: Int) -> String { String(line[Range(m.range(at: i), in: line)!]) }
        guard group(3) == group(5), let t = Int(group(6)), t < now, expiryTime(t) == group(1),
              isSweepableKey(group(4)), (try? checkHelperPath(group(2))) != nil else { return false }
        return true
    }

    /// The keys a bootstrap-shaped line may carry: the code's Ed25519 key, or one of the
    /// self-test's throwaway keys of the phone's two types. Each blob must be a real key of its
    /// type, checked as an offered key's is.
    static func isSweepableKey(_ key: String) -> Bool {
        if key.hasPrefix("ssh-ed25519 ") { return PairingCode.isPinnableHostKey(key) }
        return PairingOffer.isPhoneKey(key)
    }
}
