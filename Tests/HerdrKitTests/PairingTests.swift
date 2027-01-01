import CryptoKit
import Foundation
import Testing
@testable import HerdrKit

/// The shared vectors in Fixtures/pairing-code-v1.json: generated keys, documentation addresses.
struct PairingFixture: Decodable {
    struct Valid: Decodable {
        let code, n, user, hk, id, kt, seed: String
        let addrs: [String]
        let port, exp: Int
    }
    struct Invalid: Decodable { let rule, code, error: String }
    struct SAS: Decodable {
        let id, hk, offer, offerKeys, nonce, display: String
        let code: UInt32
    }
    struct Comment: Decodable { let deviceName, comment: String }
    let valid: [Valid]
    let invalid: [Invalid]
    let sas: [SAS]
    let comments: [Comment]

    static func load() throws -> PairingFixture {
        let url = try #require(Bundle.module.url(forResource: "pairing-code-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(PairingFixture.self, from: Data(contentsOf: url))
    }
}

extension PairingCode.Failure {
    var vectorName: String {
        switch self {
        case .notACode: "notACode"
        case .unsupportedVersion: "unsupportedVersion"
        case .malformed: "malformed"
        case .unknownKey: "unknownKey"
        case .missing(let field): "missing:\(field.rawValue)"
        case .invalid(let field): "invalid:\(field.rawValue)"
        case .demoAddress: "demoAddress"
        case .notCanonical: "notCanonical"
        }
    }
}

/// The phone's two key lines, as KeyStore makes them (here from generated keys).
func phoneLines(comment: String = "kelpie-zoësiphone") throws -> (hybrid: String, p384: String) {
    (SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(custom: try MLDSA44Ed25519Key()), comment: comment),
     SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(p384Key: .init()), comment: comment))
}

func sampleCode(addresses: [String] = ["workbench.example.ts.net", "192.0.2.10"], hostKey: String? = nil) throws -> PairingCode {
    let hk = hostKey ?? String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
    return try PairingCode(name: "workbench", addresses: addresses, port: 22, user: "person", hostKey: hk,
                           id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes(count: 32), expires: 1_797_604_320)
}

@Suite struct PairingCodeTests {
    @Test func decodesTheValidVectorsAndEncodesThemBack() throws {
        let fixture = try PairingFixture.load()
        #expect(fixture.valid.count >= 3)
        for v in fixture.valid {
            let code = try PairingCode.decode(v.code)
            #expect(code.name == v.n)
            #expect(code.addresses == v.addrs)
            #expect(code.port == v.port)
            #expect(code.user == v.user)
            #expect(code.hostKey == v.hk)
            #expect(code.id == v.id)
            #expect(code.keyType == v.kt)
            #expect(code.expires == v.exp)
            #expect(code.seed.withUnsafeBytes { Base64URL.encode(Data($0)) } == v.seed)
            // The vector was written by another JSON encoder: the canonical form is the same bytes.
            #expect(code.encoded() == v.code)
            // Surrounding whitespace (a pasted code's newline) is all that's forgiven.
            #expect(try PairingCode.decode("  \(v.code)\n").encoded() == v.code)
        }
    }

    @Test func refusesEachRuleInTheVectors() throws {
        let fixture = try PairingFixture.load()
        for v in fixture.invalid {
            let error = #expect(throws: PairingCode.Failure.self, "\(v.rule)") { try PairingCode.decode(v.code) }
            #expect(error?.vectorName == v.error, "\(v.rule)")
        }
    }

    @Test func theBootstrapKeyComesFromTheSeed() throws {
        let seed = Data((0..<32).map { UInt8($0) })
        let code = try PairingCode(name: "workbench", addresses: ["192.0.2.10"], port: 22, user: "person",
                                   hostKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey),
                                   id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes(copying: seed), expires: 100)
        #expect(try code.bootstrapKey().publicKey.rawRepresentation
            == Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation)
        let decoded = try PairingCode.decode(code.encoded())
        #expect(try decoded.bootstrapKey().rawRepresentation == seed)
    }

    @Test func theEncoderRefusesWhatTheDecoderWould() throws {
        #expect(throws: PairingCode.Failure.demoAddress) { try sampleCode(addresses: ["workbench.demo.invalid"]) }
        #expect(throws: PairingCode.Failure.invalid(.hk)) {
            try sampleCode(hostKey: String(openSSHPublicKey: NIOSSHPrivateKey(p256Key: .init()).publicKey))
        }
        #expect(throws: PairingCode.Failure.invalid(.seed)) {
            try PairingCode(name: "workbench", addresses: ["192.0.2.10"], port: 22, user: "person",
                            hostKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey),
                            id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes(count: 16), expires: 100)
        }
    }

    @Test func acceptsEveryHostKeyTypeThePhonePinsAndNoOther() {
        #expect(PairingCode.isPinnableHostKey(String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)))
        #expect(PairingCode.isPinnableHostKey(String(openSSHPublicKey: NIOSSHPrivateKey(p384Key: .init()).publicKey)))
        #expect(PairingCode.isPinnableHostKey(String(openSSHPublicKey: NIOSSHPrivateKey(p521Key: .init()).publicKey)))
        #expect(!PairingCode.isPinnableHostKey(String(openSSHPublicKey: NIOSSHPrivateKey(p256Key: .init()).publicKey)))
        let ed = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
        #expect(!PairingCode.isPinnableHostKey(ed + " comment"))
        #expect(!PairingCode.isPinnableHostKey(ed.replacingOccurrences(of: " ", with: "  ")))
    }

    @Test func expiryAllowsFiveMinutesOfSkew() throws {
        let code = try sampleCode()
        #expect(!code.isExpired(now: code.expires))
        #expect(!code.isExpired(now: code.expires + 300))
        #expect(code.isExpired(now: code.expires + 301))
        #expect(code.secondsLeft(now: code.expires - 92) == 92)
        #expect(code.secondsLeft(now: code.expires + 5) == 0)
    }

    @Test func expiryIsBoundedSoNoCheckCanOverflow() throws {
        let hk = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
        for exp in [Int.max, Int.max - 300, PairingCode.maxExpires] {
            #expect(throws: PairingCode.Failure.invalid(.exp)) {
                try PairingCode(name: "workbench", addresses: ["192.0.2.10"], port: 22, user: "person", hostKey: hk,
                                id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes(count: 32), expires: exp)
            }
        }
        let latest = try PairingCode(name: "workbench", addresses: ["192.0.2.10"], port: 22, user: "person", hostKey: hk,
                                     id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes(count: 32), expires: PairingCode.maxExpires - 1)
        #expect(!latest.isExpired(now: Int(Date().timeIntervalSince1970)))
        #expect(latest.isExpired(now: Int.max))
    }
}

@Suite struct PairingNameTests {
    @Test func foldsKeyCommentsToASCII() throws {
        for v in try PairingFixture.load().comments {
            #expect(PairingComment.fold(deviceName: v.deviceName) == v.comment, "\(v.deviceName)")
        }
        // Today's ASCII comments come out unchanged.
        #expect(PairingComment.fold(deviceName: "zoes-iphone") == "kelpie-zoes-iphone")
        #expect(PairingComment.fold(deviceName: String(repeating: "a", count: 80)) == "kelpie-" + String(repeating: "a", count: 64))
    }

    @Test func refusesNamesThatCouldRedrawTheScreen() {
        #expect(PairingName.isAcceptable("Phone of A. Person"))
        #expect(PairingName.isAcceptable("Zoë's iPhone"))
        #expect(PairingName.isAcceptable(String(repeating: "x", count: 64)))
        #expect(!PairingName.isAcceptable(String(repeating: "x", count: 65)))
        #expect(!PairingName.isAcceptable(""))
        #expect(!PairingName.isAcceptable("   "))
        for bad: UInt32 in [0x00, 0x07, 0x1B, 0x0A, 0x0D, 0x7F, 0x85, 0x9B, 0x061C, 0x200B, 0x200E, 0x200F, 0x2028, 0x2029,
                            0x202A, 0x202E, 0x2066, 0x2069, 0xFEFF, 0x00AD, 0x180E, 0x2060, 0x2061, 0x2062, 0x2063,
                            0x2064] {
            let name = "phone" + String(Unicode.Scalar(bad)!) + "x"
            #expect(!PairingName.isAcceptable(name), "U+\(String(bad, radix: 16))")
        }
        // A pile of combining marks on one character is still one character, but not 64 of them.
        #expect(!PairingName.isAcceptable("a" + String(repeating: "\u{301}", count: 300)))
    }

    @Test func sanitizesThePhonesOwnName() {
        #expect(PairingName.sanitized("Zoë's iPhone") == "Zoë's iPhone")
        #expect(PairingName.sanitized("evil\u{1B}[2J\u{202E}name") == "evil[2Jname")
        #expect(PairingName.sanitized("\u{200B}") == "phone")
        #expect(PairingName.sanitized(String(repeating: "y", count: 70)).count == 64)
    }
}

@Suite struct PairingOfferTests {
    @Test func buildsExactlyTheProtocolLines() throws {
        let (hybrid, p384) = try phoneLines()
        let offer = try PairingOffer.build(name: "Zoë's iPhone", publicLines: hybrid + "\n" + p384,
                                           comment: PairingComment.fold(deviceName: "Zoë's iPhone"))
        let h = hybrid.split(separator: " ")
        let p = p384.split(separator: " ")
        #expect(offer.text == """
        KELPIE-PAIR-OFFER 1
        name Zoë's iPhone
        key \(h[0]) \(h[1]) kelpie-zoesiphone
        key \(p[0]) \(p[1]) kelpie-zoesiphone
        end

        """)
        #expect(offer.keyDescriptions == ["ML-DSA-44+Ed25519", "P-384"])
        #expect(try PairingOffer.parse(Data(offer.text.utf8)) == offer)
        // Only the P-384 line (keys from before the hybrid existed) is a valid offer too.
        let old = try PairingOffer.build(name: "iPhone", publicLines: p384, comment: "kelpie-iphone")
        #expect(old.keys.count == 1)
        #expect(try PairingOffer.parse(Data(old.text.utf8)) == old)
    }

    @Test func enrollsByteForByteWhatEveryOtherPathWrites() throws {
        let (hybrid, p384) = try phoneLines(comment: "kelpie-zoesiphone")
        let lines = hybrid + "\n" + p384
        let offer = try PairingOffer.parse(Data(PairingOffer.build(name: "x", publicLines: lines, comment: "kelpie-zoesiphone").text.utf8))
        // The helper's lines, the lines a core appends, and the lines in the hand-pasted command.
        let undone = Discovery.authorizeCommand(lines).split(separator: "\n").map { command -> String in
            #expect(command.hasPrefix("echo '") && command.hasSuffix("' >> ~/.ssh/authorized_keys"))
            return String(command.dropFirst(6).dropLast("' >> ~/.ssh/authorized_keys".count))
                .replacingOccurrences(of: "'\\''", with: "'")
        }
        #expect(offer.enrolledLines == Discovery.restrictedLines(lines))
        #expect(undone == Discovery.restrictedLines(lines))
        #expect(Discovery.restrictedLines(lines).allSatisfy { $0.hasPrefix(Discovery.forcedCommandPrefix) })
        #expect(Discovery.forcedCommandPrefix == "restrict,command=\"exec $SHELL -lc 'exec hc connect'\" ")
        #if os(macOS)
        // The command really is what a shell runs: the line comes back out of `sh` unchanged.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", Discovery.authorizeCommand(lines).replacingOccurrences(of: ">> ~/.ssh/authorized_keys", with: "")]
        let out = Pipe()
        shell.standardOutput = out
        try shell.run()
        shell.waitUntilExit()
        let echoed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(echoed == Discovery.restrictedLines(lines).joined(separator: "\n") + "\n")
        #endif
    }

    func offer(_ body: [String]) -> Data { Data(([PairingOffer.header] + body + ["end"]).joined(separator: "\n").utf8) }

    @Test func refusesEverythingButThePhonesOwnLines() throws {
        let (hybrid, p384) = try phoneLines(comment: "kelpie-phone")
        let p256 = SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(p256Key: .init()), comment: "kelpie-phone")
        let ed = SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(ed25519Key: .init()), comment: "kelpie-phone")
        let hb = hybrid.split(separator: " ").map(String.init)
        let pb = p384.split(separator: " ").map(String.init)
        // A P-384 blob with the hybrid's name, and the reverse.
        let wrongInner = "\(hb[0]) \(pb[1]) kelpie-phone"
        // A hybrid blob with a short key.
        var short = [UInt8]()
        for field in [Array(MLDSA44Ed25519Key.algorithm.utf8), [UInt8](repeating: 1, count: 1343)] {
            short += [0, 0, UInt8(field.count >> 8), UInt8(field.count & 0xFF)] + field
        }
        let shortHybrid = "\(hb[0]) \(Data(short).base64EncodedString()) kelpie-phone"
        let cases: [(String, [String], PairingOffer.Failure)] = [
            ("P-256", ["key " + p256], .badKeyLine),
            ("plain Ed25519", ["key " + ed], .badKeyLine),
            ("RSA", ["key ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ== kelpie-phone"], .badKeyLine),
            ("sk-", ["key sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29t kelpie-phone"], .badKeyLine),
            ("injected options", ["key command=\"sh\" " + p384], .badKeyLine),
            ("options without spaces", ["key restrict," + p384], .badKeyLine),
            ("embedded quote in comment", ["key \(pb[0]) \(pb[1]) kelpie-\"x"], .badKeyLine),
            ("anything after the comment", ["key \(p384) extra"], .badKeyLine),
            ("comment not kelpie-", ["key \(pb[0]) \(pb[1]) phone"], .badKeyLine),
            ("comment too long", ["key \(pb[0]) \(pb[1]) kelpie-" + String(repeating: "a", count: 65)], .badKeyLine),
            ("non-ASCII comment", ["key \(pb[0]) \(pb[1]) kelpie-zoë"], .badKeyLine),
            ("tab separator", ["key \(pb[0])\t\(pb[1]) kelpie-phone"], .badKeyLine),
            ("double space", ["key \(pb[0])  \(pb[1]) kelpie-phone"], .badKeyLine),
            ("not base64", ["key \(pb[0]) not*base64 kelpie-phone"], .badKeyLine),
            ("wrong inner algorithm", ["key " + wrongInner], .badBlob),
            ("P-384 blob as hybrid", ["key \(pb[0]) \(hb[1]) kelpie-phone"], .badBlob),
            ("wrong hybrid key length", ["key " + shortHybrid], .badBlob),
            ("three lines", ["key " + hybrid, "key " + p384, "key " + p384], .tooManyKeys),
            ("duplicate type", ["key " + p384, "key " + p384], .duplicateType),
            ("no keys", [], .noKeys),
            ("name with ESC", ["name a\u{1B}]0;x\u{07}", "key " + p384], .badName),
            ("two names", ["name a", "name b", "key " + p384], .duplicateName),
            ("unknown line", ["key " + p384, "hello"], .badLine),
            ("blank line", ["", "key " + p384], .badLine),
            ("embedded CR", ["key " + p384 + "\rkey " + hybrid], .badKeyLine),
        ]
        for (rule, body, failure) in cases {
            #expect(throws: failure, "\(rule)") { try PairingOffer.parse(offer(body)) }
        }
        #expect(throws: PairingOffer.Failure.badHeader) { try PairingOffer.parse(Data("KELPIE-PAIR-OFFER 2\nkey \(p384)\nend\n".utf8)) }
        #expect(throws: PairingOffer.Failure.missingEnd) { try PairingOffer.parse(Data("\(PairingOffer.header)\nkey \(p384)\n".utf8)) }
        #expect(throws: PairingOffer.Failure.badLine) { try PairingOffer.parse(Data("\(PairingOffer.header)\nkey \(p384)\nend\nkey x\nend\n".utf8)) }
        #expect(throws: PairingOffer.Failure.notUTF8) { try PairingOffer.parse(Data([0xFF]) + offer(["key " + p384])) }
        let padded = offer(["name " + String(repeating: "n", count: 60), "key " + p384, "key " + hybrid] )
            + Data(repeating: 0x20, count: PairingOffer.maxBytes)
        #expect(throws: PairingOffer.Failure.tooLarge) { try PairingOffer.parse(padded) }
        // CRLF line endings are fine.
        #expect(try PairingOffer.parse(Data(offer(["key " + p384]).map { $0 == 0x0A ? [0x0D, 0x0A] : [$0] }.joined())).keys == [p384])
        // The builder refuses lines that aren't the phone's.
        #expect(throws: PairingOffer.Failure.badKeyLine) { try PairingOffer.build(name: "x", publicLines: ed, comment: "kelpie-x") }
        #expect(throws: PairingOffer.Failure.badKeyLine) { try PairingOffer.build(name: "x", publicLines: p384, comment: "kelpie-zoë") }
    }
}

@Suite struct PairingReplyTests {
    let nonce = Data((0..<16).map { UInt8($0) })

    @Test func formatsAndParsesEveryReply() throws {
        var replies: [PairingReply] = [.ready, .held(nonce: nonce), .ok(user: "person", added: 2, core: "core-1"),
                                       .ok(user: "person", added: 0, core: nil)]
        replies += PairingReply.Code.allCases.map { .err($0) }
        for reply in replies {
            #expect(reply.line.hasSuffix("\n"))
            #expect(try PairingReply.parse(line: String(reply.line.dropLast())) == reply)
        }
        #expect(PairingReply.Code.allCases.map(\.rawValue).sorted()
            == ["declined", "expired", "invalid_key", "timeout", "unknown_pairing", "used"])
        #expect(PairingReply.held(nonce: nonce).line == "KELPIE-PAIR-HELD AAECAwQFBgcICQoLDA0ODw\n")
        #expect(PairingReply.ok(user: "person", added: 2, core: "c1").line == "KELPIE-PAIR-OK user=person added=2 core=c1\n")
    }

    @Test func ignoresStrayOutputAndRefusesBrokenReplies() throws {
        #expect(try PairingReply.parse(line: "Last login: today") == nil)
        #expect(try PairingReply.parse(line: "") == nil)
        #expect(try PairingReply.parse(line: "KELPIE-PAIR-ERR used\r") == .err(.used))
        for bad in ["KELPIE-PAIR-OK added=1", "KELPIE-PAIR-OK user=person", "KELPIE-PAIR-OK user=1x added=1",
                    "KELPIE-PAIR-OK user=a user=b added=1", "KELPIE-PAIR-OK user=a added=-1", "KELPIE-PAIR-OK user=a added=3",
                    "KELPIE-PAIR-HELD", "KELPIE-PAIR-HELD AAEC", "KELPIE-PAIR-HELD AAECAwQFBgcICQoLDA0ODw==",
                    "KELPIE-PAIR-ERR", "KELPIE-PAIR-ERR nope", "KELPIE-PAIR-ERR used extra", "KELPIE-PAIR-OFFER 1",
                    "KELPIE-PAIR-READY now", "KELPIE-PAIRX"] {
            #expect(throws: PairingReply.Failure.malformed, "\(bad)") { try PairingReply.parse(line: bad) }
        }
        #expect(throws: PairingReply.Failure.lineTooLong) {
            try PairingReply.parse(line: "KELPIE-PAIR-ERR " + String(repeating: "x", count: 2000))
        }
        // An odd core id is dropped, not fatal: the phone ignores it anyway.
        #expect(try PairingReply.parse(line: "KELPIE-PAIR-OK user=a added=1 core=$(x)") == .ok(user: "a", added: 1, core: nil))
    }

    func read(_ text: String, user: String = "person") throws -> (replies: [PairingReply], reader: PairingReplyReader) {
        var reader = PairingReplyReader(user: user)
        let replies = try reader.feed(Data(text.utf8))
        return (replies, reader)
    }

    @Test func holdsTheExchangeToItsOrder() throws {
        let held = PairingReply.held(nonce: nonce).line
        let ok = PairingReply.ok(user: "person", added: 2, core: nil).line
        let (replies, reader) = try read("Welcome!\r\n" + held + "zshenv says hi\n" + ok)
        #expect(replies == [.held(nonce: nonce), .ok(user: "person", added: 2, core: nil)])
        try reader.finish()
        // ERR may come first (someone used the code, or it expired).
        #expect(try read("KELPIE-PAIR-ERR used\n").replies == [.err(.used)])
        #expect(throws: PairingReply.Failure.outOfOrder) { try read(ok) }
        #expect(throws: PairingReply.Failure.outOfOrder) { try read(held + held) }
        #expect(throws: PairingReply.Failure.outOfOrder) { try read(PairingReply.ready.line) }
        #expect(throws: PairingReply.Failure.outOfOrder) { try read(held + ok + "KELPIE-PAIR-ERR used\n") }
        #expect(throws: PairingReply.Failure.userMismatch) { try read(held + ok, user: "other") }
        #expect(throws: PairingReply.Failure.closedEarly) { try read(held).reader.finish() }
        #expect(throws: PairingReply.Failure.closedEarly) { try read("").reader.finish() }
        // Bytes split anywhere make the same replies.
        var split = PairingReplyReader(user: "person")
        var got: [PairingReply] = []
        for byte in Data((held + ok).utf8) { got += try split.feed([byte]) }
        #expect(got == [.held(nonce: nonce), .ok(user: "person", added: 2, core: nil)])
    }

    @Test func boundsWhatTheMachineCanSend() throws {
        #expect(throws: PairingReply.Failure.lineTooLong) { try read("KELPIE-PAIR-ERR " + String(repeating: "x", count: 1025)) }
        // A long stray line (a chatty ~/.zshenv) is dropped, not fatal; the replies after it still count.
        let stray = String(repeating: "x", count: 5000) + "\n" + PairingReply.err(.declined).line
        #expect(try read(stray).replies == [.err(.declined)])
        var split = PairingReplyReader(user: "person")
        var got: [PairingReply] = []
        for byte in Data(stray.utf8) { got += try split.feed([byte]) }
        #expect(got == [.err(.declined)])
        let chatty = String(repeating: String(repeating: "x", count: 99) + "\n", count: 700)
        #expect(throws: PairingReply.Failure.tooMuchOutput) { try read(chatty) }
    }
}

@Suite struct PairingSASTests {
    @Test func bothEndsReproduceTheVectors() throws {
        for v in try PairingFixture.load().sas {
            let blob = try #require(Data(base64Encoded: String(v.hk.split(separator: " ")[1])))
            let nonce = try #require(Base64URL.decode(v.nonce))
            // The machine: the offer as it arrived (CRLF, a name line).
            let offer = try PairingOffer.parse(Data(v.offer.utf8))
            #expect(offer.offerKeys == Data(v.offerKeys.utf8))
            #expect(PairingSAS.code(id: v.id, hostKeyBlob: blob, offerKeys: offer.offerKeys, nonce: nonce) == v.code)
            #expect(PairingSAS.display(v.code) == v.display)
            #expect(PairingSAS.typed(v.display) == v.code)
            // The phone: the same offer built from its lines, the nonce read through stray output.
            let phone = try PairingOffer.build(name: "a different name", publicLines: offer.keys.joined(separator: "\n"),
                                               comment: String(offer.keys[0].split(separator: " ")[2]))
            var reader = PairingReplyReader(user: "person")
            let replies = try reader.feed(Data(("junk\r\n" + PairingReply.held(nonce: nonce).line.replacingOccurrences(of: "\n", with: "\r\n")
                                                + "more junk\n").utf8))
            #expect(replies == [.held(nonce: nonce)])
            #expect(PairingSAS.code(id: v.id, hostKeyBlob: blob, offerKeys: phone.offerKeys, nonce: nonce) == v.code)
        }
    }

    @Test func everyInputChangesTheCode() throws {
        let v = try #require(try PairingFixture.load().sas.first)
        let blob = try #require(Data(base64Encoded: String(v.hk.split(separator: " ")[1])))
        let nonce = try #require(Base64URL.decode(v.nonce))
        let keys = Data(v.offerKeys.utf8)
        let base = PairingSAS.code(id: v.id, hostKeyBlob: blob, offerKeys: keys, nonce: nonce)
        #expect(PairingSAS.code(id: "B" + v.id.dropFirst(), hostKeyBlob: blob, offerKeys: keys, nonce: nonce) != base)
        #expect(PairingSAS.code(id: v.id, hostKeyBlob: blob + [0], offerKeys: keys, nonce: nonce) != base)
        #expect(PairingSAS.code(id: v.id, hostKeyBlob: blob, offerKeys: keys + [0x0A], nonce: nonce) != base)
        #expect(PairingSAS.code(id: v.id, hostKeyBlob: blob, offerKeys: keys, nonce: Data(nonce.reversed())) != base)
        // Length prefixes: moving a byte from one field to the next is a different input.
        #expect(PairingSAS.code(id: "ab", hostKeyBlob: Data("c".utf8), offerKeys: Data(), nonce: Data())
            != PairingSAS.code(id: "a", hostKeyBlob: Data("bc".utf8), offerKeys: Data(), nonce: Data()))
    }

    @Test func showsAndReadsTheCode() {
        #expect(PairingSAS.display(482_913) == "482 913")
        #expect(PairingSAS.display(42) == "000 042")
        #expect(PairingSAS.typed("482 913") == 482_913)
        #expect(PairingSAS.typed("482913") == 482_913)
        #expect(PairingSAS.typed(" 4 8 2 9 1 3 ") == 482_913)
        #expect(PairingSAS.typed("000 042") == 42)
        for bad in ["", "48291", "4829134", "482-913", "48291x", "٤٨٢٩١٣", "482\t913", "48291\u{0663}", "1\u{301}82913", "482 91\u{FE0F}3"] {
            #expect(PairingSAS.typed(bad) == nil, "\(bad)")
        }
    }
}

@Suite struct PairingPlanTests {
    let key = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
    let other = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)

    func machine(_ host: String, _ hostKey: String?) -> MachineAddress { MachineAddress(host: host, user: "person", hostKey: hostKey) }

    @Test func addsAMachineThePhoneDoesntHave() throws {
        let code = try sampleCode(hostKey: key)
        #expect(PairingPlan(existing: [], code: code) == .add(host: "workbench.example.ts.net"))
        #expect(PairingPlan(existing: [], code: code, address: "192.0.2.10") == .add(host: "192.0.2.10"))
        #expect(PairingPlan(existing: [machine("198.51.100.9", other)], coreIDs: ["198.51.100.9": "c9"], code: code)
            == .add(host: "workbench.example.ts.net"))
        // An unpinned entry at the same address: adding pins it, stored under its own spelling.
        #expect(PairingPlan(existing: [machine("192.0.2.10", nil)], code: code) == .add(host: "192.0.2.10"))
        #expect(PairingPlan(existing: [machine("Workbench.Example.ts.net.", nil)], code: code, address: "workbench.example.ts.net")
            == .add(host: "Workbench.Example.ts.net."))
        // The same host on another port pinned to another key: refused, since `add` matches by host
        // string alone and would replace that pin.
        var forwarded = machine("192.0.2.10", other)
        forwarded.port = 2222
        #expect(PairingPlan(existing: [forwarded], code: code) == .refuseDifferentKey(host: "192.0.2.10", pinned: other))
        // Unpinned on another port: the same host string, so a duplicate to resolve first.
        var unpinned = machine("192.0.2.10", nil)
        unpinned.port = 2222
        #expect(PairingPlan(existing: [unpinned], code: code, address: "192.0.2.10") == .warnDuplicate(hosts: ["192.0.2.10"]))
    }

    @Test func reEnrollsTheSameMachineWithTheSameKey() throws {
        let code = try sampleCode(hostKey: key)
        #expect(PairingPlan(existing: [machine("Workbench.Example.ts.net.", key)], code: code) == .reEnroll(host: "Workbench.Example.ts.net."))
        #expect(PairingPlan(existing: [machine("192.0.2.10", key)], code: code, address: "192.0.2.10") == .reEnroll(host: "192.0.2.10"))
        // Same key on another port: the same machine stored twice.
        var other = machine("192.0.2.10", key)
        other.port = 2222
        #expect(PairingPlan(existing: [other], code: code) == .warnDuplicate(hosts: ["192.0.2.10"]))
    }

    @Test func refusesAMachinePinnedToAnotherKey() throws {
        let code = try sampleCode(hostKey: key)
        #expect(PairingPlan(existing: [machine("192.0.2.10", other)], code: code) == .refuseDifferentKey(host: "192.0.2.10", pinned: other))
        // Matched by core id under an address the code doesn't name: still refused.
        let existing = [machine("workbench.example.ts.net", nil), machine("198.51.100.20", other)]
        let ids = ["workbench.example.ts.net": "core-1", "198.51.100.20": "core-1"]
        #expect(PairingPlan(existing: existing, coreIDs: ids, code: code) == .refuseDifferentKey(host: "198.51.100.20", pinned: other))
        #expect(PairingPlan(existing: [machine("198.51.100.20", other)], coreIDs: ["198.51.100.20": "core-1"], code: code, coreID: "core-1")
            == .refuseDifferentKey(host: "198.51.100.20", pinned: other))
    }

    @Test func warnsWhenTheSameMachineIsStoredElsewhere() throws {
        let code = try sampleCode(hostKey: key)
        // Stored by an address the code doesn't name, with the same host key.
        #expect(PairingPlan(existing: [machine("198.51.100.20", key)], code: code) == .warnDuplicate(hosts: ["198.51.100.20"]))
        // Stored by IP, now paired by name: both in the code, but only one is the address that answered.
        #expect(PairingPlan(existing: [machine("192.0.2.10", key)], code: code, address: "workbench.example.ts.net")
            == .warnDuplicate(hosts: ["192.0.2.10"]))
        // The same core id under another address, unpinned.
        let existing = [machine("workbench.example.ts.net", key), machine("198.51.100.21", nil)]
        #expect(PairingPlan(existing: existing, coreIDs: ["workbench.example.ts.net": "core-1", "198.51.100.21": "core-1"], code: code)
            == .warnDuplicate(hosts: ["198.51.100.21"]))
    }
}
