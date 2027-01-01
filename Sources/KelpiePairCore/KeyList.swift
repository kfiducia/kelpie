import CryptoKit
import Darwin
import Foundation
import HerdrKit

/// `kelpie-pair list` and `kelpie-pair revoke`: the phone keys pairing (or a core, or a person
/// pasting the setup line) put in `authorized_keys`, and taking one out again later.
///
/// A line counts as a phone's only when it is exactly what every enrolling path writes:
/// `Discovery.forcedCommandPrefix`, then `<type> <base64> kelpie-<name>`, with a well-formed key
/// blob of that type and no control characters. Anything else is never listed as a phone and
/// never removed, however close it looks. Live bootstrap lines (a pairing in progress) are listed
/// separately and are not revocable here: sshd stops accepting them at their `expiry-time`, and
/// the next `kelpie-pair` run sweeps them.
public enum KeyList {
    /// One phone key line.
    public struct Phone: Equatable, Sendable {
        /// The whole line, byte for byte: what a revoke removes.
        public let line: String
        /// `ecdsa-sha2-nistp384`, `ssh-mldsa44-ed25519@openssh.com`, ...
        public let type: String
        /// `SHA256:<base64, unpadded>`, as `ssh-keygen -l` prints it.
        public let fingerprint: String
        /// The comment, `kelpie-<name>`: the name the phone claimed, not proven.
        public let name: String
        /// 1-based line number in the file.
        public var lineNumber = 0
    }

    /// A bootstrap line whose expiry hasn't passed.
    public struct Bootstrap: Equatable, Sendable {
        public let line: String
        public let id: String
        /// Unix seconds.
        public let expires: Int
        public let fingerprint: String
    }

    public struct Listing: Equatable, Sendable {
        public var phones: [Phone] = []
        public var bootstraps: [Bootstrap] = []
        /// For each key fingerprint, the 1-based numbers of the lines carrying it that kelpie-pair
        /// doesn't manage (anything but a phone line or a bootstrap line). The key still logs in
        /// through those; kelpie-pair never edits them.
        public var others: [String: [Int]] = [:]
        /// Fingerprints on bootstrap lines whose expiry has passed (sshd refuses them; the next
        /// pairing run sweeps them).
        public var expiredBootstraps: Set<String> = []

        /// Whether `fingerprint` can still log in through some line: a phone line or another one.
        public func authorizes(_ fingerprint: String) -> Bool {
            phones.contains { $0.fingerprint == fingerprint } || !(others[fingerprint] ?? []).isEmpty
        }
    }

    // MARK: Parsing

    public static func parse(_ content: Data, now: Int = Int(Date().timeIntervalSince1970)) -> Listing {
        var listing = Listing()
        for (index, line) in AuthorizedKeys.lines(of: content).enumerated() {
            if var phone = phone(line) {
                phone.lineNumber = index + 1
                listing.phones.append(phone)
            } else if let bootstrap = liveBootstrap(line, now: now) {
                listing.bootstraps.append(bootstrap)
            } else if let key = AuthorizedKeys.key(of: line), let fp = fingerprint(ofKey: key) {
                if BootstrapLine.isExpiredBootstrap(line, now: now) {
                    listing.expiredBootstraps.insert(fp)
                } else {
                    listing.others[fp, default: []].append(index + 1)
                }
            }
        }
        return listing
    }

    /// Text from the file made safe to print on a terminal: anything `PairingName` refuses (C0
    /// and C1 controls, DEL, bidi overrides and isolates, zero-width characters, line and
    /// paragraph separators), and any other format character, shown as `\u{XXXX}` instead.
    /// Only for display: recognition and removal compare the raw line.
    public static func displayable(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            if PairingName.isRefused(scalar) || scalar.properties.generalCategory == .format
                || scalar.properties.generalCategory == .lineSeparator || scalar.properties.generalCategory == .paragraphSeparator {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The line as a phone key line, or nil if it isn't exactly one.
    public static func phone(_ line: String) -> Phone? {
        guard line.hasPrefix(Discovery.forcedCommandPrefix) else { return nil }
        let rest = line.dropFirst(Discovery.forcedCommandPrefix.count)
        // type, base64, then the comment (a hand-added line's may hold spaces: the device name).
        let fields = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3 else { return nil }
        let (type, base64, comment) = (fields[0], fields[1], fields[2])
        guard comment.hasPrefix("kelpie-"), comment.count > "kelpie-".count, comment.count <= 128,
              !comment.hasPrefix("kelpie-pair:"),
              comment.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }),
              comment.trimmingCharacters(in: .whitespaces) == comment,
              AuthorizedKeys.isKeyType(type), let blob = blob(type: type, base64: base64) else { return nil }
        return Phone(line: line, type: type, fingerprint: fingerprint(ofBlob: blob), name: comment)
    }

    /// The line as a bootstrap line that is still live at `now`, or nil. Uses `BootstrapLine`'s
    /// own structural rule: a line it would sweep once expired.
    static func liveBootstrap(_ line: String, now: Int) -> Bootstrap? {
        guard BootstrapLine.isExpiredBootstrap(line, now: Int.max),
              !BootstrapLine.isExpiredBootstrap(line, now: now) else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        guard let m = BootstrapLine.pattern.firstMatch(in: line, range: range) else { return nil }
        func group(_ i: Int) -> String { String(line[Range(m.range(at: i), in: line)!]) }
        guard let expires = Int(group(6)), let fp = fingerprint(ofKey: group(4)) else { return nil }
        return Bootstrap(line: line, id: group(3), expires: expires, fingerprint: fp)
    }

    /// The key blob, if `base64` is canonical base64 of a well-formed one for `type`: a run of
    /// length-prefixed fields that ends exactly at the end (every SSH public key blob is one),
    /// the first being `type`, and for the types phones use, fields of the right sizes.
    static func blob(type: String, base64: String) -> Data? {
        guard AuthorizedKeys.isBase64(base64), let data = Data(base64Encoded: base64),
              data.base64EncodedString() == base64 else { return nil }
        let bytes = [UInt8](data)
        var fields: [[UInt8]] = []
        var at = 0
        while at < bytes.count {
            guard bytes.count - at >= 4 else { return nil }
            let n = Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
            guard n <= bytes.count - at - 4 else { return nil }
            fields.append(Array(bytes[(at + 4)..<(at + 4 + n)]))
            at += 4 + n
        }
        guard fields.count >= 2, fields[0] == Array(type.utf8) else { return nil }
        let sizes: [String: [Int]] = [
            "ecdsa-sha2-nistp256": [8, 65], "ecdsa-sha2-nistp384": [8, 97], "ecdsa-sha2-nistp521": [8, 133],
            "ssh-ed25519": [32],
        ]
        if let expected = sizes[type], fields.dropFirst().map(\.count) != expected { return nil }
        if type == MLDSA44Ed25519Key.algorithm, fields.count != 2 { return nil }
        return data
    }

    public static func fingerprint(ofBlob blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    /// For `type base64`.
    static func fingerprint(ofKey key: String) -> String? {
        let parts = key.split(separator: " ").map(String.init)
        guard parts.count == 2, let blob = blob(type: parts[0], base64: parts[1]) else { return nil }
        return fingerprint(ofBlob: blob)
    }

    /// `SHA256:abc` or bare `abc`, as typed; nil if it can't be a SHA256 fingerprint.
    public static func normalizedFingerprint(_ text: String) -> String? {
        let bare = text.hasPrefix("SHA256:") ? String(text.dropFirst(7)) : text
        guard bare.count == 43, AuthorizedKeys.isBase64(bare), !bare.contains("=") else {
            return nil
        }
        return "SHA256:" + bare
    }

    // MARK: Selection

    /// What `revoke <fingerprint>` would remove: every phone line with that fingerprint, exactly.
    /// Throws, with the reason, when there is none.
    public static func select(_ fingerprint: String, in listing: Listing) throws -> [Phone] {
        guard let fp = normalizedFingerprint(fingerprint) else {
            throw PairRefusal("\(fingerprint.debugDescription) isn't a SHA256 fingerprint; copy one from kelpie-pair list")
        }
        let chosen = listing.phones.filter { $0.fingerprint == fp }
        if !chosen.isEmpty { return chosen }
        if listing.bootstraps.contains(where: { $0.fingerprint == fp }) {
            throw PairRefusal("\(fp) is a pairing in progress, not a phone; it stops working when it expires, and the next kelpie-pair run removes it")
        }
        if let numbers = listing.others[fp], !numbers.isEmpty {
            throw PairRefusal("\(fp) isn't on a Kelpie phone line (it is on \(lineList(numbers))); kelpie-pair only removes phone keys it can recognise. Edit ~/.ssh/authorized_keys by hand to remove it")
        }
        if listing.expiredBootstraps.contains(fp) {
            throw PairRefusal("\(fp) is an expired pairing, not a phone; sshd no longer accepts it, and the next kelpie-pair run removes it")
        }
        throw PairRefusal("No key with fingerprint \(fp) in authorized_keys")
    }

    /// "line 3" or "lines 3, 7".
    static func lineList(_ numbers: [Int]) -> String {
        (numbers.count == 1 ? "line " : "lines ") + numbers.map(String.init).joined(separator: ", ")
    }

    /// What to tell the person when `fingerprint` is also on lines kelpie-pair doesn't manage.
    static func alsoElsewhere(_ fingerprint: String, in listing: Listing) -> String? {
        guard let numbers = listing.others[fingerprint], !numbers.isEmpty else { return nil }
        return "The same key is also on \(lineList(numbers)) of ~/.ssh/authorized_keys, which kelpie-pair doesn't manage. "
            + "It can still log in through \(numbers.count == 1 ? "that line" : "those lines") until you remove \(numbers.count == 1 ? "it" : "them") by hand.\n"
    }

    // MARK: Reading and removing

    /// The file as it is now: `O_NOFOLLOW`, with the same ownership and mode checks as a write.
    /// An absent file is an empty listing.
    public static func read(_ keys: AuthorizedKeys, now: Int = Int(Date().timeIntervalSince1970)) throws -> Listing {
        parse(try keys.currentContent(), now: now)
    }

    /// Removes exactly `phones`' lines (byte-equal), in place, under the lock.
    public static func revoke(_ phones: [Phone], from keys: AuthorizedKeys) throws -> AuthorizedKeys.Removal {
        let lines = Set(phones.map(\.line))
        // A line is removed only if it is one shown to the person and still a phone line.
        return try keys.remove(where: { lines.contains($0) && phone($0) != nil })
    }
}

/// The `list` and `revoke` subcommands.
public enum KeyCommands {
    public static let usage = """
    usage: kelpie-pair list
           kelpie-pair revoke <SHA256:fingerprint> [--yes]
             --yes  remove without asking (for scripts); otherwise asks on the terminal
    """


    /// Asks on the terminal; true only for `y` or `yes`.
    public typealias Confirm = (_ prompt: String) -> Bool

    public static func run(_ arguments: [String], environment: [String: String], now: Int = Int(Date().timeIntervalSince1970),
                           confirm: Confirm? = nil, output: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) },
                           errors: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }) -> Int32 {
        let keys = AuthorizedKeys(paths: PairPaths.resolve(environment: environment))
        do {
            switch arguments.first {
            case "list":
                guard arguments.count == 1 else { throw PairRefusal("list takes no arguments\n\(usage)") }
                output(format(try KeyList.read(keys, now: now), now: now))
                return 0
            case "revoke":
                var rest = Array(arguments.dropFirst())
                let yes = rest.contains("--yes")
                rest.removeAll { $0 == "--yes" }
                guard rest.count == 1, !rest[0].hasPrefix("-") else { throw PairRefusal("revoke takes one fingerprint\n\(usage)") }
                let listing = try KeyList.read(keys, now: now)
                let chosen = try KeyList.select(rest[0], in: listing)
                let fp = chosen[0].fingerprint
                var shown = "This removes \(chosen.count == 1 ? "this line" : "these \(chosen.count) lines") from ~/.ssh/authorized_keys:\n"
                for phone in chosen { shown += "  \(phone.lineNumber): \(KeyList.displayable(phone.line))\n" }
                if let warning = KeyList.alsoElsewhere(fp, in: listing) { shown += "\nWarning: " + warning + "\n" }
                output(shown)
                if !yes {
                    let ask = confirm ?? terminalConfirm
                    guard ask("Remove \(chosen.count == 1 ? "it" : "them")? [y/N] ") else {
                        output("Nothing removed.\n")
                        return 1
                    }
                }
                let removal = try KeyList.revoke(chosen, from: keys)
                output(summary(removal, wanted: chosen.count))
                // Success only if the key can no longer log in through any line of the file.
                let after = try KeyList.read(keys, now: now)
                guard !after.authorizes(fp) else {
                    var out = "Not revoked: \(fp) is still authorized.\n"
                    if after.phones.contains(where: { $0.fingerprint == fp }) {
                        out += "A Kelpie line with it is back in the file (another program wrote it); run kelpie-pair revoke again.\n"
                    }
                    if let warning = KeyList.alsoElsewhere(fp, in: after) { out += warning }
                    errors(out)
                    return 1
                }
                return removal.removed.isEmpty ? 1 : 0
            default:
                throw PairRefusal(usage)
            }
        } catch {
            errors("kelpie-pair: \(error)\n")
            return 1
        }
    }

    static func summary(_ removal: AuthorizedKeys.Removal, wanted: Int) -> String {
        var out = ""
        if removal.removed.isEmpty {
            out += "Nothing removed: the line changed or went away since it was read. Run kelpie-pair list again.\n"
        } else {
            out += "Removed \(removal.removed.count) line\(removal.removed.count == 1 ? "" : "s"). The old file is in ~/.ssh/authorized_keys.kelpie-backup.\n"
            if removal.removed.count < wanted { out += "Some of the lines shown had already gone.\n" }
        }
        if !removal.restored.isEmpty {
            out += "Another program changed authorized_keys meanwhile; \(removal.restored.count) other line(s) it dropped were put back.\n"
        }
        if !removal.stillPresent.isEmpty {
            out += "The key is still there (another program wrote the file back); remove it by hand.\n"
        }
        return out
    }

    static func format(_ listing: KeyList.Listing, now: Int) -> String {
        guard !listing.phones.isEmpty || !listing.bootstraps.isEmpty else {
            return "No phone keys in ~/.ssh/authorized_keys.\n"
        }
        var out = ""
        if listing.phones.isEmpty {
            out += "No phone keys.\n"
        } else {
            out += "Phone keys (the name is what the phone called itself):\n"
            for phone in listing.phones {
                out += "  \(phone.fingerprint)  \(phone.type)  \(KeyList.displayable(phone.name))\n"
                if let numbers = listing.others[phone.fingerprint], !numbers.isEmpty {
                    out += "    also on \(KeyList.lineList(numbers)), not managed by kelpie-pair: revoke won't remove \(numbers.count == 1 ? "it" : "them")\n"
                }
            }
            out += "Remove one with: kelpie-pair revoke <SHA256:...>\n"
        }
        if !listing.bootstraps.isEmpty {
            out += "\nPairings in progress (each stops working on its own when it expires):\n"
            for bootstrap in listing.bootstraps {
                out += "  \(bootstrap.fingerprint)  ssh-ed25519  expires in \(max(0, bootstrap.expires - now)) s\n"
            }
        }
        return out
    }

    /// Reads the answer from the controlling terminal, never from stdin, so a pipe can't answer.
    static func terminalConfirm(_ prompt: String) -> Bool {
        guard let tty = FileHandle(forUpdatingAtPath: "/dev/tty") else {
            FileHandle.standardError.write(Data("kelpie-pair: no terminal to ask on; pass --yes to remove without asking\n".utf8))
            return false
        }
        defer { try? tty.close() }
        tty.write(Data(prompt.utf8))
        var answer = Data()
        while let byte = try? tty.read(upToCount: 1), let b = byte.first, b != 0x0A { answer.append(b) }
        let text = String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
        return text == "y" || text == "yes"
    }
}
