import Foundation

/// What the phone sends over the bootstrap login, and the checks the machine makes before a person
/// is asked to confirm it. UTF-8 lines:
///
///     KELPIE-PAIR-OFFER 1
///     name Phone of A. Person
///     key ssh-mldsa44-ed25519@openssh.com AAAA... kelpie-phone-of-a-person
///     key ecdsa-sha2-nistp384 AAAA... kelpie-phone-of-a-person
///     end
///
/// The phone sends bare public lines; the machine builds every option itself (`enrolledLines`)
/// and copies nothing else from the phone into a file. A trailing `\r` on a line is tolerated;
/// anything else that isn't one of these lines refuses the whole offer.
public struct PairingOffer: Equatable, Sendable {
    public static let header = "KELPIE-PAIR-OFFER 1"
    public static let maxBytes = 8192
    /// The phone's two key types, hybrid first. P-256, RSA, `sk-` and plain Ed25519 are refused.
    public static let keyTypes = [MLDSA44Ed25519Key.algorithm, "ecdsa-sha2-nistp384"]
    static let hybridKeyLength = 1344
    static let p384PointLength = 97

    /// The name the phone claims, display only. nil if the offer had none.
    public let name: String?
    /// The validated key lines, `type base64 comment`, in the order sent.
    public let keys: [String]

    public enum Failure: Error, Equatable, Sendable {
        case tooLarge, notUTF8, badHeader, missingEnd, badLine, badName, duplicateName
        case noKeys, tooManyKeys, duplicateType
        /// Not `type base64 kelpie-...`, or not one of the two types.
        case badKeyLine
        /// The base64 isn't a key of the type the line names.
        case badBlob

        /// What the machine answers: every refused offer is `invalid_key`.
        public var reply: PairingReply { .err(.invalidKey) }
    }

    init(name: String?, keys: [String]) throws {
        if let name, !PairingName.isAcceptable(name) { throw Failure.badName }
        guard !keys.isEmpty else { throw Failure.noKeys }
        guard keys.count <= Self.keyTypes.count else { throw Failure.tooManyKeys }
        let types = try keys.map(Self.checkKeyLine)
        guard Set(types).count == types.count else { throw Failure.duplicateType }
        self.name = name
        self.keys = keys
    }

    // MARK: The phone's side

    /// The offer for the phone's public lines (`type base64 [comment]`, one per line, as
    /// `KeyStore` keeps them), each given `comment` (from `PairingComment.fold`), and the phone's
    /// name made acceptable. Throws if the lines aren't the phone's own two types.
    public static func build(name: String, publicLines: String, comment: String) throws -> PairingOffer {
        let keys = publicLines.split(whereSeparator: \.isNewline).map { line -> String in
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count >= 2 else { return String(line) }
            return fields[0] + " " + fields[1] + " " + comment
        }
        return try PairingOffer(name: PairingName.sanitized(name), keys: keys)
    }

    /// The bytes to send, ending with `end` and a newline.
    public var text: String {
        ([Self.header] + (name.map { ["name " + $0] } ?? []) + keys.map { "key " + $0 } + ["end"])
            .joined(separator: "\n") + "\n"
    }

    // MARK: The machine's side

    /// The offer in `data`: everything up to and including the `end` line, at most 8 KiB.
    public static func parse(_ data: Data) throws -> PairingOffer {
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        guard String(data: data, encoding: .utf8) != nil else { throw Failure.notUTF8 }
        // Split on the byte: in a Swift String "\r\n" is one Character, not a "\r" then a "\n".
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { line in
            String(decoding: line.last == 0x0D ? line.dropLast() : line, as: UTF8.self)
        }
        if lines.last == "" { lines.removeLast() }
        guard lines.first == header else { throw Failure.badHeader }
        guard lines.count >= 2, lines.last == "end" else { throw Failure.missingEnd }
        var name: String?
        var keys: [String] = []
        for line in lines.dropFirst().dropLast() {
            if line.hasPrefix("name ") {
                guard name == nil else { throw Failure.duplicateName }
                name = String(line.dropFirst(5))
            } else if line.hasPrefix("key ") {
                keys.append(String(line.dropFirst(4)))
            } else {
                throw Failure.badLine
            }
        }
        return try PairingOffer(name: name, keys: keys)
    }

    /// The canonical form the confirmation code hashes: the key lines only, in the order sent,
    /// each ending in one `\n`. No header, no `name`, no `\r`, no stray output.
    public var offerKeys: Data { Data(keys.map { $0 + "\n" }.joined().utf8) }

    /// The `authorized_keys` lines to append: byte for byte what `Discovery.restrictedLines` makes.
    public var enrolledLines: [String] { keys.map(Discovery.restrictedLine) }

    /// For "offers 2 keys (ML-DSA-44+Ed25519, P-384)".
    public var keyDescriptions: [String] {
        keys.map { $0.hasPrefix(MLDSA44Ed25519Key.algorithm + " ") ? "ML-DSA-44+Ed25519" : "P-384" }
    }

    /// Whether `type base64` is a key of one of the phone's two types, its blob checked as an
    /// offered line's is (the machine's start-up sweep uses it for the self-test's throwaway lines).
    public static func isPhoneKey(_ key: String) -> Bool {
        (try? checkKeyLine(key + " kelpie-phone")) != nil
    }

    /// Checks one bare line against
    /// `^(ssh-mldsa44-ed25519@openssh\.com|ecdsa-sha2-nistp384) [A-Za-z0-9+/]+={0,2} kelpie-[A-Za-z0-9._-]{1,64}$`
    /// and its blob against its type; returns the type.
    static func checkKeyLine(_ line: String) throws -> String {
        let fields = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, keyTypes.contains(fields[0]) else { throw Failure.badKeyLine }
        let comment = fields[2].unicodeScalars
        guard fields[2].hasPrefix("kelpie-"), (8...71).contains(comment.count),
              comment.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit || "._-".unicodeScalars.contains($0) }) else {
            throw Failure.badKeyLine
        }
        guard fields[1].unicodeScalars.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit || "+/=".unicodeScalars.contains($0) }),
              let blob = Base64.decodeCanonical(fields[1]) else { throw Failure.badKeyLine }
        var wire = SSHWire(blob)
        guard wire.string() == Array(fields[0].utf8) else { throw Failure.badBlob }
        if fields[0] == MLDSA44Ed25519Key.algorithm {
            guard wire.string()?.count == hybridKeyLength else { throw Failure.badBlob }
        } else {
            guard wire.string() == Array("nistp384".utf8), let point = wire.string(),
                  point.count == p384PointLength, point.first == 0x04 else { throw Failure.badBlob }
        }
        guard wire.atEnd else { throw Failure.badBlob }
        return fields[0]
    }
}

/// The machine's answers over the bootstrap login. Only lines starting `KELPIE-PAIR` count: a
/// `~/.zshenv` that prints something reaches the phone too, under a forced command.
///
///     KELPIE-PAIR-READY                       (to the helper's own PROBE, before the QR is drawn)
///     KELPIE-PAIR-HELD <nonce, 16 bytes base64url>
///     KELPIE-PAIR-OK user=<login> added=<n> [core=<core id>]
///     KELPIE-PAIR-ERR <declined|expired|unknown_pairing|invalid_key|used|timeout>
public enum PairingReply: Equatable, Sendable {
    case ready
    case held(nonce: Data)
    case ok(user: String, added: Int, core: String?)
    case err(Code)

    public enum Code: String, CaseIterable, Sendable {
        case declined, expired, used, timeout
        case unknownPairing = "unknown_pairing"
        case invalidKey = "invalid_key"
    }

    public static let nonceLength = 16
    /// A `KELPIE-PAIR` line longer than this (or any line, once read this far) is refused.
    public static let maxLineBytes = 1024

    public enum Failure: Error, Equatable, Sendable {
        /// A `KELPIE-PAIR` line that isn't one of the replies (an unknown word or `ERR` code, a
        /// bad nonce, `OK` without `user=` or `added=`).
        case malformed
        case lineTooLong
        case tooMuchOutput
        /// `OK` before `HELD`, a second `HELD`, `READY` to the phone, or anything after the outcome.
        case outOfOrder
        /// `OK` named a different login than the code.
        case userMismatch
        /// The connection ended before `OK` or `ERR`.
        case closedEarly
    }

    /// The line the helper writes, with its newline.
    public var line: String {
        switch self {
        case .ready: "KELPIE-PAIR-READY\n"
        case .held(let nonce): "KELPIE-PAIR-HELD \(Base64URL.encode(nonce))\n"
        case .ok(let user, let added, let core):
            "KELPIE-PAIR-OK user=\(user) added=\(added)" + (core.map { " core=\($0)" } ?? "") + "\n"
        case .err(let code): "KELPIE-PAIR-ERR \(code.rawValue)\n"
        }
    }

    /// One line (without its newline; a trailing `\r` is ignored). nil for a line that isn't a
    /// reply at all (stray output).
    public static func parse(line: String) throws -> PairingReply? {
        let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
        guard line.hasPrefix("KELPIE-PAIR") else { return nil }
        guard line.utf8.count <= maxLineBytes else { throw Failure.lineTooLong }
        let words = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        switch words[0] {
        case "KELPIE-PAIR-READY" where words.count == 1:
            return .ready
        case "KELPIE-PAIR-HELD" where words.count == 2:
            guard let nonce = Base64URL.decode(words[1]), nonce.count == nonceLength else { throw Failure.malformed }
            return .held(nonce: nonce)
        case "KELPIE-PAIR-ERR" where words.count == 2:
            guard let code = Code(rawValue: words[1]) else { throw Failure.malformed }
            return .err(code)
        case "KELPIE-PAIR-OK":
            var facts: [String: String] = [:]
            for word in words.dropFirst() {
                let pair = word.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2, facts[pair[0]] == nil else { throw Failure.malformed }
                facts[pair[0]] = pair[1]
            }
            guard let user = facts["user"], PairingCode.isUser(user),
                  let added = facts["added"].flatMap(Int.init), (0...PairingOffer.keyTypes.count).contains(added) else {
                throw Failure.malformed
            }
            // The phone ignores `core=`; an odd one is dropped rather than failing the pairing.
            let core = facts["core"].flatMap { value in
                value.count <= 128 && value.unicodeScalars.allSatisfy({ $0.isASCIILetter || $0.isASCIIDigit || "._:-".unicodeScalars.contains($0) })
                    ? value : nil
            }
            return .ok(user: user, added: added, core: core)
        default:
            throw Failure.malformed
        }
    }
}

/// The phone's reader for the machine's answers: splits the bytes into lines, skips stray output,
/// and holds the exchange to its order (`HELD`, then `OK` or `ERR`; `ERR` may come first). Bounded:
/// a `KELPIE-PAIR` line over 1 KiB fails, a longer stray line is dropped, and no more than 64 KiB
/// is read in all, so a chatty shell can't hold the phone.
public struct PairingReplyReader: Sendable {
    public static let maxBytes = 64 * 1024

    private let user: String
    private var pending: [UInt8] = []
    private var total = 0
    private var held = false
    /// Inside an over-long stray line: drop bytes until its newline.
    private var skipping = false
    public private(set) var isFinished = false

    /// `user` is the code's login: `OK` must name the same one.
    public init(user: String) { self.user = user }

    /// The replies in `bytes`, in order. Throws on the first broken rule; stop reading then.
    public mutating func feed(_ bytes: some Sequence<UInt8>) throws -> [PairingReply] {
        var replies: [PairingReply] = []
        for byte in bytes {
            total += 1
            guard total <= Self.maxBytes else { throw PairingReply.Failure.tooMuchOutput }
            if byte == 0x0A {
                if skipping {
                    skipping = false
                } else if let reply = try PairingReply.parse(line: String(decoding: pending, as: UTF8.self)) {
                    try accept(reply)
                    replies.append(reply)
                }
                pending.removeAll(keepingCapacity: true)
            } else if !skipping {
                pending.append(byte)
                if pending.count > PairingReply.maxLineBytes {
                    guard !pending.starts(with: Array("KELPIE-PAIR".utf8)) else { throw PairingReply.Failure.lineTooLong }
                    skipping = true
                    pending.removeAll(keepingCapacity: true)
                }
            }
        }
        return replies
    }

    /// The connection ended: fine only once `OK` or `ERR` arrived.
    public func finish() throws {
        guard isFinished else { throw PairingReply.Failure.closedEarly }
    }

    private mutating func accept(_ reply: PairingReply) throws {
        guard !isFinished else { throw PairingReply.Failure.outOfOrder }
        switch reply {
        case .ready:
            throw PairingReply.Failure.outOfOrder
        case .held:
            guard !held else { throw PairingReply.Failure.outOfOrder }
            held = true
        case .ok(let user, _, _):
            guard held else { throw PairingReply.Failure.outOfOrder }
            guard user == self.user else { throw PairingReply.Failure.userMismatch }
            isFinished = true
        case .err:
            isFinished = true
        }
    }
}
